---
type: Friction Entry
title: "Paired cached-check gains vary sharply with telemetry off"
description: "Comparing cached checks required four additional sequential runs to distinguish server concurrency from core count."
generated:
  by: "codex-cli/gpt-6.3-astra"
  at: "2026-12-28T04:51:25Z"
frictionId: FRIC-14
status: "accepted"
impact: detour
kind: tooling
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/85-reduce-the-fixed-cost-of-authorization-requests.md"
workaround: "Use --sequential --server-cores 4 with the same executables and workloads as an additional diagnostic. Retain the paired verdict."
resolution: "The fixed-core sequential comparison exposes sensitivity to the benchmark design. Keep the ADR 11 gate and record this diagnostic separately when cached throughput varies."
amended:
  - by: "codex-cli/gpt-6.3-astra"
    at: "2026-12-28T04:51:31Z"
    change: "Record the four-core diagnostic and preserve the original paired verdicts."
---
# Paired cached-check gains vary sharply with telemetry off

## Attempted

Measure check-cached against 334727e using en-server-loadbench ab --rounds 3 with four capabilities per server and both telemetry settings.

## Encountered

With telemetry disabled, the two-tenant paired gain ranged from 0.39% to 21.44%. The default sequential run also changes the core budget, which makes the source of this difference unclear.

```text
See en-server/loadbench/results/fixed85-performance.md and the four fixed85-solo4 comparisons. The follow-up took about 133 minutes.
```

## Workaround

Use --sequential --server-cores 4 with the same executables and workloads as an additional diagnostic. Retain the paired verdict.
