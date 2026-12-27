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
  revisions:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-26T05:03:25Z
      mode: "update"
      note: "Consume Plan 83 metrics and keep tracing and final integration verification here"
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-26T05:50:15Z
      mode: "update"
      note: "Compare traced and untraced operation costs and preserve a pre-initiative reference"
    - model: "gpt-6.2-sol"
      harness: "codex-cli"
      at: 2026-12-26T15:26:43Z
      mode: "implement"
      note: "Implement store tracing while the preserved metrics comparison runs"
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-27T02:56:28Z
      mode: "implement"
      note: "Measure strict capture and sharing operation labels between metrics and request spans"
---

# Measure en-server by operation and permission

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

[Plan 83](83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md) supplies
request and engine histograms through the optional `en-metrics` library. They identify
a slow operation and permission. An operator still needs to see where the time goes.

After this plan, with OpenTelemetry enabled, a request's trace shows
each store read with its duration and row count. An operator can go from "p99 is high" to "it is
`view` on `document`" to "it reads 40,000 rows of `document#viewer`".


## Progress

- [x] Milestone 1. Verify HTTP route histograms from Plan 83 on the current server.
- [x] Milestone 2. Verify per-permission measurements and tenant isolation before tracing.
- [x] (2026-12-27) Milestone 3. Traces contain one child span per real store read, and nothing changes when
      telemetry is disabled.
- [x] (2026-12-27) Milestone 4. The server passes with telemetry off and on. Guides and an ADR
      record the metric and span contract.

The two metrics suites, Servant suite and three server suites passed. The
in-memory processor exercised all three span types against real PostgreSQL and
verified that cached reads add no spans. An invalid PostgreSQL snapshot returned
the same error with either stack. The trace recorded only the fixed failure
status, with no exception event or row count. The standalone server passed a nested
check after tenant recovery with the same result and cache accounting as the
same binary with telemetry disabled on that database.
The frozen server passed the upgrade test from `09a7d6b` and all 20 Hurl requests
with telemetry enabled. Its OTLP output confirmed the `ok` result on both lookup
routes and `unknown` labels with `error` for a check of an undefined permission.
The first [telemetry-enabled comparison](../../en-server/loadbench/results/mp13-tracing-before-on-paired.json)
of `9873777` and `0fc784b` completed three measured single-store rounds with zero
request errors. Throughput regressed for direct checks (−6.4%), nested checks
(−10.8%), lookup (−11.8%) and last-key checks (−6.8%). The collector accepted and
exported 5,817,197 spans by its final-round snapshot with zero refused spans.
That first run left the performance gate open.

The revised interposer captures the recording request's parent context once per
store run and creates direct child spans without installing them as the current
context. The PostgreSQL span tests and live tenant recovery proof passed again.

Short three-round probes at 32 threads used four measured seconds per workload.
The [metrics-only candidate](../../en-server/loadbench/results/mp13-tracing-metrics-control.json)
passed against `9873777` with OpenTelemetry enabled. The [parent-context change](../../en-server/loadbench/results/mp13-tracing-leaf-control.json)
still regressed nested checks by 9.4% and lookup by 10.1%. [Constructing the spans
with completed row counts](../../en-server/loadbench/results/mp13-tracing-completed-control.json)
did not eliminate the regression. These probes isolate the cost to store tracing.

A [bounded background publisher](../../en-server/loadbench/results/mp13-tracing-publisher-control.json)
preserved span parenting, results and cache behavior in the live recovery test.
It still regressed direct checks by 8.3%, nested checks by 10.2%, lookup by
7.6% and last-key checks by 7.1%. The experiment was removed.

The full [isolated comparison](../../en-server/loadbench/results/mp13-tracing-before-on-isolated-paired.json)
of `ccf81b7` against `9873777` ran without competing benchmark processes and
confirmed the throughput regression. Nested checks were 15.8% slower and lookup
was 13.7% slower. Direct checks, cached checks and last-key checks also exceeded
the 3% tolerance. Lookup and cached-check p99 increased past 10%. The comparison
recorded zero request errors and the collector refused no spans. Following this
plan's recovery rule, the store-tracing runtime changes were reverted. The
verified tracing implementation and its tests remain at `ccf81b7`.
[Tracing performance and collector configuration](../../en-server/loadbench/results/mp13-tracing-performance.md)

After the rollback, the runtime source matched `cb549fa`, the accepted metrics
candidate. Both metrics suites, the Servant suite and all three server suites passed.

The [store-tracing CPU profile](../../en-server/loadbench/results/mp13-tracing-profile.md)
completed on 2026-12-26. Protobuf conversion and encoding were the largest
measured cost for nested checks. Recording spans and batching them made up
most of the additional lookup CPU time. Store tracing stayed rolled back during the following trials.

The [optimization trials](../../en-server/loadbench/results/mp13-tracing-optimization.md)
confirmed separate lookup costs for span recording and batching. A faster
Protobuf encoder recovered much of the lost nested-check throughput, and the
direct PostgreSQL tracing hook preserved the trace contract in the fixture
tests. Both prototypes still missed the 3% throughput tolerance against
`9873777` in short nested-check and lookup comparisons.

The [compact store-span probe](../../en-server/loadbench/results/mp13-compact-store-spans.md)
batched completed read records and encoded them directly. It preserved the trace
contract in PostgreSQL tests and brought nested-check throughput within 3% of
`9873777` in the short paired probe. Lookup stayed 8.4% below that reference,
so the rollback stayed in place.

The [capture follow-up](../../en-server/loadbench/results/mp13-store-span-capture.md)
isolated lookup's timing, request-local records, and shared queue. Recording
inside the PostgreSQL I/O action did not improve throughput. Evaluating the
row count before enqueue improved the compact lookup path by 3.3%, but lookup
remained 5.0% below `9873777`.

The [two-workload probe](../../en-server/loadbench/results/mp13-operation-label-reuse.md)
measured label reuse in isolation, then with strict records. The combined build
missed the threshold until it also encoded log lines before taking the write
lock. The last medians were −2.32% on nested checks and −2.97% on lookup.

The frozen candidate `5279ef2` passed both metrics suites, Servant, all three
server suites, the upgrade from `09a7d6b`, the seven-workload smoke check and
20 Hurl requests. After tenant recovery, the first check produced three
correctly parented store spans and the repeat produced none. The two engine
observations, decisions and cache totals matched expectations. The [nine full comparisons](../../en-server/loadbench/results/mp13-shared-performance.md)
passed against `09a7d6b`. Against `9873777`, the two-tenant cached check lost
3.04% with telemetry off and lookup lost 3.86% and 3.31% with telemetry on.
No governing p99 comparison required a recheck. The runtime stayed rolled back.

The [reverse read projection](../../en-server/loadbench/results/mp13-projected-performance.md)
in `49be156` passed both configurations against `9873777`. Against `09a7d6b`,
two-tenant cached checks missed the threshold with a 3.16% loss. That build
stayed in the detached worktree.

On 2026-12-27, `62614e6` passed the [combined gate](../../en-server/loadbench/results/mp13-codec-performance.md)
after processing consistency tokens directly as text. The frozen build passed
the core, PostgreSQL, metrics, Servant and server suites, seven smoke workloads,
20 Hurl requests, the live tenant and sampling checks and the
[explanation and metrics check](../../en-server/loadbench/results/mp13-codec-integration.json).
The tested runtime was merged unchanged in `f6762c7`.

## Surprises & Discoveries

- Even a cached decision needs a consistency token and a grant generation
  read. Parsing decimal fields directly and copying ordinary text in runs
  preserves the wire representation and avoids per-character allocation.
- Reverse reads constrain both object type and relation. Those columns can
  come from the query arguments on every returned row.

- Sharing the labels improved lookup by 2.63% with only request spans.
  The direct comparison including store spans still lost 4.49% on lookup.
  The separate pair ratios cannot predict cumulative throughput.
- Found while planning: `mori://shinzui/hasql-opentelemetry` requires `hs-opentelemetry-api` below
  0.4, while `en-server` uses 1.0. Database spans cannot come from it yet.
- The OpenTelemetry span helper records a caught exception's message by default.
  Store read spans record a fixed error status without an exception event because
  a store error may include private query values.


## Decision Log

- On 2026-12-27, keep the shared metrics callback and the default OTLP
  store publisher in the standalone host. Strict completed records let the
  publisher queue timestamps, schema labels and row counts without retaining
  tuples. Use SDK spans when the host cannot infer sampling or attribute
  limits from the defaults. Keep the same tests for both encodings.

- On 2026-12-26 the owner approved starting tracing after Plan 83's functional
  milestones while its performance comparison runs. Both plans must pass their
  performance gates before this plan is accepted.
- Decision: Verify Plan 83's metrics here and add tracing only in the standalone host.
  Rationale: [IR-3](../improvement-requests/publish-the-metrics-code-as-a-library-other-hosts-can-use.md)
  requires embedding hosts to share the Prometheus implementation.
  Date: 2026-12-26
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

The [final comparison](../../en-server/loadbench/results/mp13-codec-performance.md)
passed both paired modes and sequential schema read for all three configurations
with zero errors. Against `9873777` with telemetry enabled, single-store and
two-tenant lookup gained 14.30% and 13.21%, while nested checks lost 0.56%
and 0.76%. No governing p99 row required a recheck. The report retains the
other sequential flags. [FRIC-12](../friction-log/12-offline-comparison-build-changed-its-dependency-selection.md)
was accepted. The offline build reused the original dependency selection
through a command-line constraint without changing package bounds.

The [live trace evidence](../../en-server/loadbench/results/mp13-tracing-integration.json)
shows a PostgreSQL probe, relation read and reverse read on a nested request
after the tenant recovered. The matching repeat hit the tuple cache three
times. Both requests returned the same authorization result and cache totals
as the run with telemetry disabled. [ADR 15](../adr/0015-metric-registries-belong-to-the-host.md)
and the [operator guide](../user/service-and-operations.md#opentelemetry) describe
the span attributes.


## Context and Orientation

`en-server` is the standalone HTTP service. Plan 83 supplies the shared metrics library.

- `en-metrics/src/En/Metrics.hs` holds the host-created registry, path classifier, HTTP
  middleware, scrape renderer and `instrumentEnv` wrapper. A metric family is a group
  of samples with a common name. All tenants share one declaration per family.
- `en-server/app/Tenant.hs` builds a **tenant stack**: the pool, caches and `Env` for one database. A server
  without tenants has exactly one. `buildRuntime` defines `checkOperation`,
  `lookupWithDeadlineOperation` and `lookupSubjectsWithDeadlineOperation`, and `runAppIO`, which
  layers the PostgreSQL store, the optional tuple-read cache and the consistency store.
- `en-server/app/Telemetry.hs` owns the OpenTelemetry lifecycle. `withTelemetry` supplies a tracer provider when
  `EN_TELEMETRY_ENABLED` is true, and `Nothing` otherwise.
- `en-server/app/Tracing.hs` records reads below the tuple cache. The default
  OTLP path uses `StorePublisher.hs`, `TraceEncoding.hs` and `TraceTransport.hs`.
  `en-server/test/TracingSpec.hs` compares the encodings and checks parentage,
  caching and failure attributes against PostgreSQL.
- `en-server/app/Observability.hs` writes request logs and sets the `en.tenant` span attribute.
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

### Milestone 1. Verify the route histograms

Check the acceptance evidence in [Plan 83](83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md)
and run the consumer and server suites below before and after the tracing changes.
That plan implements both milestones. Keep one recorder and renderer in `en-metrics`.
The route test covers all OpenAPI paths, including `explain-check` if present.
Request counts keep their path and status labels. Duration histograms preserve
`_sum` and `_count`, and `_count` equals the cumulative `+Inf` bucket.

### Milestone 2. Verify the operation measurements

The wrapper measures `check`, `lookup` and `lookup_subjects` in
`en_engine_duration_seconds` by `operation`, `object_type` and `permission`.
`en_engine_results_total` adds `result` with `allowed`, `denied`, `conditional`
or `error` for checks and `ok` or `error` for lookups. A grant uses a check.
The supplied graph determines the label pair on every call, including after reload.
An undefined pair yields two `unknown` labels. Failures propagate unchanged.
Require separate tenant samples, including after stack recovery. If this proof fails,
fix the shared implementation before adding spans.

### Milestone 3: where the time goes

Add `en-server/app/Tracing.hs` with `tracedTupleStore`, an interposer following
`en-core/src/En/Effect/CachedTupleStore.hs`. It wraps the three reads the engine issues in client
spans named `en.store.probe`, `en.store.read_relation` and `en.store.read_reverse`, with attributes
`db.system.name`, `en.object_type`, `en.relation` and `en.rows`. Place it between the PostgreSQL
interpreter and the tuple-read cache in `runAppIO`, so a cache hit produces no span.

For the default OTLP path, use `runTupleStorePostgresObserved` at the same
boundary to capture each completed read with its request parent. End the timer
before counting rows and force the count before enqueueing the record.

Set `en.object_type`, `en.permission` and `en.result` on the server span in the
host callback to `En.Metrics.instrumentEnvWith`. Never count an operation
twice or install OpenTelemetry in the library. In `en-server/app/Main.hs` bring
stack and slot construction inside `withTelemetry` so a `Maybe StoreTracing` can reach
each stack builder, including recovery. With `Nothing`, omit the tracing wrapper
and interposer entirely. Select the untraced stack at construction and recovery so
no read checks a flag, consults a tracer, counts rows or constructs attributes for
tracing. The metrics wrapper remains active. With tracing enabled, use the result
already returned by each store call. Never fetch more data for a span.

Accept with an in-memory span processor: one check over PostgreSQL yields store spans that are
children of the server span; a repeated check with the tuple-read cache enabled yields none; and
no attribute contains an object or subject id. Compare the underlying read counts
and cache hits for the same requests on untraced and traced stacks. Require identical
counts and decisions, including after a tenant recovers.

### Milestone 4: gate and documentation

Run the default and enabled comparisons below. Preserve the settings and data
under `en-server/loadbench/results/`. Investigate contention, repeated label lookups
and per-read attribute allocation on a slowdown. Keep the sampling policy fixed.

Update the OpenTelemetry section of `docs/user/service-and-operations.md`. Extend
the slow-permission procedure in `docs/user/production-deployment-and-performance.md`
with store spans and `en-server explain` if Plan 80 has landed. Extend Plan 83's
metrics ADR with the span attribute rules.


## Concrete Steps

From the repository root, inside the development shell. Preserve the
ADR 11 binary from Plan 83. Record the candidate revision separately.

```bash
test -x .dev/loadbench/en-server-baseline || en-server/loadbench/build-baseline.sh 09a7d6b
test "$(cat .dev/loadbench/baseline.sha)" = "$(git rev-parse 09a7d6b)"
```

During the work:

```bash
cabal build en-server
cabal test en-metrics-tests en-metrics-histogram-tests
cabal test en-server-middleware-test en-server-config-tests en-server-tenant-tests
just loadbench-smoke
nix fmt
```

Set `run=store-tracing` and follow [ADR 11's gate](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md#running-the-gate)
against `09a7d6b` with telemetry disabled. Keep Plan 83's histograms and operation
wrapper active. Reuse those exact candidate and load generator copies below.

### Performance with OpenTelemetry

Compare against `9873777`, which already exports request spans and includes the
server changes that landed since ADR 11. Build this extra reference once in a
clean detached worktree using the same development shell and build settings.
Keep it separate from the ADR 11 baseline. On reuse set `reference` to the same path and
verify its saved revision. Stop on any error or mismatch.

```bash
reference=$PWD/.dev/loadbench/en-server-before-mp13
source_dir=.dev/loadbench/before-mp13
(
  set -e
  git worktree add --detach "$source_dir" 9873777
  cd "$source_dir"
  cabal build en-server:exe:en-server
  cp "$(cabal list-bin en-server:exe:en-server)" "$reference"
  git rev-parse HEAD > "$reference.sha"
  cd - >/dev/null
  git worktree remove "$source_dir"
)
test "$(cat "$reference.sha")" = "$(git rev-parse 9873777)"
```

For the combined MasterPlan gate, first repeat the three ADR 11 benchmark commands
with this reference, `out=en-server/loadbench/results/$run-before-off` and the
setting `--server-env EN_TELEMETRY_ENABLED=false`. Omit `--legacy-tuple-indexes`
for all comparisons against `9873777`, which already uses the current indexes.
For this milestone and the combined gate, repeat the
three commands with the following settings. Keep `reference` pointed at the extra
binary. Use a local collector with capacity for both servers as described in
[OpenTelemetry](../user/service-and-operations.md#opentelemetry). The benchmark
starts each server with a minimal environment, so pass these settings explicitly.

```bash
out=en-server/loadbench/results/$run-before-on
settings=(--server-env EN_TELEMETRY_ENABLED=true
          --server-env OTEL_SERVICE_NAME=en
          --server-env OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318
          --server-env OTEL_SEMCONV_STABILITY_OPT_IN=http)
```

Verify the collector receives server spans from both builds and store spans
from the candidate. An absent or overloaded collector invalidates the comparison.
Record its configuration and the workload results. Reuse this evidence at final
integration only if the measured builds and settings are unchanged.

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
- With telemetry off and again with it on, require zero errors, passing paired
  comparisons in single-store and two-tenant modes and a passing sequential
  `schema-read` row. Record both revisions, throughput and latency percentiles.
  Keep the milestone open if either configuration regresses. At final integration
  repeat any comparison that flags a `p99_ms` regression in the JSON, using the
  sequential result for `schema-read`. A second flag on the same workload blocks
  MasterPlan completion even if the throughput verdict passes.


## Idempotence and Recovery

Metrics are in memory and reset on restart. The benchmark creates and removes its own temporary
databases, so it can be rerun. If tracing regresses performance, revert the tracing changes while retaining
the independently verified Plan 83 metrics.


## Interfaces and Dependencies

[Plan 83](83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md) milestones
1–3 supply the shared metrics and server integration for this work. Completing
this plan requires Plan 83 to pass its performance gate. `en-server` already
depends on `hs-opentelemetry-api` 1.0, whose
`OpenTelemetry.Trace.Core` provides `createSpanWithoutCallStack`, `endSpan`,
`addAttribute` and `makeTracer`. Confirm the versions
and signatures in the source located by `mori registry show iand675/hs-opentelemetry --full`.

The metric names, labels and buckets in Plan 83 are the contract other tools rely on, including
`mori://shinzui/en-ui`, which reads `/metrics` for its health page, and
`mori://shinzui/kikan-en/okf/improvement-requests/concepts/IR-14`, which asks a second host to serve
the same families.

**Revision note (2026-12-26).** Plan 83 now provides the metrics for IR-3. Keep the tracing
integration and its final performance proof here.

**Revision note (2026-12-26).** Test the disabled path and measure the cost to
operators who already export traces, using the same binaries for final integration
when possible.

**Revision note (2026-12-27).** Recorded the accepted host callback, completed
read export and cumulative benchmark results, including earlier failures.
