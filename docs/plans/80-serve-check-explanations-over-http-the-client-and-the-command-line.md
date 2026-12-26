---
id: 80
slug: serve-check-explanations-over-http-the-client-and-the-command-line
title: "Serve check explanations over HTTP, the client and the command line"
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
      note: "Locate the explain-check route label before and after the Plan 83 move"
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-26T05:50:15Z
      mode: "update"
      note: "Test short-circuiting and require the ADR 11 gate for explanation routing"
    - model: "gpt-6.2-sol"
      harness: "codex-cli"
      at: 2026-12-26T06:06:57Z
      mode: "implement"
      note: "Implement and verify the HTTP, client and CLI surfaces and run the routing gate"
---

# Serve check explanations over HTTP, the client and the command line

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

After this plan, anyone with an En API key can ask a running server why a check was decided the way
it was, and an operator with database credentials can ask the same question from a terminal:

```bash
en-server explain --subject user:ann --permission view --object document:plan
```

Both answers come from the engine function added by
`docs/plans/79-explain-a-check-decision-in-the-engine.md`: the decision, the tree of rules and
relationships behind it, and the cost of evaluating it. The Haskell client gains the same call.
The plan also makes `POST /v1/expand` obey the operator's configured evaluation bounds, which it
currently ignores.


## Progress

- [x] Milestone 1: `POST /v1/explain-check` explains a denied check over a real HTTP round trip,
      is described in the OpenAPI document, and accepts a read-only key.
- [x] Milestone 2: `en-client` exposes `explainCheck`, and `en-server explain` prints the same
      decision and tree as text or JSON.
- [x] Milestone 3: `/v1/expand` uses the configured budget, and guides and the capability catalog
      describe explanations. The final server passes the routing performance gate.

The HTTP, Haskell client, CLI and expand changes are implemented. The in-process
HTTP round trip, OpenAPI conformance, middleware suite, example build and
seven-workload smoke test passed. The tenant suite passed, including the two
credential scopes and live HTTP-to-CLI parity. The fixed-binary A/B uses the
server from commit `d6a6bfa`. The frozen files are under `.dev/loadbench/mp13-explain/`
with their SHA-256 digests. In a detached fixture build, reverting the expand
handler made the budget assertion fail with `ExpandExhaustedWire`. Against the later frozen schema candidate
(`6f5852f`), the live explanation Hurl file passed. A wide diagnostic request
took 62.3 ms wall time and returned a truncated tree with the grant. Its measured
check took 26.5 ms in four store reads returning 2,001 rows.

The [corrected single-store comparison](../../en-server/loadbench/results/mp13-explain-paired.json)
against `09a7d6b` and the [two-tenant comparison](../../en-server/loadbench/results/mp13-explain-tenants.json)
passed all seven workloads with zero errors. The lowest two-tenant throughput
ratio was −1.9% for lookup. The required `schema-read` row in the
[sequential comparison](../../en-server/loadbench/results/mp13-explain-sequential.json)
passed with +7.1% throughput, 51.8% throughput spread and zero request errors.
The sequential report also flagged `check-nested` (−7.5%) and `check-last-key`
(−4.4%). ADR 11 uses the passing paired results for those workloads.


## Surprises & Discoveries

[The first paired gate](../../en-server/loadbench/results/mp13-explain-first-paired.txt)
stopped during round two after one write returned HTTP 503. The benchmark
could not identify the failing binary or show its captured stderr. Track that
diagnostic gap in [FRIC-9](../friction-log/9-the-paired-load-benchmark-loses-store-diagnostics-on-a-failed-request.md).
[The retry](../../en-server/loadbench/results/mp13-explain-second-paired.txt)
stopped during round two with a 503 on `check-last-key`. Both attempts used the
same reference, candidate and settings.
[The two-tenant comparison](../../en-server/loadbench/results/mp13-explain-tenant-paired.txt)
also stopped with store errors, reporting two failed writes in round three.
The load driver now identifies the
failing side and prints recent captured server diagnostics after an error.
Deliberately constrained fixture pool acquisition reproduced a 503 and confirmed
that the driver reports the server's connection error.


## Decision Log

- Decision: Name the route `/v1/explain-check`.
  Rationale: it takes a check request, follows `batch-check` and `lookup-subjects` in style, and
  is hard to confuse with the existing `/v1/expand`.
  Date: 2026-12-25
- Decision: Allow read-only keys to call it.
  Rationale: it writes nothing, and the same key can already read every relationship through
  `/v1/relationships/query`. It reveals nothing new to that caller.
  Date: 2026-12-25
- Decision: The handler calls `En.Explain.explain` directly with `env ^. #budget` and adds no field
  to `En.Servant.Seam.Env`.
  Rationale: hosts that build an `Env`, including `mori://shinzui/kikan-en` and `en-example`, keep
  compiling, and those mounting `EnAPI` serve the route without extra wiring.
  Date: 2026-12-25
- Decision: The command reads the database directly, like `export` and `check-schema`.
  Rationale: it works when the server is down or cannot be reached. It evaluates under the schema
  in `EN_SCHEMA_PATH`, which can differ from a running server's, so the command prints the schema
  hash it used.
  Date: 2026-12-25


## Outcomes & Retrospective

The explanation route, CLI and Haskell client all use the same decision and
reasoning tree. The fixed candidate passed the routing performance gate after
the fixture repair restored the preserved reference's index access.

The capability index now declares its existing OKF version. Profile enforcement
passes for all 26 capabilities. [FRIC-8](../friction-log/8-capability-profile-validation-requires-bundle-version-metadata.md)
was resolved by adding the version to the bundle index.


## Context and Orientation

`en-servant` defines En's HTTP API with Servant, a library that describes routes as Haskell types.
Each concept has one module holding its routes, JSON types (**wire types**, suffixed `Wire`) and
handlers. `en-servant/src/En/Expand/Api.hs` is the closest model for the new one.

- `en-servant/src/En/Servant/API.hs` combines the modules into the `EnApi` record under `/v1` and
  supplies `IOE` to handlers through `serverWithProbes`.
- `en-servant/src/En/Servant/Wire.hs` has the shared JSON types and conversions, including
  `CheckDecisionWire`, `ObjectRefWire`, `SubjectWire` and `decisionToWire`.
- `en-servant/src/En/Servant/Response.hs` has `EnResponses`, the shared list of status codes, and the
  helpers `enHandler`, `activeSchema`, `orInvalid` and `engine`. Read the active schema once.
- `en-servant/src/En/Servant/OpenApi.hs` holds hand-written schemas for the wire types.
  `just openapi` regenerates `docs/api/openapi.json` and fails if the committed copy differs.
- `en-servant/test/Main.hs` checks that each wire type's JSON matches its OpenAPI schema (the
  `conforms` calls) and that every POST route lists the shared statuses (`sharedPostPaths`).
- `en-servant/test/hurl/` holds HTTP tests for a running server. `run.sh` lists which files are
  formatted and which are run.
- `en-client/src/En/Client.hs` projects one function per route into the flat `EnClient` record.
- `en-server/app/Main.hs` parses subcommands in `parseCommand` and opens a database in
  `withSubcommandStore`, which also handles `--tenant NAME`. A **tenant** is one of several
  isolated authorization models a server can host.
- `en-server/app/Middleware.hs` decides in `isWriteRequest` which routes need a read-write key.
  Only paths under `relationships` count as writes, so the new route needs no change there.
- `knownPaths` groups unlisted routes under `other`. [Plan 83](83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md)
  moves it from `en-server/app/Metrics.hs` to `en-metrics/src/En/Metrics.hs`.

Relevant decisions: [ADR 9](../adr/0009-tenancy-is-a-property-of-the-standalone-host.md) keeps
`en-servant` unaware of tenants.
[ADR 13](../adr/0013-en-accepts-its-api-key-in-x-en-api-key-beside-bearer.md) requires protected
operations to advertise both credential headers. ADR 6 on pagination does not apply, because
explanations are bounded trees rather than stored listings.


## Plan of Work

### Milestone 1: the HTTP operation

Add `en-servant/src/En/Explain/Api.hs` with `ExplainRoutes`, wire types and `explainCheckHandler`,
and mount it in `EnApi`. The request body is the existing `CheckRequestWire`, so any check can be
explained by changing the URL. Invoke the profiler and tree evaluator only inside
the new handler and CLI command. Leave `checkHandler` and its cache-aware
`checkOperation` alone. In the HTTP tests use a counting store to show that a
direct grant in the first branch of a `/v1/check` union takes one tuple probe and skips the other
branches. Use the same input on the explanation route to show those branches.
Here is a response shortened to one tree node and one read.

```json
{
  "decision": {"result": "denied"},
  "checkedAt": "en1.…",
  "schemaHash": "…",
  "truncated": false,
  "tree": {
    "step": {
      "kind": "relation",
      "object": {"objectType": "document", "objectId": "plan"},
      "relation": "view"
    },
    "outcome": {"status": "decided", "decision": {"result": "denied"}},
    "children": [],
    "omittedChildren": 0
  },
  "profile": {
    "consistencyNanos": 410000,
    "evaluationNanos": 1390000,
    "storeReads": 7,
    "rowsRead": 1,
    "reads": [
      {
        "operation": "probe",
        "objectType": "document",
        "objectId": "plan",
        "relation": "owner",
        "rows": 0,
        "nanos": 260000
      }
    ],
    "readsOmitted": 6
  }
}
```

Step kinds are `relation`, `storedTuples`, `tuple`, `arrow`, `union`, `intersection`, `exclusion`,
`caveat` and `cycle`. An unexplored outcome is
`{"status": "notExplored", "reason": "depthLimit"}`, with `nodeLimit`, `rowLimit` and
`branchFailed` as the other reasons. Do not send the internal text of a `branchFailed` error;
follow `enErrorToFault` in `en-servant/src/En/Servant/Seam.hs`, which withholds store details.
Reuse `TupleWire` for `tuple` steps. Durations are integers of nanoseconds and stay within
JavaScript's exact integer range.

Add OpenAPI schemas (the node type is recursive, as `ExpandNodeWire` already is), `conforms` cases,
the path in `sharedPostPaths`, and `explains.hurl`, added to both lists in `run.sh`. Cover an
allowed check, a denied check and an unknown permission (`400 unknown_relation`). In
`en-server/test/MiddlewareSpec.hs`, assert that a read-only key may call the route. Add
`explain-check` to the current `knownPaths`. If the package exists, run `cabal test en-metrics-tests`
to check the new route against the OpenAPI path list.

### Milestone 2: client and command line

Add `explainCheck` to `EnClient`. Add the subcommand:

```text
en-server explain --subject TYPE:ID[#RELATION] --permission NAME --object TYPE:ID
                  [--context JSON] [--json] [--tenant NAME]
```

No parser for `type:id` text exists, so add a small total one beside the command. Split on the first
colon, because ids may contain colons, and accept a subject relation only after the last `#`.
`--context` takes the same JSON as the wire field `context`. Without `--json`, print
`renderExplanation`; with it, print the HTTP response body. The command uses `fullyConsistent`,
sends diagnostics to stderr, exits 0 whatever the decision, and exits 2 for unusable arguments.
Update `usage` and the `Command` documentation.

### Milestone 3: expand and documentation

Change `expandHandler` to call `Expand.expandWithBudget (env ^. #budget)`. Add a test that sets a
small `resultCap` in the `Env` and observes a truncated tree, which fails before the change. Mention
the behaviour change in the commit body: a deployment with non-default bounds will see
`/v1/expand` start to honour them.

Document the operation in `docs/user/queries-and-writes.md` and the command in
`docs/user/service-and-operations.md`. Say that profile durations bypass the decision cache but
include any tuple-read cache. Add a capability record under `docs/capabilities/` with the next free
`CAP-N` (CAP-25 is the highest today), and update its index and log.


## Concrete Steps

From the repository root, inside the development shell:

```bash
cabal build all
cabal test en-servant-tests en-server-middleware-test en-server-tenant-tests
just openapi
just loadbench-smoke
nix fmt
```

`just openapi` exits non-zero until the regenerated document is committed. For the HTTP tests, start
the services and run the safe suite:

```bash
just start-and-test
```

Then compare the two surfaces against the same database:

```bash
curl -sS -H "Authorization: Bearer $EN_API_KEY" -H 'Content-Type: application/json' \
  -d '{"consistency":{"mode":"fullyConsistent"},"context":{"values":{}},"subject":{"kind":"id","objectType":"user","objectId":"ann"},"permission":"view","object":{"objectType":"space","objectId":"s1"}}' \
  http://localhost:8080/v1/explain-check
en-server explain --json --subject user:ann --permission view --object space:s1
```

The router and expand handler change existing request paths. After the smoke test,
set `run=explain-check` and follow [ADR 11's gate](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md#running-the-gate)
on the final executable. Keep the default metrics active. Record the revision and
result paths here. Separately record elapsed time and profile counts for a wide
explanation, including truncation. The standard workloads exercise existing routes.

Use the trailers `MasterPlan:`, `ExecPlan:` and
`Intention: intention_01maqnjd1jemf91fk34z05rrrx` on every commit.


## Validation and Acceptance

- The two commands above return the same `decision` and `tree`. Tokens and durations differ.
- `/v1/check` with the same body returns the same decision.
- A read-only key succeeds, a missing key gets `401`, and an unknown permission gets `400`.
- In tenant mode, a tenant's key explains only against that tenant's data. Add this case to
  `en-server/test/TenantSpec.hs`.
- Both three-round paired runs against `09a7d6b` pass, including two-tenant mode,
  with zero errors and a passing sequential `schema-read` row. Smoke alone is insufficient.
- The expand budget test fails without the handler change and passes with it.
- `en-example` builds without being edited, which shows that `Env` did not change.


## Idempotence and Recovery

The route and command only read, so they can be repeated safely. If the OpenAPI document conflicts
with other work, discard it and rerun `just openapi`. The expand change is one line and can be
reverted alone.


## Interfaces and Dependencies

Prerequisite: plan 79 complete, providing `Explanation`, `explain`, `defaultExplainLimits` and
`renderExplanation` from `En.Explain`. No new package dependency.

At the end these exist: `En.Explain.Api` with `ExplainRoutes`, `ExplainCheckResponseWire` and
`explainCheckHandler`; `EnClient.explainCheck`; and the `explain` subcommand. The consumer that most
depends on this contract is `mori://shinzui/en-ui`, through a regenerated
`mori://shinzui/en-ts-client`.

**Revision note (2026-12-26).** Track the route label across the Plan 83 package move without adding a prerequisite.

**Revision note (2026-12-26).** Require evidence that adding the explanation route
preserves ordinary check work and server throughput.
