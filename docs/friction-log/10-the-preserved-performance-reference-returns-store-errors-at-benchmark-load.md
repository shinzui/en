---
type: Friction Entry
title: "The preserved performance reference returns store errors at benchmark load"
description: "The metrics acceptance comparison stopped after connection errors from the immutable baseline, before it could record a verdict."
generated:
  by: "codex-cli/gpt-6.2-sol"
  at: "2026-12-26T06:54:32Z"
frictionId: FRIC-10
status: "promoted"
impact: blocked
kind: environment
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/83-publish-the-metrics-code-as-a-library-other-hosts-can-use.md"
promotedTo: "mori://shinzui/en/okf/improvement-requests/concepts/IR-4"
amended:
  - by: "codex-cli/gpt-6.2-sol"
    at: "2026-12-26T07:31:05Z"
    change: "Track intermittent pool acquisition failures on the preserved performance reference."
---
# The preserved performance reference returns store errors at benchmark load

## Attempted

Run the three-round single-store ADR 11 comparison with telemetry off and the metrics-enabled candidate from cb549fa.

## Encountered

In round three, the preserved 09a7d6b server returned three 503 responses in the write workload. The driver rejected the run.

```text
baseline workload write had 3 failed request(s); stderr: en: store error: Connection error
```
