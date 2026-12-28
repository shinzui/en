# Fixed costs of authorization requests

[Plan 85](../../../docs/plans/85-reduce-the-fixed-cost-of-authorization-requests.md) candidate `03f1f28` passed all six paired runs and three sequential
schema-read checks. All 378 measured workload results had zero request
errors. No p99 comparison triggered a recheck.

**The 10% cached-check target was met with telemetry on and missed with it
off.** The table compares the candidate with `334727e` using current
indexes. Each change is the median of three within-round throughput ratios
minus one. Two tenants means the candidate served the measured tenant
alongside one idle tenant. The reference ran in single-store mode.

| Workload | Off, single store | Off, two tenants | On, single store | On, two tenants |
| --- | ---: | ---: | ---: | ---: |
| Direct check | +64.06% | +90.08% | +12.72% | +11.94% |
| Nested check | +25.20% | +25.20% | +21.92% | +21.27% |
| Cached check | +9.17% | +0.46% | +16.39% | +15.07% |
| Lookup | +0.47% | +1.76% | +1.23% | +1.39% |
| Last-key check | +61.96% | +83.87% | +12.72% | +12.39% |
| Write | +7.62% | +6.65% | +6.00% | +4.86% |

With telemetry off, cached throughput changed by +0.25%, +15.11% and
+9.17% in the single-store rounds and +0.46%, +0.39% and +21.44% with two
tenants. With telemetry on, every round gained between 14.32% and 16.48%.
Cached p99 fell in all four comparisons, by 2.96%, 1.23%, 6.13% and 1.77%
in table order.

## Which work changed

Even a cache hit needs grant metadata at the decision's snapshot. The
standalone server now groups waiting checks for the same tenant and exact
token. It closes the group before starting the generation lookup and
subsequent retention check. No check can reuse an earlier read. This saves
database work under contention but can make the next group wait behind
a slow read. Separate tokens take independent paths. See
[ADR 8](../../../docs/adr/0008-grant-generations-follow-committed-owner-writes.md).

The serving chain draws fresh entropy for each generated UUIDv4 from a
synchronized pool. Clients can still supply a valid request ID. Every request
keeps its own decision, logging, metrics and traces. No cache lifetime,
sampling setting, authorization rule or database schema changed.

## Profiling cached checks

Disposable builds isolated each change against the same build with the
switches off. Each side had four GHC capabilities and 32 clients. Three
paired trials used a three-second warm-up and six-second measurement.
CPU is the median of the differences in server process CPU time per request,
in microseconds. It excludes the database, collector and load driver.
The switches that omit required work exist only in the diagnostic build.

| Diagnostic change | Off, throughput | Off, CPU µs | On, throughput | On, CPU µs |
| --- | ---: | ---: | ---: | ---: |
| Omit all grant metadata | +0.33% | −177.88 | +21.18% | −135.04 |
| Omit generation query, keep validation | +14.98% | −128.21 | +8.48% | −66.62 |
| Set revision cache lifetime to 30 seconds | +0.52% | −96.06 | +8.77% | −72.10 |
| Omit request log | +0.01% | −48.53 | +4.45% | −30.56 |
| Omit request ID | +0.20% | −44.61 | +7.69% | −47.49 |

Two separate short comparisons used the preserved `334727e` reference.
Grouping alone gained 39.76% off and 7.91% on. Grouping with the entropy
pool gained 7.50% off and 16.38% on and saved 130.57 and 104.01 µs of
server CPU per request. These independent trials cannot isolate the
pool's contribution. Disabled throughput varied substantially.

The [manifest and diagnostic samples](fixed85-performance.json) include
an incomplete enabled profile interrupted during server startup. Only the
complete replacement series contributed to the table. The diagnostic
collector ran during both modes and saw one unattributed span during one
disabled trial. The full disabled runs used no benchmark collector.

## Why compare four-core servers separately?

The normal sequential run showed +76.21% cached throughput with telemetry off
and +5.87% with it on. It changes both the core budget and whether the two
servers run at once. To hold the core budget fixed, we repeated both
topologies against `334727e` with `--sequential --server-cores 4`. These
diagnostics used the full settings and binaries from the paired runs.

| Telemetry | Candidate | Reference req/s | Candidate req/s | Throughput | p99 |
| --- | --- | ---: | ---: | ---: | ---: |
| Off | [Single store](fixed85-solo4-before-off-single.json) | 9,858.6 | 19,656.2 | +99.38% | -28.56% |
| Off | [Two tenants](fixed85-solo4-before-off-tenants.json) | 10,454.7 | 20,237.3 | +93.57% | -28.30% |
| On | [Single store](fixed85-solo4-before-on-single.json) | 8,755.6 | 9,752.0 | +11.38% | -0.36% |
| On | [Two tenants](fixed85-solo4-before-on-tenants.json) | 8,573.5 | 9,958.5 | +16.15% | -5.55% |

The disabled gain was much larger when each server ran alone, even with
the same core budget. The paired design and sequential design also differ
in load scheduling and aggregation. These measurements do not establish
why the rates converge or change the paired target.

All four follow-ups completed with zero request errors and no throughput
or p99 flags. There was one p50 flag. With telemetry off and two tenants,
schema reads rose from 0.956 to 1.616 ms (+69.04%). Throughput fell 5.51%
within a 7.1% tolerance, and p99 rose 7.22% within 10%. This route does
not request grant metadata. The standard sequential schema-read comparison
used one store and showed no such flag.

## Full comparisons

The [ADR 11 gate](../../../docs/adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md)
used the fixed candidate and driver throughout. Only the separate disabled
comparison with `09a7d6b` restored legacy tuple indexes. The manifest records
commands, revisions, binary digests, collector configuration and counters.
The three enabled gate runs together recorded 75,194,487 accepted and
exported spans and zero refusals.

Each run discarded a warm-up round and measured three rounds with 32
clients, five seconds of warm-up and 30 seconds of measurement per workload.
Each pair of values below gives the reference and candidate medians.
Paired deltas use the median of round ratios, so they can differ from the
ratio of displayed medians. Sequential deltas use the ratio of medians.
Only sequential results govern schema reads. Paired results govern the
other six workloads.

## 09a7d6b, telemetry off, legacy indexes restored

### Single store

[Raw results](fixed85-legacy-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,573.600 / 8,828.533 | 6.679 / 2.931 | 10.365 / 6.875 | 12.080 / 8.078 | +93.03% | -33.13% |
| check-nested | 2,438.967 / 3,172.300 | 12.993 / 9.966 | 14.697 / 11.908 | 16.222 / 13.305 | +30.07% | -17.98% |
| check-cached | 5,585.033 / 5,609.933 | 5.593 / 5.591 | 7.156 / 7.094 | 7.948 / 7.837 | +0.26% | -1.19% |
| lookup | 753.667 / 1,089.467 | 42.293 / 29.252 | 48.996 / 33.717 | 52.124 / 35.923 | +44.56% | -31.29% |
| check-last-key | 4,315.333 / 6,431.233 | 6.788 / 5.933 | 11.201 / 7.528 | 12.722 / 8.677 | +49.03% | -31.80% |
| schema-read | 8,144.333 / 8,144.633 | 3.813 / 3.813 | 5.084 / 5.076 | 6.023 / 6.022 | +0.00% | -0.02% |
| write | 5,004.700 / 5,506.633 | 5.649 / 4.931 | 9.511 / 9.015 | 10.742 / 10.249 | +9.79% | -5.25% |

### Two tenants

[Raw results](fixed85-legacy-tenants.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,745.633 / 8,795.333 | 6.592 / 2.930 | 9.037 / 6.828 | 11.291 / 7.953 | +84.53% | -29.56% |
| check-nested | 2,442.167 / 3,215.267 | 12.989 / 9.855 | 14.618 / 11.799 | 16.238 / 13.260 | +32.07% | -18.47% |
| check-cached | 5,632.100 / 5,642.033 | 5.544 / 5.542 | 7.084 / 7.044 | 7.857 / 7.796 | +0.20% | -0.92% |
| lookup | 752.667 / 1,084.767 | 42.343 / 29.326 | 48.958 / 33.868 | 52.070 / 35.972 | +44.46% | -31.66% |
| check-last-key | 4,302.100 / 6,111.833 | 6.794 / 6.130 | 11.248 / 7.613 | 12.660 / 8.681 | +42.07% | -31.31% |
| schema-read | 8,071.533 / 8,071.333 | 3.845 / 3.845 | 5.138 / 5.137 | 6.056 / 6.056 | -0.00% | -0.02% |
| write | 5,367.567 / 6,011.800 | 5.328 / 4.682 | 9.307 / 8.793 | 10.774 / 10.101 | +12.00% | -6.64% |

### Sequential

[Raw results](fixed85-legacy-sequential.json). Schema read passed.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 10,226.367 / 19,924.267 | 2.980 / 1.352 | 4.645 / 2.735 | 6.352 / 3.860 | +94.83% | -39.23% |
| check-nested | 4,028.533 / 5,791.533 | 7.741 / 5.485 | 10.017 / 7.057 | 11.898 / 8.251 | +43.76% | -30.65% |
| check-cached | 16,402.767 / 25,115.233 | 1.661 / 1.121 | 3.209 / 2.227 | 4.361 / 3.684 | +53.12% | -15.52% |
| lookup | 1,356.667 / 2,948.833 | 19.998 / 10.546 | 48.649 / 16.101 | 78.805 / 19.244 | +117.36% | -75.58% |
| check-last-key | 8,450.167 / 19,591.867 | 3.443 / 1.362 | 6.308 / 2.882 | 11.228 / 3.933 | +131.85% | -64.97% |
| schema-read | 23,776.033 / 32,571.800 | 1.126 / 0.803 | 2.392 / 2.027 | 3.670 / 3.323 | +36.99% | -9.46% |
| write | 6,721.400 / 8,678.533 | 3.854 / 3.071 | 10.928 / 8.064 | 16.650 / 11.626 | +29.12% | -30.17% |

## 334727e, telemetry off, current indexes

### Single store

[Raw results](fixed85-before-off-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,379.433 / 7,466.467 | 6.995 / 3.309 | 10.478 / 7.285 | 12.941 / 8.686 | +64.06% | -29.16% |
| check-nested | 2,313.200 / 2,916.567 | 13.617 / 10.825 | 16.389 / 13.620 | 20.013 / 16.940 | +25.20% | -16.05% |
| check-cached | 5,438.033 / 5,718.667 | 5.862 / 5.752 | 7.670 / 7.197 | 8.773 / 8.513 | +9.17% | -2.96% |
| lookup | 1,027.700 / 1,032.500 | 31.007 / 30.854 | 35.417 / 35.542 | 37.684 / 38.019 | +0.47% | -1.31% |
| check-last-key | 4,455.033 / 7,067.600 | 7.014 / 3.591 | 10.121 / 7.513 | 12.677 / 8.657 | +61.96% | -32.02% |
| schema-read | 7,564.233 / 7,564.233 | 4.086 / 4.087 | 5.531 / 5.525 | 6.967 / 6.966 | +0.00% | +0.06% |
| write | 5,370.400 / 5,746.167 | 5.579 / 5.158 | 9.389 / 9.150 | 11.477 / 11.052 | +7.62% | -3.70% |

### Two tenants

[Raw results](fixed85-before-off-tenants.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 3,662.700 / 6,619.000 | 8.506 / 3.937 | 12.429 / 9.435 | 14.925 / 11.174 | +90.08% | -25.27% |
| check-nested | 1,945.800 / 2,440.867 | 16.204 / 12.954 | 21.572 / 17.852 | 24.224 / 20.178 | +25.20% | -16.70% |
| check-cached | 4,355.900 / 4,413.033 | 7.060 / 7.035 | 10.107 / 10.015 | 12.066 / 11.917 | +0.46% | -1.23% |
| lookup | 841.633 / 848.633 | 37.511 / 37.257 | 45.517 / 44.985 | 49.991 / 48.739 | +1.76% | -1.47% |
| check-last-key | 3,603.167 / 6,624.967 | 8.625 / 4.333 | 12.763 / 9.183 | 15.036 / 11.117 | +83.87% | -28.57% |
| schema-read | 5,602.200 / 5,602.200 | 5.430 / 5.432 | 8.314 / 8.321 | 10.110 / 10.102 | +0.01% | -0.10% |
| write | 4,702.200 / 5,023.100 | 6.448 / 5.986 | 10.889 / 10.574 | 14.987 / 14.457 | +6.65% | -3.54% |

### Sequential

[Raw results](fixed85-before-off-sequential.json). Schema read passed.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 9,963.333 / 19,860.233 | 3.018 / 1.347 | 4.418 / 2.790 | 5.945 / 3.950 | +99.33% | -33.56% |
| check-nested | 4,874.600 / 5,754.833 | 6.398 / 5.495 | 7.572 / 7.141 | 9.177 / 8.553 | +18.06% | -6.80% |
| check-cached | 14,453.300 / 25,467.967 | 2.221 / 1.117 | 3.462 / 2.166 | 4.793 / 3.553 | +76.21% | -25.87% |
| lookup | 3,006.033 / 3,040.367 | 10.320 / 10.220 | 15.815 / 15.659 | 19.037 / 18.676 | +1.14% | -1.90% |
| check-last-key | 9,740.733 / 19,696.300 | 3.070 / 1.353 | 4.406 / 2.817 | 6.223 / 3.913 | +102.21% | -37.12% |
| schema-read | 30,731.833 / 33,062.800 | 0.831 / 0.780 | 2.146 / 2.047 | 3.291 / 3.228 | +7.58% | -1.91% |
| write | 9,182.033 / 9,172.167 | 2.922 / 2.908 | 7.493 / 7.632 | 10.691 / 10.988 | -0.11% | +2.78% |

## 334727e, telemetry on, current indexes

### Single store

[Raw results](fixed85-before-on-paired.json). Paired verdict PASS. The collector accepted and exported 18,887,376 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 5,183.267 / 5,841.267 | 5.831 / 5.141 | 9.699 / 9.026 | 12.389 / 11.634 | +12.72% | -6.09% |
| check-nested | 2,353.333 / 2,869.100 | 13.209 / 10.693 | 17.539 / 15.337 | 21.395 / 19.464 | +21.92% | -7.44% |
| check-cached | 6,274.400 / 7,308.433 | 4.738 / 3.999 | 8.912 / 8.231 | 11.263 / 10.539 | +16.39% | -6.13% |
| lookup | 993.867 / 1,001.733 | 31.953 / 31.727 | 37.343 / 36.953 | 40.278 / 39.692 | +1.23% | -1.23% |
| check-last-key | 5,133.200 / 5,820.200 | 5.888 / 5.171 | 9.900 / 9.055 | 12.494 / 11.704 | +12.72% | -8.07% |
| schema-read | 8,563.433 / 9,043.233 | 3.067 / 2.755 | 6.669 / 6.543 | 8.637 / 8.289 | +5.62% | -3.14% |
| write | 4,554.067 / 4,821.933 | 6.760 / 6.357 | 10.136 / 9.785 | 12.701 / 12.369 | +6.00% | -2.61% |

### Two tenants

[Raw results](fixed85-before-on-tenants.json). Paired verdict PASS. The collector accepted and exported 19,317,075 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 5,131.333 / 5,732.700 | 5.878 / 5.203 | 9.975 / 9.501 | 12.750 / 12.242 | +11.94% | -3.80% |
| check-nested | 2,367.000 / 2,873.633 | 13.123 / 10.663 | 17.287 / 15.541 | 21.470 / 19.610 | +21.27% | -8.52% |
| check-cached | 6,053.800 / 6,989.267 | 4.903 / 4.145 | 9.333 / 8.850 | 11.885 / 11.675 | +15.07% | -1.77% |
| lookup | 992.700 / 1,006.467 | 31.999 / 31.563 | 37.462 / 36.708 | 40.148 / 39.854 | +1.39% | -0.73% |
| check-last-key | 4,999.567 / 5,615.800 | 6.061 / 5.335 | 10.152 / 9.554 | 12.739 / 12.130 | +12.39% | -4.96% |
| schema-read | 9,782.467 / 10,369.667 | 2.878 / 2.639 | 6.516 / 6.576 | 8.310 / 8.254 | +5.69% | -0.02% |
| write | 4,486.567 / 4,704.433 | 6.848 / 6.476 | 10.372 / 10.249 | 12.754 / 12.726 | +4.86% | -0.22% |

### Sequential

[Raw results](fixed85-before-on-sequential.json). Schema read passed. The collector accepted and exported 36,990,036 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 9,612.567 / 10,261.300 | 2.912 / 2.676 | 5.644 / 5.250 | 7.658 / 7.312 | +6.75% | -4.52% |
| check-nested | 4,538.767 / 5,240.800 | 6.678 / 5.838 | 9.466 / 8.823 | 11.625 / 11.191 | +15.47% | -3.73% |
| check-cached | 11,512.200 / 12,187.400 | 2.340 / 2.342 | 4.943 / 4.802 | 6.949 / 6.926 | +5.87% | -0.33% |
| lookup | 2,784.033 / 2,802.967 | 11.045 / 10.971 | 17.375 / 17.378 | 21.123 / 21.345 | +0.68% | +1.05% |
| check-last-key | 9,435.667 / 10,329.267 | 3.001 / 2.662 | 5.788 / 5.359 | 7.983 / 7.294 | +9.47% | -8.63% |
| schema-read | 16,104.800 / 16,306.633 | 1.835 / 1.767 | 4.051 / 3.881 | 5.408 / 5.117 | +1.25% | -5.38% |
| write | 8,741.100 / 8,963.167 | 3.518 / 3.455 | 6.128 / 5.963 | 9.892 / 9.652 | +2.54% | -2.43% |
