# Bundle Update Log

## 2026-12-28

* **Update**: FRIC-14 accepted: Record the four-core diagnostic and preserve the original paired verdicts.

* **Addition**: FRIC-14 records detour tooling friction with mori://shinzui/en: Paired cached-check gains vary sharply with telemetry off

## 2026-12-27

* **Update**: FRIC-13 accepted: Document serial execution for the local performance validation.


* **Addition**: FRIC-13 records detour environment friction with mori://shinzui/en: Concurrent tenant tests can exhaust PostgreSQL shared memory IDs


* **Update**: FRIC-12 accepted: Keep the comparison build reproducible with the recorded command-line constraint.

* **Addition**: FRIC-12 records detour environment friction with mori://shinzui/en: Offline comparison build changed its dependency selection

## 2026-12-26

* **Update**: FRIC-11 promoted: Track intermittent pool acquisition failures on the preserved performance reference.


* **Update**: FRIC-10 promoted: Track intermittent pool acquisition failures on the preserved performance reference.


* **Addition**: FRIC-11 records blocked environment friction with mori://shinzui/en: Schema model comparison lost a round to reference connection errors


* **Addition**: FRIC-10 records blocked environment friction with mori://shinzui/en: The preserved performance reference returns store errors at benchmark load


* **Update**: FRIC-9 resolved: Exercise the reporting with invalid fixture credentials and with deliberately constrained fixture pool acquisition.


* **Addition**: FRIC-9 records slowdown tooling friction with mori://shinzui/en: The paired load benchmark loses store diagnostics on a failed request


* **Update**: FRIC-8 resolved: Record the manifest version in the bundle index and validate all 26 concepts.

* **Addition**: FRIC-8 records detour tooling friction with mori://shinzui/en: Capability profile validation requires bundle version metadata

## 2026-11-27

* **Update**: FRIC-7 resolved: Pin the measured executables for all repeated rounds and document this in ADR 11.


* **Addition**: FRIC-7 records detour tooling friction with mori://shinzui/en: Shared Cabal output changed during the A/B gate


* **Update**: FRIC-6 resolved: Resolve startup by naming the exact Cabal executable.


* **Update**: FRIC-5 accepted: Record the free-port workaround used for the passing Hurl run.


* **Addition**: FRIC-6 records detour tooling friction with mori://shinzui/en: Process Compose uses an ambiguous Cabal target for the En executable

* **Addition**: FRIC-5 records detour tooling friction with mori://shinzui/en: Safe Hurl startup assumes an occupied port

## 2026-11-14

* **Update**: FRIC-4 accepted: Status set to accepted.

* **Addition**: FRIC-4 records detour tooling friction with mori://shinzui/en: just hurl does not run the write-path Hurl flow

## 2026-11-13

* **Update**: FRIC-3 accepted: Status set to accepted.


* **Addition**: FRIC-3 records detour environment friction with mori://shinzui/ephemeral-pg: macOS SysV shared memory limit fails parallel ephemeral PostgreSQL


* **Update**: FRIC-2 accepted: Status set to accepted.


* **Addition**: FRIC-2 records detour tooling friction with mori://shinzui/en: just start-and-test cannot run when port 8080 is taken


* **Update**: FRIC-1 accepted: Accepted under ADR 7's measured-exception policy; the same cost recurred from ExecPlan 70, which is why the ADR section was extended rather than a new rule written


* **Addition**: FRIC-1 records slowdown interface friction with mori://ekmett/lens: Generic-lens labels on a new internal record were not optimised away in the lookup hot path

* **Adoption**: Adopt the `friction-log` profile (`coordination.frictionLog`) from https://raw.githubusercontent.com/shinzui/okf-profiles/v0.23.0/package.dhall.
