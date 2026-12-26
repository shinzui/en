{-# LANGUAGE NoFieldSelectors #-}

-- | An opt-in diagnostic for a single authorization decision.
module En.Explain
  ( Explanation (..),
    ExplainNode (..),
    ExplainStep (..),
    StepOutcome (..),
    NotExploredReason (..),
    ExplainLimits (..),
    defaultExplainLimits,
    CheckProfile (..),
    ReadProfile (..),
    ReadOperation (..),
    explain,
    renderExplanation,
  )
where

import Control.Exception (evaluate)
import Data.Generics.Labels ()
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (partition)
import Data.Map.Strict qualified as Map
import Data.Maybe (maybeToList)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text qualified as Text
import Data.Word (Word64)
import Effectful (Eff, IOE, (:>))
import Effectful.Dispatch.Dynamic (interpose, passthrough)
import Effectful.Error.Static (Error, catchError, throwError)
import Effectful.State.Static.Local (State, get, modify, runState)
import En.Budget (EvaluationBudget (..))
import En.Caveat (evaluateCaveat)
import En.Check (checkAtRevisionWithBudget, emptyCheckMemo)
import En.Decision (CaveatObligation (..), CheckDecision (..))
import En.Decision qualified as Decision
import En.Effect.ConsistencyStore (ConsistencyStore, ResolvedConsistency (..), mintToken, resolveConsistency)
import En.Effect.TupleStore
  ( PageState (..),
    StoreCursor,
    TuplePage (..),
    TupleStore (..),
    UsersetQuery (..),
    probeTuples,
    readObjectRelation,
    readStartingWithUser,
  )
import En.Error (EnError (..))
import En.Prelude hiding (allOf, anyOf, children, rewrite)
import En.Reachability (ReachabilityGraph (..), RelationRef (..))
import En.Revision (Consistency, ConsistencyToken, Revision)
import En.Schema (CaveatName (..), ObjectType (..), RelationName (..), Rewrite (..))
import En.Tuple (CaveatContext, CaveatPayload (..), ObjectRef (..), Subject (..), Tuple (..), TupleCaveat (..))
import GHC.Clock (getMonotonicTimeNSec)
import Text.Printf (printf)

data Explanation = Explanation
  { subject :: !Subject,
    permission :: !RelationName,
    object :: !ObjectRef,
    decision :: !CheckDecision,
    checkedAt :: !ConsistencyToken,
    tree :: !ExplainNode,
    truncated :: !Bool,
    profile :: !CheckProfile
  }
  deriving stock (Eq, Generic, Show)

data ExplainNode = ExplainNode
  { step :: !ExplainStep,
    outcome :: !StepOutcome,
    children :: ![ExplainNode],
    -- | Each unread continuation counts as one omission. The store does not
    -- return a total for a paged read.
    omittedChildren :: !Int
  }
  deriving stock (Eq, Generic, Show)

data ExplainStep
  = StepRelation !ObjectRef !RelationName
  | StepStoredTuples
  | StepTuple !Tuple
  | StepArrow !RelationName !RelationName
  | StepUnion
  | StepIntersection
  | StepExclusion
  | StepCaveat !CaveatName
  | StepCycle !ObjectRef !RelationName
  deriving stock (Eq, Generic, Show)

data StepOutcome = Decided !CheckDecision | NotExplored !NotExploredReason
  deriving stock (Eq, Show)

data NotExploredReason
  = DepthLimit
  | NodeLimit
  | RowLimit
  | BranchFailed !Text
  deriving stock (Eq, Show)

-- | Host-supplied diagnostic ceilings. HTTP callers use 'defaultExplainLimits'.
data ExplainLimits = ExplainLimits
  { maxNodes :: !Int,
    maxRows :: !Int
  }
  deriving stock (Eq, Generic, Show)

defaultExplainLimits :: ExplainLimits
defaultExplainLimits = ExplainLimits {maxNodes = 500, maxRows = 5000}

data CheckProfile = CheckProfile
  { consistencyNanos :: !Word64,
    evaluationNanos :: !Word64,
    storeReads :: !Int,
    rowsRead :: !Int,
    reads :: ![ReadProfile],
    readsOmitted :: !Int
  }
  deriving stock (Eq, Generic, Show)

data ReadProfile = ReadProfile
  { operation :: !ReadOperation,
    objectType :: !ObjectType,
    objectId :: !(Maybe Text),
    relation :: !RelationName,
    rows :: !Int,
    nanos :: !Word64
  }
  deriving stock (Eq, Generic, Show)

data ReadOperation = Probe | ObjectRelation | Reverse
  deriving stock (Eq, Show)

-- | Run the regular engine once, then build a bounded diagnostic tree at the
-- same revision. The measured check bypasses the decision cache and runs through
-- the caller's tuple store, including any tuple-read cache it installs.
explain ::
  (ConsistencyStore :> es, TupleStore :> es, Error EnError :> es, IOE :> es) =>
  EvaluationBudget ->
  ExplainLimits ->
  ReachabilityGraph ->
  Consistency ->
  CaveatContext ->
  Subject ->
  RelationName ->
  ObjectRef ->
  Eff es Explanation
explain budget limits graph consistency context subject permission object = do
  ((revision, checkedAt), consistencyNanos) <- timed do
    ResolvedConsistency {revision} <- resolveConsistency consistency
    checkedAt <- mintToken revision
    pure (revision, checkedAt)
  counter <- liftIO (newIORef (CheckProfile consistencyNanos 0 0 0 [] 0))
  (decision, evaluationNanos) <- timed $ profileReads counter do
    (result, _) <- checkAtRevisionWithBudget budget graph context revision subject permission object emptyCheckMemo
    either throwError (liftIO . evaluate) result
  measured <- liftIO (readIORef counter)
  let profile = measured {evaluationNanos, reads = reverse (measured ^. #reads)}
      question = Question budget graph revision context subject
      initial = Remaining (max 0 (limits ^. #maxNodes)) (max 0 (limits ^. #maxRows)) False
  (root, Remaining _ _ truncated) <-
    runState initial $
      explainRelation question Set.empty object permission
  -- The engine can reuse a memoized proof at a different depth. The tree
  -- follows each path on its own merits, so only the measured decision is
  -- authoritative when traversal strategies give different answers.
  let tree = case root ^. #outcome of
        Decided answer
          | not (sameDecision decision answer) ->
              root {outcome = NotExplored (BranchFailed "the diagnostic traversal could not reproduce the engine decision")}
        _ -> root
  pure Explanation {subject, permission, object, decision, checkedAt, tree, truncated, profile}

sameDecision :: CheckDecision -> CheckDecision -> Bool
sameDecision (Conditional left) (Conditional right) = Set.fromList left == Set.fromList right
sameDecision left right = left == right

timed :: (IOE :> es) => Eff es a -> Eff es (a, Word64)
timed action = do
  start <- liftIO getMonotonicTimeNSec
  result <- action
  end <- liftIO getMonotonicTimeNSec
  pure (result, end - start)

profileReads ::
  forall es a.
  (TupleStore :> es, IOE :> es) =>
  IORef CheckProfile ->
  Eff es a ->
  Eff es a
profileReads counter = interpose \env -> \case
  ProbeTuples revision obj rel subjects ->
    record Probe (obj ^. #objectType) (Just (obj ^. #objectId)) rel length (probeTuples revision obj rel subjects)
  ReadObjectRelation revision obj rel limit cursor ->
    record ObjectRelation (obj ^. #objectType) (Just (obj ^. #objectId)) rel pageRows (readObjectRelation revision obj rel limit cursor)
  ReadStartingWithUser revision query ->
    record Reverse (query ^. #queryType) Nothing (query ^. #queryRelation) pageRows (readStartingWithUser revision query)
  operation -> passthrough env operation
  where
    pageRows page = length (page ^. #rows)
    record :: ReadOperation -> ObjectType -> Maybe Text -> RelationName -> (b -> Int) -> Eff es b -> Eff es b
    record operation objectType objectId relation countRows action = do
      (result, nanos) <- timed action
      let rows = countRows result
          entry = ReadProfile {operation, objectType, objectId, relation, rows, nanos}
      liftIO $ modifyIORef' counter \(CheckProfile consistencyNanos evaluationNanos count total entries omitted) ->
        let (kept, dropped) = if count < 200 then (entry : entries, omitted) else (entries, omitted + 1)
         in CheckProfile consistencyNanos evaluationNanos (count + 1) (total + rows) kept dropped
      pure result

data Question = Question
  { budget :: !EvaluationBudget,
    graph :: !ReachabilityGraph,
    revision :: !Revision,
    context :: !CaveatContext,
    subject :: !Subject
  }
  deriving stock (Generic)

type Path = Set (ObjectRef, RelationName)

data Remaining = Remaining !Int !Int !Bool

type TreeEffects es = (State Remaining :> es, TupleStore :> es, Error EnError :> es)

markTruncated :: (State Remaining :> es) => Eff es ()
markTruncated = modify \(Remaining nodes rows _) -> Remaining nodes rows True

node :: ExplainStep -> StepOutcome -> [ExplainNode] -> Int -> ExplainNode
node = ExplainNode

-- | Reserve the parent before evaluating its children. Branch lists stop before
-- calling this on an exhausted budget. A zero-sized host budget still gets an
-- unexplored root marker.
withNode ::
  (State Remaining :> es, Error EnError :> es) =>
  ExplainStep ->
  Eff es (StepOutcome, [ExplainNode], Int) ->
  Eff es ExplainNode
withNode step action = do
  Remaining nodes _ _ <- get
  if nodes <= 0
    then do
      markTruncated
      pure (node step (NotExplored NodeLimit) [] 0)
    else do
      modify \(Remaining n r cut) -> Remaining (n - 1) r cut
      catchError @EnError
        ( do
            (outcome, children, omitted) <- action
            pure (node step outcome children omitted)
        )
        ( \_ err -> case err of
            StoreError _ -> throwError err
            _ -> pure (node step (NotExplored (BranchFailed "evaluation failed on this branch")) [] 0)
        )

leaf :: StepOutcome -> (StepOutcome, [ExplainNode], Int)
leaf outcome = (outcome, [], 0)

explainRelation :: (TreeEffects es) => Question -> Path -> ObjectRef -> RelationName -> Eff es ExplainNode
explainRelation question path object relation
  | Set.size path >= (question ^. #budget . #maxDepth) =
      withNode step (pure (leaf (NotExplored DepthLimit)))
  | Set.member (object, relation) path =
      withNode (StepCycle object relation) (pure (leaf (Decided Denied)))
  | otherwise = withNode step $
      case Map.lookup ref (question ^. #graph . #relations) of
        Nothing -> pure (leaf (NotExplored (BranchFailed ("unknown relation " <> renderRelation object relation))))
        Just definition -> do
          child <- explainRewrite question (Set.insert (object, relation) path) object relation (definition ^. #rewrite)
          -- A computed relation is already a node and may be omitted when the
          -- parent took the last slot.
          pure (singleChild child)
  where
    step = StepRelation object relation
    ref = RelationRef {objectType = object ^. #objectType, relation}

singleChild :: Maybe ExplainNode -> (StepOutcome, [ExplainNode], Int)
singleChild = \case
  Nothing -> (NotExplored NodeLimit, [], 1)
  Just child -> (child ^. #outcome, [child], 0)

ifNodeAvailable :: (State Remaining :> es) => Eff es ExplainNode -> Eff es (Maybe ExplainNode)
ifNodeAvailable action = do
  Remaining nodes _ _ <- get
  if nodes <= 0 then markTruncated >> pure Nothing else Just <$> action

explainRewrite ::
  (TreeEffects es) =>
  Question ->
  Path ->
  ObjectRef ->
  RelationName ->
  Rewrite ->
  Eff es (Maybe ExplainNode)
explainRewrite question path object current rewrite = ifNodeAvailable $
  case rewrite of
    This ->
      withNode StepStoredTuples $
        if Set.size path >= (question ^. #budget . #maxDepth)
          then pure (leaf (NotExplored DepthLimit))
          else explainStored question path object current
    ComputedUserset relation -> explainRelation question path object relation
    TupleToUserset tupleset computed -> withNode (StepArrow tupleset computed) do
      (rows, unread) <- forwardRows question object tupleset
      tupleBranches unread rows (explainTuple question path (Just computed))
    Union branches -> withNode StepUnion (rewriteBranches anyOf branches)
    Intersection branches -> withNode StepIntersection (rewriteBranches allOf branches)
    Exclusion base subtractRewrite ->
      withNode StepExclusion $
        rewriteBranches subtractFrom [base, subtractRewrite]
    Caveated name inner -> withNode (StepCaveat name) do
      child <- explainRewrite question path object current inner
      let (outcome, children, omitted) = singleChild child
      pure (gate question name (CaveatPayload Map.empty) outcome, children, omitted)
  where
    rewriteBranches combine branches = do
      (children, omitted) <- collectNodes (explainRewrite question path object current) branches
      let outcomes = map (view #outcome) children <> omittedOutcome NodeLimit omitted
      pure (combine outcomes, children, omitted)

collectNodes ::
  (a -> Eff es (Maybe ExplainNode)) ->
  [a] ->
  Eff es ([ExplainNode], Int)
collectNodes make = go []
  where
    go kept [] = pure (reverse kept, 0)
    go kept pending@(input : rest) = do
      next <- make input
      case next of
        Nothing -> pure (reverse kept, length pending)
        Just child -> go (child : kept) rest

omittedOutcome :: NotExploredReason -> Int -> [StepOutcome]
omittedOutcome reason count = [NotExplored reason | count > 0]

anyOf, allOf, subtractFrom :: [StepOutcome] -> StepOutcome
anyOf = combineOutcomes (Just Allowed) Decision.unionDecisions
allOf = combineOutcomes (Just Denied) Decision.intersectionDecisions
subtractFrom [base, subtractSide]
  | base == Decided Denied || subtractSide == Decided Allowed = Decided Denied
subtractFrom [Decided base, Decided subtractSide] = Decided (Decision.exclusionDecisions base subtractSide)
subtractFrom outcomes
  | reason : _ <- [reason | NotExplored reason <- outcomes] = NotExplored reason
  | otherwise = NotExplored NodeLimit

combineOutcomes :: Maybe CheckDecision -> ([CheckDecision] -> CheckDecision) -> [StepOutcome] -> StepOutcome
combineOutcomes settles combine outcomes
  | Just answer <- settles, Decided answer `elem` outcomes = Decided answer
  | reason : _ <- [reason | NotExplored reason <- outcomes] = NotExplored reason
  | otherwise = Decided (combine [answer | Decided answer <- outcomes])

gate :: Question -> CaveatName -> CaveatPayload -> StepOutcome -> StepOutcome
gate question name payload inner =
  case Map.lookup name (question ^. #graph . #caveats) of
    Nothing -> NotExplored (BranchFailed ("unknown caveat " <> caveatText name))
    Just definition -> allOf [Decided (evaluateCaveat definition payload (question ^. #context)), inner]

candidateSubjects :: Question -> [Subject]
candidateSubjects question =
  case question ^. #subject of
    subject@(SubjectId object) -> [subject, SubjectWildcard (object ^. #objectType)]
    subject -> [subject]

explainStored ::
  (TreeEffects es) =>
  Question ->
  Path ->
  ObjectRef ->
  RelationName ->
  Eff es (StepOutcome, [ExplainNode], Int)
explainStored question path object relation = do
  (rows, unread) <- forwardRows question object relation
  let (direct, remaining) = partition ((`elem` candidateSubjects question) . view #subject) rows
      nested = [tuple | tuple <- remaining, SubjectSet _ _ <- [tuple ^. #subject]]
  -- Report directly matching rows before reading or descending into groups.
  (directNodes, directOmitted) <- collectNodes (ifNodeAvailable . explainTuple question path Nothing) direct
  confirmed <- preferredGroups question nested
  let (preferred, rest) = partition (\tuple -> Set.member (tuple ^. #subject) confirmed) nested
  (nestedOutcome, nestedNodes, nestedOmitted) <- tupleBranches unread (preferred <> rest) (explainTuple question path Nothing)
  pure
    ( anyOf (map (view #outcome) directNodes <> omittedOutcome NodeLimit directOmitted <> [nestedOutcome]),
      directNodes <> nestedNodes,
      directOmitted + nestedOmitted
    )

tupleBranches ::
  (State Remaining :> es) =>
  Maybe NotExploredReason ->
  [Tuple] ->
  (Tuple -> Eff es ExplainNode) ->
  Eff es (StepOutcome, [ExplainNode], Int)
tupleBranches unread tuples make = do
  (children, omitted) <- collectNodes (ifNodeAvailable . make) tuples
  pure
    ( anyOf (map (view #outcome) children <> omittedOutcome NodeLimit omitted <> map NotExplored (maybeToList unread)),
      children,
      omitted + length (maybeToList unread)
    )

explainTuple :: (TreeEffects es) => Question -> Path -> Maybe RelationName -> Tuple -> Eff es ExplainNode
explainTuple question path arrow tuple = withNode (StepTuple tuple) $
  case tuple ^. #caveat of
    Just TupleCaveat {name, payload} | not ignoredArrowWildcard -> do
      child <- ifNodeAvailable $ withNode (StepCaveat name) do
        (outcome, children, omitted) <- target
        pure (gate question name payload outcome, children, omitted)
      pure (singleChild child)
    _ -> target
  where
    subject = tuple ^. #subject
    ignoredArrowWildcard = case subject of
      SubjectWildcard _ -> isJust arrow
      _ -> False
    target = case (arrow, subject) of
      (Nothing, _) | subject `elem` candidateSubjects question -> pure (leaf (Decided Allowed))
      (Just relation, SubjectId object) -> nested object relation
      (_, SubjectSet object relation) -> nested object relation
      _ -> pure (leaf (Decided Denied))
    nested object relation = singleChild <$> ifNodeAvailable (explainRelation question path object relation)

forwardRows :: (TreeEffects es) => Question -> ObjectRef -> RelationName -> Eff es ([Tuple], Maybe NotExploredReason)
forwardRows question object relation =
  readPages question (readObjectRelation (question ^. #revision) object relation)

-- | Reverse reads only prioritize traversal. The relation rewrite and every
-- caveat still get evaluated normally before a group contributes a decision.
preferredGroups :: (TreeEffects es) => Question -> [Tuple] -> Eff es (Set Subject)
preferredGroups question tuples =
  Set.unions <$> traverse confirm (Map.toAscList groups)
  where
    groups =
      Map.fromListWith
        Set.union
        [ ((object ^. #objectType, relation), Set.singleton object)
        | tuple <- tuples,
          SubjectSet object relation <- [tuple ^. #subject]
        ]
    confirm ((queryType, queryRelation), objects) = do
      (rows, _) <- readPages question \queryLimit queryCursor ->
        readStartingWithUser
          (question ^. #revision)
          UsersetQuery {queryType, queryRelation, querySubjects = candidateSubjects question, queryLimit, queryCursor}
      pure $
        Set.fromList
          [ SubjectSet (tuple ^. #object) queryRelation
          | tuple <- rows,
            Set.member (tuple ^. #object) objects
          ]

readPages ::
  (State Remaining :> es) =>
  Question ->
  (Int -> Maybe StoreCursor -> Eff es TuplePage) ->
  Eff es ([Tuple], Maybe NotExploredReason)
readPages question readPage = go Nothing []
  where
    go cursor chunks = do
      Remaining nodes rows _ <- get
      if nodes <= 0 || rows <= 0
        then do
          markTruncated
          pure (concat (reverse chunks), Just (if nodes <= 0 then NodeLimit else RowLimit))
        else do
          TuplePage {rows = page, state} <- readPage (min rows (max 1 (question ^. #budget . #pageLimit))) cursor
          modify \(Remaining n r cut) -> Remaining n (r - length page) cut
          let accumulated = map (view #tuple) page : chunks
          case state of
            Exhausted -> pure (concat (reverse accumulated), Nothing)
            HasMore next -> go (Just next) accumulated
            Truncated next -> go (Just next) accumulated

renderExplanation :: Explanation -> Text
renderExplanation Explanation {subject, permission = RelationName permission, object, decision, tree, truncated, profile} =
  Text.unlines $
    [Text.toUpper (decisionText decision) <> "  " <> renderSubject subject <> "  " <> permission <> "  " <> renderObject object]
      <> renderNode 0 tree
      <> ["diagnostic tree truncated" | truncated]
      <> [ "cost: "
             <> countLabel (profile ^. #storeReads) "store read"
             <> ", "
             <> countLabel (profile ^. #rowsRead) "row"
             <> ", "
             <> Text.pack (printf "%.1f ms" (fromIntegral (profile ^. #evaluationNanos) / 1000000 :: Double))
         ]
  where
    renderNode depth ExplainNode {step, outcome, children, omittedChildren} =
      let indent = Text.replicate depth "  "
       in (indent <> stepText step <> "  " <> outcomeText outcome <> detail step outcome children)
            : ( concatMap (renderNode (depth + 1)) children
                  <> [indent <> "  " <> countLabel omittedChildren "omitted branch" | omittedChildren > 0]
              )
    detail StepStoredTuples (Decided Denied) [] = "  no matching relationship"
    detail _ _ _ = ""

countLabel :: Int -> Text -> Text
countLabel amount label = Text.pack (show amount) <> " " <> label <> if amount == 1 then "" else "s"

decisionText :: CheckDecision -> Text
decisionText = \case
  Allowed -> "allowed"
  Denied -> "denied"
  Conditional _ -> "conditional"

outcomeText :: StepOutcome -> Text
outcomeText = \case
  Decided (Conditional obligations) ->
    "conditional (" <> Text.intercalate "; " [caveatText caveat <> " needs " <> Text.intercalate ", " missingContext | CaveatObligation {caveat, missingContext} <- obligations] <> ")"
  Decided outcome -> decisionText outcome
  NotExplored reason -> "not explored (" <> reasonText reason <> ")"
  where
    reasonText = \case
      DepthLimit -> "depth limit"
      NodeLimit -> "node limit"
      RowLimit -> "row limit"
      BranchFailed message -> message

stepText :: ExplainStep -> Text
stepText = \case
  StepRelation obj rel -> renderRelation obj rel
  StepStoredTuples -> "stored relationships"
  StepTuple Tuple {object, relation, subject} -> renderRelation object relation <> "@" <> renderSubject subject
  StepArrow (RelationName tupleset) (RelationName computed) -> tupleset <> "->" <> computed
  StepUnion -> "any of"
  StepIntersection -> "all of"
  StepExclusion -> "base except"
  StepCaveat name -> "caveat " <> caveatText name
  StepCycle obj rel -> renderRelation obj rel <> " (cycle)"

caveatText :: CaveatName -> Text
caveatText (CaveatName name) = name

renderRelation :: ObjectRef -> RelationName -> Text
renderRelation object (RelationName relation) = renderObject object <> "#" <> relation

renderObject :: ObjectRef -> Text
renderObject ObjectRef {objectType = ObjectType objectType, objectId} = objectType <> ":" <> objectId

renderSubject :: Subject -> Text
renderSubject = \case
  SubjectId object -> renderObject object
  SubjectSet object relation -> renderRelation object relation
  SubjectWildcard (ObjectType objectType) -> objectType <> ":*"
