---
title: "Standalone authorization server"
type: Capability
description: "A deployable HTTP service over the libraries with startup-validated configuration, API-key auth, rate limiting, optional TLS, health and readiness probes, Prometheus metrics, JSON request logging, graceful shutdown, background GC, and optional serving of several isolated tenants from one process."
generated:
  by: openai/gpt-6.2-sol
  at: "2026-11-27T12:12:47Z"
capabilityId: CAP-20
provider: mori://shinzui/en
status: shipped
stability: experimental
since: unreleased
packages:
  - en-server
  - en-metrics
interface:
  - en-server serve
requires:
  - CAP-13
  - CAP-18
evidence:
  - kind: module
    resource: en-server/app/Config.hs
    proves: Every environment variable is parsed and validated at startup — deadline ordering, pool, TLS, rate limit, maintenance, auth, and Biscuit TTL ordering — with unknown-variable warnings and a refusal to enable minting without caller authentication.
  - kind: module
    resource: en-server/app/Middleware.hs
    proves: "Constant-time API-key authentication from `Authorization: Bearer` or `X-En-Api-Key`, read-only keys rejected on write routes, exempt probe paths, and a token-bucket rate limiter keyed by caller."
  - kind: module
    resource: en-metrics/src/En/Metrics.hs
    proves: A Prometheus endpoint publishing request counts, HTTP and permission latency histograms, engine outcomes and live cache statistics.
  - kind: test
    resource: en-server/test/TenantSpec.hs
    proves: "Two tenants in one process, each selected by its API key, cannot read, write, validate against or invalidate each other's state, and one tenant's storage fault leaves the other serving; the guide's two-tenant example starts and is isolated."
  - kind: module
    resource: en-server/app/Tenant.hs
    proves: "One complete single-datastore stack per tenant, a slot that keeps a tenant unavailable and retries its store, and per-tenant probes and metrics sources."
  - kind: guide
    resource: docs/user/service-and-operations.md
    proves: "Running the server: configuration, pooling, probes, shutdown, logging, metrics, background maintenance, auth, rate limiting, and TLS."
---

# Standalone authorization server

`en-server` is a thin application layer that wires [the engine](check-decisions-with-caveats.md)
over [the PostgreSQL store](postgres-tuple-store.md) and serves
[the Servant API](servant-http-api.md). It ships with a built-in demo schema so it starts
without configuration, and takes a real one via `EN_SCHEMA_PATH`.

What it adds beyond the API:

- **Configuration validated at startup.** Misordered deadlines, a TTL maximum below the default,
  or minting enabled without caller authentication all refuse to start rather than serving.
- **Authentication and rate limiting.** En compares API keys from `Authorization: Bearer`
  or `X-En-Api-Key` in constant time, rejects read-only keys on write routes, and enforces a
  per-caller token bucket.
- **Probes.** Liveness always answers; readiness reflects store reachability.
- **Observability.** Prometheus metrics including cache stats, optional OpenTelemetry spans
  named by Servant route and exported over OTLP, and bounded JSON request logs carrying the
  active trace and span identifiers. Probe paths are excluded.
- **Graceful shutdown** on signal, and a **background maintenance loop** that reclaims
  tombstoned rows in bounded batches and advances the GC horizon.
- **Tenants.** With `EN_TENANTS`, one process serves several tenants, each with its own
  schema, database and keys, selected by the caller's key; logs, metrics and spans carry the
  tenant. Tenants share the process's CPU and memory (docs/adr/0009, docs/adr/0010).

## Limits

- Authentication is static API keys from configuration. There is no key-management API, no
  rotation endpoint, and no per-key scoping beyond read-only vs read-write.
- Rate limiting is per-process, so N replicas permit N times the configured rate.
- The GC horizon the maintenance loop advances is what bounds
  [consistency token](consistency-tokens-and-snapshot-reads.md) lifetime — tuning it too
  aggressively invalidates tokens still in flight.
