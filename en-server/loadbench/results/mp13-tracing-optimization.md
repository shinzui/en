# Store tracing optimization trials

The follow-up to the [CPU profile](mp13-tracing-profile.md) measured the request
path and SDK stages in direct pairs. The diagnostic builds used the current
fixture indexes and retained request spans and operation metrics. Each trial
used two concurrent standalone servers with four GHC capabilities and 32 load
threads each. The driver checked authorization results before each run. The
reported CPU and throughput changes are medians of three paired trials. Each
trial used a three-second warm-up. Measurement windows were eight seconds for
the stage split and six seconds for the optimization comparisons.

## Request path and batching

| Stage added | Nested extra CPU (µs/request) | Nested throughput change | Lookup extra CPU (µs/request) | Lookup throughput change |
| --- | ---: | ---: | ---: | ---: |
| Install the pass-through store interposer | +11 | −0.5% | +60 | −0.7% |
| Create and end SDK spans with a no-op processor | +17 | −1.0% | +153 | −3.2% |
| Enqueue spans in the SDK batch processor and discard each batch | +28 | −1.9% | +102 | −5.2% |

The span recording and batching estimates both came from direct comparisons of
adjacent stages. The lookup recording increase ranged from 152 to 166 µs per
request. The batching increase ranged from 101 to 183 µs. The collector's
end-of-run metrics scrape was interrupted after all 36 observations had been
written. The request records report no errors.

## Optimization probes

Each row changes one part of the profiling server. The encoding rows force the
serialized bytes and discard them. The HTTP rows use the local Collector
0.155.0 and the same HTTP settings as the [original comparison](mp13-tracing-performance.md).

| Candidate versus its control | Nested CPU change (µs/request) | Nested throughput change | Lookup CPU change (µs/request) | Lookup throughput change |
| --- | ---: | ---: | ---: | ---: |
| Run the span lifecycle in a single IO bracket versus the effectful wrapper | −10 | +0.8% | +10 | −1.2% |
| Enqueue in a bounded list and group spans after draining versus stock batch and discard | +7 | −1.1% | +40 | +1.9% |
| Bounded-list queue versus stock batching with full OTLP HTTP export | +2 | −0.2% | +16 | −0.3% |
| Encode from SDK spans using one size-tracked builder versus stock Protobuf conversion and encoding | −115 | +12.2% | −59 | +2.1% |

The single IO bracket and bounded-list queue failed to reduce lookup CPU in
these comparisons. The faster encoder writes nested Protobuf messages into one
builder with precomputed lengths. This skips the intermediate span objects and
strict byte arrays created by the stock converter and encoder. Spans with
events or links use the stock span encoder. The prototype matched the decoded
stock export for all 449 captured batches from both workloads.

The PostgreSQL fixture tests passed with the standard wrapper, the single IO
bracket, and the direct store observer. They verified parent spans, three real
reads, cache hits, and a failed read that recorded a fixed status without private
values. The prototype also matched the decoded stock export for the failure
trace in each test.

## Full HTTP export probes

The optimized exporter used the SDK's HTTP transport and configuration, with
the encoder substituted. The second variant also traced reads directly in the
PostgreSQL interpreter, below the cache. That variant avoided the separate
effect interposer and retained the same attributes and error handling. Both
variants exported store spans to the Collector during the measurements.

| Candidate versus its control | Nested throughput change | Lookup throughput change |
| --- | ---: | ---: |
| Faster exporter versus stock exporter, with tracing on both servers | +12.6% | +2.4% |
| Add the direct store observer to the faster exporter | +0.3% | +1.6% |
| Faster exporter versus preserved server `9873777` | −4.9% | −10.1% |
| Faster exporter and direct store observer versus `9873777` | −4.7% | −11.2% |

The Collector refused zero spans. Across measurement windows it accepted 98.8%
to 100.5% of the expected volume, using approximately seven spans per traced
nested check, eight per traced lookup and one per reference request. All 132
workload observations had zero request errors.

The probes missed the 3% throughput tolerance. The full ADR 11 acceptance
comparison was deferred and the runtime tracing rollback is still in place.
[Raw measurements, per-trial changes and binary digests](mp13-tracing-optimization.json)

The [compact store-span probe](mp13-compact-store-spans.md) uses the faster
exporter with one submission of completed read records per store run.
