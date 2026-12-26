---
title: "Check explanations use a separate diagnostic evaluation"
status: accepted
date: 2026-12-26
authors: [shinzui]
related:
  - docs/plans/79-explain-a-check-decision-in-the-engine.md
  - docs/masterplans/13-make-en-decisions-explainable-and-measurable.md
  - docs/adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md
---

# ADR 14 — Check explanations use a separate diagnostic evaluation

## Status

Accepted, 2026-12-26.

## Context

The ordinary check stops once it has a conclusive answer. It can also prove a
nested membership by querying several groups together. Those optimizations omit
branches that an operator may need to see in an explanation.

## Decision

An explicit explanation resolves one snapshot. It runs the ordinary engine to get
the authoritative decision and measures that run through a request-local store
interposer. It then builds a separate diagnostic tree at that same snapshot
within host-controlled limits on nodes and rows. The tree marks limits and
skipped errors as unexplored, and any decided root agrees with the engine answer.
A store outage still fails the request.

The explanation bypasses the decision cache, while its reads can use a tuple-read
cache already installed by the host. Stable, enumerated fixtures compare the
diagnostic outcomes to the check engine across the rewrite forms.

## Consequences

Ordinary checks retain their existing path and store operations. An explanation
costs one uncached decision plus the bounded scan. Its profile measures the first
pass, and its tree describes the second. In a partial tree the separate decision
field still carries the engine's answer.
