---
type: Friction Entry
title: "Schema model comparison lost a round to reference connection errors"
description: "The structured schema candidate passed functional checks, but the paired comparison stopped on three write failures from the preserved baseline."
generated:
  by: "codex-cli/gpt-6.2-sol"
  at: "2026-12-26T07:13:11Z"
frictionId: FRIC-11
status: "promoted"
impact: blocked
kind: environment
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/82-serve-the-active-schema-as-a-structured-model.md"
promotedTo: "mori://shinzui/en/okf/improvement-requests/concepts/IR-4"
amended:
  - by: "codex-cli/gpt-6.2-sol"
    at: "2026-12-26T07:31:06Z"
    change: "Track intermittent pool acquisition failures on the preserved performance reference."
---
# Schema model comparison lost a round to reference connection errors

## Attempted

Run the default three-round single-store comparison using the schema-model candidate and the preserved pre-tenant server.

## Encountered

The reference logged three connection errors while serving writes in round three. The driver did not issue a throughput verdict.

```text
baseline workload write had 3 failed request(s); stderr: en: store error: Connection error
```
