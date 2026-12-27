# Combined performance gate for explanations, metrics and store tracing

**Candidate `62614e6` passed all six paired runs and all three sequential
schema reads.** Every measured workload had zero request errors. The tested
runtime was merged unchanged in `f6762c7`.

With telemetry on against `9873777`, lookup gained 14.30% in single-store mode
and 13.21% with two tenants. Nested checks lost 0.56% and 0.76%. Cached checks
gained 9.78% and 8.86%. The closest call with telemetry off was a 2.88% loss
on two-tenant cached checks against `9873777`. The same workload lost 1.77%
against `09a7d6b`, where the [previous build](mp13-projected-performance.md)
had lost 3.16%.

## Reading the results

[ADR 11](../../../docs/adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md)
uses paired measurements for six workloads and sequential measurements for
`schema-read`. None of those p99 rows triggered the
[MasterPlan recheck rule](../../../docs/masterplans/13-make-en-decisions-explainable-and-measurable.md#integration-points).
The uncapped telemetry-off sequential runs did flag throughput and p99 on
other rows. Against `09a7d6b`, both flagged for direct and cached checks.
Against `9873777`, throughput flagged for direct checks, cached checks and
writes, and p99 flagged for cached checks and writes. Their paired comparisons
passed. The tables retain those sequential results so operators running with
uncapped capabilities can see them.

Each cell with two values shows the reference and candidate medians in that
order. The paired deltas use the median of within-round ratios. The same
server and load driver ran all nine comparisons. Each discarded a warm-up
round and measured three rounds with 32 threads, five seconds of warm-up
and 30 seconds of measurement per workload. Paired runs set `GHCRTS=-N4`
for each server. Only `09a7d6b` used `--legacy-tuple-indexes`.

## Reproduction and checks

The [manifest](mp13-codec-performance.json) records arguments, revisions,
SHA-256 digests, collector configuration and counters. The offline build
used GHC 9.12.4 with `-O1` and `--constraint=network==3.2.17.0` to match
the cached build. No repository dependency constraint changed for that
comparison. With telemetry on, both servers exported to the same local
collector. All accepted spans were exported and none were refused.

The [label reuse experiment](mp13-operation-label-reuse.md) measured the
metrics callback in isolation before combining it with strict store capture.
The final build also encodes log lines outside the write lock, reuses fixed
columns in reverse reads and processes consistency token fields directly as
text. Even a decision-cache hit needs a token and grant metadata. Tests cover
the original token bytes, adjacent escapes, malformed input, full-width
transaction IDs, pagination and zero-limit reads. The final short probe
against `9873777` used three paired six-second trials after three seconds of
warm-up with telemetry enabled. It measured −0.98% for nested checks and
+12.23% for lookup. The manifest includes the samples.

The core interface and conformance suites, PostgreSQL integration and revision
suites, metrics and histogram suites, Servant and all three server suites
passed, including the upgrade from `09a7d6b`. All seven smoke workloads and
20 Hurl requests succeeded. A recovered tenant emitted three child spans on
the cold check and none on the repeat. Decisions and cache counters matched
the untraced run. OTLP checks covered lookup labels, unknown permissions,
sampled and unsampled parents and disabled sampling. Failed reads carried
a fixed error without a row count or exception details.

The [live integration check](mp13-codec-integration.json) matched the denied
decision, schema hash and tree across HTTP and CLI. All 168 relation references
resolved in the active model. A separate ordinary check produced the expected
permission histogram and denied result counter.

## 09a7d6b, telemetry off, legacy indexes restored

### Single store

[Raw results](mp13-codec-legacy-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,957.033 / 4,953.467 | 6.439 / 6.426 | 8.074 / 8.146 | 9.675 / 9.823 | +0.47% | +1.29% |
| check-nested | 2,365.500 / 2,360.200 | 13.376 / 13.400 | 15.396 / 15.473 | 17.025 / 17.166 | +0.28% | -0.63% |
| check-cached | 5,699.967 / 5,650.967 | 5.800 / 5.807 | 7.475 / 7.434 | 8.538 / 8.482 | -0.86% | -0.66% |
| lookup | 727.500 / 853.567 | 43.809 / 37.313 | 50.640 / 43.346 | 53.888 / 46.632 | +17.33% | -13.82% |
| check-last-key | 5,002.067 / 5,023.067 | 6.356 / 6.372 | 7.670 / 7.728 | 9.455 / 9.479 | +0.42% | +0.25% |
| schema-read | 7,267.367 / 7,267.000 | 4.197 / 4.197 | 5.955 / 5.960 | 7.092 / 7.088 | -0.01% | +0.06% |
| write | 5,677.000 / 6,023.167 | 5.317 / 4.986 | 8.479 / 8.203 | 12.014 / 11.633 | +6.10% | -4.17% |

### Two tenants

[Raw results](mp13-codec-legacy-tenants.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,943.667 / 4,934.633 | 6.359 / 6.388 | 8.206 / 8.260 | 9.855 / 9.989 | -0.16% | +1.36% |
| check-nested | 2,334.000 / 2,339.533 | 13.463 / 13.437 | 15.587 / 15.610 | 17.040 / 17.085 | +0.27% | -0.12% |
| check-cached | 6,563.767 / 6,447.733 | 4.941 / 4.976 | 6.739 / 6.787 | 8.275 / 8.373 | -1.77% | +1.18% |
| lookup | 723.400 / 849.633 | 44.086 / 37.458 | 51.074 / 43.531 | 54.509 / 46.343 | +16.83% | -14.83% |
| check-last-key | 4,919.600 / 4,936.033 | 6.417 / 6.420 | 7.853 / 7.922 | 9.521 / 9.641 | +0.33% | +1.26% |
| schema-read | 7,463.567 / 7,463.400 | 4.095 / 4.095 | 5.684 / 5.684 | 6.627 / 6.629 | -0.00% | -0.09% |
| write | 5,532.867 / 5,864.100 | 5.368 / 5.021 | 9.461 / 9.155 | 13.764 / 12.668 | +6.06% | -7.67% |

### Sequential

[Raw results](mp13-codec-legacy-sequential.json). Schema read passed. Other sequential throughput flags were check-direct, check-cached.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 10,914.433 / 9,386.800 | 2.844 / 3.331 | 4.060 / 4.645 | 5.382 / 6.169 | -14.00% (flag) | +14.62% (flag) |
| check-nested | 4,533.000 / 4,376.367 | 6.953 / 7.242 | 8.707 / 8.815 | 10.230 / 10.390 | -3.46% | +1.56% |
| check-cached | 16,812.533 / 14,165.133 | 1.591 / 2.257 | 3.131 / 3.621 | 4.237 / 4.941 | -15.75% (flag) | +16.62% (flag) |
| lookup | 2,165.800 / 2,225.100 | 14.273 / 13.645 | 22.140 / 21.751 | 26.524 / 26.617 | +2.74% | +0.35% |
| check-last-key | 10,373.400 / 9,430.033 | 2.964 / 3.325 | 4.161 / 4.497 | 5.440 / 5.942 | -9.09% | +9.23% |
| schema-read | 26,311.467 / 29,690.400 | 0.950 / 0.821 | 2.339 / 2.282 | 3.481 / 3.412 | +12.84% | -1.98% |
| write | 8,743.567 / 8,781.633 | 3.055 / 3.065 | 7.915 / 7.824 | 11.399 / 11.179 | +0.44% | -1.93% |

## 9873777, telemetry off, current indexes

### Single store

[Raw results](mp13-codec-before-off-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,899.567 / 4,928.067 | 6.531 / 6.498 | 8.001 / 7.980 | 9.746 / 9.911 | +0.92% | +1.69% |
| check-nested | 2,307.967 / 2,321.100 | 13.746 / 13.668 | 15.564 / 15.466 | 17.196 / 17.088 | +0.31% | +0.05% |
| check-cached | 5,165.633 / 5,094.267 | 6.162 / 6.168 | 7.720 / 7.754 | 8.627 / 8.632 | -1.38% | +0.16% |
| lookup | 730.333 / 854.333 | 43.630 / 37.340 | 50.641 / 43.144 | 53.998 / 45.792 | +16.98% | -14.83% |
| check-last-key | 4,838.267 / 4,852.933 | 6.573 / 6.587 | 7.947 / 7.989 | 9.841 / 9.894 | +0.48% | +0.73% |
| schema-read | 8,085.633 / 8,144.067 | 4.174 / 4.172 | 5.240 / 5.231 | 6.481 / 6.475 | +0.72% | +0.03% |
| write | 4,876.433 / 4,999.633 | 5.611 / 5.426 | 10.000 / 9.882 | 11.352 / 11.349 | +2.53% | -0.36% |

### Two tenants

[Raw results](mp13-codec-before-off-tenants.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,781.800 / 4,864.000 | 6.564 / 6.510 | 8.617 / 8.570 | 10.280 / 10.180 | +0.86% | +1.43% |
| check-nested | 2,247.000 / 2,257.733 | 14.030 / 13.944 | 16.616 / 16.598 | 18.067 / 18.224 | +0.44% | +0.35% |
| check-cached | 5,727.400 / 5,562.667 | 5.611 / 5.681 | 8.129 / 8.057 | 9.315 / 9.281 | -2.88% | -0.08% |
| lookup | 703.733 / 820.600 | 45.274 / 38.781 | 52.662 / 45.182 | 56.619 / 48.402 | +16.61% | -14.51% |
| check-last-key | 4,849.833 / 4,888.000 | 6.518 / 6.504 | 8.229 / 8.265 | 10.038 / 9.934 | +0.79% | +0.09% |
| schema-read | 7,019.833 / 7,020.000 | 4.344 / 4.344 | 6.132 / 6.137 | 7.195 / 7.192 | +0.00% | -0.04% |
| write | 5,111.767 / 5,303.000 | 5.481 / 5.247 | 10.092 / 9.934 | 11.891 / 11.628 | +3.74% | -1.00% |

### Sequential

[Raw results](mp13-codec-before-off-sequential.json). Schema read passed. Other sequential throughput flags were check-direct, check-cached, write.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 10,335.167 / 9,381.433 | 3.008 / 3.332 | 4.400 / 4.749 | 5.829 / 6.276 | -9.23% (flag) | +7.67% |
| check-nested | 4,383.733 / 4,330.167 | 7.235 / 7.314 | 8.679 / 9.057 | 10.215 / 10.879 | -1.22% | +6.50% |
| check-cached | 16,504.133 / 13,738.733 | 1.630 / 2.335 | 3.220 / 3.659 | 4.281 / 4.896 | -16.76% (flag) | +14.37% (flag) |
| lookup | 2,074.833 / 2,299.333 | 14.804 / 13.294 | 23.071 / 20.799 | 27.338 / 25.620 | +10.82% | -6.28% |
| check-last-key | 10,265.567 / 9,218.167 | 3.028 / 3.411 | 4.330 / 4.586 | 5.613 / 5.996 | -10.20% | +6.82% |
| schema-read | 28,078.833 / 31,621.233 | 0.972 / 0.826 | 2.165 / 2.108 | 3.445 / 3.332 | +12.62% | -3.28% |
| write | 9,784.200 / 8,956.433 | 2.878 / 2.982 | 6.803 / 7.765 | 10.023 / 11.313 | -8.46% (flag) | +12.87% (flag) |

## 9873777, telemetry on, current indexes

### Single store

[Raw results](mp13-codec-before-on-paired.json). Paired verdict PASS. The collector accepted and exported 13,077,635 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,754.200 / 5,018.233 | 6.081 / 6.055 | 13.594 / 9.914 | 17.289 / 12.649 | +5.55% | -26.27% |
| check-nested | 2,265.633 / 2,253.767 | 13.414 / 13.853 | 21.832 / 18.080 | 25.679 / 22.032 | -0.56% | -15.10% |
| check-cached | 5,707.000 / 6,245.867 | 5.010 / 4.786 | 12.319 / 8.890 | 15.705 / 11.675 | +9.78% | -26.64% |
| lookup | 706.700 / 809.167 | 45.015 / 39.234 | 53.077 / 46.348 | 57.234 / 49.947 | +14.30% | -13.61% |
| check-last-key | 4,703.200 / 4,960.367 | 6.163 / 6.150 | 13.624 / 9.923 | 17.114 / 12.325 | +5.70% | -27.98% |
| schema-read | 8,580.933 / 10,094.767 | 2.975 / 2.782 | 10.162 / 6.226 | 14.009 / 7.862 | +17.59% | -43.92% |
| write | 4,203.300 / 4,622.767 | 6.918 / 6.654 | 14.821 / 10.215 | 18.976 / 13.447 | +9.92% | -29.14% |

### Two tenants

[Raw results](mp13-codec-before-on-tenants.json). Paired verdict PASS. The collector accepted and exported 12,812,979 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,772.600 / 5,007.633 | 6.031 / 6.034 | 13.444 / 9.990 | 16.862 / 12.548 | +4.62% | -25.50% |
| check-nested | 2,294.333 / 2,275.233 | 13.272 / 13.710 | 21.757 / 18.031 | 25.130 / 22.471 | -0.76% | -9.88% |
| check-cached | 5,644.433 / 6,128.000 | 4.981 / 4.786 | 12.043 / 9.015 | 16.171 / 11.914 | +8.86% | -27.17% |
| lookup | 715.267 / 809.767 | 44.404 / 39.284 | 52.376 / 46.057 | 56.245 / 49.348 | +13.21% | -12.26% |
| check-last-key | 4,788.133 / 4,990.300 | 6.071 / 6.095 | 13.114 / 9.999 | 16.787 / 12.664 | +4.61% | -24.01% |
| schema-read | 8,895.933 / 10,307.500 | 2.860 / 2.709 | 9.831 / 6.301 | 13.554 / 8.048 | +15.87% | -40.54% |
| write | 4,256.533 / 4,662.633 | 6.873 / 6.655 | 14.632 / 9.933 | 18.679 / 12.073 | +9.45% | -34.76% |

### Sequential

[Raw results](mp13-codec-before-on-sequential.json). Schema read passed. The collector accepted and exported 23,807,920 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 7,992.833 / 9,485.133 | 3.458 / 3.261 | 6.476 / 5.459 | 9.680 / 7.473 | +18.67% | -22.80% |
| check-nested | 3,961.733 / 4,211.900 | 7.132 / 7.325 | 12.418 / 10.005 | 14.742 / 12.167 | +6.31% | -17.47% |
| check-cached | 9,168.233 / 11,586.533 | 2.450 / 2.333 | 6.739 / 4.916 | 8.932 / 6.786 | +26.38% | -24.03% |
| lookup | 2,034.733 / 2,274.100 | 14.862 / 13.554 | 25.264 / 21.349 | 31.652 / 25.684 | +11.76% | -18.86% |
| check-last-key | 7,866.300 / 9,281.133 | 3.514 / 3.303 | 6.700 / 5.784 | 9.526 / 7.736 | +17.99% | -18.79% |
| schema-read | 10,711.633 / 16,793.767 | 1.960 / 1.790 | 7.215 / 3.860 | 9.379 / 5.283 | +56.78% | -43.67% |
| write | 7,312.833 / 8,957.267 | 3.855 / 3.448 | 6.688 / 6.003 | 11.591 / 9.368 | +22.49% | -19.18% |
