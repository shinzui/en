# Store tracing CPU profile

Store spans added 158 µs of server CPU per nested check and 398 µs per lookup
with OTLP enabled. Protobuf conversion and encoding accounted for 109 µs per
nested check, the largest measured stage. Recording spans and batching them
added 297 µs per lookup before encoding or transport. Throughput with encoding
alone fell by nearly as much as with full OTLP export on both workloads.
[Measurements and binary digests](mp13-tracing-profile.json)

## Paired controls

The profiling build was based on `ccf81b7`. Each pair used the same binary with
store spans enabled on one server and disabled on the other. Both servers kept
the sampled HTTP request spans and operation metrics. Each server had four GHC
capabilities and 32 load threads. For each workload and mode, three trials ran
both servers simultaneously, with a three-second warm-up and an eight-second
measurement window. The load driver used the existing nested-check and lookup
workloads and the current fixture indexes. It verified an allowed nested check
and a lookup result of 105 objects.

| Work included in each mode | Nested extra CPU (µs/request) | Nested throughput change | Lookup extra CPU (µs/request) | Lookup throughput change |
| --- | ---: | ---: | ---: | ---: |
| Record and end spans with a no-op processor | 21 | −1.1% | 170 | −3.0% |
| Add SDK batching and discard the batch | 52 | −3.5% | 297 | −8.6% |
| Add Protobuf conversion and force the encoded bytes | 161 | −13.9% | 400 | −10.6% |
| Run the SDK's full OTLP HTTP exporter | 158 | −13.9% | 398 | −10.4% |

Extra CPU is the median of the three paired differences in process CPU time per
completed request, measured with macOS `ps`. Throughput change is the median of
the three paired ratios. Subtracting adjacent modes within the same numbered
trial and taking the median estimates an increment of 109 µs for nested-check
Protobuf conversion and encoding (range 97–121 µs) and 82 µs for lookup (54–141
µs). The corresponding transport increments varied around zero for nested
checks (−10 to 9 µs) and lookup (−21 to 47 µs). The local OTLP receiver saw
roughly six extra spans per nested check and seven per lookup. Across all
profiling runs there were zero request errors and zero collector refusals.

## SDK and exporter paths

In the Haskell OpenTelemetry SDK 1.0.0.0, `spanProcessorOnEnd` performs an
`atomicModifyIORef'` on the batch state to add each span to a vector builder
grouped by instrumentation scope. In the OTLP exporter 1.0.0.0,
`immutableSpansToProtobuf` converts the batch, including span IDs, parent context
and attributes, and `encodeMessage` serializes it through `proto-lens` 0.7.1.7.
The encoding control forced the resulting bytes and discarded them. Full export
sent them over HTTP to the local Collector 0.155.0. [SDK](mori://iand675/hs-opentelemetry/packages/hs-opentelemetry-sdk) ·
[OTLP exporter](mori://iand675/hs-opentelemetry/packages/hs-opentelemetry-exporter-otlp)

Five additional nested-check runs used macOS `sample` at 2 ms intervals and
GHC RTS statistics. Captures of the frozen tracing binary and encoding control
include Protobuf byte writer frames such as `putBytes` and `putVarInt`, which
are absent in the recording and batch-discard captures. The stack captures also
include parked threads. The CPU estimates use the paired process measurements.
The JSON also contains the 44 sequential observations used to check the frozen
reference, metrics candidate and diagnostic controls. The paired runs control
for variation in throughput seen between sequential runs.

These short diagnostic runs cover two workloads under a local collector. The
full [ADR 11 comparison](mp13-tracing-performance.md#isolated-confirmation)
remains the acceptance evidence. It measured throughput losses of 15.8% for
nested checks and 13.7% for lookup. Store tracing remains rolled back.

The [follow-up optimization trials](mp13-tracing-optimization.md) compare the
recording and batch stages directly and measure the faster exporter over HTTP.
