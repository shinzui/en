---
type: Friction Entry
title: "Shared Cabal output changed during the A/B gate"
description: "The candidate executable at the default build path was relinked during a long benchmark, making the measured rounds incomparable."
generated:
  by: "codex-cli/gpt-6.2-sol"
  at: "2026-11-27T12:52:47Z"
frictionId: FRIC-7
status: "resolved"
impact: detour
kind: tooling
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/71-accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md"
workaround: "Build the candidate and load generator under a plan-specific Cabal build directory, then freeze copies for all runs."
resolution: "The repeated gate uses copied executables from an isolated Cabal build directory and checks their digests after each result."
amended:
  - by: "codex-cli/gpt-6.2-sol"
    at: "2026-11-27T12:56:06Z"
    change: "Pin the measured executables for all repeated rounds and document this in ADR 11."
---
# Shared Cabal output changed during the A/B gate

## Attempted

Run all three ADR 11 checks against the executable returned by cabal list-bin.

## Encountered

The candidate changed at 12:22:22 UTC between the candidate processes for legacy rounds. Later legacy and tenant samples show the same throughput drop.

```text
Legacy check-direct candidate/baseline ratios were 0.998, 1.004, then 0.524. The following tenant write ratios were 0.420, 0.417, 0.412.
```

## Workaround

Build the candidate and load generator under a plan-specific Cabal build directory, then freeze copies for all runs.
