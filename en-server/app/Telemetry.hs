-- | Process-scoped OpenTelemetry provider ownership for @en-server@.
--
-- The service-specific switch decides whether this process initializes telemetry at all.
-- Exporters, sampling, resources, propagation, and the collector endpoint remain configured
-- by the SDK's standard @OTEL_*@ environment variables.
module Telemetry
  ( withTelemetry,
    instrumentationLibrary,
  )
where

import Config (TelemetryConfig (..))
import Control.Exception (bracket)
import En.Prelude
import Network.Wai (Middleware)
import OpenTelemetry.Attributes qualified as Attributes
import OpenTelemetry.Exporter.OTLP.Span (loadExporterEnvironmentVariables)
import OpenTelemetry.Instrumentation.Wai (newOpenTelemetryWaiMiddleware)
import OpenTelemetry.Metric qualified as OTelMetric
import OpenTelemetry.Registry (registerSpanExporterFactory)
import OpenTelemetry.Trace qualified as OTel
import StorePublisher (withStorePublisher)
import StoreSpan (StorePublisher)
import System.Environment (lookupEnv)
import TraceTransport (traceExporter)

-- | Bracket both global providers for one server lifetime.
--
-- The WAI middleware reads the global tracer and meter providers when it is constructed,
-- so construction deliberately happens only after both providers have been installed.
-- The disabled path initializes nothing and supplies identity middleware.
withTelemetry :: TelemetryConfig -> ((Maybe OTel.TracerProvider, Middleware, Maybe StorePublisher) -> IO a) -> IO a
withTelemetry TelemetryDisabled action = action (Nothing, id, Nothing)
withTelemetry TelemetryEnabled action = do
  compact <- compactStoreExport
  bracket initializeTracer flushAndShutdownTracer $ \tracerProvider ->
    bracket
      OTelMetric.initializeGlobalMeterProvider
      (\meterProvider -> void (OTelMetric.shutdownMeterProvider meterProvider Nothing))
      ( \_meterProvider -> do
          waiMiddleware <- newOpenTelemetryWaiMiddleware
          if compact
            then withStorePublisher tracerProvider instrumentationLibrary \publisher ->
              action (Just tracerProvider, waiMiddleware, Just publisher)
            else action (Just tracerProvider, waiMiddleware, Nothing)
      )
  where
    initializeTracer = do
      registerSpanExporterFactory "otlp" (loadExporterEnvironmentVariables >>= traceExporter)
      OTel.initializeGlobalTracerProvider
    flushAndShutdownTracer tracerProvider = do
      void (OTel.forceFlushTracerProvider tracerProvider Nothing)
      void (OTel.shutdownTracerProvider tracerProvider Nothing)

-- The fast path implements the SDK's default parent-based sampling and
-- default attribute limits. Other configurations use the full SDK span path.
compactStoreExport :: IO Bool
compactStoreExport = do
  exporter <- lookupEnv "OTEL_TRACES_EXPORTER"
  sampler <- lookupEnv "OTEL_TRACES_SAMPLER"
  limits <-
    traverse
      lookupEnv
      [ "OTEL_ATTRIBUTE_COUNT_LIMIT",
        "OTEL_ATTRIBUTE_VALUE_LENGTH_LIMIT",
        "OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT",
        "OTEL_SPAN_ATTRIBUTE_VALUE_LENGTH_LIMIT"
      ]
  pure $
    exporter `elem` [Nothing, Just "otlp"]
      && sampler `elem` [Nothing, Just "parentbased_always_on"]
      && all isNothing limits

-- | The instrumentation scope used by application spans created by @en-server@.
instrumentationLibrary :: OTel.InstrumentationLibrary
instrumentationLibrary =
  OTel.InstrumentationLibrary
    { OTel.libraryName = "en-server",
      OTel.libraryVersion = "0.1.0.0",
      OTel.librarySchemaUrl = "",
      OTel.libraryAttributes = Attributes.emptyAttributes
    }
