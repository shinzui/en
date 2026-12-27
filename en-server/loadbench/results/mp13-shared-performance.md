# Full comparison with shared operation labels

**Candidate `5279ef2` failed the throughput gate.** With telemetry on,
lookup lost 3.86% in single-store mode and 3.31% with two tenants against
`9873777`. With telemetry off, cached checks lost 3.04% in two-tenant
mode against that reference. All three losses exceeded the 3% tolerance.
The [short probe](mp13-operation-label-reuse.md) cleared 3% on both workloads.

All nine runs had zero request errors. Each sequential schema-read row passed.
No governing p99 comparison flagged a regression. Sequential lookup and write
p99 flagged with telemetry off against `9873777`. Those workloads use paired
results, which passed the p99 check. The tables include all sequential flags.

## Reproduction and functional checks

The [run manifest](mp13-shared-performance.json) records the frozen binary
digests, revisions, arguments, collector configuration, and functional proof.
The server and standard load driver were copied from one detached build.
Both paired modes used four GHC capabilities per server. Sequential runs used
the driver's default uncapped settings. Each workload used 32 threads, five
seconds of warm-up and 30 seconds of measurement. All runs discarded one full
round before three measured rounds. The fixture restored the old tuple indexes
only for `09a7d6b`.

The six metrics, Servant and server suites passed, including the upgrade from
`09a7d6b`. All seven smoke workloads and 20 Hurl requests passed. On a
recovered tenant the first check produced three child spans and the repeat
produced none, with identical decisions and cache totals to telemetry off.
The PostgreSQL tests checked sanitized failures, row counts and decoded OTLP
against the SDK. The request labels covered both lookup routes and an unknown
permission. A separate live check produced a request span on both binaries
and two additional store spans on the candidate. An unsampled parent and the
always-off sampler both produced zero spans. The collector refused no spans.
The first enabled report was recovered from the original benchmark JSON and
collector snapshot after the local reporter failed to parse scientific notation.

Cells show reference / candidate medians. Paired changes are medians of
within-round ratios. A flag uses the load driver's own tolerance. Only the
sequential schema-read row governs that workload.

## 09a7d6b, telemetry off, legacy indexes restored

### Single store

[Raw results](mp13-shared-legacy-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,953.967 / 4,938.867 | 6.418 / 6.470 | 7.834 / 7.952 | 9.723 / 9.674 | -0.30% | -0.48% |
| check-nested | 2,308.333 / 2,294.300 | 13.740 / 13.827 | 15.498 / 15.603 | 17.102 / 17.042 | -0.61% | -0.35% |
| check-cached | 5,334.100 / 5,219.767 | 6.025 / 6.069 | 7.759 / 7.720 | 8.750 / 8.658 | -2.14% | -0.06% |
| lookup | 730.700 / 723.267 | 43.612 / 44.085 | 50.573 / 50.871 | 54.319 / 54.387 | -0.42% | -0.73% |
| check-last-key | 4,961.300 / 4,907.333 | 6.426 / 6.505 | 7.720 / 7.842 | 9.592 / 9.872 | -1.06% | +1.34% |
| schema-read | 7,199.433 / 7,199.600 | 4.206 / 4.206 | 5.667 / 5.670 | 6.823 / 6.822 | +0.00% | -0.01% |
| write | 5,514.400 / 5,814.500 | 5.458 / 5.153 | 9.281 / 9.058 | 11.015 / 10.679 | +5.44% | -3.05% |

### Two tenants

[Raw results](mp13-shared-legacy-tenants.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 5,029.033 / 5,064.467 | 6.300 / 6.345 | 7.834 / 7.897 | 9.810 / 9.775 | +0.52% | -0.36% |
| check-nested | 2,381.067 / 2,355.733 | 13.345 / 13.483 | 15.046 / 15.227 | 16.570 / 16.903 | -0.90% | +0.98% |
| check-cached | 5,616.967 / 5,546.333 | 5.859 / 5.876 | 7.288 / 7.268 | 8.502 / 8.492 | -1.26% | +0.31% |
| lookup | 731.267 / 731.767 | 43.552 / 43.525 | 50.444 / 50.534 | 53.977 / 53.944 | -0.33% | +0.04% |
| check-last-key | 5,023.567 / 4,985.200 | 6.343 / 6.405 | 7.644 / 7.708 | 9.610 / 9.593 | -0.81% | -0.39% |
| schema-read | 7,557.900 / 7,558.333 | 4.102 / 4.102 | 5.356 / 5.356 | 6.441 / 6.430 | -0.00% | -0.02% |
| write | 5,224.300 / 5,501.567 | 5.513 / 5.196 | 9.662 / 9.389 | 11.461 / 11.066 | +5.02% | -3.45% |

### Sequential

[Raw results](mp13-shared-legacy-sequential.json). Schema read passed. Other sequential throughput flags were check-cached.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 10,151.067 / 9,375.067 | 3.021 / 3.321 | 4.398 / 4.585 | 5.986 / 6.030 | -7.64% | +0.74% |
| check-nested | 4,331.633 / 4,301.033 | 7.352 / 7.407 | 8.604 / 8.584 | 10.384 / 10.492 | -0.71% | +1.04% |
| check-cached | 16,741.900 / 14,034.333 | 1.619 / 2.297 | 3.168 / 3.605 | 4.242 / 4.878 | -16.17% (flag) | +14.99% |
| lookup | 2,057.167 / 2,062.967 | 15.014 / 14.970 | 23.269 / 23.171 | 28.008 / 27.607 | +0.28% | -1.43% |
| check-last-key | 9,935.167 / 9,197.967 | 3.085 / 3.384 | 4.494 / 4.441 | 6.200 / 5.872 | -7.42% | -5.29% |
| schema-read | 22,120.933 / 31,074.333 | 1.156 / 0.853 | 2.559 / 2.098 | 3.821 / 3.407 | +40.47% | -10.83% |
| write | 8,080.833 / 8,876.633 | 3.293 / 3.031 | 8.625 / 7.716 | 12.561 / 11.065 | +9.85% | -11.91% |

## 9873777, telemetry off, current indexes

### Single store

[Raw results](mp13-shared-before-off-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 3,293.567 / 3,295.967 | 9.467 / 9.488 | 12.606 / 12.669 | 14.310 / 14.395 | -0.83% | +0.59% |
| check-nested | 1,448.100 / 1,448.733 | 20.723 / 20.653 | 32.624 / 32.306 | 37.971 / 37.494 | -0.13% | -0.49% |
| check-cached | 4,585.433 / 4,504.233 | 6.682 / 6.755 | 10.302 / 10.356 | 13.873 / 13.862 | -1.77% | -0.08% |
| lookup | 581.867 / 576.400 | 53.471 / 54.086 | 66.747 / 66.215 | 72.972 / 73.433 | -0.45% | +0.63% |
| check-last-key | 3,449.867 / 3,436.233 | 8.883 / 8.946 | 13.120 / 13.158 | 15.722 / 15.880 | -0.36% | +0.87% |
| schema-read | 5,197.467 / 5,195.867 | 5.957 / 5.960 | 9.606 / 9.594 | 12.071 / 12.063 | -0.00% | -0.07% |
| write | 4,273.100 / 4,397.367 | 6.539 / 6.233 | 11.857 / 11.739 | 13.592 / 13.745 | +3.35% | -0.35% |

### Two tenants

[Raw results](mp13-shared-before-off-tenants.json). Paired verdict REGRESSION.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,547.233 / 4,519.333 | 6.973 / 7.032 | 8.737 / 8.838 | 10.484 / 10.584 | -0.45% | +0.95% |
| check-nested | 1,976.367 / 1,957.067 | 15.623 / 15.800 | 19.232 / 19.437 | 25.559 / 25.791 | -0.89% | +1.70% |
| check-cached | 5,406.267 / 5,239.967 | 5.843 / 6.001 | 7.895 / 7.886 | 10.366 / 10.471 | -3.04% (flag) | -2.90% |
| lookup | 705.100 / 705.133 | 44.821 / 44.782 | 52.361 / 52.401 | 62.175 / 62.722 | -0.11% | +1.66% |
| check-last-key | 4,279.933 / 4,272.433 | 7.333 / 7.399 | 9.129 / 9.300 | 11.089 / 11.383 | -0.18% | -0.43% |
| schema-read | 6,642.433 / 6,641.833 | 4.660 / 4.661 | 6.369 / 6.368 | 7.838 / 7.837 | -0.01% | -0.03% |
| write | 4,868.000 / 5,054.100 | 6.084 / 5.828 | 10.287 / 10.189 | 11.979 / 11.949 | +3.82% | +0.27% |

### Sequential

[Raw results](mp13-shared-before-off-sequential.json). Schema read passed. Other sequential throughput flags were lookup, write.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 9,835.733 / 8,488.100 | 3.132 / 3.624 | 4.536 / 5.216 | 6.099 / 6.981 | -13.70% | +14.46% |
| check-nested | 4,142.600 / 3,958.767 | 7.677 / 7.998 | 9.052 / 9.602 | 10.979 / 11.702 | -4.44% | +6.59% |
| check-cached | 15,523.100 / 12,365.100 | 1.713 / 2.484 | 3.485 / 4.205 | 4.604 / 5.843 | -20.34% | +26.91% |
| lookup | 1,802.500 / 933.333 | 16.440 / 27.370 | 29.266 / 78.214 | 40.839 / 109.330 | -48.22% (flag) | +167.71% (flag) |
| check-last-key | 9,338.167 / 7,804.100 | 3.298 / 3.967 | 4.889 / 5.630 | 6.255 / 8.386 | -16.43% | +34.07% |
| schema-read | 24,345.967 / 27,592.400 | 1.114 / 0.937 | 2.532 / 2.517 | 3.684 / 3.867 | +13.33% | +4.97% |
| write | 8,915.033 / 6,876.600 | 3.074 / 3.776 | 7.465 / 10.745 | 11.353 / 17.545 | -22.87% (flag) | +54.54% (flag) |

## 9873777, telemetry on, current indexes

### Single store

[Raw results](mp13-shared-before-on-paired.json). Paired verdict REGRESSION. The collector accepted and exported 11,749,827 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,494.000 / 4,667.067 | 6.311 / 6.397 | 14.945 / 10.758 | 19.990 / 15.304 | +3.85% | -23.83% |
| check-nested | 2,199.067 / 2,162.767 | 13.846 / 14.484 | 22.918 / 18.722 | 26.551 / 23.170 | -2.04% | -11.56% |
| check-cached | 5,269.867 / 5,676.033 | 5.368 / 5.274 | 13.450 / 9.552 | 18.187 / 12.239 | +7.46% | -29.32% |
| lookup | 693.433 / 674.200 | 45.722 / 47.210 | 54.490 / 55.112 | 59.719 / 59.984 | -3.86% (flag) | +1.39% |
| check-last-key | 4,366.967 / 4,543.500 | 6.656 / 6.727 | 14.732 / 10.747 | 18.231 / 13.015 | +3.49% | -26.95% |
| schema-read | 7,783.567 / 9,112.567 | 3.304 / 3.112 | 11.357 / 6.936 | 16.278 / 8.741 | +17.07% | -45.04% |
| write | 3,950.633 / 4,315.467 | 7.397 / 7.173 | 15.918 / 10.614 | 20.271 / 13.390 | +9.17% | -34.92% |

### Two tenants

[Raw results](mp13-shared-before-on-tenants.json). Paired verdict REGRESSION. The collector accepted and exported 10,817,163 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,144.567 / 4,269.867 | 6.969 / 7.058 | 15.920 / 12.079 | 20.389 / 15.563 | +3.02% | -24.68% |
| check-nested | 1,975.567 / 1,929.200 | 14.920 / 15.653 | 24.922 / 21.909 | 30.591 / 27.936 | -2.35% | -11.51% |
| check-cached | 4,223.733 / 4,467.167 | 6.311 / 6.259 | 16.235 / 12.912 | 23.335 / 17.616 | +5.69% | -24.80% |
| lookup | 698.100 / 674.967 | 45.367 / 46.994 | 54.140 / 55.508 | 58.984 / 60.266 | -3.31% (flag) | +1.20% |
| check-last-key | 3,973.733 / 4,097.833 | 7.221 / 7.347 | 15.778 / 11.832 | 20.826 / 14.876 | +3.07% | -26.49% |
| schema-read | 7,697.500 / 8,879.367 | 3.307 / 3.136 | 11.501 / 7.113 | 16.111 / 9.558 | +14.85% | -40.78% |
| write | 3,710.067 / 4,013.767 | 7.645 / 7.465 | 16.812 / 12.069 | 21.608 / 16.013 | +8.19% | -25.89% |

### Sequential

[Raw results](mp13-shared-before-on-sequential.json). Schema read passed. The collector accepted and exported 16,596,715 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,741.200 / 6,844.467 | 4.945 / 4.040 | 16.407 / 9.448 | 29.008 / 14.134 | +44.36% | -51.28% |
| check-nested | 2,643.633 / 3,124.167 | 9.545 / 8.814 | 23.268 / 17.429 | 35.038 / 24.011 | +18.18% | -31.47% |
| check-cached | 5,655.900 / 7,006.467 | 3.863 / 3.292 | 12.860 / 9.043 | 24.059 / 14.303 | +23.88% | -40.55% |
| lookup | 1,099.600 / 1,027.967 | 23.692 / 27.288 | 65.111 / 60.000 | 101.305 / 87.089 | -6.51% | -14.03% |
| check-last-key | 5,191.067 / 6,613.033 | 4.937 / 4.051 | 12.730 / 10.786 | 23.011 / 15.641 | +27.39% | -32.03% |
| schema-read | 6,176.700 / 9,547.000 | 3.178 / 2.689 | 12.812 / 7.700 | 24.763 / 13.932 | +54.56% | -43.74% |
| write | 3,687.267 / 5,676.267 | 6.404 / 4.463 | 21.906 / 12.839 | 37.029 / 19.440 | +53.94% | -47.50% |
