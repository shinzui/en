---
id: 79
slug: explain-a-check-decision-in-the-engine
title: "Explain a check decision in the engine"
kind: exec-plan
created_at: 2026-12-25T22:39:11Z
intention: "intention_01maqnjd1jemf91fk34z05rrrx"
master_plan: "docs/masterplans/13-make-en-decisions-explainable-and-measurable.md"
provenance:
  created_by:
    model: "claude-opus-5-6"
    harness: "claude-code"
    at: 2026-12-25T22:39:11Z
  revisions:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-26T05:50:15Z
      mode: "update"
      note: "Preserve ordinary check read counts and bound diagnostic store work"
    - model: "gpt-6.2-sol"
      harness: "codex-cli"
      at: 2026-12-26T06:00:25Z
      mode: "implement"
      note: "Implement the engine profiler, bounded tree, renderer and equivalence checks"
---

# Explain a check decision in the engine

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

En answers "may this subject do this to this object?" with allowed, denied, or conditional. It
does not say why. Someone investigating a surprising refusal must read the schema, query stored
relationships by hand and repeat the evaluation in their head.

After this plan, an application embedding `en-core` can call `En.Explain.explain` with the
arguments of a check and receive the decision, a tree showing how each rule and relationship
contributed to it, and the measured cost of the real evaluation. `renderExplanation` turns the
result into readable text. For a user who is in no group that can view a document, it looks like:

```text
DENIED  user:ann  view  document:plan
document:plan#view                                denied
  any of
    document:plan#owner                           denied   no matching relationship
    document:plan#viewer                          denied
      group:eng#member (via stored relationship)  denied   no matching relationship
cost: 7 store reads, 1 row, 1.8 ms
```

The function is proven by tests. No server is involved; HTTP and command-line access are
`docs/plans/80-serve-check-explanations-over-http-the-client-and-the-command-line.md`.


## Progress

- [x] Milestone 1: `explain` returns the engine's own decision and a cost profile, measured
      without any change to `En.Check`.
- [x] Milestone 2: `explain` returns the decision tree, and an equivalence test shows that the
      tree never contradicts `check` across every rewrite form.
- [x] Milestone 3: the tree stays bounded and useful on wide and cyclic data, and
      `renderExplanation` prints it.


## Surprises & Discoveries

The store's exact probe API returns an unpaged list. The diagnostic pass
prioritizes matching subjects within its bounded forward scan and uses bounded
reverse reads to put direct group memberships ahead of other nested groups. An
unread page continuation counts as one omission because the cursor carries no
remaining count.


## Decision Log

- Decision: Run the unmodified check engine for the decision and the cost, then a separate
  evaluator for the tree.
  Rationale: the engine skips work on purpose, so its trace would omit the refused branches a
  reader needs. Recording a trace would also add cost to every production check.
  Date: 2026-12-25
- Decision: Measure cost by interposing on the `TupleStore` effect.
  Rationale: `En.Effect.CachedTupleStore` already wraps the store this way. It sees every read the
  engine issues, needs no change to the engine, and exists only while an explanation runs.
  Date: 2026-12-25
- Decision: Bypass the decision cache, but not a tuple-read cache installed by the host.
  Rationale: the host installs that cache below the point where `explain` runs, so `explain`
  cannot see past it. Reported durations are what a check without a cached decision would
  experience. The documentation must say so. Both caches are off by default.
  Date: 2026-12-25
- Decision: When the check itself fails, for example with `ResolutionLimitExceeded`, `explain`
  fails with the same error.
  Rationale: this keeps one meaning for `decision`. Explaining failures is a possible extension.
  Date: 2026-12-25


## Outcomes & Retrospective

The engine returns the real check verdict, the store profile for that check, and
the separate diagnostic tree from the same revision. The two core suites passed.
Equivalence covered 36,864 questions across 1,024 distinct tuple sets. Replacing
the diagnostic union with intersection made the complete-tree assertion fail in
world 1. Restoring union restored agreement. Tests also cover exact rendered
text, cycles, a broken skipped branch, store-error propagation, the granting
group at the end of a 2,000-group relation, and no reads beyond 5,000 diagnostic
rows. The ordinary check code and existing read-count assertions are unchanged.

[ADR 14](../adr/0014-check-explanations-use-a-separate-diagnostic-evaluation.md)
records the boundary between authorization and diagnostics.


## Context and Orientation

En is a relationship-based authorization engine. A **tuple** is a stored relationship such as
`group:eng#member@user:ann`, meaning "ann is a member of group eng". A **schema** gives each object
type **relations**, and each relation a **rewrite**: the rule computing who holds it. The rewrite
forms, in `en-core/src/En/Schema/Types.hs`, are:

- `This`: the tuples stored on the relation itself.
- `ComputedUserset r`: whoever holds relation `r` on the same object.
- `TupleToUserset t r`: follow relation `t` to other objects, then whoever holds `r` there.
- `Union`, `Intersection`, `Exclusion`: any of, all of, and "a but not b".
- `Caveated c inner`: `inner`, but only if the named condition `c` passes.

A tuple's subject can be a concrete object, everyone of a type (a **wildcard**), or a **subject
set** such as `group:eng#member`. A **caveat** is a named condition evaluated against request
**context**. If context is missing the decision is `Conditional`, listing **obligations**.

The files that matter:

- `en-core/src/En/Check.hs` is the engine. `evalRelationMemo` evaluates one subject, relation and
  object. It refuses to go deeper than `maxDepth`, and treats a question it is already inside as
  "no members", which is how cycles end. `evalThisMemo` handles stored tuples: it first asks
  whether the subject is named directly (a **probe**), then reads the whole relation, then asks
  in one batched reverse query which nested groups contain the subject, and only then recurses.
  `evalBranchesMemo` stops at the first branch that settles a union or intersection.
  `checkAtRevisionWithBudget` evaluates at an already chosen snapshot and is exported.
- `en-core/src/En/Decision.hs` holds `CheckDecision` and the functions that combine decisions:
  `unionDecisions`, `intersectionDecisions`, `exclusionDecisions`.
- `en-core/src/En/Caveat.hs` exports `evaluateCaveat`.
- `en-core/src/En/Effect/TupleStore.hs` is the storage interface. The engine's three reads are
  `ProbeTuples`, `ReadObjectRelation` and `ReadStartingWithUser`.
- `en-core/src/En/Effect/CachedTupleStore.hs` shows how to wrap those three with `interpose` and
  forward everything else with `passthrough`.
- `en-core/src/En/Budget.hs` holds `EvaluationBudget`: `maxDepth`, `pageLimit`, `resultCap`.
- `en-core/src/En/Store/InMemory.hs` is a complete store for tests: `newInMemoryWorld` and
  `runInMemoryStores`.
- `en-core/test/Main.hs` is the `en-core-interface-tests` suite. It is plain `IO` assertions with
  no property-testing library. `en-core/test/RecursiveLookup.hs` is an example of a separate
  test module wired into it.

Relevant decisions: [ADR 3](../adr/0003-the-in-memory-store-is-for-tests-and-demos-only.md) says
the in-memory store mirrors production reads and is for tests.
[ADR 7](../adr/0007-generic-lens-labels-are-en-s-record-access-idiom.md) sets the
`value ^. #field` record style. [ADR 11](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md)
requires a benchmark gate for request-path changes. Keep the new module outside
every existing execution path. Ordinary checks must never allocate a profile or tree,
read a diagnostic clock, install the explanation interposer or run a second evaluation.


## Plan of Work

### Milestone 1: decision and cost

Create `en-core/src/En/Explain.hs` and expose it in `en-core/en-core.cabal`. `explain` resolves
consistency once, times that step, mints the token, and calls `checkAtRevisionWithBudget` with
`emptyCheckMemo` under a private interposer that records each of the three engine reads: which
operation, the object type, the object id when there is one, the relation, rows returned and
elapsed nanoseconds. Use `GHC.Clock.getMonotonicTimeNSec`; the function therefore needs
`IOE :> es`.

Keep totals for every read, but at most 200 individual entries, with a count of those left out.
A check over a wide relation can issue thousands of reads.

Accept when a direct grant reports exactly one probe, a nested grant reports the same decision as
`check`, and `git diff` shows `en-core/src/En/Check.hs` unchanged.

### Milestone 2: the tree

Add the explaining evaluator to the same module. It walks the rewrite of the requested relation at
the same revision and visits every branch, including those after a settling one. Each node has a
step (what was considered), an outcome and children. Combine outcomes with the functions from
`En.Decision` and evaluate caveats immediately with `evaluateCaveat`, since a request context is
available.

An outcome is either decided, carrying a `CheckDecision`, or `NotExplored` with a reason. Unknown
outcomes combine cautiously. A union is allowed if any child is allowed, and otherwise unknown if
any child is unknown. An intersection is denied if any child is denied, and otherwise unknown if
any is unknown. An exclusion is denied if its base is denied or its subtracted side is allowed,
and otherwise unknown if either is unknown. This yields the central guarantee: **the root is either
unknown or equal to the engine's decision.** Compare conditional obligations as sets.

A question already on the current path is decided as denied, as in the engine, and marked as a
cycle. A branch deeper than `maxDepth` is `NotExplored DepthLimit`. A branch that raises an
`EnError` the engine never reached is `NotExplored (BranchFailed reason)`: a broken unrelated
branch must not hide the explanation. Store failures (`StoreError`) still fail the call.

Prove the guarantee in a new test module, `en-core/test/ExplainEquivalence.hs`. Add no dependency:
enumerate small worlds. Use a schema with one relation per rewrite form plus nested combinations,
a pool of about ten candidate tuples covering direct, wildcard, nested, caveated and cyclic
grants, and every subset of that pool. Compare the root with `check` for each subject and
permission, under contexts that pass, fail and omit the caveat's input. Keep the run under a
minute; shrink the pool before sampling. When the tree is complete, also require the root to be
decided.

### Milestone 3: bounds and text

Bound the tree with `ExplainLimits`: 500 nodes and 5,000 rows read by the explaining pass. On
reaching either, stop descending, mark remaining nodes `NotExplored`, count omitted children on
their parent, and set `truncated`. These are constants in `defaultExplainLimits`, never request
input, for the reason `En.Budget` gives: a caller who can raise a bound can amplify load.

Enforce the limits as work proceeds. Cap each forward and reverse page request at
the remaining row allowance and stop fetching when either allowance runs out.
Test with a counting store on a relation larger than 5,000 rows. Isolate the tree
pass from the real check and assert that it issues no further reads after truncation.
Building the whole tree and trimming the response would still overload the store.

Truncation must not hide a common answer. For stored tuples, emit rows naming the subject
first. Then use `readStartingWithUser`, as the engine does, to find nested groups that contain the
subject directly, and visit those before the rest.

Add `renderExplanation :: Explanation -> Text`, producing the layout shown in Purpose, with stable
ordering so tests can assert it exactly.

Accept with three tests: an object shared with 2,000 groups where the subject belongs only to the
last returns a truncated tree that still shows the granting group; a cyclic group pair terminates
and marks the cycle; and the rendered text of one denied and one conditional check matches
exactly.

Write the ADR described in the parent MasterPlan and add an "Explaining a check" section to
`docs/user/queries-and-writes.md` for embedding applications, including the caching caveat.


## Concrete Steps

From the repository root, inside the development shell:

```bash
cabal build en-core
cabal test en-core-interface-tests en-core-conformance
nix fmt
```

Both suites should report `PASS`. To see an explanation, evaluate one against the in-memory store in
`cabal repl en-core` with `renderExplanation`, using the fixture world from the tests.

Commits use Conventional Commits and carry these trailers:

```text
MasterPlan: docs/masterplans/13-make-en-decisions-explainable-and-measurable.md
ExecPlan: docs/plans/79-explain-a-check-decision-in-the-engine.md
Intention: intention_01maqnjd1jemf91fk34z05rrrx
```


## Validation and Acceptance

The plan is accepted when all of these hold:

- The equivalence test passes over every enumerated world, and fails if one combination rule in
  the explainer is deliberately inverted. Try this once and record the result.
- A denied explanation names every branch that could have granted access, or says it is truncated.
- An allowed explanation contains the stored tuple that grants access.
- A conditional explanation names the caveat and its missing context keys.
- `en-core/src/En/Check.hs` is unchanged. Keep the existing read-count tests in
  `en-core/test/Main.hs` passing unchanged. A wide direct grant still takes one probe
  and the nested-group fixture still takes three reads. Only `explain` performs
  the bounded second pass.


## Idempotence and Recovery

All changes are additive and in memory. Tests can be rerun freely. Removing `En.Explain` and its
test module fully reverts the work.


## Interfaces and Dependencies

No new package dependency. At the end, `En.Explain` exports the following. Names may be refined
during implementation, but plan 80 depends on this shape, so record any change here.

```haskell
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

data ExplainNode = ExplainNode
  { step :: !ExplainStep,
    outcome :: !StepOutcome,
    children :: ![ExplainNode],
    omittedChildren :: !Int
  }

data ExplainStep
  = StepRelation !ObjectRef !RelationName
  | StepStoredTuples
  | StepTuple !Tuple
  | StepArrow !RelationName !RelationName
  | StepUnion
  | StepIntersection
  | -- | Children are the base, then the subtracted side.
    StepExclusion
  | StepCaveat !CaveatName
  | StepCycle !ObjectRef !RelationName

data StepOutcome = Decided !CheckDecision | NotExplored !NotExploredReason

data NotExploredReason = DepthLimit | NodeLimit | RowLimit | BranchFailed !Text

data CheckProfile = CheckProfile
  { consistencyNanos :: !Word64,
    evaluationNanos :: !Word64,
    storeReads :: !Int,
    rowsRead :: !Int,
    reads :: ![ReadProfile],
    readsOmitted :: !Int
  }

data ReadProfile = ReadProfile
  { operation :: !ReadOperation, -- probe, object relation, or reverse
    objectType :: !ObjectType,
    objectId :: !(Maybe Text),
    relation :: !RelationName,
    rows :: !Int,
    nanos :: !Word64
  }

explain ::
  (ConsistencyStore :> es, TupleStore :> es, Error EnError :> es, IOE :> es) =>
  EvaluationBudget -> ExplainLimits -> ReachabilityGraph -> Consistency ->
  CaveatContext -> Subject -> RelationName -> ObjectRef -> Eff es Explanation

renderExplanation :: Explanation -> Text
```

This plan has no prerequisite.

**Revision note (2026-12-26).** Protect ordinary check costs and test that explanation
limits bound store work as well as output.
