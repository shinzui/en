---
type: Friction Entry
title: "Concurrent tenant tests can exhaust PostgreSQL shared memory IDs"
description: "A temporary PostgreSQL instance failed to start while several tenant scenarios ran simultaneously."
generated:
  by: "codex-cli/gpt-6.3-astra"
  at: "2026-12-27T15:35:41Z"
frictionId: FRIC-13
status: "accepted"
impact: detour
kind: environment
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/84-speed-up-postgresql-authorization-reads-with-and-without-telemetry.md"
workaround: "Run the suite with TASTY_NUM_THREADS=1 to limit simultaneous ephemeral databases."
resolution: "The host has a finite shared memory ID limit. Serial execution passed all 24 tenant tests without changing host settings."
amended:
  - by: "codex-cli/gpt-6.3-astra"
    at: "2026-12-27T19:04:08Z"
    change: "Document serial execution for the local performance validation."
---
# Concurrent tenant tests can exhaust PostgreSQL shared memory IDs

## Attempted

Run en-server-tenant-tests with the candidate server and the preserved upgrade reference.

## Encountered

One initdb process failed to allocate a shared memory segment before the test exercised the server. The local shared memory ID limit was 32.

```text
FATAL: could not create shared memory segment: No space left on device
```

## Workaround

Run the suite with TASTY_NUM_THREADS=1 to limit simultaneous ephemeral databases.
