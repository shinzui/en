---
type: Friction Entry
title: "Safe Hurl startup assumes an occupied port"
description: "The process-compose readiness probe pins the service to port 8080, which another local process already uses."
generated:
  by: "codex-cli/gpt-6.2-sol"
  at: "2026-11-27T12:09:08Z"
frictionId: FRIC-5
status: "accepted"
impact: detour
kind: tooling
origin: "mori://shinzui/en"
affects: "mori://shinzui/en"
plan: "docs/plans/71-accept-the-api-key-in-a-header-the-kubernetes-api-server-forwards.md"
workaround: "Set EN_PORT and EN_SERVER_URL to a free port and override the process-compose readiness port for this run."
resolution: "The acceptance run used an alternate port and a temporary readiness-probe override. This local port collision leaves the shipped defaults usable."
amended:
  - by: "codex-cli/gpt-6.2-sol"
    at: "2026-11-27T12:14:37Z"
    change: "Record the free-port workaround used for the passing Hurl run."
---
# Safe Hurl startup assumes an occupied port

## Attempted

Preflight the default port for just start-and-test with lsof -nP -iTCP:8080 -sTCP:LISTEN.

## Encountered

An existing Apple container listener owns 127.0.0.1:8080, and the checked-in process-compose readiness probe targets that port.

## Workaround

Set EN_PORT and EN_SERVER_URL to a free port and override the process-compose readiness port for this run.
