# Queries and Writes

This guide covers the runtime operations exposed by `en-core`: write tuples,
delete tuples, check access, list reachable objects, and expand access paths.

## Tuples

A tuple says a subject has a relation on an object:

```haskell
Tuple
    { object = ObjectRef (ObjectType "space") "planning"
    , relation = RelationName "owner"
    , subject = SubjectId (ObjectRef (ObjectType "user") "alice")
    , caveat = Nothing
    }
```

The subject can be:

- `SubjectId object`: a concrete subject such as `user:alice`.
- `SubjectSet object relation`: a userset such as `org:acme#member`.

Writes and deletes go through `TupleStore`:

```haskell
writeToken <- tupleStore.writeTuples [tuple]
deleteToken <- tupleStore.deleteTuples [tuple]
```

Each write returns a `ConsistencyToken`.

### Write semantics

A grant is identified by its object, relation, and subject. The caveat is an
attribute of that grant, not part of what identifies it, so there is at most one
live grant per (object, relation, subject).

Writing a tuple therefore *replaces* whatever grant that identity currently
holds:

- If no grant exists, the write creates one.
- If a grant exists with a different caveat name or payload, the write replaces
  it atomically. Reads at the write's token see only the new grant; reads at
  earlier tokens still see the old one.
- If the existing grant is identical, the write is a no-op.

This means changing a caveat's payload (say, extending an expiry) and tightening
an unconditional grant by adding a caveat both do what they look like they do —
you do not need to delete the old grant first, and you cannot end up with an
unconditional grant silently outliving the caveated one meant to replace it.

Deletes work on the same identity and ignore the `caveat` field of the tuple you
pass, so you never need to know a grant's current caveat in order to revoke it.

### Writes must fit the schema

A tuple the schema cannot interpret is a grant that never takes effect: no check,
lookup or expand can reach it. So a write is refused, whole and before anything is
stored, when any tuple it would write

- names an object type the schema does not define, or a relation that type does
  not have;
- names a subject whose type is undefined, or a userset (`group:eng#member`)
  whose relation is undefined;
- names a subject the relation does not accept — including a wildcard where none
  is allowed, and any subject at all on a permission, which is computed and cannot
  be assigned;
- carries a caveat the schema does not define, or a payload key that is not a
  declared parameter or whose value has the wrong type.

Over HTTP the answer is `400` with code `schema_violation`, naming the first
offending tuple:

```json
{"code": "schema_violation", "status": 400, "retryable": false,
 "detail": "cannot write space:s1#viewr@user:ann — relation space#viewr not in schema"}
```

The rule is exactly what `en-server check-schema` and a schema reload call an
*orphan*, so the only way an orphan can now exist is a schema change that strands
tuples already written. **Deletes are never refused for this reason**, nor is the
delete half of a mixed write: deleting an orphan is how you clean up after such a
change.

A write is checked against the schema the request is served under — in tenant mode,
the schema of the tenant whose key made the request — and the same snapshot is used
to evaluate it, so a reload cannot validate it under one schema and serve it under
another.

In `en-core`, `En.SchemaCheck.validateTupleWrites` is the check itself and
`applyValidatedTupleWrites` is `applyTupleWrites` behind it. `applyTupleWrites`,
`writeTuples` and `deleteTuples` remain unchecked, for code that owns its data.

**Behavior change.** Before this rule, such writes answered `200` and stored a grant
that silently never applied. A client that relied on that was already writing
grants with no effect; the fix is in the tuple, not in en.

### Preconditions and atomic mixed writes

`writeTuples` and `deleteTuples` are shorthands for the one real write operation,
`applyTupleWrites`, which takes preconditions, deletes, and writes together:

```haskell
token <-
    applyTupleWrites
        TupleWriteRequest
            { preconditions = [TupleMustExist (exactTupleFilter aliceIsMember)]
            , deletes = [oldGrant]
            , writes = [newGrant]
            }
```

Everything happens in one transaction, under one token. Preconditions are checked
first, then deletes are applied, then writes — so replacing a grant is a single
request with no intermediate state for anyone to observe.

A precondition is a fact the write transaction re-verifies before applying
anything. `TupleMustExist` and `TupleMustNotExist` take a `TupleFilter`, whose
`objectType` is required and whose other fields narrow the match. If any
precondition does not hold, the write is refused with `WritePreconditionFailed`,
nothing is written, and no token is minted.

This is what stops two administrators from racing. Suppose you read that alice is
a member, and on that basis grant her something. Between your read and your write,
another administrator revokes her membership. Without a precondition both writes
succeed and the system lands in a state neither of you intended. Guard the write
with `TupleMustExist (exactTupleFilter aliceIsMember)` and exactly one of you
wins; the loser gets `WritePreconditionFailed`.

A precondition failure is an arbitration loss, not an outage. Retrying the same
request without re-reading the state it was guarded on will fail identically —
re-read, re-decide, then re-issue.

`exactTupleFilter` builds the filter matching one tuple's identity and nothing
else. When writing a filter by hand, note that `subjectRelation` is three-valued:
`AnySubjectRelation` matches concrete subjects and usersets alike,
`NoSubjectRelation` matches only a subject carrying no relation, and
`ExactSubjectRelation` matches one userset relation. `space:x#member@user:alice`
and `space:x#member@user:alice#admin` are different grants that can both be live,
so "any" is rarely what you want when naming a specific grant.

## Consistency modes

Every read takes a `Consistency`:

| Mode | Use when |
| --- | --- |
| `MinimizeLatency` | The default for most reads; uses an optimized cached revision and may be stale. |
| `AtLeastAsFresh token` | You need read-your-writes after a tuple write. |
| `AtExactSnapshot token` | You need to repeat a read at exactly the token's snapshot. |
| `FullyConsistent` | You need the freshest head revision and accept lower cacheability. |

For most request paths, prefer `MinimizeLatency` or `AtLeastAsFresh`. Reserve
`FullyConsistent` for cases that truly need head-of-database freshness.

## Check

`check` answers whether one subject has one permission on one object.

```haskell
check ::
    Monad m =>
    ConsistencyStore m ->
    TupleStore m ->
    ReachabilityGraph ->
    Consistency ->
    CaveatContext ->
    Subject ->
    RelationName ->
    ObjectRef ->
    m (Either EnError CheckDecision)
```

Results:

- `Allowed`: permit the operation.
- `Denied`: reject the operation.
- `Conditional obligations`: a path exists, but caveat context is missing.

At HTTP or handler boundaries, fail closed unless the caller can complete the
context and retry.

### Explaining a check

An embedding application can call `En.Explain.explain` with the same subject,
permission, object, consistency and context as a check. Pass its evaluation
budget and `defaultExplainLimits`. The result includes the decision, its snapshot
token, the rule tree, and a profile of the ordinary engine's store reads, rows
and time. Use `En.Explain.renderExplanation` for readable text.

The profile bypasses the decision cache and includes any tuple-read cache the
host installed. A separate pass builds the tree at the same snapshot. When a
limit cuts the tree short, use the returned decision field as the authorization
answer.

`POST /v1/explain-check` accepts the same JSON body as `POST /v1/check` and
works with a read-only key. It returns the decision, snapshot token, schema hash,
diagnostic tree and profile. Nodes that could not be explored include their
reason. When a parent has omitted children, its count includes one omission
for each unread page continuation. The profile retains the first 200 reads and
counts any further reads in its totals.

## Lookup

`lookup` lists objects of one object type that a subject can reach with a
permission. It is the read-filter primitive for list endpoints.

```haskell
Lookup.lookup
    consistencyStore
    tupleStore
    graph
    MinimizeLatency
    LookupRequest
        { subject = SubjectId user
        , permission = RelationName "view"
        , objectType = ObjectType "space"
        , context = requestContext
        , limit = LookupLimit 100
        , cursor = Nothing
        }
```

The result is a `LookupPage`:

```haskell
data LookupPage = LookupPage
    { objects :: [LookupObject]
    , state :: LookupState
    }
```

Each `LookupObject` carries the object and its `CheckDecision`. For ordinary
access filtering, keep `Allowed` results and treat `Conditional` as unresolved
until context is complete.

Lookup agrees with check: an object is in the result exactly when a check of it
is `Allowed` or `Conditional`, with the same decision. That includes recursive
schemas: nested groups (`group.member` accepting `group#member`), groups and
teams nested in each other, and arrows that recurse (`parent->view`), to any
depth the evaluation budget allows. A recursion deeper than the budget is an
error (`ResolutionLimitExceeded`, HTTP 422 `resolution_limit_exceeded`), never
a shorter list. Recursion has two costs. A permission that is itself recursive
through an intersection or exclusion confirms every candidate on every page, so
it pages more slowly than other lookups. And for an object on a cycle of
caveated memberships, a `Conditional` result can name more obligations than
check does, because lookup also follows paths that return to the same object.
Lookup never grants more than check; it can only ask for more context.

Use cursors until `LookupExhausted`:

- `LookupExhausted`: no more results.
- `LookupHasMore cursor`: request the next page with that cursor.
- `LookupTruncated cursor`: the engine hit a cap; use the visible page and
  continue only if your workflow can tolerate truncation.

The current implementation uses deterministic cursor text internally. Treat
cursor encodings as opaque.

## Expand

`expand` answers "who can reach this object permission?" as a bounded tree. Use
it for review, audit, and debugging UIs, not for hot-path authorization.

```haskell
Expand.expand
    consistencyStore
    tupleStore
    graph
    MinimizeLatency
    ExpandRequest
        { object = ObjectRef (ObjectType "space") "planning"
        , permission = RelationName "view"
        , context = requestContext
        , limit = ExpandLimit 100
        , cursor = Nothing
        }
```

The result tree has these node shapes:

- `ExpandSubject subject row`: a concrete subject.
- `ExpandUserset object relation children`: a userset edge and its expansion.
- `ExpandCaveated caveat children`: a caveated portion of the tree.

Like `lookup`, `expand` is paginated and bounded.

## Store interface

Custom stores implement `TupleStore`:

```haskell
data TupleStore m = TupleStore
    { readObjectRelation :: Revision -> ObjectRef -> RelationName -> Int -> Maybe StoreCursor -> m TuplePage
    , readStartingWithUser :: Revision -> UsersetQuery -> m TuplePage
    , writeTuples :: [Tuple] -> m ConsistencyToken
    , deleteTuples :: [Tuple] -> m ConsistencyToken
    , headRevision :: m Revision
    , optimizedRevision :: m Revision
    }
```

`readStartingWithUser` is the important reverse primitive. It returns objects of
`queryType` on `queryRelation` whose subject is one of `querySubjects`; both
`check` and `lookup` rely on it.

Read methods must respect the supplied `Revision`. Write methods must return a
token that can later be resolved by the paired `ConsistencyStore`.
