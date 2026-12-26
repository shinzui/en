{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE NoFieldSelectors #-}

-- | The authorized HTTP surface for a check explanation.
module En.Explain.Api
  ( ExplainRoutes (..),
    explainRoutesServer,
    ExplainCheckResponseWire (..),
    ExplainNodeWire (..),
    ExplainStepWire (..),
    StepOutcomeWire (..),
    CheckProfileWire (..),
    ReadProfileWire (..),
    explanationToWire,
    explainCheckHandler,
  )
where

import Data.Aeson (FromJSON (..), ToJSON (..), withObject, (.:), (.=))
import Data.Aeson qualified as Aeson
import Data.Generics.Labels ()
import Data.Word (Word64)
import Effectful (IOE)
import Effectful qualified
import Effectful.Error.Static (Error)
import En.Check.Api (CheckRequestWire)
import En.Effect.ConsistencyStore (ConsistencyStore)
import En.Effect.TupleStore (TupleStore)
import En.Error (EnError)
import En.Explain qualified as Explain
import En.Prelude hiding (children, (.=))
import En.Revision (ConsistencyToken (..), SchemaHash (..))
import En.Schema (CaveatName (..), ObjectType (..), RelationName (..))
import En.Servant.Problem (ProblemJSON)
import En.Servant.Response (EnResponses, EnResult, activeSchema, enHandler, engine, orInvalid)
import En.Servant.Seam (Env (..))
import En.Servant.Wire
  ( CheckDecisionWire,
    ObjectRefWire,
    consistencyFromWire,
    contextFromWire,
    decisionToWire,
    nonEmptyRelation,
    objectRefFromWire,
    objectRefToWire,
    subjectFromWire,
    unknownVariant,
  )
import En.Tuple.Api (TupleWire, tupleToWire)
import Servant (Handler, JSON, ReqBody, StdMethod (..), type (:>))
import Servant.API.Generic (type (:-))
import Servant.API.MultiVerb (MultiVerb)
import Servant.Server.Generic (AsServerT)

data ExplainRoutes mode = ExplainRoutes
  { explainCheck ::
      mode
        :- "explain-check"
          :> ReqBody '[JSON] CheckRequestWire
          :> MultiVerb 'POST '[JSON, ProblemJSON] (EnResponses "The decision, explanation and check profile" ExplainCheckResponseWire) (EnResult ExplainCheckResponseWire)
  }
  deriving stock (Generic)

type ExplainEffects es =
  (ConsistencyStore Effectful.:> es, TupleStore Effectful.:> es, Error EnError Effectful.:> es, IOE Effectful.:> es)

explainRoutesServer :: (ExplainEffects es) => Env es -> ExplainRoutes (AsServerT Handler)
explainRoutesServer env = ExplainRoutes {explainCheck = explainCheckHandler env}

data ExplainCheckResponseWire = ExplainCheckResponseWire
  { decision :: !CheckDecisionWire,
    checkedAt :: !Text,
    schemaHash :: !Text,
    truncated :: !Bool,
    tree :: !ExplainNodeWire,
    profile :: !CheckProfileWire
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

data ExplainNodeWire = ExplainNodeWire
  { step :: !ExplainStepWire,
    outcome :: !StepOutcomeWire,
    children :: ![ExplainNodeWire],
    omittedChildren :: !Int
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

data ExplainStepWire
  = ExplainRelationWire !ObjectRefWire !Text
  | ExplainStoredTuplesWire
  | ExplainTupleWire !TupleWire
  | ExplainArrowWire !Text !Text
  | ExplainUnionWire
  | ExplainIntersectionWire
  | ExplainExclusionWire
  | ExplainCaveatWire !Text
  | ExplainCycleWire !ObjectRefWire !Text
  deriving stock (Eq, Show)

instance ToJSON ExplainStepWire where
  toJSON = \case
    ExplainRelationWire object relation -> variant "relation" ["object" .= object, "relation" .= relation]
    ExplainStoredTuplesWire -> variant "storedTuples" []
    ExplainTupleWire tuple -> variant "tuple" ["tuple" .= tuple]
    ExplainArrowWire through relation -> variant "arrow" ["through" .= through, "relation" .= relation]
    ExplainUnionWire -> variant "union" []
    ExplainIntersectionWire -> variant "intersection" []
    ExplainExclusionWire -> variant "exclusion" []
    ExplainCaveatWire caveat -> variant "caveat" ["caveat" .= caveat]
    ExplainCycleWire object relation -> variant "cycle" ["object" .= object, "relation" .= relation]
    where
      variant kind fields = Aeson.object ("kind" .= (kind :: Text) : fields)

instance FromJSON ExplainStepWire where
  parseJSON = withObject "ExplainStepWire" \o -> do
    kind <- o .: "kind"
    case (kind :: Text) of
      "relation" -> ExplainRelationWire <$> o .: "object" <*> o .: "relation"
      "storedTuples" -> pure ExplainStoredTuplesWire
      "tuple" -> ExplainTupleWire <$> o .: "tuple"
      "arrow" -> ExplainArrowWire <$> o .: "through" <*> o .: "relation"
      "union" -> pure ExplainUnionWire
      "intersection" -> pure ExplainIntersectionWire
      "exclusion" -> pure ExplainExclusionWire
      "caveat" -> ExplainCaveatWire <$> o .: "caveat"
      "cycle" -> ExplainCycleWire <$> o .: "object" <*> o .: "relation"
      _ -> unknownVariant "explanation step" kind ["relation", "storedTuples", "tuple", "arrow", "union", "intersection", "exclusion", "caveat", "cycle"]

data StepOutcomeWire
  = DecidedWire !CheckDecisionWire
  | NotExploredWire !Text
  deriving stock (Eq, Show)

instance ToJSON StepOutcomeWire where
  toJSON = \case
    DecidedWire answer -> Aeson.object ["status" .= ("decided" :: Text), "decision" .= answer]
    NotExploredWire reason -> Aeson.object ["status" .= ("notExplored" :: Text), "reason" .= reason]

instance FromJSON StepOutcomeWire where
  parseJSON = withObject "StepOutcomeWire" \o -> do
    status <- o .: "status"
    case (status :: Text) of
      "decided" -> DecidedWire <$> o .: "decision"
      "notExplored" -> NotExploredWire <$> o .: "reason"
      _ -> unknownVariant "explanation outcome" status ["decided", "notExplored"]

data CheckProfileWire = CheckProfileWire
  { consistencyNanos :: !Word64,
    evaluationNanos :: !Word64,
    storeReads :: !Int,
    rowsRead :: !Int,
    reads :: ![ReadProfileWire],
    readsOmitted :: !Int
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

data ReadProfileWire = ReadProfileWire
  { operation :: !Text,
    objectType :: !Text,
    objectId :: !(Maybe Text),
    relation :: !Text,
    rows :: !Int,
    nanos :: !Word64
  }
  deriving stock (Eq, Generic, Show)
  deriving anyclass (FromJSON, ToJSON)

explanationToWire :: SchemaHash -> Explain.Explanation -> ExplainCheckResponseWire
explanationToWire (SchemaHash schemaHash) Explain.Explanation {decision, checkedAt = ConsistencyToken checkedAt, tree, truncated, profile} =
  ExplainCheckResponseWire
    { decision = decisionToWire decision,
      checkedAt,
      schemaHash,
      truncated,
      tree = nodeToWire tree,
      profile = profileToWire profile
    }
  where
    nodeToWire Explain.ExplainNode {step, outcome, children, omittedChildren} =
      ExplainNodeWire (stepToWire step) (outcomeToWire outcome) (map nodeToWire children) omittedChildren
    stepToWire = \case
      Explain.StepRelation object (RelationName relation) -> ExplainRelationWire (objectRefToWire object) relation
      Explain.StepStoredTuples -> ExplainStoredTuplesWire
      Explain.StepTuple tuple -> ExplainTupleWire (tupleToWire tuple)
      Explain.StepArrow (RelationName through) (RelationName relation) -> ExplainArrowWire through relation
      Explain.StepUnion -> ExplainUnionWire
      Explain.StepIntersection -> ExplainIntersectionWire
      Explain.StepExclusion -> ExplainExclusionWire
      Explain.StepCaveat (CaveatName caveat) -> ExplainCaveatWire caveat
      Explain.StepCycle object (RelationName relation) -> ExplainCycleWire (objectRefToWire object) relation
    outcomeToWire = \case
      Explain.Decided answer -> DecidedWire (decisionToWire answer)
      Explain.NotExplored reason -> NotExploredWire case reason of
        Explain.DepthLimit -> "depthLimit"
        Explain.NodeLimit -> "nodeLimit"
        Explain.RowLimit -> "rowLimit"
        Explain.BranchFailed _ -> "branchFailed"
    profileToWire Explain.CheckProfile {consistencyNanos, evaluationNanos, storeReads, rowsRead, reads = entries, readsOmitted} =
      CheckProfileWire consistencyNanos evaluationNanos storeReads rowsRead (map readToWire entries) readsOmitted
    readToWire Explain.ReadProfile {operation, objectType = ObjectType objectType, objectId, relation = RelationName relation, rows, nanos} =
      ReadProfileWire (operationText operation) objectType objectId relation rows nanos
    operationText = \case
      Explain.Probe -> "probe"
      Explain.ObjectRelation -> "objectRelation"
      Explain.Reverse -> "reverse"

explainCheckHandler :: (ExplainEffects es) => Env es -> CheckRequestWire -> Handler (EnResult ExplainCheckResponseWire)
explainCheckHandler env@Env {budget} request = enHandler do
  active <- activeSchema env
  consistency <- orInvalid (consistencyFromWire (request ^. #consistency))
  context <- orInvalid (contextFromWire (request ^. #context))
  subject <- orInvalid (subjectFromWire (request ^. #subject))
  object <- orInvalid (objectRefFromWire (request ^. #object))
  permission <- orInvalid (nonEmptyRelation "permission" (request ^. #permission))
  let graph = active ^. #graph
  result <- engine env active (Explain.explain budget Explain.defaultExplainLimits graph consistency context subject permission object)
  pure (explanationToWire (graph ^. #hash) result)
