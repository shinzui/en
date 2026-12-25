---
id: 81
slug: measure-en-server-by-operation-and-permission
title: "Measure en-server by operation and permission"
kind: exec-plan
created_at: 2026-12-25T22:39:11Z
intention: "intention_01maqnjd1jemf91fk34z05rrrx"
master_plan: "docs/masterplans/13-make-en-decisions-explainable-and-measurable.md"
provenance:
  created_by:
    model: "claude-opus-5-6"
    harness: "claude-code"
    at: 2026-12-25T22:39:11Z
---

# Measure en-server by operation and permission

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

An operator who suspects En is slow can today compute only a mean latency per HTTP path from
`/metrics`. With OpenTelemetry enabled, the web instrumentation also exports
`http.server.request.duration` per route over OTLP, but that needs a collector, its smallest bucket is
5 ms, and it names no permission. A mean
hides the slow tail, four operations share the label `other`, and nothing says which permission is
expensive or whether the time went to PostgreSQL.

After this plan, `GET /metrics` supports percentiles for every operation and, for checks and
lookups, for each object type and permission. With OpenTelemetry enabled, a request's trace shows
each store read with its duration and row count. An operator can go from "p99 is high" to "it is
`view` on `document`" to "it reads 40,000 rows of `document#viewer`".


## Progress

- [ ] Milestone 1: every served route has its own `path` label, and request durations are a
      Prometheus histogram.
- [ ] Milestone 2: checks and lookups are measured by object type and permission.
- [ ] Milestone 3: traces contain one child span per real store read, and nothing changes when
      telemetry is disabled.
- [ ] Milestone 4: the A/B gate passes, and guides and an ADR record the metric and span contract.


## Surprises & Discoveries

- Found while planning: `mori://shinzui/hasql-opentelemetry` requires `hs-opentelemetry-api` below
  0.4, while `en-server` uses 1.0. Database spans cannot come from it yet.


## Decision Log

- Decision: Keep the hand-written Prometheus renderer and add histograms to it.
  Rationale: a histogram is a fixed array of counters. The renderer already handles per-tenant
  merging, which a client library's global registry would complicate.
  Date: 2026-12-25
- Decision: Turn `en_http_request_duration_seconds` into a histogram under its existing name.
  Rationale: a histogram exposes `_sum` and `_count` samples with the names and labels scraped
  today, so existing mean-latency queries continue to work. Only the `# TYPE` line and the new
  `_bucket` samples differ.
  Date: 2026-12-25
- Decision: Label by object type and permission only when the active schema defines the pair, and
  otherwise use `unknown`.
  Rationale: callers choose these strings. Unchecked, any key holder could create unlimited time
  series.
  Date: 2026-12-25
- Decision: Trace the `TupleStore` effect rather than database sessions.
  Rationale: a session is opaque, so its span could not name what was read. A store operation
  knows its type, relation and row count.
  Date: 2026-12-25
- Decision: Leave `batch-check` measured only as an HTTP operation.
  Rationale: its handler calls `En.Check.checkMany` directly, and one batch mixes permissions.
  Attributing its time needs an engine change this plan does not otherwise require.
  Date: 2026-12-25


## Outcomes & Retrospective

(To be filled during and after implementation.)


## Context and Orientation

`en-server` is the standalone HTTP service. The files involved are all in `en-server/app/`:

- `Metrics.hs` holds the metrics. `metricsMiddleware` wraps every request and adds its duration to a
  map keyed by path group and status class. `pathGroup` and `knownPaths` choose the label.
  `knownPaths` lacks `lookup-subjects`, `watch`, `grants` and `schema`. `render` prints the
  Prometheus text format, in which every sample of a metric **family** must be contiguous and the
  family declared once, even across tenants.
- `Tenant.hs` builds a **tenant stack**: the pool, caches and `Env` for one database. A server
  without tenants has exactly one. `buildRuntime` defines `checkOperation`,
  `lookupWithDeadlineOperation` and `lookupSubjectsWithDeadlineOperation`, and `runAppIO`, which
  layers the PostgreSQL store, the optional tuple-read cache and the consistency store.
- `Telemetry.hs` owns the OpenTelemetry lifecycle. `withTelemetry` supplies a tracer provider when
  `EN_TELEMETRY_ENABLED` is true, and `Nothing` otherwise.
- `Observability.hs` writes request logs and sets the `en.tenant` span attribute.
- `en-server/test/MiddlewareSpec.hs` tests metric output and shows how to capture spans with an
  in-memory processor.

A **histogram** here is a set of cumulative counters, one per upper bound (**bucket**), from which
Prometheus estimates percentiles. A **span** is one timed operation within a trace.

Constraints from existing decisions:

- [ADR 5](../adr/0005-telemetry-configuration-and-provider-lifetimes-belong-to-the-standalone-host.md):
  only `en-server` owns telemetry; `en-core`, `en-postgres` and `en-servant` get no tracer.
- [ADR 9](../adr/0009-tenancy-is-a-property-of-the-standalone-host.md): each tenant has its own
  metrics registry, and it outlives a stack rebuilt after a storage failure.
- [ADR 11](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md):
  this plan changes the request path, so it must pass the A/B gate.
- `docs/user/service-and-operations.md` promises that authorization subjects and objects do not
  enter request logs. Metrics and spans must keep the same promise: **types and relation names
  only, never object or subject ids.**


## Plan of Work

### Milestone 1: complete paths and real percentiles

Before editing, record the commit and build the baseline binary for the gate (see Concrete Steps).

Add the missing labels, including `explain-check` from
`docs/plans/80-serve-check-explanations-over-http-the-client-and-the-command-line.md` if that plan
has landed. Add a test that reads every path from the generated OpenAPI document and fails if any
maps to `other`, so the set cannot fall behind again. Existing label values do not change;
requests previously counted under `other` move to their own label, which belongs in the commit body.

Replace the sum-and-count record with a histogram: a strict count per bucket plus the sum. Use upper
bounds in seconds of 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5
and `+Inf`. Checks are often under a millisecond and lookups can take seconds. Durations stay
exact in the sum; only buckets round.

Accept when a scripted set of durations renders the expected cumulative buckets, `_count` equals
the `+Inf` bucket, and the existing tenant tests pass.

### Milestone 2: which permission is slow

Add two families:

| Metric | Type | Labels |
| --- | --- | --- |
| `en_engine_duration_seconds` | histogram | `operation`, `object_type`, `permission` |
| `en_engine_results_total` | counter | `operation`, `object_type`, `permission`, `result` |

`operation` is `check`, `lookup` or `lookup_subjects`. For checks `result` is `allowed`, `denied`,
`conditional` or `error`; for lookups it is `ok` or `error`. Time spent minting a grant counts
as a `check`, because it runs one.

Record them by wrapping the three operations where `buildRuntime` puts them into the `Env`, so
`en-servant` is untouched. Today both callers of `newMetrics` in `Tenant.hs` run after `buildRuntime`
(`legacyApplication` and `openSlot`). Create the registry first and pass it into `buildRuntime`,
including the call that rebuilds a stack after a storage failure, which must reuse the slot's
existing registry. Record failures as `error` and
rethrow them unchanged. Resolve labels against the `ReachabilityGraph` each operation receives; a
reload can then add permissions without a restart. `LookupRequest` names the object type
directly, and `LookupSubjectsRequest` through its object.

Accept when a check of a defined permission appears under its own labels, a check of an invented
permission appears as `unknown`, and two tenants' samples stay separate.

### Milestone 3: where the time goes

Add `en-server/app/Tracing.hs` with `tracedTupleStore`, an interposer following
`en-core/src/En/Effect/CachedTupleStore.hs`. It wraps the three reads the engine issues in client
spans named `en.store.probe`, `en.store.read_relation` and `en.store.read_reverse`, with attributes
`db.system.name`, `en.object_type`, `en.relation` and `en.rows`. Place it between the PostgreSQL
interpreter and the tuple-read cache in `runAppIO`, so a cache hit produces no span.

Also set `en.object_type`, `en.permission` and `en.result` on the server span from Milestone 2's
wrapper. Pass a `Maybe Tracer` from `withTelemetry` to the stack builder. With `Nothing`, do not
install the interposer at all, so the disabled path runs the same code as today.

Accept with an in-memory span processor: one check over PostgreSQL yields store spans that are
children of the server span; a repeated check with the tuple-read cache enabled yields none; and
no attribute contains an object or subject id.

### Milestone 4: gate and documentation

Run the A/B gate with telemetry disabled, the default. If a workload regresses, reduce the cost
rather than the tolerance; the likely causes are contention on one `IORef` and label construction
per request. Keep the result file under `en-server/loadbench/results/`.

Rewrite "Metrics" and "OpenTelemetry" in `docs/user/service-and-operations.md`, removing the
statements that there are no histograms. In `docs/user/production-deployment-and-performance.md`, add
a short "Finding a slow permission" procedure with example Prometheus queries, ending with
`en-server explain` if plan 80 has landed. Record an ADR for the label and attribute rules.


## Concrete Steps

From the repository root, inside the development shell. First, before any edit:

```bash
en-server/loadbench/build-baseline.sh "$(git rev-parse HEAD)"
```

During the work:

```bash
cabal build en-server
cabal test en-server-middleware-test en-server-config-tests en-server-tenant-tests
just loadbench-smoke
nix fmt
```

For the gate, copy the finished candidate binary to a fixed path first, so a rebuild cannot replace
it during the run, then:

```bash
cp "$(cabal list-bin en-server:exe:en-server)" .dev/loadbench/en-server-candidate
just loadbench-ab .dev/loadbench/en-server-baseline .dev/loadbench/en-server-candidate
```

ADR 11 records that a full gate takes about 20 minutes. Expect `RESULT: PASS`. ADR 11 also explains
why `schema-read` must be judged by the sequential design.

Inspect the output of a local server with:

```bash
curl -sS -H "Authorization: Bearer $EN_API_KEY" localhost:8080/metrics | grep en_engine
```

Use the trailers `MasterPlan:`, `ExecPlan:` and
`Intention: intention_01maqnjd1jemf91fk34z05rrrx` on every commit.


## Validation and Acceptance

- Every documented route appears in metrics under a label other than `other`.
- This query returns a value per permission once Prometheus scrapes the server:

  ```text
  histogram_quantile(0.99,
    sum by (le, object_type, permission)
      (rate(en_engine_duration_seconds_bucket{operation="check"}[5m])))
  ```

- Requests naming thousands of invented permissions add at most one label pair per operation.
- A trace of a nested check shows its store reads beneath the server span.
- No metric label or span attribute contains an object or subject id.
- The A/B gate passes with telemetry disabled.


## Idempotence and Recovery

Metrics are in memory and reset on restart. The benchmark creates and removes its own temporary
databases, so it can be rerun. Each milestone can be reverted on its own. If the gate fails for
Milestone 2 only, Milestones 1 and 3 can ship while it is reworked.


## Interfaces and Dependencies

No prerequisite plan. `en-server` already depends on `hs-opentelemetry-api` 1.0, whose
`OpenTelemetry.Trace.Core` provides `inSpan''`, `addAttribute` and `makeTracer`. Confirm the versions
and signatures in the source located by `mori registry show iand675/hs-opentelemetry --full`.

The metric names, labels and buckets above are the contract other tools rely on, including
`mori://shinzui/en-ui`, which reads `/metrics` for its health page, and
`mori://shinzui/kikan-en/okf/improvement-requests/concepts/IR-14`, which asks a second host to serve
the same families.
