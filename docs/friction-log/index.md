---
okf_version: "0.2"
---

# Files

- [profile.dhall](profile.dhall)

# Friction Entry

- [Generic-lens labels on a new internal record were not optimised away in the lookup hot path](1-generic-lens-labels-on-a-new-internal-record-were-not-optimised-away-in-the-lookup-hot-path.md) - Reading a new Evaluated record through #objects/#assumed, as the project's label convention suggests, cost about a third of the smallest lookup benchmark, and the cause took six bench cycles of bisection to find.
- [The preserved performance reference returns store errors at benchmark load](10-the-preserved-performance-reference-returns-store-errors-at-benchmark-load.md) - The metrics acceptance comparison stopped after connection errors from the immutable baseline, before it could record a verdict.
- [Schema model comparison lost a round to reference connection errors](11-schema-model-comparison-lost-a-round-to-reference-connection-errors.md) - The structured schema candidate passed functional checks, but the paired comparison stopped on three write failures from the preserved baseline.
- [Offline comparison build changed its dependency selection](12-offline-comparison-build-changed-its-dependency-selection.md) - Rebuilding the candidate after a long gate selected an uncached network release and prevented an offline comparison.
- [Concurrent tenant tests can exhaust PostgreSQL shared memory IDs](13-concurrent-tenant-tests-can-exhaust-postgresql-shared-memory-ids.md) - A temporary PostgreSQL instance failed to start while several tenant scenarios ran simultaneously.
- [Paired cached-check gains vary sharply with telemetry off](14-paired-cached-check-gains-vary-sharply-with-telemetry-off.md) - Comparing cached checks required four additional sequential runs to distinguish server concurrency from core count.
- [just start-and-test cannot run when port 8080 is taken](2-just-start-and-test-cannot-run-when-port-8080-is-taken.md) - The start-and-test recipe and the process-compose en-server assume port 8080; with another process on 8080 the Hurl suite hits the wrong server, and EN_PORT alone does not move the Hurl base URL (EN_SERVER_URL does), nor the process-compose readiness probe.
- [macOS SysV shared memory limit fails parallel ephemeral PostgreSQL](3-macos-sysv-shared-memory-limit-fails-parallel-ephemeral-postgresql.md) - macOS allows 32 System V shared memory segments system-wide (kern.sysv.shmmni); each ephemeral-pg instance holds one, so a test suite running a case per core with two instances each fails initdb with 'could not create shared memory segment: No space left on device'.
- [just hurl does not run the write-path Hurl flow](4-just-hurl-does-not-run-the-write-path-hurl-flow.md) - en-servant/test/hurl/run.sh only format-checks relationships.hurl and perimeter.hurl, so 'just hurl' passing says nothing about writes; the mutating flow needs a separate hand-typed hurl command.
- [Safe Hurl startup assumes an occupied port](5-safe-hurl-startup-assumes-an-occupied-port.md) - The process-compose readiness probe pins the service to port 8080, which another local process already uses.
- [Process Compose uses an ambiguous Cabal target for the En executable](6-process-compose-uses-an-ambiguous-cabal-target-for-the-en-executable.md) - The supervised server cannot start because cabal list-bin en-server now resolves to several components.
- [Shared Cabal output changed during the A/B gate](7-shared-cabal-output-changed-during-the-a-b-gate.md) - The candidate executable at the default build path was relinked during a long benchmark, making the measured rounds incomparable.
- [Capability profile validation requires bundle version metadata](8-capability-profile-validation-requires-bundle-version-metadata.md) - Direct validation of the capability bundle stops before checking a new concept because the bundle index omits its OKF version.
- [The paired load benchmark loses store diagnostics on a failed request](9-the-paired-load-benchmark-loses-store-diagnostics-on-a-failed-request.md) - One write returned HTTP 503 and invalidated the full comparison, with no indication of the binary or underlying store error.
