# Production Deployment and Performance

This guide describes how to run `en` in production and how to keep
authorization checks from becoming a runtime fan-out across every
microservice.

The short version:

- Put authorization checks at enforcement points, not at every internal hop.
- Embed `en-core` in Haskell services when that keeps the path simpler.
- Run a dedicated service only when you need a shared HTTP boundary.
- Use `lookup` to build small read filters for list endpoints.
- Keep high-volume domain facts in the owning service database.
- Use consistency tokens precisely; do not make every read fully consistent.

`en` follows the same broad deployment lessons as SpiceDB and OpenFGA, but is
sized as a Haskell toolkit for one organization on PostgreSQL rather than a
globally distributed authorization product.

## Deployment Shapes

`en` has two production shapes, and the dedicated service can be shared by several tenants.

### Embedded Library

Use embedded mode when the protected service is Haskell and can depend on the
same schema and tuple store libraries as the rest of the application:

```haskell
graph <- either (fail . show) pure (compile schema)

let config =
        ConsistencyConfig
            { datastoreId = DatastoreId "primary-en"
            , schemaHash = Schema.schemaHash schema
            }
    tupleStore = postgresTupleStoreIO connection config
    consistencyStore =
        postgresConsistencyStore
            config
            getCurrentTime
            tupleStore.optimizedRevision
            tupleStore.headRevision
```

The embedded path avoids an HTTP hop and lets the host service own request
timeouts, connection pools, metrics, and failure behavior. It is usually the
right choice for Haskell services that already run near the application
database.

Use embedded mode when:

- The caller is Haskell.
- The service owns the protected resource or is a primary enforcement point.
- You want one process-level request budget rather than a service-to-service
  authorization call.
- You can deploy schema changes with the application code.

### Dedicated Service

Use a dedicated service when non-Haskell callers need the same authorization
model or when you want a single network boundary for authorization decisions.

`en-server` can load a domain-specific schema from a text file at startup. Write
the schema in the same language accepted by the `[schema| ... |]` quasi-quoter,
set `EN_SCHEMA_PATH=/path/to/schema.en`, and start the prebuilt server. The
server reads, parses, validates, hashes, and compiles that schema before it
connects to PostgreSQL or binds the HTTP port. If the file is missing,
malformed, or invalid, startup fails closed rather than serving the built-in
demo model.

```shell
EN_DATABASE_URL='postgresql://user@localhost:5432/en' \
EN_SCHEMA_PATH=/etc/en/schema.en \
EN_PORT=8080 \
  en-server
```

When `EN_SCHEMA_PATH` is unset, `en-server` logs a warning and serves the small
demo schema. That fallback is useful for local smoke tests, not production.
Haskell applications may still choose the embedded-library path when compiling
the schema into the host application is simpler than operating a shared HTTP
service.

Treat the dedicated service as a read-path dependency. It should be deployed
like a database-adjacent infrastructure service: low network latency to
PostgreSQL, bounded request concurrency, explicit health checks, and alerting
on latency and error rate.

### Shared Service with Tenants

One `en-server` can serve several applications that each need their own model: start it
with `EN_TENANTS`, and give each tenant its own schema file, PostgreSQL database and API
keys. A caller's key selects its tenant, so clients are unchanged. Tenants are isolated in
data, tokens, caches, rate limits, schema reloads and storage faults, but share the
process's CPU and memory: a busy tenant slows its neighbours. Use it where several
applications want authorization without one `en-server` each and none needs performance
isolation; give a performance-sensitive workload its own `en-server`. A server serving one
tenant pays nothing for the feature. See "Serving several tenants" in
[Service and Operations](service-and-operations.md).

## Enforcement Boundaries

Do not make every microservice call `en` for every internal request. That
creates latency fan-out and couples unrelated service-to-service calls to the
authorization graph.

Prefer this rule:

- The user-facing API, backend-for-frontend, or resource-owning service enforces
  user-to-object authorization.
- Downstream services trust the narrowed request plus service identity when they
  are performing work on behalf of the already-authorized service.
- A downstream service calls `en` only when it independently owns a protected
  resource or applies a different authorization decision.

For example, a document service should check whether `user:alice` can view
`document:roadmap`. A thumbnail service called by the document service should
not repeat that same object check unless thumbnails are independently exposed
as protected objects.

This keeps authorization centralized in meaning, but not sprayed across every
runtime hop.

### Carrying a decision downstream with Biscuit

When a gateway has already made an `en` decision and needs to forward the request
through several services, the optional `en-biscuit` package can turn that
`Allowed` decision into a short-lived, signed Biscuit token that downstream
services verify locally — avoiding a repeat `en` call for the same
subject/object/scope. Biscuit does not authenticate the caller (Shomei does) and
is not a permission store; it carries a bounded proof of one decision. See
[Biscuit decision tokens](biscuit-decision-tokens.md) for the full flow, the
minting/verification API, and the rules for when a downstream must still call
`en`.

## Tuple Ownership

The service that owns a domain event should usually own the write that changes
authorization relationships.

Examples:

- An organization service writes `organization:acme#member@user:alice`.
- A project service writes `project:alpha#owner@user:bob`.
- A sharing workflow writes `document:roadmap#viewer@group:finance#member`.
- A delegation workflow writes caveated grants such as time-bounded access.

Write tuple changes transactionally with the domain change when possible. If
that is not possible, make tuple writes idempotent and build a reconciliation
job that can repair missing or stale tuples from the source of truth.

Schemas should fail closed. If a tuple write is missed, the result should be
less access, not accidental access.

## PostgreSQL

Production deployments should use `en-postgres` and run the migrations from
`en-migrations` before serving traffic.

Keep these values stable:

- `datastoreId`: identifies the backing authorization datastore. Changing it
  invalidates existing consistency tokens.
- `schemaHash`: derived from the active schema. Changing the schema changes the
  hash, and old tokens from another schema hash are rejected.

The PostgreSQL store uses `pg_snapshot` revisions and xid-based soft deletion.
Reads at a resolved revision must be served by the tuple store paired with the
same consistency store that produced or decoded the token.

Operationally:

- Put `en` close to PostgreSQL in network terms.
- Size the Postgres connection pool explicitly.
- Separate read-heavy `en` traffic from unrelated application contention when
  possible.
- Monitor slow queries and tuple table growth.
- Keep tuple cardinality bounded by modeling only relationship facts, not every
  high-volume domain object fact.

## Grant-generation overhead

A PostgreSQL single check attaches `grantGeneration` at its exact `checkedAt`
snapshot. This adds two database sessions after the decision: one generation
lookup and one retention-horizon validation. The decoder performs no database
read. Decision-cache hits still pay these two sessions. The final validation is
required: if maintenance advances retention during the read, the response fails
with retryable HTTP 503. Initial invalid client tokens retain HTTP 400.

Generation visibility follows successful owner commit order. The lookup tries
at most the newest 33 rows, then bisects the interval of retained generation
numbers using a successor seek at each midpoint. Gaps from pruning are supported.
For numeric span `S`, at most `ceiling(log2(S)) + 1` steps are needed, capped at 64
for nonnegative `Int64` keys. There is one seek per step, plus two endpoint seeks
and the fixed fast path. This bounds search steps, not B-tree buffer visits.
All steps share one SQL statement snapshot. PostgreSQL may choose scans for tiny
tables; keep statistics current with normal vacuum/analyze and use the spike's
EXPLAIN gate to verify index plans on larger histories.

Each committed owner transaction stores a generation row with a bigint counter,
an xid8, a primary-key index and a unique XID index. The reference million-row
fixture occupied 89,292,800 bytes: 44,318,720 table bytes and 44,974,080 index bytes,
about 89 bytes per generation before dead-row growth. PostgreSQL page allocation,
index fill and vacuum history affect actual storage. Retention maintenance keeps
the greatest generation below the horizon and all rows at or above it. It deletes
older rows in `SKIP LOCKED` batches (default 1,000), preserving locked victims for
a later pass. The row limit bounds mutations and locks; it does not bound scanned
buffers or elapsed time. Vacuum still matters after deletion.

The deferred generation trigger locks a singleton counter through commit.
Concurrent owner grant commits therefore serialize at this point, even when
transaction IDs were allocated in the opposite order. Rollbacks produce no
counter increment or history row. This serialization is part of the safety
contract. Database activity outside the owner anchor path does not advance the
counter.

Run the isolated spike on the hardware class you intend to deploy:

```bash
nix develop -c cabal run en-grant-generation-spike -- --smoke
nix develop -c cabal run en-grant-generation-spike -- --json /tmp/en-generation.json
```

The full matrix measures 1k/10k/100k/500k/1m histories, fresh/distance-32/midpoint/
floor reads, sparse numeric spans, widths 1/8/32, storage and pruning. It uses
real migrations in a disposable database and accepts no external database URL.
Synthetic fixtures characterize visibility lookup; real transactions separately
prove commit ordering and rollback. Trigger-disabled writes are a disposable
counterfactual, never a supported En configuration. Smoke uses at most 10,000
rows, ten read samples and one measured round of ten transactions per writer.
It cannot satisfy the full performance gate.

To compare a change on the same host, capture the old executable's full result
with `--baseline --json /tmp/en-generation-before.json`, then run the candidate
with `--compare /tmp/en-generation-before.json --json /tmp/en-generation-after.json`.
Baseline mode reports final limit failures while retaining every correctness
assertion. Comparison requires matching environment, database settings, workload
policy and scenario keys; it rejects incomplete artifacts and p95 regressions
above 25%. Complete JSON artifacts include raw samples and full EXPLAIN trees,
even when a performance gate fails.

The final reference run at one million rows measured read p95 of 0.042 ms
(fresh), 0.060 ms (distance 32), and 0.117 ms (midpoint and floor), versus
68.648/136.501 ms for the original midpoint/floor scan. Historical cases used
20 iterations and 23 total index seeks; the sparse 63-bit span used 63 iterations
and 66 seeks. Dense span doubling added one iteration.

| Retained rows | Writers | Trigger-enabled commits/s | Commit p95 ms | Disabled counterfactual commits/s | Disabled commit p95 ms |
| --- | --- | --- | --- | --- | --- |
| 1,000 | 1 | 10,749 | 0.049 | 15,959 | 0.014 |
| 1,000 | 8 | 21,868 | 0.327 | 25,168 | 0.203 |
| 1,000 | 32 | 21,705 | 1.530 | 26,427 | 0.241 |
| 1,000,000 | 1 | 7,588 | 0.069 | 10,042 | 0.052 |
| 1,000,000 | 8 | 19,157 | 0.342 | 23,949 | 0.193 |
| 1,000,000 | 32 | 18,492 | 3.324 | 23,682 | 0.470 |

Pruning 10k/100k/1m rows used 11/101/1,001 statements, including the final empty
batch, with p95 2.868/2.135/13.034 ms. At one million rows the first batch took
2.072 ms and the final empty batch 11.488 ms. The corresponding first/midpoint/
empty EXPLAIN buffer curve remains in the complete JSON; a batch limit is not a
buffer or wall-time promise.

Repeated same-host comparisons also flagged unchanged write workloads, and
fresh-read deltas are measured in microseconds. On 2026-10-14 the user accepted
the measured head/distance-32 increase from 0.032/0.032 ms to 0.042/0.060 ms
in exchange for bounded historical lookup and the historical latency improvement.
ExecPlan 70 is complete using the passing correctness, session/search bounds and
absolute latency gates. The strict 25% comparison and its failures remain
diagnostics; this acceptance neither re-records the baseline nor waives future
regressions. Investigate host load and fixed SQL overhead when interpreting new
relative failures; do not assume every failure is timing noise.

The reference host on 2026-10-13 was an Apple M1 Max running Darwin 25.6.0,
PostgreSQL 18.6 and GHC 9.12.4 (-O1). The disposable cluster used 12 MiB shared
buffers, 4 MiB work_mem, random_page_cost 1 and JIT enabled, with fsync,
full_page_writes and synchronous_commit disabled. These settings and local
socket timings are reproducibility evidence, not universal latency or durable
production throughput promises. Use production durability and network costs
when setting deployment capacity. The full spike enforces fresh/distance-32 p95
below 5 ms and midpoint/floor p95 below 25 ms at one million rows, in addition to
the search-work bounds.

## Consistency Modes

Every read takes a `Consistency` value. Choose it per request.

| Mode | Production use |
| --- | --- |
| `MinimizeLatency` | Default for ordinary request traffic that can tolerate a recent optimized revision. |
| `AtLeastAsFresh token` | Use after writes when the user must see the effect of their own change. |
| `AtExactSnapshot token` | Use for short pagination windows or repeatable reads at one snapshot. |
| `FullyConsistent` | Use sparingly for operations that truly require the current head revision. |

Prefer `MinimizeLatency` and `AtLeastAsFresh` on normal request paths. They are
the modes that make caching and revision sharing effective.

Avoid making `FullyConsistent` the default. It pushes every request to the head
revision and reduces the chance that repeated checks can share work.

After writes, return or carry the consistency token through the user workflow:

```haskell
token <- tupleStore.writeTuples tuples

decision <-
    check
        consistencyStore
        tupleStore
        graph
        (AtLeastAsFresh token)
        context
        subject
        permission
        object
```

### The GC window bounds token lifetime — keep it much longer than any request

A consistency token is valid only while the history it names still exists. en
enforces this by comparing the token against the garbage-collection horizon:
the oldest transaction id whose soft-deleted rows the reaper has not yet
physically removed. A token older than the horizon is rejected with
`invalid_consistency_token`.

That check happens **once, before the read**. The reaper runs concurrently, so
between the moment a token is validated and the moment the read executes, rows
the token was entitled to see can be physically deleted. The read then returns an
answer that is quietly incomplete — a grant the token should have seen is simply
absent — rather than reporting `invalid_consistency_token`. Nothing detects this
after the fact.

en is correct in the presence of that race only because the window is enormous
compared to the gap it opens. `EN_GC_WINDOW` (default `24 hours`) must exceed the
longest possible request by orders of magnitude:

- Never set the window below a few minutes. A window measured in seconds makes the
  race reachable under ordinary load.
- When paginating with `AtExactSnapshot` across user think-time, the window must
  cover the **entire pagination session**, not one page fetch. A user who leaves a
  results page open over lunch and then clicks "next" is resuming a read at a token
  minted an hour ago.
- Shrinking the window to make maintenance more aggressive shortens token validity
  by exactly the same amount. The two are the same knob; see
  [Service and Operations](service-and-operations.md).

The failure mode if the invariant is violated is a silently incomplete read, not
an error. Treat the window as a correctness parameter, not a storage-tuning one.

## List Endpoints

List endpoints are where ReBAC systems most often become slow. Avoid one
`check` per row.

Use `lookup` when the reachable object set is small enough to become a database
predicate:

1. Call `lookup` for the subject, permission, and object type.
2. Keep objects whose decision is `Allowed`.
3. Apply those object ids, spaces, folders, or labels as a filter in the owning
   service database.
4. Page and sort in the owning service database.

For example, if activities are stored in a service table and visibility is
derived from spaces:

```sql
SELECT *
FROM activity
WHERE space_id = ANY(:reachable_spaces)
ORDER BY occurred_at DESC
LIMIT 50
```

Do not write every activity row into `en` just so `lookup` can enumerate
activities. Store the activity's high-volume facts in the activity service and
use `en` to answer the small graph question: which spaces, folders, projects,
or visibility labels can the subject reach?

Use `check` for object detail endpoints and mutations:

- `GET /documents/:id`: check `view` on that document.
- `PATCH /documents/:id`: check `edit` on that document.
- `POST /projects/:id/archive`: check `archive` on that project.

Use `lookup` for broad reads:

- `GET /documents`: lookup reachable folders or documents, then query the
  document database.
- `GET /activity`: lookup reachable spaces or visibility labels, then query the
  activity database.
- `GET /inbox`: lookup reachable workspaces or queues, then query the inbox
  database.

## High-Cardinality Data

`en` should store low-cardinality, slow-changing relationship facts:

- Memberships.
- Ownership.
- Sharing grants.
- Delegations.
- Parent-child containment.
- Organization, team, project, folder, or space links.

Do not put high-cardinality, high-churn facts into `en`:

- Activity rows.
- Search documents.
- Event stream entries.
- Per-view read marks.
- Rapidly changing status fields.
- Facts that change on every ingest or background job.

Those facts belong in the owning service with normal indexes. `en` should
produce a small authorization filter that the owning service applies to those
indexes.

## Batching

When a UI or API already has a bounded page of candidate objects, batch checks
are preferable to many single checks.

`en` exposes single `check`, `lookup`, and `batch-check` operations. If a
workload needs repeated checks for tables, dashboards, or mixed object pages,
prefer `batch-check` over many independent service calls.

A production `checkMany` should:

- Resolve consistency once for the whole batch.
- Deduplicate identical `(subject, permission, object, context)` checks.
- Reuse the compiled graph.
- Run bounded concurrency.
- Return one decision per input item.
- Report aggregate datastore query counts and latency.

This mirrors the shape used by OpenFGA's BatchCheck implementation: deduplicate
by cache key, execute with a maximum concurrency, then map duplicate inputs back
to their original correlation ids.

## Caching

`en` ships bounded in-process caches for three layers:

- Optimized revision cache: shares the `MinimizeLatency` revision for a bounded
  time window.
- Tuple-read cache: caches object-relation and reverse-userset read pages at a
  resolved revision.
- Decision/subproblem cache: caches repeated `check` work and `lookup`
  confirmation checks at a resolved revision.

The standalone `en-server` enables these caches with environment variables.
Missing values and `0` disable the cache.

| Variable | Meaning |
| --- | --- |
| `EN_OPTIMIZED_REVISION_CACHE_TTL_MS` | Positive TTL in milliseconds for sharing optimized revisions. |
| `EN_TUPLE_READ_CACHE_MAX_ENTRIES` | Maximum tuple-read cache entries. |
| `EN_DECISION_CACHE_MAX_ENTRIES` | Maximum decision/subproblem cache entries for `/v1/check` and `/v1/lookup` confirmations. |

Malformed cache values fail startup. At startup, `en-server` logs whether each
cache is disabled or enabled and its configured size/window.

Decision cache keys include:

- Datastore id.
- Schema hash.
- Resolved revision.
- Subject.
- Permission or relation.
- Object.
- Caveat context that affects the answer.

Tuple-read cache keys include the resolved revision and the read shape. Cache
entries must not outlive the revision or schema assumptions that made them
correct. A decision computed at one schema hash must not be reused under another
schema hash.

`FullyConsistent` still resolves the current head revision. `AtLeastAsFresh`
first resolves a revision that satisfies the supplied token; cache reuse only
happens after that resolution and only for the resolved revision. Cache settings
therefore affect latency and memory, not authorization semantics.

The caches are per process and per service instance. There is no distributed
invalidation, distributed cache, Watch API, or materialized authorization index
in this repository yet. Load balancing affects hit rate; a small, stable pool
of larger instances can have better cache behavior than a large pool of tiny
instances.

The `/v1/batch-check` endpoint uses `checkMany`, which resolves consistency once
and shares subproblem work within the request. It does not yet use the
cross-request decision cache directly. It still benefits from the optimized
revision and tuple-read caches when those are enabled.

In embedded mode, the host owns its caches and can pass live cache statistics
to `en-metrics`. The standalone server exposes those statistics at `/metrics`
alongside HTTP and engine latency histograms.

To find slow checks, estimate p99 engine latency in seconds for each
object type and permission. Use `0.50` or `0.95` for the median or p95.

```promql
histogram_quantile(0.99,
  sum by (le, object_type, permission)
    (rate(en_engine_duration_seconds_bucket{operation="check"}[5m])))
```

Include `tenant` in the grouping to keep separate series when scraping
several tenants together. With OpenTelemetry enabled, find check traces by
`en.object_type` and `en.permission`. Compare the duration and `en.rows` of the
child database spans to find the relation that dominates the request. Use
`en-server explain` or `POST /v1/explain-check` to see the matching rules and
measured evaluation cost for one decision. [Explaining a check](queries-and-writes.md#explaining-a-check)

## Materialized Authorization Indexes

Live `lookup` is for bounded enumeration. It is not the right tool when:

- A subject can access thousands or millions of objects of a type.
- The user needs arbitrary search and sort across a huge result set.
- The accessible set must be intersected with high-volume domain filters.
- Paginating through all accessible ids before querying the domain database
  would be slower than the user's request budget.

For those workloads, maintain a local authorization projection in the owning
service:

1. Consume relationship changes or rebuild from the domain source of truth.
2. Flatten the relationships needed for the service's search path.
3. Query the local projection together with the domain table.
4. Run final `check` calls on returned candidates when the projection is
   asynchronous or lossy.

This is a future extension point for `en`; the current repository does not yet
provide a Watch API or materialized reverse index. Until it does, build
projections from the owning service's domain events or reconciliation jobs.

## Schema Design for Performance

Schema shape has direct runtime cost.

Prefer:

- Shallow containment graphs.
- `Union` for additive access.
- `ComputedUserset` for aliases on the same object.
- `TupleToUserset` for parent, group, folder, project, and organization links.
- Container-level permissions that produce small lookup results.

Use carefully:

- `Intersection`.
- `Exclusion`.
- Deep recursive relations.
- Wildcards.
- Caveats on very hot paths.

`check` can usually handle complex rewrites for one object. `lookup` is more
sensitive because it must enumerate candidates. Intersections and exclusions
often require candidate confirmation, buffering, or additional checks. Model
frequent list filters around relations that reverse cleanly.

Validate schemas in CI and at application startup. Treat schema changes like
database migrations: review them, test them with representative tuples, and
measure their effect on `check` and `lookup` latency.

## Timeouts and Limits

Every production call path should have explicit budgets:

- Request deadline.
- Maximum lookup page size.
- Maximum expand size.
- Maximum recursion depth.
- Maximum tuple read page size.
- Maximum batch size for any future `checkMany`.
- Maximum caveat context size.

Fail closed on authorization uncertainty. If the engine returns `Denied`,
`Conditional` without sufficient context, times out, or reports an engine error
on a protected operation, do not allow the operation.

For list endpoints, decide how to handle truncation before launch. Common
choices are:

- Return the visible page and continue with an opaque cursor.
- Refuse workflows that require complete enumeration.
- Move the endpoint to a materialized projection.

## Observability

Track `en` as a read-path dependency.

Metrics to collect:

- `check` count, latency, and error rate.
- `lookup` count, latency, page size, and truncation rate.
- `expand` count and latency.
- Tuple write and delete count.
- Consistency mode usage.
- Postgres query count and latency.
- Cache hit rate, if caches are added.
- Conditional decision count.
- Denied decision count.
- Timeout count.

Useful labels:

- Object type.
- Permission or relation.
- Consistency mode.
- Embedded vs service caller.
- Schema hash.
- Outcome: allowed, denied, conditional, error.

Avoid labels with raw object ids or user ids; they are high-cardinality and may
be sensitive.

Logs should include request ids, consistency mode, schema hash, operation name,
and structured engine errors. Do not log full caveat contexts unless they are
known to be safe.

## Availability and Failure Behavior

Authorization failures should be boring and predictable.

For protected writes and object reads:

- Fail closed if `en` is unavailable.
- Use short request deadlines.
- Surface a retryable service error rather than silently allowing access.

For list endpoints:

- Prefer returning an error over returning unfiltered data.
- If a cached or materialized projection is used, document its staleness window.
- Make empty-list semantics explicit. An authorization failure should not be
  indistinguishable from "the user has no resources" unless that is an
  intentional product decision.

For administrative break-glass flows:

- Keep them outside ordinary `en` checks or model them explicitly.
- Audit every use.
- Keep the path small and manually controlled.

## Security

`en` is authorization, not authentication. Compose it after identity has already
been established by `shomei` or another authentication layer.

Production service deployments should:

- Authenticate callers.
- Authorize which services may write tuples.
- Restrict tuple writes to the domain owner or a controlled orchestration path.
- Use TLS for service traffic.
- Avoid exposing raw `en` write APIs to browsers.
- Treat consistency tokens and cursors as opaque.
- Validate caveat context supplied by clients.

Do not put broad object-level permissions into long-lived JWTs as the main
authorization mechanism. JWT claims are useful for coarse authentication and
service identity; object-level ReBAC changes should be checked against the
relationship graph or a documented short-lived projection.

## Deployment Checklist

Before serving production traffic:

- [ ] Production schema is loaded from `EN_SCHEMA_PATH` or embedded in the host
      service, then compiled and validated at startup.
- [ ] `en-migrations` have run against the target PostgreSQL database.
- [ ] `datastoreId` is stable and environment-specific.
- [ ] Schema rollout plan handles `schemaHash` changes and old tokens.
- [ ] Every protected endpoint has an enforcement owner.
- [ ] List endpoints use `lookup`, database filters, batching, or projections;
      they do not perform unbounded N+1 checks.
- [ ] High-cardinality domain facts remain in the owning service database.
- [ ] Request deadlines and lookup limits are configured.
- [ ] Metrics and logs distinguish `Allowed`, `Denied`, `Conditional`, timeout,
      and engine error outcomes.
- [ ] Protected operations fail closed.
- [ ] Tuple writers are authenticated and authorized.
- [ ] Load tests cover representative schemas and relationship cardinalities.

## Reference Patterns

The local SpiceDB and OpenFGA checkouts are useful reference points:

- SpiceDB uses per-request consistency, ZedTokens, dispatch caches, schema
  caches, lookup-resource chunk caches, and explicit request limits.
- OpenFGA documents check query caches, iterator caches, ListObjects iterator
  caches, a cache controller, and immutable authorization model/type-system
  caches.
- OpenFGA's BatchCheck implementation deduplicates checks and runs bounded
  concurrency.
- OpenFGA's ListObjects server path wires deadlines, maximum results,
  concurrency, throttling, cache settings, and pipeline settings as first-class
  operational knobs.

`en` should borrow these operational patterns where they fit, while staying
honest about its current scope: typed Haskell schemas, PostgreSQL, bounded live
lookup, and no built-in materialized authorization index yet.
