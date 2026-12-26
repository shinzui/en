---
id: 82
slug: serve-the-active-schema-as-a-structured-model
title: "Serve the active schema as a structured model"
kind: exec-plan
created_at: 2026-12-25T22:39:12Z
intention: "intention_01maqnjd1jemf91fk34z05rrrx"
master_plan: "docs/masterplans/13-make-en-decisions-explainable-and-measurable.md"
provenance:
  created_by:
    model: "claude-opus-5-6"
    harness: "claude-code"
    at: 2026-12-25T22:39:12Z
  revisions:
    - model: "gpt-6.3-astra"
      harness: "codex-cli"
      at: 2026-12-26T05:50:15Z
      mode: "update"
      note: "Render only on demand and verify existing routes with ADR 11"
    - model: "gpt-6.2-sol"
      harness: "codex-cli"
      at: 2026-12-26T06:14:25Z
      mode: "implement"
      note: "Implement the structured schema snapshot, wire contract and reload verification"
---

# Serve the active schema as a structured model

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.
Record friction met while implementing in the friction-log bundle as it occurs (see FRICTION.md).


## Purpose / Big Picture

`GET /v1/schema` returns the authorization model as the text the operator wrote. A program that
wants to list object types, offer valid permissions in a form, or draw the model must
implement En's schema language itself.

After this plan, `GET /v1/schema/model` returns the same model as JSON: every object type, its
relations, who may be assigned to each, the rule computing it, and every caveat with its parameters.
To see it, run a server and request that path; the built-in demo schema returns its `user` and
`space` types.


## Progress

- [x] Milestone 1: `GET /v1/schema/model` returns the active model, is covered by tests and the
      OpenAPI document, and follows a schema reload.
- [x] Milestone 2: `en-client` exposes it, the guides describe it and existing routes pass the A/B gate.

The core, Servant and tenant suites and the seven-workload smoke test passed.
The Haskell client and example build. The schema candidate is preserved under
`.dev/loadbench/mp13-schema/`.
[The first paired comparison](../../en-server/loadbench/results/mp13-schema-first-paired.txt)
stopped without a verdict after the preserved `09a7d6b` baseline logged three
connection errors during the write workload in round three. See
[FRIC-11](../friction-log/11-schema-model-comparison-lost-a-round-to-reference-connection-errors.md).
The frozen server is from `6f5852f`. The live Hurl schema suite passed. One
read of the structured benchmark fixture model returned 1,038 bytes in 0.703 ms.

The [corrected single-store comparison](../../en-server/loadbench/results/mp13-schema-paired.json)
passed all seven workloads with zero errors. Throughput ranged from −0.7% for
cached checks to +2.5% for writes. The first corrected two-tenant run stopped
before measuring round two because the reference failed to bind its port.
[Startup failure](../../en-server/loadbench/results/mp13-schema-tenants-bind-failure.txt)
The [sequential comparison](../../en-server/loadbench/results/mp13-schema-sequential.json)
then passed all seven workloads with zero errors. The required `schema-read`
row recorded +4.7% throughput, 9.9% throughput spread and −1.1% p99 latency.
The [two-tenant retry](../../en-server/loadbench/results/mp13-schema-tenants.json)
used the same frozen binaries and settings and passed all seven workloads with
zero errors. Its throughput changes ranged from −0.3% for nested checks to
+1.8% for writes.


## Surprises & Discoveries

The preserved executable lost index access against the fixture after migration
0003. The benchmark now restores the historical access paths on all fixture
databases when comparing against `09a7d6b`.
[Fixture diagnosis](../../en-server/loadbench/results/mp13-legacy-index-fixture.md)


## Decision Log

- Decision: Add a route instead of adding fields to `GET /v1/schema`.
  Rationale: existing clients poll that route to compare text and hash. The model can be much
  larger, and most of them do not need it.
  Date: 2026-12-25
- Decision: Serve rewrite rules as structured JSON and caveat predicates as readable text.
  Rationale: clients navigate rules, for example to link one relation to another. They only
  display predicates, and En's evaluator remains the only interpreter of them.
  Date: 2026-12-25
- Decision: Report whether a relation is directly assignable, and do not label it "permission" or
  "relation".
  Rationale: the compiled model does not record which keyword the author used. Whether tuples can
  be stored on a relation follows from its rule, and is what a reader needs to know.
  Date: 2026-12-25


## Outcomes & Retrospective

The active model route, Haskell client and schema-reload tests work.
[IR-4](../improvement-requests/stabilize-the-preserved-baseline-performance-gate.md)
resolved the fixture issue tracked by FRIC-11. The frozen candidate passed the
single-store and two-tenant comparisons and the sequential schema-read check.


## Context and Orientation

A **schema** maps each object type to named relations. A relation has **allowed subjects**, the
subject shapes that may be stored on it, and a **rewrite**, the rule for who holds it. A **caveat** is
a named condition with typed parameters. The types are in `en-core/src/En/Schema/Types.hs`:
`Schema`, `Relation`, `AllowedSubject`, `Rewrite`, `CaveatDefinition` and `CaveatPredicate`.

- `en-servant/src/En/Schema/Api.hs` holds the existing route. Its handler reads the active schema from
  memory and cannot fail, so it is a plain `Get` with no error responses. The new route is the same.
- `en-servant/src/En/Servant/Seam.hs` defines `ActiveSchema`. Its `validSchema` field is the model to
  serve; `unValidSchema` from `En.Schema` opens it. Its `graph` carries the hash. Use one
  `ActiveSchema` value for the whole response, so a reload cannot mix two models.
- `en-core/src/En/Schema/Render.hs` renders schemas as Markdown and Mermaid. It has no function for
  caveat predicates.
- `rewriteContainsThis`, in `en-core/src/En/Schema.hs`, reports whether a rule uses stored tuples. It is
  private to that module.
- `en-servant/src/En/Servant/OpenApi.hs`, `docs/api/openapi.json` and `en-servant/test/Main.hs` describe
  and check the API. `just openapi` regenerates the document. `schema.hurl` in
  `en-servant/test/hurl/` tests the existing route against a running server.
- `en-client/src/En/Client.hs` is the Haskell client.

[ADR 13](../adr/0013-en-accepts-its-api-key-in-x-en-api-key-beside-bearer.md) requires
the route to advertise both credential headers and accept either. Any valid key
can already read the schema text. [ADR 11](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md#running-the-gate)
applies because this changes routing for the in-memory schema read.


## Plan of Work

### Milestone 1: the route

Export `rewriteContainsThis` from `En.Schema`, and add `renderCaveatPredicate :: CaveatPredicate ->
Text` to `En.Schema.Render` with a test covering every constructor.

Add the route and its wire types to `En.Schema.Api`. Walk the schema and render
predicates only in the new handler. Keep model conversion and encoding out of
startup, reload, ordinary authorization and the existing `schemaHandler`. The response has this form:

```json
{
  "hash": "…",
  "objectTypes": [
    {
      "name": "document",
      "relations": [
        {
          "name": "viewer",
          "directlyAssignable": true,
          "allowedSubjects": [
            {"objectType": "user", "relation": null, "wildcard": false},
            {"objectType": "group", "relation": "member", "wildcard": false}
          ],
          "rewrite": {"kind": "stored"}
        },
        {
          "name": "view",
          "directlyAssignable": false,
          "allowedSubjects": [],
          "rewrite": {
            "kind": "union",
            "children": [
              {"kind": "relation", "relation": "viewer"},
              {"kind": "arrow", "through": "parent", "relation": "view"}
            ]
          }
        }
      ]
    }
  ],
  "caveats": [
    {
      "name": "not_expired",
      "parameters": [{"name": "current_time", "type": "timestamp"}],
      "predicate": "context.current_time < payload.expires_at"
    }
  ]
}
```

The remaining rewrite kinds are `intersection` with `children`, `exclusion` with `base` and
`subtract`, and `caveated` with `caveat` and `inner`. Parameter types are `text`, `bool`, `integer`,
`timestamp` and `enum`; an `enum` also has `values`. Order types, relations and caveats by name so
that responses are stable. Object types without relations, such as `user`, must be present.

Add the OpenAPI schemas, `conforms` cases for each rewrite kind, and Hurl assertions. Add a test that
swaps the active schema and sees the hash and model change together.

### Milestone 2: client and documentation

Add `readSchemaModel` to `EnClient`. Extend "Reading the schema a server is running" in
`docs/user/service-and-operations.md`, and update the capability record
`docs/capabilities/servant-http-api.md` and its log.


## Concrete Steps

From the repository root, inside the development shell:

```bash
cabal build all
cabal test en-core-interface-tests en-servant-tests
just openapi
just loadbench-smoke
nix fmt
```

With the local services running:

```bash
just hurl
curl -sS -H "Authorization: Bearer $EN_API_KEY" localhost:8080/v1/schema/model
```

After smoke testing, set `run=schema-model` and run the
[ADR 11 comparison](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md#running-the-gate)
on the final server. Record the revision and JSON paths here. Separately report
the new route's elapsed time and response size on the fixture schema.

Use the trailers `MasterPlan:`, `ExecPlan:` and
`Intention: intention_01maqnjd1jemf91fk34z05rrrx` on every commit.


## Validation and Acceptance

- For the kikan fixture schema, every type, relation and caveat in the source appears in the response.
- `hash` equals the one returned by `GET /v1/schema`.
- After a reload with `SIGHUP`, both routes report the new hash.
- `GET /v1/schema` is byte-for-byte unchanged for the same schema.
- Both three-round paired runs against `09a7d6b` pass, including two-tenant mode,
  with zero errors. Require the sequential `schema-read` verdict to pass because
  paired traffic can mask slower routing on this endpoint.
- A request without a key gets `401`.


## Idempotence and Recovery

The route only reads memory. All changes are additive, and reverting them affects no stored data. If
`docs/api/openapi.json` conflicts with other work, discard it and rerun `just openapi`.


## Interfaces and Dependencies

No prerequisite plan and no new package. At the end these exist: `readSchemaModel` in `SchemaRoutes`
and `EnClient`; `SchemaModelWire` and its parts in `En.Schema.Api`; `renderCaveatPredicate` in
`En.Schema.Render`; and `rewriteContainsThis` exported from `En.Schema`. The main consumer is
`mori://shinzui/en-ui`, which uses the model for its schema page and to offer valid choices when
asking about access.

**Revision note (2026-12-26).** Keep conversion on demand and measure the cost of
routing existing requests after adding the model endpoint.
