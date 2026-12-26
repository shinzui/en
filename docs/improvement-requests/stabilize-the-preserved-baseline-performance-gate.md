---
type: Improvement Request
title: Stabilize the preserved baseline performance gate
description: "Make the required En benchmark complete with no store errors using the preserved reference and the documented server settings."
timestamp: "2026-12-26T07:31:05Z"
generated:
  by: codex-cli/gpt-6.2-sol
  at: "2026-12-26T07:31:05Z"
requestId: IR-4
status: proposed
origin: mori://shinzui/en
originPlan: docs/masterplans/13-make-en-decisions-explainable-and-measurable.md
acceptanceCriteria:
  - id: AC-1
    statement: The preserved reference completes the documented paired workload with no connection acquisition failures.
    verification: Record the baseline identity, both fixed binary digests, the benchmark settings and the error counts for all measured rounds.
  - id: AC-2
    statement: Throughput and tail-retest rules continue to match ADR 11 and MasterPlan 13.
    verification: Run the required paired and sequential comparisons with the same fixed reference and keep the verdict rules and the failed evidence.
reviews:
  - kind: model
    reviewer: process:codex-cli
    reviewed_at: "2026-12-26T07:31:41Z"
    document_timestamp: "2026-12-26T07:31:05Z"
    scope: content-and-metadata
    outcome: commented
    provider: openai
    model: gpt-6.2-sol
    effort: unspecified
    context: >-
      Author review against the preserved failure transcripts, baseline-only control and unchanged ADR 11 verdict rules.
---

# Stabilize the preserved baseline performance gate

The preserved `09a7d6b` binary returned store errors during comparative runs for
the schema endpoint and the metrics library. The isolated metrics retry detected
five database-pool acquisition timeouts from that binary during writes in
round three. The baseline-only control passed, so the failure is intermittent.

- [Schema comparison](../../en-server/loadbench/results/mp13-schema-first-paired.txt)
- [Metrics comparison](../../en-server/loadbench/results/mp13-metrics-first-paired.txt)
- [Isolated metrics retry](../../en-server/loadbench/results/mp13-metrics-isolated-paired.txt)
- [Baseline-only control](../../en-server/loadbench/results/mp13-reference-control-paired.json)

This prevents [Plan 83](../plans/83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md)
from passing its performance prerequisite for tracing. Preserve the fixed
reference and the agreed benchmark settings while investigating the pool
acquisition stalls.
