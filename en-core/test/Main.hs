{-# LANGUAGE DataKinds #-}
{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE TemplateHaskell #-}

module Main
  ( main,
  )
where

import Data.Either (isLeft, isRight)
import Data.Foldable (traverse_)
import Data.Generics.Labels ()
import Data.IORef (IORef, atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Time (UTCTime)
import Data.Time.Format.ISO8601 (iso8601ParseM)
import Effectful (Eff, IOE, liftIO, runEff, runPureEff, (:>))
import Effectful.Dispatch.Dynamic (interpret_)
import Effectful.Error.Static (Error, runErrorNoCallStack)
import En.Budget (EvaluationBudget (..), defaultEvaluationBudget)
import En.Cache
  ( Cache,
    CacheConfig (..),
    CacheStats (..),
    DecisionKey (..),
    SubproblemKey,
    TupleReadKey (..),
    cacheStats,
    insertCache,
    lookupCache,
    newCache,
  )
import En.Caveat (applyResidual, evaluateCaveat)
import En.Check (BatchPair (..), CaveatObligation (..), CheckCacheEnv (..), CheckDecision (..))
import En.Check qualified as Check
import En.Conformance.Kikan
import En.Decision (ResidualDecision (..), rExclusion, rIntersection, rUnion)
import En.Decision qualified as Decision
import En.Effect.CachedTupleStore (cachedTupleStore)
import En.Effect.ConsistencyStore (ConsistencyStore (..), ResolvedConsistency (..), TokenMetadata (TokenMetadata), resolveConsistency)
import En.Effect.TupleStore
  ( ChangeKind (..),
    ChangePage (..),
    PageState (..),
    Precondition (..),
    RelationshipFilter (..),
    StoreCursor (..),
    SubjectRelationFilter (..),
    TupleChange (..),
    TupleFilter (..),
    TuplePage (..),
    TupleRow (..),
    TupleRowId (..),
    TupleStore (..),
    TupleWriteRequest (..),
    UsersetQuery (..),
    advanceGcHorizon,
    anyRelationshipFilter,
    applyTupleWrites,
    countRelationships,
    deleteRelationships,
    deleteTuples,
    exactTupleFilter,
    headRevision,
    optimizedRevision,
    probeTuples,
    readAllTuples,
    readChanges,
    readObjectRelation,
    readRelationships,
    readStartingWithUser,
    reapDeletedTuples,
    validateRelationshipFilter,
    widenTupleFilter,
    writeTuples,
  )
import En.Error (EnError (..))
import En.Expand (ExpandCursor (..), ExpandLimit (..), ExpandNode (..), ExpandRequest (..), ExpandState (..), ExpandTree (..))
import En.Expand qualified as Expand
import En.Lookup
  ( Deadline (..),
    FrontierEntry (..),
    LookupCursor (..),
    LookupCursorState (..),
    LookupLimit (..),
    LookupObject (..),
    LookupPage (..),
    LookupRequest (..),
    LookupState (..),
    decodeLookupCursor,
    encodeLookupCursor,
    noDeadline,
  )
import En.Lookup qualified as Lookup
import En.Prelude
import En.Reachability
  ( EntryKind,
    EntryPoint (..),
    ReachabilityGraph (..),
    RelationRef (..),
    SubjectSelector (..),
    compile,
    compileSchema,
    entryPoints,
  )
import En.Reachability qualified as Reachability
import En.RelationshipPagination (relationshipPageFromRows)
import En.Revision (Consistency (..), ConsistencyToken (..), DatastoreId (..), Revision (..), SchemaHash (..))
import En.Schema
  ( AllowedSubject (..),
    CaveatCompare (..),
    CaveatDefinition (..),
    CaveatName (..),
    CaveatOperand (..),
    CaveatParameterName (..),
    CaveatParameterType (..),
    CaveatPredicate (..),
    CaveatSource (..),
    ObjectType (..),
    Relation (..),
    RelationName (..),
    Rewrite (..),
    Schema (..),
    ValidSchema,
    schemaHash,
    unValidSchema,
    validate,
    validateSchema,
  )
import En.Schema.Builder qualified as Schema
import En.Schema.Parse qualified as SchemaParse
import En.Schema.Render (renderCaveatPredicate, renderMarkdown, renderMermaid, renderReachabilityMermaid)
import En.Schema.TH (mkValidSchema, schema)
import En.SchemaCheck
  ( OrphanReason (..),
    OrphanReport (..),
    TupleOrphan (..),
    applyValidatedTupleWrites,
    checkTupleAgainstSchema,
    renderTupleOrphan,
    renderWriteRefusal,
    validateTupleWrites,
    validateTuplesAgainstSchema,
  )
import En.Store.InMemory qualified as MutableStore
import En.Tuple
  ( CaveatContext (..),
    CaveatPayload (..),
    CaveatValue (..),
    ObjectRef (..),
    Subject (..),
    Tuple (..),
    TupleCaveat (..),
  )
import ExplainEquivalence (testExplain)
import PreludeProbe qualified
import RecursiveLookup (testRecursiveLookup)

validatedKikanTH :: ValidSchema
validatedKikanTH =
  $$(mkValidSchema kikanSchema)

quotedSchemaFixture :: Schema
quotedSchemaFixture =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    spaceObject <-
      Schema.object
        "space"
        [ Schema.relation "owner" [Schema.subject "user"] Schema.this,
          Schema.relation "parent" [Schema.subject "space"] Schema.this,
          Schema.permission "view" (Schema.anyOf (Schema.computed "owner") [Schema.arrow "parent" "view"])
        ]
    Schema.build [userObject, spaceObject]

quotedSchemaTH :: ValidSchema
quotedSchemaTH =
  [schema|
object user {}
object space {
  relation owner: user
  relation parent: space
  permission view = owner | parent->view
}
|]

handleStringSchema :: Either EnError Schema
handleStringSchema = do
  userObject <- Schema.object "user" []
  documentObject <-
    Schema.object
      "document"
      [ Schema.relation "owner" [Schema.subject "user"] Schema.this,
        Schema.permission "view" (Schema.computed "owner")
      ]
  Schema.build [userObject, documentObject]

handleReferenceSchema :: Either EnError Schema
handleReferenceSchema = do
  userObject <- Schema.object "user" []
  let (ownerRelation, owner) =
        Schema.relationH "owner" [Schema.subject "user"] Schema.this
  documentObject <-
    Schema.object
      "document"
      [ ownerRelation,
        Schema.permission "view" (Schema.computed owner)
      ]
  Schema.build [userObject, documentObject]

-- Negative compile fixture: a permission may not be a bare `this`.
-- Uncommenting the next definition must fail with a type error like:
--   Couldn't match expected type `Schema.PermissionRewrite`
--     with actual type `Rewrite`
-- badPermission :: Schema.SchemaRelation
-- badPermission = Schema.permission "view" Schema.this

expectedKikanMarkdown :: Text
expectedKikanMarkdown =
  Text.intercalate
    "\n"
    [ "# Schema reference",
      "",
      "## intention",
      "",
      "- **delegate** — subjects: user; rule: directly assigned",
      "- **view** — subjects: (none); rule: delegate",
      "",
      "## org",
      "",
      "- **member** — subjects: user; rule: directly assigned",
      "",
      "## space",
      "",
      "- **act** — subjects: (none); rule: owner ∪ member",
      "- **audit** — subjects: (none); rule: owner ∩ member",
      "- **guest_org** — subjects: org; rule: directly assigned",
      "- **member** — subjects: org#member, user; rule: directly assigned",
      "- **member_not_owner** — subjects: (none); rule: member ∖ owner",
      "- **owner** — subjects: user; rule: directly assigned",
      "- **parent** — subjects: space; rule: directly assigned",
      "- **view** — subjects: (none); rule: owner ∪ member ∪ guest_org→member ∪ parent→view ∪ visibility_class→viewer",
      "- **visibility_class** — subjects: visibility_class; rule: directly assigned",
      "",
      "## user",
      "",
      "(no relations)",
      "",
      "## visibility_class",
      "",
      "- **viewer** — subjects: user; rule: directly assigned",
      "",
      "## Caveats",
      "",
      "- **within_autonomy** — parameters: autonomy: enum[act, admin, read], current_time: timestamp, requested_autonomy: enum[act, read], until: timestamp"
    ]

-- | The reachability diagram, pinned byte for byte.
--
-- Written before EP-44 relocated the entry-point machinery off
-- 'En.Reachability.ReachabilityGraph'. Until then 'renderReachabilityMermaid' had
-- no caller anywhere in the workspace -- not even a test -- so "the renderer still
-- produces identical output" was a claim with nothing to check it. This fixture is
-- what makes the relocation a verified refactor rather than an unobserved one.
expectedKikanReachabilityMermaid :: Text
expectedKikanReachabilityMermaid =
  Text.unlines
    [ "flowchart LR",
      "  relation_intention_delegate[\"intention#delegate\"]",
      "  relation_intention_view[\"intention#view\"]",
      "  relation_org_member[\"org#member\"]",
      "  relation_space_act[\"space#act\"]",
      "  relation_space_audit[\"space#audit\"]",
      "  relation_space_guest_org[\"space#guest_org\"]",
      "  relation_space_member[\"space#member\"]",
      "  relation_space_member_not_owner[\"space#member_not_owner\"]",
      "  relation_space_owner[\"space#owner\"]",
      "  relation_space_parent[\"space#parent\"]",
      "  relation_space_view[\"space#view\"]",
      "  relation_space_visibility_class[\"space#visibility_class\"]",
      "  relation_visibility_class_viewer[\"visibility_class#viewer\"]",
      "  subject_org[\"org\"]",
      "  subject_org_member[\"org#member\"]",
      "  subject_space[\"space\"]",
      "  subject_space_view[\"space#view\"]",
      "  subject_user[\"user\"]",
      "  subject_visibility_class[\"visibility_class\"]",
      "  subject_visibility_class_viewer[\"visibility_class#viewer\"]",
      "  subject_user -->|intention#delegate| relation_intention_delegate",
      "  subject_user -->|intention#view| relation_intention_view",
      "  subject_user -->|org#member| relation_org_member",
      "  subject_user -->|space#act| relation_space_act",
      "  subject_org_member -->|space#act| relation_space_act",
      "  subject_user -->|space#act| relation_space_act",
      "  subject_user -. \"space#audit\" .-> relation_space_audit",
      "  subject_org_member -. \"space#audit\" .-> relation_space_audit",
      "  subject_user -. \"space#audit\" .-> relation_space_audit",
      "  subject_org -->|space#guest_org| relation_space_guest_org",
      "  subject_org_member -->|space#member| relation_space_member",
      "  subject_user -->|space#member| relation_space_member",
      "  subject_org_member -. \"space#member_not_owner\" .-> relation_space_member_not_owner",
      "  subject_user -. \"space#member_not_owner\" .-> relation_space_member_not_owner",
      "  subject_user -. \"space#member_not_owner\" .-> relation_space_member_not_owner",
      "  subject_user -->|space#owner| relation_space_owner",
      "  subject_space -->|space#parent| relation_space_parent",
      "  subject_user -->|space#view| relation_space_view",
      "  subject_org_member -->|space#view| relation_space_view",
      "  subject_user -->|space#view| relation_space_view",
      "  subject_org_member -->|space#view| relation_space_view",
      "  subject_space_view -->|space#view| relation_space_view",
      "  subject_visibility_class_viewer -->|space#view| relation_space_view",
      "  subject_visibility_class -->|space#visibility_class| relation_space_visibility_class",
      "  subject_user -->|visibility_class#viewer| relation_visibility_class_viewer"
    ]

expectedKikanMermaid :: Text
expectedKikanMermaid =
  Text.unlines
    [ "flowchart LR",
      "  object_intention[\"intention\"]",
      "  object_org[\"org\"]",
      "  object_space[\"space\"]",
      "  object_user[\"user\"]",
      "  object_visibility_class[\"visibility_class\"]",
      "  object_intention -->|delegate| object_user",
      "  object_intention -->|\"view = delegate\"| object_intention",
      "  object_org -->|member| object_user",
      "  object_space -->|\"act = owner ∪ member\"| object_space",
      "  object_space -->|\"audit = owner ∩ member\"| object_space",
      "  object_space -->|guest_org| object_org",
      "  object_space -->|\"member (org#member)\"| object_org",
      "  object_space -->|member| object_user",
      "  object_space -->|\"member_not_owner = member ∖ owner\"| object_space",
      "  object_space -->|owner| object_user",
      "  object_space -->|parent| object_space",
      "  object_space -->|\"view = owner ∪ member ∪ guest_org→member ∪ parent→view ∪ visibility_class→viewer\"| object_space",
      "  object_space -->|visibility_class| object_visibility_class",
      "  object_visibility_class -->|viewer| object_user"
    ]

main :: IO ()
main = do
  PreludeProbe.assertPreludeProbe
  let _ = sampleTuple
      _ = sampleUsersetQuery
      _ = sampleTuplePage
      _ = sampleDecision
      _ = sampleLookupRequest
      _ = sampleLookupPage
      _ = sampleExpandRequest
      _ = sampleExpandTree
      _ = sampleCaveatDefinition
  testCacheOperations
  testCachedTupleStore
  testStorePaging
  testMutableInMemoryStore
  testRelationshipFilterValidation
  testRelationshipFilterMatching
  testWidenTupleFilterAgrees
  testRelationshipStoreOperations
  testDedupeObligations
  testResidualDecision
  testSchemaCheck
  testValidateTuplesAgainstSchema
  testValidateTupleWrites
  validKikan <- either (fail . show) pure (validateSchema kikanSchema)
  validKikanManual <- either (fail . show) pure (validateSchema kikanSchemaManual)
  validKikanReordered <- either (fail . show) pure (validateSchema kikanSchemaReordered)
  assertEqual "kikan-shaped fixture validates" (Right ()) (validate kikanSchema)
  assertEqual "builder schema equals manual schema" kikanSchemaManual kikanSchema
  assertEqual "builder schema hash matches manual schema hash" (schemaHash validKikanManual) (schemaHash validKikan)
  assertEqual "compile-time validated schema equals builder fixture" kikanSchema (unValidSchema validatedKikanTH)
  assertEqual "schema quasi-quoter builds compact schema" quotedSchemaFixture (unValidSchema quotedSchemaTH)
  testSchemaParserDirect
  testSchemaParserCaveats
  assertEqual "handle form equals string form" handleStringSchema handleReferenceSchema
  assertEqual "renderMarkdown emits stable kikan reference" expectedKikanMarkdown (renderMarkdown kikanSchema)
  assertEqual "renderMermaid emits stable kikan diagram" expectedKikanMermaid (renderMermaid kikanSchema)
  assertEqual "renderReachabilityMermaid emits stable kikan reachability diagram" expectedKikanReachabilityMermaid (renderReachabilityMermaid validKikan)
  assertBool "validateSchema produces evidence for a valid schema" (isRight (validateSchema kikanSchema))
  assertBool "validateSchema rejects an invalid schema (no evidence)" (isLeft (validateSchema unproductiveCycleSchema))
  assertEqual "builder anyOf constructs a non-empty union" (Union [This, ComputedUserset (RelationName "owner")]) (Schema.anyOf Schema.this [Schema.computed "owner"])
  assertEqual "builder allOf constructs a non-empty intersection" (Intersection [This, ComputedUserset (RelationName "owner")]) (Schema.allOf Schema.this [Schema.computed "owner"])
  let graph = compile validKikan
  assertEqual "compileSchema round-trips identically to compile . validateSchema" (Right graph) (compileSchema kikanSchema)
  testDecisionCache graph
  assertEqual "graph stores schema hash" (schemaHash validKikan) (graph ^. #hash)
  assertEqual "schema hash is stable across map insertion order" (schemaHash validKikan) (schemaHash validKikanReordered)
  assertBool "space view has a direct user entrypoint" (hasEntry (relationRef "space" "view") (SubjectSelector (ObjectType "user") Nothing False) Reachability.Direct False validKikan)
  assertBool "space view has a guest-org userset entrypoint" (hasEntry (relationRef "space" "view") (SubjectSelector (ObjectType "org") (Just (RelationName "member")) False) Reachability.Direct False validKikan)
  assertBool "space view has a recursive parent entrypoint" (hasEntry (relationRef "space" "view") (SubjectSelector (ObjectType "space") (Just (RelationName "view")) False) Reachability.Direct True validKikan)
  assertBool "space audit relation is conditional" (hasEntry (relationRef "space" "audit") (SubjectSelector (ObjectType "user") Nothing False) Reachability.Conditional False validKikan)
  assertBool "space member-minus-owner relation is conditional" (hasEntry (relationRef "space" "member_not_owner") (SubjectSelector (ObjectType "user") Nothing False) Reachability.Conditional False validKikan)
  assertValidationFails "This requires allowed subjects" (schemaWithRelation "space" "viewer" Set.empty This)
  assertValidationFails "ComputedUserset rejects unknown relation" (schemaWithRelation "space" "viewer" userSubject (ComputedUserset (RelationName "missing")))
  assertValidationFails "TupleToUserset rejects incompatible arrows" invalidTupleToUsersetSchema
  assertValidationFails "TupleToUserset rejects wildcard-only arrows" invalidWildcardTupleToUsersetSchema
  assertValidationFails "Union rejects empty branches" (schemaWithRelation "space" "viewer" userSubject (Union []))
  assertValidationFails "Intersection rejects empty branches" (schemaWithRelation "space" "viewer" userSubject (Intersection []))
  assertValidationFails "Exclusion validates both branches" (schemaWithRelation "space" "viewer" userSubject (Exclusion This (ComputedUserset (RelationName "missing"))))
  assertValidationFails "Caveated rejects unknown caveat" (schemaWithRelation "space" "viewer" userSubject (Caveated (CaveatName "missing") This))
  assertValidationFails "wildcard allowed subjects cannot be usersets" invalidWildcardUsersetSchema
  assertValidationFails "unproductive rewrite cycles are rejected" unproductiveCycleSchema
  assertLeftEq
    "duplicate relation is reported"
    (SchemaViolation "duplicate relation declared: space#owner")
    ( Schema.object
        "space"
        [ Schema.relation "owner" [Schema.subject "user"] Schema.this,
          Schema.relation "owner" [Schema.subject "user"] Schema.this
        ]
    )
  assertLeftEq
    "duplicate object type is reported"
    (SchemaViolation "duplicate object type declared: space")
    ( do
        spaceA <- Schema.object "space" [Schema.relation "owner" [Schema.subject "user"] Schema.this]
        spaceB <- Schema.object "space" [Schema.relation "member" [Schema.subject "user"] Schema.this]
        userObject <- Schema.object "user" []
        Schema.build [userObject, spaceA, spaceB]
    )
  assertLeftEq
    "duplicate caveat is reported"
    (SchemaViolation "duplicate caveat declared: within_window")
    ( do
        userObject <- Schema.object "user" []
        firstCaveat <- Schema.caveat "within_window" [Schema.parameter "until" ParameterTimestamp]
        secondCaveat <- Schema.caveat "within_window" [Schema.parameter "from" ParameterTimestamp]
        Schema.buildWithCaveats [firstCaveat, secondCaveat] [userObject]
    )
  assertLeftEq
    "duplicate caveat parameter is reported"
    (SchemaViolation "duplicate caveat parameter declared: within_window.until")
    ( Schema.caveat
        "within_window"
        [ Schema.parameter "until" ParameterTimestamp,
          Schema.parameter "until" ParameterTimestamp
        ]
    )
  assertEqual "owner can view a space" (Right Allowed) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") space
  assertEqual "non-member cannot view a space" (Right Denied) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId bob) (RelationName "view") space
  assertEqual "agency org member can view guest space" (Right Allowed) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId agencyUser) (RelationName "view") guestSpace
  assertEqual "guest org view does not grant act" (Right Denied) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId agencyUser) (RelationName "act") guestSpace
  assertEqual "userset subject grants member relation" (Right Allowed) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId agencyUser) (RelationName "member") usersetMemberSpace
  assertEqual "parent recursion grants view" (Right Allowed) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") childSpace
  assertEqual "intersection requires every branch" (Right Denied) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId user) (RelationName "audit") space
  assertEqual "intersection allows owner plus member" (Right Allowed) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId memberOwner) (RelationName "audit") auditedSpace
  assertEqual "exclusion allows member who is not owner" (Right Allowed) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId memberOnly) (RelationName "member_not_owner") exclusionSpace
  assertEqual "exclusion rejects owner" (Right Denied) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId memberOwner) (RelationName "member_not_owner") exclusionSpace
  let mixedBatch =
        [ BatchPair (SubjectId user) (RelationName "view") space,
          BatchPair (SubjectId bob) (RelationName "view") space,
          BatchPair (SubjectId user) (RelationName "audit") space,
          BatchPair (SubjectId memberOwner) (RelationName "member_not_owner") exclusionSpace
        ]
  assertEqual "batch agrees with single checks in input order" (Right [Right Allowed, Right Denied, Right Denied, Right Denied]) =<< checkMany consistencyStore tupleStore graph MinimizeLatency requestContext mixedBatch
  resolveCount <- newIORef 0
  assertEqual "batch with counted consistency still returns decisions" (Right [Right Allowed, Right Denied, Right Denied, Right Denied]) =<< checkMany (countingConsistencyStore resolveCount consistencyStore) tupleStore graph MinimizeLatency requestContext mixedBatch
  assertEqual "batch resolves consistency once" 1 =<< readIORef resolveCount
  {- E3. Every read reports the snapshot it was decided at, so a caller can chain a
  follow-up read at 'AtLeastAsFresh' that token.

  The batch carries /one/ token however many pairs it holds, and it is the same
  token a single check at the same consistency reports, because 'checkMany'
  resolves consistency once and evaluates every pair against that revision. A
  per-pair token would be four copies of one value pretending to be four facts. -}
  assertEqual "a check reports the snapshot it was decided at" (Right testToken) . fmap (view (#checkedAt)) =<< checkOutcome consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") space
  assertEqual "a batch reports exactly one token, equal to a single check's" (Right testToken) . fmap (view (#checkedAt)) =<< batchOutcome consistencyStore tupleStore graph MinimizeLatency requestContext mixedBatch
  let overlappingBatch =
        [ BatchPair (SubjectId user) (RelationName "view") space,
          BatchPair (SubjectId user) (RelationName "owner") space,
          BatchPair (SubjectId user) (RelationName "member") space
        ]
  batchReadCount <- newIORef 0
  assertEqual "overlapping batch returns decisions" (Right [Right Allowed, Right Allowed, Right Denied]) =<< checkMany consistencyStore (countingTupleStore batchReadCount tupleStore) graph MinimizeLatency requestContext overlappingBatch
  batchReads <- readIORef batchReadCount
  independentReadCount <- newIORef 0
  let independentStore :: TupleInterpreter
      independentStore = countingTupleStore independentReadCount tupleStore
  independentResults <-
    traverse
      ( \pair ->
          check consistencyStore independentStore graph MinimizeLatency requestContext (pair ^. #subject) (pair ^. #permission) (pair ^. #object)
      )
      overlappingBatch
  assertEqual "independent overlapping checks return decisions" [Right Allowed, Right Allowed, Right Denied] independentResults
  independentReads <- readIORef independentReadCount
  assertBool "batch shares subproblem reads" (batchReads < independentReads)
  let badReadSpace = ObjectRef {objectType = ObjectType "space", objectId = "bad-read"}
      badReadBatch =
        [ BatchPair (SubjectId user) (RelationName "view") space,
          BatchPair (SubjectId user) (RelationName "view") badReadSpace,
          BatchPair (SubjectId bob) (RelationName "view") space
        ]
  assertEqual "batch surfaces the failing pair and leaves the others intact" (Right [Right Allowed, Left (UnknownRelation "space#injected-missing-relation"), Right Denied]) =<< checkMany consistencyStore (erroringTupleStore badReadSpace tupleStore) graph MinimizeLatency requestContext badReadBatch
  assertEqual "delegation caveat allows matching autonomy and time" (Right Allowed) =<< check consistencyStore tupleStore graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") intention
  assertEqual "delegation caveat denies higher autonomy" (Right Denied) =<< check consistencyStore tupleStore graph MinimizeLatency adminContext (SubjectId user) (RelationName "view") intention
  assertEqual "delegation caveat is conditional with missing context" (Right (Conditional [CaveatObligation {caveat = CaveatName "within_autonomy", missingContext = ["requested_autonomy"]}])) =<< check consistencyStore tupleStore graph MinimizeLatency missingAutonomyContext (SubjectId user) (RelationName "view") intention
  assertEqual "expired delegation caveat denies access" (Right Denied) =<< check consistencyStore tupleStore graph MinimizeLatency expiredContext (SubjectId user) (RelationName "view") intention
  minLevelGraph <- either (fail . show) pure (compileSchema minLevelSchema)
  let minLevelStore = runTupleStoreInMemory [minLevelTuple]
  assertEqual "generic integer caveat allows sufficient clearance" (Right Allowed) =<< check consistencyStore minLevelStore minLevelGraph MinimizeLatency minLevelAllowedContext (SubjectId user) (RelationName "view") minLevelDocument
  assertEqual "generic integer caveat denies insufficient clearance" (Right Denied) =<< check consistencyStore minLevelStore minLevelGraph MinimizeLatency minLevelDeniedContext (SubjectId user) (RelationName "view") minLevelDocument
  assertEqual "generic integer caveat reports missing context" (Right (Conditional [CaveatObligation {caveat = CaveatName "min_level", missingContext = ["clearance"]}])) =<< check consistencyStore minLevelStore minLevelGraph MinimizeLatency (CaveatContext Map.empty) (SubjectId user) (RelationName "view") minLevelDocument
  let cursorState = LookupCursorState {version = 2, token = testToken, lastObject = Just childSpace, frontier = []}
      frontierCursorState =
        cursorState
          & #frontier
          .~ [ FrontierEntry {branchType = ObjectType "space", branchRelation = RelationName "member", branchOrdinal = 0, branchCursor = Just (StoreCursor "17"), branchExhausted = False},
               FrontierEntry {branchType = ObjectType "org", branchRelation = RelationName "member", branchOrdinal = 1, branchCursor = Nothing, branchExhausted = True}
             ]
  assertEqual "lookup cursor codec round-trips" (Right cursorState) (decodeLookupCursor (encodeLookupCursor cursorState))
  assertEqual "lookup cursor codec round-trips a frontier" (Right frontierCursorState) (decodeLookupCursor (encodeLookupCursor frontierCursorState))
  -- B9: a cursor is client-supplied text. Nothing may read at a revision taken
  -- from it without decode+validate.
  {- B7: one lookup request must read one snapshot. Confirming an intersection's
  candidates used to call `check`, which re-resolved the caller's Consistency per
  candidate -- so under MinimizeLatency or FullyConsistent a confirmation could
  read a different snapshot than the traversal that produced the candidate. -}
  lookupResolveCount <- newIORef 0
  assertEqual
    "cached lookup over an intersection confirms its candidates"
    (Right (lookupPage [allowed auditedSpace, allowed exclusionSpace] LookupExhausted))
    =<< lookupEngine noDeadline (countingConsistencyStore lookupResolveCount consistencyStore) tupleStore graph MinimizeLatency (lookupRequest (SubjectId memberOwner) (RelationName "audit") (ObjectType "space") requestContext (LookupLimit 10) Nothing)
  assertEqual "a lookup resolves consistency exactly once, confirmations included" 1 =<< readIORef lookupResolveCount

  {- The confirmations of one lookup share a memo. Both children inherit from one
  root, so confirming the second and third candidate must not re-evaluate the
  root's subtree. -}
  sharedMemoGraph <- either (fail . show) pure (compileSchema sharedMemoSchema)
  sharedMemoReads <- newIORef 0
  assertEqual
    "lookup over an exclusion confirms every inheriting candidate"
    (Right (lookupPage [allowed memoChildA, allowed memoChildB, allowed memoRoot] LookupExhausted))
    =<< lookupEngine noDeadline consistencyStore (countingStoreFor sharedMemoReads sharedMemoTuples) sharedMemoGraph MinimizeLatency (lookupRequest (SubjectId alice) (RelationName "enter") (ObjectType "space") requestContext (LookupLimit 10) Nothing)
  -- 17 reads with the memo threaded across the candidate list; 19 without, because
  -- each child would re-derive memo-root#inherited for itself. The saving is one
  -- read per candidate that shares a subproblem with an earlier one, so it grows
  -- with the candidate set rather than being a fixed discount.
  assertEqual "confirmations share subproblems through one memo" 17 =<< readIORef sharedMemoReads

  {- B8, confirmation half: a later page must not re-confirm what earlier pages
  already emitted. With LookupLimit 1 the watermark drops one more candidate on
  every page, so each page confirms strictly less than the one before it. -}
  let sharedMemoRequest cursor = lookupRequest (SubjectId alice) (RelationName "enter") (ObjectType "space") requestContext (LookupLimit 1) cursor
      pagedSharedMemoLookup readRef cursor = lookupEngine noDeadline consistencyStore (countingStoreFor readRef sharedMemoTuples) sharedMemoGraph MinimizeLatency (sharedMemoRequest cursor)
  firstPageReads <- newIORef 0
  firstPage <- pagedSharedMemoLookup firstPageReads Nothing
  firstCursor <- expectLookupHasMore "shared-memo page 1 has more" firstPage
  firstReads <- readIORef firstPageReads
  secondPageReads <- newIORef 0
  secondPage <- pagedSharedMemoLookup secondPageReads (Just firstCursor)
  secondCursor <- expectLookupHasMore "shared-memo page 2 has more" secondPage
  secondReads <- readIORef secondPageReads
  thirdPageReads <- newIORef 0
  thirdPage <- pagedSharedMemoLookup thirdPageReads (Just secondCursor)
  thirdReads <- readIORef thirdPageReads
  assertEqual "shared-memo page 1 emits the first object" (Right (lookupPage [allowed memoChildA] (LookupHasMore firstCursor))) firstPage
  assertEqual "shared-memo page 2 emits the second object" (Right (lookupPage [allowed memoChildB] (LookupHasMore secondCursor))) secondPage
  assertEqual "shared-memo page 3 emits the last object" (Right (lookupPage [allowed memoRoot] LookupExhausted)) thirdPage
  assertBool ("page 2 confirms less than page 1 (" <> show secondReads <> " < " <> show firstReads <> ")") (secondReads < firstReads)
  assertBool ("page 3 confirms less than page 2 (" <> show thirdReads <> " < " <> show secondReads <> ")") (thirdReads < secondReads)
  assertLookupObjects
    "paged shared-memo lookup concatenates to the single-call result"
    [allowed memoChildA, allowed memoChildB, allowed memoRoot]
    =<< collectAllLookupPages noDeadline consistencyStore (runTupleStoreInMemory sharedMemoTuples) sharedMemoGraph (sharedMemoRequest Nothing)

  let strictLookupWithCursor cursor =
        lookupEngine noDeadline strictConsistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId user) (RelationName "view") (ObjectType "space") requestContext (LookupLimit 10) (Just cursor))
  assertEqual "a forged v1 lookup cursor is rejected, not obeyed" (Left (InvalidCursor "lookup-v1|13:test-revision|0:|0:")) =<< strictLookupWithCursor forgedLookupCursor
  assertEqual "a malformed v2 lookup cursor is rejected" (Left (InvalidCursor "lookup-v2|4:oops")) =<< strictLookupWithCursor garbageLookupCursor
  assertEqual "a lookup cursor minted by another datastore is rejected" (Left (InvalidConsistencyToken "token datastore does not match this en datastore")) =<< strictLookupWithCursor foreignLookupCursor
  assertEqual "a lookup cursor carrying an unmintable token is rejected" (Left (MalformedConsistencyToken "token is not an in-memory token")) =<< strictLookupWithCursor tamperedTokenLookupCursor
  -- The happy path still pages: a cursor this datastore minted is obeyed.
  assertEqual "a validly minted lookup cursor is obeyed" (Right (lookupPage [allowed space] LookupExhausted)) =<< strictLookupWithCursor (encodeLookupCursor LookupCursorState {version = 2, token = testToken, lastObject = Just childSpace, frontier = []})
  validPublic <- either (fail . show) pure (validateSchema publicSchema)
  let publicGraph = compile validPublic
      publicStore = runTupleStoreInMemory [publicTuple]
  assertBool "public view has a wildcard user entrypoint" (hasEntry (relationRef "space" "view") (SubjectSelector (ObjectType "user") Nothing True) Reachability.Direct False validPublic)
  assertEqual "wildcard subject grants concrete users" (Right Allowed) =<< check consistencyStore publicStore publicGraph MinimizeLatency requestContext (SubjectId bob) (RelationName "view") publicSpace
  assertEqual "wildcard subject does not match userset subjects" (Right Denied) =<< check consistencyStore publicStore publicGraph MinimizeLatency requestContext (SubjectSet guestOrg (RelationName "member")) (RelationName "view") publicSpace
  assertEqual "lookup includes public wildcard rows for concrete users" (Right (lookupPage [allowed publicSpace] LookupExhausted)) =<< lookupEngine noDeadline consistencyStore publicStore publicGraph MinimizeLatency (lookupRequest (SubjectId bob) (RelationName "view") (ObjectType "space") requestContext (LookupLimit 10) Nothing)
  publicExpansion <- expandEngine consistencyStore publicStore publicGraph MinimizeLatency (expandRequest publicSpace (RelationName "view") requestContext (ExpandLimit 20) Nothing)
  assertBool "expand renders wildcard subjects" (treeHasSubject (SubjectWildcard (ObjectType "user")) publicExpansion)
  streamingGraph <- either (fail . show) pure (compileSchema streamingSchema)
  let streamingStore = runTupleStoreInMemory streamingTuples
      expectedFolders = allowed <$> sort folders
  streamedFolders <- collectAllLookupPages noDeadline consistencyStore streamingStore streamingGraph (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 500) Nothing)
  assertLookupObjects "streaming lookup returns every reachable folder across pages" expectedFolders streamedFolders
  assertLookupObjects "streaming lookup returns the same set with small pages" expectedFolders =<< collectAllLookupPages noDeadline consistencyStore streamingStore streamingGraph (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 100) Nothing)
  {- B8, deadline half. The 1,200-folder relation spans two store pages, so the
  drain loop polls the budget exactly once, between them.

  With no budget, the poll interrupts the traversal. The page carries no objects
  and the watermark does not move, because the folders read from the first store
  page are an arbitrary subset of the answer, not its smallest members: emitting
  them and advancing the watermark would silently drop everything smaller that the
  unread page still holds. So an interrupted lookup says "truncated, nothing yet",
  and one store page is all it reads.

  This assertion is inverted from the one it replaces. That one fed a budget of
  zero polls and still expected a full 500-object page, which is finding B8 written
  down as a requirement: the deadline relabelled the result after doing all the
  work. -}
  interruptedReads <- newIORef 0
  interruptedDeadlineRef <- newIORef 0
  interruptedPage <- lookupEngine (budgetedDeadline interruptedDeadlineRef) consistencyStore (countingStoreFor interruptedReads streamingTuples) streamingGraph MinimizeLatency (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 500) Nothing)
  interruptedCursor <- expectLookupTruncated "an exhausted budget truncates with a cursor" interruptedPage
  assertEqual "an interrupted lookup emits nothing" (Right (lookupPage [] (LookupTruncated interruptedCursor))) interruptedPage
  assertEqual "an interrupted lookup stops after one store page" 1 =<< readIORef interruptedReads
  assertLookupObjects
    "resuming an interrupted lookup loses nothing"
    expectedFolders
    =<< collectAllLookupPages noDeadline consistencyStore streamingStore streamingGraph (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 500) (Just interruptedCursor))

  {- One poll of budget is exactly enough to reach the second store page. The
  traversal completes, so the page is full and the watermark moves; the budget is
  spent by the time paging asks, so the state is still LookupTruncated and the
  cursor resumes the remainder. This is the case the old test thought it was
  exercising. -}
  truncatedReads <- newIORef 0
  truncatedDeadlineRef <- newIORef 1
  truncatedPage <- lookupEngine (budgetedDeadline truncatedDeadlineRef) consistencyStore (countingStoreFor truncatedReads streamingTuples) streamingGraph MinimizeLatency (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 500) Nothing)
  truncatedCursor <- expectLookupTruncated "deadline-bounded lookup truncates with a cursor" truncatedPage
  assertEqual "a lookup with budget for the second page reads both" 2 =<< readIORef truncatedReads
  resumedFolders <- collectAllLookupPages noDeadline consistencyStore streamingStore streamingGraph (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 500) (Just truncatedCursor))
  assertLookupObjects "deadline cursor resumes remaining lookup results" (drop 500 expectedFolders) resumedFolders
  crowdedExpansion <- expandEngine consistencyStore (runTupleStoreInMemory expandTuples) streamingGraph MinimizeLatency (expandRequest crowdedFolder (RelationName "viewer") requestContext (ExpandLimit 1500) Nothing)
  assertEqual "expand drains multi-page object rows before applying result cap" (Right (1000, ExpandTruncated (ExpandCursor "1000"))) (fmap (\tree -> (length (tree ^. #children), tree ^. #state)) crowdedExpansion)
  assertEqual "probe returns the matching row" (Right [tupleRow 1 (Tuple {object = space, relation = RelationName "owner", subject = SubjectId user, caveat = Nothing})]) =<< probe consistencyStore tupleStore space (RelationName "owner") [SubjectId user]
  assertEqual "probe returns nothing for a non-member" (Right []) =<< probe consistencyStore tupleStore space (RelationName "owner") [SubjectId bob]
  assertEqual "probe carries the caveat name and payload" (Right [Just autonomyCaveat]) =<< fmap (fmap (fmap (\row -> (row ^. #tuple) ^. #caveat))) (probe consistencyStore tupleStore intention (RelationName "delegate") [SubjectId user])
  let wideStore = runTupleStoreInMemory wideTuples
  assertEqual "wide relation: direct member checks Allowed" (Right Allowed) =<< check consistencyStore wideStore streamingGraph MinimizeLatency requestContext (SubjectId wideMember) (RelationName "viewer") wideFolder
  assertEqual "wide relation: non-member checks Denied" (Right Denied) =<< check consistencyStore wideStore streamingGraph MinimizeLatency requestContext (SubjectId bob) (RelationName "viewer") wideFolder
  wideReadCount <- newIORef 0
  assertEqual "wide relation member check is Allowed under a counting store" (Right Allowed) =<< check consistencyStore (countingStoreFor wideReadCount wideTuples) streamingGraph MinimizeLatency requestContext (SubjectId wideMember) (RelationName "viewer") wideFolder
  wideReads <- readIORef wideReadCount
  assertEqual "wide relation member check costs one probe, not a scan" 1 wideReads
  groupGraph <- either (fail . show) pure (compileSchema groupSchema)
  groupReadCount <- newIORef 0
  assertEqual "membership through one of many groups is Allowed" (Right Allowed) =<< check consistencyStore (countingStoreFor groupReadCount manyGroupTuples) groupGraph MinimizeLatency requestContext (SubjectId groupUser) (RelationName "member") manyGroupSpace
  groupReads <- readIORef groupReadCount
  assertBool ("nested-group membership issues fewer reads than there are groups, got " <> show groupReads) (groupReads < length groupOrgs)
  assertEqual "nested-group membership costs a probe, a drain, and one batched query" 3 groupReads
  assertEqual "membership through a group the user is not in is Denied" (Right Denied) =<< check consistencyStore (runTupleStoreInMemory manyGroupTuples) groupGraph MinimizeLatency requestContext (SubjectId bob) (RelationName "member") manyGroupSpace
  assertEqual
    "caveats on both edges of a nested-group path compose into both obligations"
    (Right (Conditional [CaveatObligation {caveat = CaveatName "min_level", missingContext = ["clearance"]}, CaveatObligation {caveat = CaveatName "min_rank", missingContext = ["rank"]}]))
    =<< check consistencyStore (runTupleStoreInMemory caveatedGroupTuples) groupGraph MinimizeLatency (CaveatContext Map.empty) (SubjectId groupUser) (RelationName "member") caveatedGroupSpace
  cyclicGraph <- either (fail . show) pure (compileSchema cyclicSchema)
  let cyclicStore = runTupleStoreInMemory cyclicTuples
  assertEqual "cycle does not poison an unrelated union branch" (Right Allowed) =<< check consistencyStore cyclicStore cyclicGraph MinimizeLatency requestContext (SubjectId carol) (RelationName "view") docD
  assertEqual "cycle-only path returns Denied, not an error" (Right Denied) =<< check consistencyStore cyclicStore cyclicGraph MinimizeLatency requestContext (SubjectId dave) (RelationName "view") docD
  roomGraph <- either (fail . show) pure (compileSchema roomSchema)
  let roomStore = runTupleStoreInMemory roomTuples
  assertEqual "exclusion over conditional base evaluates the subtrahend" (Right Denied) =<< check consistencyStore roomStore roomGraph MinimizeLatency missingAutonomyContext (SubjectId erin) (RelationName "enter") roomR
  assertEqual "conditional base with no ban stays Conditional" (Right (Conditional [CaveatObligation {caveat = CaveatName "within_autonomy", missingContext = ["requested_autonomy"]}])) =<< check consistencyStore roomStore roomGraph MinimizeLatency missingAutonomyContext (SubjectId frank) (RelationName "enter") roomR
  assertEqual
    "conditional base and conditional ban merge both obligations"
    (Right (Conditional [CaveatObligation {caveat = CaveatName "within_autonomy", missingContext = ["requested_autonomy"]}, CaveatObligation {caveat = CaveatName "min_clearance", missingContext = ["clearance"]}]))
    =<< check consistencyStore (runTupleStoreInMemory caveatedBanTuples) roomGraph MinimizeLatency missingAutonomyContext (SubjectId erin) (RelationName "enter") roomR
  -- Symbolic evaluation cannot ask whether a caveat passes, so a caveated grant
  -- no longer settles a union and no longer hides a malformed sibling row. An
  -- \*unconditional* grant still does, which is the case EP-39 introduced and
  -- EP-40 blessed.
  assertEqual
    "an unknown caveat beside a satisfied caveated grant fails the check"
    (Left (UnknownRelation "unknown caveat: ghost"))
    =<< check consistencyStore (runTupleStoreInMemory ghostBesideCaveatedTuples) graph MinimizeLatency requestContext (SubjectId user) (RelationName "delegate") intention
  assertEqual
    "an unconditional grant still short-circuits past an unknown caveat"
    (Right Allowed)
    =<< check consistencyStore (runTupleStoreInMemory ghostBesideUncaveatedTuples) graph MinimizeLatency requestContext (SubjectId user) (RelationName "delegate") intention
  assertEqual "self-parent cycle yields Denied via cycle-as-empty" (Right Denied) =<< check consistencyStore recursiveTupleStore graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") recursiveSpace
  deepChainGraph <- either (fail . show) pure (compileSchema deepChainSchema)
  assertEqual "acyclic chain deeper than the depth budget still errors" (Left ResolutionLimitExceeded) =<< check consistencyStore (runTupleStoreInMemory deepChainTuples) deepChainGraph MinimizeLatency requestContext (SubjectId user) (RelationName "view") (deepSpace 1)

  {- The three budget fields are configuration, not constants, and each is pinned
  against the default it overrides. A pair rather than a single assertion, because
  "this errors under maxDepth = 3" is also true of a chain that errors for any
  reason, and "this returns 1200 objects" is also true of a pageLimit that was
  never read. -}
  assertEqual "a four-space chain resolves under the default depth budget" (Right Allowed) =<< check consistencyStore (runTupleStoreInMemory deepChainTuples) deepChainGraph MinimizeLatency requestContext (SubjectId user) (RelationName "view") shallowChainRoot
  assertEqual "the same chain exceeds a maxDepth of three" (Left ResolutionLimitExceeded) =<< checkBudgeted (defaultEvaluationBudget & #maxDepth .~ 3) consistencyStore (runTupleStoreInMemory deepChainTuples) deepChainGraph MinimizeLatency requestContext (SubjectId user) (RelationName "view") shallowChainRoot
  {- pageLimit is a batch size, not a semantics knob: draining makes it invisible to
  the answer. So the result-set assertion alone would pass against an engine that
  ignored the field entirely -- it is the store-read count that shows the batch size
  was used. Reading 1,200 rows ten at a time is also 120 store pages, which is where
  a cursor that advanced by 2*start rather than start+limit would lose rows. -}
  assertLookupObjects "a tenth-size read page returns the identical lookup result set" expectedFolders =<< collectAllLookupPagesBudgeted (defaultEvaluationBudget & #pageLimit .~ 10) noDeadline consistencyStore streamingStore streamingGraph (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 500) Nothing)
  defaultPageReads <- newIORef 0
  _ <- lookupEngineBudgeted defaultEvaluationBudget noDeadline consistencyStore (countingStoreFor defaultPageReads streamingTuples) streamingGraph MinimizeLatency (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 500) Nothing)
  assertEqual "a 1200-row relation is two store pages at the default batch size" 2 =<< readIORef defaultPageReads
  smallPageReads <- newIORef 0
  _ <- lookupEngineBudgeted (defaultEvaluationBudget & #pageLimit .~ 10) noDeadline consistencyStore (countingStoreFor smallPageReads streamingTuples) streamingGraph MinimizeLatency (lookupRequest (SubjectId paginator) (RelationName "viewer") (ObjectType "folder") requestContext (LookupLimit 500) Nothing)
  assertEqual "the same relation is 120 store pages at a batch size of ten" 120 =<< readIORef smallPageReads
  assertEqual "a smaller result cap truncates the expand tree sooner" (Right (5, ExpandTruncated (ExpandCursor "5"))) . fmap (\tree -> (length (tree ^. #children), tree ^. #state)) =<< expandBudgeted (defaultEvaluationBudget & #resultCap .~ 5) consistencyStore (runTupleStoreInMemory expandTuples) streamingGraph MinimizeLatency (expandRequest crowdedFolder (RelationName "viewer") requestContext (ExpandLimit 1500) Nothing)
  assertEqual "expand reports a cycle rather than hiding the branch" (Left (CycleDetected "space:recursive-space#view")) =<< expandEngine consistencyStore recursiveTupleStore graph MinimizeLatency (expandRequest recursiveSpace (RelationName "view") requestContext (ExpandLimit 10) Nothing)
  taintGraph <- either (fail . show) pure (compileSchema taintSchema)
  assertEqual "a cycle-tainted decision is not memoized across batch pairs" (Right [Right Allowed, Right Allowed]) =<< checkMany consistencyStore (runTupleStoreInMemory taintTuples) taintGraph MinimizeLatency requestContext [BatchPair (SubjectId carol) (RelationName "x") taintNode, BatchPair (SubjectId carol) (RelationName "y") taintNode]
  unionShortCircuitReads <- newIORef 0
  assertEqual "owner check is Allowed" (Right Allowed) =<< check consistencyStore (countingTupleStore unionShortCircuitReads tupleStore) graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") space
  shortCircuitReads <- readIORef unionShortCircuitReads
  assertEqual "union stops at the first branch that proves Allowed" 1 shortCircuitReads
  assertEqual "union is Allowed-absorbing" Allowed (Decision.union [Conditional [obligation "a" ["x"]], Allowed])
  assertEqual "union keeps obligations when nothing is Allowed" (Conditional [obligation "a" ["x"]]) (Decision.union [Conditional [obligation "a" ["x"]], Denied])
  assertEqual "exclusion: Denied base ignores the subtrahend" Denied (Decision.exclusionDecisions Denied Allowed)
  assertEqual "exclusion: unconditional subtraction denies a conditional base" Denied (Decision.exclusionDecisions (Conditional [obligation "a" ["x"]]) Allowed)
  assertEqual "exclusion: Allowed base with Denied subtrahend allows" Allowed (Decision.exclusionDecisions Allowed Denied)
  assertEqual "exclusion: Allowed base carries the subtrahend's obligations" (Conditional [obligation "b" ["y"]]) (Decision.exclusionDecisions Allowed (Conditional [obligation "b" ["y"]]))
  assertEqual "exclusion: conditional base with Denied subtrahend stays conditional" (Conditional [obligation "a" ["x"]]) (Decision.exclusionDecisions (Conditional [obligation "a" ["x"]]) Denied)
  assertEqual "exclusion: two conditionals merge and deduplicate" (Conditional [obligation "a" ["x"], obligation "b" ["y"]]) (Decision.exclusionDecisions (Conditional [obligation "a" ["x"]]) (Conditional [obligation "a" ["x"], obligation "b" ["y"]]))
  assertEqual "lookup returns direct and recursive view spaces" (Right (lookupPage [allowed childSpace, allowed space] LookupExhausted)) =<< lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId user) (RelationName "view") (ObjectType "space") requestContext (LookupLimit 10) Nothing)
  assertEqual "lookup follows userset subjects" (Right (lookupPage [allowed guestSpace, allowed sharedItem, allowed usersetMemberSpace] LookupExhausted)) =<< lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId agencyUser) (RelationName "view") (ObjectType "space") requestContext (LookupLimit 10) Nothing)
  assertEqual "lookup confirms intersection candidates" (Right (lookupPage [allowed auditedSpace, allowed exclusionSpace] LookupExhausted)) =<< lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId memberOwner) (RelationName "audit") (ObjectType "space") requestContext (LookupLimit 10) Nothing)
  assertEqual "lookup omits denied intersection candidates" (Right (lookupPage [] LookupExhausted)) =<< lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId memberOnly) (RelationName "audit") (ObjectType "space") requestContext (LookupLimit 10) Nothing)
  assertEqual "lookup confirms exclusion candidates" (Right (lookupPage [allowed exclusionSpace] LookupExhausted)) =<< lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId memberOnly) (RelationName "member_not_owner") (ObjectType "space") requestContext (LookupLimit 10) Nothing)
  assertEqual "lookup preserves caveat obligations" (Right (lookupPage [conditional intention [CaveatObligation {caveat = CaveatName "within_autonomy", missingContext = ["requested_autonomy"]}]] LookupExhausted)) =<< lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId user) (RelationName "view") (ObjectType "intention") missingAutonomyContext (LookupLimit 10) Nothing)
  let childCursor = encodeLookupCursor LookupCursorState {version = 2, token = testToken, lastObject = Just childSpace, frontier = []}
  assertEqual "lookup paginates deterministically first page" (Right (lookupPage [allowed childSpace] (LookupHasMore childCursor))) =<< lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId user) (RelationName "view") (ObjectType "space") requestContext (LookupLimit 1) Nothing)
  assertEqual "lookup paginates deterministically second page" (Right (lookupPage [allowed space] LookupExhausted)) =<< lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId user) (RelationName "view") (ObjectType "space") requestContext (LookupLimit 1) (Just childCursor))
  {- E3, the paging half. A lookup resolves consistency once and every page reads
  that snapshot, so page two reports the token page one did -- taken from the
  cursor's /validated/ token rather than resolved afresh, which is what makes a
  multi-page lookup one answer rather than several. -}
  firstPageToken <- fmap (fmap (view (#checkedAt))) (lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId user) (RelationName "view") (ObjectType "space") requestContext (LookupLimit 1) Nothing))
  secondPageToken <- fmap (fmap (view (#checkedAt))) (lookupEngine noDeadline consistencyStore tupleStore graph MinimizeLatency (lookupRequest (SubjectId user) (RelationName "view") (ObjectType "space") requestContext (LookupLimit 1) (Just childCursor)))
  assertEqual "a resumed lookup page reports the first page's token" firstPageToken secondPageToken
  assertEqual "a lookup page reports the snapshot it was evaluated at" (Right testToken) firstPageToken
  spaceExpansion <- expandEngine consistencyStore tupleStore graph MinimizeLatency (expandRequest space (RelationName "view") requestContext (ExpandLimit 20) Nothing)
  assertEqual "expand reports the snapshot it was taken at" (Right testToken) (fmap (view (#checkedAt)) spaceExpansion)
  assertBool "expand includes direct owner subject" (treeHasSubject (SubjectId user) spaceExpansion)
  childExpansion <- expandEngine consistencyStore tupleStore graph MinimizeLatency (expandRequest childSpace (RelationName "view") requestContext (ExpandLimit 20) Nothing)
  assertBool "expand includes parent userset" (treeHasUserset space (RelationName "view") childExpansion)
  usersetExpansion <- expandEngine consistencyStore tupleStore graph MinimizeLatency (expandRequest usersetMemberSpace (RelationName "member") requestContext (ExpandLimit 20) Nothing)
  assertBool "expand expands userset subjects" (treeHasSubject (SubjectId agencyUser) usersetExpansion)
  intentionExpansion <- expandEngine consistencyStore tupleStore graph MinimizeLatency (expandRequest intention (RelationName "view") requestContext (ExpandLimit 20) Nothing)
  assertBool "expand includes caveat markers" (treeHasCaveat (CaveatName "within_autonomy") intentionExpansion)
  assertBool "expand preserves the view union operator" (treeHasUnion spaceExpansion)
  -- `member` is a flat This relation with two direct rows, so paging still applies to it.
  -- `audit` no longer pages: its intersection is one atomic child (asserted just below).
  assertEqual "expand paginates top-level children" (Right (ExpandHasMore (ExpandCursor "1"))) =<< fmap (fmap expandState) (expandEngine consistencyStore tupleStore graph MinimizeLatency (expandRequest exclusionSpace (RelationName "member") requestContext (ExpandLimit 1) Nothing))
  auditExpansion <- expandEngine consistencyStore tupleStore graph MinimizeLatency (expandRequest auditedSpace (RelationName "audit") requestContext (ExpandLimit 20) Nothing)
  assertBool "expand preserves the audit intersection operator" (treeHasIntersection auditExpansion)
  assertEqual "expand renders one child per conjunct" (Right [2]) (fmap (fmap conjunctCount . (view (#children))) auditExpansion)
  assertBool "expand finds both conjuncts' subjects through the intersection" (all (\relation -> treeHasUserset auditedSpace (RelationName relation) auditExpansion) ["owner", "member"])
  -- Operator nodes are atomic under paging: a limit of 1 cannot split a conjunction.
  assertEqual "expand never splits an operator node across pages" (Right (1, ExpandExhausted)) =<< fmap (fmap (\tree -> (length (tree ^. #children), tree ^. #state))) (expandEngine consistencyStore tupleStore graph MinimizeLatency (expandRequest auditedSpace (RelationName "audit") requestContext (ExpandLimit 1) Nothing))
  exclusionExpansion <- expandEngine consistencyStore tupleStore graph MinimizeLatency (expandRequest exclusionSpace (RelationName "member_not_owner") requestContext (ExpandLimit 20) Nothing)
  let exclusionSides = treeExclusionSides exclusionExpansion
      onEachSide predicate = fmap (\(granted, subtracted) -> (any predicate granted, any predicate subtracted)) exclusionSides
  assertEqual "expand grants the member-only subject without subtracting it" (Just (True, False)) (onEachSide (nodeHasSubject (SubjectId memberOnly)))
  assertEqual "expand carves the owner grant out on the subtract side alone" (Just (False, True)) (onEachSide (nodeHasUserset exclusionSpace (RelationName "owner")))
  assertEqual "expand shows the member-and-owner subject on both sides of the exclusion" (Just (True, True)) (onEachSide (nodeHasSubject (SubjectId memberOwner)))
  -- Every kikan conjunct expands to exactly one node, so the assertions above cannot tell
  -- "one child per conjunct" from "all branches concatenated". `reviewer` intersects a
  -- two-row `This` with a computed userset, which can: concatenation yields three children
  -- where the conjunction has two.
  branchGraph <- either (fail . show) pure (compileSchema branchSchema)
  branchExpansion <- expandEngine consistencyStore (runTupleStoreInMemory branchTuples) branchGraph MinimizeLatency (expandRequest reviewDoc (RelationName "reviewer") requestContext (ExpandLimit 20) Nothing)
  assertEqual "expand renders one child per conjunct, not one per row" (Just 2) (fmap length (treeConjuncts branchExpansion))
  assertEqual "expand keeps a multi-row conjunct whole, as a union of its rows" (Just [2, 1]) (fmap (fmap branchWidth) (treeConjuncts branchExpansion))
  testRecursiveLookup
  let contextOperand = OperandParam FromContext (CaveatParameterName "level")
      payloadOperand = OperandParam FromPayload (CaveatParameterName "limit")
      choice = PredMember contextOperand [ValueInteger 1, ValueInteger 2]
      equal = PredCompare CmpEq contextOperand payloadOperand
      unequal = PredCompare CmpNe contextOperand payloadOperand
      predicate = PredAnd [PredOr [equal, unequal], PredNot choice, PredTrue]
  assertEqual
    "render caveat Boolean composition and operands"
    "(context.level == payload.limit | context.level != payload.limit) & !(context.level in [1, 2]) & true"
    (renderCaveatPredicate predicate)
  flip traverse_ [(CmpLt, "<"), (CmpLe, "<="), (CmpGt, ">"), (CmpGe, ">=")] \(comparison, symbol) ->
    assertEqual
      "render caveat comparison"
      ("context.level " <> symbol <> " payload.limit")
      (renderCaveatPredicate (PredCompare comparison contextOperand payloadOperand))
  testExplain
  pure ()

sampleTuple :: Tuple
sampleTuple =
  Tuple
    { object = intention,
      relation = RelationName "delegate",
      subject = SubjectId user,
      caveat = Just autonomyCaveat
    }

sampleUsersetQuery :: UsersetQuery
sampleUsersetQuery =
  UsersetQuery
    { queryType = ObjectType "intention",
      queryRelation = RelationName "delegate",
      querySubjects = [SubjectId user],
      queryLimit = 100,
      queryCursor = Just (StoreCursor "after-row-10")
    }

sampleTuplePage :: TuplePage
sampleTuplePage =
  TuplePage
    { rows =
        [ TupleRow
            { pageKey = 1,
              rowId = TupleRowId "tuple-1",
              tuple = sampleTuple,
              createdAt = Revision "snapshot-created",
              deletedAt = Nothing
            }
        ],
      state = HasMore (StoreCursor "after-row-1")
    }

sampleDecision :: CheckDecision
sampleDecision =
  Conditional
    [ CaveatObligation
        { caveat = CaveatName "within_autonomy",
          missingContext = ["requested_autonomy"]
        }
    ]

sampleLookupRequest :: LookupRequest
sampleLookupRequest =
  LookupRequest
    { subject = SubjectId user,
      permission = RelationName "view",
      objectType = ObjectType "space",
      context = requestContext,
      limit = LookupLimit 50,
      cursor = Nothing
    }

sampleLookupPage :: LookupPage
sampleLookupPage =
  LookupPage
    { objects = [allowed space],
      state = LookupTruncated (LookupCursor "cursor"),
      checkedAt = testToken
    }

sampleExpandRequest :: ExpandRequest
sampleExpandRequest =
  ExpandRequest
    { object = space,
      permission = RelationName "view",
      context = requestContext,
      limit = ExpandLimit 25,
      cursor = Nothing
    }

sampleExpandTree :: ExpandTree
sampleExpandTree =
  ExpandTree
    { root = space,
      permission = RelationName "view",
      children = [],
      state = ExpandExhausted,
      checkedAt = testToken
    }

sampleCaveatDefinition :: CaveatDefinition
sampleCaveatDefinition =
  CaveatDefinition
    { name = CaveatName "within_autonomy",
      parameters =
        Map.fromList
          [ (CaveatParameterName "requested_autonomy", ParameterEnum ["read", "act"]),
            (CaveatParameterName "autonomy", ParameterEnum ["read", "act", "admin"]),
            (CaveatParameterName "current_time", ParameterTimestamp),
            (CaveatParameterName "until", ParameterTimestamp)
          ],
      predicate =
        PredAnd
          [ PredCompare
              CmpLe
              (OperandParam FromContext (CaveatParameterName "requested_autonomy"))
              (OperandParam FromPayload (CaveatParameterName "autonomy")),
            PredCompare
              CmpLe
              (OperandParam FromContext (CaveatParameterName "current_time"))
              (OperandParam FromPayload (CaveatParameterName "until"))
          ]
    }

testSchemaParserDirect :: IO ()
testSchemaParserDirect = do
  let compactSchemaText =
        Text.unlines
          [ "object user {}",
            "object space {",
            "  relation owner: user",
            "  relation parent: space",
            "  permission view = owner | parent->view",
            "}"
          ]
  assertEqual "parseSchema parses compact schema text" (Right quotedSchemaFixture) (SchemaParse.parseSchema compactSchemaText)
  parsed <- either (fail . show) pure (SchemaParse.parseSchema compactSchemaText)
  assertBool "parseSchema output validates" (isRight (validateSchema parsed))
  assertBool "parseSchema rejects malformed permissions" (isLeft (SchemaParse.parseSchema "object space {\n  permission view owner\n}"))
  assertBool "parseSchema rejects objects missing closing braces" (isLeft (SchemaParse.parseSchema "object space {\n  relation owner: user"))
  assertLeftEq
    "parseSchema reports schema assembly errors"
    (SchemaViolation "duplicate relation declared: space#owner")
    ( SchemaParse.parseSchema $
        Text.unlines
          [ "object user {}",
            "object space {",
            "  relation owner: user",
            "  relation owner: user",
            "}"
          ]
    )
  assertEqual "parseSchema supports intersection, exclusion, and grouped rewrites" (Right rewriteOperatorSchema) (SchemaParse.parseSchema rewriteOperatorSchemaText)
  assertBool "parseSchema rejects unbalanced rewrite grouping" (isLeft (SchemaParse.parseSchema "object user {}\nobject space {\n  relation a: user\n  permission view = (a | a\n}"))

rewriteOperatorSchemaText :: Text
rewriteOperatorSchemaText =
  Text.unlines
    [ "object user {}",
      "object space {",
      "  relation editor: user",
      "  relation active: user",
      "  relation banned: user",
      "  relation a: user",
      "  relation b: user",
      "  relation c: user",
      "  permission audit = editor & active",
      "  permission member_not_banned = editor but not banned",
      "  permission grouped = (a | b) & c",
      "}"
    ]

rewriteOperatorSchema :: Schema
rewriteOperatorSchema =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    spaceObject <-
      Schema.object
        "space"
        [ Schema.relation "editor" [Schema.subject "user"] Schema.this,
          Schema.relation "active" [Schema.subject "user"] Schema.this,
          Schema.relation "banned" [Schema.subject "user"] Schema.this,
          Schema.relation "a" [Schema.subject "user"] Schema.this,
          Schema.relation "b" [Schema.subject "user"] Schema.this,
          Schema.relation "c" [Schema.subject "user"] Schema.this,
          Schema.permission "audit" (Schema.allOf (Schema.computed "editor") [Schema.computed "active"]),
          Schema.permission "member_not_banned" (Schema.minus (Schema.computed "editor") (Schema.computed "banned")),
          Schema.permission "grouped" (Schema.allOf (Schema.anyOf (Schema.computed "a") [Schema.computed "b"]) [Schema.computed "c"])
        ]
    Schema.build [userObject, spaceObject]

testSchemaParserCaveats :: IO ()
testSchemaParserCaveats = do
  assertEqual "parseSchema supports caveats and caveated rewrites" (Right caveatParserSchema) (SchemaParse.parseSchema caveatParserSchemaText)
  assertBool "parseSchema caveat output validates" (isRight (SchemaParse.parseSchema caveatParserSchemaText >>= validateSchema))
  assertBool "parseSchema validation rejects unknown caveat references" (isLeft (SchemaParse.parseSchema unknownCaveatSchemaText >>= validateSchema))
  assertBool "parseSchema validation rejects unknown caveat parameters" (isLeft (SchemaParse.parseSchema unknownCaveatParameterSchemaText >>= validateSchema))

caveatParserSchemaText :: Text
caveatParserSchemaText =
  Text.unlines
    [ "caveat request_allowed(allowed: bool) {",
      "  context.allowed == true",
      "}",
      "caveat complex(flag: bool, clearance: integer, level: integer, now: timestamp, mode: enum[read, act], name: text) {",
      "  true & context.clearance >= payload.level & context.clearance > 0 & context.level < 10 & context.level <= 7 & context.name != \"blocked\" & context.now <= timestamp(\"2026-06-24T12:00:00Z\") & context.mode in [enum(\"read\"), enum(\"act\")] & !(context.flag == false) | context.name == \"admin\"",
      "}",
      "object user {}",
      "object document {",
      "  relation viewer: user",
      "  permission view = viewer with request_allowed",
      "}"
    ]

caveatParserSchema :: Schema
caveatParserSchema =
  testSchemaOrError $ do
    requestAllowed <-
      Schema.caveatWith
        "request_allowed"
        [Schema.parameter "allowed" ParameterBool]
        (Schema.cmpEq (Schema.ctxParam "allowed") (Schema.litBool True))
    complex <-
      Schema.caveatWith
        "complex"
        [ Schema.parameter "flag" ParameterBool,
          Schema.parameter "clearance" ParameterInteger,
          Schema.parameter "level" ParameterInteger,
          Schema.parameter "now" ParameterTimestamp,
          Schema.parameter "mode" (ParameterEnum ["read", "act"]),
          Schema.parameter "name" ParameterText
        ]
        ( Schema.predOr
            [ Schema.predAnd
                [ Schema.predTrue,
                  Schema.cmpGe (Schema.ctxParam "clearance") (Schema.payloadParam "level"),
                  Schema.cmpGt (Schema.ctxParam "clearance") (Schema.litInteger 0),
                  Schema.cmpLt (Schema.ctxParam "level") (Schema.litInteger 10),
                  Schema.cmpLe (Schema.ctxParam "level") (Schema.litInteger 7),
                  Schema.cmpNe (Schema.ctxParam "name") (Schema.litText "blocked"),
                  Schema.cmpLe (Schema.ctxParam "now") (Schema.litTimestamp testTimestamp),
                  Schema.predMember (Schema.ctxParam "mode") [ValueEnum "read", ValueEnum "act"],
                  Schema.predNot (Schema.cmpEq (Schema.ctxParam "flag") (Schema.litBool False))
                ],
              Schema.cmpEq (Schema.ctxParam "name") (Schema.litText "admin")
            ]
        )
    userObject <- Schema.object "user" []
    documentObject <-
      Schema.object
        "document"
        [ Schema.relation "viewer" [Schema.subject "user"] Schema.this,
          Schema.permission "view" (Schema.caveated "request_allowed" (Schema.computed "viewer"))
        ]
    Schema.buildWithCaveats [requestAllowed, complex] [userObject, documentObject]

testTimestamp :: UTCTime
testTimestamp =
  case iso8601ParseM "2026-06-24T12:00:00Z" of
    Just value -> value
    Nothing -> error "invalid test timestamp"

unknownCaveatSchemaText :: Text
unknownCaveatSchemaText =
  Text.unlines
    [ "object user {}",
      "object document {",
      "  relation viewer: user",
      "  permission view = viewer with missing_caveat",
      "}"
    ]

unknownCaveatParameterSchemaText :: Text
unknownCaveatParameterSchemaText =
  Text.unlines
    [ "caveat bad(allowed: bool) {",
      "  context.missing == true",
      "}",
      "object user {}"
    ]

testCacheOperations :: IO ()
testCacheOperations = do
  cache <- newCache CacheConfig {enabled = True, maxEntries = 2} :: IO (Cache Text Int)
  assertEqual "cache miss returns Nothing" Nothing =<< lookupCache cache "missing"
  insertCache cache "a" 1
  assertEqual "cache hit returns inserted value" (Just 1) =<< lookupCache cache "a"
  insertCache cache "b" 2
  insertCache cache "c" 3
  assertEqual "bounded cache evicts oldest entry" Nothing =<< lookupCache cache "a"
  assertEqual
    "cache stats count hits, misses, inserts, and evictions"
    CacheStats {hits = 1, misses = 2, inserts = 3, evictions = 1}
    =<< cacheStats cache

  {- A disabled cache writes nothing at all, so its stats stay zero. Counting the
  miss meant a compare-and-swap on one shared cell per read of a feature nobody
  enabled -- pure contention, and a hit rate with no operational meaning. -}
  disabledCache <- newCache CacheConfig {enabled = False, maxEntries = 2} :: IO (Cache Text Int)
  insertCache disabledCache "a" 1
  assertEqual "disabled cache always misses" Nothing =<< lookupCache disabledCache "a"
  assertEqual
    "disabled cache records nothing at all"
    CacheStats {hits = 0, misses = 0, inserts = 0, evictions = 0}
    =<< cacheStats disabledCache

  {- Eviction is FIFO on insertion ordinal, and re-inserting a key must retire that
  key's previous ordinal.

  The order matters, and most orders cannot see the bug. Here "a" is written at
  ordinal 0 and rewritten at ordinal 2, so a stale index holds both 0 -> "a" and
  2 -> "a". Inserting "c" then evicts the minimum ordinal, finds 0 -> "a", and
  throws away the entry just refreshed -- while "b", genuinely the oldest at
  ordinal 1, survives. Asserting the cache stayed bounded would not notice: it is
  bounded either way, and exactly one entry is gone. Only asking *which* entry
  survived catches it. -}
  reinsertCache <- newCache CacheConfig {enabled = True, maxEntries = 2} :: IO (Cache Text Int)
  insertCache reinsertCache "a" 1
  insertCache reinsertCache "b" 2
  insertCache reinsertCache "a" 10
  insertCache reinsertCache "c" 3
  assertEqual "a re-inserted key is not evicted ahead of an older one" (Just 10) =<< lookupCache reinsertCache "a"
  assertEqual "the genuinely oldest entry is the victim" Nothing =<< lookupCache reinsertCache "b"
  assertEqual "the newest entry survives" (Just 3) =<< lookupCache reinsertCache "c"

  decisionCache <- newCache CacheConfig {enabled = True, maxEntries = 10} :: IO (Cache DecisionKey Text)
  let baseKey = sampleDecisionKey
  insertCache decisionCache baseKey "cached"
  assertEqual "decision cache hits identical key" (Just "cached") =<< lookupCache decisionCache baseKey
  assertEqual "decision key separates schema hash" Nothing =<< lookupCache decisionCache (sampleDecisionKeyWith (SchemaHash "schema:other") testRevision requestContext)
  assertEqual "decision key separates revision" Nothing =<< lookupCache decisionCache (sampleDecisionKeyWith (SchemaHash "schema:kikan") (Revision "revision:other") requestContext)
  assertEqual "decision key separates caveat context" Nothing =<< lookupCache decisionCache (sampleDecisionKeyWith (SchemaHash "schema:kikan") testRevision adminContext)

  let objectKey = ObjectRelationReadKey (Revision "r1") space (RelationName "view") 10 Nothing
  assertBool "tuple read key separates cursor" (objectKey /= ObjectRelationReadKey (Revision "r1") space (RelationName "view") 10 (Just (StoreCursor "after")))
  assertBool "tuple read key separates read shape" (objectKey /= StartingWithUserReadKey (Revision "r1") sampleUsersetQuery)

sampleDecisionKey :: DecisionKey
sampleDecisionKey =
  sampleDecisionKeyWith (SchemaHash "schema:kikan") testRevision requestContext

sampleDecisionKeyWith :: SchemaHash -> Revision -> CaveatContext -> DecisionKey
sampleDecisionKeyWith keySchemaHash keyRevision keyContext =
  DecisionKey
    { datastoreId = DatastoreId "primary",
      schemaHash = keySchemaHash,
      revision = keyRevision,
      subject = SubjectId user,
      permission = RelationName "view",
      object = space,
      context = keyContext
    }

-- | Deduplication keeps first-occurrence order, and dedupes on the whole value.
--
-- Both properties have a plausible wrong implementation that most assertions miss.
-- @Set.toAscList . Set.fromList@ dedupes correctly and sorts, which reorders a
-- 'Conditional' payload a client compares; only an input whose first-occurrence
-- order differs from its sorted order can see that, so @within_autonomy@ comes
-- before @min_clearance@ here. And an implementation keyed on 'caveat' alone would
-- collapse two obligations naming the same caveat with different missing keys,
-- silently dropping one of the keys the caller must supply.
testDedupeObligations :: IO ()
testDedupeObligations = do
  let obligation caveat missing = CaveatObligation {caveat = CaveatName caveat, missingContext = missing}
  assertEqual
    "dedupe keeps first-occurrence order rather than sorted order"
    [obligation "within_autonomy" ["requested_autonomy"], obligation "min_clearance" ["clearance"]]
    ( Decision.dedupeObligations
        [ obligation "within_autonomy" ["requested_autonomy"],
          obligation "min_clearance" ["clearance"],
          obligation "within_autonomy" ["requested_autonomy"]
        ]
    )
  assertEqual
    "dedupe separates obligations that name one caveat but need different context"
    [obligation "window" ["from"], obligation "window" ["until"]]
    (Decision.dedupeObligations [obligation "window" ["from"], obligation "window" ["until"], obligation "window" ["from"]])

-- | The in-memory conformance store pages a relation of any width without
-- skipping rows.
--
-- Its store cursor is a row ordinal, and until 2026-07-09 a continuation resumed by
-- dropping @start@ elements from an /already-zipped/ list. That made each page's
-- outgoing cursor @2 * start@ instead of @start + limit@, so from the third page on
-- the store skipped rows and then reported 'Exhausted' as though it had read them
-- all. Every engine drains through this path, so a check could deny a subject whose
-- granting tuple sat in a skipped window.
--
-- Nothing caught it because the widest fixture in the suite spanned two pages, and
-- two pages is exactly where the bug begins. This test drives the store directly at
-- a page limit small enough to need four pages, and asserts the /rows/, not the
-- page count: a store that returns four pages and loses the middle two still
-- returns four pages.
testStorePaging :: IO ()
testStorePaging = do
  let pagedRows =
        [ Tuple pagedFolder (RelationName "viewer") (SubjectId (pagedUser index)) Nothing
        | index <- [1 .. pagedRowCount]
        ]
      -- The store can now raise WritePreconditionFailed, so it demands an Error
      -- handler even for a read-only drain. It stays pure regardless.
      drained =
        either (error . show) id $
          runPureEff (runErrorNoCallStack @EnError (runTupleStoreInMemory pagedRows (drainPaged Nothing [])))
  assertEqual
    "the in-memory store drains every row of a relation spanning four pages"
    [SubjectId (pagedUser index) | index <- [1 .. pagedRowCount]]
    (fmap ((view (#subject)) . (view (#tuple))) drained)

-- | The public mutable store is a historical interpreter, not another fixture list.
--
-- These assertions drive only exported effects. Together they pin the behaviors that
-- distinguish it from 'En.Conformance.Kikan': exact snapshots, stable row identities,
-- strict token/cursor ownership, real garbage collection, and the complete current
-- mutation surface.
testMutableInMemoryStore :: IO ()
testMutableInMemoryStore = do
  world <- MutableStore.newInMemoryWorld
  initialRevision <- expectMutable "read initial revision" =<< runMutable world headRevision
  initialCheck <-
    expectMutable "check before write"
      =<< runMutable
        world
        (Check.check mutableGraph FullyConsistent mutableContext (SubjectId mutableAlice) mutableView mutableDocument)
  assertEqual "mutable store: check is denied before write" Denied (initialCheck ^. #decision)

  writeToken <- expectMutable "write grant" =<< runMutable world (writeTuples [mutableGrant])
  exactPage <-
    expectMutable "read exact write snapshot"
      =<< runMutable world (readMutableAt (AtExactSnapshot writeToken) mutableDocument mutableViewer 10 Nothing)
  assertEqual "mutable store: a write is visible at its token" [mutableGrant] (fmap (view (#tuple)) (exactPage ^. #rows))

  allowedAfterWrite <-
    expectMutable "check after write"
      =<< runMutable
        world
        (Check.check mutableGraph (AtLeastAsFresh writeToken) mutableContext (SubjectId mutableAlice) mutableView mutableDocument)
  assertEqual "mutable store: check becomes allowed after write" Allowed (allowedAfterWrite ^. #decision)

  lookupAfterWrite <-
    expectMutable "lookup after write"
      =<< runMutable
        world
        ( Lookup.lookup
            mutableGraph
            FullyConsistent
            (lookupRequest (SubjectId mutableAlice) mutableView (ObjectType "document") mutableContext (LookupLimit 10) Nothing)
        )
  assertEqual "mutable store: lookup observes a written grant" [allowed mutableDocument] (lookupAfterWrite ^. #objects)

  _identicalToken <- expectMutable "touch identical grant" =<< runMutable world (writeTuples [mutableGrant])
  identicalPage <-
    expectMutable "read after identical touch"
      =<< runMutable world (readMutableAt FullyConsistent mutableDocument mutableViewer 10 Nothing)
  assertEqual "mutable store: an identical touch preserves one live row" [mutableGrant] (fmap (view (#tuple)) (identicalPage ^. #rows))

  headBeforeFailure <- expectMutable "head before precondition failure" =<< runMutable world headRevision
  failedWrite <-
    runMutable
      world
      ( applyTupleWrites
          TupleWriteRequest
            { preconditions = [TupleMustNotExist (exactTupleFilter mutableGrant)],
              writes = [mutableOtherGrant],
              deletes = []
            }
      )
  assertEqual
    "mutable store: a failed precondition is typed"
    (Left (WritePreconditionFailed "must-not-exist: document:alpha#viewer@user:alice"))
    failedWrite
  headAfterFailure <- expectMutable "head after precondition failure" =<< runMutable world headRevision
  assertEqual "mutable store: a failed precondition does not advance head" headBeforeFailure headAfterFailure

  _replacementToken <-
    expectMutable "replace grant caveat"
      =<< runMutable world (writeTuples [Tuple mutableDocument mutableViewer (SubjectId mutableAlice) (Just mutableCaveat)])
  replacementPage <-
    expectMutable "read caveat replacement"
      =<< runMutable world (readMutableAt FullyConsistent mutableDocument mutableViewer 10 Nothing)
  assertEqual
    "mutable store: a differing caveat replaces the live row"
    [Just mutableCaveat]
    (fmap ((view (#caveat)) . (view (#tuple))) (replacementPage ^. #rows))

  deleteToken <- expectMutable "delete grant" =<< runMutable world (deleteTuples [mutableGrant])
  deletedPage <-
    expectMutable "read after delete"
      =<< runMutable world (readMutableAt FullyConsistent mutableDocument mutableViewer 10 Nothing)
  assertEqual "mutable store: delete hides the live row" [] (deletedPage ^. #rows)
  oldPage <-
    expectMutable "read pre-delete exact snapshot"
      =<< runMutable world (readMutableAt (AtExactSnapshot writeToken) mutableDocument mutableViewer 10 Nothing)
  assertEqual "mutable store: exact snapshot survives delete" [mutableGrant] (fmap (view (#tuple)) (oldPage ^. #rows))

  deniedAfterDelete <-
    expectMutable "check after delete"
      =<< runMutable
        world
        (Check.check mutableGraph FullyConsistent mutableContext (SubjectId mutableAlice) mutableView mutableDocument)
  assertEqual "mutable store: check becomes denied after delete" Denied (deniedAfterDelete ^. #decision)

  writeRevision <-
    (view (#revision)) <$> (expectMutable "resolve write token" =<< runMutable world (resolveConsistency (AtExactSnapshot writeToken)))
  deleteRevision <-
    (view (#revision)) <$> (expectMutable "resolve delete token" =<< runMutable world (resolveConsistency (AtExactSnapshot deleteToken)))
  touchChanges <-
    expectMutable "read touch changes"
      =<< runMutable world (readChanges initialRevision writeRevision Nothing 10 Nothing)
  assertEqual
    "mutable store: changelog reports the entering row"
    [TupleChange ChangeTouch mutableGrant (TupleRowId "mem-row:1")]
    (touchChanges ^. #changes)
  netChanges <-
    expectMutable "read net changes"
      =<< runMutable world (readChanges initialRevision deleteRevision Nothing 10 Nothing)
  assertEqual "mutable store: a created-then-deleted grant is a net no-op" [] (netChanges ^. #changes)

  newerToken <- expectMutable "write newer grant" =<< runMutable world (writeTuples [mutableOtherGrant])
  resolvedFresh <-
    expectMutable "resolve at least as fresh"
      =<< runMutable world (resolveConsistency (AtLeastAsFresh deleteToken))
  newerHead <- expectMutable "read newer head" =<< runMutable world headRevision
  assertEqual "mutable store: at-least-as-fresh chooses current head" newerHead (resolvedFresh ^. #revision)
  assertBool "mutable store: the newer write minted another token" (newerToken /= deleteToken)

  testMutablePagination
  testMutableFilters
  testMutableFailuresAndReaping

testMutablePagination :: IO ()
testMutablePagination = do
  world <- MutableStore.newInMemoryWorld
  let grants =
        [ Tuple mutableDocument mutableViewer (SubjectId (ObjectRef (ObjectType "user") ("user-" <> showText index))) Nothing
        | index <- [1 :: Int .. 5]
        ]
      interleaved =
        Tuple mutableDocument mutableViewer (SubjectId (ObjectRef (ObjectType "user") "user-6")) Nothing
  snapshotToken <- expectMutable "write pagination fixture" =<< runMutable world (writeTuples grants)
  firstPage <-
    expectMutable "read pagination first page"
      =<< runMutable world (readMutableAt (AtExactSnapshot snapshotToken) mutableDocument mutableViewer 2 Nothing)
  firstCursor <-
    case (firstPage ^. #state) of
      HasMore cursor -> pure cursor
      other -> fail ("mutable store: expected first page cursor, got " <> show other)
  _ <- expectMutable "interleave pagination write" =<< runMutable world (writeTuples [interleaved])
  secondPage <-
    expectMutable "read pagination second page"
      =<< runMutable world (readMutableAt (AtExactSnapshot snapshotToken) mutableDocument mutableViewer 2 (Just firstCursor))
  secondCursor <-
    case (secondPage ^. #state) of
      HasMore cursor -> pure cursor
      other -> fail ("mutable store: expected second page cursor, got " <> show other)
  thirdPage <-
    expectMutable "read pagination third page"
      =<< runMutable world (readMutableAt (AtExactSnapshot snapshotToken) mutableDocument mutableViewer 2 (Just secondCursor))
  assertEqual
    "mutable store: row-id cursors survive an interleaved write"
    grants
    (fmap (view (#tuple)) ((firstPage ^. #rows) <> (secondPage ^. #rows) <> (thirdPage ^. #rows)))
  assertEqual "mutable store: fixed snapshot pagination exhausts" Exhausted (thirdPage ^. #state)

testMutableFilters :: IO ()
testMutableFilters = do
  world <- MutableStore.newInMemoryWorld
  _ <-
    expectMutable "write filter fixture"
      =<< runMutable world (writeTuples [mutableGrant, mutableOtherGrant])
  let aliceFilter = subjectFilter "user" "alice"
  matchCount <-
    expectMutable "count mutable relationships"
      =<< runMutable world do
        ResolvedConsistency {revision} <- resolveConsistency FullyConsistent
        countRelationships revision aliceFilter
  assertEqual "mutable store: relationship count sees both grants" 2 matchCount
  listed <-
    expectMutable "list mutable relationships"
      =<< runMutable world do
        ResolvedConsistency {revision} <- resolveConsistency FullyConsistent
        readRelationships revision aliceFilter 10 Nothing
  assertEqual "mutable store: relationship read returns both grants" 2 (length (listed ^. #rows))
  (deletedCount, _) <-
    expectMutable "delete mutable relationships"
      =<< runMutable world (deleteRelationships (objectTypeFilter "document"))
  assertEqual "mutable store: delete-by-filter reports both rows" 2 deletedCount
  remaining <-
    expectMutable "read after mutable filter delete"
      =<< runMutable world do
        ResolvedConsistency {revision} <- resolveConsistency FullyConsistent
        readAllTuples revision 10 Nothing
  assertEqual "mutable store: delete-by-filter retires matches" [] (remaining ^. #rows)

testMutableFailuresAndReaping :: IO ()
testMutableFailuresAndReaping = do
  world <- MutableStore.newInMemoryWorld
  foreignWorld <- MutableStore.newInMemoryWorld
  writeToken <- expectMutable "write reap fixture" =<< runMutable world (writeTuples [mutableGrant])
  foreignToken <- expectMutable "write foreign fixture" =<< runMutable foreignWorld (writeTuples [mutableGrant])
  assertEqual
    "mutable store: a foreign-world token is rejected"
    (Left (InvalidConsistencyToken "token datastore does not match this in-memory world"))
    =<< runMutable world (resolveConsistency (AtExactSnapshot foreignToken))
  assertEqual
    "mutable store: a malformed token is rejected"
    (Left (MalformedConsistencyToken "token is not an in-memory token"))
    =<< runMutable world (resolveConsistency (AtExactSnapshot (ConsistencyToken "not-a-token")))
  currentRevision <- expectMutable "read revision for bad cursor" =<< runMutable world headRevision
  assertEqual
    "mutable store: a malformed cursor is rejected"
    (Left (InvalidCursor "not-a-cursor"))
    =<< runMutable world (readObjectRelation currentRevision mutableDocument mutableViewer 10 (Just (StoreCursor "not-a-cursor")))

  _ <- expectMutable "delete reap fixture" =<< runMutable world (deleteTuples [mutableGrant])
  _ <- expectMutable "advance past delete" =<< runMutable world (writeTuples [])
  horizon <- expectMutable "advance mutable gc horizon" =<< runMutable world advanceGcHorizon
  reaped <- expectMutable "reap mutable history" =<< runMutable world (reapDeletedTuples horizon)
  assertEqual "mutable store: reaping drops the deleted historical row" 1 reaped
  assertEqual
    "mutable store: reaping expires an older exact token"
    (Left (ConsistencyTokenExpired "token is older than the in-memory garbage-collection horizon"))
    =<< runMutable world (resolveConsistency (AtExactSnapshot writeToken))

runMutable ::
  MutableStore.InMemoryWorld ->
  Eff TestEffects a ->
  IO (Either EnError a)
runMutable world =
  runEff . runErrorNoCallStack . MutableStore.runInMemoryStores world

expectMutable :: String -> Either EnError a -> IO a
expectMutable label =
  either (fail . ((label <> ": ") <>) . show) pure

readMutableAt ::
  (ConsistencyStore :> es, TupleStore :> es) =>
  Consistency ->
  ObjectRef ->
  RelationName ->
  Int ->
  Maybe StoreCursor ->
  Eff es TuplePage
readMutableAt consistency object relation limit cursor = do
  ResolvedConsistency {revision} <- resolveConsistency consistency
  readObjectRelation revision object relation limit cursor

mutableSchema :: Schema
mutableSchema =
  testSchemaOrError do
    userObject <- Schema.object "user" []
    documentObject <-
      Schema.object
        "document"
        [ Schema.relation "viewer" [Schema.subject "user"] Schema.this,
          Schema.permission "view" (Schema.computed "viewer")
        ]
    Schema.build [userObject, documentObject]

mutableGraph :: ReachabilityGraph
mutableGraph =
  either (error . show) id (compileSchema mutableSchema)

mutableContext :: CaveatContext
mutableContext =
  CaveatContext Map.empty

mutableAlice :: ObjectRef
mutableAlice =
  ObjectRef (ObjectType "user") "alice"

mutableDocument :: ObjectRef
mutableDocument =
  ObjectRef (ObjectType "document") "alpha"

mutableOtherDocument :: ObjectRef
mutableOtherDocument =
  ObjectRef (ObjectType "document") "beta"

mutableViewer :: RelationName
mutableViewer =
  RelationName "viewer"

mutableView :: RelationName
mutableView =
  RelationName "view"

mutableGrant :: Tuple
mutableGrant =
  Tuple mutableDocument mutableViewer (SubjectId mutableAlice) Nothing

mutableOtherGrant :: Tuple
mutableOtherGrant =
  Tuple mutableOtherDocument mutableViewer (SubjectId mutableAlice) Nothing

mutableCaveat :: TupleCaveat
mutableCaveat =
  TupleCaveat (CaveatName "test_only") (CaveatPayload Map.empty)

-- | The filter fixture, chosen so every subject shape and the caveat constraint are
-- each distinguished by at least one filter below: a concrete subject, a type wildcard
-- (stored flattened as object id @*@), a userset, and a caveated grant.
filterTuples :: [Tuple]
filterTuples =
  [ Tuple space (RelationName "owner") (SubjectId user) Nothing,
    Tuple space (RelationName "viewer") (SubjectWildcard (ObjectType "user")) Nothing,
    Tuple space (RelationName "member") (SubjectSet guestOrg (RelationName "member")) Nothing,
    Tuple intention (RelationName "delegate") (SubjectId user) (Just autonomyCaveat),
    Tuple guestSpace (RelationName "owner") (SubjectId bob) Nothing
  ]

-- | A 'RelationshipFilter' built positionally, in field order: object type, object id,
-- relation, subject type, subject id, subject relation, caveat name.
--
-- Spelled as a constructor application rather than a record update over
-- 'anyRelationshipFilter' because @objectType@ and friends are field names of several
-- types in scope here, and type-directed disambiguation of an ambiguous record update is
-- a mechanism GHC has scheduled for removal. Naming the constructor resolves the fields
-- outright.
mkFilter ::
  Maybe Text ->
  Maybe Text ->
  Maybe Text ->
  Maybe Text ->
  Maybe Text ->
  SubjectRelationFilter ->
  Maybe Text ->
  RelationshipFilter
mkFilter objectType objectId relation subjectType subjectId subjectRelation caveatName =
  RelationshipFilter
    { objectType = ObjectType <$> objectType,
      objectId,
      relation = RelationName <$> relation,
      subjectType = ObjectType <$> subjectType,
      subjectId,
      subjectRelation,
      caveatName = CaveatName <$> caveatName
    }

objectTypeFilter :: Text -> RelationshipFilter
objectTypeFilter objectType =
  mkFilter (Just objectType) Nothing Nothing Nothing Nothing AnySubjectRelation Nothing

subjectFilter :: Text -> Text -> RelationshipFilter
subjectFilter subjectType subjectId =
  mkFilter Nothing Nothing Nothing (Just subjectType) (Just subjectId) AnySubjectRelation Nothing

testRelationshipFilterValidation :: IO ()
testRelationshipFilterValidation = do
  let accepts label relationshipFilter =
        assertBool
          ("validateRelationshipFilter accepts " <> label)
          (isRight (validateRelationshipFilter relationshipFilter))
      -- Compared against the exact message, not merely 'isLeft': the reason reaches the
      -- caller as an HTTP 400 body, so it is part of the contract.
      rejects reason relationshipFilter =
        assertEqual
          ("validateRelationshipFilter rejects with: " <> Text.unpack reason)
          (Left reason)
          (() <$ validateRelationshipFilter relationshipFilter)

  accepts "an object-anchored filter" (objectTypeFilter "space")
  accepts "a subject-anchored filter" (subjectFilter "user" "alice")
  accepts
    "a filter anchored on both ends"
    (mkFilter (Just "space") Nothing Nothing (Just "user") Nothing AnySubjectRelation Nothing)
  accepts
    "a caveat constraint under an anchor"
    (mkFilter (Just "space") Nothing Nothing Nothing Nothing AnySubjectRelation (Just "within_autonomy"))
  accepts
    "an exact subject relation under a subjectType"
    (mkFilter Nothing Nothing Nothing (Just "org") (Just "acme") (ExactSubjectRelation (RelationName "member")) Nothing)
  accepts
    "an unanchored relation constraint alongside an anchor"
    (mkFilter Nothing Nothing (Just "viewer") (Just "user") Nothing AnySubjectRelation Nothing)

  rejects "filter must constrain objectType or subjectType" anyRelationshipFilter
  -- The residual-only shapes: legal fields, but nothing for an index to anchor on, so
  -- each of these would be a sequential scan of relation_tuple.
  rejects
    "filter must constrain objectType or subjectType"
    (mkFilter Nothing Nothing (Just "viewer") Nothing Nothing AnySubjectRelation Nothing)
  rejects
    "filter must constrain objectType or subjectType"
    (mkFilter Nothing Nothing Nothing Nothing Nothing AnySubjectRelation (Just "within_autonomy"))
  rejects
    "filter objectId requires objectType"
    (mkFilter Nothing (Just "project-x") Nothing (Just "user") Nothing AnySubjectRelation Nothing)
  rejects
    "filter subjectId requires subjectType"
    (mkFilter (Just "space") Nothing Nothing Nothing (Just "alice") AnySubjectRelation Nothing)
  rejects
    "filter subjectRelation requires subjectType"
    (mkFilter (Just "space") Nothing Nothing Nothing Nothing (ExactSubjectRelation (RelationName "member")) Nothing)
  rejects
    "filter subjectRelation requires subjectType"
    (mkFilter (Just "space") Nothing Nothing Nothing Nothing NoSubjectRelation Nothing)

-- | The candidate schema every 'checkTupleAgainstSchema' case is judged against.
--
-- @post#reader@ deliberately accepts three subject shapes — a concrete user, the user
-- wildcard, and a @group#member@ userset — so a tuple can be legal on @reader@ and orphaned
-- on @author@, which accepts only the first.
schemaCheckSchema :: Schema
schemaCheckSchema =
  either (error . ("invalid schema-check fixture: " <>) . show) id $ do
    clearance <-
      Schema.caveatWith
        "clearance"
        [ Schema.parameter "level" (ParameterEnum ["low", "high"]),
          Schema.parameter "active" ParameterBool
        ]
        Schema.predTrue
    userObject <- Schema.object "user" []
    groupObject <- Schema.object "group" [Schema.relation "member" [Schema.subject "user"] Schema.this]
    postObject <-
      Schema.object
        "post"
        [ Schema.relation "author" [Schema.subject "user"] Schema.this,
          Schema.relation
            "reader"
            [Schema.subject "user", Schema.wildcardSubject "user", Schema.userset "group" "member"]
            Schema.this,
          Schema.permission "view" (Schema.anyOf (Schema.computed "author") [Schema.computed "reader"])
        ]
    Schema.buildWithCaveats [clearance] [userObject, groupObject, postObject]

-- | @\<objectType\>:1#\<relation\>\@\<subject\>@, optionally caveated.
--
-- The object type is a parameter rather than something a caller patches in with a record
-- update: @object@ is a field of five types in this test module, and a record update on it
-- resolves only by type-directed disambiguation that GHC is removing.
schemaCheckTupleOn :: Text -> Text -> Subject -> Maybe TupleCaveat -> Tuple
schemaCheckTupleOn objectType relation subject caveat =
  Tuple
    { object = ObjectRef {objectType = ObjectType objectType, objectId = "1"},
      relation = RelationName relation,
      subject,
      caveat
    }

-- | 'schemaCheckTupleOn' on @post@, the type the fixture schema models.
schemaCheckTuple :: Text -> Subject -> Maybe TupleCaveat -> Tuple
schemaCheckTuple =
  schemaCheckTupleOn "post"

clearancePayload :: [(Text, CaveatValue)] -> Maybe TupleCaveat
clearancePayload entries =
  Just TupleCaveat {name = CaveatName "clearance", payload = CaveatPayload (Map.fromList entries)}

testSchemaCheck :: IO ()
testSchemaCheck = do
  valid <- either (fail . show) pure (validateSchema schemaCheckSchema)
  let reasonOf tuple = (view (#reason)) <$> checkTupleAgainstSchema valid tuple
      aliceUser = SubjectId ObjectRef {objectType = ObjectType "user", objectId = "alice"}
      engMembers = SubjectSet ObjectRef {objectType = ObjectType "group", objectId = "eng"} (RelationName "member")
      userWildcard = SubjectWildcard (ObjectType "user")

  -- The negative case: a fully legal tuple is not an orphan. Every assertion below is only
  -- meaningful because this one holds.
  assertEqual
    "a concrete subject on a relation that allows it is not an orphan"
    Nothing
    (reasonOf (schemaCheckTuple "author" aliceUser Nothing))
  assertEqual
    "a wildcard subject on a relation that allows it is not an orphan"
    Nothing
    (reasonOf (schemaCheckTuple "reader" userWildcard Nothing))
  assertEqual
    "a userset subject on a relation that allows it is not an orphan"
    Nothing
    (reasonOf (schemaCheckTuple "reader" engMembers Nothing))
  assertEqual
    "a well-typed caveat payload is not an orphan"
    Nothing
    (reasonOf (schemaCheckTuple "author" aliceUser (clearancePayload [("level", ValueEnum "high"), ("active", ValueBool True)])))
  -- Adding a caveat parameter must stay a compatible change, so a payload that omits a
  -- declared parameter is legal. This is the assertion that says so.
  assertEqual
    "a payload omitting a declared parameter is not an orphan"
    Nothing
    (reasonOf (schemaCheckTuple "author" aliceUser (clearancePayload [("level", ValueEnum "low")])))

  assertEqual
    "an object type absent from the schema orphans its tuples"
    (Just (OrphanUnknownObjectType (ObjectType "comment")))
    (reasonOf (schemaCheckTupleOn "comment" "author" aliceUser Nothing))
  assertEqual
    "a relation absent from an existing object type orphans its tuples"
    (Just (OrphanUnknownRelation (ObjectType "post") (RelationName "editor")))
    (reasonOf (schemaCheckTuple "editor" aliceUser Nothing))
  assertEqual
    "a subject whose object type is absent orphans its tuple"
    (Just (OrphanUnknownSubjectType (ObjectType "service")))
    (reasonOf (schemaCheckTuple "author" (SubjectId ObjectRef {objectType = ObjectType "service", objectId = "bot"}) Nothing))
  assertEqual
    "a userset over an absent object type orphans its tuple"
    (Just (OrphanUnknownSubjectType (ObjectType "team")))
    ( reasonOf
        (schemaCheckTuple "reader" (SubjectSet ObjectRef {objectType = ObjectType "team", objectId = "x"} (RelationName "member")) Nothing)
    )
  assertEqual
    "a userset over an absent relation orphans its tuple"
    (Just (OrphanUnknownRelation (ObjectType "group") (RelationName "admin")))
    ( reasonOf
        (schemaCheckTuple "reader" (SubjectSet ObjectRef {objectType = ObjectType "group", objectId = "eng"} (RelationName "admin")) Nothing)
    )

  -- Narrowing allowedSubjects. `author` accepts a concrete user and nothing else, so each
  -- of the other two shapes is disallowed there while being legal on `reader`.
  assertEqual
    "a userset subject on a relation that allows only concrete subjects is disallowed"
    (Just (OrphanDisallowedSubject engMembers))
    (reasonOf (schemaCheckTuple "author" engMembers Nothing))
  assertEqual
    "a wildcard subject on a relation with no wildcard allowance is disallowed"
    (Just (OrphanDisallowedSubject userWildcard))
    (reasonOf (schemaCheckTuple "author" userWildcard Nothing))
  -- A permission is a Relation with no allowed subjects, so a tuple written on one is
  -- disallowed rather than unknown. Nothing can be directly assigned to a computed set.
  assertEqual
    "a tuple written on a permission is a disallowed subject"
    (Just (OrphanDisallowedSubject aliceUser))
    (reasonOf (schemaCheckTuple "view" aliceUser Nothing))

  assertEqual
    "a caveat absent from the schema orphans its tuple"
    (Just (OrphanUnknownCaveat (CaveatName "gone")))
    ( reasonOf
        (schemaCheckTuple "author" aliceUser (Just TupleCaveat {name = CaveatName "gone", payload = CaveatPayload Map.empty}))
    )
  assertEqual
    "a payload value of the wrong type orphans its tuple"
    (Just (OrphanCaveatPayloadMismatch (CaveatName "clearance") ["active: expected bool, stored integer"]))
    (reasonOf (schemaCheckTuple "author" aliceUser (clearancePayload [("active", ValueInteger 1)])))
  assertEqual
    "a payload key that is not a declared parameter orphans its tuple"
    (Just (OrphanCaveatPayloadMismatch (CaveatName "clearance") ["colour: not a parameter of this caveat"]))
    (reasonOf (schemaCheckTuple "author" aliceUser (clearancePayload [("colour", ValueText "red")])))
  -- Narrowing an enum's members strands payloads carrying a dropped member.
  assertEqual
    "a payload enum value outside the declared members orphans its tuple"
    (Just (OrphanCaveatPayloadMismatch (CaveatName "clearance") ["level: expected enum(low|high), stored enum value medium"]))
    (reasonOf (schemaCheckTuple "author" aliceUser (clearancePayload [("level", ValueEnum "medium")])))
  -- Every offending key is reported, ordered by key, not just the first.
  assertEqual
    "every offending payload key is reported, ordered by key"
    ( Just
        ( OrphanCaveatPayloadMismatch
            (CaveatName "clearance")
            [ "active: expected bool, stored text",
              "zzz: not a parameter of this caveat"
            ]
        )
    )
    (reasonOf (schemaCheckTuple "author" aliceUser (clearancePayload [("zzz", ValueBool True), ("active", ValueText "yes")])))

  -- One reason per tuple: an absent object type shadows the relation and subject questions,
  -- which cannot be asked of a type the schema does not have.
  assertEqual
    "an orphan reports exactly the first thing wrong with it"
    (Just (OrphanUnknownObjectType (ObjectType "comment")))
    (reasonOf (schemaCheckTupleOn "comment" "editor" (SubjectId ObjectRef {objectType = ObjectType "service", objectId = "bot"}) Nothing))

  assertEqual
    "an orphan renders as one operator-readable line"
    "ORPHAN post:1#editor@user:alice — relation post#editor not in candidate schema"
    (renderTupleOrphan TupleOrphan {tuple = schemaCheckTuple "editor" aliceUser Nothing, reason = OrphanUnknownRelation (ObjectType "post") (RelationName "editor")})
  assertEqual
    "a caveated orphan names its caveat in the rendered tuple"
    "ORPHAN post:1#author@user:alice[gone] — caveat gone not in candidate schema"
    ( renderTupleOrphan
        TupleOrphan
          { tuple = schemaCheckTuple "author" aliceUser (Just TupleCaveat {name = CaveatName "gone", payload = CaveatPayload Map.empty}),
            reason = OrphanUnknownCaveat (CaveatName "gone")
          }
    )

-- | The pass drains every page of the store, not just the first.
--
-- The in-memory store pages at whatever limit it is given, so a fixture larger than one page
-- is the only way to catch a drain that stops early — which is what a 'Truncated' state
-- mishandled as "done" would do.
testValidateTuplesAgainstSchema :: IO ()
testValidateTuplesAgainstSchema = do
  valid <- either (fail . show) pure (validateSchema schemaCheckSchema)
  let aliceUser = SubjectId ObjectRef {objectType = ObjectType "user", objectId = "alice"}
      legal = schemaCheckTuple "author" aliceUser Nothing
      orphanRelation = schemaCheckTuple "editor" aliceUser Nothing
      orphanSubject = schemaCheckTuple "author" (SubjectId ObjectRef {objectType = ObjectType "service", objectId = "bot"}) Nothing
      run :: [Tuple] -> Either EnError OrphanReport
      run tuples =
        runPureEff (runErrorNoCallStack (runTupleStoreInMemory tuples (validateTuplesAgainstSchema valid testRevision)))

  assertEqual
    "a store whose every tuple fits the schema yields no orphans"
    (Right OrphanReport {scanned = 1, orphans = []})
    (run [legal])
  assertEqual
    "the pass reports each orphan once, counts every live tuple, and leaves legal tuples alone"
    ( Right
        OrphanReport
          { scanned = 3,
            orphans =
              [ TupleOrphan {tuple = orphanRelation, reason = OrphanUnknownRelation (ObjectType "post") (RelationName "editor")},
                TupleOrphan {tuple = orphanSubject, reason = OrphanUnknownSubjectType (ObjectType "service")}
              ]
          }
    )
    (run [legal, orphanRelation, orphanSubject])
  -- "0 orphans" over an empty store and over a million grants are different reports.
  assertEqual
    "an empty store yields no orphans and scans nothing"
    (Right OrphanReport {scanned = 0, orphans = []})
    (run [])

-- | A write is refused, before the store is touched, when any tuple it would write is an orphan
-- under the schema it is served under. Deletes are never checked.
testValidateTupleWrites :: IO ()
testValidateTupleWrites = do
  valid <- either (fail . show) pure (validateSchema schemaCheckSchema)
  let aliceUser = SubjectId ObjectRef {objectType = ObjectType "user", objectId = "alice"}
      engMembers = SubjectSet ObjectRef {objectType = ObjectType "group", objectId = "eng"} (RelationName "member")
      legal = schemaCheckTuple "author" aliceUser Nothing
      writing tuples = TupleWriteRequest {preconditions = [], writes = tuples, deletes = []}
      refusal tuple reason = Left (SchemaViolation (renderWriteRefusal TupleOrphan {tuple, reason}))
      refuses label tuple reason =
        assertEqual label (refusal tuple reason) (validateTupleWrites valid (writing [legal, tuple]))

  assertEqual "a write of interpretable tuples is accepted" (Right ()) (validateTupleWrites valid (writing [legal]))
  assertEqual "an empty write is accepted" (Right ()) (validateTupleWrites valid (writing []))

  -- One case per 'OrphanReason': the write rule is the orphan rule, so every reason refuses.
  let unknownType = schemaCheckTupleOn "comment" "author" aliceUser Nothing
      unknownRelation = schemaCheckTuple "editor" aliceUser Nothing
      unknownSubjectType = schemaCheckTuple "author" (SubjectId ObjectRef {objectType = ObjectType "service", objectId = "bot"}) Nothing
      disallowedSubject = schemaCheckTuple "author" engMembers Nothing
      onPermission = schemaCheckTuple "view" aliceUser Nothing
      unknownCaveat = schemaCheckTuple "author" aliceUser (Just TupleCaveat {name = CaveatName "gone", payload = CaveatPayload Map.empty})
      illTypedPayload = schemaCheckTuple "author" aliceUser (clearancePayload [("active", ValueInteger 1)])
  refuses "a write of an unknown object type is refused" unknownType (OrphanUnknownObjectType (ObjectType "comment"))
  refuses "a write of an unknown relation is refused" unknownRelation (OrphanUnknownRelation (ObjectType "post") (RelationName "editor"))
  refuses "a write naming an unknown subject type is refused" unknownSubjectType (OrphanUnknownSubjectType (ObjectType "service"))
  refuses "a write of a subject the relation does not accept is refused" disallowedSubject (OrphanDisallowedSubject engMembers)
  refuses "a write to a permission is refused" onPermission (OrphanDisallowedSubject aliceUser)
  refuses "a write naming an undefined caveat is refused" unknownCaveat (OrphanUnknownCaveat (CaveatName "gone"))
  refuses
    "a write whose caveat payload does not fit its parameters is refused"
    illTypedPayload
    (OrphanCaveatPayloadMismatch (CaveatName "clearance") ["active: expected bool, stored integer"])

  assertEqual
    "the refusal names the tuple and the reason against the served schema"
    (Left (SchemaViolation "cannot write post:1#editor@user:alice — relation post#editor not in schema"))
    (validateTupleWrites valid (writing [unknownRelation]))
  assertEqual
    "a mixed request is refused on its first written orphan"
    (refusal unknownRelation (OrphanUnknownRelation (ObjectType "post") (RelationName "editor")))
    (validateTupleWrites valid (writing [legal, unknownRelation, unknownType]))
  -- Deleting an orphan is how an operator removes what a schema change stranded.
  assertEqual
    "an orphan only in deletes is accepted"
    (Right ())
    (validateTupleWrites valid TupleWriteRequest {preconditions = [], writes = [legal], deletes = [unknownRelation, unknownType]})
  assertEqual
    "preconditions are not checked"
    (Right ())
    (validateTupleWrites valid TupleWriteRequest {preconditions = [TupleMustNotExist (exactTupleFilter unknownRelation)], writes = [], deletes = []})

  -- The validated operation refuses before the store sees the request, and otherwise passes it
  -- through unchanged.
  applied <- newIORef []
  let recordingStore :: TupleInterpreter
      recordingStore = interpret_ \case
        ApplyTupleWrites request -> do
          liftIO (modifyIORef' applied (request :))
          pure (ConsistencyToken "validated-write")
        _ -> error "the validated write reaches the store only through ApplyTupleWrites"
      runValidated request =
        runEff (runErrorNoCallStack (recordingStore (applyValidatedTupleWrites valid request)))
  assertEqual
    "a refused validated write raises SchemaViolation"
    (refusal unknownRelation (OrphanUnknownRelation (ObjectType "post") (RelationName "editor")))
    =<< runValidated (writing [unknownRelation])
  assertEqual "a refused validated write performs no store work" [] =<< readIORef applied
  let accepted = TupleWriteRequest {preconditions = [], writes = [legal], deletes = [unknownRelation]}
  assertEqual "an accepted validated write returns the store's token" (Right (ConsistencyToken "validated-write")) =<< runValidated accepted
  assertEqual "an accepted validated write reaches the store unchanged" [accepted] =<< readIORef applied

testRelationshipFilterMatching :: IO ()
testRelationshipFilterMatching = do
  let matching relationshipFilter =
        [(tuple ^. #relation) | tuple <- filterTuples, matchesRelationshipFilter relationshipFilter tuple]

  assertEqual
    "a subject-anchored filter finds every grant naming the subject"
    [RelationName "owner", RelationName "delegate"]
    (matching (subjectFilter "user" "alice"))
  assertEqual
    "subjectId \"*\" matches the flattened wildcard grant and nothing else"
    [RelationName "viewer"]
    (matching (subjectFilter "user" "*"))
  assertEqual
    "an object-type filter finds every grant on that type"
    [RelationName "owner", RelationName "viewer", RelationName "member", RelationName "owner"]
    (matching (objectTypeFilter "space"))
  assertEqual
    "an exact subject relation matches only the userset grant"
    [RelationName "member"]
    (matching (mkFilter Nothing Nothing Nothing (Just "org") (Just "acme") (ExactSubjectRelation (RelationName "member")) Nothing))
  assertEqual
    "NoSubjectRelation excludes usersets but keeps wildcards and concrete subjects"
    [RelationName "owner", RelationName "viewer", RelationName "owner"]
    (matching (mkFilter (Just "space") Nothing Nothing (Just "user") Nothing NoSubjectRelation Nothing))
  assertEqual
    "a caveat-name constraint matches only caveated grants"
    [RelationName "delegate"]
    (matching (mkFilter (Just "intention") Nothing Nothing Nothing Nothing AnySubjectRelation (Just "within_autonomy")))
  assertEqual
    "an uncaveated grant never matches a caveat-name constraint"
    []
    (matching (mkFilter (Just "space") Nothing Nothing Nothing Nothing AnySubjectRelation (Just "within_autonomy")))

-- | The widening is what keeps 'matchesFilter' and 'matchesRelationshipFilter' from
-- drifting, so it is asserted rather than assumed.
testWidenTupleFilterAgrees :: IO ()
testWidenTupleFilterAgrees = do
  let tupleFilters =
        [ TupleFilter (ObjectType "space") Nothing Nothing Nothing Nothing AnySubjectRelation,
          TupleFilter (ObjectType "space") (Just "project-x") (Just (RelationName "owner")) (Just (ObjectType "user")) (Just "alice") NoSubjectRelation,
          TupleFilter (ObjectType "space") Nothing Nothing (Just (ObjectType "org")) (Just "acme") (ExactSubjectRelation (RelationName "member")),
          TupleFilter (ObjectType "intention") Nothing Nothing Nothing Nothing AnySubjectRelation
        ]
  traverse_
    ( \tupleFilter ->
        assertEqual
          ("widenTupleFilter preserves matching for " <> show tupleFilter)
          (matchesFilter tupleFilter <$> filterTuples)
          (matchesRelationshipFilter (widenTupleFilter tupleFilter) <$> filterTuples)
    )
    tupleFilters
  traverse_
    ( \tupleFilter ->
        assertBool
          ("widenTupleFilter yields a filter the grammar accepts: " <> show tupleFilter)
          (isRight (validateRelationshipFilter (widenTupleFilter tupleFilter)))
    )
    tupleFilters

-- | Run an action against a fresh in-memory store seeded with 'filterTuples'.
--
-- Each call gets its own store, so a test that deletes cannot leak into the next one.
withFilterStore :: Eff '[TupleStore, Error EnError] a -> a
withFilterStore action =
  either (error . show) id $
    runPureEff (runErrorNoCallStack @EnError (runTupleStoreInMemory filterTuples action))

testRelationshipStoreOperations :: IO ()
testRelationshipStoreOperations = do
  let aliceFilter = subjectFilter "user" "alice"

  assertEqual
    "countRelationships counts every match, unbounded by a page"
    2
    (withFilterStore (countRelationships testRevision aliceFilter))

  -- Paging: two matches at a limit of one must arrive across two pages, and the
  -- second page must be exhausted rather than repeating the first.
  let firstPage = withFilterStore (readRelationships testRevision aliceFilter 1 Nothing)
  assertEqual "the first page carries one row" 1 (length (firstPage ^. #rows))
  case (firstPage ^. #state) of
    HasMore cursor -> do
      let secondPage = withFilterStore (readRelationships testRevision aliceFilter 1 (Just cursor))
      assertEqual "the second page carries the remaining row" 1 (length (secondPage ^. #rows))
      assertEqual "the second page is exhausted" Exhausted (secondPage ^. #state)
      assertEqual
        "the two pages together are the whole match set, in order"
        [RelationName "owner", RelationName "delegate"]
        (fmap ((view (#relation)) . (view (#tuple))) ((firstPage ^. #rows) <> (secondPage ^. #rows)))
    other -> fail ("expected the first page to have more, got " <> show other)

  -- Delete-by-filter retires exactly the matching grants and leaves the rest.
  let (deleted, remaining) =
        withFilterStore do
          (count, _token) <- deleteRelationships aliceFilter
          survivors <- readAllTuples testRevision 100 Nothing
          pure (count, fmap ((view (#relation)) . (view (#tuple))) (survivors ^. #rows))
  assertEqual "deleteRelationships retires every match" 2 deleted
  assertEqual
    "deleteRelationships leaves every non-match"
    [RelationName "viewer", RelationName "member", RelationName "owner"]
    remaining

  assertEqual
    "a re-run of the same delete is a no-op"
    0
    ( withFilterStore do
        _ <- deleteRelationships aliceFilter
        (count, _token) <- deleteRelationships aliceFilter
        pure count
    )

pagedRowCount :: Int
pagedRowCount = 7

pagedPageLimit :: Int
pagedPageLimit = 2

pagedFolder :: ObjectRef
pagedFolder =
  ObjectRef (ObjectType "folder") "paged"

pagedUser :: Int -> ObjectRef
pagedUser index =
  ObjectRef (ObjectType "user") ("paged-" <> Text.pack (show index))

drainPaged :: (TupleStore :> es) => Maybe StoreCursor -> [TupleRow] -> Eff es [TupleRow]
drainPaged cursor acc = do
  page <- readObjectRelation testRevision pagedFolder (RelationName "viewer") pagedPageLimit cursor
  let acc' = acc <> (page ^. #rows)
  case (page ^. #state) of
    Exhausted -> pure acc'
    HasMore next -> drainPaged (Just next) acc'
    Truncated next -> drainPaged (Just next) acc'

testCachedTupleStore :: IO ()
testCachedTupleStore = do
  readCount <- newIORef 0
  cache <- newCache CacheConfig {enabled = True, maxEntries = 10}
  result <-
    runEff
      ( runErrorNoCallStack
          ( interpretFixtureTupleStore (Just readCount) Nothing fixtureTuples
              . cachedTupleStore cache
              $ do
                firstObjectRead <- readObjectRelation (Revision "r1") space (RelationName "view") 10 Nothing
                secondObjectRead <- readObjectRelation (Revision "r1") space (RelationName "view") 10 Nothing
                otherRevisionRead <- readObjectRelation (Revision "r2") space (RelationName "view") 10 Nothing
                otherLimitRead <- readObjectRelation (Revision "r1") space (RelationName "view") 1 Nothing
                firstUsersetRead <- readStartingWithUser (Revision "r1") sampleUsersetQuery
                secondUsersetRead <- readStartingWithUser (Revision "r1") sampleUsersetQuery
                writeToken <- writeTuples []
                headRev <- headRevision
                optimizedRev <- optimizedRevision
                pure
                  ( firstObjectRead == secondObjectRead,
                    otherRevisionRead,
                    otherLimitRead,
                    firstUsersetRead == secondUsersetRead,
                    writeToken,
                    headRev,
                    optimizedRev
                  )
          )
      )
  assertEqual
    "cached tuple store returns cached pages and forwards non-read operations"
    (Right (True, sampleObjectPage 10 Nothing, sampleObjectPage 1 Nothing, True, ConsistencyToken "in-memory-write", testRevision, testRevision))
    result
  assertEqual "cached tuple store reads underlying store only on misses" 4 =<< readIORef readCount

  disabledReadCount <- newIORef 0
  disabledCache <- newCache CacheConfig {enabled = False, maxEntries = 10}
  disabledResult <-
    runEff
      ( runErrorNoCallStack
          ( interpretFixtureTupleStore (Just disabledReadCount) Nothing fixtureTuples
              . cachedTupleStore disabledCache
              $ do
                firstObjectRead <- readObjectRelation (Revision "r1") space (RelationName "view") 10 Nothing
                secondObjectRead <- readObjectRelation (Revision "r1") space (RelationName "view") 10 Nothing
                pure (firstObjectRead == secondObjectRead)
          )
      )
  assertEqual "disabled tuple read cache preserves results" (Right True) disabledResult
  assertEqual "disabled tuple read cache does not suppress reads" 2 =<< readIORef disabledReadCount

  {- Probes are cached like the other two read shapes, keyed by resolved revision
  plus the question asked. A repeat of the same probe is served from the entry; a
  probe at another revision, or for other subjects, is a different question and
  must reach the store. -}
  probeReadCount <- newIORef 0
  probeCache <- newCache CacheConfig {enabled = True, maxEntries = 10}
  probeResult <-
    runEff
      ( runErrorNoCallStack
          ( interpretFixtureTupleStore (Just probeReadCount) Nothing fixtureTuples
              . cachedTupleStore probeCache
              $ do
                firstProbe <- probeTuples (Revision "r1") space (RelationName "owner") [SubjectId user]
                secondProbe <- probeTuples (Revision "r1") space (RelationName "owner") [SubjectId user]
                otherRevisionProbe <- probeTuples (Revision "r2") space (RelationName "owner") [SubjectId user]
                otherSubjectsProbe <- probeTuples (Revision "r1") space (RelationName "owner") [SubjectId bob]
                pure (firstProbe, secondProbe, otherRevisionProbe, otherSubjectsProbe)
          )
      )
  let ownerRow = [tupleRow 1 Tuple {object = space, relation = RelationName "owner", subject = SubjectId user, caveat = Nothing}]
  assertEqual
    "cached probe returns the same rows on a hit, and answers other questions correctly"
    (Right (ownerRow, ownerRow, ownerRow, []))
    probeResult
  assertEqual "cached probe reads underlying store only on misses" 3 =<< readIORef probeReadCount

  disabledProbeReadCount <- newIORef 0
  disabledProbeCache <- newCache CacheConfig {enabled = False, maxEntries = 10}
  disabledProbeResult <-
    runEff
      ( runErrorNoCallStack
          ( interpretFixtureTupleStore (Just disabledProbeReadCount) Nothing fixtureTuples
              . cachedTupleStore disabledProbeCache
              $ do
                firstProbe <- probeTuples (Revision "r1") space (RelationName "owner") [SubjectId user]
                secondProbe <- probeTuples (Revision "r1") space (RelationName "owner") [SubjectId user]
                pure (firstProbe == secondProbe, firstProbe)
          )
      )
  assertEqual "disabled probe cache preserves results" (Right (True, ownerRow)) disabledProbeResult
  assertEqual "disabled probe cache does not suppress reads" 2 =<< readIORef disabledProbeReadCount

sampleObjectPage :: Int -> Maybe StoreCursor -> TuplePage
sampleObjectPage limit cursor =
  pageTuples limit cursor [tuple | tuple <- fixtureTuples, tuple ^. #object == space, tuple ^. #relation == RelationName "view"]

-- | The residual decision algebra: a decision with its caveats left symbolic.
--
-- These are pure tests -- no store, no cache. They pin down three things the rest
-- of this plan's correctness rests on. First, that 'applyResidual' at a leaf is
-- exactly 'evaluateCaveat' on the stored payload with the request's own context, so
-- folding a residual is indistinguishable from having evaluated the caveat inline.
-- Second, that an intersection and a union of the same two caveats give different
-- answers -- the case a flat list of outstanding caveats cannot represent, and the
-- reason 'ResidualDecision' is a tree. Third, that the smart constructors only ever
-- fold constants the decision algebra would have folded anyway.
testResidualDecision :: IO ()
testResidualDecision = do
  let payload = (autonomyCaveat ^. #payload)
      withinAutonomy = RCaveat (CaveatName "within_autonomy") payload
      always = RCaveat (CaveatName "always") emptyPayload
      never = RCaveat (CaveatName "never") emptyPayload
      apply = applyResidual residualCaveatDefinitions
      autonomyObligation = Conditional [CaveatObligation {caveat = CaveatName "within_autonomy", missingContext = ["requested_autonomy"]}]

  -- A leaf resolves to precisely what the caveat evaluator would have said.
  traverse_
    ( \(label, context, expected) -> do
        assertEqual ("residual leaf agrees with evaluateCaveat: " <> label) (Right expected) (apply context withinAutonomy)
        assertEqual
          ("residual leaf equals inline evaluation: " <> label)
          (Right (evaluateCaveat sampleCaveatDefinition payload context))
          (apply context withinAutonomy)
    )
    [ ("satisfied", requestContext, Allowed),
      ("expired", expiredContext, Denied),
      ("missing context", missingAutonomyContext, autonomyObligation)
    ]

  -- Gating an unconditional allow behind a caveat: the RIntersection node
  -- folds to the same thing the evaluator's applyGate produced inline.
  traverse_
    ( \(label, context) ->
        assertEqual
          ("gated allow folds like intersectionDecisions: " <> label)
          (Right (Decision.intersection [evaluateCaveat sampleCaveatDefinition payload context, Allowed]))
          (apply context (RIntersection [withinAutonomy, RAllowed]))
    )
    [ ("satisfied", requestContext),
      ("expired", expiredContext),
      ("missing context", missingAutonomyContext)
    ]

  -- The case a flat obligation list gets wrong: AND and OR of one failing and
  -- one passing caveat must not agree.
  assertEqual "intersection of a failing and a passing caveat denies" (Right Denied) (apply requestContext (RIntersection [never, always]))
  assertEqual "union of a failing and a passing caveat allows" (Right Allowed) (apply requestContext (RUnion [never, always]))

  -- Exclusion keeps the table En.Decision.exclusionDecisions defines, including
  -- the conditional subtrahend that must not be reported as a false allow.
  assertEqual "excluding a failing subtrahend allows" (Right Allowed) (apply requestContext (RExclusion RAllowed never))
  assertEqual "excluding a passing subtrahend denies" (Right Denied) (apply requestContext (RExclusion RAllowed always))
  assertEqual "excluding a conditional subtrahend stays conditional" (Right autonomyObligation) (apply missingAutonomyContext (RExclusion RAllowed withinAutonomy))

  -- A name absent from the schema is the evaluator's own error.
  assertEqual
    "an unknown caveat name fails re-application"
    (Left (UnknownRelation "unknown caveat: ghost"))
    (apply requestContext (RCaveat (CaveatName "ghost") emptyPayload))

  -- Smart-constructor collapses: uncaveated subproblems must cache as bare leaves.
  assertEqual "rUnion of nothing denies" RDenied (rUnion [])
  assertEqual "rUnion drops denied members" withinAutonomy (rUnion [RDenied, withinAutonomy, RDenied])
  assertEqual "rUnion absorbs an unconditional allow" RAllowed (rUnion [withinAutonomy, RAllowed])
  assertEqual "rUnion of only denials denies" RDenied (rUnion [RDenied, RDenied])
  assertEqual "rUnion keeps two caveats symbolic" (RUnion [never, always]) (rUnion [never, always])
  assertEqual "rIntersection of nothing allows" RAllowed (rIntersection [])
  assertEqual "rIntersection drops allowed members" withinAutonomy (rIntersection [RAllowed, withinAutonomy, RAllowed])
  assertEqual "rIntersection absorbs a denial" RDenied (rIntersection [withinAutonomy, RDenied])
  assertEqual "rIntersection keeps two caveats symbolic" (RIntersection [never, always]) (rIntersection [never, always])
  assertEqual "rExclusion from nothing denies" RDenied (rExclusion RDenied always)
  assertEqual "rExclusion by an unconditional allow denies" RDenied (rExclusion withinAutonomy RAllowed)
  assertEqual "rExclusion by nothing keeps the base" withinAutonomy (rExclusion withinAutonomy RDenied)
  assertEqual "rExclusion of allow by nothing allows" RAllowed (rExclusion RAllowed RDenied)
  assertEqual "rExclusion keeps two caveats symbolic" (RExclusion never always) (rExclusion never always)

  -- Every smart constructor agrees with the decision algebra it stands for, on
  -- every pair of sample residuals, under every sample context. This is the
  -- statement that M2's symbolic detour is invisible.
  traverse_
    ( \context ->
        traverse_
          ( \(left, right) -> do
              assertEqual
                "rUnion agrees with unionDecisions"
                (Decision.union <$> traverse (apply context) [left, right])
                (apply context (rUnion [left, right]))
              assertEqual
                "rIntersection agrees with intersectionDecisions"
                (Decision.intersection <$> traverse (apply context) [left, right])
                (apply context (rIntersection [left, right]))
              assertEqual
                "rExclusion agrees with exclusionDecisions"
                (Decision.exclusionDecisions <$> apply context left <*> apply context right)
                (apply context (rExclusion left right))
          )
          [(left, right) | left <- sampleResiduals, right <- sampleResiduals]
    )
    [requestContext, expiredContext, missingAutonomyContext, adminContext]
  where
    sampleResiduals =
      [ RAllowed,
        RDenied,
        RCaveat (CaveatName "always") emptyPayload,
        RCaveat (CaveatName "never") emptyPayload,
        RCaveat (CaveatName "within_autonomy") (autonomyCaveat ^. #payload)
      ]

emptyPayload :: CaveatPayload
emptyPayload =
  CaveatPayload Map.empty

-- | A tuple caveat naming a caveat the schema does not define.
ghostCaveat :: TupleCaveat
ghostCaveat =
  TupleCaveat {name = CaveatName "ghost", payload = emptyPayload}

-- | @intention#delegate@ granted to @user@ twice: once behind a caveat that is
-- satisfied under 'requestContext', once behind a caveat the schema never declared.
ghostBesideCaveatedTuples :: [Tuple]
ghostBesideCaveatedTuples =
  [ delegateTuple (Just autonomyCaveat),
    delegateTuple (Just ghostCaveat)
  ]

-- | As 'ghostBesideCaveatedTuples', but the good grant carries no caveat at all.
ghostBesideUncaveatedTuples :: [Tuple]
ghostBesideUncaveatedTuples =
  [ delegateTuple Nothing,
    delegateTuple (Just ghostCaveat)
  ]

delegateTuple :: Maybe TupleCaveat -> Tuple
delegateTuple caveat =
  Tuple {object = intention, relation = RelationName "delegate", subject = SubjectId user, caveat}

-- | The three caveat definitions the residual tests resolve names against:
-- kikan's real time-and-autonomy caveat, plus a caveat that always passes and one
-- that always fails, so AND and OR of the two can be told apart under one context.
residualCaveatDefinitions :: Map.Map CaveatName CaveatDefinition
residualCaveatDefinitions =
  Map.fromList
    [ (CaveatName "within_autonomy", sampleCaveatDefinition),
      (CaveatName "always", CaveatDefinition {name = CaveatName "always", parameters = Map.empty, predicate = PredTrue}),
      (CaveatName "never", CaveatDefinition {name = CaveatName "never", parameters = Map.empty, predicate = PredNot PredTrue})
    ]

testDecisionCache :: ReachabilityGraph -> IO ()
testDecisionCache graph = do
  allowedReadCount <- newIORef 0
  allowedEnv <- newCheckCacheEnv
  assertEqual "cached allowed check returns Allowed first" (Right Allowed) =<< checkCachedEngine consistencyStore (countingTupleStore allowedReadCount tupleStore) allowedEnv graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") space
  allowedReadsAfterFirst <- readIORef allowedReadCount
  assertBool "cached allowed check reads on first miss" (allowedReadsAfterFirst > 0)
  assertEqual "cached allowed check returns Allowed second" (Right Allowed) =<< checkCachedEngine consistencyStore (countingTupleStore allowedReadCount tupleStore) allowedEnv graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") space
  assertEqual "cached allowed check suppresses second read" allowedReadsAfterFirst =<< readIORef allowedReadCount

  deniedReadCount <- newIORef 0
  deniedEnv <- newCheckCacheEnv
  assertEqual "cached denied check returns Denied first" (Right Denied) =<< checkCachedEngine consistencyStore (countingTupleStore deniedReadCount tupleStore) deniedEnv graph MinimizeLatency requestContext (SubjectId bob) (RelationName "view") space
  deniedReadsAfterFirst <- readIORef deniedReadCount
  assertEqual "cached denied check returns Denied second" (Right Denied) =<< checkCachedEngine consistencyStore (countingTupleStore deniedReadCount tupleStore) deniedEnv graph MinimizeLatency requestContext (SubjectId bob) (RelationName "view") space
  assertEqual "cached denied check suppresses second read" deniedReadsAfterFirst =<< readIORef deniedReadCount

  conditionalReadCount <- newIORef 0
  conditionalEnv <- newCheckCacheEnv
  let conditionalDecision = Conditional [CaveatObligation {caveat = CaveatName "within_autonomy", missingContext = ["requested_autonomy"]}]
  assertEqual "cached conditional check returns Conditional first" (Right conditionalDecision) =<< checkCachedEngine consistencyStore (countingTupleStore conditionalReadCount tupleStore) conditionalEnv graph MinimizeLatency missingAutonomyContext (SubjectId user) (RelationName "view") intention
  conditionalReadsAfterFirst <- readIORef conditionalReadCount
  assertEqual "cached conditional check returns Conditional second" (Right conditionalDecision) =<< checkCachedEngine consistencyStore (countingTupleStore conditionalReadCount tupleStore) conditionalEnv graph MinimizeLatency missingAutonomyContext (SubjectId user) (RelationName "view") intention
  assertEqual "cached conditional check suppresses second read" conditionalReadsAfterFirst =<< readIORef conditionalReadCount
  -- Inverted deliberately: this assertion used to demand that a different caveat
  -- context *miss* the decision cache, which is finding B6 written down as a test.
  -- The entry is context-free now, so a different context hits it -- and still gets
  -- its own answer, which is the strictly stronger claim asserted just below.
  assertEqual "a different caveat context reuses the cached entry" (Right Allowed) =<< checkCachedEngine consistencyStore (countingTupleStore conditionalReadCount tupleStore) conditionalEnv graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") intention
  assertEqual "different caveat context hits the decision cache" conditionalReadsAfterFirst =<< readIORef conditionalReadCount

  {- The headline of docs/plans/41: one entry, many contexts, no staleness.

  The first check populates the cache by traversing the graph. Every later check
  asks the same question under a different caveat context, so it must read the
  store zero more times, report a cache hit, and still answer that context
  correctly -- allowed while the grant is live, denied once it has expired, and
  conditional when the request omits the context the caveat needs. -}
  crossContextEnv <- newCheckCacheEnv
  crossReads <- newIORef 0
  let crossCheck context = checkCachedEngine consistencyStore (countingTupleStore crossReads tupleStore) crossContextEnv graph MinimizeLatency context (SubjectId user) (RelationName "view") intention
  assertEqual "caveated check under context A evaluates" (Right Allowed) =<< crossCheck requestContext
  readsAfterFirst <- readIORef crossReads
  assertBool "the first context reads the store" (readsAfterFirst > 0)
  crossStatsAfterFirst <- cacheStats (crossContextEnv ^. #cacheDecisions)
  assertEqual "caveated check under a later context still allows" (Right Allowed) =<< crossCheck laterRequestContext
  assertEqual "a context differing only in current_time performs no store reads" readsAfterFirst =<< readIORef crossReads
  crossStatsAfterSecond <- cacheStats (crossContextEnv ^. #cacheDecisions)
  assertBool "cache stats show hits across caveat contexts" ((crossStatsAfterSecond ^. #hits) > (crossStatsAfterFirst ^. #hits))
  assertEqual "an expired context gets Denied from the shared entry" (Right Denied) =<< crossCheck expiredContext
  assertEqual "a context missing the caveat's parameter gets Conditional from the shared entry" (Right conditionalDecision) =<< crossCheck missingAutonomyContext
  assertEqual "no context ever re-read the store" readsAfterFirst =<< readIORef crossReads

  separationReadCount <- newIORef 0
  separationEnv <- newCheckCacheEnv
  assertEqual "cached check baseline for revision/schema separation" (Right Allowed) =<< checkCachedEngine consistencyStore (countingTupleStore separationReadCount tupleStore) separationEnv graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") space
  separationReadsAfterFirst <- readIORef separationReadCount
  assertEqual "decision key separates revision through checkCached" (Right Allowed) =<< checkCachedEngine (fixedRevisionConsistencyStore (Revision "revision:other")) (countingTupleStore separationReadCount tupleStore) separationEnv graph MinimizeLatency requestContext (SubjectId user) (RelationName "view") space
  separationReadsAfterRevisionMiss <- readIORef separationReadCount
  assertBool "different revision misses decision cache" (separationReadsAfterRevisionMiss > separationReadsAfterFirst)
  let graphWithOtherHash = graph & #hash .~ SchemaHash "schema:other"
  assertEqual "decision key separates schema hash through checkCached" (Right Allowed) =<< checkCachedEngine consistencyStore (countingTupleStore separationReadCount tupleStore) separationEnv graphWithOtherHash MinimizeLatency requestContext (SubjectId user) (RelationName "view") space
  assertBool "different schema hash misses decision cache" =<< ((> separationReadsAfterRevisionMiss) <$> readIORef separationReadCount)

  lookupEnv@CheckCacheEnv {cacheDecisions} <- newCheckCacheEnv
  let lookupAudit =
        lookupRequest (SubjectId memberOwner) (RelationName "audit") (ObjectType "space") requestContext (LookupLimit 10) Nothing
  assertEqual "cached lookup confirms candidates first" (Right (lookupPage [allowed auditedSpace, allowed exclusionSpace] LookupExhausted)) =<< lookupCachedEngine consistencyStore tupleStore lookupEnv graph MinimizeLatency lookupAudit
  lookupStatsAfterFirst <- cacheStats cacheDecisions
  assertEqual "cached lookup confirms candidates second" (Right (lookupPage [allowed auditedSpace, allowed exclusionSpace] LookupExhausted)) =<< lookupCachedEngine consistencyStore tupleStore lookupEnv graph MinimizeLatency lookupAudit
  lookupStatsAfterSecond <- cacheStats cacheDecisions
  assertBool "cached lookup reuses decision cache for confirmations" ((lookupStatsAfterSecond ^. #hits) > (lookupStatsAfterFirst ^. #hits))

  {- Lookup confirms its candidates through 'checkCached', so it inherits
  cross-context sharing -- and must inherit never-staleness with it.

  The fixture is @room#enter = allowed - banned@, an exclusion, because only
  'Intersection' and 'Exclusion' rewrites reach 'confirmCandidates' and therefore
  the decision cache at all. @frank@ is conditionally allowed by a time-bounded
  caveat and banned by nothing, so his answer genuinely varies with the request's
  context: he may enter now and not once the grant expires.

  Lookup still re-runs its own candidate traversal on every call (finding B7, which
  docs/plans/42 fixes), so its store reads do not fall to zero the way a repeated
  check's do. What must hold is narrower and still worth pinning: a request whose
  caveat context differs costs no more store reads than repeating the identical
  request, it hits the decision cache, and the shared entries still answer each
  context on its own terms -- so an expired grant drops out of the page. -}
  roomGraphForCache <- either (fail . show) pure (compileSchema roomSchema)
  crossLookupEnv <- newCheckCacheEnv
  crossLookupReads <- newIORef 0
  let crossLookup context =
        lookupCachedEngine consistencyStore (countingStoreFor crossLookupReads roomTuples) crossLookupEnv roomGraphForCache MinimizeLatency (lookupRequest (SubjectId frank) (RelationName "enter") (ObjectType "room") context (LookupLimit 10) Nothing)
  assertEqual "cached lookup under context A admits frank" (Right (lookupPage [allowed roomR] LookupExhausted)) =<< crossLookup requestContext
  lookupReadsAfterFirst <- readIORef crossLookupReads
  assertEqual "cached lookup repeating context A admits frank" (Right (lookupPage [allowed roomR] LookupExhausted)) =<< crossLookup requestContext
  lookupReadsAfterRepeat <- readIORef crossLookupReads
  crossLookupStatsBefore <- cacheStats (crossLookupEnv ^. #cacheDecisions)
  assertEqual "cached lookup under a later context still admits frank" (Right (lookupPage [allowed roomR] LookupExhausted)) =<< crossLookup laterRequestContext
  lookupReadsAfterContextChange <- readIORef crossLookupReads
  crossLookupStatsAfter <- cacheStats (crossLookupEnv ^. #cacheDecisions)
  assertBool "cached lookup hits the decision cache across caveat contexts" ((crossLookupStatsAfter ^. #hits) > (crossLookupStatsBefore ^. #hits))
  assertEqual
    "a different caveat context costs a cached lookup no extra store reads"
    (lookupReadsAfterRepeat - lookupReadsAfterFirst)
    (lookupReadsAfterContextChange - lookupReadsAfterRepeat)
  assertEqual "an expired context drops frank from the shared entries" (Right (lookupPage [] LookupExhausted)) =<< crossLookup expiredContext

newCheckCacheEnv :: IO CheckCacheEnv
newCheckCacheEnv = do
  cache <- newCache CacheConfig {enabled = True, maxEntries = 100} :: IO (Cache SubproblemKey ResidualDecision)
  pure CheckCacheEnv {cacheDatastoreId = DatastoreId "test", cacheDecisions = cache}

checkCachedEngine ::
  ConsistencyInterpreter ->
  TupleInterpreter ->
  CheckCacheEnv ->
  ReachabilityGraph ->
  Consistency ->
  CaveatContext ->
  Subject ->
  RelationName ->
  ObjectRef ->
  IO (Either EnError CheckDecision)
checkCachedEngine cStore tStore cacheEnv graph consistency context subject relation object =
  fmap (view (#decision)) <$> runEngine cStore tStore (Check.checkCached cacheEnv graph consistency context subject relation object)

lookupCachedEngine ::
  ConsistencyInterpreter ->
  TupleInterpreter ->
  CheckCacheEnv ->
  ReachabilityGraph ->
  Consistency ->
  LookupRequest ->
  IO (Either EnError LookupPage)
lookupCachedEngine cStore tStore cacheEnv graph consistency request =
  runEngine cStore tStore (Lookup.lookupCached cacheEnv graph consistency request)

lookupRequest :: Subject -> RelationName -> ObjectType -> CaveatContext -> LookupLimit -> Maybe LookupCursor -> LookupRequest
lookupRequest subject permission objectType context limit cursor =
  LookupRequest {subject, permission, objectType, context, limit, cursor}

-- | The page every in-memory lookup in this suite produces: 'testToken' is what
-- both in-memory consistency stores mint for 'testRevision', which is the only
-- revision they resolve to.
lookupPage :: [LookupObject] -> LookupState -> LookupPage
lookupPage objects state =
  LookupPage {objects, state, checkedAt = testToken}

type TestEffects = '[ConsistencyStore, TupleStore, Error EnError, IOE]

type ConsistencyInterpreter =
  forall a. Eff TestEffects a -> Eff '[TupleStore, Error EnError, IOE] a

type TupleInterpreter =
  forall a. Eff '[TupleStore, Error EnError, IOE] a -> Eff '[Error EnError, IOE] a

runEngine :: ConsistencyInterpreter -> TupleInterpreter -> Eff TestEffects a -> IO (Either EnError a)
runEngine cStore tStore action =
  runEff (runErrorNoCallStack (tStore (cStore action)))

check ::
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  CaveatContext ->
  Subject ->
  RelationName ->
  ObjectRef ->
  IO (Either EnError CheckDecision)
check cStore tStore graph consistency context subject relation object =
  fmap (view (#decision)) <$> checkOutcome cStore tStore graph consistency context subject relation object

-- | 'check', keeping the token it was decided at. See 'Check.CheckOutcome'.
checkOutcome ::
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  CaveatContext ->
  Subject ->
  RelationName ->
  ObjectRef ->
  IO (Either EnError Check.CheckOutcome)
checkOutcome cStore tStore graph consistency context subject relation object =
  runEngine cStore tStore (Check.check graph consistency context subject relation object)

checkBudgeted ::
  EvaluationBudget ->
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  CaveatContext ->
  Subject ->
  RelationName ->
  ObjectRef ->
  IO (Either EnError CheckDecision)
checkBudgeted budget cStore tStore graph consistency context subject relation object =
  fmap (view (#decision)) <$> runEngine cStore tStore (Check.checkWithBudget budget graph consistency context subject relation object)

probe ::
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ObjectRef ->
  RelationName ->
  [Subject] ->
  IO (Either EnError [TupleRow])
probe cStore tStore object relation subjects =
  runEngine cStore tStore (probeTuples testRevision object relation subjects)

checkMany ::
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  CaveatContext ->
  [BatchPair] ->
  IO (Either EnError [Either EnError CheckDecision])
checkMany cStore tStore graph consistency context pairs =
  fmap (view (#decisions)) <$> batchOutcome cStore tStore graph consistency context pairs

-- | 'checkMany', keeping the one token the whole batch was decided at.
batchOutcome ::
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  CaveatContext ->
  [BatchPair] ->
  IO (Either EnError Check.BatchOutcome)
batchOutcome cStore tStore graph consistency context pairs =
  runEngine cStore tStore (Check.checkMany graph consistency context pairs)

lookupEngine ::
  Deadline (Eff TestEffects) ->
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  LookupRequest ->
  IO (Either EnError LookupPage)
lookupEngine deadline cStore tStore graph consistency request =
  runEngine cStore tStore (Lookup.lookupWithDeadline deadline graph consistency request)

expandEngine ::
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  ExpandRequest ->
  IO (Either EnError ExpandTree)
expandEngine cStore tStore graph consistency request =
  runEngine cStore tStore (Expand.expand graph consistency request)

expandBudgeted ::
  EvaluationBudget ->
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  ExpandRequest ->
  IO (Either EnError ExpandTree)
expandBudgeted budget cStore tStore graph consistency request =
  runEngine cStore tStore (Expand.expandWithBudget budget graph consistency request)

lookupEngineBudgeted ::
  EvaluationBudget ->
  Deadline (Eff TestEffects) ->
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  Consistency ->
  LookupRequest ->
  IO (Either EnError LookupPage)
lookupEngineBudgeted budget deadline cStore tStore graph consistency request =
  runEngine cStore tStore (Lookup.lookupWithDeadlineAndBudget budget deadline graph consistency request)

collectAllLookupPages ::
  Deadline (Eff TestEffects) ->
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  LookupRequest ->
  IO [LookupObject]
collectAllLookupPages =
  collectAllLookupPagesBudgeted defaultEvaluationBudget

collectAllLookupPagesBudgeted ::
  EvaluationBudget ->
  Deadline (Eff TestEffects) ->
  ConsistencyInterpreter ->
  TupleInterpreter ->
  ReachabilityGraph ->
  LookupRequest ->
  IO [LookupObject]
collectAllLookupPagesBudgeted budget deadline cStore tStore graph request = do
  page <- lookupEngineBudgeted budget deadline cStore tStore graph MinimizeLatency request
  case page of
    Left err -> fail ("lookup failed while collecting pages: " <> show err)
    Right LookupPage {objects, state} ->
      case state of
        LookupExhausted -> pure objects
        LookupHasMore cursor -> appendNext objects cursor
        LookupTruncated cursor -> appendNext objects cursor
  where
    appendNext objects cursor = do
      rest <- collectAllLookupPagesBudgeted budget deadline cStore tStore graph (requestWithCursor request cursor)
      pure (objects <> rest)

requestWithCursor :: LookupRequest -> LookupCursor -> LookupRequest
requestWithCursor request cursor =
  LookupRequest
    { subject = (request ^. #subject),
      permission = (request ^. #permission),
      objectType = (request ^. #objectType),
      context = (request ^. #context),
      limit = (request ^. #limit),
      cursor = Just cursor
    }

budgetedDeadline :: IORef Int -> Deadline (Eff TestEffects)
budgetedDeadline ref =
  Deadline $
    liftIO $
      atomicModifyIORef'
        ref
        ( \remaining ->
            let hasBudget = remaining > 0
             in (remaining - 1, hasBudget)
        )

expectLookupHasMore :: String -> Either EnError LookupPage -> IO LookupCursor
expectLookupHasMore label =
  \case
    Right LookupPage {state = LookupHasMore cursor} -> pure cursor
    other -> fail (label <> "\nexpected LookupHasMore, got: " <> show other)

expectLookupTruncated :: String -> Either EnError LookupPage -> IO LookupCursor
expectLookupTruncated label =
  \case
    Right LookupPage {state = LookupTruncated cursor} -> pure cursor
    other -> fail (label <> "\nexpected LookupTruncated, got: " <> show other)

expandRequest :: ObjectRef -> RelationName -> CaveatContext -> ExpandLimit -> Maybe ExpandCursor -> ExpandRequest
expandRequest object permission context limit cursor =
  ExpandRequest {object, permission, context, limit, cursor}

expandState :: ExpandTree -> ExpandState
expandState ExpandTree {state} =
  state

allowed :: ObjectRef -> LookupObject
allowed object =
  LookupObject {object, decision = Allowed}

conditional :: ObjectRef -> [CaveatObligation] -> LookupObject
conditional object obligations =
  LookupObject {object, decision = Conditional obligations}

treeHasSubject :: Subject -> Either EnError ExpandTree -> Bool
treeHasSubject subject =
  either (const False) (any (nodeHasSubject subject) . (view (#children)))

nodeHasSubject :: Subject -> ExpandNode -> Bool
nodeHasSubject subject =
  \case
    ExpandSubject found _ -> found == subject
    ExpandUserset _ _ children -> any (nodeHasSubject subject) children
    ExpandCaveated _ children -> any (nodeHasSubject subject) children
    ExpandUnion children -> any (nodeHasSubject subject) children
    ExpandIntersection children -> any (nodeHasSubject subject) children
    ExpandExclusion granted subtracted -> any (nodeHasSubject subject) (granted <> subtracted)

treeHasUserset :: ObjectRef -> RelationName -> Either EnError ExpandTree -> Bool
treeHasUserset object relation =
  either (const False) (any (nodeHasUserset object relation) . (view (#children)))

nodeHasUserset :: ObjectRef -> RelationName -> ExpandNode -> Bool
nodeHasUserset object relation =
  \case
    ExpandSubject _ _ -> False
    ExpandUserset foundObject foundRelation children ->
      (foundObject == object && foundRelation == relation)
        || any (nodeHasUserset object relation) children
    ExpandCaveated _ children -> any (nodeHasUserset object relation) children
    ExpandUnion children -> any (nodeHasUserset object relation) children
    ExpandIntersection children -> any (nodeHasUserset object relation) children
    ExpandExclusion granted subtracted ->
      any (nodeHasUserset object relation) (granted <> subtracted)

treeHasCaveat :: CaveatName -> Either EnError ExpandTree -> Bool
treeHasCaveat caveat =
  either (const False) (any (nodeHasCaveat caveat) . (view (#children)))

nodeHasCaveat :: CaveatName -> ExpandNode -> Bool
nodeHasCaveat caveat =
  \case
    ExpandSubject _ _ -> False
    ExpandUserset _ _ children -> any (nodeHasCaveat caveat) children
    ExpandCaveated found children ->
      found == caveat || any (nodeHasCaveat caveat) children
    ExpandUnion children -> any (nodeHasCaveat caveat) children
    ExpandIntersection children -> any (nodeHasCaveat caveat) children
    ExpandExclusion granted subtracted -> any (nodeHasCaveat caveat) (granted <> subtracted)

treeHasUnion :: Either EnError ExpandTree -> Bool
treeHasUnion =
  either (const False) (any nodeIsUnion . (view (#children)))
  where
    nodeIsUnion = \case
      ExpandUnion _ -> True
      _ -> False

-- | How many conjuncts an intersection node holds; @0@ for any other node.
conjunctCount :: ExpandNode -> Int
conjunctCount = \case
  ExpandIntersection conjuncts -> length conjuncts
  _ -> 0

-- | The conjuncts of the tree's first top-level intersection node.
treeConjuncts :: Either EnError ExpandTree -> Maybe [ExpandNode]
treeConjuncts =
  either (const Nothing) (firstIntersection . (view (#children)))
  where
    firstIntersection nodes =
      case [conjuncts | ExpandIntersection conjuncts <- nodes] of
        conjuncts : _ -> Just conjuncts
        [] -> Nothing

-- | How many nodes a conjunct covers: a union's members, or the one node it already is.
branchWidth :: ExpandNode -> Int
branchWidth = \case
  ExpandUnion members -> length members
  _ -> 1

treeHasIntersection :: Either EnError ExpandTree -> Bool
treeHasIntersection =
  either (const False) (any nodeIsIntersection . (view (#children)))
  where
    nodeIsIntersection = \case
      ExpandIntersection _ -> True
      _ -> False

-- | The two sides of the tree's first top-level exclusion node, kept apart.
--
-- Returning the sides rather than a @Bool@ is deliberate: an assertion that an exclusion
-- node merely /exists/ passes against an evaluator that puts every child on the granting
-- side, which is the flat tree wearing a hat. Only asking which side a subject landed on
-- distinguishes "granted" from "carved out".
treeExclusionSides :: Either EnError ExpandTree -> Maybe ([ExpandNode], [ExpandNode])
treeExclusionSides =
  either (const Nothing) (firstExclusion . (view (#children)))
  where
    firstExclusion nodes =
      case [(granted, subtracted) | ExpandExclusion granted subtracted <- nodes] of
        sides : _ -> Just sides
        [] -> Nothing

kikanSchemaManual :: Schema
kikanSchemaManual =
  Schema
    { objectTypes =
        Map.fromList
          [ (ObjectType "user", Map.empty),
            ( ObjectType "org",
              Map.fromList
                [ relationEntry "member" userSubject This
                ]
            ),
            ( ObjectType "visibility_class",
              Map.fromList
                [ relationEntry "viewer" userSubject This
                ]
            ),
            ( ObjectType "space",
              Map.fromList
                [ relationEntry "owner" userSubject This,
                  relationEntry "member" (userSubject <> orgMemberSubject) This,
                  relationEntry "guest_org" orgSubject This,
                  relationEntry "parent" spaceSubject This,
                  relationEntry "visibility_class" visibilityClassSubject This,
                  relationEntry
                    "view"
                    Set.empty
                    ( Union
                        [ ComputedUserset (RelationName "owner"),
                          ComputedUserset (RelationName "member"),
                          TupleToUserset (RelationName "guest_org") (RelationName "member"),
                          TupleToUserset (RelationName "parent") (RelationName "view"),
                          TupleToUserset (RelationName "visibility_class") (RelationName "viewer")
                        ]
                    ),
                  relationEntry
                    "act"
                    Set.empty
                    ( Union
                        [ ComputedUserset (RelationName "owner"),
                          ComputedUserset (RelationName "member")
                        ]
                    ),
                  relationEntry
                    "audit"
                    Set.empty
                    ( Intersection
                        [ ComputedUserset (RelationName "owner"),
                          ComputedUserset (RelationName "member")
                        ]
                    ),
                  relationEntry
                    "member_not_owner"
                    Set.empty
                    ( Exclusion
                        (ComputedUserset (RelationName "member"))
                        (ComputedUserset (RelationName "owner"))
                    )
                ]
            ),
            ( ObjectType "intention",
              Map.fromList
                [ relationEntry "delegate" userSubject This,
                  relationEntry "view" Set.empty (ComputedUserset (RelationName "delegate"))
                ]
            )
          ],
      caveats =
        Map.fromList
          [ (CaveatName "within_autonomy", sampleCaveatDefinition)
          ]
    }

kikanSchemaReordered :: Schema
kikanSchemaReordered =
  kikanSchema
    & #objectTypes
    .~ Map.fromList (reverse (Map.toList (kikanSchema ^. #objectTypes)))
    & #caveats
    .~ Map.fromList (reverse (Map.toList (kikanSchema ^. #caveats)))

invalidTupleToUsersetSchema :: Schema
invalidTupleToUsersetSchema =
  Schema
    { objectTypes =
        Map.fromList
          [ (ObjectType "user", Map.empty),
            ( ObjectType "space",
              Map.fromList
                [ relationEntry "viewer" userSubject This,
                  relationEntry "bad" Set.empty (TupleToUserset (RelationName "viewer") (RelationName "member"))
                ]
            )
          ],
      caveats = Map.empty
    }

invalidWildcardUsersetSchema :: Schema
invalidWildcardUsersetSchema =
  Schema
    { objectTypes =
        Map.fromList
          [ (ObjectType "user", Map.empty),
            ( ObjectType "space",
              Map.fromList
                [ relationEntry
                    "viewer"
                    (Set.singleton AllowedSubject {objectType = ObjectType "user", relation = Just (RelationName "member"), wildcard = True})
                    This
                ]
            )
          ],
      caveats = Map.empty
    }

invalidWildcardTupleToUsersetSchema :: Schema
invalidWildcardTupleToUsersetSchema =
  Schema
    { objectTypes =
        Map.fromList
          [ ( ObjectType "user",
              Map.fromList
                [ relationEntry "member" userSubject This
                ]
            ),
            ( ObjectType "space",
              Map.fromList
                [ relationEntry
                    "viewer"
                    (Set.singleton AllowedSubject {objectType = ObjectType "user", relation = Nothing, wildcard = True})
                    This,
                  relationEntry "bad" Set.empty (TupleToUserset (RelationName "viewer") (RelationName "member"))
                ]
            )
          ],
      caveats = Map.empty
    }

unproductiveCycleSchema :: Schema
unproductiveCycleSchema =
  Schema
    { objectTypes =
        Map.fromList
          [ ( ObjectType "space",
              Map.fromList
                [ relationEntry "a" Set.empty (ComputedUserset (RelationName "b")),
                  relationEntry "b" Set.empty (ComputedUserset (RelationName "a"))
                ]
            )
          ],
      caveats = Map.empty
    }

schemaWithRelation :: Text -> Text -> Set.Set AllowedSubject -> Rewrite -> Schema
schemaWithRelation objectType relationName allowedSubjects rewrite =
  Schema
    { objectTypes =
        Map.fromList
          [ (ObjectType "user", Map.empty),
            ( ObjectType objectType,
              Map.fromList
                [ relationEntry relationName allowedSubjects rewrite
                ]
            )
          ],
      caveats = Map.empty
    }

relationEntry :: Text -> Set.Set AllowedSubject -> Rewrite -> (RelationName, Relation)
relationEntry name allowedSubjects rewrite =
  ( RelationName name,
    Relation
      { relationName = RelationName name,
        allowedSubjects = allowedSubjects,
        rewrite = rewrite
      }
  )

userSubject :: Set.Set AllowedSubject
userSubject =
  Set.singleton AllowedSubject {objectType = ObjectType "user", relation = Nothing, wildcard = False}

orgSubject :: Set.Set AllowedSubject
orgSubject =
  Set.singleton AllowedSubject {objectType = ObjectType "org", relation = Nothing, wildcard = False}

orgMemberSubject :: Set.Set AllowedSubject
orgMemberSubject =
  Set.singleton AllowedSubject {objectType = ObjectType "org", relation = Just (RelationName "member"), wildcard = False}

spaceSubject :: Set.Set AllowedSubject
spaceSubject =
  Set.singleton AllowedSubject {objectType = ObjectType "space", relation = Nothing, wildcard = False}

visibilityClassSubject :: Set.Set AllowedSubject
visibilityClassSubject =
  Set.singleton AllowedSubject {objectType = ObjectType "visibility_class", relation = Nothing, wildcard = False}

relationRef :: Text -> Text -> RelationRef
relationRef objectType relation =
  RelationRef {objectType = ObjectType objectType, relation = RelationName relation}

-- | Entry points come from the schema now, not the compiled graph: no engine reads
-- them, so they no longer ride along on the structure every evaluator carries. The
-- assertions are unchanged -- they test the compilation, which still exists.
hasEntry :: RelationRef -> SubjectSelector -> EntryKind -> Bool -> ValidSchema -> Bool
hasEntry target source kind recursive valid =
  any
    ( \entry ->
        (entry ^. #source) == source
          && (entry ^. #kind) == kind
          && (entry ^. #recursive) == recursive
    )
    (Map.findWithDefault [] target (entryPoints valid))

tupleStore :: TupleInterpreter
tupleStore =
  runTupleStoreInMemory fixtureTuples

recursiveTupleStore :: TupleInterpreter
recursiveTupleStore =
  runTupleStoreInMemory
    [ Tuple
        { object = recursiveSpace,
          relation = RelationName "parent",
          subject = SubjectId recursiveSpace,
          caveat = Nothing
        }
    ]

consistencyStore :: ConsistencyInterpreter
consistencyStore =
  runConsistencyStoreInMemory

-- | A consistency store that actually validates tokens, so a cursor test can
-- observe a rejection. The permissive 'consistencyStore' accepts anything.
strictConsistencyStore :: ConsistencyInterpreter
strictConsistencyStore =
  runConsistencyStoreInMemoryStrict (DatastoreId "test")

-- | A token this datastore minted, pinning 'testRevision'.
testToken :: ConsistencyToken
testToken =
  inMemoryToken (DatastoreId "test") testRevision

-- | A hand-written v1 cursor: the format en used to emit, whose revision field is
-- raw client-supplied text. This is the forgery B9 describes.
forgedLookupCursor :: LookupCursor
forgedLookupCursor =
  LookupCursor "lookup-v1|13:test-revision|0:|0:"

-- | Well-formed v2 framing, but the body is not a cursor at all.
garbageLookupCursor :: LookupCursor
garbageLookupCursor =
  LookupCursor "lookup-v2|4:oops"

-- | A structurally valid v2 cursor whose token another datastore minted.
foreignLookupCursor :: LookupCursor
foreignLookupCursor =
  encodeLookupCursor LookupCursorState {version = 2, token = inMemoryToken (DatastoreId "somebody-else") testRevision, lastObject = Nothing, frontier = []}

-- | A structurally valid v2 cursor whose token the datastore never minted.
tamperedTokenLookupCursor :: LookupCursor
tamperedTokenLookupCursor =
  encodeLookupCursor LookupCursorState {version = 2, token = ConsistencyToken "not-a-token", lastObject = Nothing, frontier = []}

fixedRevisionConsistencyStore :: Revision -> ConsistencyInterpreter
fixedRevisionConsistencyStore revision =
  interpret_ \case
    DecodeToken token ->
      pure (TokenMetadata token revision (DatastoreId "test") (SchemaHash "schema") Nothing)
    ValidateToken _ ->
      pure ()
    ResolveConsistency consistency ->
      pure ResolvedConsistency {consistency, revision}
    MintToken minted ->
      pure (inMemoryToken (DatastoreId "test") minted)

-- | Counts 'ResolveConsistency' calls only. 'MintToken' is a different question --
-- "give me a token for this revision" -- and answering it costs no snapshot
-- selection, so it must not inflate the count this store exists to measure.
countingConsistencyStore :: IORef Int -> ConsistencyInterpreter -> ConsistencyInterpreter
countingConsistencyStore count _ =
  interpret_ \case
    DecodeToken token ->
      pure (TokenMetadata token testRevision (DatastoreId "test") (SchemaHash "schema") Nothing)
    ValidateToken _ ->
      pure ()
    ResolveConsistency consistency -> do
      liftIO (modifyIORef' count (+ 1))
      pure ResolvedConsistency {consistency, revision = testRevision}
    MintToken minted ->
      pure (inMemoryToken (DatastoreId "test") minted)

countingTupleStore :: IORef Int -> TupleInterpreter -> TupleInterpreter
countingTupleStore count _ =
  interpretFixtureTupleStore (Just count) Nothing fixtureTuples

-- | Like 'countingTupleStore', but over a caller-supplied fixture.
countingStoreFor :: IORef Int -> [Tuple] -> TupleInterpreter
countingStoreFor count =
  interpretFixtureTupleStore (Just count) Nothing

-- | A store that makes every read of @badObject@ fail the check for that object.
--
-- The failure is injected as a row pointing at a relation the schema does not
-- define, so the evaluator returns @Left (UnknownRelation …)@ /as a value/. That
-- matters: 'checkMany' turns a returned @Left@ into a per-pair @Denied@, whereas an
-- error thrown through the @Error EnError@ effect would escape and fail the whole
-- batch.
--
-- An earlier version injected the failure by returning @HasMore@ forever and
-- relying on the (now deleted) @ensureExhausted@ to reject an unexhausted page.
-- That could not survive an evaluator that drains pages: the drain loop would
-- follow the cursor forever.
erroringTupleStore :: ObjectRef -> TupleInterpreter -> TupleInterpreter
erroringTupleStore badObject _ =
  interpretFixtureTupleStore Nothing (Just badObject) fixtureTuples

missingRelation :: RelationName
missingRelation =
  RelationName "injected-missing-relation"

injectedErrorRows :: ObjectRef -> RelationName -> TuplePage
injectedErrorRows badObject relation =
  TuplePage
    { rows =
        [ tupleRow
            1
            Tuple
              { object = badObject,
                relation,
                subject = SubjectSet badObject missingRelation,
                caveat = Nothing
              }
        ],
      state = Exhausted
    }

interpretFixtureTupleStore :: Maybe (IORef Int) -> Maybe ObjectRef -> [Tuple] -> TupleInterpreter
interpretFixtureTupleStore countRef errorObject tuples =
  interpret_ \case
    ReadObjectRelation _ object relation limit cursor -> do
      countRead
      if Just object == errorObject
        then pure (injectedErrorRows object relation)
        else pure (pageTuples limit cursor [tuple | tuple <- tuples, (tuple ^. #object) == object, (tuple ^. #relation) == relation])
    ReadStartingWithUser _ query -> do
      countRead
      pure
        ( pageTuples
            (query ^. #queryLimit)
            (query ^. #queryCursor)
            [ tuple
            | tuple <- tuples,
              (tuple ^. #object . #objectType) == (query ^. #queryType),
              (tuple ^. #relation) == (query ^. #queryRelation),
              (tuple ^. #subject) `elem` (query ^. #querySubjects)
            ]
        )
    ReadAllTuples _ limit cursor -> do
      countRead
      pure (pageTuples limit cursor tuples)
    ProbeTuples _ object relation subjects -> do
      countRead
      if Just object == errorObject
        then pure []
        else
          pure
            [ tupleRow index tuple
            | (index, tuple) <- zip [1 ..] tuples,
              (tuple ^. #object) == object,
              (tuple ^. #relation) == relation,
              (tuple ^. #subject) `elem` subjects
            ]
    ReadRelationships _ relationshipFilter limit cursor -> do
      countRead
      pure (pageTuples limit cursor (filter (matchesRelationshipFilter relationshipFilter) tuples))
    ReadRelationshipPage _ token relationshipFilter pageRequest -> do
      countRead
      pure $
        relationshipPageFromRows
          token
          pageRequest
          [ tupleRow index tuple
          | (index, tuple) <- zip [1 ..] tuples,
            matchesRelationshipFilter relationshipFilter tuple
          ]
    CountRelationships _ relationshipFilter -> do
      countRead
      pure (fromIntegral (length (filter (matchesRelationshipFilter relationshipFilter) tuples)))
    -- This fixture store is immutable — 'ApplyTupleWrites' above is a no-op that
    -- mints a token — so a filtered delete reports what it would retire and retires
    -- nothing. The engine tests this store serves never write. 'runTupleStoreInMemory'
    -- in "En.Conformance.Kikan" is the stateful store, and it deletes for real.
    DeleteRelationships relationshipFilter ->
      pure
        ( fromIntegral (length (filter (matchesRelationshipFilter relationshipFilter) tuples)),
          ConsistencyToken "in-memory-write"
        )
    ApplyTupleWrites _ ->
      pure (ConsistencyToken "in-memory-write")
    HeadRevision ->
      pure testRevision
    OptimizedRevision ->
      pure testRevision
    OldestRetainedXid ->
      pure 0
    AdvanceGcHorizon ->
      pure 0
    ReapDeletedTuples _ ->
      pure 0
  where
    countRead =
      traverse_ (\ref -> liftIO (modifyIORef' ref (+ 1))) countRef

minLevelSchema :: Schema
minLevelSchema =
  testSchemaOrError $ do
    minLevel <-
      Schema.caveatWith
        "min_level"
        [ Schema.parameter "clearance" ParameterInteger,
          Schema.parameter "level" ParameterInteger
        ]
        (Schema.cmpGe (Schema.ctxParam "clearance") (Schema.payloadParam "level"))
    userObject <- Schema.object "user" []
    documentObject <-
      Schema.object
        "document"
        [ Schema.relation "viewer" [Schema.subject "user"] Schema.this,
          Schema.permission "view" (Schema.computed "viewer")
        ]
    Schema.buildWithCaveats [minLevel] [userObject, documentObject]

minLevelTuple :: Tuple
minLevelTuple =
  Tuple
    { object = minLevelDocument,
      relation = RelationName "viewer",
      subject = SubjectId user,
      caveat =
        Just
          TupleCaveat
            { name = CaveatName "min_level",
              payload = CaveatPayload (Map.fromList [("level", ValueInteger 3)])
            }
    }

minLevelAllowedContext :: CaveatContext
minLevelAllowedContext =
  CaveatContext (Map.fromList [("clearance", ValueInteger 5)])

minLevelDeniedContext :: CaveatContext
minLevelDeniedContext =
  CaveatContext (Map.fromList [("clearance", ValueInteger 2)])

minLevelDocument :: ObjectRef
minLevelDocument =
  ObjectRef
    { objectType = ObjectType "document",
      objectId = "classified"
    }

publicSchema :: Schema
publicSchema =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    org <-
      Schema.object
        "org"
        [Schema.relation "member" [Schema.subject "user"] Schema.this]
    spaceObject <-
      Schema.object
        "space"
        [ Schema.relation "viewer" [Schema.wildcardSubject "user"] Schema.this,
          Schema.permission "view" (Schema.computed "viewer")
        ]
    Schema.build [userObject, org, spaceObject]

-- | A schema whose intersection has a conjunct that expands to more than one node.
--
-- Every kikan conjunct is a @ComputedUserset@, which expands to exactly one 'ExpandUserset'
-- node — so on kikan fixtures alone, "one child per conjunct" and "all branches concatenated"
-- produce identical trees, and a test over them proves nothing. @reviewer@ intersects a
-- @This@ (one node per stored row) with a computed userset, which tells the two apart.
branchSchema :: Schema
branchSchema =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    doc <-
      Schema.object
        "doc"
        [ Schema.relation "approver" [Schema.subject "user"] Schema.this,
          Schema.relation
            "reviewer"
            [Schema.subject "user"]
            (Schema.allOf Schema.this [Schema.computed "approver"])
        ]
    Schema.build [userObject, doc]

reviewDoc :: ObjectRef
reviewDoc =
  ObjectRef
    { objectType = ObjectType "doc",
      objectId = "review-doc"
    }

branchTuples :: [Tuple]
branchTuples =
  [ Tuple {object = reviewDoc, relation = RelationName "reviewer", subject = SubjectId alice, caveat = Nothing},
    Tuple {object = reviewDoc, relation = RelationName "reviewer", subject = SubjectId bob, caveat = Nothing},
    Tuple {object = reviewDoc, relation = RelationName "approver", subject = SubjectId alice, caveat = Nothing}
  ]

publicTuple :: Tuple
publicTuple =
  Tuple
    { object = publicSpace,
      relation = RelationName "viewer",
      subject = SubjectWildcard (ObjectType "user"),
      caveat = Nothing
    }

publicSpace :: ObjectRef
publicSpace =
  ObjectRef
    { objectType = ObjectType "space",
      objectId = "public"
    }

streamingSchema :: Schema
streamingSchema =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    folderObject <-
      Schema.object
        "folder"
        [Schema.relation "viewer" [Schema.subject "user"] Schema.this]
    Schema.build [userObject, folderObject]

streamingTuples :: [Tuple]
streamingTuples =
  [ Tuple
      { object = folder,
        relation = RelationName "viewer",
        subject = SubjectId paginator,
        caveat = Nothing
      }
  | folder <- folders
  ]

folders :: [ObjectRef]
folders =
  [ ObjectRef
      { objectType = ObjectType "folder",
        objectId = "folder-" <> showText index
      }
  | index <- [1 :: Int .. 1200]
  ]

paginator :: ObjectRef
paginator =
  ObjectRef
    { objectType = ObjectType "user",
      objectId = "paginator"
    }

-- | Two groups that contain each other. This is legal data, not corrupt data:
-- @group:a#member@group:b#member@ and its mirror simply say the two groups share
-- their membership.
--
-- The union defining @doc#view@ puts the cyclic @team@ branch first, so a check
-- that answers correctly cannot be doing so merely by reaching an earlier branch.
cyclicSchema :: Schema
cyclicSchema =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    groupObject <-
      Schema.object
        "group"
        [Schema.relation "member" [Schema.subject "user", Schema.userset "group" "member"] Schema.this]
    docObject <-
      Schema.object
        "doc"
        [ Schema.relation "viewer" [Schema.subject "user"] Schema.this,
          Schema.relation "team" [Schema.userset "group" "member"] Schema.this,
          Schema.permission "view" (Schema.anyOf (Schema.computed "team") [Schema.computed "viewer"])
        ]
    Schema.build [userObject, groupObject, docObject]

groupA :: ObjectRef
groupA =
  ObjectRef {objectType = ObjectType "group", objectId = "a"}

groupB :: ObjectRef
groupB =
  ObjectRef {objectType = ObjectType "group", objectId = "b"}

docD :: ObjectRef
docD =
  ObjectRef {objectType = ObjectType "doc", objectId = "d"}

carol :: ObjectRef
carol =
  ObjectRef {objectType = ObjectType "user", objectId = "carol"}

-- | @dave@ has no tuples: his only route to @doc:d@ runs through the cycle.
dave :: ObjectRef
dave =
  ObjectRef {objectType = ObjectType "user", objectId = "dave"}

cyclicTuples :: [Tuple]
cyclicTuples =
  [ Tuple {object = groupA, relation = RelationName "member", subject = SubjectSet groupB (RelationName "member"), caveat = Nothing},
    Tuple {object = groupB, relation = RelationName "member", subject = SubjectSet groupA (RelationName "member"), caveat = Nothing},
    Tuple {object = docD, relation = RelationName "team", subject = SubjectSet groupA (RelationName "member"), caveat = Nothing},
    Tuple {object = docD, relation = RelationName "viewer", subject = SubjectId carol, caveat = Nothing}
  ]

-- | @x = y or direct@ and @y = x@: a two-permission cycle where @x@ also has a
-- branch that genuinely grants.
--
-- Evaluating @x@ descends into @y@, which cuts back to @x@ and so contributes
-- 'Denied' -- an answer true only inside that stack, since @y@ evaluated on its own
-- is 'Allowed' by way of @x@'s @direct@ branch. If that stack-local 'Denied' is
-- memoized, a later pair of the same batch asking about @y@ reads it and is wrongly
-- denied. This fixture is the regression test for that.
taintSchema :: Schema
taintSchema =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    nodeObject <-
      Schema.object
        "node"
        [ Schema.relation "direct" [Schema.subject "user"] Schema.this,
          Schema.permission "x" (Schema.anyOf (Schema.computed "y") [Schema.computed "direct"]),
          Schema.permission "y" (Schema.computed "x")
        ]
    Schema.build [userObject, nodeObject]

taintNode :: ObjectRef
taintNode =
  ObjectRef {objectType = ObjectType "node", objectId = "n"}

taintTuples :: [Tuple]
taintTuples =
  [ Tuple {object = taintNode, relation = RelationName "direct", subject = SubjectId carol, caveat = Nothing}
  ]

-- | A chain of 26 distinct spaces, each the parent of the next: acyclic, but
-- deeper than @maxDepth@ (25). This is what keeps the depth budget under test once
-- cycles stop producing errors of their own.
deepChainSchema :: Schema
deepChainSchema =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    spaceObject <-
      Schema.object
        "space"
        [ Schema.relation "owner" [Schema.subject "user"] Schema.this,
          Schema.relation "parent" [Schema.subject "space"] Schema.this,
          Schema.permission "view" (Schema.anyOf (Schema.computed "owner") [Schema.arrow "parent" "view"])
        ]
    Schema.build [userObject, spaceObject]

deepChainLength :: Int
deepChainLength =
  26

deepSpace :: Int -> ObjectRef
deepSpace index =
  ObjectRef {objectType = ObjectType "space", objectId = "deep-" <> showText index}

-- | The head of a four-space suffix of the deep chain: @deep-23@ through the
-- @deep-26@ root. It resolves comfortably under the default depth budget of 25 and
-- fails under a budget of 3, which is what makes 'En.Budget.maxDepth' observable.
shallowChainRoot :: ObjectRef
shallowChainRoot =
  deepSpace (deepChainLength - 3)

-- | @deep-1@ is the deepest; @deep-26@ is the root and holds the owner grant.
deepChainTuples :: [Tuple]
deepChainTuples =
  [ Tuple
      { object = deepSpace index,
        relation = RelationName "parent",
        subject = SubjectId (deepSpace (index + 1)),
        caveat = Nothing
      }
  | index <- [1 .. deepChainLength - 1]
  ]
    <> [ Tuple
           { object = deepSpace deepChainLength,
             relation = RelationName "owner",
             subject = SubjectId user,
             caveat = Nothing
           }
       ]

-- | @enter = allowed - banned@, where the @allowed@ grant is caveated and the
-- @banned@ grant is not. A subject who is provably banned must be denied even when
-- the base could not be settled without more request context.
roomSchema :: Schema
roomSchema =
  testSchemaOrError $ do
    autonomy <-
      Schema.caveatWith
        "within_autonomy"
        [ Schema.parameter "requested_autonomy" (ParameterEnum ["read", "act"]),
          Schema.parameter "autonomy" (ParameterEnum ["read", "act", "admin"]),
          Schema.parameter "current_time" ParameterTimestamp,
          Schema.parameter "until" ParameterTimestamp
        ]
        ( Schema.predAnd
            [ Schema.cmpLe (Schema.ctxParam "requested_autonomy") (Schema.payloadParam "autonomy"),
              Schema.cmpLe (Schema.ctxParam "current_time") (Schema.payloadParam "until")
            ]
        )
    clearance <-
      Schema.caveatWith
        "min_clearance"
        [ Schema.parameter "clearance" ParameterInteger,
          Schema.parameter "level" ParameterInteger
        ]
        (Schema.cmpGe (Schema.ctxParam "clearance") (Schema.payloadParam "level"))
    userObject <- Schema.object "user" []
    roomObject <-
      Schema.object
        "room"
        [ Schema.relation "allowed" [Schema.subject "user"] Schema.this,
          Schema.relation "banned" [Schema.subject "user"] Schema.this,
          Schema.permission "enter" (Schema.minus (Schema.computed "allowed") (Schema.computed "banned"))
        ]
    Schema.buildWithCaveats [autonomy, clearance] [userObject, roomObject]

roomR :: ObjectRef
roomR =
  ObjectRef {objectType = ObjectType "room", objectId = "r"}

erin :: ObjectRef
erin =
  ObjectRef {objectType = ObjectType "user", objectId = "erin"}

frank :: ObjectRef
frank =
  ObjectRef {objectType = ObjectType "user", objectId = "frank"}

-- | @erin@ is conditionally allowed and unconditionally banned; @frank@ is
-- conditionally allowed and not banned at all.
roomTuples :: [Tuple]
roomTuples =
  [ Tuple {object = roomR, relation = RelationName "allowed", subject = SubjectId erin, caveat = Just autonomyCaveat},
    Tuple {object = roomR, relation = RelationName "banned", subject = SubjectId erin, caveat = Nothing},
    Tuple {object = roomR, relation = RelationName "allowed", subject = SubjectId frank, caveat = Just autonomyCaveat}
  ]

-- | As 'roomTuples', but @erin@'s ban is itself caveated, on a different caveat.
caveatedBanTuples :: [Tuple]
caveatedBanTuples =
  [ Tuple {object = roomR, relation = RelationName "allowed", subject = SubjectId erin, caveat = Just autonomyCaveat},
    Tuple {object = roomR, relation = RelationName "banned", subject = SubjectId erin, caveat = Just banCaveat}
  ]

-- | A second caveat with a distinct name and a distinct missing context key, so
-- that merging the base's obligation with the subtrahend's yields two entries
-- rather than one deduplicated entry.
banCaveat :: TupleCaveat
banCaveat =
  TupleCaveat
    { name = CaveatName "min_clearance",
      payload = CaveatPayload (Map.fromList [("level", ValueInteger 1)])
    }

-- | A space shared with many organisations, where the checked user belongs to
-- exactly one of them. Answering "is this user a member?" by recursing into each
-- organisation costs one store read per organisation; asking storage once which
-- organisations contain the user costs one read for all of them.
--
-- The second caveat exists so a grant can be gated on two independent conditions,
-- one on each edge of the two-level path (space to org, org to user).
groupSchema :: Schema
groupSchema =
  testSchemaOrError $ do
    minLevel <-
      Schema.caveatWith
        "min_level"
        [ Schema.parameter "clearance" ParameterInteger,
          Schema.parameter "level" ParameterInteger
        ]
        (Schema.cmpGe (Schema.ctxParam "clearance") (Schema.payloadParam "level"))
    minRank <-
      Schema.caveatWith
        "min_rank"
        [ Schema.parameter "rank" ParameterInteger,
          Schema.parameter "floor" ParameterInteger
        ]
        (Schema.cmpGe (Schema.ctxParam "rank") (Schema.payloadParam "floor"))
    userObject <- Schema.object "user" []
    orgObject <-
      Schema.object
        "org"
        [Schema.relation "member" [Schema.subject "user"] Schema.this]
    spaceObject <-
      Schema.object
        "space"
        [Schema.relation "member" [Schema.subject "user", Schema.userset "org" "member"] Schema.this]
    Schema.buildWithCaveats [minLevel, minRank] [userObject, orgObject, spaceObject]

groupUser :: ObjectRef
groupUser =
  ObjectRef {objectType = ObjectType "user", objectId = "group-user"}

manyGroupSpace :: ObjectRef
manyGroupSpace =
  ObjectRef {objectType = ObjectType "space", objectId = "many-groups"}

groupOrgs :: [ObjectRef]
groupOrgs =
  [ ObjectRef {objectType = ObjectType "org", objectId = "org-" <> showText index}
  | index <- [1 :: Int .. 20]
  ]

-- | The user belongs only to the last organisation, so a per-group recursion
-- would probe all twenty before finding the grant.
manyGroupTuples :: [Tuple]
manyGroupTuples =
  [ Tuple
      { object = manyGroupSpace,
        relation = RelationName "member",
        subject = SubjectSet org (RelationName "member"),
        caveat = Nothing
      }
  | org <- groupOrgs
  ]
    <> [ Tuple
           { object = last groupOrgs,
             relation = RelationName "member",
             subject = SubjectId groupUser,
             caveat = Nothing
           }
       ]

caveatedGroupSpace :: ObjectRef
caveatedGroupSpace =
  ObjectRef {objectType = ObjectType "space", objectId = "caveated-groups"}

caveatedOrg :: ObjectRef
caveatedOrg =
  ObjectRef {objectType = ObjectType "org", objectId = "caveated"}

-- | Both edges of the two-level path are caveated, on different caveats.
caveatedGroupTuples :: [Tuple]
caveatedGroupTuples =
  [ Tuple
      { object = caveatedGroupSpace,
        relation = RelationName "member",
        subject = SubjectSet caveatedOrg (RelationName "member"),
        caveat = Just TupleCaveat {name = CaveatName "min_level", payload = CaveatPayload (Map.fromList [("level", ValueInteger 3)])}
      },
    Tuple
      { object = caveatedOrg,
        relation = RelationName "member",
        subject = SubjectId groupUser,
        caveat = Just TupleCaveat {name = CaveatName "min_rank", payload = CaveatPayload (Map.fromList [("floor", ValueInteger 2)])}
      }
  ]

-- | One folder whose @viewer@ relation is wider than a single store page
-- (@pageLimit@ is 1000 in "En.Check"), used to prove that a check on a wide
-- relation answers instead of erroring. @wideMember@ sits past the first page,
-- so reading only page one cannot find it.
wideFolder :: ObjectRef
wideFolder =
  ObjectRef
    { objectType = ObjectType "folder",
      objectId = "wide"
    }

wideMember :: ObjectRef
wideMember =
  ObjectRef
    { objectType = ObjectType "user",
      objectId = "wide-member"
    }

wideTuples :: [Tuple]
wideTuples =
  [ Tuple
      { object = wideFolder,
        relation = RelationName "viewer",
        subject = SubjectId member,
        caveat = Nothing
      }
  | member <- wideMembers
  ]

wideMembers :: [ObjectRef]
wideMembers =
  fmap filler [1 .. 1199] <> [wideMember] <> fmap filler [1200 .. 1500]
  where
    filler index =
      ObjectRef
        { objectType = ObjectType "user",
          objectId = "wide-filler-" <> showText (index :: Int)
        }

expandTuples :: [Tuple]
expandTuples =
  [ Tuple
      { object = crowdedFolder,
        relation = RelationName "viewer",
        subject =
          SubjectId
            ObjectRef
              { objectType = ObjectType "user",
                objectId = "expand-user-" <> showText index
              },
        caveat = Nothing
      }
  | index <- [1 :: Int .. 1200]
  ]

crowdedFolder :: ObjectRef
crowdedFolder =
  ObjectRef
    { objectType = ObjectType "folder",
      objectId = "crowded"
    }

showText :: (Show a) => a -> Text
showText =
  Text.pack . show

-- | Two children inheriting from one root, gated by an exclusion so that lookup
-- must confirm its candidates. Confirming @memo-child-b@ re-derives
-- @memo-root#inherited@, which confirming @memo-child-a@ has already computed -- so a
-- memo threaded across the candidate list must serve it from the entry rather than
-- re-reading the store.
sharedMemoSchema :: Schema
sharedMemoSchema =
  testSchemaOrError $ do
    userObject <- Schema.object "user" []
    spaceObject <-
      Schema.object
        "space"
        [ Schema.relation "owner" [Schema.subject "user"] Schema.this,
          Schema.relation "parent" [Schema.subject "space"] Schema.this,
          Schema.relation "banned" [Schema.subject "user"] Schema.this,
          Schema.permission "inherited" (Schema.anyOf (Schema.computed "owner") [Schema.arrow "parent" "inherited"]),
          Schema.permission "enter" (Schema.minus (Schema.computed "inherited") (Schema.computed "banned"))
        ]
    Schema.build [userObject, spaceObject]

sharedMemoTuples :: [Tuple]
sharedMemoTuples =
  [ Tuple {object = memoRoot, relation = RelationName "owner", subject = SubjectId alice, caveat = Nothing},
    Tuple {object = memoChildA, relation = RelationName "parent", subject = SubjectId memoRoot, caveat = Nothing},
    Tuple {object = memoChildB, relation = RelationName "parent", subject = SubjectId memoRoot, caveat = Nothing}
  ]

alice :: ObjectRef
alice =
  ObjectRef {objectType = ObjectType "user", objectId = "alice"}

memoRoot :: ObjectRef
memoRoot =
  ObjectRef {objectType = ObjectType "space", objectId = "memo-root"}

memoChildA :: ObjectRef
memoChildA =
  ObjectRef {objectType = ObjectType "space", objectId = "memo-child-a"}

memoChildB :: ObjectRef
memoChildB =
  ObjectRef {objectType = ObjectType "space", objectId = "memo-child-b"}

testSchemaOrError :: Either EnError Schema -> Schema
testSchemaOrError =
  either (error . ("invalid test schema fixture: " <>) . show) id

obligation :: Text -> [Text] -> CaveatObligation
obligation name missing =
  CaveatObligation {caveat = CaveatName name, missingContext = missing}

assertValidationFails :: String -> Schema -> IO ()
assertValidationFails label candidate =
  case validate candidate of
    Left _ -> pure ()
    Right () -> fail (label <> "\nexpected validation failure")

assertBool :: String -> Bool -> IO ()
assertBool label actual
  | actual = pure ()
  | otherwise = fail (label <> "\nexpected True\nactual:   False")

assertEqual :: (Eq a, Show a) => String -> a -> a -> IO ()
assertEqual label expected actual
  | expected == actual = pure ()
  | otherwise =
      fail $
        label
          <> "\nexpected: "
          <> show expected
          <> "\nactual:   "
          <> show actual

assertLeftEq :: (Eq a, Show a) => String -> a -> Either a b -> IO ()
assertLeftEq label expected actual =
  case actual of
    Left value | value == expected -> pure ()
    Left value ->
      fail $
        label
          <> "\nexpected: Left "
          <> show expected
          <> "\nactual:   "
          <> show value
    Right _ ->
      fail $
        label
          <> "\nexpected: Left "
          <> show expected
          <> "\nactual:   Right _"

assertLookupObjects :: String -> [LookupObject] -> [LookupObject] -> IO ()
assertLookupObjects label expected actual
  | expected == actual = pure ()
  | otherwise =
      fail $
        label
          <> "\nexpected count: "
          <> show (length expected)
          <> "\nactual count:   "
          <> show (length actual)
          <> "\nfirst mismatch: "
          <> show (firstMismatch expected actual)
  where
    firstMismatch [] [] = Nothing
    firstMismatch [] (found : _) = Just (Nothing, Just found)
    firstMismatch (wanted : _) [] = Just (Just wanted, Nothing)
    firstMismatch (wanted : wantRest) (found : foundRest)
      | wanted == found = firstMismatch wantRest foundRest
      | otherwise = Just (Just wanted, Just found)
