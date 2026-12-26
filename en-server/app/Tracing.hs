{-# LANGUAGE OverloadedLists #-}

-- | OpenTelemetry spans owned by the standalone host.
module Tracing (tracedTupleStore, traceEnv) where

import Data.Generics.Labels ()
import Effectful (Eff, IOE, (:>))
import Effectful.Dispatch.Dynamic (interpose, passthrough)
import Effectful.Exception (bracket, onException)
import En.Effect.TupleStore (TuplePage (..), TupleStore (..), UsersetQuery (..))
import En.Lookup (LookupRequest)
import En.LookupSubjects (LookupSubjectsRequest)
import En.Metrics (checkResult, operationLabels)
import En.Prelude
import En.Reachability (ReachabilityGraph)
import En.Schema (ObjectType (..), RelationName (..))
import En.Servant.Seam (Env (..))
import OpenTelemetry.Context qualified as OTel.Context
import OpenTelemetry.Context.ThreadLocal (getContext)
import OpenTelemetry.Trace.Core qualified as OTel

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

-- | Annotate the server span with labels selected from the active schema and
-- the same result classification used by the metric wrapper.
traceEnv :: (IOE :> es) => Env es -> Env es
traceEnv env@Env {checkOperation, lookupWithDeadlineOperation, lookupSubjectsWithDeadlineOperation} =
  env
    { checkOperation = \graph consistency context subject permission object ->
        annotateOperation
          graph
          (object ^. #objectType)
          permission
          checkResult
          (checkOperation graph consistency context subject permission object),
      lookupWithDeadlineOperation = \deadline graph consistency (request :: LookupRequest) ->
        annotateOperation
          graph
          (request ^. #objectType)
          (request ^. #permission)
          (const "ok")
          (lookupWithDeadlineOperation deadline graph consistency request),
      lookupSubjectsWithDeadlineOperation = \deadline graph consistency (request :: LookupSubjectsRequest) ->
        annotateOperation
          graph
          (request ^. #object . #objectType)
          (request ^. #permission)
          (const "ok")
          (lookupSubjectsWithDeadlineOperation deadline graph consistency request)
    }

annotateOperation ::
  (IOE :> es) => ReachabilityGraph -> ObjectType -> RelationName -> (a -> Text) -> Eff es a -> Eff es a
annotateOperation graph objectType permission resultLabel action =
  withRequestSpan action \_ span' -> do
    let (typeLabel, permissionLabel) = operationLabels graph objectType permission
        record result =
          OTel.addAttributes
            span'
            [ ("en.object_type", OTel.toAttribute typeLabel),
              ("en.permission", OTel.toAttribute permissionLabel),
              ("en.result", OTel.toAttribute result)
            ]
    result <- action `onException` record ("error" :: Text)
    record (resultLabel result)
    pure result

withRequestSpan :: (IOE :> es) => Eff es a -> (OTel.Context.Context -> OTel.Span -> Eff es a) -> Eff es a
withRequestSpan action traced = do
  context <- getContext
  case OTel.Context.lookupSpan context of
    Nothing -> action
    Just span' -> do
      recording <- OTel.isRecording span'
      if recording then traced context span' else action
