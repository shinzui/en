---
id: 71
slug: accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards
title: "Accept the API key in a header the Kubernetes API server forwards"
kind: exec-plan
created_at: 2026-10-28T20:07:14Z
intention: "intention_01m621z2x8e3nsfz0af3b2xh8m"
provenance:
  created_by:
    model: "claude-fable-5-1"
    harness: "claude-code"
    at: 2026-10-28T20:07:14Z
  revisions:
    - model: "claude-fable-5-2"
      harness: "claude-code"
      at: 2026-11-26T14:39:10Z
      mode: "update"
      note: "Unify the two authenticators behind presentedSecret so tenant mode gains the header; reuse the existing middleware suite; add ADR 11 A/B gate; ADR renumbered to 13"
    - model: "gpt-6.2-sol"
      harness: "codex-cli"
      at: 2026-11-27T12:09:07Z
      mode: "implement"
      note: "Implement shared API-key carriers, publish the OpenAPI contract, and record acceptance evidence."
---

# Accept the API key in a header the Kubernetes API server forwards

This ExecPlan is a living document. The sections Progress, Surprises & Discoveries,
Decision Log, and Outcomes & Retrospective must be kept up to date as work proceeds.
If durable project context changes, update or create ADRs in docs/adr/ in the same change.

It implements improvement request IR-1,
[docs/improvement-requests/accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md](../improvement-requests/accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md)
(canonical handle `mori://shinzui/en/okf/improvement-requests/concepts/IR-1`), raised by the
Nagare platform (`mori://shinzui/nagare`). Its four acceptance criteria, AC-1 to AC-4, are the
acceptance of this plan; each milestone below names the criteria it discharges.


## Purpose / Big Picture

`en-server` is the standalone authorization service in this repository. Every request to it
must carry an API key, and today the key can arrive in exactly one place: the HTTP header
`Authorization: Bearer <secret>`. That is a problem for one real deployment. Nagare runs
`en-server` inside a Kubernetes cluster and reaches it through the Kubernetes API server's
*service proxy*, the API server's built-in feature that forwards an HTTP request to a Service
inside the cluster after authenticating the caller with their own kubeconfig credentials. The
API server deletes the `Authorization` header once it has authenticated the caller (the
Kubernetes source is `k8s.io/apiserver/pkg/endpoints/filters/authentication.go`, in
`withAuthentication`: `req.Header.Del("Authorization")`), so En never sees the key and answers
`401`. Nagare's command-line tool therefore opens a `kubectl port-forward` for every single
call, which costs about a second each time and a page of readiness and teardown logic.

After this plan, a caller may present the same key in a second header, `X-En-Api-Key: <secret>`,
which the API server forwards untouched. Both headers authenticate against the same configured
keys with the same roles, the same constant-time comparison and the same caller identity.
`Authorization: Bearer` remains the default and the documented first choice; the new header is
for callers behind a proxy that consumes `Authorization`. The published OpenAPI document declares
the second scheme so a client can discover it before relying on it, and the server documentation
explains when to use it.

The change was reviewed against the user's condition that it must fit En and must not be a hack,
and reviewed again on 2026-11-26 after tenant mode landed (see the revision note at the end).
It fits, in one specific shape. `en-server/app/Middleware.hs` now has two authenticators,
`authenticate` for a server without tenants and `authenticateRoute` for tenant mode, and each
repeats the same two lines that read `Authorization`. This plan first folds those two lines into
one function, `presentedSecret`, which becomes the only place in En that knows which headers may
carry a key, and turns the two authenticators into one. The second header is then a change to
that one function, and legacy mode, tenant mode and the operator's metrics-scrape keys all gain
it by construction, with no handler, route, configuration variable, key tier or error touched.
The OpenAPI vocabulary it uses, an
`apiKey` security scheme located `in: header`, is a first-class part of OpenAPI 3.1, so the
contract stays honest and machine-readable. The alternatives considered on the Nagare side, a
host port, a subnet route or an ingress on the operator's private network, would expose En's
write API to every device on that network with only the key as the gate, whereas the API server
keeps a client certificate and role-based access control in front of En. The Decision Log records
the rules that keep the second header from weakening the perimeter: a request may carry either
header, or both when they agree, and nothing else.

You can see it working in three ways once the plan is complete. Start a server with the
documented key variables and the request below answers `200`:

```bash
curl -sS -H 'X-En-Api-Key: writer-secret-0123456789' http://127.0.0.1:18081/v1/schema
```

`GET /v1/openapi.json` lists `apiKeyAuth` beside `bearerAuth` under
`components.securitySchemes`, and every authenticated operation accepts either. And the existing
`en-server-middleware-test` suite, the tenant black-box suite and the Hurl suites prove, in the
repository's own checks, that both headers behave identically with and without tenants.


## Progress

- [x] Milestone 1 (AC-1, AC-2): one `presentedSecret` in `en-server/app/Middleware.hs` reads the
      secret from `Authorization: Bearer` or `X-En-Api-Key` and refuses disagreeing or malformed
      credentials; one `authenticate` serves both `authMiddleware` and `tenantAuthMiddleware`;
      a new group in `en-server/test/MiddlewareSpec.hs` proves both headers produce identical
      responses and caller identity through both middlewares. Acceptance:
      `cabal test en-server-middleware-test` passes with the cases listed under Milestone 1,
      the server builds with no new warnings, and the ADR 11 A/B runs report no regression.
      On 2026-11-27 the shared middleware passed all 32 tests and the configuration suite
      passed all 49. The [legacy paired run](../../en-server/loadbench/results/api-key-header-paired.json)
      and [two-tenant paired run](../../en-server/loadbench/results/api-key-header-paired-tenants.json)
      each reported `RESULT: PASS (7 workloads, 3 paired rounds)`.
      The [sequential run](../../en-server/loadbench/results/api-key-header-sequential.json)
      reported `RESULT: PASS (7 workloads, 3 rounds)`. Its gating `schema-read` row passed
      at −12.6% median throughput against a 48.2% tolerance from the observed spread.
- [x] Milestone 2 (AC-3): `withSecurityScheme` in `en-servant/src/En/Servant/OpenApi.hs`
      declares `apiKeyAuth` (`type: apiKey`, `in: header`, `name: X-En-Api-Key`) beside
      `bearerAuth`, every non-probe operation lists both as alternatives, probes keep none,
      `docs/api/openapi.json` is regenerated, and the en-servant OpenAPI test asserts all of it.
      On 2026-11-27 `cabal test en-servant-tests` passed, `just openapi` found no drift,
      and a structural diff verified 12 protected operations and two public probes.
- [x] Milestone 3 (AC-1, AC-3 over a real socket): the Hurl safe suite authenticates one request
      with the new header and asserts the live document's `apiKeyAuth` scheme; the perimeter
      suite covers the new header's success, read-only refusal, unknown secret, and the
      both-headers rules; `en-server-tenant-tests` shows the new header selecting a tenant in a
      real two-tenant process. On 2026-11-27 `just start-and-test` passed six files and
      16 requests on port 18082, the perimeter suite passed all 10 requests on port 18081,
      and all 23 tenant tests passed with the preserved baseline set.
- [x] Milestone 4 (AC-4, closure): `docs/user/service-and-operations.md` documents the header
      with a runnable curl example and the proxy path, the capability catalog entry is updated,
      ADR 13 records the two-carrier decision, and IR-1 is marked `completed` with evidence.
      Acceptance: the documented curl succeeds against a server started with the documented
      variables, the IR bundle passes strict validation, the capabilities diagnostic is
      identical before and after the edit, and ADR 13 is linked from here. On 2026-11-27 the
      guide's request returned `200` with the documented read-only key and `401` without it.
      Capabilities validation produced the pre-existing `okf_version` diagnostic, and strict
      validation passed for both improvement request concepts after closing IR-1.


## Surprises & Discoveries

- 2026-11-26, before implementation: the tree moved under this plan. MasterPlan 12 (plans 72 to
  76) added tenant mode after the plan was written, and with it a second authenticator,
  `authenticateRoute`, a tasty suite `en-server-middleware-test` that already compiles
  `Middleware.hs`, ADRs 9 to 12 (so this plan's ADR is 13), a second concept in the IR bundle,
  and ADR 11's rule that an authentication change is judged by a load-benchmark A/B. As
  originally written the plan changed only `authenticate`, so a server started with
  `EN_TENANTS` would have advertised `apiKeyAuth` in its OpenAPI document while answering `401`
  to it. Evidence: `en-server/app/Middleware.hs` (`authenticateRoute`), `en-server/en-server.cabal`,
  `ls docs/adr`. The plan was revised the same day; see the Decision Log and the revision note.
- 2026-11-27: rebuilding the bearer-only refactor reproduced the existing `-Worphans`
  diagnostic at `en-server/app/Main.hs:81` for `HasEndpoint (RelayPage ... :> sub)`.
  The changed middleware and OpenAPI code introduced no build warnings.
- 2026-11-27: `just start-and-test` could not start the server because Cabal resolved
  `cabal list-bin en-server` to the package's multiple executables and tests. The
  Process Compose override now selects `en-server:exe:en-server` explicitly (FRIC-6 in
  `docs/friction-log/`). The live acceptance run also used a temporary readiness-port
  override because another process owned port 8080 (FRIC-5 in `docs/friction-log/`).
- 2026-11-27: the first A/B attempt used the shared Cabal output, which was relinked while
  the legacy measurement was running. The reported pass combined check-direct throughput
  ratios of 0.998, 1.004 and 0.524. The following two-tenant run reported a 58.3% write
  throughput regression, consistent with the drop in the last legacy round. The recorded
  artifact change invalidates the first gate attempt (FRIC-7 in `docs/friction-log/`).
  A short diagnostic using an isolated build passed all seven workloads, with write throughput
  up 1.2% against the same baseline. The full runs use fixed copies of those binaries.
- 2026-11-27: the sequential `schema-read` median was 22,938.5 requests per second on the
  baseline and 20,044.2 on the candidate. Its 48.2% spread-derived tolerance admits the
  observed 12.6% drop. The measurement passes the specified gate and leaves uncertainty
  about the size of any throughput difference on this route.


## Decision Log

- Decision: Accept IR-1 and implement it in En rather than asking Nagare to work around it.
  Rationale: the request needs a server-side change by construction, since the proxy deletes
  the only header En reads. The change is confined to the credential-parsing step the middleware
  was designed to let evolve, uses standard OpenAPI vocabulary, adds no configuration or key
  tier, and the rejected alternative (exposing En on a private network) replaces a client
  certificate plus RBAC with a bare key as the only gate.
  Date: 2026-10-28

- Decision: A request authenticates only when every credential it presents is the same secret.
  Concretely, `authenticate` collects one candidate secret from each `Authorization` header
  (which must parse as `Bearer <secret>`) and each `X-En-Api-Key` header (taken verbatim). If
  there are no candidates, if any `Authorization` header is not a well-formed bearer credential,
  or if two candidates differ, the request is unauthenticated. Identical duplicates are allowed.
  Only then is the single candidate compared, in constant time, against the configured keys.
  Rationale: this satisfies AC-2 and closes the gaps AC-2 does not spell out. A request that
  would be rejected today (malformed or wrong `Authorization`) can never be rescued by adding a
  second header, and a request carrying two different valid keys does not get to pick the
  stronger one. The proxy case never carries `Authorization` at all, so the strict rule costs it
  nothing. The candidates are compared to each other with the same constant-time primitive as
  the key check, so there is one comparison discipline to reason about.
  Date: 2026-10-28
  Amended 2026-11-26: two consequences made explicit. First, the rule tightens one case that is
  accepted today: a request with two `Authorization` headers is currently judged by the first
  alone, and will be refused unless both are well-formed bearer credentials for the same secret.
  No legitimate client sends two, and "first one wins" is exactly the ambiguity the rule exists
  to remove. Second, the constant-time comparison between candidates is required, not merely
  tidy: a proxy may inject the real key into one header while the client controls the other,
  and an early-exit comparison between the two would let that client learn the injected key
  from response timing.

- Decision: Exactly one function, `presentedSecret :: Request -> Maybe ByteString` in
  `en-server/app/Middleware.hs`, knows which headers carry a key, and exactly one function,
  `authenticate :: (a -> ApiKey) -> [a] -> Request -> Maybe a`, matches the presented secret
  against configured entries. `authMiddleware` calls it over keys and `tenantAuthMiddleware`
  over tenant routes; `authenticateRoute` is deleted.
  Rationale: tenant mode copied the two header-reading lines into a second authenticator.
  Adding a carrier to one copy would leave the other silently bearer-only, and the consumer
  that raised IR-1 (Nagare) is also the deployment IR-2 built tenant mode for, so the tenant
  path is the one that most needs the header. Folding the copies together first makes the
  feature a change to a single pure function and makes "every mode accepts the same carriers"
  true by construction instead of by test. It also gives ADR 13 a precise rule for the future:
  a new carrier is a change to `presentedSecret` and nothing else. The per-request work stays
  one pass over the headers and the same single scan over the key list that ADR 9 relies on.
  Date: 2026-11-26

- Decision: The change passes ADR 11's A/B gate before Milestone 1 is complete, against the
  preserved baseline binary built from commit `09a7d6b`, which is not rebased.
  Rationale: [ADR 11](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md)
  names authentication among the request-path changes that are judged by
  `en-server-loadbench ab`, not by reading code. The new check replaces a `lookup` that stops
  at the first `Authorization` header with a pass over every header, on every request, so the
  claim that existing bearer callers pay nothing is one the instrument must make. The
  benchmark's workloads send only `Authorization: Bearer`, which is the population whose cost
  matters. Keeping the recorded baseline means the verdict is cumulative with tenant mode's,
  which is the stricter reading.
  Date: 2026-11-26

- Decision: Keep the header name `X-En-Api-Key`, owned by one exported constant,
  `apiKeyHeaderName` in `En.Servant.OpenApi`, that both the OpenAPI declaration and the
  middleware use.
  Rationale: RFC 6648 discourages new `X-` header names, but the consumer contract in
  `mori://shinzui/nagare/plans/216-reach-en-through-the-api-server-s-service-proxy-instead-of-a-port-forward`
  already names this header, En's existing own headers (`X-En-Caller`, `X-Request-Id`) use the
  prefix, and `X-API-Key` is the de-facto convention the `apiKey` scheme was designed for.
  Renaming would buy conformance with a recommendation at the price of a cross-repository
  coordination. One constant stops the contract and the enforcement from drifting apart; the
  en-servant test pins its literal value and the Hurl suites pin both ends over a socket.
  Date: 2026-10-28

- Decision: The `401` response is unchanged, including `WWW-Authenticate: Bearer`.
  Rationale: RFC 7235 requires a `401` to carry at least one challenge naming an authentication
  *scheme*. `Bearer` is the one registered scheme En supports; a secret in a custom header is not
  a scheme and has no challenge syntax. Bearer remains the documented default, so advertising it
  alone is accurate.
  Date: 2026-10-28

- Decision: Test the middleware with a new `en-server-tests` suite that compiles
  `en-server/app/Middleware.hs` directly (`hs-source-dirs: test app`), rather than moving the
  module into `en-servant` or splitting `en-server` into an internal library and an executable.
  Rationale: `en-server` has no test suite today, and AC-1 asks for one. The middleware is an
  `en-server` concern (its key tiers come from `en-server`'s environment), so it does not belong
  in the library package an embedding host uses. Splitting the executable is a larger
  restructuring with no other motivation. Compiling one small module twice is the standard Cabal
  pattern and costs nothing observable.
  Date: 2026-10-28
  Superseded 2026-11-26: plan 73 added `en-server-middleware-test` (`en-server/test/MiddlewareSpec.hs`,
  tasty and tasty-hunit, `hs-source-dirs: test app`), which is this decision already carried
  out. The carrier cases join that suite as one new test group; no suite, Cabal stanza or
  dependency is added.

- Decision: `en-client` is unchanged.
  Rationale: IR-1 does not ask for it. `En.Client` leaves credentials to the caller's
  `ClientEnv` (its module header says a rejected key surfaces as a transport error), so a caller
  that wants the new header sets it where it sets `Authorization` today.
  Date: 2026-10-28


## Outcomes & Retrospective

The shared credential reader, OpenAPI contract, and over-HTTP checks are in
`91b3a5d` and `4866908`. The operator guide and ADR 13 document the direct and Kubernetes
proxy forms in `6ff79a3`. The fixed-binary ADR 11 runs passed against the preserved
`09a7d6b` baseline, and IR-1 is complete. The bench runner, candidate, and baseline matched
their initial digests throughout the repeated gate.

FRIC-5 was accepted for the local run using a free port and a temporary readiness override.
FRIC-6 was resolved by qualifying the Cabal executable target in the Process Compose override.
FRIC-7 was resolved by isolating the Cabal build and measuring fixed copies. ADR 11 records
the practice so future gates use one candidate across all rounds.


## Context and Orientation

**Vocabulary.** *en-server* is the deployable service built from `en-server/app/`. A *WAI
middleware* is a function that wraps the whole HTTP application and may inspect or answer a
request before the application sees it; En's authentication is one such wrapper. An *API key* is
a shared secret configured by name in two tiers: `EN_API_KEYS_READ_WRITE` holders may call every
endpoint, `EN_API_KEYS_READ_ONLY` holders only the query endpoints. The *caller header* is
`X-En-Caller`: after a key is verified the middleware deletes any client-supplied value and sets
it to the key's name, so inner layers (rate limiting, logging) know who is calling without
seeing the secret. A *security scheme* is OpenAPI's description of how a client authenticates;
an operation's `security` list names the schemes it accepts, and several entries mean "any one of
these". *Hurl* is the command-line HTTP test tool the repository uses for black-box API checks.
An *OKF bundle* is a directory of Markdown documents governed by a profile that `okf validate`
enforces; `docs/improvement-requests/` and `docs/capabilities/` are two such bundles.

**The authentication path today.** `en-server` runs in one of two modes, chosen by
configuration in `runServe` (`en-server/app/Main.hs`). Without `EN_TENANTS` it is one implicit
stack (called *legacy mode* in the code and in ADR 9) wrapped in `authMiddleware`. With
`EN_TENANTS` it serves several *tenants*, independent authorization owners each with its own
database, schema and keys, and wraps them in `tenantAuthMiddleware`, which receives a list of
`TenantRoute` values: each pairs one configured key with the application of the tenant that owns
it, so the key that authenticates a request is also the only thing that selects its tenant. An
operator's *scrape key* (`EN_METRICS_KEYS`) is one more `TenantRoute`, paired with `scrapeOnly`,
an application that serves `GET /metrics` and refuses everything else. Both middlewares are in
`en-server/app/Middleware.hs` and both sit outside rate limiting and the request logger.

For every request whose raw path is not one of the health probes (`isExemptPath`, sourced from
`Servant.Health.Paths.healthRawPaths`), `authMiddleware` calls `authenticate` and
`tenantAuthMiddleware` calls `authenticateRoute`. The two differ only in what they search:

```haskell
authenticateRoute :: [TenantRoute] -> Request -> Maybe TenantRoute
authenticateRoute routes request = do
  header <- lookup hAuthorization (requestHeaders request)
  presented <- bearerSecret header
  find (\route -> constEq (route ^. #routeKey . #keySecret) presented) routes

authenticate :: [ApiKey] -> Request -> Maybe ApiKey
authenticate keys request = do
  header <- lookup hAuthorization (requestHeaders request)
  presented <- bearerSecret header
  find (\key -> constEq (key ^. #keySecret) presented) keys
```

`bearerSecret` requires `Bearer <secret>` (case-insensitive scheme, exactly two words), and
`constEq` is `Data.ByteArray.constEq` from the `ram` package, a comparison whose duration does
not depend on where two values first differ. No match answers the `401` problem document built
by `En.Servant.Problem.problemResponse specUnauthenticated`, whose headers (`problemHeaders` in
`en-servant/src/En/Servant/Problem.hs`) attach `WWW-Authenticate: Bearer` to every `401`. A
match with a `ReadOnly` key on a write route (`isWriteRequest`) answers the `403` problem;
otherwise `withCaller` rewrites `X-En-Caller` and the request continues to the stack or to the
matched tenant's application. Keys are parsed once at startup in `en-server/app/Config.hs`;
nothing in that file changes.

**The middleware's tests today.** `en-server/en-server.cabal` already has the suite
`en-server-middleware-test`, whose `main-is` is `en-server/test/MiddlewareSpec.hs`. It compiles
`Middleware.hs` straight from `app/` (`hs-source-dirs: test app`), uses `tasty` and
`tasty-hunit`, and drives a middleware with two small helpers defined at the bottom of the file:
`run :: Application -> Request -> IO Response` and `body :: Response -> IO LazyByteString`. It
has no case about which header carries a key. `en-server/test/TenantSpec.hs`
(`en-server-tenant-tests`) is the black-box suite that starts a real two-tenant `en-server`
against ephemeral PostgreSQL; its `requestWith client extraHeaders method path body` helper adds
`Authorization: Bearer` only when the client's `secret` is non-empty, so a request that carries
the key in another header needs no new helper. Its upgrade case needs the baseline binary named
by `EN_BASELINE_BIN`.

**The OpenAPI contract today.** `En.Servant.OpenApi.enOpenApi` in
`en-servant/src/En/Servant/OpenApi.hs` derives the document from the API type, then
`withSecurityScheme` adds the one fact the types cannot carry: it sets
`components.securitySchemes` to exactly `bearerAuth` (`SecuritySchemeHttp (HttpSchemeBearer
Nothing)`), prepends a `bearerAuth` requirement to every operation, and clears `security` on
the probe paths. The executable `en-openapi` (`en-servant/app/OpenApi.hs`) writes the document
to `docs/api/openapi.json` with sorted keys; `just openapi` regenerates it and fails if the
checked-in file drifts. The test `openApiDocumentTests` in `en-servant/test/Main.hs` asserts
"openapi defines exactly the bearerAuth security scheme", that every `POST` path and
`GET /v1/schema` carries `expectedSecurity` (`[{"bearerAuth": []}]`), and that the probe routes
have `security` equal to `null`. The checked-in document currently reads:

```json
"securitySchemes": {
  "bearerAuth": {
    "scheme": "bearer",
    "type": "http"
  }
}
```

**Black-box suites.** `en-servant/test/hurl/run.sh` (invoked by `just hurl`, and by
`just start-and-test` in `.github/workflows/hurl.yml`) formats every `.hurl` file with
`hurlfmt --check` and runs the read-only families `health`, `openapi`, `checks`, `lookups`,
`expands` and `schema` against a running server, injecting the key as the Hurl secret
`api_key`. `en-servant/test/hurl/perimeter/perimeter.hurl` is an opt-in suite run by hand
against a server started with separate read-write and read-only keys; its README gives the exact
startup and `--secret` commands. It already covers the public probe, missing and unknown bearer
credentials, a successful bearer read, and a read-only bearer refused on a write.

**What must not change, and why it does not.** The request logger (`logLine` in
`en-server/app/Observability.hs`) emits method, path, status, duration and `user_agent`, plus
the tenant and the verified caller name in tenant mode, so a secret in the new header is never
logged. The OpenTelemetry WAI middleware (`hs-opentelemetry-instrumentation-wai`) records
`User-Agent` and `Host` as span attributes and passes the other headers only to the trace-context
propagator (re-verified on 2026-11-26 against the library's `OpenTelemetry/Instrumentation/Wai.hs`),
so the new header does not reach traces either. Rate limiting keys its buckets by the verified
key name, which both headers produce identically. Metrics label by path. `en-client` sets no
credential header of its own.

**Documentation that describes authentication.** `docs/user/service-and-operations.md` describes
it in five places; find each by its heading, since line numbers drift. "Authentication, rate
limiting, and TLS" has the variable table, the bearer `curl` example, the three-row failure
table whose `401` row says "No `Authorization` header, a non-bearer scheme, or an unknown
secret", and a "Transport security" subsection that opens "Bearer keys are only as secret as the
transport that carries them". "Request logging" lists what never enters a log line
("`Authorization`, `Cookie`, private headers, ..."). "Serving several tenants" opens by saying
the tenant of a request is the tenant of the key that authenticated it. "Machine-readable
description" says the OpenAPI endpoint "requires a bearer key like any other endpoint". The
"Error responses" table has a `401` row reading "Missing, malformed, or unknown bearer key".
`docs/capabilities/standalone-authorization-server.md`
(CAP-20) lists `en-server/app/Middleware.hs` as evidence proving "Constant-time bearer-key
authentication" and has a bullet "Bearer API keys compared in constant time".

**The improvement request's lifecycle.** The IR bundle is governed by the
`coordination.improvementRequests` profile pinned at okf-profiles v0.12.0, whose `status` values
are `proposed`, `accepted`, `in-progress`, `completed`, `rejected`, `withdrawn` and
`superseded`; `completed` requires `completedAt` (RFC 3339 UTC) and recommends `resolution`;
`targetPlan` names the implementing plan. This plan's creation moved IR-1 from `proposed` to
`accepted` with `targetPlan` pointing here. Every content change to a bundle document bumps its
`generated.at` and appends a `log.md` entry with `okf log add`; the strict validation command is
in Concrete Steps.

**Architecture decision records.** `docs/adr/` is a plain filesystem corpus (no OKF profile):
one `NNNN-slug.md` per decision with `title`, `status`, `date`, `authors` and `related`
frontmatter, as in
[docs/adr/0004-en-s-health-probe-surface-is-owned-by-servant-health.md](../adr/0004-en-s-health-probe-surface-is-owned-by-servant-health.md).
Four existing records bear on this work. ADR 4 fixes that the probe routes under `/health` stay
unauthenticated and that middleware must take their paths from
`Servant.Health.Paths.healthRawPaths` rather than restating literals; this plan keeps the probes
exempt from both schemes and keeps using that constant.
[docs/adr/0007-generic-lens-labels-are-en-s-record-access-idiom.md](../adr/0007-generic-lens-labels-are-en-s-record-access-idiom.md)
fixes the record-access idiom new code must follow (`key ^. #keySecret`, never a field
selector).
[docs/adr/0009-tenancy-is-a-property-of-the-standalone-host.md](../adr/0009-tenancy-is-a-property-of-the-standalone-host.md)
fixes "routing by key only": no header, path segment or body field may select a tenant, and
authentication costs one scan over the key list. The new header carries the key itself, so it
selects a tenant only in the sense `Authorization` already does, and this plan keeps the single
scan.
[docs/adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md](../adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md)
requires a change to authentication to be judged by `en-server-loadbench ab` against the
preserved baseline binary `.dev/loadbench/en-server-baseline` (built from commit `09a7d6b` by
`en-server/loadbench/build-baseline.sh`): baseline and candidate run at the same time in
*paired* rounds, a workload whose median throughput ratio falls below one minus the tolerance is
a `REGRESSION`, and the one workload that isolates the middleware path, `schema-read`, is judged
by the older `--sequential` design because the paired design cannot resolve it.
[ADR 13](../adr/0013-en-accepts-its-api-key-in-x-en-api-key-beside-bearer.md) records the two
credential carriers and their agreement rule. The relevant fleet
patterns are `mori://shinzui/haskell-jitsurei/docs/api-openapi-from-types`
(the security scheme lives in the one generator module, as it does here),
`mori://shinzui/haskell-jitsurei/docs/api-hurl-integration-testing` (authentication cases belong
in an opt-in perimeter suite fed by `--secret`), and
`mori://shinzui/haskell-jitsurei/docs/api-rfc9457-problem-details` (a `401` carries
`WWW-Authenticate: Bearer`).

**Prior plans that built what this plan touches**, all checked in under `docs/plans/`: plan 33
added the key tiers and this middleware, plan 61 added `bearerAuth` to the OpenAPI document and
the problem-details `401`, plan 64 moved the probes to `servant-health`, plan 66 wrote the
Hurl suites, plan 72 built the load benchmark, and plan 73 added tenant mode, `TenantRoute`,
`authenticateRoute` and the middleware test suite.

**The consumer.** Nagare's plan 216 (handle above) will, once an En release with this change is
deployed, send `X-En-Api-Key` through
`/api/v1/namespaces/<namespace>/services/en:80/proxy/<path>` and stop spawning port-forwards. It
will first read `/v1/openapi.json` and refuse to use the header unless
`components.securitySchemes.apiKeyAuth` is present, which is why Milestone 2's shape is part of
the contract and not a nicety. Whether the API server forwards the new header end to end is
verified by that plan on a real cluster; this plan's acceptance is against En directly.


## Plan of Work

### Milestone 1: one credential reader, two carriers, and the tests and measurement to prove it

Scope: `en-servant/src/En/Servant/OpenApi.hs` gains one exported constant;
`en-server/app/Middleware.hs` gains `presentedSecret`, generalises `authenticate`, loses
`authenticateRoute` and updates its documentation; `en-server/test/MiddlewareSpec.hs` gains one
test group. No Cabal file changes in this milestone. At the end,
`cabal test en-server-middleware-test` demonstrates every AC-1 and AC-2 behaviour against both
real middlewares without a database or a socket, and the ADR 11 A/B shows bearer callers pay
nothing for it.

Work in two steps so each is checkable on its own. The first is a pure refactoring with no
behaviour change: introduce `presentedSecret` reading only `Authorization`, generalise
`authenticate`, delete `authenticateRoute`, and run the existing suites, which must pass
untouched. The second adds the header to `presentedSecret` and the new tests.

Add to `En.Servant.OpenApi`'s export list and body:

```haskell
-- | The header that carries an API key for callers behind a proxy that consumes
-- @Authorization@. Declared here because this module publishes it as the @apiKeyAuth@
-- security scheme; @en-server@'s middleware imports it so the contract and its
-- enforcement cannot name different headers.
apiKeyHeaderName :: HeaderName
apiKeyHeaderName = "X-En-Api-Key"
```

(`HeaderName` comes from `Network.HTTP.Types`, which `en-servant` already depends on.) Milestone 2
uses the constant in the scheme declaration; in this milestone it is only exported.

In `Middleware.hs`, import `apiKeyHeaderName` from `En.Servant.OpenApi` and replace the two
authenticators with the pair below. `presentedSecret` is the only function that names a
credential header. Its single pass validates each candidate as it is read, avoiding an
intermediate list on the request path. `authenticate` receives just the agreed secret.

```haskell
-- | Read the API key from either carrier defined by ADR 13. Every credential header
-- must parse and carry the same secret. Compare candidate bytes in constant time because
-- a trusted proxy may inject one value while the client controls the other.
presentedSecret :: Request -> Maybe ByteString
presentedSecret = go Nothing . requestHeaders
  where
    go presented [] = presented
    go presented ((name, value) : headers)
      | name == hAuthorization = bearerSecret value >>= agree presented headers
      | name == apiKeyHeaderName = agree presented headers value
      | otherwise = go presented headers

    agree Nothing headers secret = go (Just secret) headers
    agree presented@(Just first) headers secret
      | constEq first secret = go presented headers
      | otherwise = Nothing

-- | Find the entry whose key matches the presented secret using constant-time comparison.
authenticate :: (entry -> ApiKey) -> [entry] -> Request -> Maybe entry
authenticate keyOf entries request = do
  secret <- presentedSecret request
  find (\entry -> constEq (keyOf entry ^. #keySecret) secret) entries
```

The call sites become `authenticate id keys request` in `authMiddleware` and
`authenticate (^. #routeKey) routes request` in `tenantAuthMiddleware`; delete
`authenticateRoute` and its comment. `bearerSecret` is unchanged. Header names are
case-insensitive by type (`HeaderName` is a `CI ByteString`), so `x-en-api-key` from an HTTP/2
client matches. Update the prose that still says "bearer": the module header comment (it opens
"Bearer-key authentication" and names `authenticate` as the body a future verifier replaces;
that body is now `presentedSecret` for a new carrier and `authenticate` for a new kind of
credential), the `keySecret` field comment ("The bearer secret presented in the Authorization
header"), the `authMiddleware` comment ("a configured bearer key"), and the
`tenantAuthMiddleware` comment, whose "the same header parsing" is now literally true and whose
"no other header ... selects a tenant" should read that nothing but the presented secret,
whichever header carries it, selects a tenant. Nothing else in the module changes: the exempt
paths, the write-route check, the caller rewrite, `scrapeOnly` and the `401`/`403` responses are
shared by both carriers by construction.

Add one `testGroup "credential carriers"` to `en-server/test/MiddlewareSpec.hs`, in the file's
existing tasty style and using its existing `run` and `body` helpers. The suite's
`build-depends` already cover everything needed. Write an inner application that answers `200`
with a label and the value of `X-En-Caller` as its body (`alpha:writer`), or `none` for the
caller when the header is absent. Configure keys with secrets of at least sixteen bytes:
`writer` (`ReadWrite`) and `reader` (`ReadOnly`), and for the tenant subject a third key
`beta-writer` (`ReadWrite`) owned by a second application labelled `beta`. Build two subjects
and run every case below against both, so no case can pass in one mode only:

- legacy: `authMiddleware (AuthKeys [writer, reader]) (inner "alpha")`;
- tenant: `tenantAuthMiddleware probes [TenantRoute writer (inner "alpha"), TenantRoute reader
  (inner "alpha"), TenantRoute betaWriter (inner "beta")]`, where `probes` is an application
  answering `200` with body `probes`.

Compare responses as the triple of status, headers and body (WAI's `Response` has no equality).
Cover, as pairs where the bearer form and the api-key form of the same request must produce the
same triple:

- a read (`GET /v1/schema`) with the writer key: `200`, body `writer`, including when the client
  also sends a forged `X-En-Caller`;
- a read with the reader key: `200`, body `reader`;
- a write (`POST /v1/relationships`) with the reader key: `403` with code `permission_denied`;
- an unknown secret: `401`, header `WWW-Authenticate: Bearer`, body containing
  `unauthenticated`, byte-identical across the bearer form, the api-key form and no credential;
- an empty `X-En-Api-Key` value: `401`.

And the combination rules, which have no bearer-only twin:

- both headers naming the writer key: `200`, body `writer`;
- a valid bearer writer with an api-key reader (and the reverse): `401`;
- a valid api-key writer with `Authorization: Basic d3JpdGVy`: `401`;
- two `X-En-Api-Key` headers with the same valid secret: `200`; with two different valid
  secrets: `401`;
- two `Authorization` headers, the first a valid bearer and the second a different valid
  bearer: `401` (the tightening recorded in the Decision Log);
- `GET /health/live` with no credential: reaches the inner application in legacy mode (`200`,
  caller `none`) and the probes application in tenant mode (`200`, body `probes`).

And two cases for the tenant subject alone:

- `beta-writer`'s secret in `X-En-Api-Key` reaches the application labelled `beta`, with body
  `beta:beta-writer`: the carrier does not affect which tenant a key selects;
- a bearer `writer` with an api-key `beta-writer`: `401`. Two keys of different tenants never
  resolve to either.

Then measure, as ADR 11 requires. If `.dev/loadbench/en-server-baseline` is missing, build it
with `en-server/loadbench/build-baseline.sh 09a7d6b`. Run the three commands under "A/B gate" in
Concrete Steps: a paired run in legacy mode, a paired run with the candidate in tenant mode, and
a sequential run whose `schema-read` line is the evidence for the middleware path itself. Commit
the three JSON result files with the code and quote their verdict lines in Progress.

Acceptance: `cabal test en-server-middleware-test` reports every case passing, including the
groups that existed before. `cabal test en-server-config-tests` still passes, and `cabal build
en-server` introduces no warnings (see Surprises & Discoveries). Both paired runs end
`RESULT: PASS`, and the sequential run's
`schema-read` verdict is not `REGRESSION`. Record any regression in Surprises & Discoveries
with the numbers and resolve it before marking the milestone complete.

### Milestone 2: the contract declares the second scheme

Scope: `withSecurityScheme` in `en-servant/src/En/Servant/OpenApi.hs`, the OpenAPI assertions in
`en-servant/test/Main.hs`, and the regenerated `docs/api/openapi.json`. At the end a client can
discover `apiKeyAuth` and every authenticated operation lists both schemes as alternatives.

Change `withSecurityScheme` so the definitions hold both schemes and the per-operation
requirement list gains both entries, bearer first:

```haskell
    authenticated =
      document
        & components
        . securitySchemes
        .~ SecurityDefinitions
          ( InsOrdHashMap.fromList
              [ ("bearerAuth", bearer),
                ("apiKeyAuth", apiKey)
              ]
          )
        & allOperations
        . security
        %~ ([bearerRequirement, apiKeyRequirement] <>)
    bearer = SecurityScheme (SecuritySchemeHttp (HttpSchemeBearer Nothing)) Nothing
    apiKey =
      SecurityScheme
        (SecuritySchemeApiKey (ApiKeyParams (decodeUtf8 (CI.original apiKeyHeaderName)) ApiKeyHeader))
        (Just "The same API key as bearerAuth, for callers behind a proxy that consumes the Authorization header (for example the Kubernetes API server's service proxy). Present at most one secret: a request carrying both headers must name the same key.")
    bearerRequirement = SecurityRequirement (InsOrdHashMap.singleton "bearerAuth" [])
    apiKeyRequirement = SecurityRequirement (InsOrdHashMap.singleton "apiKeyAuth" [])
```

`SecuritySchemeApiKey`, `ApiKeyParams` (name first, location second) and `ApiKeyHeader` are
exported by `Data.OpenApi` in the `openapi-hs` library En already uses (verified in its
`Data.OpenApi.Internal`). `CI.original` comes from `Data.CaseInsensitive`: add `case-insensitive` to the
library's `build-depends` in `en-servant/en-servant.cabal` (it is already in the build plan
through `http-types`, but a module can only be imported from a direct dependency) and import
`decodeUtf8` from `Data.Text.Encoding`. The `clearProbeSecurity` fold already empties the whole `security` list
on each probe path, so the probes lose both requirements without further change. Update the
function's Haddock, which currently says "Declare the bearer authentication enforced by
en-server".

In `en-servant/test/Main.hs`, change the three security assertions: the scheme set becomes
`["apiKeyAuth", "bearerAuth"]` (sort the keys, since the key map is unordered), `expectedSecurity`
becomes the two-element list `[{"bearerAuth": []}, {"apiKeyAuth": []}]` in that order, and add
assertions that `components.securitySchemes.apiKeyAuth` has `type` `apiKey`, `in` `header` and
`name` `X-En-Api-Key`. The probe assertion (`security` is `null`) is unchanged and must still
pass.

Regenerate the document with `cabal run en-openapi`, then read `git diff docs/api/openapi.json`
in full. The only changes must be the new `apiKeyAuth` object under `components.securitySchemes`
(keys sorted: `description`, `in`, `name`, `type`) and a second element in each non-probe
operation's `security` array; the probe operations must not gain one. Commit the regenerated file
with the code.

Acceptance: `cabal test en-servant-tests` passes; `just openapi` exits `0` (no drift);
the Python one-liner in Validation prints both schemes and `sec=2` for every path except the two
probes.

### Milestone 3: the black-box suites prove it over a socket

Scope: `en-servant/test/hurl/openapi.hurl`, `en-servant/test/hurl/schema.hurl`,
`en-servant/test/hurl/perimeter/perimeter.hurl` and `perimeter/README.md`. At the end the CI
workflow exercises the new header against the packaged server, and the opt-in perimeter suite
pins every refusal rule.

In `openapi.hurl`, extend the first request's assertions with the discovery check the consumer
will perform:

```text
jsonpath "$.components.securitySchemes.apiKeyAuth.type" == "apiKey"
jsonpath "$.components.securitySchemes.apiKeyAuth.in" == "header"
jsonpath "$.components.securitySchemes.apiKeyAuth.name" == "X-En-Api-Key"
jsonpath "$.components.securitySchemes.bearerAuth.scheme" == "bearer"
```

In `schema.hurl`, add one request that authenticates with the new header using the same secret
the runner already injects, so the default suite (and therefore CI) proves the header works
against the real server:

```text
# The same key is accepted in X-En-Api-Key, the carrier for callers behind a proxy
# that consumes Authorization.
GET {{base_url}}/v1/schema
X-En-Api-Key: {{api_key}}
HTTP 200
[Asserts]
header "Content-Type" contains "application/json"
jsonpath "$.hash" startsWith "fnv1a64:"
```

In `perimeter/perimeter.hurl`, add cases mirroring the existing bearer ones and the combination
rules: an unknown secret in `X-En-Api-Key` answers `401` with `WWW-Authenticate: Bearer` and
code `unauthenticated`; the read-write secret in `X-En-Api-Key` reads `/v1/schema` with `200`;
the read-only secret in `X-En-Api-Key` on `POST /v1/relationships` answers `403`
`permission_denied`; a bearer `{{api_key}}` together with `X-En-Api-Key: {{read_only_api_key}}`
answers `401`; and both headers carrying `{{api_key}}` answers `200`. Keep every secret flowing
through `--secret`; never write one into `vars.env`. Run `hurlfmt --in-place` on each edited file
because `run.sh` enforces `hurlfmt --check`. Update `perimeter/README.md`'s summary sentence to
list the new header's cases.

The Hurl suites run against a server without tenants. For tenant mode over a real socket, extend
`isolationTest` in `en-server/test/TenantSpec.hs` ("two tenants in one process cannot see each
other"), beside its existing step that sends misleading `X-En-Tenant` headers, with one step:
tenant alpha's secret in `X-En-Api-Key` and no `Authorization`
(`requestWith (a {secret = ""}) [("X-En-Api-Key", <alpha's secret as bytes>)] "GET" "/v1/schema" Nothing`)
answers `200` with the same schema `source` alpha's bearer request returns; the same for tenant
beta returns beta's; and alpha's bearer together with beta's secret in `X-En-Api-Key` answers
the `401` `unauthenticated` problem (`expectProblem 401 "unauthenticated"`).

Acceptance: `just start-and-test` (or `just process-up` followed by `just hurl`) is green, which
now includes the api-key-authenticated schema read and the scheme assertions; a perimeter run
using the README's commands reports every request succeeded; and
`EN_BASELINE_BIN="$PWD/.dev/loadbench/en-server-baseline" cabal test en-server-tenant-tests`
passes with the new step.

### Milestone 4: documentation, catalog, ADR, and closing the request

Scope: `docs/user/service-and-operations.md`, `docs/capabilities/standalone-authorization-server.md`
plus `docs/capabilities/log.md`, a new `docs/adr/0013-*.md`, and the IR document plus
`docs/improvement-requests/log.md`. At the end an operator reading the server guide knows when
and how to use the header, the catalog is truthful, the decision is durable, and IR-1 is closed
with evidence.

In the "Authentication, rate limiting, and TLS" section, directly after the bearer `curl`
example, add a short subsection (a level-3 heading such as "Behind a proxy that consumes
Authorization"). Say that the same secret may be sent as `X-En-Api-Key`, that it exists for
callers whose proxy authenticates them with `Authorization` and removes it before forwarding,
that the Kubernetes API server's service proxy is the known case, and that bearer remains the
default. Show a direct example that runs against any server:

```shell
curl -sS -H 'X-En-Api-Key: a-long-random-read-secret' \
  http://127.0.0.1:18081/v1/schema
```

and the proxy form, using `kubectl proxy` so it needs no certificate flags:

```shell
# Run kubectl proxy --port 8001 in another terminal first.
namespace=nagare-system
curl -sS -H 'X-En-Api-Key: a-long-random-read-secret' \
  "http://127.0.0.1:8001/api/v1/namespaces/${namespace}/services/en:80/proxy/v1/schema"
```

State the rules: a request may carry either header or both naming the same key, anything else is
`401`; a secret in `X-En-Api-Key` is exactly as sensitive as a bearer token and must never cross
a plaintext network; the proxy path adds the API server's own authorization (RBAC on the
`services/proxy` subresource) in front of En's key, which is why it is preferable to exposing En
on a wider network. Then adjust the surrounding prose: the `401` row's cause becomes "No
credential in `Authorization` or `X-En-Api-Key`, a non-bearer `Authorization` scheme, an unknown
secret, or two headers naming different keys"; "Transport security" opens with "API keys,
whichever header carries them, are only as secret as the transport"; and the "Machine-readable
description" subsection says the endpoint requires an API key like any other and that
`components.securitySchemes` lists both `bearerAuth` and `apiKeyAuth`. Three smaller places
complete it: the "Error responses" table's `401` row becomes "Missing, malformed, unknown or
conflicting API key"; "Request logging" names `X-En-Api-Key` beside `Authorization` in its list
of what never enters a log line; and "Serving several tenants" gains one sentence after "The
tenant of a request is the tenant of the key that authenticated it", saying that this holds
whichever of the two headers carries the key and that an operator's scrape key is accepted the
same way.

In `docs/capabilities/standalone-authorization-server.md`, change the Middleware evidence line to
"Constant-time API-key authentication from `Authorization: Bearer` or `X-En-Api-Key`, ..." and
the "Authentication and rate limiting" bullet to match; set `generated.at` to the edit time and
`generated.by` to your own identity in the bundle's existing form (`anthropic/<model-id>`);
append a log entry with `okf log add docs/capabilities --kind Update -m "..."`. The capabilities
bundle already prints diagnostics for pre-existing reasons, so capture the validation command's
output before you edit and confirm it is identical afterwards (Concrete Steps).

Write `docs/adr/0013-en-accepts-its-api-key-in-x-en-api-key-beside-bearer.md` in the format of
ADR 4. Thirteen is the next free number at the time of this revision; list `docs/adr/` first and
take the next one if another record has landed, then correct the references in this plan and in
the `presentedSecret` comment. Status accepted, date, `related` listing this plan, the IR, ADR 9,
ADR 11, and
`mori://shinzui/nagare/plans/216-reach-en-through-the-api-server-s-service-proxy-instead-of-a-port-forward`.
Its Context is the proxy that deletes `Authorization`; its Decision is the two carriers, the
agreement rule and why its comparison is constant-time, the unchanged `Bearer` challenge, the
constant that owns the name, that `presentedSecret` is the one function allowed to name a
credential header and serves legacy mode, tenant mode and scrape keys alike, and that the key is
never accepted in a query string or cookie; its Consequences are that the OpenAPI document
advertises both schemes, that a request with two differing `Authorization` headers is now
refused, that under ADR 9 the header carries a key and so selects a tenant only as
`Authorization` does, that any future carrier is a change to `presentedSecret` and to this ADR,
and that log and trace surfaces must keep excluding both headers.

Finally close IR-1: set `status: completed`, add `completedAt` (UTC, RFC 3339) and a
`resolution` naming the commits and the test commands that proved AC-1 to AC-4, bump
`generated.at`, append a `log.md` entry with `okf log add`, and run the strict validation. Update
this plan's Progress, Outcomes & Retrospective, and (if anything surprised you) Surprises &
Discoveries.

Acceptance: with a server started as in Concrete Steps, the documented direct `curl` with
`X-En-Api-Key` answers `200` and the same request with the header removed answers `401`; the IR
bundle passes strict validation; the capabilities bundle produces no diagnostic it did not
produce before; ADR 13 exists and this plan links to it from Context and Orientation.


## Concrete Steps

All commands run from the repository root inside the Nix development shell (`nix develop`),
which provides GHC 9.12.4, `cabal`, `hurl`, `hurlfmt`, `okf`, `process-compose` and `treefmt`.

Build and unit tests, after each of Milestone 1's two steps and again after Milestone 2:

```bash
cabal build en-server
cabal test en-server-middleware-test en-server-config-tests
cabal test en-servant-tests
```

Expected tail of the middleware run, with the count grown by the cases you added:

```text
All N tests passed
Test suite en-server-middleware-test: PASS
```

A/B gate (Milestone 1, after the tests pass). Each paired run takes about twenty minutes and
starts its own ephemeral PostgreSQL and servers. Build in an isolated directory and copy the
candidate and load generator before measuring so a concurrent Cabal build cannot replace them.

```bash
test -x .dev/loadbench/en-server-baseline || en-server/loadbench/build-baseline.sh 09a7d6b
cabal build -v0 --builddir=.dev/loadbench/plan71-dist en-server:exe:en-server en-server-loadbench
cp "$(cabal list-bin --builddir=.dev/loadbench/plan71-dist en-server:exe:en-server)" \
  .dev/loadbench/en-server-plan71-isolated
cp "$(cabal list-bin --builddir=.dev/loadbench/plan71-dist en-server-loadbench)" \
  .dev/loadbench/en-server-loadbench-plan71-isolated
.dev/loadbench/en-server-loadbench-plan71-isolated ab \
  --baseline .dev/loadbench/en-server-baseline \
  --candidate .dev/loadbench/en-server-plan71-isolated \
  --rounds 3 \
  --json en-server/loadbench/results/api-key-header-paired.json
.dev/loadbench/en-server-loadbench-plan71-isolated ab \
  --baseline .dev/loadbench/en-server-baseline \
  --candidate .dev/loadbench/en-server-plan71-isolated \
  --candidate-tenants 2 \
  --rounds 3 \
  --json en-server/loadbench/results/api-key-header-paired-tenants.json
.dev/loadbench/en-server-loadbench-plan71-isolated ab --sequential \
  --baseline .dev/loadbench/en-server-baseline \
  --candidate .dev/loadbench/en-server-plan71-isolated \
  --rounds 3 \
  --json en-server/loadbench/results/api-key-header-sequential.json
```

Each paired run must end with:

```text
RESULT: PASS (7 workloads, 3 paired rounds)
```

In the sequential run only the `schema-read` row is evidence (ADR 11: the paired design cannot
resolve that workload, and the sequential design is noisy for the others on a busy machine); its
verdict column must not read `REGRESSION`.

Regenerate and check the OpenAPI document (Milestone 2). The first command rewrites the file; the
second is the drift check that must pass once the regenerated file is staged or committed:

```bash
cabal run -v0 en-openapi
git diff --stat docs/api/openapi.json
just openapi
```

Inspect the regenerated document's security shape:

```bash
python3 -c '
import json
d = json.load(open("docs/api/openapi.json"))
print(sorted(d["components"]["securitySchemes"]))
print(d["components"]["securitySchemes"]["apiKeyAuth"])
for p, item in sorted(d["paths"].items()):
    for m, op in item.items():
        print(p, m, "sec=" + str(len(op.get("security") or [])))'
```

Expected: `['apiKeyAuth', 'bearerAuth']`; the scheme object with `in: header`,
`name: X-En-Api-Key`, `type: apiKey`; `sec=2` on every line except `/health/live` and
`/health/ready`, which print `sec=0`.

Black-box suites (Milestone 3). The safe suite against the process-compose server:

```bash
just process-up
just start-and-test
just process-down
```

The perimeter suite needs a second server with two keys. In one shell:

```bash
just process-up
EN_PORT=18081 \
  EN_DATABASE_URL="$PG_CONNECTION_STRING" \
  EN_API_KEYS_READ_WRITE='writer:writer-secret-0123456789' \
  EN_API_KEYS_READ_ONLY='reader:reader-secret-0123456789' \
  EN_TELEMETRY_ENABLED=false \
  cabal run en-server
```

In another:

```bash
cd en-servant/test/hurl
hurl --test --variables-file vars.env \
  --variable base_url=http://127.0.0.1:18081 \
  --secret api_key='writer-secret-0123456789' \
  --secret read_only_api_key='reader-secret-0123456789' \
  --secret invalid_api_key='invalid-secret-0123456789' \
  perimeter/perimeter.hurl
```

Expected last line: `Succeeded files: 1/1 (100.0%)`, with the request count increased by the
cases you added.

The tenant black-box suite (Milestone 3); `-p` narrows the run to the case you extended, and the
full suite must also pass before the milestone is marked done:

```bash
EN_BASELINE_BIN="$PWD/.dev/loadbench/en-server-baseline" \
  cabal test en-server-tenant-tests --test-options='-p "cannot see each other"'
EN_BASELINE_BIN="$PWD/.dev/loadbench/en-server-baseline" cabal test en-server-tenant-tests
```

The documented example (Milestone 4), against the same two-key server:

```bash
curl -si -H 'X-En-Api-Key: a-long-random-read-secret' http://127.0.0.1:18081/v1/schema | head -1
curl -si http://127.0.0.1:18081/v1/schema | head -1
```

Expected: `HTTP/1.1 200 OK` then `HTTP/1.1 401 Unauthorized`.
For this check, set `EN_API_KEYS_READ_ONLY='reader:a-long-random-read-secret'` when
starting the two-key server and pass the same value to Hurl as `read_only_api_key`.

Bundle validation (Milestone 4). Capture the capabilities output before editing that bundle, then
compare:

```bash
okf validate docs/capabilities --profile docs/capabilities/profile.dhall --profile-enforce \
  > /tmp/capabilities-before.txt 2>&1
# ... edit the capability document and its log ...
okf validate docs/capabilities --profile docs/capabilities/profile.dhall --profile-enforce 2>&1 \
  | diff /tmp/capabilities-before.txt -
okf validate docs/improvement-requests --strict \
  --profile docs/improvement-requests/profile.dhall --profile-enforce --log-enforce
```

Expected: the `diff` prints nothing, and the last command prints
`OK: 2 concepts (okf_version 0.2)` (the bundle holds IR-1 and IR-2).

Formatting runs as a pre-commit hook (`treefmt --fail-on-change`: fourmolu for Haskell,
cabal-gild for Cabal files, nixpkgs-fmt for Nix). Run `treefmt` before each commit so the hook
does not rewrite files under you; Hurl files are formatted separately with
`hurlfmt --in-place <file>`.

Commit at each milestone boundary with a Conventional Commits subject and both trailers, for
example:

```text
feat(server): accept the API key in X-En-Api-Key beside Authorization: Bearer

ExecPlan: docs/plans/71-accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md
Intention: intention_01m621z2x8e3nsfz0af3b2xh8m
```


## Validation and Acceptance

AC-1 is proved by `cabal test en-server-middleware-test`: for each of the writer read, reader
read, reader write and unknown-secret requests, and through both `authMiddleware` and
`tenantAuthMiddleware`, the response produced through `X-En-Api-Key` is equal to the response
produced through `Authorization: Bearer` (status, headers and body), the inner application
observes the caller name set from the key, and the `401` carries `WWW-Authenticate: Bearer` with
the unchanged problem body. The Hurl safe suite repeats the successful read over a real socket
in CI, the perimeter suite repeats the refusals, and `en-server-tenant-tests` repeats the
successful read against a real two-tenant process.

AC-2 is proved by the same suites: two different valid keys across the two headers answer `401`
in the unit test, in the perimeter suite and, with keys of two different tenants, in the tenant
suite; the same key in both answers `200`. The unit test additionally pins the stricter edges
the request leaves implicit (malformed `Authorization` with a valid api key, duplicate api-key
headers, two differing `Authorization` headers).

Beyond the IR's criteria, ADR 11 is discharged by the three A/B result files under
`en-server/loadbench/results/`: both paired runs end `RESULT: PASS` and the sequential run's
`schema-read` row meets the regression rule for callers using `Authorization: Bearer`.

AC-3 is proved by `cabal test en-servant-tests` (both schemes present, two-alternative
`security` on every non-probe operation, probes explicitly unauthenticated, the `apiKeyAuth`
scheme's three fields), by `just openapi` reporting no drift between the generator and
`docs/api/openapi.json`, and by `openapi.hurl` asserting the live document from the packaged
server.

AC-4 is proved by reading the "Authentication, rate limiting, and TLS" section, which names the
header, its purpose, the Kubernetes API server's service proxy and the bearer default, and by
running its direct example against a server started with the documented variables (the two
`curl` lines in Concrete Steps). The proxy-form example cannot run without a cluster and is
documentation, not acceptance; the consumer plan verifies it end to end.

The representative producer/consumer check for the uncertain interface (the published scheme
shape nagarectl will look for) is the `openapi.hurl` assertion on
`components.securitySchemes.apiKeyAuth.name`; it runs in the first `just hurl` after Milestone 3
and should be exercised before any Nagare work starts.

Proposed, not required: a case in the unit test that `authMiddleware AuthDisabled` ignores both
headers (it is the identity middleware, so this is trivially true today). Also proposed, not
required: stripping both credential headers from the request before it is passed inward, so no
handler or inner middleware can ever see a secret. Nothing inside reads them today, and the
bearer header has always been passed through, so this would be a separate hardening decision
for ADR 13's successor rather than part of IR-1.


## Idempotence and Recovery

Every step is repeatable. `cabal run en-openapi` is deterministic (sorted keys, trailing newline),
so running it twice yields no further diff; if it ever produces an unexpected change, `git
checkout -- docs/api/openapi.json` restores the committed document and the generator change
should be revisited. The unit and en-servant tests have no external state. The tenant suite and
the A/B runs create and remove their own ephemeral PostgreSQL instances and may be repeated
freely; an A/B run overwrites the JSON file named by `--json`, so re-running replaces the
evidence instead of accumulating it. `build-baseline.sh` removes its temporary worktree even
when the build fails. The Hurl safe suite
and the perimeter suite do not mutate the database: the only write-shaped request is refused by
authorization before a handler runs. The server started on port 18081 is disposable; stop it
with Ctrl-C and `just process-down` stops the supervised services.

If a milestone is interrupted, the working tree is the source of truth: re-run the milestone's
acceptance commands, finish what fails, and record the result in Progress. The IR document edits
are plain frontmatter changes; if `okf validate` rejects one, the message names the field, fix it
and re-run. `okf log add` appends, so run it once per content change rather than per attempt.


## Interfaces and Dependencies

New or changed interfaces:

- `En.Servant.OpenApi.apiKeyHeaderName :: Network.HTTP.Types.HeaderName`, value
  `"X-En-Api-Key"`, exported from `en-servant`. Owner of the header name; imported by
  `en-server/app/Middleware.hs`.
- `Middleware.presentedSecret :: Request -> Maybe ByteString` (internal to `en-server`, new):
  the one function that names credential headers and implements the agreement rule.
- `Middleware.authenticate :: (entry -> ApiKey) -> [entry] -> Request -> Maybe entry` (internal)
  replaces both the old `authenticate :: [ApiKey] -> Request -> Maybe ApiKey` and
  `authenticateRoute :: [TenantRoute] -> Request -> Maybe TenantRoute`, which is deleted. The
  module's export list and the signatures of `authMiddleware` and `tenantAuthMiddleware` are
  unchanged, so `en-server/app/Main.hs` is untouched.
- The OpenAPI contract at `GET /v1/openapi.json` and in `docs/api/openapi.json`:
  `components.securitySchemes.apiKeyAuth = {type: apiKey, in: header, name: X-En-Api-Key,
  description: ...}` and `security: [{bearerAuth: []}, {apiKeyAuth: []}]` on every non-probe
  operation. This is the shape the consumer detects; do not rename the scheme.
- No new Cabal target: the cases join `en-server:test:en-server-middleware-test` and
  `en-server:test:en-server-tenant-tests`.

Libraries whose choice matters, all already in the build plan: `openapi-hs` (constructors
`SecuritySchemeApiKey`, `ApiKeyParams`, `ApiKeyLocation (ApiKeyHeader)` from `Data.OpenApi`);
`ram` (`Data.ByteArray.constEq`, the constant-time comparison used for both the key check and
the agreement check); `tasty` and `tasty-hunit` (the middleware suite's existing framework);
the executable `en-server-loadbench` (ADR 11's instrument); `http-types`
(`HeaderName`, `hAuthorization`); `servant-health` (`Servant.Health.Paths.healthRawPaths`, the
single source of the exempt probe paths per ADR 4); `case-insensitive`
(`Data.CaseInsensitive.original`, to render the header name into the scheme), which Milestone 2
adds to `en-servant`'s direct dependencies.

External facts this plan relies on: the Kubernetes API server removes `Authorization` after
authenticating a proxied request (cited above) and forwards other request headers to the
Service; the former is established by the IR's probe, the latter is verified by the consumer
plan on a real cluster. En's acceptance does not depend on either.


## Revision Notes

2026-11-26: revised before implementation, after MasterPlan 12 added tenant mode underneath the
plan. Milestone 1 no longer patches `authenticate` alone, which would have left tenant mode and
scrape keys bearer-only; it first folds the two duplicated authenticators into one
`presentedSecret` and one `authenticate`, so the second carrier is a change to a single
function. The new test suite is dropped in favour of a group in the existing
`en-server-middleware-test`, run against both middlewares; Milestone 3 adds a tenant black-box
step; Milestone 1 gains ADR 11's A/B gate; the ADR is renumbered 9 to 13; the agreement rule's
one tightening (two differing `Authorization` headers) and the reason its comparison is
constant-time are recorded; and stale facts (documentation locations, the IR bundle's concept
count, the capabilities validation output) are corrected. Milestones 2 and the OpenAPI contract
are unchanged.

2026-11-27: implementation uses a single pass to parse and compare credential headers and
uses a runnable `GET /v1/schema` example in the guide. The build criterion distinguishes
new warnings from the existing `HasEndpoint` orphan warning. The Process Compose override
names the exact executable so the Hurl acceptance command starts the server.
The A/B commands use isolated build artifacts after a concurrent build relinked the shared
candidate during measurement.
