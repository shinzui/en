module Main (main) where

import Control.Concurrent.Async (mapConcurrently)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Data.ByteString qualified as BS
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as LazyByteString
import Data.ByteString.Lazy.Char8 qualified as LazyChar8
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (isInfixOf, isPrefixOf)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as Text
import Data.UUID qualified as UUID
import En.Cache (CacheStats (..))
import En.Metrics
import Middleware
import Network.HTTP.Types (hAuthorization, hWWWAuthenticate, methodGet, methodPost, status200, status401, status403)
import Network.Wai (Application, Request, Response, defaultRequest, pathInfo, rawPathInfo, requestHeaders, requestMethod, responseHeaders, responseLBS, responseStatus, responseToStream)
import Network.Wai.Internal (ResponseReceived (..))
import Observability (newRequestIdMiddleware, requestIdHeaderName, tenantSpanAttribute, tenantSpanMiddleware)
import OpenTelemetry.Attributes (lookupAttribute, toAttribute)
import OpenTelemetry.Context qualified as Context
import OpenTelemetry.Instrumentation.Wai (newOpenTelemetryWaiMiddleware', requestContext)
import OpenTelemetry.Metric.Core (getMeter, noopMeterProvider)
import OpenTelemetry.Processor.Span (FlushResult (..), ShutdownResult (..), SpanProcessor (..))
import OpenTelemetry.Trace.Core (createTracerProvider, emptyTracerProviderOptions, spanGetAttributes)
import Test.Tasty (TestTree, defaultMain, testGroup)
import Test.Tasty.HUnit (assertBool, assertEqual, testCase, (@?=))

main :: IO ()
main =
  defaultMain $
    testGroup
      "en-server middleware"
      [ testCase "request IDs survive validation and remain unique UUIDv4s across concurrent refills" do
          middleware <- newRequestIdMiddleware
          let echo request respond = respond (responseLBS status200 (filter ((== requestIdHeaderName) . fst) (requestHeaders request)) "")
              requestId values = do
                response <- run (middleware echo) (defaultRequest {requestHeaders = [(requestIdHeaderName, v) | v <- values]})
                case [value | (name, value) <- responseHeaders response, name == requestIdHeaderName] of
                  [outbound, inbound] -> (inbound @?= outbound) >> pure inbound
                  _ -> fail "expected the response header and exactly one forwarded request ID"
          requestId ["proxy-key", "ignored"] >>= (@?= "proxy-key")
          let invalid = [[], [""], ["has space"], [BS.replicate 129 65], ["bad\r\n"]]
          ids <- mapConcurrently requestId (take 768 (cycle invalid))
          Set.size (Set.fromList ids) @?= length ids
          mapM_
            ( \value -> do
                assertBool "generated ID parses as a UUID" (UUID.fromASCIIBytes value /= Nothing)
                BS.index value 14 @?= 52
                assertBool "standard variant" (BS.index value 19 `BS.elem` "89ab")
            )
            ids,
        credentialCarrierTests,
        testGroup
          "read-only route classification"
          [ testCase "query, watch, check and explanation pass with a read-only key" $
              mapM_ (\path -> statusAt path >>= (@?= status200)) [["v1", "relationships", "query"], ["v1", "watch"], ["v1", "check"], ["v1", "explain-check"]],
            testCase "write, delete, delete-by-filter, and unknown relationship POST remain forbidden" $
              mapM_ (\path -> statusAt path >>= (@?= status403)) [["v1", "relationships"], ["v1", "relationships", "delete"], ["v1", "relationships", "delete-by-filter"], ["v1", "relationships", "future-write"]]
          ],
        testGroup
          "an operator scrape key"
          [ testCase "may GET /metrics" do
              status <- responseStatus <$> run (scrapeOnly ok) (defaultRequest {pathInfo = ["metrics"], requestMethod = methodGet})
              status @?= status200,
            testCase "may call nothing else, reads included" $
              mapM_
                ( \(method, path) -> do
                    status <- responseStatus <$> run (scrapeOnly ok) (defaultRequest {pathInfo = path, requestMethod = method})
                    assertEqual (show (method, path)) status403 status
                )
                [("POST", ["v1", "check"]), ("GET", ["v1", "schema"]), ("POST", ["v1", "relationships"]), ("POST", ["metrics"])]
          ],
        testGroup
          "tenant identity"
          [ testCase "the tenant is an attribute of the request's server span" do
              let processor =
                    SpanProcessor
                      { spanProcessorOnStart = \_ _ -> pure (),
                        spanProcessorOnEnd = \_ -> pure (),
                        spanProcessorShutdown = pure ShutdownSuccess,
                        spanProcessorForceFlush = pure FlushSuccess
                      }
              provider <- createTracerProvider [processor] emptyTracerProviderOptions
              meter <- getMeter noopMeterProvider "en-server-test"
              telemetry <- newOpenTelemetryWaiMiddleware' provider meter
              seen <- newEmptyMVar
              let inner request respond = do
                    attribute <- case requestContext request >>= Context.lookupSpan of
                      Nothing -> pure Nothing
                      Just span' -> (`lookupAttribute` tenantSpanAttribute) <$> spanGetAttributes span'
                    putMVar seen attribute
                    respond (responseLBS status200 [] "")
              _ <- run (telemetry (tenantSpanMiddleware "alpha" inner)) defaultRequest
              attribute <- takeMVar seen
              attribute @?= Just (toAttribute ("alpha" :: Text)),
            testCase "without telemetry there is no span and the request passes" do
              status <- responseStatus <$> run (tenantSpanMiddleware "alpha" ok) defaultRequest
              status @?= status200
          ],
        testGroup
          "metrics rendering"
          [ testCase "legacy mode: no tenant label and no availability family" do
              registry <- newMetrics
              rendered <- scrape (metricsRoute registry [("decision", pure stats)]) registry
              assertBool "no tenant label" (not ("tenant=" `isInfixOf` rendered))
              assertBool "no availability family" (not ("en_tenant_available" `isInfixOf` rendered))
              assertBool "cache sample" ("en_cache_hits_total{cache=\"decision\"} 3\n" `isInfixOf` rendered),
            testCase "every tenant's samples under one header per family, tenant last" do
              alpha <- newMetrics
              beta <- newMetrics
              alphaUp <- newIORef True
              let sources =
                    [ Source {tenant = Just "alpha", metrics = alpha, caches = pure [("decision", stats)], available = Just (readIORef alphaUp)},
                      Source {tenant = Just "beta", metrics = beta, caches = pure [], available = Just (pure False)}
                    ]
              rendered <- scrape (scrapeRoute sources) alpha
              let headers = filter ("# TYPE " `isPrefixOf`) (lines rendered)
              assertEqual "each family declared once" (length headers) (length (dedupe headers))
              assertBool "alpha's request sample" ("en_http_requests_total{path=\"check\",status=\"2xx\",tenant=\"alpha\"} 1\n" `isInfixOf` rendered)
              assertBool "no beta request sample" (not ("status=\"2xx\",tenant=\"beta\"" `isInfixOf` rendered))
              assertBool "alpha's cache sample" ("en_cache_hits_total{cache=\"decision\",tenant=\"alpha\"} 3\n" `isInfixOf` rendered)
              assertBool "gauge type" ("# TYPE en_tenant_available gauge\n" `isInfixOf` rendered)
              assertBool "alpha available" ("en_tenant_available{tenant=\"alpha\"} 1\n" `isInfixOf` rendered)
              assertBool "beta unavailable" ("en_tenant_available{tenant=\"beta\"} 0\n" `isInfixOf` rendered)
          ]
      ]
  where
    ok :: Application
    ok _ respond = respond (responseLBS status200 [] "")

    stats = CacheStats {hits = 3, misses = 1, inserts = 1, evictions = 0}

    statusAt path = do
      let app = authMiddleware (AuthKeys [ApiKey "reader" "test-only-key" ReadOnly]) ok
      responseStatus <$> run app (defaultRequest {pathInfo = path, requestMethod = "POST", requestHeaders = [(hAuthorization, "Bearer test-only-key")]})

    -- Count one request through the recorder, then scrape.
    scrape route registry = do
      _ <- run (metricsMiddleware registry (route ok)) (defaultRequest {pathInfo = ["v1", "check"]})
      response <- run (metricsMiddleware registry (route ok)) (defaultRequest {pathInfo = ["metrics"], requestMethod = methodGet})
      Text.unpack . Text.decodeUtf8 . LazyByteString.toStrict <$> body response

    dedupe = foldr (\x seen -> if x `elem` seen then seen else x : seen) []

credentialCarrierTests :: TestTree
credentialCarrierTests =
  testGroup
    "credential carriers"
    [ testGroup "legacy" (carrierCases legacy "alpha:none"),
      testGroup
        "tenant"
        ( carrierCases tenant "probes"
            <> [ testCase "the API-key header selects beta" $
                   run tenant (schema [apiKey betaSecret]) >>= expectOK "beta:beta-writer",
                 testCase "keys belonging to different tenants are refused" $
                   expectRefused tenant [bearer writerSecret, apiKey betaSecret]
               ]
        )
    ]
  where
    writerSecret = "writer-secret-0123456789"
    readerSecret = "reader-secret-0123456789"
    betaSecret = "beta-writer-secret-0123456789"
    writer = ApiKey "writer" writerSecret ReadWrite
    reader = ApiKey "reader" readerSecret ReadOnly
    betaWriter = ApiKey "beta-writer" betaSecret ReadWrite
    legacy = authMiddleware (AuthKeys [writer, reader]) (inner "alpha")
    tenant =
      tenantAuthMiddleware
        (\_ respond -> respond (responseLBS status200 [] "probes"))
        [TenantRoute writer (inner "alpha"), TenantRoute reader (inner "alpha"), TenantRoute betaWriter (inner "beta")]

    inner label request respond =
      respond $ responseLBS status200 [] (label <> ":" <> callers)
      where
        callers = case [LazyByteString.fromStrict value | (name, value) <- requestHeaders request, name == "X-En-Caller"] of
          [] -> "none"
          values -> LazyChar8.intercalate "," values

    bearer secret = (hAuthorization, "Bearer " <> secret)
    apiKey secret = ("x-en-api-key", secret)
    schema headers = defaultRequest {rawPathInfo = "/v1/schema", pathInfo = ["v1", "schema"], requestHeaders = headers}
    write headers =
      defaultRequest
        { rawPathInfo = "/v1/relationships",
          pathInfo = ["v1", "relationships"],
          requestMethod = methodPost,
          requestHeaders = headers
        }

    responseParts response = do
      payload <- body response
      pure (responseStatus response, responseHeaders response, payload)
    expectOK expected response = do
      responseStatus response @?= status200
      body response >>= (@?= expected)
    expectRefused app headers = do
      actual <- run app (schema headers) >>= responseParts
      missing <- run app (schema []) >>= responseParts
      actual @?= missing

    carrierCases app probeBody =
      [ testCase "writer read has the verified caller with either header" do
          let forged = [("X-En-Caller", "impostor"), ("X-En-Caller", "other")]
          actual <- sameResponse app schema writerSecret forged
          expectOK "alpha:writer" actual,
        testCase "reader read has the verified caller with either header" do
          actual <- sameResponse app schema readerSecret []
          expectOK "alpha:reader" actual,
        testCase "reader cannot write with either header" do
          actual <- sameResponse app write readerSecret []
          responseStatus actual @?= status403
          payload <- body actual
          assertBool "permission_denied problem" ("permission_denied" `isInfixOf` LazyChar8.unpack payload),
        testCase "unknown keys receive the same problem and challenge as a missing key" do
          let unknown = "unknown-secret-0123456789"
          missing <- run app (schema [])
          responseStatus missing @?= status401
          lookup hWWWAuthenticate (responseHeaders missing) @?= Just "Bearer"
          payload <- body missing
          assertBool "unauthenticated problem" ("unauthenticated" `isInfixOf` LazyChar8.unpack payload)
          expectRefused app [bearer unknown]
          expectRefused app [apiKey unknown],
        testCase "an empty API-key header is refused" $
          expectRefused app [apiKey ""],
        testCase "both headers may carry the same key" $
          run app (schema [bearer writerSecret, apiKey writerSecret]) >>= expectOK "alpha:writer",
        testCase "conflicting keys are refused in either carrier" do
          expectRefused app [bearer writerSecret, apiKey readerSecret]
          expectRefused app [bearer readerSecret, apiKey writerSecret],
        testCase "a valid API key cannot rescue malformed Authorization" $
          expectRefused app [apiKey writerSecret, (hAuthorization, "Basic d3JpdGVy")],
        testCase "duplicate API-key headers must agree" do
          run app (schema [apiKey writerSecret, apiKey writerSecret]) >>= expectOK "alpha:writer"
          expectRefused app [apiKey writerSecret, apiKey readerSecret],
        testCase "duplicate Authorization headers must parse and agree" do
          run app (schema [bearer writerSecret, bearer writerSecret]) >>= expectOK "alpha:writer"
          expectRefused app [bearer writerSecret, bearer readerSecret]
          expectRefused app [bearer writerSecret, (hAuthorization, "Bearer")],
        testCase "the liveness probe needs no credential" $
          run app (defaultRequest {rawPathInfo = "/health/live", pathInfo = ["health", "live"]}) >>= expectOK probeBody
      ]

    sameResponse app request secret extraHeaders = do
      fromBearer <- run app (request (bearer secret : extraHeaders)) >>= responseParts
      fromApiKey <- run app (request (apiKey secret : extraHeaders))
      responseParts fromApiKey >>= (@?= fromBearer)
      pure fromApiKey

run :: Application -> Request -> IO Response
run app request = do
  result <- newEmptyMVar
  _ <- app request (\response -> putMVar result response >> pure ResponseReceived)
  takeMVar result

body :: Response -> IO LazyByteString.ByteString
body response = do
  let (_, _, withBody) = responseToStream response
  chunks <- newIORef mempty
  withBody \stream -> stream (\chunk -> modifyIORef' chunks (<> chunk)) (pure ())
  toLazyByteString <$> readIORef chunks
