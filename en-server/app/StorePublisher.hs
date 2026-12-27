module StorePublisher (withStorePublisher) where

import Control.Concurrent.Async (link, wait, withAsync)
import Control.Concurrent.STM (atomically, check, newTVarIO, orElse, readTVar, registerDelay, writeTVar)
import Control.Exception (finally)
import Control.Monad (unless, when)
import Data.IORef (atomicModifyIORef', newIORef)
import OpenTelemetry.Exporter.OTLP.Span (loadExporterEnvironmentVariables)
import OpenTelemetry.Exporter.Span qualified as Exporter
import OpenTelemetry.Processor.Batch.Span (BatchTimeoutConfig (..))
import OpenTelemetry.Trace qualified as OTel
import OpenTelemetry.Trace.Core qualified as Core
import StoreSpan (CompletedRead, StorePublisher (..))
import System.IO (hPutStrLn, stderr)
import System.Timeout (timeout)
import TraceEncoding (encodeCompletedRequest)
import TraceTransport (newTraceSender)

data Pending = Pending !Int ![(OTel.SpanContext, [CompletedRead])]

-- | A bounded queue for completed store reads. Submit each store run in one
-- transaction and drain the queue after the server stops accepting work.
withStorePublisher :: OTel.TracerProvider -> OTel.InstrumentationLibrary -> (StorePublisher -> IO a) -> IO a
withStorePublisher provider scope action = do
  config <- OTel.detectBatchProcessorConfig
  send <- loadExporterEnvironmentVariables >>= newTraceSender
  pending <- newTVarIO (Pending 0 [])
  closed <- newTVarIO False
  warned <- newIORef False
  let capacity = max 1 (maxQueueSize config)
      batchSize = max 1 (min capacity (maxExportBatchSize config))
      publish [] = pure ()
      publish spans = do
        let (chunk, remaining) = splitAt batchSize spans
            encode = encodeCompletedRequest (Core.getTracerProviderResources provider) scope chunk
        result <- timeout (1000 * exportTimeoutMillis config) (send encode)
        case result of
          Just Exporter.Success -> pure ()
          _ -> hPutStrLn stderr "store tracing: OTLP export failed or timed out"
        publish remaining
      worker = do
        delay <- registerDelay (1000 * scheduledDelayMillis config)
        (done, runs) <- atomically $ do
          done <- readTVar closed
          Pending count runs <- readTVar pending
          (check (done || count >= batchSize)) `orElse` (readTVar delay >>= check)
          writeTVar pending (Pending 0 [])
          pure (done, runs)
        publish [(parent, span') | (parent, spans) <- reverse runs, span' <- reverse spans]
        unless done worker
      submit _ [] = pure ()
      submit parent spans = do
        let count = length spans
        dropped <- atomically $ do
          Pending size runs <- readTVar pending
          let kept = min count (capacity - size)
          when (kept > 0) (writeTVar pending (Pending (size + kept) ((parent, take kept spans) : runs)))
          pure (kept < count)
        when dropped $ do
          alreadyWarned <- atomicModifyIORef' warned (\was -> (True, was))
          unless alreadyWarned (hPutStrLn stderr "store tracing: queue full, dropping spans")
  withAsync worker $ \thread -> do
    link thread
    action (StorePublisher submit) `finally` do
      atomically (writeTVar closed True)
      wait thread
