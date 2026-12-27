{-# LANGUAGE OverloadedLists #-}

-- | OpenTelemetry spans owned by the standalone host.
module Tracing (StoreTracing (..), tracedTupleStore, recordOperationSpan, withCompletedReads, captureStoreRead) where

import Control.Concurrent.Thread.Storage (getCurrentThreadId)
import Data.Generics.Labels ()
import Data.IORef (IORef, atomicModifyIORef', newIORef, readIORef)
import Effectful (Eff, IOE, (:>))
import Effectful.Dispatch.Dynamic (interpose, passthrough)
import Effectful.Exception (bracket, finally, mask, onException)
import En.Effect.TupleStore (TuplePage (..), TupleStore (..), UsersetQuery (..))
import En.Prelude
import En.Schema (ObjectType (..), RelationName (..))
import OpenTelemetry.Context qualified as OTel.Context
import OpenTelemetry.Context.ThreadLocal (getContext)
import OpenTelemetry.Trace.Core qualified as OTel
import StoreSpan (CompletedRead (..), ReadOutcome (..), StorePublisher (..), StoreReadName (..))

data StoreTracing = StoreTracing !OTel.Tracer !(Maybe StorePublisher)

withCompletedReads :: (IOE :> es) => StorePublisher -> Eff es a -> (IORef [CompletedRead] -> Eff es a) -> Eff es a
withCompletedReads (StorePublisher submit) plain traced =
  withRequestSpan plain \_ parent -> do
    context <- OTel.getSpanContext parent
    if OTel.isSampled (OTel.traceFlags context)
      then do
        completed <- liftIO (newIORef [])
        traced completed `finally` liftIO (readIORef completed >>= submit context)
      else plain

captureStoreRead :: forall es localEs a. (IOE :> es) => IORef [CompletedRead] -> TupleStore (Eff localEs) a -> Eff es a -> Eff es a
captureStoreRead entries operation readStore = case operation of
  ProbeTuples _ object relation _ -> record Probe (object ^. #objectType) relation length
  ReadObjectRelation _ object relation _ _ -> record ReadRelation (object ^. #objectType) relation countRows
  ReadStartingWithUser _ UsersetQuery {queryType, queryRelation} -> record ReadReverse queryType queryRelation countRows
  _ -> readStore
  where
    countRows TuplePage {rows} = length rows
    record :: StoreReadName -> ObjectType -> RelationName -> (a -> Int) -> Eff es a
    record name (ObjectType objectType) (RelationName relation) count = mask \restore -> do
      thread <- liftIO getCurrentThreadId
      start <- OTel.getTimestamp
      let finish outcome = do
            end <- OTel.getTimestamp
            -- Force the count here so the queue cannot retain the query result.
            let !entry = CompletedRead name objectType relation thread start end outcome
            liftIO (atomicModifyIORef' entries (\spans -> (entry : spans, ())))
      result <- restore readStore `onException` finish ReadFailed
      finish (RowsRead (count result))
      pure result

-- | Install immediately above the PostgreSQL interpreter so cached reads do
-- not reach it. A read outside a recording request has no span to attach to.
tracedTupleStore :: forall es a. (TupleStore :> es, IOE :> es) => OTel.Tracer -> Eff es a -> Eff es a
tracedTupleStore tracer action =
  withRequestSpan action \context _ ->
    interpose
      ( \env operation ->
          let forward = passthrough env operation
           in case operation of
                ProbeTuples _ object relation _ ->
                  traceRead context "en.store.probe" (object ^. #objectType) relation length forward
                ReadObjectRelation _ object relation _ _ ->
                  traceRead context "en.store.read_relation" (object ^. #objectType) relation countRows forward
                ReadStartingWithUser _ UsersetQuery {queryType, queryRelation} ->
                  traceRead context "en.store.read_reverse" queryType queryRelation countRows forward
                _ -> forward
      )
      action
  where
    countRows TuplePage {rows} = length rows

    -- These are leaf spans. The parent context is captured once for the whole
    -- store run. End each span on all exits and report a fixed failure status
    -- because a database exception can contain bound query values.
    traceRead :: OTel.Context.Context -> Text -> ObjectType -> RelationName -> (b -> Int) -> Eff es b -> Eff es b
    traceRead context name (ObjectType objectType) (RelationName relation) count readStore =
      bracket (OTel.createSpanWithoutCallStack tracer context name arguments) (`OTel.endSpan` Nothing) \span' -> do
        result <- readStore `onException` OTel.setStatus span' (OTel.Error "store read failed")
        OTel.addAttribute span' "en.rows" (count result)
        pure result
      where
        arguments =
          OTel.defaultSpanArguments
            { OTel.kind = OTel.Client,
              OTel.attributes =
                [ ("db.system.name", OTel.toAttribute ("postgresql" :: Text)),
                  ("en.object_type", OTel.toAttribute objectType),
                  ("en.relation", OTel.toAttribute relation)
                ]
            }

-- The metrics wrapper supplies the bounded labels once per operation.
recordOperationSpan :: Text -> Text -> Text -> IO ()
recordOperationSpan typeLabel permissionLabel result =
  withRequestSpan (pure ()) \_ span' ->
    OTel.addAttributes
      span'
      [ ("en.object_type", OTel.toAttribute typeLabel),
        ("en.permission", OTel.toAttribute permissionLabel),
        ("en.result", OTel.toAttribute result)
      ]

withRequestSpan :: (MonadIO m) => m a -> (OTel.Context.Context -> OTel.Span -> m a) -> m a
withRequestSpan action traced = do
  context <- getContext
  case OTel.Context.lookupSpan context of
    Nothing -> action
    Just span' -> do
      recording <- OTel.isRecording span'
      if recording then traced context span' else action
