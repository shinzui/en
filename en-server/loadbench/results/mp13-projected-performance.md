# Reverse read projection and the combined performance gate

**Candidate `49be156` missed the gate on one workload.** Against `09a7d6b`
in two-tenant mode, cached checks lost 3.16% with 2.85% measured spread and
a 3% tolerance. Both paired modes passed against `9873777` with telemetry off
and on. With telemetry on, lookup gained 14.7% and 13.0% and nested checks
lost 1.3% in both modes. All three sequential schema reads passed. There
were no request errors and no governing p99 flags.

## What changed

After the [previous comparison](mp13-shared-performance.md), a trial that
forced metric labels earlier, reused exhausted pages and deferred tuple IDs
lost 2.23% on nested checks and 3.92% on lookup. The next build dropped the
tuple ID change. PostgreSQL now returns only the varying fields of a reverse
read. The decoder supplies object type and relation from the same equality
conditions as the query. Pagination tests cover a resumed read, an exactly
full final page and a zero limit with a cursor.

The second probe lost 1.52% on nested checks and gained 11.37% on lookup.
Both probes used three paired six-second trials per workload after three seconds
of warm-up, with telemetry enabled on both servers against `9873777`. The
[manifest](mp13-projected-performance.json) includes those samples, server
digests, the full comparison commands and collector counters. The second probe
and full runs used the same frozen server. The offline build kept the earlier
dependency selection with `--constraint=network==3.2.17.0`.

## Verification and tables

The core interface and conformance suites, PostgreSQL integration and revision
tests, metrics and histogram tests, Servant and all three server suites passed.
So did the seven smoke workloads and 20 HTTP requests. A cold check on a
recovered tenant produced three child spans, the warm check none. The
[live integration check](mp13-projected-integration.json) matched the denied
HTTP and CLI explanations, verified all 168 references against the schema
model and checked the two permission series.

Each table reports baseline / candidate medians. Paired deltas use the median
of within-round ratios. Only schema read is judged sequentially. Each full
run discarded one round and measured three with 32 threads, five seconds of
warm-up and 30 seconds per workload. Paired runs used four capabilities per
server. Sequential runs used the default capabilities. Only the comparison
against `09a7d6b` restored legacy indexes.

## 09a7d6b, telemetry off, legacy indexes restored

### Single store

[Raw results](mp13-projected-legacy-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,906.233 / 4,843.367 | 6.478 / 6.573 | 7.891 / 8.060 | 9.880 / 9.978 | -0.44% | +0.86% |
| check-nested | 2,317.933 / 2,294.067 | 13.685 / 13.830 | 15.459 / 15.620 | 17.020 / 17.124 | -0.53% | +0.22% |
| check-cached | 5,749.633 / 5,619.267 | 5.862 / 5.892 | 7.455 / 7.476 | 8.848 / 8.888 | -1.99% | +0.45% |
| lookup | 727.200 / 831.567 | 43.749 / 38.298 | 51.264 / 44.518 | 55.019 / 47.916 | +15.95% | -13.50% |
| check-last-key | 4,712.433 / 4,735.933 | 6.669 / 6.704 | 8.478 / 8.675 | 10.294 / 10.067 | -0.63% | +0.99% |
| schema-read | 6,906.200 / 6,911.133 | 4.449 / 4.448 | 6.075 / 6.076 | 7.141 / 7.140 | +0.03% | +0.00% |
| write | 3,749.400 / 3,834.467 | 7.730 / 7.418 | 11.047 / 10.742 | 12.599 / 12.196 | +8.07% | -3.20% |

### Two tenants

[Raw results](mp13-projected-legacy-tenants.json). Paired verdict REGRESSION.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,559.600 / 4,552.167 | 6.878 / 6.930 | 8.913 / 8.893 | 10.777 / 10.501 | -0.16% | +0.90% |
| check-nested | 2,150.933 / 2,141.367 | 14.502 / 14.624 | 17.186 / 17.295 | 18.905 / 18.906 | -0.56% | +0.10% |
| check-cached | 5,845.933 / 5,647.133 | 5.588 / 5.752 | 8.044 / 8.095 | 9.575 / 9.673 | -3.16% (flag) | -0.24% |
| lookup | 707.700 / 821.567 | 44.926 / 38.730 | 52.075 / 44.867 | 55.768 / 47.752 | +15.83% | -14.69% |
| check-last-key | 4,622.333 / 4,614.267 | 6.832 / 6.888 | 8.424 / 8.604 | 10.441 / 10.416 | -0.17% | +0.13% |
| schema-read | 6,917.633 / 6,917.733 | 4.488 / 4.489 | 6.051 / 6.051 | 7.198 / 7.207 | -0.00% | +0.00% |
| write | 5,249.800 / 5,517.800 | 5.756 / 5.423 | 9.463 / 9.228 | 11.923 / 11.765 | +5.02% | -2.17% |

### Sequential

[Raw results](mp13-projected-legacy-sequential.json). Schema read passed. Other sequential throughput flags were check-cached.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 8,383.233 / 7,951.633 | 3.714 / 3.904 | 5.737 / 5.731 | 7.570 / 7.493 | -5.15% | -1.02% |
| check-nested | 3,578.200 / 3,784.233 | 8.601 / 8.266 | 11.269 / 10.804 | 13.040 / 12.440 | +5.76% | -4.60% |
| check-cached | 14,818.567 / 11,507.133 | 1.778 / 2.728 | 3.787 / 4.456 | 5.015 / 5.880 | -22.35% (flag) | +17.25% |
| lookup | 1,756.300 / 2,039.833 | 17.263 / 14.958 | 28.554 / 24.209 | 37.699 / 30.297 | +16.14% | -19.63% |
| check-last-key | 8,525.133 / 7,660.467 | 3.671 / 4.062 | 5.527 / 5.885 | 7.194 / 7.548 | -10.14% | +4.92% |
| schema-read | 21,941.867 / 24,628.700 | 1.186 / 0.995 | 2.758 / 3.020 | 3.917 / 4.246 | +12.25% | +8.40% |
| write | 7,484.067 / 7,285.000 | 3.578 / 3.684 | 9.291 / 9.590 | 13.547 / 13.934 | -2.66% | +2.86% |

## 9873777, telemetry off, current indexes

### Single store

[Raw results](mp13-projected-before-off-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 5,033.533 / 5,017.733 | 6.306 / 6.389 | 7.743 / 7.822 | 9.516 / 9.501 | +0.35% | +0.55% |
| check-nested | 2,352.867 / 2,357.633 | 13.440 / 13.408 | 15.457 / 15.449 | 17.121 / 17.021 | +0.16% | +0.46% |
| check-cached | 5,420.133 / 5,394.067 | 5.971 / 5.976 | 7.536 / 7.551 | 8.481 / 8.487 | -0.48% | +0.07% |
| lookup | 732.667 / 854.133 | 43.555 / 37.308 | 50.618 / 43.289 | 53.947 / 46.126 | +16.71% | -14.50% |
| check-last-key | 4,758.267 / 4,767.000 | 6.638 / 6.681 | 8.277 / 8.342 | 9.998 / 10.061 | +0.39% | -0.75% |
| schema-read | 7,490.067 / 7,490.033 | 4.190 / 4.184 | 5.705 / 5.690 | 6.841 / 6.834 | -0.00% | -0.07% |
| write | 5,780.800 / 5,959.800 | 5.200 / 5.011 | 8.772 / 8.728 | 10.094 / 10.027 | +3.10% | -0.66% |

### Two tenants

[Raw results](mp13-projected-before-off-tenants.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,909.033 / 4,974.733 | 6.374 / 6.414 | 8.234 / 8.226 | 10.279 / 10.076 | +0.68% | -0.12% |
| check-nested | 2,256.700 / 2,247.300 | 13.658 / 13.716 | 17.834 / 17.910 | 20.309 / 20.479 | -0.42% | +0.64% |
| check-cached | 4,810.300 / 4,816.633 | 6.268 / 6.268 | 8.552 / 8.520 | 10.059 / 10.006 | -0.53% | +0.29% |
| lookup | 698.300 / 806.100 | 45.088 / 38.874 | 56.304 / 48.896 | 61.792 / 53.865 | +15.44% | -12.83% |
| check-last-key | 3,910.500 / 3,909.200 | 8.010 / 8.058 | 10.286 / 10.260 | 11.807 / 11.822 | -0.43% | +0.85% |
| schema-read | 5,431.133 / 5,431.267 | 5.627 / 5.627 | 7.814 / 7.813 | 8.812 / 8.810 | +0.00% | -0.02% |
| write | 3,901.000 / 3,961.000 | 7.457 / 7.274 | 11.076 / 10.999 | 12.361 / 12.322 | +1.54% | +0.12% |

### Sequential

[Raw results](mp13-projected-before-off-sequential.json). Schema read passed. Other sequential throughput flags were check-direct, check-cached, write.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 10,871.567 / 9,406.033 | 2.872 / 3.313 | 4.121 / 4.518 | 5.405 / 5.979 | -13.48% (flag) | +10.62% |
| check-nested | 4,501.233 / 4,453.300 | 7.102 / 7.176 | 8.187 / 8.251 | 10.026 / 10.049 | -1.06% | +0.23% |
| check-cached | 16,909.200 / 13,085.767 | 1.590 / 2.468 | 3.135 / 3.752 | 4.144 / 5.077 | -22.61% (flag) | +22.51% (flag) |
| lookup | 2,127.267 / 2,402.733 | 14.338 / 12.854 | 22.359 / 19.826 | 27.108 / 23.628 | +12.95% | -12.84% |
| check-last-key | 10,473.433 / 9,530.300 | 2.952 / 3.271 | 4.127 / 4.313 | 5.456 / 5.768 | -9.01% | +5.72% |
| schema-read | 29,856.233 / 32,075.367 | 0.930 / 0.823 | 2.027 / 2.079 | 3.274 / 3.267 | +7.43% | -0.21% |
| write | 10,121.967 / 9,306.367 | 2.809 / 2.889 | 6.368 / 7.374 | 9.302 / 10.515 | -8.06% (flag) | +13.04% (flag) |

## 9873777, telemetry on, current indexes

### Single store

[Raw results](mp13-projected-before-on-paired.json). Paired verdict PASS. The collector accepted and exported 13,281,195 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,889.333 / 5,095.033 | 5.937 / 6.002 | 13.073 / 9.662 | 16.687 / 12.223 | +4.09% | -25.87% |
| check-nested | 2,322.367 / 2,293.533 | 13.144 / 13.652 | 21.501 / 17.569 | 24.962 / 21.692 | -1.30% | -12.90% |
| check-cached | 5,802.667 / 6,259.367 | 4.926 / 4.810 | 12.118 / 8.745 | 15.285 / 10.931 | +8.01% | -28.52% |
| lookup | 715.367 / 825.800 | 44.424 / 38.447 | 52.516 / 45.166 | 56.462 / 48.545 | +14.68% | -13.87% |
| check-last-key | 4,809.800 / 5,018.933 | 6.042 / 6.105 | 13.361 / 9.730 | 16.737 / 12.364 | +4.35% | -26.13% |
| schema-read | 8,854.833 / 10,385.767 | 2.887 / 2.723 | 10.216 / 6.166 | 13.825 / 7.774 | +17.29% | -43.06% |
| write | 4,271.600 / 4,685.500 | 6.853 / 6.644 | 14.658 / 9.766 | 18.432 / 12.257 | +9.56% | -34.14% |

### Two tenants

[Raw results](mp13-projected-before-on-tenants.json). Paired verdict PASS. The collector accepted and exported 13,320,357 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,896.300 / 5,081.000 | 5.922 / 5.988 | 13.336 / 9.960 | 16.515 / 12.749 | +3.77% | -22.61% |
| check-nested | 2,328.167 / 2,294.600 | 13.093 / 13.599 | 21.435 / 17.801 | 25.078 / 21.756 | -1.29% | -13.65% |
| check-cached | 5,829.300 / 6,246.000 | 4.892 / 4.796 | 12.024 / 8.932 | 15.406 / 11.486 | +6.87% | -24.99% |
| lookup | 714.900 / 817.300 | 44.467 / 38.848 | 52.402 / 45.918 | 56.200 / 49.637 | +13.01% | -11.26% |
| check-last-key | 4,869.367 / 5,037.633 | 5.958 / 6.057 | 12.914 / 9.798 | 16.399 / 12.240 | +2.74% | -25.10% |
| schema-read | 8,841.800 / 10,275.533 | 2.877 / 2.734 | 10.077 / 6.432 | 13.775 / 8.177 | +16.05% | -40.64% |
| write | 4,272.500 / 4,646.367 | 6.826 / 6.664 | 14.886 / 10.068 | 18.950 / 12.508 | +8.54% | -33.99% |

### Sequential

[Raw results](mp13-projected-before-on-sequential.json). Schema read passed. The collector accepted and exported 22,372,751 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 7,297.467 / 9,259.433 | 3.749 / 3.277 | 7.630 / 5.700 | 10.807 / 7.943 | +26.89% | -26.50% |
| check-nested | 3,592.500 / 4,178.700 | 7.831 / 7.368 | 14.351 / 10.001 | 17.834 / 12.362 | +16.32% | -30.68% |
| check-cached | 8,307.100 / 11,511.633 | 2.746 / 2.344 | 7.974 / 4.966 | 10.794 / 6.868 | +38.58% | -36.37% |
| lookup | 1,917.133 / 2,118.367 | 15.731 / 14.506 | 26.981 / 22.976 | 34.165 / 28.080 | +10.50% | -17.81% |
| check-last-key | 7,235.500 / 8,471.267 | 3.760 / 3.539 | 7.795 / 6.321 | 10.797 / 8.762 | +17.08% | -18.85% |
| schema-read | 9,470.133 / 12,996.933 | 2.240 / 2.197 | 8.659 / 4.721 | 12.167 / 6.205 | +37.24% | -49.00% |
| write | 6,845.267 / 8,192.533 | 4.164 / 3.685 | 7.497 / 6.487 | 11.619 / 10.302 | +19.68% | -11.33% |
