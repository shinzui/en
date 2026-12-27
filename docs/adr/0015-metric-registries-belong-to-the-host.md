---
title: "Metric registries and scrape access belong to the host"
status: accepted
date: 2026-12-26
authors: [shinzui]
related:
  - docs/plans/81-measure-en-server-by-operation-and-permission.md
  - docs/plans/83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md
  - docs/adr/0005-telemetry-configuration-and-provider-lifetimes-belong-to-the-standalone-host.md
  - docs/adr/0009-tenancy-is-a-property-of-the-standalone-host.md
---

# ADR 15 — Metric registries and scrape access belong to the host

## Status

Accepted, 2026-12-26.

## Context

Standalone and embedded deployments need the same request and authorization
measurements. Each host already owns the request path, storage, caches and caller
credentials. Tenants require isolated registries that survive storage recovery.

## Decision

The optional `en-metrics` package provides explicit registries, WAI middleware,
an operation wrapper for an existing Servant environment, and Prometheus
exposition. Hosts allocate the registries, select the sources, install
authentication and supply live cache readers. A standalone tenant slot keeps
its registry when it replaces its application stack. Provider configuration
continues to follow [ADR 5](0005-telemetry-configuration-and-provider-lifetimes-belong-to-the-standalone-host.md).

Route labels come from fixed groups. A host can supply a fixed route table for
its own routes. Engine labels identify the operation and a schema-declared
object type and permission from that invocation's schema snapshot. Missing
pairs share `unknown` labels. Outcomes use a fixed set of result labels.
Histograms contain cumulative buckets through `+Inf`, an exact duration sum
and an observation count. Tenant labels are appended when a source names a tenant.

When OpenTelemetry is enabled, the standalone host annotates the request's
server span for a check or lookup with `en.object_type`, `en.permission` and
`en.result`. The `instrumentEnvWith` callback receives the same bounded labels
and result that the registry just recorded. This keeps classification in
`en-metrics` and provider ownership in the host.

Reads that reach the PostgreSQL interpreter emit child spans
for probes, object-relation reads and reverse reads. Each client span names
PostgreSQL, the schema type and relation, and the number of rows returned by a
successful read. A failed read has a fixed error status and omits the row
count and exception event. Operation and store
attributes omit object and subject identifiers, caveat contexts, tokens, query
values and exception details.

## Consequences

A host can share one registry between applications or keep each application in
its own registry. The wrapper measures the operation that actually ran,
including a cache hit. Metrics expose schema names and aggregate outcomes.
The data is in-process and resets with the host.

The standalone host constructs traced stacks under one provider, including
stacks created during tenant recovery. Tuple-cache hits skip the store spans.
Deployments with OpenTelemetry disabled use an untraced stack. The default
OTLP path evaluates each record and its row count before enqueueing it so the
queue does not retain database results. This adds a bounded export queue and
requires testing both the direct encoder and the SDK path.
