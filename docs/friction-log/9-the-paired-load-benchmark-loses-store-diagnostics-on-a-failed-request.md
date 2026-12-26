---
type: Friction Entry
title: "The paired load benchmark loses store diagnostics on a failed request"
description: "One write returned HTTP 503 and invalidated the full comparison, with no indication of the binary or underlying store error."
generated:
  by: "codex-cli/gpt-6.2-sol"
  at: "2026-12-26T06:19:31Z"
frictionId: FRIC-9
status: "resolved"
impact: slowdown
kind: tooling
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/80-serve-check-explanations-over-http-the-client-and-the-command-line.md"
resolution: "The load driver now reports the failing side and captured store diagnostics before rejecting the comparison."
amended:
  - by: "codex-cli/gpt-6.2-sol"
    at: "2026-12-26T06:37:44Z"
    change: "Exercise the reporting with invalid fixture credentials and with deliberately constrained fixture pool acquisition."
---
# The paired load benchmark loses store diagnostics on a failed request

## Attempted

Run the ADR 11 three-round paired comparison of d6a6bfa and 09a7d6b.

## Encountered

During measured round 2 the benchmark reported one write failure and exited before producing JSON. The client problem hides the store error and the driver did not print captured server stderr or the failing side.

```text
en-server-loadbench: workload write had 1 failed request(s); the round is invalid. First error: HTTP 503, store_error.
```
