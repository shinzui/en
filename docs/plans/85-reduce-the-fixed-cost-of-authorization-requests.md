---
id: 85
slug: reduce-the-fixed-cost-of-authorization-requests
title: "Reduce the fixed cost of authorization requests"
kind: exec-plan
created_at: 2026-12-27T23:00:03Z
intention: "intention_01mawvpqqse69t7enw9j5hhdsn"
provenance:
  created_by:
    model: "gpt-6.3-astra"
    harness: "codex-cli"
    at: 2026-12-27T23:00:03Z
  revisions:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-27T23:04:05Z
      mode: "implement"
      note: "Profile cached checks and measure shared request costs under both telemetry settings"
---

# Reduce the fixed cost of authorization requests

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

An application repeating a permission check should benefit from its cached
decision even under concurrent load. Aim for at least 10% more cached checks
per second than `334727e` with telemetry off and on. Keep authorization,
request logging, metrics, spans and freshness guarantees intact.


## Progress

- [x] (2026-12-27 23:14Z) Profile cached checks and compare isolated changes in both modes.
- [x] (2026-12-27 23:19Z) Pass all nine test suites and seven smoke workloads with the frozen candidate.
- [x] (2026-12-28 02:38Z) Verify all six paired gates and three sequential schema reads.
- [x] (2026-12-28 04:51Z) Compare both topologies sequentially on four cores and report the target shortfall.


## Surprises & Discoveries

Skipping generation metadata on a disposable build saved about 178 and
135 microseconds of server CPU per check with telemetry off and on.
Omitting request IDs saved about 45 and 47 microseconds. In the short
disabled comparison the combined candidate gained 0.21%, 43.17% and 7.50%
in throughput. CPU and throughput measure different things. Keep the
three-round full runs as the test of the throughput target.

The default sequential comparison changes the server core budget too.
[FRIC-14](../friction-log/14-paired-cached-check-gains-vary-sharply-with-telemetry-off.md)
records the additional four-core comparisons. With telemetry off and both
servers running separately, the cached gains exceeded 93% even on four
cores. The cause of the much smaller simultaneous gains remains unknown.


## Decision Log

Use the [Plan 84](84-speed-up-postgresql-authorization-reads-with-and-without-telemetry.md)
candidate as the immediate control. Keep the preserved ADR 11 comparison separate.

Keep one active and at most one pending group per tenant in
`en-server/app/GenerationReads.hs`. Only callers with identical minted
tokens can wait together. Close the group before starting its database
work, so every caller gets a fresh generation read and retention validation.
A different token proceeds independently. A cancelled leader releases
waiters to do their own reads. Test both waiting and executing cancellation.

Amortize request ID generation by drawing 16 bytes per UUID from a
synchronized entropy pool per serving chain. Keep validated inbound IDs,
v4 and variant bits, forwarding, logging and response headers unchanged.
Exercise 768 concurrent requests across multiple refills. Keep all freshness,
telemetry and logging settings at their normal values for the gate.

Retain the paired target and the ADR 11 thresholds. Report sequential
four-core measurements separately. Keep the candidate for the broad
throughput and CPU improvements across both modes. A miss on the cached
improvement goal still needs to be visible alongside the regression verdict.


## Outcomes & Retrospective

[Results and raw data](../../en-server/loadbench/results/fixed85-performance.md)
cover candidate `03f1f28`. All 39 governing rows passed with no request
errors or p99 rechecks. All nine test suites passed, including 28 tenant
tests and 33 middleware tests. Formatting and all seven smoke workloads
passed. The production server and load driver have no profiling switches.

The 10% cached goal was partially met. With telemetry on, single-store and
two-tenant gains were 16.39% and 15.07%. With telemetry off they were
9.17% and 0.46%. Nested checks gained at least 21% across those four runs.
The four-core sequential controls showed a schema-read p50 flag with
telemetry off and two tenants. FRIC-14 was accepted with the matched-core
diagnostic documented below. Neither that diagnostic nor the larger
uncached gains substitute for reaching the paired cached goal.


## Context and Orientation

The check handler in `en-servant/src/En/Check/Api.hs` runs a check and then
requests a grant generation, the version of relationship data visible at
the decision's snapshot. A decision cache hit avoids tuple reads. It still
resolves consistency, mints a token identifying the snapshot, and requests
metadata. The standalone host wires those operations in `en-server/app/Tenant.hs`.

[ADR 8](../adr/0008-grant-generations-follow-committed-owner-writes.md)
requires the exact generation for that token and a subsequent retention
check. A retention horizon marks the oldest history still available.
A missing generation or expired revision must fail closed. The implementation
is in `en-postgres/src/En/Postgres/GrantGeneration.hs` and
`en-postgres/src/En/Postgres/Revision.hs`. [ADR 9](../adr/0009-tenancy-is-a-property-of-the-standalone-host.md)
keeps each datastore's state separate. [ADR 15](../adr/0015-metric-registries-belong-to-the-host.md)
requires one measurement per operation, including a cache hit.


## Plan of Work

Use isolated builds and disposable databases to measure the cost of metadata,
revision resolution, logging and request IDs. Compare each diagnostic variation
to the same instrumented build on the cached workload. Keep diagnostic switches
out of the shipped source. Choose an optimization from the measured bottleneck
and exercise failures and concurrent requests against the real contract.


## Concrete Steps

From the repository root use a fresh output directory for each build. The
existing local references are `.dev/loadbench/reads84/groups/en-server` and
`.dev/loadbench/en-server-baseline`. Check the saved revisions and digests
before reuse. In a fresh checkout build each revision separately, keeping
a copy of each executable outside the build directory.

```bash
cabal build --offline --constraint=network==3.2.17.0 en-server:exe:en-server en-server:exe:en-server-loadbench
TASTY_NUM_THREADS=1 cabal test --offline --constraint=network==3.2.17.0 en-postgres-integration-tests en-postgres-revision-tests en-core-conformance en-server-tenant-tests en-server-middleware-test en-server-config-tests en-metrics-tests en-metrics-histogram-tests en-servant-tests
nix fmt -- --fail-on-change
```

Use the candidate load driver with the unchanged seven workloads. Set
`bench`, `candidate` and `reference` to the copied binaries, and `out` to
a fresh prefix under `en-server/loadbench/results/`. Start with `334727e`.

```bash
settings=(--server-env EN_TELEMETRY_ENABLED=false)
"$bench" ab --baseline "$reference" --candidate "$candidate" --rounds 3 "${settings[@]}" --json "$out-paired.json"
"$bench" ab --baseline "$reference" --candidate "$candidate" --rounds 3 "${settings[@]}" --candidate-tenants 2 --json "$out-tenants.json"
"$bench" ab --baseline "$reference" --candidate "$candidate" --rounds 3 "${settings[@]}" --sequential --json "$out-sequential.json"
```

Repeat with a local collector using the [Plan 84 configuration](../../en-server/loadbench/results/reads84-performance.json)
and the settings below. Confirm that both servers export, with no collector
refusals. Repeat the disabled run against `09a7d6b`, adding
`--legacy-tuple-indexes` only for that older executable.

```bash
settings=(--server-env EN_TELEMETRY_ENABLED=true --server-env OTEL_SERVICE_NAME=en --server-env OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318 --server-env OTEL_SEMCONV_STABILITY_OPT_IN=http)
```

For the four additional diagnostics, use `334727e` and current indexes.
Run the sequential command above with `--server-cores 4`, then add
`--candidate-tenants 2`. Use distinct output paths for each command and
repeat under both telemetry settings.


## Validation and Acceptance

Follow [ADR 11](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md).
Require zero request errors and passing paired runs and sequential schema
reads. Judge the cached target using median within-round throughput changes
against `334727e`. Keep the full tables and note other sequential flags.
Verify the measured implementation has no diagnostic options.


## Idempotence and Recovery

Use disposable databases, unchanged references and unique output prefixes.
Keep records of failures. If a change regresses another workload, diagnose it
and retest the corrected candidate before acceptance.


## Interfaces and Dependencies

Preserve the standalone and embedded HTTP contracts, the token format and
the public store effects. The executable and
middleware tests now depend directly on crypton, already in the build plan.
The tests use async and STM. No persistent schema changes are needed.
