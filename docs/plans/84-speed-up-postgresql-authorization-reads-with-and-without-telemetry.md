---
id: 84
slug: speed-up-postgresql-authorization-reads-with-and-without-telemetry
title: "Speed up PostgreSQL authorization reads with and without telemetry"
kind: exec-plan
created_at: 2026-12-27T15:20:49Z
intention: "intention_01maw6m6zfexhtktmahf36tsx3"
provenance:
  created_by:
    model: "gpt-6.3-astra"
    harness: "codex-cli"
    at: 2026-12-27T15:20:49Z
  revisions:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-27T15:22:09Z
      mode: "implement"
      note: "Measure and optimize authorization reads across telemetry modes"
---

# Speed up PostgreSQL authorization reads with and without telemetry

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

Let the same server answer more ordinary authorization requests per second
with OpenTelemetry off and on. Compare against the current server at
`d61aac2` with identical logging, metrics, indexes and sampling. Operators
should get the same answers, page cursors and traces at lower cost.


## Progress

- [x] (2026-12-27) PostgreSQL returned matching rows and cursors for both query
      shapes. The integration, revision, core conformance, metrics, Servant and
      server suites passed, including the trace contract. All smoke workloads succeeded.
- [x] (2026-12-27) The [full comparison](../../en-server/loadbench/results/reads84-performance.md)
      passed all 39 governing rows for the frozen server, with zero errors.


## Surprises & Discoveries

The first short comparison improved direct checks by 4.25% with telemetry
off and 3.16% with it on. Lookup gained 1.39% and 2.46%. Its largest group
read returned repeated subject fields, prompting a second projection trial.


## Decision Log

Compare with the immediate predecessor as well as the preserved reference.
This separates gains in this round from earlier server changes.


## Outcomes & Retrospective

Against `d61aac2`, the frozen candidate `334727e` improved lookup throughput
by 18.81–21.15%, nested checks by 4.89–6.05% and direct checks by 2.24–3.32%
across the four paired configurations. Cached checks and writes moved less
than 1%. The [report](../../en-server/loadbench/results/reads84-performance.md)
includes the legacy sequential flags and noisy measurements. The
[manifest](../../en-server/loadbench/results/reads84-performance.json) records
both prototypes, all full commands, collector counts and binary hashes.

[FRIC-13](../friction-log/13-concurrent-tenant-tests-can-exhaust-postgresql-shared-memory-ids.md)
was accepted. Serial execution avoided exhausting the local shared memory
ID limit during PostgreSQL startup. All 24 tenant tests passed. The changes
preserve the existing storage and telemetry contracts.


## Context and Orientation

In `en-core/src/En/Check.hs` and `en-core/src/En/Lookup.hs`, a concrete
subject such as user Ann also matches a wildcard grant to every user. A probe
asks whether any of those grants apply to a particular object. A reverse read
finds the objects a subject can access. Both reach
`en-postgres/src/En/Postgres/TupleStore.hs`. Before this round these reads sent
three parallel arrays to PostgreSQL even for one user and their wildcard.
The database expanded them into a table to match grants.

[ADR 8](../adr/0008-grant-generations-follow-committed-owner-writes.md) requires reading grant generation at the selected snapshot and
checking retention afterwards. Keep both steps. [ADR 15](../adr/0015-metric-registries-belong-to-the-host.md)
requires bounded operation labels and one child per uncached read.
[ADR 11](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md)
sets the comparison design and tolerances below.


## Plan of Work

Use scalar SQL parameters when the candidates are a concrete ID and its
same-type wildcard. For a single subject set such as group A's members, use exact scalar
parameters. Keep array matching for other shapes. When every set has the
same nonempty relation and type, read just the changing subject IDs. When
there is one such set, the predicate already fixes the entire subject. Preserve full ID
comparisons alongside indexed hashes, snapshot visibility, ordering, caveats
and cursor boundaries. Reuse columns fixed by equality in the row decoder.
In `en-postgres/integration-test/Main.hs`, compare complete rows against the
general query and verify that unrelated grants stay excluded.


## Concrete Steps

From the repository root in the development shell, build and copy the
server and load driver for each revision into separate fresh directories.
Use the original cached dependency selection for comparability.

```bash
cabal build --offline --constraint=network==3.2.17.0 en-server:exe:en-server en-server:exe:en-server-loadbench
TASTY_NUM_THREADS=1 cabal test --offline --constraint=network==3.2.17.0 en-postgres-revision-tests en-postgres-integration-tests en-core-conformance en-server-tenant-tests
nix fmt -- --fail-on-change
```

The [manifest](../../en-server/loadbench/results/reads84-performance.json) includes the local collector configuration and commands. Use the candidate driver for every run. Set `reference` and `candidate` to
the frozen server paths and `bench` to the driver. Give each run a distinct
`out` prefix. Start with the following settings against `d61aac2`.

```bash
settings=(--server-env EN_TELEMETRY_ENABLED=false)
"$bench" ab --baseline "$reference" --candidate "$candidate" --rounds 3 "${settings[@]}" --json "$out-paired.json"
"$bench" ab --baseline "$reference" --candidate "$candidate" --rounds 3 "${settings[@]}" --candidate-tenants 2 --json "$out-tenants.json"
"$bench" ab --baseline "$reference" --candidate "$candidate" --rounds 3 "${settings[@]}" --sequential --json "$out-sequential.json"
```

Repeat those three commands against the same reference with the local
collector running and the following settings. Verify accepted and exported
span totals match and there are no refusals.

```bash
settings=(--server-env EN_TELEMETRY_ENABLED=true --server-env OTEL_SERVICE_NAME=en --server-env OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318 --server-env OTEL_SEMCONV_STABILITY_OPT_IN=http)
```

Run the three disabled comparisons against the preserved `09a7d6b` as well,
adding `--legacy-tuple-indexes` only there.


## Validation and Acceptance

Expect all functional tests to pass. Require zero request errors, passing
paired runs in both modes and a passing sequential schema read. Use three
measured rounds after one discarded round. The paired tolerance is the
larger of 3% and the measured spread. Report throughput and latency for
every workload, including other sequential failures. Look for repeatable
improvements to ordinary checks and lookups in both settings against
`d61aac2`. Preserve results under `en-server/loadbench/results/`.


## Idempotence and Recovery

Each run uses fresh disposable databases. Preserve all reference executables.
Use a new output prefix for a rerun and retain failed measurements.
Withhold a regressing candidate until the affected path is fixed and measured.


## Interfaces and Dependencies

Keep the public tuple store interface, HTTP contract, cache behavior, database
schema, Hasql dependencies and telemetry configuration unchanged. Use the
existing prepared statement encoders and tuple decoder in the PostgreSQL store.

**Revision note (2026-12-27).** Extended the direct-subject optimization to
group lookups after measuring the first candidate. Recorded both builds and
the final comparison in both telemetry modes.
