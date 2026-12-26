---
title: Explain a check decision
type: Capability
description: "Read a check decision, its diagnostic rule and relationship tree, and a profile of the evaluation at one snapshot."
generated:
  by: codex-cli/gpt-6.2-sol
  at: "2026-12-26T06:14:00Z"
capabilityId: CAP-26
provider: mori://shinzui/en
status: shipped
stability: experimental
since: unreleased
packages:
  - en-core
  - en-servant
  - en-client
  - en-server
interface:
  - En.Explain.explain
  - POST /v1/explain-check
  - en-server explain
requires:
  - CAP-5
evidence:
  - kind: test
    resource: en-core/test/ExplainEquivalence.hs
    proves: Exhaustive fixture coverage of rule outcomes, truncation, and store read limits.
  - kind: test
    resource: en-server/test/TenantSpec.hs
    proves: HTTP and offline explanations agree and use the selected tenant.
---

# Explain a check decision

Send a check request to `POST /v1/explain-check` with a valid API key. The
response contains the decision, its snapshot token, the schema hash, a bounded
rule tree and the store profile.

The same operation is available through the Haskell client and through
`en-server explain` against the configured database. Embedding applications
can call `En.Explain.explain` directly. The profile measures a check that
bypasses the decision cache and uses any tuple-read cache the host has installed.

See [Queries and Writes](../user/queries-and-writes.md#explaining-a-check)
for response details and [the operations guide](../user/service-and-operations.md#explaining-a-check-from-the-command-line)
for CLI use.
