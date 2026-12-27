# Service and Operations

`en` can be embedded as Haskell libraries or run as a standalone Servant
service. The embedded path gives the host application direct control over the
schema and stores; the service path exposes the same operations over HTTP.

For production deployment topology, enforcement boundaries, caching, batching,
and list-endpoint performance guidance, see
[Production deployment and performance](production-deployment-and-performance.md).

## PostgreSQL store

Use `en-postgres` when storing real tuples:

```haskell
import Data.Time (getCurrentTime)
import En.Postgres.Revision
import En.Postgres.TupleStore
import En.Reachability (compile)
import En.Revision (DatastoreId (..))
import En.Schema qualified as Schema

graph <- either (fail . show) pure (compile schema)

let config =
        ConsistencyConfig
            { datastoreId = DatastoreId "my-en-datastore"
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

The PostgreSQL implementation stores revisions as `pg_snapshot` values and
tokens encode the datastore id, schema hash, revision, and optional expiry.

Before writing tuples, run the migrations from `en-migrations`. The demo server
prints the migrations directory on startup if the database is missing the
required schema.

## Standalone server

`en-server` starts an HTTP service. Set `EN_SCHEMA_PATH` to load your
application schema from a text file at startup:

```shell
EN_DATABASE_URL='postgresql://user@localhost:5432/en' \
EN_SCHEMA_PATH=/etc/en/schema.en \
EN_PORT=8080 \
  en-server
```

Environment variables:

| Variable | Required | Meaning |
| --- | --- | --- |
| `EN_DATABASE_URL` | yes | PostgreSQL connection string passed to Hasql |
| `EN_SCHEMA_PATH` | no | Path to a text schema file. When set, the server loads, parses, validates, hashes, and compiles this schema at startup. When unset, the server warns and serves the built-in demo schema. |
| `EN_PORT` | no | HTTP port, default `8080`. Must be `1..65535` |
| `EN_TELEMETRY_ENABLED` | no | Initialize OpenTelemetry tracer and meter providers and instrument the HTTP stack, default `false`. Must be `true` or `false` |
| `EN_GC_WINDOW` | no | Consistency-token garbage-collection window, default `24 hours`. Must be a positive PostgreSQL interval, and must exceed the longest request or pagination session by orders of magnitude — see [The GC window bounds token lifetime](production-deployment-and-performance.md#the-gc-window-bounds-token-lifetime--keep-it-much-longer-than-any-request) |
| `EN_OPTIMIZED_REVISION_CACHE_TTL_MS` | no | Positive TTL in milliseconds for the optimized-revision cache; missing or `0` disables it |
| `EN_TUPLE_READ_CACHE_MAX_ENTRIES` | no | Positive maximum tuple-read cache entries; missing or `0` disables it |
| `EN_DECISION_CACHE_MAX_ENTRIES` | no | Positive maximum decision/subproblem cache entries; missing or `0` disables it |
| `EN_MAX_BATCH_SIZE` | no | Maximum pairs in one `batch-check`, default `1000`. Must be at least `1` |
| `EN_LOOKUP_DEADLINE_DEFAULT_MS` | no | Lookup time budget when the client omits `deadlineMillis`, default `3000` |
| `EN_LOOKUP_DEADLINE_MAX_MS` | no | Ceiling on a client-supplied `deadlineMillis`, default `30000`. Must be at least the default |
| `EN_MAX_DEPTH` | no | Recursion depth bound for check, lookup, and expand, default `25`. Exceeding it answers `422 resolution_limit_exceeded`. Must be at least `1` |
| `EN_PAGE_LIMIT` | no | Rows the engine reads from storage per batch, default `1000`. A batch size, not a ceiling — the engines drain to exhaustion, so this trades store round trips against peak memory and cannot change an answer. Must be at least `1` |
| `EN_RESULT_CAP` | no | Maximum objects a `lookup` page or nodes an `expand` tree may return, default `1000`. Must be at least `1` |
| `EN_POOL_SIZE` | no | Maximum pooled PostgreSQL connections, default `10`. Must be at least `1` |
| `EN_POOL_ACQUISITION_TIMEOUT_MS` | no | How long a request waits for a free connection before failing, default `10000` |
| `EN_POOL_IDLENESS_TIMEOUT_MS` | no | Close a connection unused for this long, default `600000` (10 minutes) |
| `EN_POOL_MAX_LIFETIME_MS` | no | Close a connection older than this regardless of use, default `3600000` (1 hour) |
| `EN_MAINTENANCE_INTERVAL_SECONDS` | no | Seconds between background maintenance passes, default `600`. `0` disables maintenance |
| `EN_MAINTENANCE_BATCH_SIZE` | no | Rows deleted per maintenance statement, default `1000`. Must be at least `1` |

Authentication, rate limiting, and TLS add seven more variables, documented under
[Authentication, rate limiting, and TLS](#authentication-rate-limiting-and-tls).
At least one API key is required for startup.

The `en-server import` and `en-server export` subcommands read a strict subset of this
table — `EN_DATABASE_URL`, `EN_SCHEMA_PATH`, `EN_GC_WINDOW`, and `EN_POOL_*` — and none
of the serving variables. See [Bulk import and export](#bulk-import-and-export).

### Configuration is validated at startup

Every variable is read and checked before the server binds its port, opens a connection,
or loads a schema. An invalid value prints one line naming the variable, the value it
was given, and the form expected, then exits `1`:

```text
$ EN_PORT=70000 en-server
en-server: Invalid EN_PORT=70000: expected an integer in 1..65535
$ echo $?
1
```

An empty value is a mistake, not a request for the default: `EN_PORT=` fails.

`EN_GC_WINDOW` is validated by PostgreSQL rather than by en, because PostgreSQL's
interval grammar is the authority and its only consumer. This one check therefore runs
after the database is reachable — still before the port is bound:

```text
en-server: Invalid EN_GC_WINDOW=24 hoursss: PostgreSQL rejected it: ...
  message: invalid input syntax for type interval: "24 hoursss"
Expected a positive PostgreSQL interval, e.g. '24 hours' or '7 days'.
```

A zero or negative window is also rejected: it would place every consistency token
behind the garbage-collection horizon the moment it was minted.

**Behavior change.** `EN_PORT` previously fell back to `8080` on any unparseable value,
so a typo silently served the wrong port. It now fails startup.

### Datastore identity

Every consistency token embeds a datastore id, and token validation rejects a token
whose id does not match the serving datastore. On first startup against a database,
`en-server` mints a random UUID and persists it in `en_datastore_metadata`; every later
startup reads the same id back and logs it:

```text
Datastore id: 76efe58d-24e3-4ee2-8242-99050e3c348a
```

The id lives with the data it identifies, so two deployments cannot share one. A token
minted against a different database is rejected before its snapshot is ever interpreted:

```json
{"code": "invalid_consistency_token", "message": "token datastore does not match this en datastore", "retryable": false}
```

There is deliberately **no environment override.** An `EN_DATASTORE_ID` variable would
reintroduce the collision the first time two deployments copied one systemd unit. The
only supported way to change identity is deleting the row, which is a deliberate,
audited act — see the runbook below.

Startup against a database missing the `en_datastore_metadata` migration fails with a
pointer to the migrations directory rather than serving under a fallback identity.

**Upgrading.** Before this change every deployment used the hardcoded id `en-server`.
The first startup after upgrading mints a real id, so **consistency tokens minted by the
previous build stop validating**, exactly as a schema change invalidates them. Clients
that hold tokens should retry; a retry re-reads at `minimizeLatency` or mints a fresh
token on the next write.

### Operational warning: backup, restore, and datastore identity

`xid8` is PostgreSQL's 64-bit transaction id — a 32-bit epoch plus the 32-bit `xid`
counter — so it never wraps within one cluster's lifetime. But the counter is
*per-cluster state*. Restoring a dump into a **new** cluster restarts it near zero.

en's consistency tokens embed `xid8`-based snapshots. After such a restore, an old
token's `xmax` compares against a young counter: it may validate when it should not,
silently answering from the wrong point in history. Nothing inside a single identity can
detect this.

Because identity is persisted *in* the dump, a restored database keeps its old id and
would honor those tokens. Therefore:

> **After restoring a dump into a fresh PostgreSQL cluster, run
> `DELETE FROM en_datastore_metadata;` before starting `en-server`.**

The next startup mints a new id, and every pre-restore token fails the datastore-id
check with a clear error instead of validating against a reset counter. The cost is
precisely that all outstanding tokens become invalid — the safe failure mode, and the
same one a schema change produces.

Point-in-time recovery *within the same cluster* does not reset the counter and needs no
rotation.

### Migrations

`en-migrations` owns en's schema as a [pg-migrate](https://hackage.haskell.org/package/pg-migrate)
component: ordered SQL under `en-migrations/migrations/`, listed in a `manifest` file and
embedded into the binary at compile time. The `en-migrate` executable applies it.

```shell
DATABASE_URL='postgresql://user@localhost:5432/en' en-migrate status   # what is applied, what is pending
DATABASE_URL='postgresql://user@localhost:5432/en' en-migrate up       # apply everything pending
DATABASE_URL='postgresql://user@localhost:5432/en' en-migrate verify   # exits 2 if the database disagrees with the plan
```

`up` is idempotent: it consults a ledger in the database's `pgmigrate` schema and applies
only what is pending, so a second run reports `already_applied` and changes nothing. Two
processes running it at once are safe — the second waits on a PostgreSQL advisory lock. In
development, `just run-migrations` wraps `en-migrate up` against `$PG_CONNECTION_STRING`.

Migrations are **append-only**. The ledger records a SHA-256 checksum over each applied
file's exact bytes, so editing a file that a database has already applied makes `verify`
fail with a checksum mismatch. The forward path is always a new migration — create one with
`just make-migration 0002-name "description"`, which writes the file and registers it in the
manifest in one step. A `.sql` file in `en-migrations/migrations/` that is missing from the
manifest fails the build rather than being silently skipped.

Run `en-migrate verify` before a deploy: it compares the declared plan against the ledger and
exits 2 on any disagreement. `en-server` neither applies nor verifies migrations at startup —
migrations belong to an explicit deployment or administrative job — but it does read
`en_datastore_metadata`, so a database missing the schema fails loudly rather than serving.

### Bulk import and export

The `en-server` binary carries two subcommands for moving the relationship graph into
and out of en. Both speak newline-delimited JSON: one relationship per line, in exactly
the shape the `POST /v1/relationships` request body uses for each element of its
`tuples` array.

```shell
# Write every live relationship to stdout, one JSON object per line.
EN_DATABASE_URL='postgresql://user@localhost:5432/en' \
  en-server export > graph.ndjson

# Read them back, in transactions of 5000 relationships.
EN_DATABASE_URL='postgresql://user@localhost:5432/en' \
  en-server import --file graph.ndjson [--batch-size 5000]
```

Both are CLI subcommands rather than HTTP endpoints deliberately: they run with the
database credentials the operator already holds, add nothing to the authenticated wire
surface, and compose with the shell. Neither reads `EN_PORT`, the API keys, the rate
limit, or the TLS variables — only `EN_DATABASE_URL`, `EN_SCHEMA_PATH`, `EN_GC_WINDOW`,
and the `EN_POOL_*` group. Nothing is exported to stdout but relationship data, so
`en-server export | gzip > graph.ndjson.gz` is safe; progress and the resolved revision
go to stderr.

**Export is a snapshot.** The head revision is resolved once, before the first page, and
every page is read at it. Writers may proceed throughout: none of their relationships
appear in the output, and the result is the graph as it stood when the export began
rather than a smear across the run. A revision only stays readable for `EN_GC_WINDOW`,
so an export must finish well inside it.

**Import is idempotent and atomic per batch.** Each batch of `--batch-size`
relationships is one ordinary write — one transaction, one consistency token — so a
reader presenting a batch's token sees that batch whole or not at all. Because writes
have touch semantics, re-writing a relationship that already exists is a no-op: a
crashed or interrupted import is resumed by re-running it from the start, and the
batches already applied cost a round trip and change nothing. There is no checkpoint
file. The last line of stdout is the final token:

```text
token: en1.…
```

A read at that token sees the entire import.

Because the file is streamed rather than read whole, a malformed line aborts the import
with the batches before it already committed. The error names the file and line:

```text
en-server: graph.ndjson:41732: Error in $.caveat.payload: key "values" not found
```

Correct the line and re-run; the committed prefix re-applies as a no-op.

A line the loaded schema cannot interpret — an unknown type or relation, a subject the
relation does not accept, an undefined caveat — is refused the same way, by the rule an
HTTP write applies (see [Writes must fit the schema](queries-and-writes.md#writes-must-fit-the-schema)).
Every line of a batch is checked before the batch is written, so the refused line's batch
is not stored:

```text
en-server: graph.ndjson:3: cannot write repo:r1#reader@user:ann — object type repo not in schema
```

An export of a store holding orphans (left by a forced schema reload) therefore does not
import into a server running that schema; run `en-server check-schema` first and delete
or migrate what it reports.

`en-server import` of an `en-server export` reproduces the graph exactly, which makes
the pair a migration path between databases:

```shell
EN_DATABASE_URL="$OLD" en-server export > graph.ndjson
EN_DATABASE_URL="$NEW" en-server import --file graph.ndjson
```

Note that the two databases have different datastore identities, so tokens minted by one
are rejected by the other — see [Datastore identity](#datastore-identity). Relationship
data transfers; consistency tokens do not.

### Explaining a check from the command line

The `explain` subcommand reads the configured database and uses the schema in
`EN_SCHEMA_PATH`. It can run with the HTTP server stopped. Use `--tenant NAME`
when `EN_TENANTS` is set.

```bash
en-server explain --subject user:ann --permission view --object space:project-x
```

Add `--json` for the response structure of `POST /v1/explain-check`.
`--context` accepts the same JSON as the HTTP request's `context` field, such
as `{"values":{}}`. The command uses fully consistent reads. It exits zero for
allowed, denied and conditional checks, and exits two for unusable arguments.
The output includes the schema hash in JSON or on standard error for text
output. The running server can be using a different schema.

### Reading the schema a server is running

`GET /v1/schema` returns the authorization model the server is serving right now: the
verbatim source text it loaded, its hash, where it came from, and when it was loaded.

```shell
curl -sS localhost:8080/v1/schema
```

```json
{
  "source": "object user {}\n\nobject post {\n  relation author: user\n  …",
  "hash": "fnv1a64:1061a4beb2d5506c",
  "origin": "/etc/en/blog.en",
  "loadedAt": "2026-07-10T14:45:36.14586Z"
}
```

`origin` is the `EN_SCHEMA_PATH` the model was read from, or `builtin-demo` when that
variable is unset. `hash` is the fingerprint stamped into every consistency token — the
same value the startup log prints as `Schema hash:`. `source` is the operator's own text,
not a rendering of the compiled model, so it is what a candidate schema should be diffed
against.

The response carries no `checkedAt`. Every other read on the API reports the tuple-store
snapshot it was evaluated at; this one reads no tuples and names no revision. `loadedAt` is
the freshness handle for this endpoint.

Use `GET /v1/schema/model` when a program needs the active schema as JSON.
It returns the same hash, alongside object types, relations, assignability,
allowed subjects, rewrite trees and caveat definitions. A schema reload
updates the source and the model together. Both endpoints accept either API
key header. The Haskell client exposes the structured read as
`EnClient.readSchemaModel`.

### Changing the schema

A schema edit does not touch the relationships already in the store. Dropping a relation
leaves every grant written on it in the table — live, unevaluatable, invisible to every
check. en calls such a grant an **orphan**, and `en-server check-schema` finds them before
a schema is deployed anywhere.

```shell
EN_DATABASE_URL='postgresql://user@localhost:5432/en' \
  en-server check-schema ./blog-v2.en
```

```text
ORPHAN post:1#author@user:alice — relation post#author not in candidate schema
1 orphan(s) across 200024 live tuple(s); candidate schema fnv1a64:9f… would strand them.
```

The command is read-only: it connects to the database, scans every live relationship at a
single pinned revision, and writes nothing. It exits **0** when the candidate strands
nothing, **1** when it strands grants, and **2** when the candidate itself cannot be read,
parsed, or validated — so a deploy pipeline can tell a typo in a schema file from a schema
that would destroy data. Run it from CI against production data before the schema reaches a
server.

Whether an edit is safe depends only on what the stored relationships happen to use, but the
classification below is exhaustive: every edit falls into one of four groups.

**Compatible — no orphan is possible.** Adding an object type. Adding a relation or a
permission to an existing type. Widening a relation's allowed subjects: a new subject type,
a new userset, or adding a `type:*` wildcard allowance. Adding a caveat definition. Adding a
parameter to an existing caveat — stored payloads simply do not carry it, which is exactly
why removing one is not compatible.

**Behavioral — allowed, strands nothing, but changes decisions.** Editing a permission's
rewrite expression: permissions are computed rather than stored, so no relationship can be
orphaned by one, and no `check-schema` run will say a word. Every decision that involves the
permission can nonetheless change. Editing a caveat's predicate without touching its
parameters is the same shape of change. Neither is detectable by the validator, and both
deserve the review a code change gets.

**Blocked unless forced — strands live grants.** `check-schema` reports each of these, with
the reason named:

| Edit | Reported as |
|---|---|
| Remove an object type that live relationships name as their object | `object type X not in candidate schema` |
| Remove an object type that live relationships name as their subject | `subject object type X not in candidate schema` |
| Remove a relation that has live relationships, **including any rename** (a rename is a remove plus an add) | `relation X#r not in candidate schema` |
| Remove a relation that live relationships use as a userset subject (`group:eng#member`) | `relation group#member not in candidate schema` |
| Narrow a relation's allowed subjects below a shape live relationships use — including dropping a wildcard allowance | `subject S is not an allowed subject of this relation` |
| Remove a caveat definition that live relationships are held under | `caveat C not in candidate schema` |
| Remove a caveat parameter, change its type, or drop a member from its enum, while live payloads carry the old shape | `caveat C payload does not fit its parameters: …` |

**Always true, for every change of any size.** The schema hash covers the entire model, so
even a purely additive edit rotates it — and *every outstanding consistency token is
rejected afterwards*, including the write tokens clients are holding for read-your-writes.
The message is `token schema hash does not match the active schema`. Treat a schema change
like a migration: clients must be prepared to fall back from `atLeastAsFresh` chaining to
`fullyConsistent` and re-acquire their tokens. See
[Datastore identity](#datastore-identity) for the other reason a token can be refused.

### Reloading the schema without a restart

Send the server `SIGHUP` and it re-reads `EN_SCHEMA_PATH`, runs the same stored-tuple scan
`check-schema` runs, and — if nothing would be stranded — swaps the model atomically.

```shell
kill -HUP "$(pgrep -f en-server | head -1)"
```

```text
Schema reloaded from /etc/en/blog.en
Schema hash: fnv1a64:723e92640d5dbd67 (was fnv1a64:1061a4beb2d5506c)
WARNING: all consistency tokens minted under the previous schema hash are now invalid.
```

Requests in flight when the signal arrives finish under the schema they started with. Each
request takes one snapshot of the model at its start and evaluates, mints, and validates
against that one snapshot for its whole life, so no request can ever evaluate one model and
stamp its answer with another's hash.

There is no HTTP endpoint for reload, by design. `SIGHUP` requires process-level access,
which is the right bar for swapping an authorization model.

**A reload that would strand grants is refused, and the old model keeps serving:**

```text
Schema reload refused: 1 orphan(s) across 1 live tuple(s) under candidate fnv1a64:673195894cece659
ORPHAN post:1#author@user:alice — relation post#author not in candidate schema
reload refused; set EN_SCHEMA_RELOAD_FORCE=true to activate anyway.
```

Set `EN_SCHEMA_RELOAD_FORCE=true` in the server's environment to activate an orphaning
schema anyway — the intentional case of removing a feature and wanting its grants dead. The
orphan report is still printed, prefixed `Schema reload FORCED over …`. Because it is read
from the environment, arming the override means restarting the server; there is no way to
force a reload of a process that was not started ready to force one.

Forcing has one sharp edge worth stating plainly. The stranded relationships are *not*
deleted — the rows stay in the table until they are deleted or reaped — but nothing can
evaluate them any more, so every decision that depended on them flips. Reloading the
previous schema text brings them back: the model changed, never the data.

Every other reload failure is a log line and nothing else. An unreadable file, a parse
error, a validation error, and an orphan refusal all leave the previous schema serving
untouched, so the worst outcome of a bad reload is a message; the recovery is to fix the
file and signal again. A `SIGHUP` whose file is byte-identical to the running model logs
`Schema unchanged (…); not reloading.` and skips both the swap and the token-invalidation
warning — signalling twice does not invalidate anything twice.

A server started without `EN_SCHEMA_PATH` serves the built-in demo model and has nothing to
re-read; `SIGHUP` says so and returns.

### Connection pooling

`en-server` serves every request from a pool of PostgreSQL connections, so
concurrent requests do not serialize on a single socket. Connections are
established lazily, but the server runs one `SELECT 1` through the pool before it
binds the port, so an unreachable `EN_DATABASE_URL` fails startup rather than the
first request.

Size the pool to the concurrent database-touching work you expect, and keep
`EN_POOL_SIZE` times your replica count comfortably under PostgreSQL's
`max_connections` (default `100`). `EN_POOL_MAX_LIFETIME_MS` defaults to one hour
so connections cycle through server-side configuration changes.

A PostgreSQL restart no longer requires restarting `en-server`: the pool discards
connections killed by the restart and establishes fresh ones on demand. Recovery
is not instantaneous, and it costs more requests than one might expect.

Each connection left stale by the restart fails **twice** before the pool drops
it. The first session on a stale connection reports a misleading statement-level
error, which `hasql-pool` does not treat as grounds for discarding the
connection, so it returns to the pool:

```text
{"error":"StoreError \"Unexpected number of rows\n  sql: SELECT pg_current_snapshot()::text\n  expectedMin: 1\n  expectedMax: 1\n  actual: 1\"}
```

(`expectedMin: 1, expectedMax: 1, actual: 1` is self-contradictory — it means
"the connection died", not a decoding bug, and en reads it that way: the request
answers `503 store_error`, retryable, like any other outage. A row-count error
outside its bounds is still a `500`.) The second session on that same connection
reports the connection-level error, and the pool discards it:

```text
{"error":"StoreError \"Connection error\n  reason: no connection to the server\""}
```

So a restart costs roughly `2 × (established connections)` failed requests — with
five established connections, ten `503 store_error` responses, recovering on the
eleventh. Note that a single API request runs several database sessions, and
each borrows its own pooled connection, so one failing request may burn more than
one stale connection. Established connections are usually fewer than `EN_POOL_SIZE`, since
the pool grows lazily under load.

Clients must retry responses with `retryable: true`. A burst of the two errors
above immediately after a database restart is expected; sustained occurrences are
not. Also expect
`timed out acquiring a pooled database connection` when the pool is exhausted for
longer than `EN_POOL_ACQUISITION_TIMEOUT_MS` — that one means `EN_POOL_SIZE` is
too small for the offered load, not that the database is down.

With `EN_SCHEMA_PATH` set, startup logs the loaded path and the active schema
hash:

```text
Loaded schema from /etc/en/schema.en
Schema hash: fnv1a64:...
```

If the schema file is missing, malformed, or invalid, startup exits non-zero
before binding the HTTP port. Changing the schema changes the schema hash, so
old consistency tokens from a previous schema hash are rejected by the existing
token validation path.

When `EN_SCHEMA_PATH` is unset, the built-in schema is intentionally small:

- Object types: `user`, `space`
- Direct relation: `space#viewer`
- Permission: `space#view = viewer`

Treat the built-in schema as a local smoke-test fallback. Production service
deployments should set `EN_SCHEMA_PATH`; Haskell applications that do not need a
shared HTTP boundary can still embed `en-core` directly.

### Health and readiness probes

Two unauthenticated endpoints, for orchestrators:

| Path | Meaning | Responses |
| --- | --- | --- |
| `GET /health/live` | Liveness: in-process state can serve HTTP | `200` when healthy, `503` when the in-process check fails |
| `GET /health/ready` | Readiness: the process should receive traffic | `200` when healthy, `503` while the PostgreSQL check fails |

They are the only paths exempt from authentication and rate limiting, since a
probe cannot conveniently carry credentials.

`/health/live` never consults PostgreSQL. Liveness means "restart me if this stops
answering", and restarting every replica during a database outage helps nothing.
It answers `200` while the database is down.

`/health/ready` runs a `SELECT 1` through the connection pool. Both routes return the
`servant-health` probe body, including the onset of a consecutive failure run:

```json
{"check":"postgres","failingSince":"2026-08-26T01:20:00Z","status":"failed"}
```

A healthy body is
`{"check":"all","failingSince":null,"status":"ok"}`. Probe failures describe current
system state and deliberately remain `application/json`, not RFC 9457 problem details.

The probe pings twice before reporting unready. As described under "Connection
pooling", the first session on a connection left stale by a restart fails at the
statement level and is returned to the pool rather than discarded; a single-shot
probe would flap to unready against a healthy database and would spend a failure
that a real request could have absorbed. Readiness recovers on the first probe
after PostgreSQL comes back, with no `en-server` restart.

### Graceful shutdown

`SIGTERM` and `SIGINT` both mean: stop accepting connections, let in-flight
requests finish, release the connection pool, exit `0`. The drain is capped at 30
seconds. A request already being served completes normally; a connection opened
after the signal is refused.

```text
en-server: drained in-flight requests; shutting down
```

`SIGINT` is handled explicitly rather than left to the GHC runtime, whose default
throws to the main thread and aborts in-flight requests.

### Request logging

Every non-probe request that reaches the logger produces exactly one bounded JSON object on
stdout:

```json
{"time":"2026-08-26T01:07:21.632248Z","method":"POST","path":"/v1/check","status":400,"duration_ms":0.312,"user_agent":"en/1.0","trace_id":"11111111111111111111111111111111","span_id":"bb5cc7882eaf83b7"}
```

`trace_id` and `span_id` identify the OpenTelemetry server span and are omitted entirely when
telemetry is disabled or no valid span exists. Durations come from the monotonic clock, so a
clock step cannot produce a negative latency. The field set is fixed: en logs the path but not
the query string, reads only `User-Agent` from the request headers, and never reads request or
response bodies. In particular, `Authorization`, `X-En-Api-Key`, `Cookie`, private headers,
and authorization subjects and objects do not enter the line.

In tenant mode each line also has `tenant` and `caller`; see "Serving several tenants".

Probe requests to `/health/live` and `/health/ready` are not logged — they fire every few
seconds and have nothing to correlate. The `401`, `403`, and `429` responses that
authentication and rate limiting short-circuit are also not logged, because those
middlewares run outside the logger; count them at your proxy.

Each response that passes authentication and rate limiting carries an `X-Request-Id` header.
An inbound `X-Request-Id` is reused as a client-facing diagnostic token, provided it is at
most 128 bytes of printable non-space ASCII; anything else is replaced with a fresh UUID. It
is not a request-log field; distributed correlation uses the standard W3C `traceparent`
header and the trace identifiers above.

### OpenTelemetry

Telemetry is opt-in. The following is the minimal production configuration for the OTLP HTTP
exporter used by `en-server`:

```shell
EN_TELEMETRY_ENABLED=true
OTEL_SERVICE_NAME=en
OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318
OTEL_SEMCONV_STABILITY_OPT_IN=http
```

`OTEL_EXPORTER_OTLP_ENDPOINT` must be a **base URL**, without `/v1/traces` or `/v1/metrics`.
The exporters append those paths. Including a signal path adds it twice and sends
data to a nonexistent endpoint.

`EN_TELEMETRY_ENABLED` is parsed and validated by en. Exporter, sampler, propagation,
resource, metric, and SDK-disable behavior remains standard OpenTelemetry SDK configuration
through `OTEL_*` variables.
When no metric OTLP pipeline is wanted, set `OTEL_METRICS_EXPORTER=none` while leaving the
existing Prometheus `/metrics` endpoint enabled.

On a recorded check, lookup or lookup-subjects request, the server span records
`en.object_type`, `en.permission` and `en.result` using the same labels as the
operation metrics. The database reads that serve authorization evaluations
appear as client spans named `en.store.probe`, `en.store.read_relation` or
`en.store.read_reverse`. Each reports `db.system.name=postgresql`,
`en.object_type` and `en.relation`. A successful read reports `en.rows`, the
number of rows returned by that read. A failed read reports `store read failed`
with no row count or exception details. A tuple-cache hit skips the database
read and produces no store span. These attributes omit object IDs, subject IDs,
tokens and caveat context.

With OTLP alone, default attribute limits and the default parent-based sampler,
the server batches completed store spans separately from request spans. Both
use the SDK batch settings. A full store queue drops excess spans and logs a
warning once. Check the server log for queue or export failures if a sampled
trace appears incomplete. Shutdown drains pending batches. Custom samplers,
explicit attribute limits or other exporter selections use SDK store spans.

### Metrics

`GET /metrics` serves the Prometheus text exposition format. Give the
standalone server's scraper a read-only API key.

```shell
curl -sS -H "Authorization: Bearer $EN_API_KEY" localhost:8080/metrics
```

| Metric | Type | Labels |
| --- | --- | --- |
| `en_http_requests_total` | counter | `path`, `status` |
| `en_http_request_duration_seconds` | histogram | `path`, `status` |
| `en_engine_duration_seconds` | histogram | `operation`, `object_type`, `permission` |
| `en_engine_results_total` | counter | `operation`, `object_type`, `permission`, `result` |
| `en_cache_hits_total` | counter | `cache` |
| `en_cache_misses_total` | counter | `cache` |
| `en_cache_inserts_total` | counter | `cache` |
| `en_cache_evictions_total` | counter | `cache` |

Histogram buckets add an `le` label to the base labels. The existing HTTP
`_sum` and `_count` samples are still available for mean latency. Calculate
p50, p95 and p99 from the rate of the cumulative buckets.

`path` groups known routes by their first segment below `/v1`. Both schema
endpoints use `schema`, probes use `health`, and anything unrecognized uses
`other`. `lookup-subjects`, `watch`, `grants` and `schema` now have their
own groups. `status` is the HTTP status class, such as `2xx` or `5xx`.

Engine metrics measure a single `check`, `lookup` or `lookup_subjects`
invocation, including cache hits. A grant contributes a check. Batch checks
contribute HTTP measurements. Undefined schema pairs use `unknown` for both
`object_type` and `permission`. A check result is `allowed`, `denied`,
`conditional` or `error`. A lookup result is `ok` or `error`.

In tenant mode every sample adds a `tenant` label. Each tenant key sees its own
registry. The operator scrape includes all tenants and their
`en_tenant_available` gauges. Registries are in-process and reset on restart.
The cache counters are read live at scrape time.

Hosts embedding En can allocate one registry from `en-metrics` and share it
across listeners. Wrap the existing environment at the point where the host
builds its En application. For example, with `authorizeHost`, `cacheReaders`,
`env` and `hostApplication` supplied by the host:

```haskell
import En.Metrics
import En.Servant.API (app)
import Network.Wai (pathInfo)

registry <- newMetrics
let classify request
      | pathInfo request == ["v1", "admin", "checks"] = Just "admin/checks"
      | otherwise = Nothing
    instrumentedEn = app (instrumentEnv registry env)
    observe = metricsMiddlewareWith registry classify
    scrape = authorizeHost . metricsRoute registry cacheReaders
    enListener = observe (scrape instrumentedEn)
    hostListener = observe (scrape hostApplication)
```

Use route labels from a fixed table. Both listeners share the same request
counts and engine measurements. The host's authorization middleware controls
who can scrape.

To annotate a host's own span, use `instrumentEnvWith notify registry env`.
After each observation, `notify` receives the object type, permission and
result as three text arguments, including the bounded labels on errors. Install
only one operation wrapper per environment to avoid double counting.

### Background maintenance

en never physically deletes on the write path. Deleting a relationship sets the row's
`deleted_xid` — a soft delete, so a read at an older snapshot still sees it — and
every write inserts one bookkeeping row into `en_transaction`. Both would accumulate
without bound.

`en-server` therefore runs a maintenance pass every `EN_MAINTENANCE_INTERVAL_SECONDS`
(default 600). Each pass computes the **garbage-collection horizon** — the oldest
transaction id still protected by `EN_GC_WINDOW` — and then deletes, in batches of
`EN_MAINTENANCE_BATCH_SIZE`:

- soft-deleted `relation_tuple` rows whose `deleted_xid` is behind the horizon, and
- `en_transaction` rows whose `xid` is behind the horizon, and
- obsolete `en_grant_generation` rows below the horizon, preserving the greatest
  generation below it and every row at or above it. The preserved floor keeps
  generation metadata available for every retained snapshot.

A consistency token that still validates can always be resolved. The horizon is a
durable high-water mark (`en_gc_horizon`): each pass advances it and reaps at the
advanced value, while token validation reads that same mark, so the reaper, the pruner,
and token validation cannot disagree — not even across time or across replicas, because
the mark never moves backwards.

Each pass logs one line:

```text
maintenance: horizon=27332 reaped=38510 pruned=0 generationsPruned=2000 batches=43
```

A pass that fails — most plausibly because PostgreSQL is restarting — logs
`maintenance: pass failed: …` and the schedule continues.

`generationsPruned` counts only deleted generation rows; `batches` includes all
three cleanup stages and their final short/empty statements. Generation pruning
uses `SKIP LOCKED`, so another worker may hold remaining victims when a batch
returns short. The next scheduled pass retries them. The bound is per statement,
not a total pass duration or a query-scan bound.

Every batch is its own transaction. This bounds the row locks and the write-ahead log a
single statement produces, and it makes the pass interruptible: `SIGTERM` during a pass
cancels it immediately (the server does not wait for it to finish), every batch already
committed stays committed, and the next pass — in this process or the next one — picks
up the remainder.

Pruning `en_transaction` is not merely housekeeping. Resolving consistency runs a
`min(xid)` over the retention window on **every read**, and PostgreSQL answers it by
walking the `xid` primary key until it reaches the first row inside the window. Rows
behind the horizon are exactly the rows it must skip. With a 50,000-row backlog that
scan touched 606 buffers and took 4.7 ms per read; with the backlog drained it touches
2 buffers and takes 0.04 ms. **Do not run with `EN_MAINTENANCE_INTERVAL_SECONDS=0` in
production**: read latency will grow linearly with your lifetime write count. Disable it
only for one-shot environments and debugging.

Two consequences of `EN_GC_WINDOW` worth stating plainly. It is simultaneously the
retention window for garbage and the validity window for consistency tokens — shrinking
it to make maintenance more aggressive also invalidates tokens sooner. And if no write
occurs for a full window, `en_transaction` legitimately drains to zero; the freshly
computed horizon then falls back to `pg_snapshot_xmin(pg_current_snapshot())`, which a
long-running open transaction can pin below an earlier value. The durable high-water mark
absorbs that: the served horizon is `GREATEST(mark, fresh)`, so it never regresses even
when the fresh term does.

## Authentication, rate limiting, and TLS

`en-server` authenticates every request except the health probes. It will not
start without either a configured API key or an explicit opt-out, because an
authorization service that answers anonymous callers lets anyone grant
themselves any permission.

| Variable | Required | Meaning |
| --- | --- | --- |
| `EN_API_KEYS_READ_WRITE` | see below | Comma-separated `name:secret` entries whose holders may call every endpoint |
| `EN_API_KEYS_READ_ONLY` | see below | Comma-separated `name:secret` entries whose holders may call only the query endpoints |
| `EN_AUTH_DISABLED` | no | `true` serves without authentication. Local development only; ignored when any key is configured |
| `EN_RATE_LIMIT_RPS` | no | Sustained requests per second allowed per caller. Missing or `0` disables rate limiting |
| `EN_RATE_LIMIT_BURST` | no | Token-bucket capacity per caller, at least `1`. Defaults to `EN_RATE_LIMIT_RPS` |
| `EN_TLS_CERT_FILE` | no | PEM certificate path. Must be set together with `EN_TLS_KEY_FILE` |
| `EN_TLS_KEY_FILE` | no | PEM private key path. Must be set together with `EN_TLS_CERT_FILE` |

At least one of `EN_API_KEYS_READ_WRITE` and `EN_API_KEYS_READ_ONLY` is required
unless `EN_AUTH_DISABLED=true`. Each secret must be at least 16 bytes, and names
must be unique across both lists. A malformed entry aborts startup rather than
being skipped: authentication configuration never partially parses.

```shell
EN_DATABASE_URL='postgresql://user@localhost:5432/en' \
EN_API_KEYS_READ_WRITE='deployer:a-long-random-write-secret' \
EN_API_KEYS_READ_ONLY='web-api:a-long-random-read-secret,reporting:another-read-secret' \
EN_RATE_LIMIT_RPS=200 \
EN_RATE_LIMIT_BURST=400 \
  en-server
```

By default, callers present their secret as a bearer token:

```shell
curl -X POST https://en.internal:8080/v1/check \
  -H 'Authorization: Bearer a-long-random-read-secret' \
  -H 'content-type: application/json' \
  -d '{ ... }'
```

### Behind a proxy that consumes Authorization

Use `X-En-Api-Key` with the same secret when a proxy uses `Authorization` to
authenticate the caller and removes it before forwarding. Start a local server
with `EN_PORT=18081` and the read-only key configured above, then run:

```shell
curl -sS -H 'X-En-Api-Key: a-long-random-read-secret' \
  http://127.0.0.1:18081/v1/schema
```

The Kubernetes API server's service proxy is one such proxy. Run
`kubectl proxy --port 8001` in one terminal, then run the following in another. Set `namespace`
to the namespace of the `en` Service.

```shell
namespace=nagare-system
curl -sS -H 'X-En-Api-Key: a-long-random-read-secret' \
  "http://127.0.0.1:8001/api/v1/namespaces/${namespace}/services/en:80/proxy/v1/schema"
```

The API server authenticates your Kubernetes identity and checks RBAC on
`services/proxy` before En checks its own key. This lets you keep the En Service
private. A request may carry either credential header, or both with the same
secret. Missing, malformed, or conflicting credentials receive `401`. Protect
`X-En-Api-Key` as you would a bearer token.

### Authentication and rate-limit errors

Three failures are reported with a machine-readable `code`:

| Status | `code` | Cause |
| --- | --- | --- |
| `401` | `unauthenticated` | No credential in either header, a malformed bearer credential, an unknown secret, or conflicting credentials. The response carries `WWW-Authenticate: Bearer` |
| `403` | `permission_denied` | A read-only key called a write route under `/v1/relationships` |
| `429` | `rate_limited` | The caller exhausted its token bucket. The response carries `Retry-After` |

```text
$ curl -si localhost:8080/v1/check -H 'content-type: application/json' -d '{}'
HTTP/1.1 401 Unauthorized
Content-Type: application/problem+json
WWW-Authenticate: Bearer

{"code":"unauthenticated","detail":"missing or invalid API key","retryable":false,"status":401,"title":"Unauthenticated","type":"about:blank"}
```

These use the same RFC 9457 problem format as other errors. Only `rate_limited`
has `retryable: true`, because the caller's token bucket refills over time.

Rate limiting is a per-caller token bucket, keyed by the key *name*, so one
noisy caller cannot exhaust another's budget. It is a per-process limiter:
running several `en-server` replicas multiplies the effective limit by the
replica count. Requests to `/health/live` and `/health/ready` are exempt from both
authentication and rate limiting so orchestrator probes need no credentials.

Keys are read once at startup. **Rotating or revoking a key requires a restart.**

### Transport security

Both API-key headers require a secure transport. Use TLS when credentials cross
a network link.

The recommended posture is to terminate TLS at a reverse proxy (nginx, Caddy, or
an ingress controller) in front of `en-server`, keeping certificate rotation out
of en's process. When nothing sits in front of it, `en-server` serves TLS
directly if given a certificate and key:

```shell
EN_TLS_CERT_FILE=/etc/en/tls.crt \
EN_TLS_KEY_FILE=/etc/en/tls.key \
  en-server
```

Setting exactly one of the two aborts startup. With neither set, the server logs
that it is serving plaintext HTTP and expects a proxy to terminate TLS.

### Extending the credential check

The static key list is the baseline mechanism, not the ceiling. Authentication
is a WAI middleware wrapping the whole application, so a stronger verifier —
mTLS client certificates, or a verified shomei identity — replaces the
credential check inside that middleware without touching any handler or route.

## Serving several tenants

One `en-server` process can serve several **tenants**. A tenant is an independent
authorization owner: a name, a schema file, a PostgreSQL database of its own, and its own
read-write and read-only API keys. The tenant of a request is the tenant of the key that
authenticated it, whichever header carries the key. Operator scrape keys work with both
headers as well. No header, path, body field or wire type names a tenant, so a client
written against a dedicated server works unchanged against its tenant on a shared one.

Use tenants when several applications each need their own model and none of them needs
performance isolation from the others: tenants share the process's CPU, memory and listener
(see "Isolation guarantees and their limits" below). When a workload needs its own CPU, run
a dedicated `en-server` for it instead. A server started without `EN_TENANTS` is in
**legacy mode** and is exactly the single-store server the rest of this guide describes.

### Configuration

`EN_TENANTS` names the tenants, comma-separated. A name is a lower-case letter followed by
at most 30 lower-case letters, digits or `-`. Each tenant's settings are variables named
`EN_TENANT_<NAME>_<SETTING>`, where `<NAME>` is the tenant name upper-cased with `-`
replaced by `_` (tenant `team-a` reads `EN_TENANT_TEAM_A_DATABASE_URL`).

| Variable | Required | Meaning |
| --- | --- | --- |
| `EN_TENANTS` | yes | The tenants, in the order they start, e.g. `alpha,beta` |
| `EN_TENANT_<NAME>_DATABASE_URL` | yes | The tenant's PostgreSQL database. Each tenant needs its own database; two tenants reaching one database are refused at startup |
| `EN_TENANT_<NAME>_SCHEMA_PATH` | yes | The tenant's schema file. There is no built-in demo schema in tenant mode |
| `EN_TENANT_<NAME>_API_KEYS_READ_WRITE` | see below | `name:secret` entries, as `EN_API_KEYS_READ_WRITE` |
| `EN_TENANT_<NAME>_API_KEYS_READ_ONLY` | see below | `name:secret` entries, as `EN_API_KEYS_READ_ONLY` |
| `EN_TENANT_<NAME>_POOL_SIZE` | no | The tenant's connection pool size; defaults to `EN_POOL_SIZE` |
| `EN_TENANT_<NAME>_GC_WINDOW` | no | The tenant's garbage-collection window; defaults to `EN_GC_WINDOW` |
| `EN_TENANT_<NAME>_SCHEMA_RELOAD_FORCE` | no | As `EN_SCHEMA_RELOAD_FORCE`, for this tenant; defaults to it |
| `EN_TENANT_<NAME>_BISCUIT_ISSUER_SECRET_KEY` | no | The tenant's grant issuer key; minting is off without it |
| `EN_TENANT_<NAME>_EXPECTED_DATASTORE_ID` | no | Pin the tenant to the database holding this datastore id (see "Backup and restore") |
| `EN_METRICS_KEYS` | no | `name:secret` entries for operators: `GET /metrics` for every tenant, nothing else |

Every tenant needs at least one key; authentication cannot be disabled in tenant mode. The
legacy store, key and issuer variables (`EN_DATABASE_URL`, `EN_SCHEMA_PATH`,
`EN_API_KEYS_READ_WRITE`, `EN_API_KEYS_READ_ONLY`, `EN_AUTH_DISABLED`,
`EN_BISCUIT_ISSUER_SECRET_KEY`) are refused beside `EN_TENANTS`, and `EN_METRICS_KEYS` is
refused without it. Every other `EN_*` setting is process-wide and applies to each tenant
alike: each tenant gets its own caches of the configured sizes, its own rate-limit buckets
at the configured rate, its own pool with the configured timeouts, and its own maintenance
loop on the configured schedule. An `EN_TENANT_` variable that is not one of the settings
above for a declared tenant (a typo, or a tenant missing from `EN_TENANTS`) fails startup.

**Keys.** A secret belongs to exactly one key of one tenant, or to one `EN_METRICS_KEYS`
entry; a secret configured twice fails startup, and the message names the keys, never the
secret. Key names are unique within a tenant and may repeat across tenants: a caller is the
pair of tenant and key name, in the request log and in the rate limiter. Adding, rotating or
removing a key or a tenant means changing the environment and restarting the process.

### From two empty databases to a running server

The example below is checked in under `docs/user/examples/two-tenant/`, and the test suite
starts a server from these exact files (`documented-example` in `en-server-tenant-tests`).
`tenants.env`:

```shell
# Two tenants served by one en-server. Load from the repository root with:
#   set -a; . docs/user/examples/two-tenant/tenants.env; set +a
# Replace every secret before using this anywhere but a laptop: a secret selects its tenant.
EN_TENANTS=alpha,beta

EN_TENANT_ALPHA_DATABASE_URL=postgresql://localhost/en_alpha
EN_TENANT_ALPHA_SCHEMA_PATH=docs/user/examples/two-tenant/alpha.en
EN_TENANT_ALPHA_API_KEYS_READ_WRITE=alpha-app:alpha-app-secret-change-me-01
EN_TENANT_ALPHA_API_KEYS_READ_ONLY=alpha-reader:alpha-reader-secret-change-me-01

EN_TENANT_BETA_DATABASE_URL=postgresql://localhost/en_beta
EN_TENANT_BETA_SCHEMA_PATH=docs/user/examples/two-tenant/beta.en
EN_TENANT_BETA_API_KEYS_READ_WRITE=beta-app:beta-app-secret-change-me-0001

# Optional: a key that scrapes GET /metrics for every tenant and can do nothing else.
EN_METRICS_KEYS=prometheus:ops-scrape-secret-change-me-0001
```

`alpha.en`:

```text
object user {}

object team {
  relation member: user
  permission membership = member
}

object document {
  relation viewer: user
  permission view = viewer
}
```

`beta.en`:

```text
object user {}

object team {
  relation member: user
  permission membership = member
}

object repo {
  relation reader: user
  permission read = reader
}
```

Create and migrate each database. Migrations run once per tenant database, with the same
`en-migrate` as a single-store deployment (see "Migrations"):

```shell
createdb en_alpha
createdb en_beta
DATABASE_URL=postgresql://localhost/en_alpha en-migrate up
DATABASE_URL=postgresql://localhost/en_beta en-migrate up
```

Start the server from the repository root, so the schema paths resolve:

```shell
set -a; . docs/user/examples/two-tenant/tenants.env; set +a
en-server
```

```text
en-server listening on :8080
Tenants: alpha, beta
Metrics scrape keys (every tenant, GET /metrics only): prometheus
…
[tenant alpha] Datastore id: 5b0c…
[tenant beta] Datastore id: 91e2…
```

Each tenant's lines carry its `[tenant NAME]` prefix. Alpha's key writes and checks
`document`s; beta's writes and checks `repo`s. A check of a type the key's tenant does not
define is a `400`, and neither tenant can read the other's relationships, changes, schema,
tokens or cursors:

```shell
curl -sS localhost:8080/v1/relationships \
  -H 'Authorization: Bearer alpha-app-secret-change-me-01' -H 'Content-Type: application/json' \
  -d '{"tuples":[{"object":{"objectType":"document","objectId":"d1"},"relation":"viewer","subject":{"kind":"id","objectType":"user","objectId":"ann"}}]}'
curl -sS localhost:8080/v1/schema -H 'Authorization: Bearer beta-app-secret-change-me-0001'
```

The second command returns beta's schema text, `beta.en`, and nothing of alpha's.

Writes are not yet validated against the schema in any mode, so alpha's key can store a
`repo` relationship. It stays in alpha's database and is evaluated under alpha's schema,
which does not define it; it never reaches beta. Refusing such writes is planned in
`docs/plans/78-refuse-writes-of-tuples-the-active-schema-cannot-interpret.md`.

### Schema changes, import and export per tenant

`SIGHUP` reloads every tenant whose schema file changed, each exactly as "Reloading the
schema without a restart" describes. A tenant whose file is unchanged is not reloaded, so
only the edited tenant's tokens are invalidated; a refused or failed reload of one tenant
leaves the others reloaded. A tenant that is unavailable when the signal arrives is skipped
with a line.

The subcommands act on one tenant, chosen with `--tenant NAME`, and read only that tenant's
`EN_TENANT_<NAME>_*` store variables from the same environment. With `EN_TENANTS` set,
`--tenant` is required; without it, it is refused.

```shell
en-server check-schema --tenant alpha ./alpha-v2.en
en-server export --tenant beta > beta.ndjson
en-server import --tenant beta --file beta.ndjson
```

### Backup and restore

Each tenant's database is an ordinary En database: back it up and restore it on its own,
with `pg_dump` and `pg_restore`, and nothing about one tenant's backup touches another.
The runbook in "Operational warning: backup, restore, and datastore identity" applies to each
tenant database separately: after restoring a tenant's dump into a fresh cluster, delete its
`en_datastore_metadata` row before the tenant next starts.

`EN_TENANT_<NAME>_EXPECTED_DATASTORE_ID` pins a tenant to the database it was meant to
serve. With a pin, the tenant only reads the database's id, never mints one: a database
holding a different id, or none, leaves the tenant unavailable with a line naming both ids,
and its database is not written. A wrong URL therefore cannot stamp an identity into
another database. After the restore runbook deletes the identity row, unset the pin, start
the server once so the tenant mints a new id, then set the pin to the new id from the
`[tenant NAME] Datastore id:` line.

### When one tenant's storage fails

A tenant whose database is unreachable, not migrated, or not the pinned one when the server
starts does not stop the server: the tenant starts **unavailable**, the others serve, and the
log says why:

```text
[tenant alpha] UNAVAILABLE: Could not reach PostgreSQL …
```

The tenant's keys still authenticate (a wrong key is still `401`, a read-only key's write
still `403`), and its requests answer `503 store_error`. The server retries the tenant's
database after 5 seconds, then at doubling intervals up to a minute, and logs
`[tenant alpha] AVAILABLE` once it serves, with no restart. A database that fails while the
server runs behaves the same way from the tenants' point of view: that tenant's requests
answer `503` until its database returns, and the others are unaffected. An invalid schema
file or GC window is deployment input, not a storage fault, and still stops the server. In
legacy mode any startup fault stops the server, as it always has.

### Logs, metrics, traces and readiness

In tenant mode each request log line also names the tenant and the caller, the name of the
key that authenticated the request:

```json
{"time":"2026-11-13T10:00:00Z","method":"POST","path":"/v1/check","status":200,"duration_ms":0.82,"user_agent":"curl/8.7.1","tenant":"alpha","caller":"alpha-app"}
```

A client cannot choose the logged caller: authentication replaces any `X-En-Caller` header.
An unavailable tenant's `503` responses are logged and counted under its name. With
telemetry enabled, each server span carries the attribute `en.tenant`. Legacy-mode lines
have exactly the fields described under "Request logging".

Every metric sample gains a `tenant` label, and a gauge is added:

| Metric | Type | Labels |
| --- | --- | --- |
| `en_tenant_available` | gauge | `tenant` |

`GET /metrics` with a tenant's key shows only that tenant's samples. An `EN_METRICS_KEYS` key
shows every tenant's, each family once, and is answered `403` on every other route:

```shell
curl -sS localhost:8080/metrics -H 'Authorization: Bearer ops-scrape-secret-change-me-0001'
```

```text
# TYPE en_http_requests_total counter
en_http_requests_total{path="check",status="5xx",tenant="alpha"} 3
en_http_requests_total{path="check",status="2xx",tenant="beta"} 12
…
# HELP en_tenant_available Whether the tenant's storage is serving (1) or not (0).
# TYPE en_tenant_available gauge
en_tenant_available{tenant="alpha"} 0
en_tenant_available{tenant="beta"} 1
```

`en_tenant_available` is 1 while the tenant's store is open and its last readiness ping
passed. An outage that begins while the server runs is noticed at the next readiness probe:
the gauge drops to 0 and the log gets one line,
`[tenant alpha] UNAVAILABLE: its database did not answer the readiness check; …`, and
`[tenant alpha] AVAILABLE` when it answers again. A scrape never pings a database, so the
gauge lags an outage by up to one probe period, and a deployment that never probes
readiness sees only startup and recovery transitions.

**Readiness stays `200` while any tenant can serve.** Readiness withdraws the whole pod,
and failing it for one tenant would take every healthy tenant down too. `/health/ready`
answers `503` only when no tenant can serve, naming the first tenant's check,
`postgres:<tenant>`. Alert on `en_tenant_available == 0`, per tenant, not on readiness; and
note that a rollout cannot be gated on one tenant's storage. See
[ADR 10](../adr/0010-a-partially-available-en-server-stays-ready.md).

### Isolation guarantees and their limits

Guaranteed, and proven by `en-server-tenant-tests` against real PostgreSQL:

- **Data.** Each tenant reads and writes only its own database; every route of one tenant
  answers while the other tenant's PostgreSQL is stopped.
- **Tokens and cursors.** Consistency tokens, lookup cursors and watch cursors carry the
  minting tenant's datastore id and are refused by every other tenant.
- **Schema.** Each request is evaluated under its own tenant's schema; a reload changes one
  tenant's schema and invalidates only that tenant's tokens.
- **Caches, rate limits, metrics.** Each tenant has its own caches, rate-limit buckets and
  counters; two callers with the same key name in two tenants never share a bucket.
- **Garbage collection and grant generations** run per tenant database, under each tenant's
  window; one tenant's writes never move another's grant generation.
- **Faults.** One tenant's storage fault never makes another tenant unavailable.

Not isolated:

- **CPU, memory and the listener.** Tenants share the process's cores, its
  garbage-collected heap, its port and TLS configuration. A busy tenant slows its
  neighbours, much more than a busy second process on the same machine would. Measured
  before tenant code existed, with one caller saturating `check-nested` and `lookup` beside
  an 8-thread `check-direct` caller, the light caller kept 2.9% of its throughput in a shared
  process (p99 ×32) against 61% across two processes (p99 ×1.9); with `EN_POOL_SIZE=64`,
  5.6% against 67%. Per-tenant pools and caches were not separately measured; they are not
  expected to change this much, because a process divides its CPU per in-flight request
  rather than per tenant. The per-caller rate limiter is the only in-process control. A
  workload that needs performance isolation needs its own `en-server`.
- **Settings.** The evaluation budget, lookup deadlines, batch size, cache sizes, rate
  limit and maintenance schedule are process-wide, the same for every tenant.
- **Resources grow per tenant.** Each tenant holds its own pool, so the process opens up to
  the sum of the tenants' pool sizes in PostgreSQL connections (10 per tenant by default),
  and its own caches, so cache memory is the configured size times the number of tenants.
- **The process boundary.** Anyone who can set the process's environment or read its memory
  reaches every tenant.

A server that serves one tenant pays nothing for tenancy, whether it is started without
`EN_TENANTS` or declares exactly one tenant, and a tenant whose neighbours are idle is as
fast as a dedicated server. These are measured against En built before tenancy existed, by
the A/B rule of `en-server-loadbench` (throughput may not fall by more than the measured
noise, at least 3%):

Candidate throughput relative to the pre-tenancy baseline, median of three paired rounds
(both servers measured at once, four cores each):

| Workload | Without `EN_TENANTS` (G1) | Tenant `bench` beside an idle tenant (G2, G5) |
| --- | --- | --- |
| `check-direct` | -0.6% | +0.4% |
| `check-nested` | -0.2% | -0.3% |
| `check-cached` | +0.0% | -0.3% |
| `lookup` | +0.1% | +0.2% |
| `check-last-key` | -0.1% | -0.6% |
| `schema-read` | see below | see below |
| `write` | +0.1% | -0.3% |

Every workload passed, with round-to-round noise of at most 2.4%, on an Apple M5 Ultra
(36 cores, macOS 27.2) running PostgreSQL 18.6 and GHC 9.12.4, at a load average of about
20 from unrelated work. The same instrument fails a candidate given half the cores (-35% to
-45%) and one with a single pooled connection (-58% to -82% on every database workload).

`schema-read` (`GET /v1/schema`, served from memory) is the exception: in the paired design
both servers settle at the same rate whatever their core count, so it cannot show a
difference there. Measured one server at a time, it passed for a server without
`EN_TENANTS`, and the same binary served it no slower in tenant mode than in legacy mode.
The raw results are under `en-server/loadbench/results/` (`g1-paired.json`,
`g2-g5-paired.json`, `g1-final.json`).

## Servant API

`en-servant` exposes these endpoints:

| Method | Path | Request type | Response type |
| --- | --- | --- | --- |
| `POST` | `/v1/relationships` | `WriteTuplesRequestWire` | `WriteTuplesResponseWire` |
| `POST` | `/v1/relationships/delete` | `DeleteTuplesRequestWire` | `WriteTuplesResponseWire` |
| `POST` | `/v1/check` | `CheckRequestWire` | `CheckResponseWire` |
| `POST` | `/v1/batch-check` | `BatchCheckRequestWire` | `BatchCheckResponseWire` |
| `POST` | `/v1/lookup` | `LookupRequestWire` | `LookupPageWire` |
| `POST` | `/v1/expand` | `ExpandRequestWire` | `ExpandTreeWire` |

Deletion is a `POST` to `/v1/relationships/delete` rather than a `DELETE` carrying
a request body, because HTTP intermediaries are permitted to drop a `DELETE` body.

### API versioning

The wire contract is versioned by path, and `/v1` is current. The JSON encodings
are hand-written and stable: every sum type carries a named string discriminator
rather than a Haskell constructor name.

| Type | Discriminator | Values |
| --- | --- | --- |
| subject | `kind` | `id`, `set`, `wildcard` |
| consistency | `mode` | `minimizeLatency`, `fullyConsistent`, `atLeastAsFresh`, `atExactSnapshot` |
| decision | `result` | `allowed`, `denied`, `conditional` |
| page state | `status` | `exhausted`, `hasMore`, `truncated` |
| caveat value | `type` | `text`, `bool`, `integer`, `timestamp`, `enum` |
| expand node | `kind` | `subject`, `userset`, `caveated` |

An unrecognized discriminator value is rejected with `400 malformed_request_body`;
it never falls through to a default.

**This was a one-time breaking change.** Earlier builds served the same operations
on unversioned paths (`POST /tuples`, `DELETE /tuples`, `POST /check`, …) with
aeson's generic sum encoding, so a subject was written `{"tag":"SubjectIdWire",
"contents":{…}}` and a decision read back as `{"tag":"AllowedWire"}`. Those paths
now return `404`. Future breaking changes ship as `/v2` served alongside `/v1`,
rather than mutating an existing operation.

A worked exchange, writing a tuple and then checking against the token it returns:

```shell
curl -sS -X POST localhost:8080/v1/relationships \
  -H 'Authorization: Bearer a-long-random-write-secret' \
  -H 'content-type: application/json' \
  -d '{"tuples":[{"object":{"objectType":"space","objectId":"project-x"},
                  "relation":"viewer",
                  "subject":{"kind":"id","objectType":"user","objectId":"alice"},
                  "caveat":null}]}'
# {"token":"en1.…"}

curl -sS -X POST localhost:8080/v1/check \
  -H 'Authorization: Bearer a-long-random-read-secret' \
  -H 'content-type: application/json' \
  -d '{"consistency":{"mode":"atLeastAsFresh","token":"en1.…"},
       "context":{"values":{}},
       "subject":{"kind":"id","objectType":"user","objectId":"alice"},
       "permission":"view",
       "object":{"objectType":"space","objectId":"project-x"}}'
# {"decision":{"result":"allowed"}}
```

### Machine-readable description

`GET /v1/openapi.json` serves an OpenAPI 3.1 document describing every operation, its
request and response schemas, and its error responses. It requires an API key like other
protected endpoints. `components.securitySchemes` lists `bearerAuth` and `apiKeyAuth`.
`paths` contains the authorization operations and both public probe routes,
`/health/live` and `/health/ready`.

```shell
curl -sS -H "Authorization: Bearer $EN_API_KEY" localhost:8080/v1/openapi.json \
  | jq -r '.paths | keys[]'
```

Each operation documents `200`, `400`, `422`, and `503`. Those statuses are not
hand-written prose: they are response alternatives of the operation's type in
`En.Servant.API`, so the document cannot drift from what the server returns.

### Error responses

Every error — engine, validation, body-decode, or authentication — is one JSON object:

```json
{"code": "invalid_consistency_token", "message": "…", "retryable": false}
```

Branch on `code`, which is stable. Never branch on `message`, which is prose and may
change. `retryable` is the whole retry policy: it is `true` only for `store_error` and
`rate_limited`.

| Status | `code` | Meaning |
| --- | --- | --- |
| `400` | `unknown_relation` | The permission or relation is not in the active schema |
| `400` | `schema_violation` | A written tuple names a type, relation, subject or caveat the active schema cannot interpret |
| `400` | `missing_caveat_context` | A caveat needed context the request did not supply |
| `400` | `invalid_consistency_token` | The token is malformed or outside the GC window |
| `400` | `invalid_request` | A field failed validation (e.g. an empty `relation`) |
| `400` | `batch_too_large` | The batch exceeded the configured maximum |
| `400` | `malformed_request_body` | The body was not valid JSON, or a discriminator was unrecognized |
| `401` | `unauthenticated` | Missing, malformed, unknown, or conflicting API key |
| `403` | `permission_denied` | A read-only key attempted a write |
| `404` | `not_found` | No such endpoint |
| `412` | `write_precondition_failed` | A write precondition did not hold; nothing was written |
| `422` | `resolution_limit_exceeded` | The traversal exceeded its depth or breadth bound |
| `429` | `rate_limited` | The caller exhausted its token bucket. **Retryable** |
| `503` | `store_error` | The tuple store failed. **Retryable** |

`412` is not retryable as-is. The caller read some state, decided on it, and by the time
the write ran that state was gone; re-issuing the identical request fails identically.
Re-read, re-decide, then re-issue.

### Write preconditions

`POST /v1/relationships` and `POST /v1/relationships/delete` both accept an optional
`preconditions` array. `POST /v1/relationships` also accepts an optional `deletes`
array, so one request can remove grants and add grants atomically under one token.
Omitting these fields behaves exactly as before they existed.

```json
{
  "tuples": [ ... ],
  "deletes": [ ... ],
  "preconditions": [
    { "kind": "mustExist",
      "filter": {
        "objectType": "space", "objectId": "project-x",
        "relation": "member",
        "subjectType": "user", "subjectId": "alice",
        "subjectRelation": {"match": "none"}
      } }
  ]
}
```

`kind` is `mustExist` or `mustNotExist`. In `filter`, only `objectType` is required;
each omitted field matches anything. `subjectRelation` is `{"match":"any"}` (the
default when omitted), `{"match":"none"}` for a subject carrying no relation, or
`{"match":"exact","relation":"..."}` for a userset. Naming one specific grant means
`none` or `exact` — `space:x#member@user:alice` and `space:x#member@user:alice#admin`
are different grants that can both be live.

Preconditions are checked inside the write transaction, before any change is applied,
and must-exist locks the row it matches. Two administrators issuing conflicting guarded
writes therefore serialize: exactly one succeeds, and the other receives `412`.

A `503 store_error` never carries the underlying SQL or bound parameters; those go to
the server's stderr for the operator. A PostgreSQL restart surfaces as a short burst of
retryable `503`s (see "Connection pooling" above) rather than as a server that must be
restarted.

Two responses fall outside the envelope, because Servant raises them before any handler
runs and before the error formatter is reached: `405 Method Not Allowed` (wrong verb for
a real path) and `415 Unsupported Media Type` (a `Content-Type` other than
`application/json`). Both have empty bodies. Each means the client is calling the API
incorrectly, not that a runtime condition occurred.

The typed Haskell client in `en-client` is derived from the same Servant API type,
so it tracks this surface automatically. Point its `BaseUrl` at the host root; the
`/v1` prefix lives in the API type, not the base URL. Every operation returns an
`EnResult`, so engine faults arrive as values to pattern-match rather than as an opaque
`ClientError`:

```haskell
result <- runClientM (enClient.check request) clientEnv
case result of
    Right (EnOk response) -> useDecision response.decision
    Right (EnUnavailable envelope) | envelope.retryable -> retryLater
    Right (EnClientError envelope) -> reportBug envelope.code
    Right other -> reportBug (Text.pack (show other))
    Left transportError -> reportTransport transportError
```

```haskell
import En.Client
import Servant.Client (ClientM)

runCheck :: CheckRequestWire -> ClientM CheckResponseWire
runCheck request =
    enClient.check request
```

### Lookup deadlines and batch size

`POST /v1/lookup` accepts an optional `deadlineMillis`. The **server** owns the ceiling:
a request above `EN_LOOKUP_DEADLINE_MAX_MS` is clamped down to it, not rejected, so a
client asking for more time than it can have still gets an answer. Omitting the field
uses `EN_LOOKUP_DEADLINE_DEFAULT_MS`.

When the budget elapses before the result set is drained, the page comes back with
`"status": "truncated"` and a cursor, rather than the `"hasMore"` a well-budgeted
request would get. Both carry a cursor; `truncated` means "resume soon", `hasMore` means
"resume at your leisure".

`batch-check` rejects a batch larger than `EN_MAX_BATCH_SIZE` with
`400 batch_too_large`.

## Authorization helper for host routes

`requirePermission` is a **handler helper**, not a Servant combinator: it is invoked by
call discipline inside a handler, and a handler that never calls it is never gated. It
fails closed when it is called.

```haskell
requirePermission
    authorizationEnv
    consistency
    context
    subject
    (RelationName "view")
    object
```

It returns `()` on `Allowed` and throws a `403` with code `permission_denied` on
`Denied` or `Conditional`. Engine errors are thrown as the same envelope and status
that the en endpoints return them with — `400`, `422`, or `503` — not as a blanket
`500`.

## Operational guidance

- Never expose `en-server` on a plaintext network. Terminate TLS at a reverse
  proxy or set `EN_TLS_CERT_FILE`/`EN_TLS_KEY_FILE`.
- Keys are read at startup, so rotating or revoking one requires a restart. Give
  each caller its own named key so a single revocation does not disrupt others.
- Grant `EN_API_KEYS_READ_ONLY` to every caller that only asks questions; reserve
  read-write keys for the services that write relationships.
- Compile and validate the active schema during startup.
- Keep `datastoreId` stable for a PostgreSQL datastore. Changing it invalidates
  existing consistency tokens.
- Changing the schema changes `schemaHash`; old tokens from another schema hash
  are rejected.
- Point liveness at `/health/live` and readiness at `/health/ready`; never point liveness at
  a database-dependent probe.
- Send `SIGTERM` to deploy. Give the process at least 30 seconds to drain before
  `SIGKILL`, matching the shutdown cap.
- Leave background maintenance enabled. Watch the `reaped` and `pruned` counts in its
  log line: a `reaped` that stays at the batch size every pass means the backlog is
  growing faster than the interval drains it, so shorten the interval or raise the
  batch size.
- Monitor `check` and `lookup` latency, from `/metrics` or from the `duration_ms`
  field of the request log. Once adopted, `en` is on the read path for protected
  list and object endpoints.
- Prefer `MinimizeLatency` and `AtLeastAsFresh` for request traffic; use
  `FullyConsistent` sparingly.
- Treat lookup and expand cursors as opaque.
- Keep relation tuples low-cardinality and slow-changing. Store high-volume
  domain facts in the owning service and use `lookup` to produce small filter
  sets.
