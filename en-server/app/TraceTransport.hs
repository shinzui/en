-- HTTP transport adapted from the SDK's OTLP exporter (see LICENSE-OTLP).
-- Both queues use the SDK configuration, compression and retry policy.
-- mori://iand675/hs-opentelemetry/packages/hs-opentelemetry-exporter-otlp
module TraceTransport (traceExporter, newTraceSender) where

import Codec.Compression.GZip (compress)
import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Exception (SomeAsyncException (..), SomeException (..), fromException, throwIO, try)
import Data.Bits (shiftL)
import Data.ByteString (ByteString)
import Data.ByteString.Char8 qualified as C
import Data.ByteString.Lazy qualified as L
import Data.HashMap.Strict qualified as H
import Data.Maybe (fromMaybe)
import Data.Vector qualified as V
import Network.HTTP.Client
import Network.HTTP.Simple (httpBS)
import Network.HTTP.Types.Header
import Network.HTTP.Types.Status
import OpenTelemetry.Exporter.OTLP.Span (CompressionFormat (..), OTLPExporterConfig (..))
import OpenTelemetry.Exporter.Span
import OpenTelemetry.Internal.Common.Types (FlushResult (..), ShutdownResult (..))
import Text.Read (readMaybe)
import TraceEncoding (encodeTraceRequest)

defaultExporterTimeout :: Int
defaultExporterTimeout = 10_000

traceExporter :: OTLPExporterConfig -> IO SpanExporter
traceExporter conf = do
  send <- newTraceSender conf
  pure
    SpanExporter
      { spanExporterExport = \spans ->
          if all V.null (H.elems spans)
            then pure Success
            else send (encodeTraceRequest spans),
        spanExporterShutdown = pure ShutdownSuccess,
        spanExporterForceFlush = pure FlushSuccess
      }

newTraceSender :: OTLPExporterConfig -> IO (IO ByteString -> IO ExportResult)
newTraceSender conf = do
  req <- parseRequest (httpHost conf <> "/v1/traces")
  let (encodingHeaders, encoder) = httpCompression conf
  let baseReq =
        req
          { method = "POST",
            requestHeaders = encodingHeaders <> httpBaseHeaders conf req,
            responseTimeout = httpTracesResponseTimeout conf
          }
  pure $ \encode -> do
    result <- try $ exporterExportCall encoder baseReq encode
    case result of
      Left err -> case fromException err of
        Just (SomeAsyncException _) -> throwIO err
        Nothing -> pure (Failure (Just err))
      Right ok -> pure ok
  where
    retryDelay = 100_000 -- 100ms
    maxRetryCount = 5
    isRetryableStatusCode status_ =
      status_ == status408 || status_ == status429 || (statusCode status_ >= 500 && statusCode status_ < 600)
    isRetryableException = \case
      ResponseTimeout -> True
      ConnectionTimeout -> True
      ConnectionFailure _ -> True
      ConnectionClosed -> True
      _ -> False

    exporterExportCall encoder baseReq encode = do
      msg <- encode
      let req =
            baseReq
              { requestBody =
                  RequestBodyLBS $ encoder $ L.fromStrict msg
              }
      sendReq req 0
    sendReq req backoffCount = do
      eResp <- try $ httpBS req

      let exponentialBackoff =
            if backoffCount == maxRetryCount
              then pure $ Failure Nothing
              else do
                threadDelay (retryDelay `shiftL` backoffCount)
                sendReq req (backoffCount + 1)

      case eResp of
        Left (HttpExceptionRequest _req' e)
          | isRetryableException e -> exponentialBackoff
        Left err ->
          pure $ Failure $ Just $ SomeException err
        Right resp ->
          if isRetryableStatusCode (responseStatus resp)
            then case lookup hRetryAfter $ responseHeaders resp of
              Nothing -> exponentialBackoff
              Just retryAfter -> do
                case readMaybe $ C.unpack retryAfter of
                  Nothing -> exponentialBackoff
                  Just seconds -> do
                    threadDelay (seconds * 1_000_000)
                    sendReq req (backoffCount + 1)
            else
              if statusCode (responseStatus resp) >= 300
                then pure $ Failure Nothing
                else pure Success

-- |
-- Internal helper.
-- Get the HTTP `ResponseTimeout` from the `OTLPExporterConfig`.
httpTracesResponseTimeout :: OTLPExporterConfig -> ResponseTimeout
httpTracesResponseTimeout conf = case otlpTracesTimeout conf <|> otlpTimeout conf of
  Just timeoutMilli
    | timeoutMilli == 0 -> responseTimeoutNone
    | timeoutMilli >= 1 -> responseTimeoutMilli timeoutMilli
  _otherwise -> responseTimeoutMilli defaultExporterTimeout
  where
    responseTimeoutMilli :: Int -> ResponseTimeout
    responseTimeoutMilli = responseTimeoutMicro . (* 1_000)

-- |
-- Internal helper.
-- Get the HTTP host from the `OTLPExporterConfig`.
httpHost :: OTLPExporterConfig -> String
httpHost conf = fromMaybe defaultHost $ otlpTracesEndpoint conf <|> otlpEndpoint conf
  where
    defaultHost = "http://localhost:4318"

-- |
-- Internal helper.
-- The type of `L.ByteString` encoders.
type Encoder = L.ByteString -> L.ByteString

-- |
-- Internal helper.
-- Get a function that adds the compression header to the HTTP headers and a function that performs the compression.
httpCompression :: OTLPExporterConfig -> ([(HeaderName, C.ByteString)], Encoder)
httpCompression conf =
  case otlpTracesCompression conf <|> otlpCompression conf of
    Just GZip -> ([(hContentEncoding, "gzip")], compress)
    _otherwise -> ([], id)

-- |
-- Internal helper.
-- The mimetype used by HTTP/Protobuf.
httpProtobufMimeType :: C.ByteString
httpProtobufMimeType = "application/x-protobuf"

-- |
-- Internal helper.
-- Get the base HTTP headers for the request.
httpBaseHeaders :: OTLPExporterConfig -> Request -> [(HeaderName, C.ByteString)]
httpBaseHeaders conf req =
  concat
    [ [(hContentType, httpProtobufMimeType)],
      [(hAccept, httpProtobufMimeType)],
      fromMaybe [] (otlpHeaders conf),
      fromMaybe [] (otlpTracesHeaders conf),
      requestHeaders req
    ]
