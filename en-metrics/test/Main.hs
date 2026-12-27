{-# LANGUAGE DataKinds #-}

module Main (main) where

import Control.Exception qualified as Exception
import Control.Monad (forM_)
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy.Char8 qualified as Lazy
import Data.Generics.Labels ()
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf)
import Data.Map.Strict qualified as Map
import Data.Text qualified as Text
import Data.Text.Encoding (encodeUtf8)
import Effectful (Eff, IOE, runEff)
import Effectful.Dispatch.Dynamic (interpose, passthrough)
import Effectful.Error.Static (Error, runErrorNoCallStack, throwError)
import En.Budget (defaultEvaluationBudget)
import En.Cache (CacheConfig (..), CacheStats (..), newCache)
import En.Check qualified as Check
import En.Effect.CachedTupleStore (cachedTupleStore)
import En.Effect.ConsistencyStore (ConsistencyStore)
import En.Effect.TupleStore (TupleStore (..), writeTuples)
import En.Error (EnError (..))
import En.Lookup qualified as Lookup
import En.LookupSubjects qualified as LookupSubjects
import En.Metrics
import En.Prelude
import En.Reachability (compile, compileSchema)
import En.Revision (Consistency (..))
import En.Schema (ObjectType (..), RelationName (..), validateSchema)
import En.Schema.Parse (parseSchema)
import En.Servant.OpenApi (enOpenApi)
import En.Servant.Seam (ActiveSchema (..), Env (..))
import En.Store.InMemory (InMemoryWorld, newInMemoryWorld, runInMemoryStores)
import En.Tuple (CaveatContext (..), ObjectRef (..), Subject (..), Tuple (..))
import En.Watch (watchUnsupported)
import Network.HTTP.Types (methodPost, status200, status404)
import Network.Wai (Application, defaultRequest, rawPathInfo, requestMethod, responseLBS)
import Network.Wai.Test (SResponse (..), request, runSession, setPath)
import Test.Tasty (defaultMain, testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))

main :: IO ()
main =
  defaultMain $
    testGroup
      "en-metrics"
      [ testCase "public middleware and scrapes share only their explicit registry" testMiddleware,
        testCase "classifies every published route" testRoutes,
        testCase "wrapping engine operations preserves outcomes, errors and cache reads" testEngine
      ]

call :: Application -> Text -> IO SResponse
call application path =
  runSession (request (setPath defaultRequest (encodeUtf8 path))) application

respondAt :: Application
respondAt request' respond =
  respond (responseLBS (if rawPathInfo request' == "/v1/unrecognized-123" then status404 else status200) [] "")

testMiddleware :: IO ()
testMiddleware = do
  a <- newMetrics
  b <- newMetrics
  let classify req = case rawPathInfo req of
        "/v1/hanmoto/check" -> Just "hanmoto/check"
        "/escaped" -> Just "quote\"slash\\newline\n"
        _ -> Nothing
  _ <- call (metricsMiddlewareWith a classify respondAt) "/v1/hanmoto/check"
  _ <- call (metricsMiddlewareWith a classify respondAt) "/escaped"
  _ <- call (metricsMiddleware a respondAt) "/v1/check"
  _ <- call (metricsMiddleware a respondAt) "/v1/unrecognized-123"
  cache <- newIORef (CacheStats 1 2 3 4)
  let scrapeA = metricsRoute a [("fixture", readIORef cache)] respondAt
  first <- call scrapeA "/metrics"
  simpleStatus first @?= status200
  lookup "Content-Type" (simpleHeaders first) @?= Just "text/plain; version=0.0.4; charset=utf-8"
  let firstBody = Lazy.lines (simpleBody first)
  forM_
    [ "en_http_requests_total{path=\"hanmoto/check\",status=\"2xx\"} 1",
      "en_http_requests_total{path=\"check\",status=\"2xx\"} 1",
      "en_http_requests_total{path=\"other\",status=\"4xx\"} 1",
      "en_http_requests_total{path=\"quote\\\"slash\\\\newline\\n\",status=\"2xx\"} 1",
      "en_http_request_duration_seconds_bucket{path=\"check\",status=\"2xx\",le=\"+Inf\"} 1",
      "en_http_request_duration_seconds_count{path=\"check\",status=\"2xx\"} 1"
    ]
    \line -> assertBool (Lazy.unpack line) (line `elem` firstBody)
  writeIORef cache (CacheStats 8 9 10 11)
  second <- call scrapeA "/metrics"
  forM_ [("hits", "8"), ("misses", "9"), ("inserts", "10"), ("evictions", "11")] \(name, value) ->
    assertBool (Lazy.unpack name) (("en_cache_" <> name <> "_total{cache=\"fixture\"} " <> value) `elem` Lazy.lines (simpleBody second))
  separate <- call (metricsRoute b [] respondAt) "/metrics"
  assertBool "the second registry has no samples" (all (Lazy.isPrefixOf "#") (Lazy.lines (simpleBody separate)))
  forwarded <- runSession (request (setPath defaultRequest {requestMethod = methodPost} "/metrics")) (metricsRoute a [] respondAt)
  simpleBody forwarded @?= ""

testRoutes :: IO ()
testRoutes =
  case Aeson.toJSON enOpenApi of
    Aeson.Object document | Just (Aeson.Object paths) <- KeyMap.lookup "paths" document -> do
      let expected =
            Map.fromList
              [ ("/health/live", "health"),
                ("/health/ready", "health"),
                ("/metrics", "metrics"),
                ("/v1/openapi.json", "openapi.json"),
                ("/v1/check", "check"),
                ("/v1/batch-check", "batch-check"),
                ("/v1/explain-check", "explain-check"),
                ("/v1/lookup", "lookup"),
                ("/v1/lookup-subjects", "lookup-subjects"),
                ("/v1/watch", "watch"),
                ("/v1/grants", "grants"),
                ("/v1/schema", "schema"),
                ("/v1/schema/model", "schema"),
                ("/v1/expand", "expand"),
                ("/v1/relationships", "relationships"),
                ("/v1/relationships/query", "relationships"),
                ("/v1/relationships/delete", "relationships"),
                ("/v1/relationships/delete-by-filter", "relationships")
              ]
      forM_ ("/metrics" : "/v1/openapi.json" : map Key.toText (KeyMap.keys paths)) \path ->
        Just (pathGroup (setPath defaultRequest (encodeUtf8 path))) @?= Map.lookup path expected
    _ -> assertFailure "OpenAPI has no paths"

type Effects = '[ConsistencyStore, TupleStore, Error EnError, IOE]

testEngine :: IO ()
testEngine = do
  a <- newMetrics
  b <- newMetrics
  schema <- either (fail . show) pure (parseSchema schemaSource >>= validateSchema)
  now <- getCurrentTime
  let graph = compile schema
      active = ActiveSchema graph schema schemaSource "test" now
  world <- newInMemoryWorld
  _ <- runWorld world (writeTuples [Tuple document (RelationName "viewer") alice Nothing]) >>= either (fail . show) pure
  unwrapped <- exercise world active id
  wrapped <- exercise world active (instrumentEnv a)
  wrapped @?= unwrapped
  observations <- newIORef []
  observedMetrics <- newMetrics
  let observe objectType permission result = modifyIORef' observations ((objectType, permission, result) :)
  observed <- exercise world active (instrumentEnvWith observe observedMetrics)
  observed @?= unwrapped
  labels <- reverse <$> readIORef observations
  labels
    @?= replicate 2 ("document", "view", "allowed")
      <> replicate 2 ("document", "view", "ok")
      <> replicate 2 ("document", "view", "error")
      <> replicate 2048 ("unknown", "unknown", "error")
      <> [("document", "new_access", "allowed")]
  let (counts, _, _, _, _, _) = wrapped
  let (_, probeReads, checkCalls) = counts
  probeReads @?= 1
  checkCalls @?= 4
  source <- call (metricsRoute a [] respondAt) "/metrics"
  let samples = Lazy.lines (simpleBody source)
  forM_
    [ "en_engine_results_total{operation=\"check\",object_type=\"document\",permission=\"view\",result=\"allowed\"} 2",
      "en_engine_results_total{operation=\"check\",object_type=\"document\",permission=\"view\",result=\"error\"} 2",
      "en_engine_duration_seconds_bucket{operation=\"check\",object_type=\"document\",permission=\"view\",le=\"+Inf\"} 4",
      "en_engine_duration_seconds_count{operation=\"check\",object_type=\"document\",permission=\"view\"} 4",
      "en_engine_results_total{operation=\"lookup\",object_type=\"document\",permission=\"view\",result=\"ok\"} 1",
      "en_engine_results_total{operation=\"lookup_subjects\",object_type=\"document\",permission=\"view\",result=\"ok\"} 1",
      "en_engine_results_total{operation=\"check\",object_type=\"unknown\",permission=\"unknown\",result=\"error\"} 2048",
      "en_engine_results_total{operation=\"check\",object_type=\"document\",permission=\"new_access\",result=\"allowed\"} 1"
    ]
    \line -> assertBool (Lazy.unpack line) (line `elem` samples)
  forM_ ["private-document", "private-subject", "invented", "fixture database failure", "fixture IO failure"] \value ->
    assertBool ("redacts " <> Lazy.unpack value) (not (any (isInfixOf (Lazy.unpack value) . Lazy.unpack) samples))
  emptyScrape <- call (metricsRoute b [] respondAt) "/metrics"
  assertBool "separate registry stays empty after engine calls" (all (Lazy.isPrefixOf "#") (Lazy.lines (simpleBody emptyScrape)))
  where
    exercise world active wrap = do
      cache <- newCache (CacheConfig True 10)
      storeReadCount <- newIORef 0
      calls <- newIORef 0
      let run :: ActiveSchema -> Eff Effects a -> IO (Either EnError a)
          run _ action =
            runWorld world (countReads storeReadCount (cachedTupleStore cache action))
          env =
            wrap $
              Env
                { runPorts = run,
                  readActiveSchema = pure active,
                  checkOperation = \requestGraph consistency context subject permission object -> do
                    liftIO (modifyIORef' calls (+ 1))
                    case subject of
                      SubjectId (ObjectRef _ "io-failure") -> liftIO (ioError (userError "fixture IO failure"))
                      SubjectId (ObjectRef _ "store-failure") -> throwError (StoreError "fixture database failure")
                      _ -> Check.check requestGraph consistency context subject permission object,
                  grantGenerationOperation = const (pure Nothing),
                  lookupWithDeadlineOperation = Lookup.lookupWithDeadline,
                  lookupSubjectsWithDeadlineOperation = LookupSubjects.lookupSubjectsWithDeadline,
                  watchOperation = watchUnsupported,
                  budget = defaultEvaluationBudget,
                  maxBatchSize = 10,
                  deadlineDefaultMillis = 3000,
                  deadlineMaxMillis = 30000,
                  mint = Nothing
                }
          graph = active ^. #graph
          check g subject permission = runPorts env active (checkOperation env g FullyConsistent emptyContext subject permission document)
          validCheck = check graph alice (RelationName "view")
          lookupObjects = Lookup.LookupRequest alice (RelationName "view") (ObjectType "document") emptyContext (Lookup.LookupLimit 10) Nothing
          lookupPeople = LookupSubjects.LookupSubjectsRequest document (RelationName "view") (ObjectType "user") emptyContext 10 Nothing
      first <- validCheck
      firstReads <- readIORef storeReadCount
      second <- validCheck
      secondReads <- readIORef storeReadCount
      first @?= second
      firstReads @?= secondReads
      lookupResult <- runPorts env active (lookupWithDeadlineOperation env Lookup.noDeadline graph FullyConsistent lookupObjects)
      subjectsResult <- runPorts env active (lookupSubjectsWithDeadlineOperation env Lookup.noDeadline graph FullyConsistent lookupPeople)
      failure <- check graph (user "store-failure") (RelationName "view")
      failure @?= Left (StoreError "fixture database failure")
      exception <- Exception.try @Exception.IOException (check graph (user "io-failure") (RelationName "view"))
      assertBool "original IO exception escapes" (either (const True) (const False) exception)
      totalCalls <- readIORef calls
      totalReads <- readIORef storeReadCount
      forM_ [1 .. 2047 :: Int] \i ->
        void $ check graph alice (RelationName ("invented-" <> Text.pack (show i)))
      missing <- check graph alice (RelationName "new_access")
      replacement <- either (fail . show) pure (parseSchema (Text.replace "permission view = viewer" "permission view = viewer\n  permission new_access = viewer" schemaSource) >>= compileSchema)
      defined <- check replacement alice (RelationName "new_access")
      pure ((totalReads, secondReads, totalCalls), first, lookupResult, subjectsResult, missing, defined)

runWorld :: InMemoryWorld -> Eff Effects a -> IO (Either EnError a)
runWorld world = runEff . runErrorNoCallStack . runInMemoryStores world

countReads :: IORef Int -> Eff Effects a -> Eff Effects a
countReads storeReadCount = interpose \env operation -> do
  case operation of
    ReadObjectRelation {} -> bump
    ReadStartingWithUser {} -> bump
    ProbeTuples {} -> bump
    _ -> pure ()
  passthrough env operation
  where
    bump = liftIO (modifyIORef' storeReadCount (+ 1))

schemaSource :: Text
schemaSource = "object user {}\nobject document {\n  relation viewer: user\n  permission view = viewer\n}\n"

user :: Text -> Subject
user = SubjectId . ObjectRef (ObjectType "user")

alice :: Subject
alice = user "private-subject"

document :: ObjectRef
document = ObjectRef (ObjectType "document") "private-document"

emptyContext :: CaveatContext
emptyContext = CaveatContext Map.empty
