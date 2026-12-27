# PostgreSQL authorization reads with and without telemetry

Candidate `334727e` passed all six paired comparisons and three sequential
schema reads. All requests succeeded. The table shows throughput changes
from `d61aac2`, the server immediately before [Plan 84](../../../docs/plans/84-speed-up-postgresql-authorization-reads-with-and-without-telemetry.md).
Both sides used current indexes. Each entry is the median of three within-round
ratios minus one.

| Workload | Off, single store | Off, two tenants | On, single store | On, two tenants |
| --- | ---: | ---: | ---: | ---: |
| Direct check | +3.32% | +2.53% | +2.80% | +2.24% |
| Nested check | +6.05% | +5.94% | +5.15% | +4.89% |
| Cached check | +0.07% | +0.05% | +0.17% | −0.89% |
| Lookup | +21.15% | +19.71% | +18.81% | +20.86% |
| Last-key check | +3.06% | +3.27% | +2.78% | +1.86% |
| Write | +0.10% | −0.12% | +0.11% | −0.93% |

Lookup was faster in all 12 paired rounds. With telemetry on, the single-store
gains ranged from 5.30% to 20.21%. Lookup p99 fell by 17.94% and 16.87%
with telemetry off and by 9.91% and 15.13% with telemetry on, in table order.
Cached checks and writes changed by less than 1% in either direction.

## What changed

A check or lookup for a user usually also searches for the same type's
wildcard. PostgreSQL can match both IDs directly without expanding three
arrays. A single group membership also uses scalar parameters. Other sets
continue to use the general query. Both paths match full IDs as well as
indexed hashes. Each operation still performs one read at the caller's
snapshot. The server's cache, sampling and recording behavior is unchanged.

Object reads and probes reuse the requested object and relation. A reverse
read for one group reuses its full subject. A batch of groups with one type
and relation only needs their IDs on the wire. Mixed subjects retain all
three fields. The PostgreSQL integration tests compare complete rows,
including caveats and revisions, across queries and page boundaries. They
also exercise duplicates, soft deletions, conflicting IDs and both probe
index plans.

The [manifest](reads84-performance.json) includes four short paired comparisons
against the same control. With the initial changes in `ef387b2`, lookup gained
1.39% with telemetry off and 2.46% with it on. After optimizing group reads
in `334727e`, those gains were 21.59% and 22.24%. Each short run used three
rounds with two seconds of warm-up and six seconds of measurement per workload.

## Full comparisons and limitations

The control and candidate were built with GHC 9.12.4 at `-O1`, using
`--offline --constraint=network==3.2.17.0` for the same cached dependencies.
The benchmark executable was identical in both builds. The manifest records
the exact commands, revisions, binary digests, collector configuration and
counters. The collector exported every accepted span and refused none.

All full runs used 32 threads, a discarded round and three measured rounds,
with five seconds of warm-up and 30 seconds of measurement per workload.
Paired servers ran with four capabilities each. Sequential runs used the
default capabilities. Only the `09a7d6b` comparison restored the old fixture
indexes. The tables show reference / candidate medians and the driver's deltas.

[ADR 11](../../../docs/adr/0011-request-path-changes-are-judged-by-an-a-b-against-a-preserved-baseline-binary.md)
uses the sequential result for schema read and paired results for the other
six workloads. No governing p99 row flagged. The uncapped sequential run
against `09a7d6b` flagged cached-check throughput and p99 for direct and
cached checks. The paired runs passed those workloads. Sequential timings
were variable. Against `d61aac2`, telemetry-off schema read had 103% measured
noise and telemetry-on lookup p99 had 316% noise. Those sequential deltas
are unreliable estimates of the effect of these changes.

## 09a7d6b, telemetry off, legacy indexes restored

### Single store

[Raw results](reads84-legacy-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,794.667 / 4,957.533 | 6.624 / 6.394 | 7.915 / 7.657 | 9.345 / 9.374 | +3.89% | +0.06% |
| check-nested | 2,239.267 / 2,411.533 | 14.195 / 13.177 | 15.904 / 14.813 | 17.592 / 16.202 | +6.06% | -7.26% |
| check-cached | 6,259.367 / 6,172.700 | 5.147 / 5.172 | 6.728 / 6.729 | 8.558 / 8.602 | -1.89% | +0.51% |
| lookup | 753.300 / 1,040.733 | 42.247 / 30.595 | 48.960 / 35.149 | 52.177 / 37.564 | +37.43% | -29.00% |
| check-last-key | 4,595.900 / 4,736.867 | 6.906 / 6.688 | 8.228 / 7.983 | 9.913 / 9.755 | +3.07% | -0.74% |
| schema-read | 6,894.433 / 6,894.000 | 4.525 / 4.525 | 5.594 / 5.604 | 7.266 / 7.269 | -0.01% | +0.04% |
| write | 4,715.767 / 5,141.567 | 6.579 / 6.072 | 8.875 / 8.102 | 11.337 / 9.967 | +7.42% | -10.23% |

### Two tenants

[Raw results](reads84-legacy-tenants.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,607.733 / 4,760.433 | 6.857 / 6.628 | 8.296 / 8.048 | 9.888 / 9.846 | +3.32% | -0.22% |
| check-nested | 2,147.633 / 2,292.800 | 14.723 / 13.768 | 16.694 / 15.680 | 18.544 / 17.566 | +5.79% | -5.27% |
| check-cached | 5,936.133 / 5,836.433 | 5.411 / 5.458 | 7.037 / 7.075 | 8.866 / 8.808 | -1.68% | -0.65% |
| lookup | 749.467 / 1,018.667 | 42.498 / 31.270 | 49.263 / 35.777 | 52.631 / 37.797 | +36.12% | -27.42% |
| check-last-key | 4,504.133 / 4,651.367 | 7.028 / 6.791 | 8.500 / 8.236 | 10.248 / 10.032 | +3.58% | -2.11% |
| schema-read | 6,687.367 / 6,686.900 | 4.619 / 4.619 | 6.620 / 6.628 | 7.723 / 7.721 | -0.00% | +0.00% |
| write | 4,630.100 / 5,017.200 | 6.625 / 6.162 | 9.494 / 8.715 | 12.180 / 10.773 | +6.50% | -11.55% |

### Sequential

[Raw results](reads84-legacy-sequential.json). Schema read passed. Other sequential throughput flags were check-cached.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 7,848.900 / 5,910.267 | 3.625 / 4.593 | 6.097 / 9.470 | 12.154 / 24.763 | -24.70% | +103.74% (flag) |
| check-nested | 3,384.300 / 3,512.267 | 9.070 / 8.377 | 12.197 / 11.436 | 17.378 / 28.598 | +3.78% | +64.56% |
| check-cached | 13,136.767 / 9,340.633 | 2.135 / 2.792 | 4.026 / 6.402 | 5.753 / 15.866 | -28.90% (flag) | +175.79% (flag) |
| lookup | 629.867 / 1,066.867 | 45.414 / 22.775 | 103.865 / 72.914 | 143.130 / 105.609 | +69.38% | -26.21% |
| check-last-key | 8,066.667 / 7,589.133 | 3.633 / 3.720 | 5.931 / 5.966 | 14.632 / 15.353 | -5.92% | +4.93% |
| schema-read | 13,852.233 / 20,089.867 | 2.361 / 1.085 | 3.327 / 3.134 | 5.122 / 4.553 | +45.03% | -11.11% |
| write | 3,673.167 / 4,105.933 | 5.182 / 5.093 | 27.031 / 22.156 | 49.645 / 38.179 | +11.78% | -23.10% |

## d61aac2, telemetry off, current indexes

### Single store

[Raw results](reads84-before-off-paired.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 5,124.033 / 5,296.433 | 6.220 / 6.006 | 7.538 / 7.252 | 9.258 / 9.215 | +3.32% | -0.46% |
| check-nested | 2,418.400 / 2,560.667 | 13.141 / 12.413 | 14.685 / 13.831 | 16.252 / 15.190 | +6.05% | -6.43% |
| check-cached | 5,446.767 / 5,418.600 | 5.765 / 5.766 | 7.407 / 7.366 | 8.264 / 8.252 | +0.07% | -0.15% |
| lookup | 859.233 / 1,046.100 | 37.083 / 30.452 | 42.644 / 34.899 | 45.117 / 37.024 | +21.15% | -17.94% |
| check-last-key | 5,042.467 / 5,230.500 | 6.305 / 6.076 | 7.534 / 7.225 | 9.183 / 9.133 | +3.06% | -0.50% |
| schema-read | 7,536.800 / 7,536.467 | 4.116 / 4.115 | 5.173 / 5.187 | 6.572 / 6.573 | +0.00% | +0.02% |
| write | 5,458.867 / 5,464.567 | 5.239 / 5.252 | 9.410 / 9.409 | 10.947 / 10.895 | +0.10% | +0.24% |

### Two tenants

[Raw results](reads84-before-off-tenants.json). Paired verdict PASS.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,177.200 / 4,283.000 | 7.376 / 7.171 | 9.749 / 9.624 | 12.173 / 11.926 | +2.53% | -2.03% |
| check-nested | 2,036.000 / 2,165.733 | 14.936 / 14.022 | 18.900 / 17.842 | 22.577 / 21.501 | +5.94% | -4.77% |
| check-cached | 4,901.833 / 4,907.567 | 6.307 / 6.333 | 9.232 / 9.212 | 11.031 / 11.023 | +0.05% | -0.07% |
| lookup | 820.267 / 984.600 | 38.615 / 32.193 | 45.795 / 38.017 | 50.111 / 41.225 | +19.71% | -16.87% |
| check-last-key | 4,376.067 / 4,523.967 | 7.164 / 6.928 | 9.334 / 9.085 | 11.067 / 10.924 | +3.27% | -2.23% |
| schema-read | 6,307.733 / 6,308.000 | 4.776 / 4.777 | 7.675 / 7.679 | 9.911 / 9.898 | -0.00% | -0.13% |
| write | 5,046.200 / 5,040.000 | 5.948 / 5.966 | 9.846 / 9.798 | 12.049 / 11.954 | -0.12% | +1.55% |

### Sequential

[Raw results](reads84-before-off-sequential.json). Schema read passed.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 6,268.800 / 6,841.933 | 4.560 / 3.993 | 8.041 / 8.408 | 19.859 / 18.628 | +9.14% | -6.20% |
| check-nested | 2,608.133 / 3,810.700 | 10.568 / 8.076 | 20.409 / 10.240 | 42.769 / 15.024 | +46.11% | -64.87% |
| check-cached | 12,156.800 / 11,141.167 | 2.493 / 2.666 | 4.305 / 5.039 | 6.762 / 7.623 | -8.35% | +12.73% |
| lookup | 858.533 / 1,156.867 | 27.481 / 21.012 | 93.756 / 63.479 | 139.995 / 92.850 | +34.75% | -33.68% |
| check-last-key | 5,106.967 / 7,231.233 | 5.726 / 4.070 | 9.911 / 6.649 | 15.635 / 12.197 | +41.60% | -21.99% |
| schema-read | 12,592.267 / 23,218.733 | 1.987 / 0.977 | 4.981 / 3.034 | 6.562 / 4.208 | +84.39% | -35.87% |
| write | 4,252.033 / 6,399.100 | 5.008 / 3.924 | 21.651 / 11.595 | 37.133 / 17.835 | +50.50% | -51.97% |

## d61aac2, telemetry on, current indexes

### Single store

[Raw results](reads84-before-on-paired.json). Paired verdict PASS. The collector accepted and exported 14,487,518 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,018.900 / 4,110.600 | 7.255 / 7.016 | 13.177 / 13.238 | 19.587 / 19.601 | +2.80% | +0.00% |
| check-nested | 1,896.767 / 1,994.533 | 15.736 / 14.932 | 28.913 / 27.671 | 41.384 / 40.578 | +5.15% | -1.95% |
| check-cached | 4,761.200 / 4,756.667 | 5.846 / 5.837 | 12.319 / 12.318 | 19.617 / 19.851 | +0.17% | +1.31% |
| lookup | 765.533 / 909.500 | 40.511 / 33.683 | 55.027 / 47.280 | 65.021 / 58.575 | +18.81% | -9.91% |
| check-last-key | 3,874.533 / 3,976.600 | 7.376 / 7.155 | 13.960 / 13.393 | 17.811 / 17.440 | +2.78% | -2.08% |
| schema-read | 7,474.533 / 7,441.700 | 3.572 / 3.562 | 8.720 / 8.831 | 13.061 / 13.132 | +0.01% | +0.54% |
| write | 3,616.367 / 3,620.433 | 7.704 / 7.707 | 14.396 / 14.174 | 23.380 / 23.632 | +0.11% | +2.17% |

### Two tenants

[Raw results](reads84-before-on-tenants.json). Paired verdict PASS. The collector accepted and exported 16,191,819 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,687.000 / 4,824.500 | 6.476 / 6.263 | 10.591 / 10.712 | 13.626 / 13.710 | +2.24% | -1.12% |
| check-nested | 2,147.233 / 2,252.133 | 14.523 / 13.777 | 18.801 / 18.620 | 22.382 / 22.992 | +4.89% | +1.55% |
| check-cached | 5,686.400 / 5,635.800 | 5.241 / 5.268 | 9.674 / 9.934 | 12.206 / 12.478 | -0.89% | +2.23% |
| lookup | 803.733 / 973.967 | 39.528 / 32.580 | 46.380 / 38.204 | 50.179 / 42.058 | +20.86% | -15.13% |
| check-last-key | 4,547.367 / 4,655.633 | 6.693 / 6.486 | 10.779 / 10.892 | 13.407 / 13.814 | +1.86% | +3.40% |
| schema-read | 8,840.000 / 8,761.400 | 3.169 / 3.174 | 7.197 / 7.515 | 8.964 / 9.473 | -1.12% | +4.15% |
| write | 4,324.100 / 4,281.100 | 7.102 / 7.147 | 10.790 / 11.045 | 13.274 / 13.816 | -0.93% | +2.85% |

### Sequential

[Raw results](reads84-before-on-sequential.json). Schema read passed. The collector accepted and exported 30,153,632 spans.

| Workload | Requests/s | p50 ms | p95 ms | p99 ms | Throughput | p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| check-direct | 9,057.767 / 9,333.767 | 3.350 / 2.929 | 5.891 / 5.825 | 8.042 / 8.174 | +3.05% | +1.64% |
| check-nested | 3,928.767 / 4,210.133 | 7.883 / 7.155 | 10.783 / 10.423 | 13.523 / 13.293 | +7.16% | -1.70% |
| check-cached | 10,838.767 / 10,576.000 | 2.513 / 2.552 | 5.253 / 5.431 | 7.463 / 7.691 | -2.42% | +3.06% |
| lookup | 2,138.867 / 2,565.867 | 14.392 / 11.650 | 22.638 / 21.703 | 27.247 / 31.094 | +19.96% | +14.12% |
| check-last-key | 8,980.133 / 9,243.733 | 3.426 / 2.978 | 5.965 / 5.846 | 8.078 / 7.989 | +2.94% | -1.10% |
| schema-read | 13,963.600 / 13,772.767 | 2.053 / 2.097 | 4.369 / 4.517 | 5.647 / 5.819 | -1.37% | +3.05% |
| write | 8,560.200 / 8,432.667 | 3.590 / 3.625 | 6.298 / 6.345 | 9.936 / 10.100 | -1.49% | +1.65% |
