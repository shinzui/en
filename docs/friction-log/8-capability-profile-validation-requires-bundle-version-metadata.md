---
type: Friction Entry
title: "Capability profile validation requires bundle version metadata"
description: "Direct validation of the capability bundle stops before checking a new concept because the bundle index omits its OKF version."
generated:
  by: "codex-cli/gpt-6.2-sol"
  at: "2026-12-26T06:06:09Z"
frictionId: FRIC-8
status: "resolved"
impact: detour
kind: tooling
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/80-serve-check-explanations-over-http-the-client-and-the-command-line.md"
workaround: "Declare the existing 0.2 version in docs/capabilities/index.md, matching the other local bundles."
resolution: "Declaring OKF 0.2 in the capability index allows direct profile enforcement."
amended:
  - by: "codex-cli/gpt-6.2-sol"
    at: "2026-12-26T06:06:56Z"
    change: "Record the manifest version in the bundle index and validate all 26 concepts."
---
# Capability profile validation requires bundle version metadata

## Attempted

Run okf validate docs/capabilities --profile docs/capabilities/profile.dhall --profile-enforce.

## Encountered

The Mori manifest specifies version 0.2, but the bundle index does not declare okf_version.

```text
profile: bundle does not declare okf_version; this profile requires 0.2 or later
```

## Workaround

Declare the existing 0.2 version in docs/capabilities/index.md, matching the other local bundles.
