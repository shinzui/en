{-# LANGUAGE MultilineStrings #-}

module TracingSpec (tracingTest) where

import Control.Exception (bracket)
import Control.Monad (forM, forM_, unless, void)
import Data.ByteString qualified as Bytes
import Data.Either (isLeft)
import Data.HashMap.Strict qualified as HashMap
import Data.IORef (IORef, modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (nub, sort, sortOn)
import Data.ProtoLens.Encoding (decodeMessage)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Vector qualified as Vector
import Effectful (Eff, IOE, runEff)
import Effectful.Error.Static (Error, runErrorNoCallStack)
import En.Cache (CacheConfig (..), CacheStats (..), cacheStats, newCache)
import En.Effect.CachedTupleStore (cachedTupleStore)
import En.Effect.TupleStore (StoreCursor (..), TupleStore, UsersetQuery (..), headRevision, probeTuples, readObjectRelation, readStartingWithUser)
import En.Error (EnError)
import En.Postgres.Database (Database, runDatabaseConnection)
import En.Postgres.Revision (ConsistencyConfig (..))
import En.Postgres.TupleStore (runTupleStorePostgres, runTupleStorePostgresObserved)
import En.Revision (DatastoreId (..), Revision (..), SchemaHash (..))
import En.Schema (ObjectType (..), RelationName (..))
import En.Tuple (ObjectRef (..), Subject (..))
import Hasql.Connection qualified as Connection
import Hasql.Connection.Settings qualified as Settings
import Lens.Micro (over, set, (^.))
import Network.HTTP.Types (status200, status503)
import Network.Wai (defaultRequest, responseLBS)
import Network.Wai.Internal (ResponseReceived (..))
import OpenTelemetry.Attributes (emptyAttributes, lookupAttribute, toAttribute)
import OpenTelemetry.Context.ThreadLocal (getContext)
import OpenTelemetry.Exporter.OTLP.Span (immutableSpansToProtobuf)
import OpenTelemetry.Instrumentation.Wai (newOpenTelemetryWaiMiddleware')
import OpenTelemetry.Metric.Core (getMeter, noopMeterProvider)
import OpenTelemetry.Processor.Span (FlushResult (..), ShutdownResult (..), SpanProcessor (..))
import OpenTelemetry.Trace.Core qualified as OTel
import OpenTelemetry.Trace.Id.Generator.Default (defaultIdGenerator)
import OpenTelemetry.Util (appendOnlyBoundedCollectionSize)
import Proto.Opentelemetry.Proto.Collector.Trace.V1.TraceService (ExportTraceServiceRequest)
import Proto.Opentelemetry.Proto.Common.V1.Common_Fields qualified as Common
import Proto.Opentelemetry.Proto.Trace.V1.Trace_Fields qualified as Wire
import ServerHarness (createMigratedDatabase, runDatabaseScript, withPostgres)
import StoreSpan (CompletedRead (..), ReadOutcome (..), StorePublisher (..), storeReadName)
import Test.Tasty (TestTree)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))
import TraceEncoding (encodeCompletedRequest, encodeTraceRequest)
import Tracing (captureStoreRead, tracedTupleStore, withCompletedReads)

tracingTest :: TestTree
tracingTest = testCase "PostgreSQL tracing records uncached reads and sanitizes failures" $
  withPostgres \postgres -> do
    url <- createMigratedDatabase postgres "tracing"
    runDatabaseScript
      url
      """
      INSERT INTO relation_tuple (object_type, object_id, relation, subject_type, subject_id, created_xid)
      VALUES ('document', 'private-document', 'viewer', 'user', 'private-user', pg_current_xact_id());
      """
    bracket (Connection.acquire (Settings.connectionString url) >>= either (fail . show) pure) Connection.release \connection -> do
      spans <- newIORef []
      let processor =
            SpanProcessor
              { spanProcessorOnStart = \_ _ -> pure (),
                spanProcessorOnEnd = \span' -> modifyIORef' spans (span' :),
                spanProcessorShutdown = pure ShutdownSuccess,
                spanProcessorForceFlush = pure FlushSuccess
              }
          config = ConsistencyConfig (DatastoreId "trace-test") (SchemaHash "trace-test") "1 day"
          object = ObjectRef (ObjectType "document") "private-document"
          subject = SubjectId (ObjectRef (ObjectType "user") "private-user")
          relation = RelationName "viewer"
          query = UsersetQuery (ObjectType "document") relation [subject] 10 Nothing
          runStore :: Eff '[TupleStore, Error EnError, Database, IOE] a -> IO (Either EnError a)
          runStore action = runEff $ runDatabaseConnection connection $ runErrorNoCallStack $ runTupleStorePostgres config action
      provider <- OTel.createTracerProvider [processor] OTel.emptyTracerProviderOptions {OTel.tracerProviderOptionsIdGenerator = defaultIdGenerator}
      meter <- getMeter noopMeterProvider "en-test"
      telemetry <- newOpenTelemetryWaiMiddleware' provider meter
      let tracer = OTel.makeTracer provider (OTel.InstrumentationLibrary "en-test" "" "" emptyAttributes) OTel.tracerOptions
          runTraced :: Eff '[TupleStore, Error EnError, Database, IOE] a -> IO (Either EnError a)
          runTraced action = runStore (tracedTupleStore tracer action)
      revision <- runStore headRevision >>= either (fail . show) pure
      let readStore =
            (,,)
              <$> probeTuples revision object relation [subject]
              <*> readObjectRelation revision object relation 10 Nothing
              <*> readStartingWithUser revision query
      plainCache <- newCache (CacheConfig True 32)
      tracedCache <- newCache (CacheConfig True 32)
      let plain = runStore (cachedTupleStore plainCache readStore)
          traced = runTraced (cachedTupleStore tracedCache readStore)
      expected <- plain >>= either (fail . show) pure
      let request = telemetry (\_ respond -> traced >>= (@?= Right expected) >> respond (responseLBS status200 [] "")) defaultRequest (const (pure ResponseReceived))
      void request
      captured <- readIORef spans
      verifyCodec captured
      case captured of
        root : children -> do
          OTel.spanKind root @?= OTel.Server
          names <- forM children \child -> do
            OTel.spanKind child @?= OTel.Client
            parent <- traverse OTel.getSpanContext (OTel.spanParent child)
            parent @?= Just (OTel.spanContext root)
            body <- readIORef (OTel.spanHot child)
            let attrs = OTel.hotAttributes body
                hasAttribute :: (OTel.ToAttribute value) => Text -> value -> IO ()
                hasAttribute name value = lookupAttribute attrs name @?= Just (toAttribute value)
            hasAttribute "db.system.name" ("postgresql" :: Text)
            hasAttribute "en.object_type" ("document" :: Text)
            hasAttribute "en.relation" ("viewer" :: Text)
            hasAttribute "en.rows" (1 :: Int)
            assertBool "tuple identifiers stay private" $
              all (not . (`Text.isInfixOf` Text.pack (show attrs))) ["private-user", "private-document"]
            pure (OTel.hotName body)
          sort names @?= ["en.store.probe", "en.store.read_relation", "en.store.read_reverse"]
        [] -> assertFailure "the request did not produce a server span"
      writeIORef spans []
      void request
      cacheOnly <- readIORef spans
      map OTel.spanKind cacheOnly @?= [OTel.Server]
      plain >>= (@?= Right expected)
      traceStats <- cacheStats tracedCache
      traceStats @?= CacheStats {hits = 3, misses = 3, inserts = 3, evictions = 0}
      cacheStats plainCache >>= (@?= traceStats)

      let failedRead = probeTuples (Revision "private-invalid-snapshot") object relation [subject]
      failure <- runStore failedRead
      assertBool "the invalid snapshot fails at the store" (isLeft failure)
      writeIORef spans []
      void $
        telemetry
          ( \_ respond -> do
              runTraced failedRead >>= (@?= failure)
              respond (responseLBS status503 [] "")
          )
          defaultRequest
          (const (pure ResponseReceived))
      failureTrace <- readIORef spans
      verifyCodec failureTrace
      case failureTrace of
        [_, child] -> do
          body <- readIORef (OTel.spanHot child)
          OTel.hotName body @?= "en.store.probe"
          OTel.hotStatus body @?= OTel.Error "store read failed"
          appendOnlyBoundedCollectionSize (OTel.hotEvents body) @?= 0
          lookupAttribute (OTel.hotAttributes body) "en.rows" @?= Nothing
        _ -> assertFailure "the failed read did not produce a request span and a store span"

      do
        completed <- newIORef []
        compactCache <- newCache (CacheConfig True 32)
        let publish context entries = unless (null entries) do
              verifyCompactBatch tracer spans context (reverse entries)
              modifyIORef' completed (length entries :)
            runCompact :: Eff '[TupleStore, Error EnError, Database, IOE] a -> IO (Either EnError a)
            runCompact action = runEff $
              runDatabaseConnection connection $
                runErrorNoCallStack $
                  withCompletedReads (StorePublisher publish) (runTupleStorePostgres config action) \entries ->
                    runTupleStorePostgresObserved config Nothing (captureStoreRead entries) action
            fire test = void $ telemetry (\_ respond -> test >> respond (responseLBS status200 [] "")) defaultRequest (const (pure ResponseReceived))
            readsWithCache = cachedTupleStore compactCache readStore
        fire (runCompact readsWithCache >>= (@?= Right expected))
        readIORef completed >>= (@?= [3])
        fire (runCompact readsWithCache >>= (@?= Right expected))
        readIORef completed >>= (@?= [3])
        runCompact readStore >>= (@?= Right expected)
        readIORef completed >>= (@?= [3])
        fire (runCompact failedRead >>= (@?= failure))
        readIORef completed >>= (@?= [1, 3])
        let invalidCursor = readObjectRelation revision object relation 10 (Just (StoreCursor "private-invalid-cursor"))
        rejected <- runStore invalidCursor
        assertBool "the invalid cursor is rejected" (isLeft rejected)
        fire (runCompact invalidCursor >>= (@?= rejected))
        readIORef completed >>= (@?= [1, 1, 3])

verifyCodec :: [OTel.ImmutableSpan] -> IO ()
verifyCodec spans = do
  let scope span' = OTel.tracerName (OTel.spanTracer span')
      grouped = HashMap.fromListWith (<>) [(scope span', Vector.singleton span') | span' <- spans]
  expected <- immutableSpansToProtobuf grouped
  encoded <- encodeTraceRequest grouped
  decodeMessage encoded @?= Right expected

verifyCompactBatch :: OTel.Tracer -> IORef [OTel.ImmutableSpan] -> OTel.SpanContext -> [CompletedRead] -> IO ()
verifyCompactBatch tracer captured parent entries = do
  let library = OTel.tracerName tracer
      resources = OTel.getTracerProviderResources (OTel.getTracerTracerProvider tracer)
  bytes <- encodeCompletedRequest resources library [(parent, entry) | entry <- entries]
  decoded <- either fail pure (decodeMessage bytes :: Either String ExportTraceServiceRequest)
  context <- getContext
  writeIORef captured []
  forM_ entries \entry -> do
    let attributes =
          HashMap.fromList
            [ ("db.system.name", toAttribute ("postgresql" :: Text)),
              ("en.object_type", toAttribute (readObjectType entry)),
              ("en.relation", toAttribute (readRelation entry))
            ]
        arguments =
          OTel.defaultSpanArguments
            { OTel.kind = OTel.Client,
              OTel.attributes = attributes,
              OTel.startTime = Just (readStarted entry)
            }
    span' <- OTel.createSpanWithoutCallStack tracer context (storeReadName (readName entry)) arguments
    case readOutcome entry of
      RowsRead rows -> OTel.addAttribute span' "en.rows" rows
      ReadFailed -> OTel.setStatus span' (OTel.Error "store read failed")
    OTel.endSpan span' (Just (readEnded entry))
  expectedSpans <- Vector.fromList . reverse <$> readIORef captured
  expected <- immutableSpansToProtobuf (HashMap.singleton library expectedSpans)
  let scopes batch = concatMap (^. Wire.scopeSpans) (Vector.toList (batch ^. Wire.vec'resourceSpans))
      ids = [span' ^. Wire.spanId | scope <- scopes decoded, span' <- Vector.toList (scope ^. Wire.vec'spans)]
      normalize = over Wire.vec'resourceSpans (fmap (over Wire.scopeSpans (map normalizeScope)))
      normalizeScope = over Wire.vec'spans (fmap normalizeSpan)
      normalizeSpan = set Wire.spanId mempty . over Wire.attributes (sortOn (^. Common.key))
  length ids @?= length entries
  length (nub ids) @?= length entries
  assertBool "valid span IDs" (all (\sid -> Bytes.length sid == 8 && Bytes.any (/= 0) sid) ids)
  normalize decoded @?= normalize expected
