---
type: Friction Entry
title: "Process Compose uses an ambiguous Cabal target for the En executable"
description: "The supervised server cannot start because cabal list-bin en-server now resolves to several components."
generated:
  by: "codex-cli/gpt-6.2-sol"
  at: "2026-11-27T12:11:18Z"
frictionId: FRIC-6
status: "resolved"
impact: detour
kind: tooling
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/71-accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md"
workaround: "Use the en-server:exe:en-server Cabal target in process-compose.override.yaml."
resolution: "The Process Compose startup command now selects en-server:exe:en-server. The supervised Hurl run passed."
amended:
  - by: "codex-cli/gpt-6.2-sol"
    at: "2026-11-27T12:14:39Z"
    change: "Resolve startup by naming the exact Cabal executable."
---
# Process Compose uses an ambiguous Cabal target for the En executable

## Attempted

Run just start-and-test on a free port and inspect the en-server process log.

## Encountered

The en-server process repeated a failing startup after migrating the database.

```text
Cabal-7044: The list-bin command is for finding a single binary at once.
```

## Workaround

Use the en-server:exe:en-server Cabal target in process-compose.override.yaml.
