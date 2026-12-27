---
type: Friction Entry
title: "Offline comparison build changed its dependency selection"
description: "Rebuilding the candidate after a long gate selected an uncached network release and prevented an offline comparison."
generated:
  by: "codex-cli/gpt-6.3-astra"
  at: "2026-12-27T06:24:05Z"
frictionId: FRIC-12
status: "accepted"
impact: detour
kind: environment
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/81-measure-en-server-by-operation-and-permission.md"
workaround: "Match the original server's cached install plan with a command-line constraint on network for this comparison."
resolution: "The comparison used its original cached dependency selection without changing repository bounds."
amended:
  - by: "codex-cli/gpt-6.3-astra"
    at: "2026-12-27T13:15:19Z"
    change: "Keep the comparison build reproducible with the recorded command-line constraint."
---
# Offline comparison build changed its dependency selection

## Attempted

Rebuild the isolated server and driver with cabal build --offline after adding the PostgreSQL and core suites.

## Encountered

Cabal selected network 3.2.18.0 in place of 3.2.17.0, requiring uncached builds of the HTTP and PostgreSQL dependencies.

```text
--offline was specified, hence refusing to download the package: http-client version 0.7.19.
```

## Workaround

Match the original server's cached install plan with a command-line constraint on network for this comparison.
