-- | Prometheus metrics for @en-server@.
--
-- A recording middleware ('metricsMiddleware') that counts requests and accumulates
-- latency, a scrape route ('metricsRoute') that renders them, and the engine's cache
-- counters read live at scrape time.
--
-- Hand-rolled rather than built on @prometheus-client@ + @wai-middleware-prometheus@:
-- the surface needed is monotonic counters and a latency sum\/count per label pair, the
-- text exposition format is a dozen lines of rendering, and the cache counters already
-- live in "En.Cache" — a client library would have to shadow them in its own registry.
-- If histograms or quantiles are ever wanted, @prometheus-client@ is the upgrade path.
--
-- @\/metrics@ is not exempt from authentication: a scraper presents a read-only bearer
-- key like any other caller.
--
-- In tenant mode every sample carries a @tenant@ label and the gauge
-- @en_tenant_available@ is added. A tenant's key scrapes one 'Source', its own; an
-- operator's @EN_METRICS_KEYS@ key scrapes every tenant's, merged per family. Legacy mode
-- renders one unlabelled 'Source' and its output is what it has always been
-- (docs/plans/75-carry-the-tenant-through-logs-metrics-traces-and-readiness.md).
module Metrics
  ( Metrics,
    newMetrics,
    metricsMiddleware,
    metricsRoute,
    Source (..),
    scrapeRoute,
    scrapeResponse,
  )
where

import Data.ByteString.Builder (Builder, byteString, intDec, string7, toLazyByteString)
import Data.Generics.Labels ()
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text.Encoding qualified as Text
import Data.Word (Word64)
import En.Cache (CacheStats (..))
import En.Prelude
import GHC.Clock (getMonotonicTimeNSec)
import Network.HTTP.Types (Status (..), hContentType, methodGet, status200)
import Network.Wai (Middleware, Request (..), Response, responseLBS, responseStatus)
import Numeric (showFFloat)
import Servant.Health.Paths qualified as Health

data RequestStats = RequestStats
  { count :: !Int,
    totalDurationNs :: !Word64
  }
  deriving stock (Generic)

-- | Counters keyed by (path group, status class). Both label values are drawn from
-- fixed sets, so the series count is bounded no matter what a caller requests.
newtype Metrics = Metrics (IORef (Map (Text, Text) RequestStats))

newMetrics :: IO Metrics
newMetrics = Metrics <$> newIORef Map.empty

-- | Count each request and add its latency to the running total for its labels.
metricsMiddleware :: Metrics -> Middleware
metricsMiddleware (Metrics ref) inner request respond = do
  start <- getMonotonicTimeNSec
  inner request \response -> do
    received <- respond response
    end <- getMonotonicTimeNSec
    let key = (pathGroup request, statusClass (responseStatus response))
        observation = RequestStats {count = 1, totalDurationNs = end - start}
    atomicModifyIORef' ref \stats ->
      (Map.insertWith mergeStats key observation stats, ())
    pure received
  where
    mergeStats new old =
      RequestStats
        { count = (old ^. #count) + (new ^. #count),
          totalDurationNs = (old ^. #totalDurationNs) + (new ^. #totalDurationNs)
        }

-- | Serve @GET \/metrics@ in the Prometheus text exposition format: legacy mode's one
-- unlabelled registry.
--
-- Cache statistics are read at scrape time rather than mirrored into 'Metrics', so
-- there is exactly one copy of each counter.
metricsRoute :: Metrics -> [(Text, IO CacheStats)] -> Middleware
metricsRoute metrics caches =
  scrapeRoute
    [ Source
        { tenant = Nothing,
          metrics,
          caches = traverse (\(name, readStats) -> (,) name <$> readStats) caches,
          available = Nothing
        }
    ]

-- | One registry as a scrape sees it.
data Source = Source
  { -- | Added to every sample as @tenant="NAME"@; 'Nothing' in legacy mode.
    tenant :: !(Maybe Text),
    metrics :: !Metrics,
    -- | The cache counters, read at scrape time. A tenant whose store is not open has no
    --     caches and reports none.
    caches :: !(IO [(Text, CacheStats)]),
    -- | Whether the tenant can serve, rendered as @en_tenant_available@; 'Nothing' in
    --     legacy mode, which has no such family.
    available :: !(Maybe (IO Bool))
  }
  deriving stock (Generic)

-- | Serve @GET \/metrics@ from these sources; pass every other request on.
scrapeRoute :: [Source] -> Middleware
scrapeRoute sources inner request respond
  | requestMethod request == methodGet,
    pathInfo request == ["metrics"] =
      scrapeResponse sources >>= respond
  | otherwise = inner request respond

-- | Render the sources as one exposition: each family declared once, followed by every
-- source's samples.
scrapeResponse :: [Source] -> IO Response
scrapeResponse sources = do
  snapshots <- traverse snapshot sources
  pure $
    responseLBS
      status200
      [(hContentType, "text/plain; version=0.0.4; charset=utf-8")]
      (toLazyByteString (render snapshots))
  where
    snapshot source = do
      let Metrics ref = source ^. #metrics
      requests <- readIORef ref
      cacheStats <- source ^. #caches
      available <- sequence (source ^. #available)
      pure Snapshot {tenant = source ^. #tenant, requests, cacheStats, available}

-- | A source read at one scrape.
data Snapshot = Snapshot
  { tenant :: !(Maybe Text),
    requests :: !(Map (Text, Text) RequestStats),
    cacheStats :: ![(Text, CacheStats)],
    available :: !(Maybe Bool)
  }
  deriving stock (Generic)

-- | The first path segment below any version prefix, restricted to the routes en
-- actually serves. An unrecognized path becomes @other@ — without this, a caller could
-- mint an unbounded number of time series by requesting random paths that 404.
pathGroup :: Request -> Text
pathGroup request =
  if rawPathInfo request `elem` Health.healthRawPaths
    then "health"
    else case dropVersion (pathInfo request) of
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
      "health",
      "lookup",
      "metrics",
      "openapi.json",
      "relationships"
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

-- | Every family once, each followed by the samples of every snapshot in order. A
-- snapshot's tenant, if any, is the last label of each of its samples.
render :: [Snapshot] -> Builder
render snapshots =
  mconcat $
    [ counter
        "en_http_requests_total"
        "Total HTTP requests handled, by path group and status class."
        (requestSamples \stats -> intDec (stats ^. #count)),
      counter
        "en_http_request_duration_seconds_sum"
        "Total time spent handling HTTP requests, in seconds."
        (requestSamples \stats -> seconds (stats ^. #totalDurationNs)),
      counter
        "en_http_request_duration_seconds_count"
        "Number of HTTP request durations observed."
        (requestSamples \stats -> intDec (stats ^. #count)),
      cacheFamily "en_cache_hits_total" "Cache lookups served from the cache." (^. #hits),
      cacheFamily "en_cache_misses_total" "Cache lookups that fell through to the store." (^. #misses),
      cacheFamily "en_cache_inserts_total" "Entries written into the cache." (^. #inserts),
      cacheFamily "en_cache_evictions_total" "Entries evicted from the cache." (^. #evictions)
    ]
      <> [ family
             "gauge"
             "en_tenant_available"
             "Whether the tenant's storage is serving (1) or not (0)."
             availability
         | not (null availability)
         ]
  where
    counter = family "counter"
    labelled snapshot labels = labels <> maybe [] (\name -> [("tenant", name)]) (snapshot ^. #tenant)
    requestSamples value =
      [ (labelled snapshot [("path", path), ("status", status)], value stats)
      | snapshot <- snapshots,
        ((path, status), stats) <- Map.toList (snapshot ^. #requests)
      ]
    cacheFamily name description field =
      counter
        name
        description
        [ (labelled snapshot [("cache", cache)], intDec (field stats))
        | snapshot <- snapshots,
          (cache, stats) <- snapshot ^. #cacheStats
        ]
    availability =
      [ (labelled snapshot [], if up then "1" else "0")
      | snapshot <- snapshots,
        Just up <- [snapshot ^. #available]
      ]

-- | A @# HELP@\/@# TYPE@ header followed by its samples. Prometheus requires every
-- sample of a family to be contiguous and the family to be declared once, so the header
-- is emitted even when there are no samples yet.
family :: Builder -> Builder -> Builder -> [([(Text, Text)], Builder)] -> Builder
family kind name description samples =
  "# HELP "
    <> name
    <> " "
    <> description
    <> "\n# TYPE "
    <> name
    <> " "
    <> kind
    <> "\n"
    <> foldMap sample samples
  where
    sample (labels, value) =
      name <> renderLabels labels <> " " <> value <> "\n"

-- | Label values here are drawn from fixed sets ('knownPaths', 'statusClass', and the
-- cache names @Main@ passes) or are tenant names, which match @[a-z][a-z0-9-]{0,30}@, so
-- none can contain a quote, backslash, or newline and no escaping is required.
renderLabels :: [(Text, Text)] -> Builder
renderLabels [] = mempty
renderLabels labels =
  "{" <> mconcat (intersperseCommas (map renderLabel labels)) <> "}"
  where
    renderLabel (name, value) = text name <> "=\"" <> text value <> "\""
    intersperseCommas [] = []
    intersperseCommas (x : xs) = x : concatMap (\y -> [",", y]) xs

text :: Text -> Builder
text = byteString . Text.encodeUtf8

seconds :: Word64 -> Builder
seconds nanoseconds =
  string7 (showFFloat (Just 6) (fromIntegral nanoseconds / 1e9 :: Double) "")
