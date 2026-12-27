-- | Prometheus metrics for En and its embedding hosts. A host allocates each
-- registry, chooses which requests it observes and controls access to scrapes.
module En.Metrics
  ( Metrics,
    newMetrics,
    pathGroup,
    metricsMiddleware,
    metricsMiddlewareWith,
    instrumentEnv,
    instrumentEnvWith,
    metricsRoute,
    Source (..),
    scrapeRoute,
    scrapeResponse,
  )
where

import Data.ByteString.Builder (Builder, byteString, intDec, string7, toLazyByteString)
import Data.Generics.Labels ()
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.List (intersperse)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as Text
import Data.Text.Encoding qualified as Text
import Data.Word (Word64)
import Effectful (Eff, IOE, (:>))
import Effectful.Exception (onException)
import En.Cache (CacheStats (..))
import En.Check (CheckDecision (..), CheckOutcome)
import En.Lookup (LookupRequest)
import En.LookupSubjects (LookupSubjectsRequest)
import En.Metrics.Histogram qualified as Histogram
import En.Prelude
import En.Reachability (ReachabilityGraph, RelationRef (..))
import En.Schema (ObjectType (..), RelationName (..))
import En.Servant.Seam (Env (..))
import GHC.Clock (getMonotonicTimeNSec)
import Network.HTTP.Types (Status (..), hContentType, methodGet, status200)
import Network.Wai (Middleware, Request (..), Response, responseLBS, responseStatus)
import Servant.Health.Paths qualified as Health

type Labels = [(Text, Text)]

type HttpKey = (Text, Text)

type EngineKey = (Text, Text, Text)

data EngineStats = EngineStats !Histogram.Histogram !(Map Text Int)

-- | HTTP and engine observations use separate registries to avoid contention
-- between the two writers. The engine histogram and result counter share an
-- atomic update so a scrape observes both sides of a completed measurement.
data Metrics
  = Metrics
      !(IORef (Map HttpKey Histogram.Histogram))
      !(IORef (Map EngineKey EngineStats))

newMetrics :: IO Metrics
newMetrics = Metrics <$> newIORef Map.empty <*> newIORef Map.empty

metricsMiddleware :: Metrics -> Middleware
metricsMiddleware metrics = metricsMiddlewareWith metrics (const Nothing)

-- | The host callback returns a label from a finite, predefined route table.
-- Use 'Nothing' to fall back to En's path classifier.
metricsMiddlewareWith :: Metrics -> (Request -> Maybe Text) -> Middleware
metricsMiddlewareWith (Metrics ref _) classify inner request respond = do
  start <- getMonotonicTimeNSec
  inner request \response -> do
    received <- respond response
    end <- getMonotonicTimeNSec
    let !path = fromMaybe (pathGroup request) (classify request)
        !status = statusClass (responseStatus response)
        key = (path, status)
        observe = Just . Histogram.observe (end - start) . fromMaybe Histogram.empty
    atomicModifyIORef' ref \stats ->
      (Map.alter observe key stats, ())
    pure received

-- | Measure one operation invocation, including a decision-cache hit. The
-- supplied schema snapshot bounds the object type and permission labels.
instrumentEnv :: (IOE :> es) => Metrics -> Env es -> Env es
instrumentEnv = instrumentEnvWith (\_ _ _ -> pure ())

-- | Notify the host after the observation is recorded, using the exact labels
-- and result supplied to the registry, including errors.
instrumentEnvWith :: (IOE :> es) => (Text -> Text -> Text -> IO ()) -> Metrics -> Env es -> Env es
instrumentEnvWith notify (Metrics _ ref) env@Env {checkOperation, lookupWithDeadlineOperation, lookupSubjectsWithDeadlineOperation} =
  env
    { checkOperation = \graph consistency context subject permission object ->
        observeOperation
          notify
          ref
          "check"
          graph
          (object ^. #objectType)
          permission
          checkResult
          (checkOperation graph consistency context subject permission object),
      lookupWithDeadlineOperation = \deadline graph consistency (request :: LookupRequest) ->
        observeOperation
          notify
          ref
          "lookup"
          graph
          (request ^. #objectType)
          (request ^. #permission)
          (const "ok")
          (lookupWithDeadlineOperation deadline graph consistency request),
      lookupSubjectsWithDeadlineOperation = \deadline graph consistency (request :: LookupSubjectsRequest) ->
        observeOperation
          notify
          ref
          "lookup_subjects"
          graph
          (request ^. #object . #objectType)
          (request ^. #permission)
          (const "ok")
          (lookupSubjectsWithDeadlineOperation deadline graph consistency request)
    }

-- | The result label shared by check metrics and trace attributes.
checkResult :: CheckOutcome -> Text
checkResult outcome =
  case outcome ^. #decision of
    Allowed -> "allowed"
    Denied -> "denied"
    Conditional _ -> "conditional"

observeOperation ::
  (IOE :> es) =>
  (Text -> Text -> Text -> IO ()) ->
  IORef (Map EngineKey EngineStats) ->
  Text ->
  ReachabilityGraph ->
  ObjectType ->
  RelationName ->
  (a -> Text) ->
  Eff es a ->
  Eff es a
observeOperation notify ref operation graph objectType permission resultLabel action = do
  start <- liftIO getMonotonicTimeNSec
  let record result = liftIO do
        end <- getMonotonicTimeNSec
        -- Resolve the schema lookup before installing a new map in the
        -- shared registry. The next writer may need that map immediately.
        let !(!typeLabel, !permissionLabel) = operationLabels graph objectType permission
            key = (operation, typeLabel, permissionLabel)
        result `seq` atomicModifyIORef' ref \stats ->
          (Map.alter (update (end - start) result) key stats, ())
        notify typeLabel permissionLabel result
  result <- action `onException` record "error"
  record (resultLabel result)
  pure result
  where
    update nanos result entry =
      let EngineStats durations counts = fromMaybe (EngineStats Histogram.empty Map.empty) entry
       in Just (EngineStats (Histogram.observe nanos durations) (Map.insertWith (+) result 1 counts))

-- | Use only type and permission names from the operation's schema snapshot.
operationLabels :: ReachabilityGraph -> ObjectType -> RelationName -> (Text, Text)
operationLabels graph objectType@(ObjectType typeName) relation@(RelationName permission)
  | Map.member RelationRef {objectType, relation} (graph ^. #relations) = (typeName, permission)
  | otherwise = ("unknown", "unknown")

-- | Serve @GET \/metrics@ for a single unlabelled registry. Cache counters are
-- read live from their original sources.
metricsRoute :: Metrics -> [(Text, IO CacheStats)] -> Middleware
metricsRoute metrics readers =
  scrapeRoute
    [ Source
        { tenant = Nothing,
          metrics,
          caches = traverse (\(name, readStats) -> (,) name <$> readStats) readers,
          available = Nothing
        }
    ]

-- | The host chooses which sources to expose to a caller.
data Source = Source
  { tenant :: !(Maybe Text),
    metrics :: !Metrics,
    caches :: !(IO [(Text, CacheStats)]),
    available :: !(Maybe (IO Bool))
  }
  deriving stock (Generic)

scrapeRoute :: [Source] -> Middleware
scrapeRoute sources inner request respond
  | requestMethod request == methodGet,
    pathInfo request == ["metrics"] =
      scrapeResponse sources >>= respond
  | otherwise = inner request respond

scrapeResponse :: [Source] -> IO Response
scrapeResponse sources = do
  snapshots <- traverse snapshot sources
  pure $
    responseLBS
      status200
      [(hContentType, "text/plain; version=0.0.4; charset=utf-8")]
      (toLazyByteString (render snapshots))
  where
    snapshot Source {tenant, metrics = Metrics httpRef engineRef, caches, available} =
      Snapshot tenant <$> readIORef httpRef <*> readIORef engineRef <*> caches <*> sequence available

data Snapshot = Snapshot
  { tenant :: !(Maybe Text),
    requests :: !(Map HttpKey Histogram.Histogram),
    engine :: !(Map EngineKey EngineStats),
    cacheStats :: ![(Text, CacheStats)],
    available :: !(Maybe Bool)
  }
  deriving stock (Generic)

pathGroup :: Request -> Text
pathGroup request
  | rawPathInfo request `elem` Health.healthRawPaths = "health"
  | otherwise =
      case dropVersion (pathInfo request) of
        segment : _ | Set.member segment knownPaths -> segment
        _ -> "other"
  where
    dropVersion ("v1" : rest) = rest
    dropVersion path = path

knownPaths :: Set.Set Text
knownPaths =
  Set.fromList
    [ "batch-check",
      "check",
      "expand",
      "explain-check",
      "grants",
      "health",
      "lookup",
      "lookup-subjects",
      "metrics",
      "openapi.json",
      "relationships",
      "schema",
      "watch"
    ]

statusClass :: Status -> Text
statusClass status =
  case statusCode status `div` 100 of
    1 -> "1xx"
    2 -> "2xx"
    3 -> "3xx"
    4 -> "4xx"
    5 -> "5xx"
    _ -> "other"

render :: [Snapshot] -> Builder
render snapshots =
  mconcat $
    [ counter
        "en_http_requests_total"
        "Total HTTP requests handled, by path group and status class."
        [(withTenant tenant labels, intDec (Histogram.totalCount counts)) | (labels, counts, tenant) <- httpSamples],
      histogram "en_http_request_duration_seconds" "Time spent handling HTTP requests, in seconds." httpSamples,
      histogram
        "en_engine_duration_seconds"
        "Time spent evaluating authorization operations, in seconds."
        [(labels, counts, tenant) | (labels, EngineStats counts _, tenant) <- engineSamples],
      counter
        "en_engine_results_total"
        "Authorization operation outcomes."
        [ (withTenant tenant (labels <> [("result", result)]), intDec count)
        | (labels, EngineStats _ outcomes, tenant) <- engineSamples,
          (result, count) <- Map.toAscList outcomes
        ],
      cacheFamily "en_cache_hits_total" "Cache lookups served from the cache." (^. #hits),
      cacheFamily "en_cache_misses_total" "Cache lookups that fell through to the store." (^. #misses),
      cacheFamily "en_cache_inserts_total" "Entries written into the cache." (^. #inserts),
      cacheFamily "en_cache_evictions_total" "Entries evicted from the cache." (^. #evictions)
    ]
      <> [family "gauge" "en_tenant_available" "Whether the tenant's storage is serving (1) or not (0)." availability | not (null availability)]
  where
    httpSamples =
      [ ([("path", path), ("status", status)], counts, tenant)
      | Snapshot {tenant, requests} <- snapshots,
        ((path, status), counts) <- Map.toAscList requests
      ]
    engineSamples =
      [ ([("operation", operation), ("object_type", objectType), ("permission", permission)], stats, tenant)
      | Snapshot {tenant, engine} <- snapshots,
        ((operation, objectType, permission), stats) <- Map.toAscList engine
      ]
    cacheFamily name description field =
      counter
        name
        description
        [ (withTenant tenant [("cache", cache)], intDec (field stats))
        | Snapshot {tenant, cacheStats} <- snapshots,
          (cache, stats) <- cacheStats
        ]
    availability =
      [ (withTenant tenant [], if up then "1" else "0")
      | Snapshot {tenant, available = Just up} <- snapshots
      ]

counter :: Builder -> Builder -> [(Labels, Builder)] -> Builder
counter = family "counter"

withTenant :: Maybe Text -> Labels -> Labels
withTenant tenant labels = labels <> [("tenant", name) | Just name <- [tenant]]

histogram :: Builder -> Builder -> [(Labels, Histogram.Histogram, Maybe Text)] -> Builder
histogram name description samples =
  header "histogram" name description <> foldMap renderHistogram samples
  where
    renderHistogram (labels, counts, tenant) =
      foldMap
        ( \(limit, count) ->
            sample (name <> "_bucket") (withTenant tenant (labels <> [("le", limit)])) (intDec count)
        )
        (Histogram.cumulativeBuckets counts)
        <> sample (name <> "_sum") (withTenant tenant labels) (seconds (Histogram.totalNanos counts))
        <> sample (name <> "_count") (withTenant tenant labels) (intDec (Histogram.totalCount counts))

family :: Builder -> Builder -> Builder -> [(Labels, Builder)] -> Builder
family kind name description samples =
  header kind name description <> foldMap (uncurry (sample name)) samples

header :: Builder -> Builder -> Builder -> Builder
header kind name description =
  "# HELP " <> name <> " " <> description <> "\n# TYPE " <> name <> " " <> kind <> "\n"

sample :: Builder -> Labels -> Builder -> Builder
sample name labels value =
  name <> renderLabels labels <> " " <> value <> "\n"

renderLabels :: Labels -> Builder
renderLabels [] = mempty
renderLabels labels =
  "{" <> mconcat (intersperse "," (map renderLabel labels)) <> "}"
  where
    renderLabel (name, value) = text name <> "=\"" <> text (Text.concatMap escape value) <> "\""
    escape = \case
      '\\' -> "\\\\"
      '"' -> "\\\""
      '\n' -> "\\n"
      character -> Text.singleton character

text :: Text -> Builder
text = byteString . Text.encodeUtf8

seconds :: Word64 -> Builder
seconds nanoseconds =
  let (whole, fraction) = nanoseconds `quotRem` 1000000000
      digits = show fraction
   in string7 (show whole <> "." <> replicate (9 - length digits) '0' <> digits)
