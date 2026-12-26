---
id: 83
slug: publish-the-metrics-code-as-a-library-other-hosts-can-use
title: "Publish the metrics code as a library other hosts can use"
kind: exec-plan
created_at: 2026-12-26T05:00:42Z
intention: "intention_01marbfdhse0a94tfmc6e7z4x7"
provenance:
  created_by:
    model: "gpt-6.3-astra"
    harness: "codex-cli"
    at: 2026-12-26T05:00:42Z
  revisions:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-26T05:50:15Z
      mode: "update"
      note: "Verify cache hits and measure default histogram overhead with recording active"
    - model: "gpt-6.2-sol"
      harness: "codex-cli"
      at: 2026-12-26T06:21:32Z
      mode: "implement"
      note: "Implement shared metrics, standalone adoption and acceptance tests"
---

# Publish the metrics code as a library other hosts can use

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

A host that embeds En should be able to serve the same Prometheus measurements as
`en-server` without copying its executable. With the optional `en-metrics` library a host
can count requests from two listeners together, measure the permission checks behind them
and still choose who may read `GET /metrics`. A small consumer test will make a host request
and an En request, then read both from one registry and neither from a second.

This delivers [IR-3](../improvement-requests/publish-the-metrics-code-as-a-library-other-hosts-can-use.md).
The first intended consumer is `mori://shinzui/kikan-en/plans/17-serve-prometheus-metrics-by-route-and-permission`,
responding to `mori://shinzui/kikan-en/okf/improvement-requests/concepts/IR-14`.
Publishing here means exposing a buildable package in this repository. Changes to the
consumer, external uploads, tracing and new metrics beyond Plan 81 are outside this plan.


## Progress

- [x] Milestone 1. An independent consumer can share or isolate registries, label requests and scrape live cache counters without a credential.
- [x] Milestone 2. HTTP and engine measurements share one histogram implementation, and wrapping an existing environment preserves results and errors.
- [x] Milestone 3. The standalone server uses the library exclusively and preserves authentication, tenant isolation and recovery.
- [x] Milestone 4. The final server passes the preserved-baseline comparison and hosts can reproduce the documented integration.

Both library suites, the Servant and three server suites, and the standalone
smoke run passed. The standalone server uses the shared package. The fixed
candidate is stored under `.dev/loadbench/mp13-metrics/`. The
[first paired run](../../en-server/loadbench/results/mp13-metrics-first-paired.txt)
ended before a verdict because the preserved `09a7d6b` executable logged
connection errors while serving three write requests. See
[FRIC-10](../friction-log/10-the-preserved-performance-reference-returns-store-errors-at-benchmark-load.md).
The Nix package build and Mori manifest validation passed. A three-round
[baseline-only control](../../en-server/loadbench/results/mp13-reference-control-paired.json)
passed all seven workload ratios with zero errors. The isolated metrics
retry used the same server executables and settings, without other benchmark
runs. It stopped in round three when the baseline write workload returned five
503 responses. The multiline diagnostics identified a pool acquisition timeout
for each. [The retry transcript](../../en-server/loadbench/results/mp13-metrics-isolated-paired.txt)
is preserved.

The [fixture diagnosis](../../en-server/loadbench/results/mp13-legacy-index-fixture.md)
reproduces the reference's lost index access after migration 0003. Short controls
passed with the historical access paths restored symmetrically. The full
[single-store comparison](../../en-server/loadbench/results/mp13-metrics-compatible-paired.json)
of `09a7d6b` and `cb549fa` then passed all seven workloads with zero errors.
Every throughput ratio fell within 3%, from −1.3% for `check-last-key` to +1.6%
for writes. The [two-tenant comparison](../../en-server/loadbench/results/mp13-metrics-compatible-tenants.json)
also passed all seven workloads with zero errors. Its lowest throughput ratio was
−1.6% for lookup. The [sequential comparison](../../en-server/loadbench/results/mp13-metrics-compatible-sequential.json)
passed all seven workloads with zero errors. The deciding `schema-read` row
recorded +2.7% throughput and −3.8% p99 latency, with 65.6% throughput spread
across rounds. The paired runs had much lower noise. Both [IR-3](../improvement-requests/publish-the-metrics-code-as-a-library-other-hosts-can-use.md)
and [IR-4](../improvement-requests/stabilize-the-preserved-baseline-performance-gate.md)
are complete.


## Surprises & Discoveries


## Decision Log

- Decision: Use separate atomic maps for HTTP and engine observations. Store
  an engine operation's histogram and result counts together in its map entry.
  Rationale: Scraping can observe matching engine counts, while HTTP completion
  does not contend on the engine map.
  Date: 2026-12-26

- Decision: Implement the metrics portions of Plan 81 in the optional library first.
  Rationale: Both hosts need the same measurements. Plan 81 can reuse the label
  rules without forcing an embedding host to install tracing.
  Date: 2026-12-26
- Decision: Retain the existing `Source` record with optional tenant and availability fields.
  Rationale: This preserves the operator scrape and its fixed labels. Only the host
  selects sources, reads availability and decides whether two listeners share a registry.
  Date: 2026-12-26


## Outcomes & Retrospective

The shared renderer emits both histogram families on an OpenTelemetry-disabled
server. The tenant tests prove that the scrape follows the authenticated
registry, keeps its pre-recovery HTTP samples, and records engine measurements
after recovery. The public suite verified identical store reads with and without
the wrapper, including a cache hit. [ADR 15](../adr/0015-metric-registries-belong-to-the-host.md)
records registry ownership and label rules. FRIC-10 was promoted to
[IR-4](../improvement-requests/stabilize-the-preserved-baseline-performance-gate.md)
to track the baseline acquisition timeouts.


## Context and Orientation

This is a standalone prerequisite for [Plan 81](81-measure-en-server-by-operation-and-permission.md),
the measurement work in [MasterPlan 13](../masterplans/13-make-en-decisions-explainable-and-measurable.md).
Complete this plan's functional milestones before implementing tracing in Plan 81.
This plan owns its request and engine metrics, server adoption,
metrics documentation and performance proof. Plan 81 owns tracing, its own final comparison
and verifying that tracing coexists with these measurements. Neither plan needs the
explanation or structured schema routes to exist first.

`en-server/app/Metrics.hs` currently compiles into the executable and a test. A registry
(`Metrics`) is a mutable set of counters. WAI is the HTTP application interface used here.
A middleware wraps an application to observe or answer requests. `metricsMiddleware`
records a duration after sending the response. A scrape is one read of the counters as
Prometheus text. Each line of data is a sample. Labels such as `path="check"` distinguish
series within a metric family. `render` groups all sources by family, with a single
`# HELP` description and `# TYPE` declaration. `Source` combines a registry with actions
to read current `CacheStats` from `en-core/src/En/Cache.hs` and optional availability.

`en-servant/src/En/Servant/Seam.hs` exports `Env es`, the host's record of engine operations.
The type variable `es` lists capabilities available to those operations, including `IOE`
for reading a clock and updating counters. Its `runPorts` field executes an action for
a particular schema snapshot. `en-server/app/Tenant.hs` selects cached or uncached
operations in `buildRuntime` and passes the resulting `serverEnv` to `appWithOpenApiProbes`.
A tenant is an isolated datastore and schema. Its slot keeps the request middleware
alive even when its database connections and application (the stack) must be rebuilt.
`en-server/app/Main.hs` selects the single-store or tenant branch in `runServe`.

[ADR 3](../adr/0003-the-in-memory-store-is-for-tests-and-demos-only.md) permits the in-memory
store in the consumer test. Production still uses PostgreSQL.
[ADR 4](../adr/0004-en-s-health-probe-surface-is-owned-by-servant-health.md) requires the
existing `Health.healthRawPaths` probe matcher.
[ADR 5](../adr/0005-telemetry-configuration-and-provider-lifetimes-belong-to-the-standalone-host.md)
leaves telemetry configuration and lifetime with the host. The library installs nothing
on import. [ADR 7](../adr/0007-generic-lens-labels-are-en-s-record-access-idiom.md) calls for
`En.Prelude` and local `Data.Generics.Labels ()` imports for generic records. Use record
patterns and updates for `Env`, whose polymorphic `runPorts` prevents generic access.

[ADR 9](../adr/0009-tenancy-is-a-property-of-the-standalone-host.md) keeps routing and
registry lifetime in the host. [ADR 10](../adr/0010-a-partially-available-en-server-stays-ready.md)
requires the availability gauge to read existing state without pinging storage.
[ADR 13](../adr/0013-en-accepts-its-api-key-in-x-en-api-key-beside-bearer.md) keeps Bearer
and `X-En-Api-Key` handling in `en-server/app/Middleware.hs`. Both must agree if present.
[ADR 11](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md)
requires comparing request throughput against a fixed reference executable.


## Plan of Work

### Milestone 1. Prove the public interface with a second host

Preserve the baseline as described below before editing code. Create `en-metrics/en-metrics.cabal`
using the language, warnings and extension conventions of `en-server/en-server.cabal`.
List the package in `cabal.project`, both `localPackageNames` lists in `flake.module.nix`
and `nix/haskell-overlay.nix`, and the package graph in `mori.dhall`. Expose
`en-metrics/src/En/Metrics.hs` as `En.Metrics`. Start from the current recorder and renderer.
Keep the old server working during this step and remove its copy in Milestone 3.

First exercise `en-metrics/test/Main.hs` as `en-metrics-tests`, with only `test` as
its source directory and a dependency on the public library. Adapt the WAI request
and response helpers from `en-server/test/MiddlewareSpec.hs`. Allocate A and B explicitly.
Drive two applications sharing A, one handling `/v1/hanmoto/check` and one handling
`/v1/check`. Supply a callback returning `Just "hanmoto/check"` for the host route
and `Nothing` elsewhere. Also send `/v1/unrecognized-123`. Set both raw and decoded
request paths. Assert exactly one request per expected label, including `other` for
the last request. Scrape B with no cache readers through the route alone. Headers
are allowed, data samples are not. Repeat after adding engine measurements.

Keep `metricsMiddleware` as the default. In `metricsMiddlewareWith`, consult the host
first, then `pathGroup`. Keep the probe match, optional `v1` prefix and recognized
first-segment grouping, including `relationships` subroutes. Add `lookup-subjects`,
`watch`, `grants` and `schema` to `knownPaths`. Carry `explain-check` across if
[Plan 80](80-serve-check-explanations-over-http-the-client-and-the-command-line.md)
has landed. Otherwise that plan adds it. Test all path keys from the JSON representation
of `enOpenApi` in `en-servant/src/En/Servant/OpenApi.hs`, plus `/v1/openapi.json` and
`/metrics`, against the default classifier. Check actual group names, including `health`
for probes. A new unrecognized route must fail the test.

Supply a mutable cache reader, scrape without credentials, change the counters and
scrape again. Assert status 200, the existing content type and all four updated values.
Forward other methods and paths unchanged. Escape backslash, double quote and newline
once in the shared label renderer, since host-supplied labels invalidate its original
assumption. Test escaping. Require fixed host labels chosen from a finite route table.
A callback must never echo arbitrary input. Accept this milestone when the library suite
passes independently and the old server still builds.

### Milestone 2. Measure requests and operations with one set of buckets

Implement a pure accumulator in `en-metrics/src/En/Metrics/Histogram.hs`. Keep it private.
Store strict integer counts and the sum of actual elapsed nanoseconds from a monotonic
clock. Increment one bin per observation and add the counts cumulatively at scrape time.
Format and escape labels at scrape time. Recording a sample must never scan the
schema, snapshot the registry or wait for a scrape to finish rendering.
A bucket labelled `le` counts observations less than or equal to its upper bound.
Use the following exact label spellings in seconds for both duration families.

```text
0.0005  0.001  0.0025  0.005  0.01  0.025  0.05  0.1  0.25  0.5  1  2.5  5  +Inf
```

Exercise this module in a separate `en-metrics-histogram-tests` component with
`en-metrics/test-histogram/Main.hs`. Give this component `test-histogram` and `src`
as source directories and list `En.Metrics.Histogram` under `other-modules`.
Do not expose clock controls through the public library. Compare against integer
nanosecond bounds to avoid rounding at edges. Render one histogram header followed
by its `_bucket`, `_sum` and `_count` samples, keeping all sources contiguous.
Keep `en_http_requests_total` and the two existing duration sample names with
`path,status`. Preserve `1xx` through `5xx` and `other` for status classes.
Replace the two duration counter headers with one
`# TYPE en_http_request_duration_seconds histogram`. Only buckets get `le`.
Append `tenant` last when present, including on buckets.

Add `instrumentEnv` in `En.Metrics`. Capture the original three functions, then
return a record update delegating once to each original with every argument unchanged.
Time the action it returns, including cache hits. Leave `runPorts`, schema reads,
deadlines, grants, watch and budgets intact. Consult the graph supplied to this
invocation. Use `Map.member` with `RelationRef` in the graph's `relations` map from
`en-core/src/En/Reachability.hs`. For `checkOperation` take the object type from
`ObjectRef` and the relation argument. For `lookupWithDeadlineOperation` use
`LookupRequest.objectType` and `permission` in `en-core/src/En/Lookup.hs`.
For `lookupSubjectsWithDeadlineOperation` use `object.objectType` and `permission`
in `en-core/src/En/LookupSubjects.hs`. If the exact pair is missing, replace both
labels with `unknown`. Never substitute a cached startup schema or read a fresh one.

Record one `en_engine_duration_seconds` histogram observation per invocation keyed
by `operation,object_type,permission` and one `en_engine_results_total` counter
increment with the additional `result` label. Update both together atomically.
Map `check` outcomes via `CheckOutcome.decision` in `en-core/src/En/Check.hs` and
`en-core/src/En/Decision.hs` to `allowed`, `denied` or `conditional`. Successful
`lookup` and `lookup_subjects` calls produce `ok`. Use `Effectful.Exception.onException`
around just the original action to record `error` with elapsed time and propagate the
original failure. It handles both typed engine errors and exceptions. Avoid a second
error handler that would count a failure twice. A grant that calls `checkOperation`
counts as a check. Direct `checkMany` calls such as batch checks get HTTP metrics only.

In the consumer suite, adapt the environment construction from `en-servant/test/Main.hs`.
Use `Env '[ConsistencyStore, TupleStore, Error EnError, IOE]` for this test.
Use `newInMemoryWorld` and `runInMemoryStores` from `en-core/src/En/Store/InMemory.hs`
under `runErrorNoCallStack` and `runEff`. Use `en-example/src/En/Example/Host.hs` and
`en-example/test/Main.hs` as models for a `document` schema, a `view` permission and
a seeded viewer tuple. Run the same actions against the original and wrapped
records on the same world. Include both lookups, a defined check, a missing permission,
a deliberately thrown `StoreError` on a defined pair and an IO exception. Compare
outcomes and failures, then inspect the scrape as specified below. Count original
operation calls and store reads in both runs. Repeat a check at the same revision
with a fresh tuple cache per run, following the cached probe test in `en-core/test/Main.hs`.
Require identical read counts, one observation per wrapped call and no extra
store access on a hit. Accept when both
library suites pass including the boundary and failure cases.

### Milestone 3. Use the same registry for the engine and its HTTP application

Replace `Metrics` imports in `en-server/app/Main.hs`, `en-server/app/Tenant.hs` and
`en-server/test/MiddlewareSpec.hs` with `En.Metrics`. Remove `Metrics` from both
`other-modules` lists in `en-server/en-server.cabal`, add `en-metrics` to both
components and the server's dependencies in `mori.dhall`, then delete
`en-server/app/Metrics.hs`. Keep authentication, rate limiting and logging in the
same order. The package never chooses the source for a key.

In `runServe`, allocate one registry in the `SingleStore` branch before `buildStack`.
Pass it through `buildStack` to `buildRuntime` and also to `legacyApplication`,
removing the latter's allocation. In `openSlot` move `newMetrics` before the first
store attempt. Pass it to `buildRuntime` on success and retain it in `TenantSlot`
even on failure. Pass the slot’s existing registry to `buildRuntime` in the local
`recover` function of `runSlot`. Apply `instrumentEnv metrics serverEnv`
once where `buildRuntime` hands the environment to `appWithOpenApiProbes`.
Keep `newServingChain`, `slotSource`, `scrapeOnly` and the operator's
`scrapeResponse (map slotSource slots)` using those same handles. Leave cache reads
dynamic so a recovered stack supplies its new caches and a closed one supplies none.

Extend `en-server/test/TenantSpec.hs`. In `legacyObservabilityTest` retain the
exact ordered header assertion, changing only the histogram declaration and adding
the two engine families. Assert the old duration sample names survive and no tenant
label or availability family appears. Prove a keyless scrape receives 401 when keys
are configured, and a permitted key works through either header. Set the test client's secret to
empty to omit Bearer, supply extra headers with `requestWith` and inspect the status
and plain text directly. `expectStatus` expects a JSON body. In `metricsScopeTest`
prove beta checks leave alpha's engine totals unchanged. Check both tenants' buckets
and results under single headers for the operator, and retain 403 for its other routes.
Extend `unavailableAtStartupObservedTest` through recovery. Observe the original 503
count alongside a new engine sample after a successful check. A 503 before a stack
exists cannot count as a check. Accept when all the server suites below pass with
the library as the sole renderer.

### Milestone 4. Verify the release candidate and document adoption

Run the final performance comparison below. In `README.md` list the optional package.
In `docs/user/service-and-operations.md` replace the obsolete paths and no-histogram
claim, document the exact contract and show a short host example with a shared
registry, custom route fallback, wrapped environment, cache readers and a host
credential check outside the scrape route. Explain resets on process restart and
the shift of formerly unrecognized routes out of `other`. Correct the missing-metrics
claim in `docs/user/production-deployment-and-performance.md` and include the percentile
query below. Point `docs/capabilities/standalone-authorization-server.md` at the new
module and update its evidence and bundle log following `docs/capabilities/profile.dhall`.

Record the shared label and host ownership rules in a new local decision under
`docs/adr/` using the next available four-digit prefix and existing filesystem format.
ADRs 5 and 9 still hold. Plan 81 can extend the decision with trace attributes.
Once all five criteria pass, record the implementation commits, tests and result
paths in IR-3's resolution and mark it completed following the example in
`docs/improvement-requests/accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md`.
Update the dependency status in `docs/masterplans/13-make-en-decisions-explainable-and-measurable.md`
so Plan 81 can begin. Leave tracing unchecked.


## Concrete Steps

Run from the repository root. Enter the development shell once. Use the preserved
reference from ADR 11 and [Plan 71](71-accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md).
If the binary exists with a missing or different recorded commit, stop and establish
its provenance before any rebuild. Never replace it with the current checkout.

```bash
nix develop
```

```bash
git status --short
base=.dev/loadbench/en-server-baseline
test -x "$base" || en-server/loadbench/build-baseline.sh 09a7d6b
test "$(cat .dev/loadbench/baseline.sha)" = "$(git rev-parse 09a7d6b)"
```

After Milestone 1, then after Milestone 2 respectively, run the following groups.
Cabal should report each named suite passing without starting a server or database.

```bash
cabal build en-metrics:lib:en-metrics en-server:exe:en-server
cabal test en-metrics-tests
mori validate
```

```bash
cabal test en-metrics-tests en-metrics-histogram-tests
```

After migration and again for the final candidate, use the development shell's
PostgreSQL tools. The tenant tests launch their own temporary databases and servers.
Keep the baseline available for the upgrade test. Stage the intended new package
sources before the Nix build so the Git-backed build sees them.

```bash
cabal build all
cabal test en-metrics-tests en-metrics-histogram-tests en-servant-tests
EN_BASELINE_BIN="$PWD/.dev/loadbench/en-server-baseline" \
  cabal test en-server-middleware-test en-server-config-tests en-server-tenant-tests
test ! -e en-server/app/Metrics.hs
! rg 'en_http_requests_total|en_engine_duration_seconds|# TYPE ' en-server/app
just loadbench-smoke
mori validate
nix fmt
nix build .#en-metrics .#en-server --no-link --no-write-lock-file
git diff --check
```

Expect no matches from `rg`, successful builds and tests, and zero workload
errors. Review formatting changes. Validate the updated capability bundle after editing it.

```bash
okf validate docs/capabilities --profile docs/capabilities/profile.dhall --profile-enforce
```

For Milestone 4, use fixed copies of the final server and load generator. Reuse the
same baseline for all comparisons. Leave both HTTP histograms and engine recording
active even with OpenTelemetry disabled. Verify the candidate emits both families
after a check before timing it. The benchmark in `en-server/loadbench/Main.hs`
runs two servers at once in paired mode, swapping databases each round. Use the
standard four cores per server and three measured rounds. Run each command separately
so a failed comparison is visible. Keep JSON evidence under `en-server/loadbench/results/`.

```bash
base=.dev/loadbench/en-server-baseline
candidate=.dev/loadbench/en-server-plan83
bench=.dev/loadbench/en-server-loadbench-plan83
out=en-server/loadbench/results/metrics-library
cabal build en-server:exe:en-server en-server:exe:en-server-loadbench
cp "$(cabal list-bin en-server:exe:en-server)" "$candidate"
cp "$(cabal list-bin en-server:exe:en-server-loadbench)" "$bench"
"$bench" ab --baseline "$base" --candidate "$candidate" --rounds 3 \
  --legacy-tuple-indexes --server-env EN_TELEMETRY_ENABLED=false --json "$out-paired.json"
"$bench" ab --baseline "$base" --candidate "$candidate" --rounds 3 \
  --legacy-tuple-indexes --server-env EN_TELEMETRY_ENABLED=false --candidate-tenants 2 --json "$out-tenants.json"
"$bench" ab --baseline "$base" --candidate "$candidate" --rounds 3 --sequential \
  --legacy-tuple-indexes --server-env EN_TELEMETRY_ENABLED=false --json "$out-sequential.json"
```

Both paired runs should print the following verdict.

```text
RESULT: PASS (7 workloads, 3 paired rounds)
```

For `schema-read` inspect the sequential row. The simultaneous servers share a limit
that obscures changes on this in-memory route. Require the sequential `schema-read`
verdict to pass. Record any unrelated sequential regression separately. Use the
existing verdict in `en-server/loadbench/Verdict.hs` unchanged. It compares paired
throughput ratios against the larger of their relative spread and 3%. Record
throughput and p50/p95/p99 by workload, especially `check-cached` where extra
recording work can dominate. Keep the gate open on errors or a regression.


## Validation and Acceptance

**AC-1 and AC-2.** The public suite has no `en-server` dependency and cannot import
the implementation from `app` or `src`. A's scrape includes the following samples
when the fixture answers the two recognized routes with 200 and the unknown one with
404. B's scrape contains none, even after recording engine calls on A.

```text
en_http_requests_total{path="hanmoto/check",status="2xx"} 1
en_http_requests_total{path="check",status="2xx"} 1
en_http_requests_total{path="other",status="4xx"} 1
```

**AC-3.** A defined `document/view` decision has its true result. Thousands of
invented names add at most one `unknown,unknown` pair per operation. Pass a second
graph defining a previously missing pair to the same wrapper and observe the real
labels immediately. Check the returned decisions, tokens, pages and errors against
the unwrapped calls. The injected failure on a known pair adds exactly one `error`
and one duration. Search the rendered text for distinctive subject and object IDs,
invented names, credentials and error details. None may occur.

For 500000, 500001 and 5000000001 ns the first two buckets contain 1 and 2,
the 5-second bucket contains 2, and `+Inf` and `_count` both contain 3. The stored
sum is 5001000002 ns. Verify every boundary, the full ordered `le` set and the
agreement of `+Inf` and `_count` for both rendered histograms. For a scraped server
with recent traffic, this query estimates the 99th percentile in seconds per permission.

```promql
histogram_quantile(0.99,
  sum by (le, object_type, permission)
    (rate(en_engine_duration_seconds_bucket{operation="check"}[5m])))
```

**AC-4 and AC-5.** The bare route returns the supplied `en_cache_hits_total`,
`en_cache_misses_total`, `en_cache_inserts_total` and `en_cache_evictions_total`
by `cache` without credentials. The configured server rejects the same anonymous
request. Require all server tests, the one-renderer check and the comparison above.
Only the specified route groups, histogram representation and engine families
change. No tracing switch is needed to see them.


## Idempotence and Recovery

Each test allocates fresh state. No schema or database migration is involved.
If interrupted before adoption, resume with the consumer suite. After adoption,
revert the server wiring and package dependency changes together if rollback is
necessary. Keep the old executable available for deployment rollback. On a failed
gate, preserve the results, investigate per-request allocation and contention in
counter updates, then rebuild and compare new fixed copies against the same baseline.
Record the candidate commit and baseline hash with each accepted run. Do not relax
thresholds or advance the reference. A partial metrics implementation leaves IR-3 open.


## Interfaces and Dependencies

The public `En.Metrics` module should expose these functions, opaque `Metrics` and
the record constructor and fields of `Source`. `Middleware` takes an application
and returns a wrapped application. `IOE :> es` requires permission to perform IO.

```haskell
newMetrics :: IO Metrics
pathGroup :: Request -> Text
metricsMiddleware :: Metrics -> Middleware
metricsMiddlewareWith :: Metrics -> (Request -> Maybe Text) -> Middleware
instrumentEnv :: IOE :> es => Metrics -> Env es -> Env es
metricsRoute :: Metrics -> [(Text, IO CacheStats)] -> Middleware
scrapeRoute :: [Source] -> Middleware
scrapeResponse :: [Source] -> IO Response

data Source = Source
  { tenant :: Maybe Text
  , metrics :: Metrics
  , caches :: IO [(Text, CacheStats)]
  , available :: Maybe (IO Bool)
  }
```

Declare direct library dependencies on `en-core`, `en-servant`, `base`, `bytestring`,
`containers`, `effectful-core`, `generic-lens`, `http-types`, `servant-health`, `text`
and `wai` as imported. Use the existing project dependency selection. Tests also
need their directly imported packages such as `aeson`, `tasty` and `tasty-hunit`.
Keep `en-core`, `en-postgres` and `en-servant` free of any dependency on `en-metrics`.
Use the existing `En.Servant.Seam.Env` unchanged. No global registry, server
configuration, provider or authentication package belongs in the library.

**Revision note (2026-12-26).** Verify that recording preserves cache and store
behavior and that the performance comparison includes every default measurement.
