# Store-span capture in the lookup path

The [compact span probe](mp13-compact-store-spans.md) showed that capture and
queueing cost more than encoding and export on lookup. A follow-up isolated
the parts of capture. All the controls exported their usual request spans and
kept the shared metrics enabled. Each row comes from three direct paired trials
with 32 load threads per server, four GHC capabilities, a three-second warm-up,
and six measured seconds per workload.

| Work added on lookup | Extra server CPU (µs/request) | Throughput change |
| --- | ---: | ---: |
| Pass-through PostgreSQL observer and request-span lookup | +59 | −0.4% |
| Per-read timestamps and exception wrapper plus the store-run cleanup | +164 | −2.9% |
| Save completed records in request-local storage | +102 | −2.8% |
| Submit and drain records through the shared queue | +18 | +2.2% |

The queue comparison added little CPU and did not show a throughput loss.
Each stage is a separate simultaneous pair, so the medians describe each
change in isolation.

## Capture inside the database action

The new prototype records the three store read types inside the PostgreSQL
database interpreter's existing I/O action. It observes the result from the
connection or pool and creates the same completed-record batch for the faster
OTLP exporter. It also records a sanitized failure for a rejected cursor
before issuing a query. The PostgreSQL tracing tests, including the decoded
trace comparison for success, a failed snapshot, and a rejected cursor,
passed for both capture placements.

| Candidate versus its control | Nested-check throughput | Lookup throughput |
| --- | ---: | ---: |
| Database I/O capture versus the previous compact capture, with store-span export disabled on both | 0.0% | −0.4% |
| Database I/O capture versus the previous compact capture, with full OTLP export | −0.4% | −0.6% |
| Database I/O capture versus preserved server `9873777` | −3.7% | −9.7% |

The database I/O hook did not improve throughput. The guarded timing and
record allocation costs remained even when capture moved past the effect
wrapper.

## Evaluate records before enqueue

The previous capture could enqueue an unevaluated record whose row count
still referenced the result list. The strict variant evaluates the record and
row count on the request thread before appending it. Only the completed record
is retained until export. The trace tests also passed for this variant.

| Candidate versus its control | Lookup CPU change (µs/request) | Lookup throughput |
| --- | ---: | ---: |
| Strict capture versus previous compact capture | −181 | +3.3% |
| Strict capture versus preserved server `9873777` | +246 | −5.0% |
| Scratch build with request spans alone versus `9873777` | +131 | −4.2% |

Strict capture improved lookup on all three pairs against the previous compact
implementation. It still missed the 3% target against the preserved server.

## Request-span baseline

The request-span-only scratch server also trailed `9873777`, so separate lookup
pairs checked the preserved metrics runtime and the scratch operation labels.
`cb549fa` has the same runtime source as the accepted server. The labels-off
control still exported request spans with their normal HTTP and route metadata
and kept all operation metrics.

| Candidate versus its control | Lookup throughput |
| --- | ---: |
| Preserved metrics server `cb549fa` versus `9873777` | −1.6% |
| Scratch server without operation span labels versus `cb549fa` | −0.5% |
| Add operation labels to the scratch server's request spans | −1.6% |

All 96 observations had zero request errors, zero collector refusals, and no
logged prototype queue drops or export failures. The short lookup results
still miss the threshold, so the full ADR 11 comparison was deferred and the
store-tracing rollback remains in place.
[Raw measurements, per-trial ratios, and binary digests](mp13-store-span-capture.json)
