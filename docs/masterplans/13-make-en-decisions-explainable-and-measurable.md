---
id: 13
slug: make-en-decisions-explainable-and-measurable
title: "Make en decisions explainable and measurable"
kind: master-plan
created_at: 2026-12-25T22:39:11Z
intention: "intention_01maqnjd1jemf91fk34z05rrrx"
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
      note: "Schedule the shared metrics library before standalone tracing for IR-3"
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-26T05:50:15Z
      mode: "update"
      note: "Gate route changes and integrated throughput and tail latency against preserved servers with telemetry off and on"
    - model: "gpt-6.2-sol"
      harness: "codex-cli"
      at: 2026-12-26T05:53:44Z
      mode: "implement"
      note: "Coordinate implementation and acceptance of decision diagnostics"
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-27T02:56:28Z
      mode: "implement"
      note: "Measure strict capture and sharing operation labels between metrics and request spans"
---

# Make en decisions explainable and measurable

This MasterPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.


## Vision & Scope

An operator of En has two recurring questions. "Why does this person have, or not have, this
permission?" and "Is En slow, and if so, where?" Today En answers neither well.

`POST /v1/check` returns a verdict, any unmet caveat conditions, and the snapshot it was decided
at, but no reason. `POST /v1/expand` lists everyone who can reach an object, which shows why
access holds in general but not why one subject was refused. `GET /metrics` reports request
counts and total time per path, so only a mean latency can be computed from it. (With OpenTelemetry
enabled, an OTLP histogram per route is also exported, but its smallest bucket is 5 ms and it names no
permission.) Four operations
(`lookup-subjects`, `watch`, `grants`, `schema`) are counted together under `path="other"`.
Traces contain one server span per request and nothing about the store reads inside it.

After this initiative:

- Anyone holding an API key can ask En to explain one check. The answer names the rule path, the
  stored relationships that matched, the branches that did not grant, the caveats that failed or
  need context, and what the real evaluation cost in store reads, rows and time.
- An operator can get the same explanation on the command line, without a server or a UI.
- `/metrics` answers p50/p95/p99 questions per operation, and per object type and permission for
  checks and lookups. With OpenTelemetry enabled, traces show each store read.
- A client can read the active schema as structured JSON instead of parsing the schema language.

**Existing traffic must show no measurable slowdown.** Run the second evaluation
only for explanations and render the schema model only when requested. Ordinary
checks retain their short-circuiting, cache hits and store access patterns. Prove
performance with the new Prometheus metrics active, both for default installations
and for operators already using OpenTelemetry.

These are the provider-side needs of a planned operator console, `mori://shinzui/en-ui`,
whose initial specification is `mori://shinzui/en-ui/docs/initial-spec`. Everything here is useful
without the console, and nothing here depends on it.

Out of scope: the console itself; storing metric history, alerting or dashboards (the operator's
Prometheus and OpenTelemetry tooling owns those); a log or feed of individual slow decisions
with subject and object identifiers; explaining `lookup`; per-permission attribution inside
`batch-check`; any change to how a decision is made; and any new write operation.


## Decomposition Strategy

The work divides by the question it answers. Explanation is one capability with two layers: an
engine function any embedding application can call (EP-1), and the surfaces that expose it (EP-2).
They are separate because EP-1 carries the correctness risk and is provable in `en-core` with
no server, while EP-2 is wire contract, client and command line. The structured
schema (EP-4) is a small independent read.

[Plan 83](../plans/83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md)
delivers the optional metrics library and its adoption by the standalone server for
[IR-3](../improvement-requests/publish-the-metrics-code-as-a-library-other-hosts-can-use.md).
Its functional milestones are prerequisites for implementing EP-3. EP-3 verifies
the measurements and adds tracing in the standalone host. Each change to the
request path gets its own performance comparison, and EP-3 acceptance requires
Plan 83's performance gate.

Three design decisions shape the children:

1. **The check path is not instrumented to produce explanations.** `En.Check` stops at the first
   settling branch, probes before enumerating and proves nested membership in batches. A trace of
   it would omit the branches a refused user asks about, and recording one would tax every
   check. EP-1 instead runs the unmodified engine once, for the decision and its measured cost,
   and then a separate bounded evaluator that visits the skipped branches. Tests hold the two
   evaluators to the same answer.
2. **Explanation needs no new field in `En.Servant.Seam.Env`.** `mori://shinzui/kikan-en` builds
   an `Env` and mounts the whole `EnAPI`. A handler that needs only the existing store
   effects and `budget` reaches that host with a dependency update and no wiring.
3. **Telemetry remains the host's responsibility**, as
   [ADR 5](../adr/0005-telemetry-configuration-and-provider-lifetimes-belong-to-the-standalone-host.md)
   decided. An optional `en-metrics` package provides explicit registries.
   Hosts create and own them. No library installs a global registry or tracer, and
   `en-core`, `en-postgres` and `en-servant` gain no instrumentation dependency.

Other relevant decisions:

- [ADR 3](../adr/0003-the-in-memory-store-is-for-tests-and-demos-only.md): the in-memory store is
  the right tool for EP-1's tests.
- [ADR 9](../adr/0009-tenancy-is-a-property-of-the-standalone-host.md): `en-core` and `en-servant`
  stay unaware of tenants, and each tenant has its own metrics registry.
- [ADR 11](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md):
  routing, metrics and tracing all require comparison against a preserved executable.
- [ADR 13](../adr/0013-en-accepts-its-api-key-in-x-en-api-key-beside-bearer.md): new protected
  operations advertise both credential headers.

The console-side decisions that motivated this work are
`mori://shinzui/mori-ui/okf/adrs/concepts/ADR-1` (the UI's server is the only backend caller) and
`mori://shinzui/keiro-ui/okf/adrs/concepts/ADR-7` (read-only first).


## Exec-Plan Registry

| # | Title | Path | Hard Deps | Soft Deps | Status |
|---|-------|------|-----------|-----------|--------|
| 1 | Explain a check decision in the engine | [docs/plans/79](../plans/79-explain-a-check-decision-in-the-engine.md) | None | None | Complete |
| 2 | Serve check explanations over HTTP, the client and the command line | [docs/plans/80](../plans/80-serve-check-explanations-over-http-the-client-and-the-command-line.md) | EP-1 | None | Complete |
| 3 | Measure en-server by operation and permission | [docs/plans/81](../plans/81-measure-en-server-by-operation-and-permission.md) | [Plan 83](../plans/83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md) milestones 1–3 for implementation, completion for acceptance | EP-2 | Complete |
| 4 | Serve the active schema as a structured model | [docs/plans/82](../plans/82-serve-the-active-schema-as-a-structured-model.md) | None | None | Complete |


## Dependency Graph

EP-2 needs EP-1 complete: it serializes EP-1's `Explanation` type and prints it with EP-1's text
renderer. EP-3 implementation requires Plan 83's shared operation wrapper and
server integration. EP-3 acceptance also requires Plan 83's ADR 11 comparison.
EP-4 can be done at any time.

The recommended child order is EP-1, EP-2, EP-4, EP-3. EP-2 lets EP-3 verify the new
route in its final integration run. Tracing can proceed independently of EP-2 and
while Plan 83's benchmark runs.


## Integration Points

**The explanation type.** Defined by EP-1 in `en-core/src/En/Explain.hs`. EP-2 owns its JSON form
in `en-servant/src/En/Explain/Api.hs` and must not add meaning the engine type lacks. The
representative check is EP-2's first milestone: one denied decision explained through a real HTTP
round trip before the client and command line are added.

**The HTTP surface.** EP-2 adds `POST /v1/explain-check` and EP-4 adds `GET /v1/schema/model`. Both
touch `en-servant/src/En/Servant/OpenApi.hs`, `docs/api/openapi.json`, `en-client/src/En/Client.hs`,
the expectations in `en-servant/test/Main.hs` and the Hurl suite. The changes are additive.
Whichever plan lands second regenerates the OpenAPI document with `just openapi` rather than
merging it by hand.

**Metric path labels.** EP-2 adds `explain-check` to `knownPaths` wherever it lives
when the route lands. Plan 83 moves that set from `en-server/app/Metrics.hs` to
`en-metrics/src/En/Metrics.hs`, covers all OpenAPI paths in a consumer test and
adds the `schema` group that covers EP-4.

**Performance of existing operations.** EP-1 proves that ordinary checks do no
explanation work. EP-2 and EP-4 change routing, Plan 83 adds always-on measurements
and EP-3 changes tracing. Each of those four server changes must pass the
[ADR 11 gate](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md#running-the-gate)
against `09a7d6b` before acceptance. Smoke tests check functionality only. Leave
the actual metrics middleware and engine wrappers in place once installed. Record
the cost of explicit diagnostic requests separately from ordinary traffic.

**Cumulative comparison.** Whoever integrates the last change owns the final gate,
even if EP-3 finishes early. Compare the combined server with a second fixed reference,
`9873777`, the server at planning time. This catches losses that improvements
since `09a7d6b` could mask. Keep both references.
[Plan 81](../plans/81-measure-en-server-by-operation-and-permission.md#performance-with-opentelemetry)
owns the build and telemetry settings for the second reference. Run the ADR 11 comparisons
against it first with telemetry off, then with telemetry on for both binaries. Reuse
evidence only for the identical binaries, settings and workloads.

Require zero errors, passing paired runs in single-store and two-tenant modes, and
a passing sequential `schema-read` row for each comparison. Report throughput and
p50/p95/p99 by workload, including cached checks. ADR 11 uses the larger of
measured noise and 3% as the throughput tolerance. Keep its verdict unchanged.

At final integration also inspect the JSON `p99_ms` comparison for each workload
(use the sequential row for `schema-read`). The benchmark flags increases above the
larger of noise and 10%. Repeat any flagged comparison with the same binaries and
settings. A repeated flag for the same workload blocks completion even if throughput
passes. Preserve failed evidence and fix or withhold the change. Never move the
baseline, loosen the verdict or disable a promised measurement to pass.

**Downstream consumers.** `mori://shinzui/kikan-en` mounts `EnAPI`, so its served API and generated
OpenAPI document gain the new routes when it updates En. Its host will adopt the shared
library separately under
`mori://shinzui/kikan-en/plans/17-serve-prometheus-metrics-by-route-and-permission`
for `mori://shinzui/kikan-en/okf/improvement-requests/concepts/IR-14`. `mori://shinzui/en-ts-client` is
generated from a pinned En commit. Updating those repositories is follow-up work there.

**ADRs expected.** EP-1 records that explanation is a separate diagnostic evaluation which never
alters the check path. Plan 83 records metric labels and registry ownership.
EP-3 extends that decision with the span attributes.


## Progress

EP-1 is complete. EP-2, EP-4 and Plan 83 passed their functional suites.
Store errors invalidated the EP-2, EP-4 and Plan 83 comparisons. A baseline-only
control passed. Plan 83 retried without other benchmark runs. Its preserved
baseline timed out five times acquiring a pooled connection during the final
write workload. [IR-4](../improvement-requests/stabilize-the-preserved-baseline-performance-gate.md)
tracks the recurring benchmark blocker. Plan 83 passed its functional milestones,
so EP-3 implemented tracing while the Plan 83 gate was rerun. A live, recovered
tenant produced three child spans on the first nested check and none on the
cache hit. Its decisions and cache counts matched a telemetry-disabled run.
[Tracing integration evidence](../../en-server/loadbench/results/mp13-tracing-integration.json)

After the fixture fix, Plan 83 and EP-2 each passed their three-round single-store
and two-tenant comparisons with zero errors. The remaining comparisons use the frozen reference and
the documented settings for each reference revision.
[Metrics single-store](../../en-server/loadbench/results/mp13-metrics-compatible-paired.json) ·
[Metrics two-tenant](../../en-server/loadbench/results/mp13-metrics-compatible-tenants.json) ·
[Explanation single-store](../../en-server/loadbench/results/mp13-explain-paired.json) ·
[Explanation two-tenant](../../en-server/loadbench/results/mp13-explain-tenants.json)

Plan 83 also passed the sequential schema-read check and completed its metrics
gate. Its sequential throughput spread was 65.6% on that workload. The paired
evidence remained within 3% for all workloads. [Metrics sequential comparison](../../en-server/loadbench/results/mp13-metrics-compatible-sequential.json)

EP-2 also passed the required sequential schema-read row and completed its gate.
The sequential report flagged two other workloads, whose paired comparisons
passed. [Explanation sequential comparison](../../en-server/loadbench/results/mp13-explain-sequential.json)

EP-4 completed its gate. The single-store, two-tenant and sequential
comparisons passed with zero errors. [Schema single-store](../../en-server/loadbench/results/mp13-schema-paired.json) ·
[Schema two-tenant](../../en-server/loadbench/results/mp13-schema-tenants.json) ·
[Schema sequential](../../en-server/loadbench/results/mp13-schema-sequential.json)

The isolated telemetry-enabled rerun against `9873777` confirmed a throughput
regression with store tracing. Five workloads exceeded the 3% tolerance, with
nested checks down 15.8% and lookup down 13.7%. EP-3 reverted the store-tracing
runtime changes under its recovery rule. Its functional implementation remains
at `ccf81b7` and the shared metrics are complete.
[Tracing performance and collector configuration](../../en-server/loadbench/results/mp13-tracing-performance.md)

The [store-tracing CPU profile](../../en-server/loadbench/results/mp13-tracing-profile.md)
attributed most of the extra nested-check CPU to Protobuf conversion and encoding,
and most of the lookup CPU increase to span recording and batching. EP-3 used these results to target the next trials.

The [store-tracing optimization trials](../../en-server/loadbench/results/mp13-tracing-optimization.md)
improved nested-check throughput with a faster encoder. Both prototypes still
missed the throughput tolerance against `9873777` in the two-workload probe.

The [compact store-span prototype](../../en-server/loadbench/results/mp13-compact-store-spans.md)
brought nested checks within 3% of the preserved server in the short probe.
Lookup throughput remained 8.4% below the reference.

The [capture follow-up](../../en-server/loadbench/results/mp13-store-span-capture.md)
brought the best short lookup comparison to 5.0% below the preserved server
by evaluating completed records before enqueue.

The [shared-label probe](../../en-server/loadbench/results/mp13-operation-label-reuse.md)
cleared the short threshold on both workloads after moving request log encoding
outside the write lock. The [full comparison](../../en-server/loadbench/results/mp13-shared-performance.md)
of `5279ef2` failed on cached checks with telemetry off in two-tenant mode and
on lookup with telemetry on in both modes. The rollback stayed in place for the next comparison.

The [reverse read projection](../../en-server/loadbench/results/mp13-projected-performance.md)
cleared the lookup gate. Two-tenant cached checks still lost 3.16% against
`09a7d6b`. The final build also reduced allocation when processing consistency
tokens and passed the same comparisons.

- [x] (2026-12-27) Performance gate. The [combined candidate](../../en-server/loadbench/results/mp13-codec-performance.md)
      passed all required comparisons. Merge `f6762c7` preserved the measured runtime.
- [x] Integration gate: against one running `en-server`, a denied check is explained over HTTP
      and by `en-server explain` with the same decision and the same tree; the explained
      permission appears in the per-permission metrics after an ordinary check of it; and
      every relation the explanation names is present in `GET /v1/schema/model`.


## Surprises & Discoveries

- The ADR 11 run stopped on HTTP 503 store errors in both EP-2 and Plan 83.
  [FRIC-9](../friction-log/9-the-paired-load-benchmark-loses-store-diagnostics-on-a-failed-request.md)
  led to a benchmark diagnostic change. With the revised driver, the Plan 83
  run identified the preserved baseline as the source of three connection errors
  in the write workload, recorded in
  [FRIC-10](../friction-log/10-the-preserved-performance-reference-returns-store-errors-at-benchmark-load.md).
  The baseline also failed three writes during EP-4's comparison
  ([FRIC-11](../friction-log/11-schema-model-comparison-lost-a-round-to-reference-connection-errors.md)).
  The [baseline self-comparison](../../en-server/loadbench/results/mp13-reference-control-paired.json)
  passed all seven workloads, so the failure has been intermittent.
- Migration 0003 removed the raw-identifier indexes used by `09a7d6b` on the
  disposable fixture. The benchmark can now restore those access paths on both
  sides of the comparison. [Fixture diagnosis](../../en-server/loadbench/results/mp13-legacy-index-fixture.md)
- Found while planning: `expandHandler` in `en-servant/src/En/Expand/Api.hs` calls `Expand.expand`,
  which uses the default evaluation budget, instead of `expandWithBudget` with the configured
  one. An operator who changes the evaluation bounds does not affect `/v1/expand`. EP-2 fixes it.
- Found while planning: `mori://shinzui/hasql-opentelemetry` requires `hs-opentelemetry-api` below
  0.4 and En uses 1.0, so it cannot supply En's database spans today. EP-3 traces store
  operations instead, which also gives spans meaningful names.


## Decision Log

- On 2026-12-27, reuse each measured operation's classification for tracing.
  The standalone host owns sampling, span publication and provider shutdown.
  The shared registry remains usable without OpenTelemetry.

- On 2026-12-26 the owner approved implementing EP-3 tracing alongside the Plan 83
  benchmark. Plan 83 and EP-3 each retain their performance acceptance gate.
- Apply ADR 11 to the route additions and verify the combined server against the
  pre-implementation revision with telemetry both off and on. Smoke tests miss
  routing overhead, and an off-only run misses the cost of store spans for existing
  telemetry users. Recorded 2026-12-26.
- Decision: Move metrics delivery to Plan 83 before EP-3.
  Rationale: IR-3 requires two hosts to use the same implementation from the first histogram.
  Date: 2026-12-26
- Decision: Build the provider side in En before building the console.
  Rationale: a console over today's API could show who has access but not why someone was
  refused, and could show only mean latency from `/metrics`. Those are the console's two main purposes.
  Date: 2026-12-25
- Decision: Explain with a separate evaluator plus a measured run of the real engine.
  Rationale: see Decomposition Strategy, point 1. The cost is two evaluators that could drift,
  which EP-1 controls with an equivalence test over many small worlds.
  Date: 2026-12-25
- Decision: Do not add a feed of individual slow decisions.
  Rationale: it would hold subject and object identifiers, which En's logs and metrics
  deliberately exclude. Per-permission histograms say which permission is slow, and an
  explanation says why. Reconsider if operators cannot find a slow example from those two.
  Date: 2026-12-25


## Outcomes & Retrospective

The frozen metrics candidate passed the
[live functional integration gate](../../en-server/loadbench/results/mp13-live-integration.json). The
HTTP request and offline CLI returned the same denied decision and identical
tree, the structured model included all 334 relation references from the tree,
and an ordinary check produced the corresponding denied result and duration
bucket for `space/view`. The explanation, structured schema and shared metrics
gates passed against the preserved reference after the fixture repair.

All four child plans and the shared metrics prerequisite are complete. After
the rollback of the original tracing implementation at `ccf81b7`, the final
candidate `62614e6` passed the [combined gate](../../en-server/loadbench/results/mp13-codec-performance.md).
The [manifest](../../en-server/loadbench/results/mp13-codec-performance.json)
records the exact binaries, settings and collector counters. The report links
every raw run and lists throughput and latency by workload.

Both paired modes and sequential schema read passed against `09a7d6b` with
legacy indexes and against `9873777` with current indexes, first with telemetry
off and then on. All runs had zero request errors. With telemetry on, lookup
gained 14.30% and 13.21% and nested checks lost 0.56% and 0.76% in single-store
and two-tenant mode respectively. The largest paired cached-check loss was
2.88% with telemetry off. No governing p99 result required a recheck. The report
retains the uncapped sequential flags for direct checks, cached checks and writes.

The [final live integration check](../../en-server/loadbench/results/mp13-codec-integration.json)
again matched the denied decision and tree, verified all 168 relation references
against the schema model and found both expected permission measurements.
[ADR 14](../adr/0014-check-explanations-use-a-separate-diagnostic-evaluation.md)
records the diagnostic evaluation boundary. [ADR 5](../adr/0005-telemetry-configuration-and-provider-lifetimes-belong-to-the-standalone-host.md)
and [ADR 15](../adr/0015-metric-registries-belong-to-the-host.md) record provider
ownership, shared labels, sampling and store span attributes.

Recurring benchmark failures FRIC-10 and FRIC-11 were promoted to
[IR-4](../improvement-requests/stabilize-the-preserved-baseline-performance-gate.md).
Restoring the baseline's indexes only for its disposable fixture kept the
preserved binaries fixed. Plan 81 accepted FRIC-12 and documented the build
constraint used for these comparisons.

**Revision note (2026-12-26).** Separated shared metrics from standalone tracing to accommodate IR-3.

**Revision note (2026-12-26).** Added per-change and cumulative performance gates so
existing callers can upgrade without a measurable slowdown.

**Revision note (2026-12-27).** Closed EP-3 and both integration gates with
the frozen combined build and linked the full results.
