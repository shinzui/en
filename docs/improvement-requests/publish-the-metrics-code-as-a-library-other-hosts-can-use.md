---
type: Improvement Request
title: Publish the metrics code as a library other hosts can use
description: >-
  Move en-server's metrics code into a library package, so that a host embedding En, such as Kikan-En, serves the same Prometheus families, labels and buckets from the same code instead of reimplementing them.
timestamp: "2026-12-26T04:46:58Z"
generated:
  by: process:claude-code
  at: "2026-12-26T04:46:58Z"
requestId: IR-3
status: completed
completedAt: "2026-12-26T16:28:16Z"
resolution: >-
  Plan 83 delivered en-metrics and adopted it in the standalone host. The
  independent consumer tests verify the public registry, classifier, operation
  and scrape APIs. The middleware and tenant suites verify authenticated scoping
  and recovery. The single-store, two-tenant and sequential ADR 11 comparisons
  of cb549fa against 09a7d6b passed with zero errors.
targetPlan: docs/plans/83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md
origin: mori://shinzui/kikan-en
originPlan: mori://shinzui/kikan-en/plans/17-serve-prometheus-metrics-by-route-and-permission
acceptanceCriteria:
  - id: AC-1
    statement: >-
      A library package outside en-server and separate from en-servant exposes the metrics registry, the request-recording middleware, the engine-operation wrapper and the scrape route. The host creates each registry explicitly, and the package keeps no process-global state.
    verification: >-
      A test-suite that depends on the package but not on en-server creates two registries, records into one, and finds the other empty.
  - id: AC-2
    statement: >-
      A host can supply the path label for routes En does not serve and fall back to En's own labelling for generic routes. A path neither recognizes is labelled other.
    verification: >-
      A test labels one host route, one En route and one unknown path through the public interface and finds the three expected labels in the rendered scrape.
  - id: AC-3
    statement: >-
      A host can wrap an existing Env so that checkOperation, lookupWithDeadlineOperation and lookupSubjectsWithDeadlineOperation are measured by operation, object type, permission and result. Pairs the graph does not define are labelled unknown, and failures are rethrown unchanged.
    verification: >-
      A test wraps an Env over the in-memory store, runs one defined check, one check of an invented permission and one failing operation, and compares the samples and the error with the unwrapped Env.
  - id: AC-4
    statement: >-
      The scrape route renders cache counters the host supplies and performs no authentication of its own.
    verification: >-
      A test scrapes with host-supplied counters and no credential. The existing en-server tests still show /metrics requiring an API key there.
  - id: AC-5
    statement: >-
      en-server uses the same package, with no change to its families, labels, authentication or per-tenant separation beyond those plan 81 makes.
    verification: >-
      The existing middleware and tenant suites pass, no second renderer remains in en-server/app, and the A/B gate of ADR 11 passes.
links:
  - mori://shinzui/en/plans/81-measure-en-server-by-operation-and-permission
  - mori://shinzui/en/masterplans/13-make-en-decisions-explainable-and-measurable
  - mori://shinzui/kikan-en/okf/improvement-requests/concepts/IR-14
reviews:
  - kind: model
    reviewer: process:codex-cli
    reviewed_at: "2026-12-26T07:31:41Z"
    document_timestamp: "2026-12-26T04:46:58Z"
    scope: content-and-metadata
    outcome: commented
    provider: openai
    model: gpt-6.2-sol
    effort: unspecified
    context: >-
      Verified the public library and standalone functional criteria. The performance criterion remains open because the preserved server returned pool acquisition errors during the comparison.
---

# Publish the metrics code as a library other hosts can use

`mori://shinzui/kikan-en` embeds En's libraries in its own server and has been asked, in
`mori://shinzui/kikan-en/okf/improvement-requests/concepts/IR-14`, to serve `GET /metrics` with the
same names, labels and buckets as `en-server`. Its maintainer decided that it should share En's code
instead of writing a second implementation. It cannot do so today, because the code is
`en-server/app/Metrics.hs`, inside an executable.

## Timing

**Please decide this before
[plan 81](../plans/81-measure-en-server-by-operation-and-permission.md) starts.** That plan adds the
histograms and the `en_engine_*` families, and as written it puts them in the executable too. Building
them in a library is cheaper than moving them afterwards.
[MasterPlan 13](../masterplans/13-make-en-decisions-explainable-and-measurable.md) asks for the same
order. Kikan-En serves no `/metrics` until the library exists.

## What a host needs

1. **A registry it creates itself**, with no process-global state. Kikan-En runs two listeners over one
   registry.
2. **Request-recording middleware with a path label the host supplies**, plus En's own labelling
   function. Kikan-En serves routes En does not know, such as `/v1/hanmoto/check`, and all of them would
   otherwise be counted as `other`.
3. **A wrapper of roughly `Env es -> Env es`** that measures the three operations. Kikan-En builds its
   own `Env`, so a wrapper tied to `buildRuntime` in `Tenant.hs` would not reach it.
4. **A scrape route that takes the host's cache counters and does not authenticate.** `en-server` uses API
   keys, while Kikan-En uses Shomei scopes.

The package name, module layout and exact types are En's to choose. `en-metrics` is a suggestion. A
package of its own keeps the code out of the build of embedders that do not want it.

## What this changes in existing decisions

- MasterPlan 13's design decision 3 says "Libraries gain no tracer and no metrics registry". The second
  half needs amending: an optional package may provide a registry that the host creates and owns.
- [ADR 5](../adr/0005-telemetry-configuration-and-provider-lifetimes-belong-to-the-standalone-host.md)
  can stand. `en-core`, `en-postgres` and `en-servant` still gain nothing, and the host still decides
  configuration and lifetime.
- [ADR 9](../adr/0009-tenancy-is-a-property-of-the-standalone-host.md) keeps tenancy in `en-server`, but
  the renderer merges several tenants into one exposition with `Source`. The package must still let
  `en-server` do that. Whether it knows the word "tenant" or only accepts extra labels per source is En's
  choice.

## Not requested

Tracing (plan 81's Milestone 3), new metric families beyond plan 81's, or any change to how `en-server`
authenticates a scrape.
