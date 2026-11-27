---
title: "En accepts its API key in X-En-Api-Key beside Bearer"
status: accepted
date: 2026-11-27
authors: [shinzui]
related:
  - docs/plans/71-accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md
  - docs/improvement-requests/accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md
  - docs/adr/0009-tenancy-is-a-property-of-the-standalone-host.md
  - docs/adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md
  - mori://shinzui/nagare/plans/216-reach-en-through-the-api-server-s-service-proxy-instead-of-a-port-forward
---

# ADR 13 — En accepts its API key in `X-En-Api-Key` beside Bearer

## Status

Accepted, 2026-11-27. Implemented by
[ExecPlan 71](../plans/71-accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md).

## Context

The Kubernetes API server's service proxy authenticates the caller and then removes the
`Authorization` header before forwarding the request to En. The proxy allows operators to
reach a private En Service through Kubernetes identity and RBAC on `services/proxy`.
En still needs its own key to identify the caller and enforce the key's permissions.

## Decision

Bearer remains the default. En also accepts the same configured API key verbatim in
`X-En-Api-Key`. All credential headers must parse and agree on one secret. Identical
duplicates are allowed. A missing key, malformed bearer credential, unknown key, or
disagreement yields the existing `401` problem with `WWW-Authenticate: Bearer`.

`presentedSecret` in `en-server/app/Middleware.hs` owns credential extraction for legacy
mode, tenant mode, and operator scrape keys. It uses the same `constEq` primitive as the
configured-key comparison. For equal-length values, this prevents matching prefixes
from affecting comparison time when a trusted proxy injects one of the credentials.
`En.Servant.OpenApi.apiKeyHeaderName` owns the spelling in both middleware and OpenAPI.
En accepts keys only through the two headers. Query strings and cookies are outside the
credential interface.

## Consequences

The OpenAPI document advertises `bearerAuth` and `apiKeyAuth` as alternatives for every
protected operation. Probes stay public. A request with two differing `Authorization`
headers now receives `401`, even when the first value is valid. Both carriers resolve to
the same key identity, permissions, rate-limit bucket, and tenant under
[ADR 9](0009-tenancy-is-a-property-of-the-standalone-host.md).

Any future carrier requires an update to `presentedSecret` and this decision. Treat both
headers as secrets in logging and tracing, including at proxies that forward them.
