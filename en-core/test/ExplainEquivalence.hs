{-# LANGUAGE DataKinds #-}

module ExplainEquivalence (testExplain) where

import Control.Monad (forM_)
import Data.Generics.Labels ()
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (subsequences)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text qualified as Text
import Effectful (Eff, IOE, runEff)
import Effectful.Dispatch.Dynamic (interpose, passthrough)
import Effectful.Error.Static (Error, runErrorNoCallStack, throwError)
import En.Budget (EvaluationBudget (..), defaultEvaluationBudget)
import En.Check qualified as Check
import En.Decision (CheckDecision (..))
import En.Effect.ConsistencyStore (ConsistencyStore)
import En.Effect.TupleStore (TupleStore (..), writeTuples)
import En.Error (EnError (..))
import En.Explain
import En.Prelude
import En.Reachability (ReachabilityGraph, compileSchema)
import En.Revision (Consistency (..))
import En.Schema (CaveatName (..), ObjectType (..), RelationName (..))
import En.Schema.Parse (parseSchema)
import En.Store.InMemory (InMemoryWorld, newInMemoryWorld, runInMemoryStores)
import En.Tuple

type Effects = '[ConsistencyStore, TupleStore, Error EnError, IOE]

testExplain :: IO ()
testExplain = do
  graph <- either (fail . show) pure (parseSchema schema >>= compileSchema)
  equivalence graph
  costAndText graph
  bounds graph
  skippedFailures graph

schema :: Text
schema =
  Text.unlines
    [ "caveat minimum(level: integer) {",
      "  context.level >= 2",
      "}",
      "object user {}",
      "object group {",
      "  relation member: user, group#member",
      "}",
      "object document {",
      "  relation viewer: user, user:*, group#member",
      "  relation editor: user",
      "  relation banned: user",
      "  relation parent: group",
      "  permission via = parent->member",
      "  permission shared = editor | viewer",
      "  permission required = editor & viewer",
      "  permission access = (shared | via) but not banned",
      "  permission guarded = (required | via) with minimum",
      "}"
    ]

ref :: Text -> Text -> ObjectRef
ref objectType = ObjectRef (ObjectType objectType)

document, groupA, groupB, alice, bob :: ObjectRef
document = ref "document" "plan"
groupA = ref "group" "a"
groupB = ref "group" "b"
alice = ref "user" "alice"
bob = ref "user" "bob"

member :: ObjectRef -> Subject
member object = SubjectSet object (RelationName "member")

edge :: ObjectRef -> Text -> Subject -> Tuple
edge object relation subject = Tuple object (RelationName relation) subject Nothing

viewer :: Subject -> Tuple
viewer = edge document "viewer"

minimumGate :: TupleCaveat
minimumGate = TupleCaveat (CaveatName "minimum") (CaveatPayload Map.empty)

withGate :: Tuple -> Tuple
withGate tuple = tuple & #caveat .~ Just minimumGate

emptyContext :: CaveatContext
emptyContext = CaveatContext Map.empty

run :: InMemoryWorld -> Eff Effects a -> IO (Either EnError a)
run world = runEff . runErrorNoCallStack . runInMemoryStores world

seed :: [Tuple] -> IO InMemoryWorld
seed tuples = do
  world <- newInMemoryWorld
  unless (null tuples) $
    void (expectSuccess =<< run world (writeTuples tuples))
  pure world

expectSuccess :: Either EnError a -> IO a
expectSuccess = either (fail . show) pure

diagnose :: ReachabilityGraph -> CaveatContext -> Subject -> Text -> Eff Effects Explanation
diagnose graph context subject permission =
  explain defaultEvaluationBudget defaultExplainLimits graph FullyConsistent context subject (RelationName permission) document

equivalence :: ReachabilityGraph -> IO ()
equivalence graph =
  forM_ (zip [(0 :: Int) ..] (subsequences pool)) \(worldNumber, tuples) -> do
    world <- seed tuples
    forM_ [SubjectId alice, SubjectId bob] \subject ->
      forM_ [emptyContext, level 1, level 3] \context ->
        forM_ ["viewer", "via", "shared", "required", "access", "guarded"] \permission -> do
          let relation = RelationName permission
          Check.CheckOutcome expected token <- expectSuccess =<< run world (Check.check graph FullyConsistent context subject relation document)
          explanation <- expectSuccess =<< run world (diagnose graph context subject permission)
          let label = "world " <> show worldNumber <> ", " <> show (subject, context, permission)
          assertEqual label expected (explanation ^. #decision)
          assertEqual label token (explanation ^. #checkedAt)
          case explanation ^. #tree . #outcome of
            Decided answer -> assertEqual label (normalize expected) (normalize answer)
            unknown -> fail (label <> ": complete tree has unknown root " <> show unknown)
  where
    level n = CaveatContext (Map.singleton "level" (ValueInteger n))
    pool =
      [ viewer (SubjectId alice),
        viewer (SubjectWildcard (ObjectType "user")),
        withGate (viewer (member groupA)),
        edge document "editor" (SubjectId bob),
        withGate (edge document "banned" (SubjectId alice)),
        edge document "parent" (SubjectId groupB),
        withGate (edge groupA "member" (SubjectId bob)),
        edge groupA "member" (member groupB),
        edge groupB "member" (member groupA),
        edge groupB "member" (SubjectId alice)
      ]
    normalize (Conditional obligations) = Right (Set.fromList obligations)
    normalize answer = Left answer

costAndText :: ReachabilityGraph -> IO ()
costAndText graph = do
  let subject = SubjectId alice
      grant = viewer subject
      diagnoseAt world permission = expectSuccess =<< run world (diagnose graph emptyContext subject permission)
      renderStable explanation = renderExplanation (explanation & #profile . #evaluationNanos .~ 1800000)
  direct <- seed [grant]
  allowed <- diagnoseAt direct "viewer"
  assertEqual "direct decision" Allowed (allowed ^. #decision)
  assertEqual "direct check reads" 1 (allowed ^. #profile . #storeReads)
  assertEqual "direct check rows" 1 (allowed ^. #profile . #rowsRead)
  assertEqual "direct read type" [Probe] (map (view #operation) (allowed ^. #profile . #reads))
  assertEqual "stored proof" True (StepTuple grant `elem` steps (allowed ^. #tree))
  nested <- seed [viewer (member groupA), edge groupA "member" subject]
  nestedResult <- diagnoseAt nested "viewer"
  assertEqual "nested decision" Allowed (nestedResult ^. #decision)
  assertEqual "nested check reads" [Probe, ObjectRelation, Reverse] (map (view #operation) (nestedResult ^. #profile . #reads))
  empty <- seed []
  denied <- diagnoseAt empty "shared"
  assertEqual
    "denied rendering"
    ( Text.unlines
        [ "DENIED  user:alice  shared  document:plan",
          "document:plan#shared  denied",
          "  any of  denied",
          "    document:plan#editor  denied",
          "      stored relationships  denied  no matching relationship",
          "    document:plan#viewer  denied",
          "      stored relationships  denied  no matching relationship",
          "cost: 4 store reads, 0 rows, 1.8 ms"
        ]
    )
    (renderStable denied)
  gated <- seed [withGate grant]
  conditional <- diagnoseAt gated "viewer"
  assertEqual
    "conditional rendering"
    ( Text.unlines
        [ "CONDITIONAL  user:alice  viewer  document:plan",
          "document:plan#viewer  conditional (minimum needs level)",
          "  stored relationships  conditional (minimum needs level)",
          "    document:plan#viewer@user:alice  conditional (minimum needs level)",
          "      caveat minimum  conditional (minimum needs level)",
          "cost: 2 store reads, 2 rows, 1.8 ms"
        ]
    )
    (renderStable conditional)

bounds :: ReachabilityGraph -> IO ()
bounds graph = do
  let groups count = [ref "group" (Text.pack (show number)) | number <- [1 .. count :: Int]]
      subject = SubjectId alice
      lastGroup = ref "group" "2000"
      attachment = viewer (member lastGroup)
      membership = edge lastGroup "member" subject
  wide <- seed (map (viewer . member) (groups 2000) <> [membership])
  result <- expectSuccess =<< run wide (diagnose graph emptyContext subject "viewer")
  let wideSteps = steps (result ^. #tree)
  assertEqual "wide grant decision" Allowed (result ^. #decision)
  assertEqual "wide grant is truncated" True (result ^. #truncated)
  assertEqual
    "wide grant shows the prioritized attachment and membership"
    [StepTuple attachment, StepTuple membership]
    (filter (`elem` [StepTuple attachment, StepTuple membership]) wideSteps)
  assertEqual "node limit" 500 (length wideSteps)
  cyclic <- seed [viewer (member groupA), edge groupA "member" (member groupB), edge groupB "member" (member groupA)]
  cycleResult <- expectSuccess =<< run cyclic (diagnose graph emptyContext subject "viewer")
  assertEqual "cycle denied" (Decided Denied) (cycleResult ^. #tree . #outcome)
  assertEqual "cycle marked" True (StepCycle groupA (RelationName "member") `elem` steps (cycleResult ^. #tree))

  -- Keep the measured check to one probe and record only the diagnostic
  -- page requests. 700 is intentionally not a divisor of the row limit.
  large <- seed (viewer subject : map (viewer . member) (groups 5200))
  requested <- newIORef []
  bounded <-
    expectSuccess
      =<< run
        large
        ( interpose
            ( \env operation -> do
                case operation of
                  ReadObjectRelation _ _ _ limit _ -> liftIO (modifyIORef' requested (limit :))
                  ReadStartingWithUser _ query -> liftIO (modifyIORef' requested ((query ^. #queryLimit) :))
                  _ -> pure ()
                passthrough env operation
            )
            (explain (defaultEvaluationBudget {pageLimit = 700}) defaultExplainLimits graph FullyConsistent emptyContext subject (RelationName "viewer") document)
        )
  assertEqual "ordinary check used one probe" 1 (bounded ^. #profile . #storeReads)
  assertEqual "no diagnostic reads past the capped page" (replicate 7 700 <> [100]) . reverse =<< readIORef requested
  assertEqual "row limit marks its omission" True (bounded ^. #truncated)

skippedFailures :: ReachabilityGraph -> IO ()
skippedFailures graph = do
  let good = edge document "editor" (SubjectId alice)
      broken = viewer (member (ref "missing" "group"))
  world <- seed [good, broken]
  explanation <- expectSuccess =<< run world (diagnose graph emptyContext (SubjectId alice) "shared")
  assertEqual "settled branch preserves the grant" (Decided Allowed) (explanation ^. #tree . #outcome)
  assertEqual "malformed skipped branch is marked" True (any failed (descendants (explanation ^. #tree)))
  outage <-
    run world
      $ interpose
        ( \env operation -> case operation of
            ReadObjectRelation _ _ (RelationName "viewer") _ _ -> throwError (StoreError "fixture outage")
            _ -> passthrough env operation
        )
      $ diagnose graph emptyContext (SubjectId alice) "shared"
  assertEqual "store failure on a diagnostic branch still escapes" (Left (StoreError "fixture outage")) outage
  where
    failed node = case node ^. #outcome of
      NotExplored (BranchFailed _) -> True
      _ -> False

descendants :: ExplainNode -> [ExplainNode]
descendants node = node : concatMap descendants (node ^. #children)

steps :: ExplainNode -> [ExplainStep]
steps = map (view #step) . descendants

assertEqual :: (Eq a, Show a) => String -> a -> a -> IO ()
assertEqual label expected actual =
  unless (expected == actual) $
    fail (label <> ": expected " <> show expected <> ", got " <> show actual)
