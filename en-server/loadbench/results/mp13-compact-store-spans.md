# Compact store span probe

The scratch prototype captures one completed record per PostgreSQL store read.
The record keeps the read type, object type, relation, request thread, start and
end times, and row count or fixed failure status. The interpreter captures the
parent once and submits one group per store run to a bounded queue. The worker
assigns span IDs using the SDK generator and builds OTLP messages directly.
Request spans continue through the SDK and the faster exporter from the
[optimization trials](mp13-tracing-optimization.md).

The compact path uses the default parent-based sampler and attribute limits.
It falls back to the SDK span path for other configured samplers or attribute
limits. The compact worker drains on shutdown and uses the same OTLP HTTP
transport and timeout settings as the earlier prototype. [OpenTelemetry SDK](mori://iand675/hs-opentelemetry/packages/hs-opentelemetry-sdk)

The PostgreSQL trace tests passed. The compact path produced three spans in
one group for three uncached reads, produced no new spans on cache hits or
outside a request, and emitted one sanitized failure span for an invalid
snapshot. Decoded success and failure batches matched the stock SDK output
after normalizing freshly generated span IDs and attribute order. The test
also verified that the new IDs were valid and distinct.

## Preserved reference

Three paired trials used 32 threads and four GHC capabilities per server, a
three-second warm-up, and eight seconds of measurement. Both servers used the
current PostgreSQL fixture indexes. The driver verified the result of each
workload before applying load.

| Comparison | Nested-check CPU change (µs/request) | Nested throughput | Lookup CPU change (µs/request) | Lookup throughput |
| --- | ---: | ---: | ---: | ---: |
| Compact store spans versus the earlier faster exporter | −20 | +1.6% | −66 | +4.0% |
| Compact store spans versus preserved server `9873777` | +58 | −2.8% | +438 | −8.4% |

The compact prototype brought the nested-check median within the 3% target in
the short probe. All three lookup trials against `9873777` missed the target,
with throughput losses between 7.2% and 8.7%. The full ADR 11 gate was deferred
and store tracing remains rolled back.

## Capture and export controls

The capture-only control runs the same interpreter, submits completed records,
and drains the same queue. The worker discards the batches before encoding.
All controls still export SDK request spans.

| Stage added | Nested-check CPU change (µs/request) | Nested throughput | Lookup CPU change (µs/request) | Lookup throughput |
| --- | ---: | ---: | ---: | ---: |
| Capture and drain compact records versus request spans alone | +54 | −2.8% | +277 | −4.8% |
| Encode and export compact records versus capture and drain alone | +18 | −1.9% | +4 | −1.2% |

Lookup's capture-and-queue overhead exceeded the 3% target in all three direct
pairs, even with store-span export skipped. The exporter contributed a smaller
throughput drop in these controls. Each row comes from its own matched pairs.

All 48 observations had zero request errors and the Collector refused no
spans. In the preserved-reference trials, the Collector accepted 99.0% to
100.4% of the estimated volume, using seven spans per traced nested check,
eight per traced lookup, and one per request on the preserved server. No
prototype queue drops or export failures were logged.
[Raw measurements, per-trial ratios, and binary digests](mp13-compact-store-spans.json)

The [capture follow-up](mp13-store-span-capture.md) splits the capture stages
and measures the effect of evaluating each row count before enqueue.
