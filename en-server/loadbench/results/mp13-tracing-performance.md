# MasterPlan 13 tracing performance

The first combined OpenTelemetry-enabled comparison used reference `9873777`
and candidate `0fc784b`. SHA-256 digests identify the fixed binaries.

| Binary | SHA-256 |
| --- | --- |
| Reference | `e29c043b97b099ab3ec38dad4cbf3a79dd7b0426950db440cc33671b75780a1b` |
| Candidate | `3c332a7f3b9225193f68144fc7f0c41a26f9453b2d865d0b2b5235c3a39e5a82` |
| Load driver | `7dd2d9c47131f2f76a85310fc46179359e9efb5451c23c76e8294b185c706749` |

Both servers used four GHC capabilities, the current fixture indexes and the
same telemetry environment. The driver used 32 request threads per server.
Each of the three measured rounds
used five seconds of warm-up and 30 seconds of measurement per workload. One
full warm-up round was discarded. [Raw comparison](mp13-tracing-before-on-paired.json)

The local OpenTelemetry Collector 0.155.0 listened at `127.0.0.1:4318` using
OTLP HTTP. Its trace and metric pipelines each connected the `otlp` receiver
directly to the `debug` exporter at basic verbosity. Both servers used the service
name `en`, stable HTTP semantic conventions and the default SDK sampler.
A snapshot during the final round showed 5,817,197 spans accepted and exported
with zero refused spans. There were zero request errors across the measured rounds.

Each cell below lists the reference and candidate medians across three paired
rounds. The throughput change uses the median of the three round ratios. The
sequential schema-read check is still pending.

| Workload | Requests/s, reference / candidate | p50 ms | p95 ms | p99 ms | Throughput change |
| --- | ---: | ---: | ---: | ---: | ---: |
| check-direct | 2,266.57 / 2,120.8 | 13.047 / 13.876 | 24.157 / 26.304 | 32.548 / 31.736 | -6.4% (regression) |
| check-nested | 1,102.33 / 983.4 | 28.457 / 32.018 | 40.091 / 40.221 | 46.286 / 43.521 | -10.8% (regression) |
| check-cached | 3,115.27 / 3,034.33 | 9.382 / 9.512 | 19.037 / 20.746 | 23.889 / 26.782 | -2.6% |
| lookup | 463.233 / 408.667 | 68.484 / 77.856 | 81.973 / 92.091 | 90.191 / 98.811 | -11.8% (regression) |
| check-last-key | 2,650.37 / 2,468.97 | 11.204 / 11.705 | 21.368 / 22.275 | 26.749 / 26.166 | -6.8% (regression) |
| schema-read | 4,389.17 / 4,395.4 | 6.182 / 6.157 | 14.304 / 14.609 | 20.212 / 21.761 | -0.1% |
| write | 2,380.27 / 2,376.97 | 12.621 / 12.646 | 23.707 / 23.679 | 29.3 / 29.217 | -0.4% |

Short controls continued to show throughput regressions after reducing context
and attribute work. The metrics-only build stayed within
tolerance against the same reference with OpenTelemetry enabled.
[Metrics control](mp13-tracing-metrics-control.json) ·
[Parent context control](mp13-tracing-leaf-control.json) ·
[Completed span control](mp13-tracing-completed-control.json) ·
[Background publisher control](mp13-tracing-publisher-control.json)

## Isolated confirmation

The rerun compared `ccf81b7` (SHA-256
`235c3409f0b49819bb71f58a56e8257fff78b867a127dfbb5fe507baada25b4e`) with the same
`9873777` reference, load driver, environment and collector configuration. It ran
without competing benchmark processes. The collector accepted and exported
10,420,372 spans with zero refusals. The measured rounds recorded zero request
errors. [Raw isolated comparison](mp13-tracing-before-on-isolated-paired.json)

| Workload | Requests/s, reference / candidate | p50 ms | p95 ms | p99 ms | Throughput change |
| --- | ---: | ---: | ---: | ---: | ---: |
| check-direct | 4,823.57 / 4,405.97 | 5.954 / 6.29 | 13.429 / 14.016 | 17.981 / 17.969 | -8.7% (regression) |
| check-nested | 2,147.53 / 1,804.87 | 13.97 / 17.024 | 23.187 / 25.366 | 29.532 / 32.609 | -15.8% (regression) |
| check-cached | 5,500.4 / 5,272.97 | 5.196 / 5.343 | 12.908 / 14.153 | 16.412 / 18.46 | -3.5% (regression) |
| lookup | 696.867 / 601.533 | 44.716 / 51.988 | 58.821 / 67.153 | 67.242 / 76.155 | -13.7% (regression) |
| check-last-key | 4,369.93 / 3,990.5 | 6.526 / 6.948 | 14.562 / 15.205 | 19.654 / 19.471 | -8.7% (regression) |
| schema-read | 7,378.8 / 7,388.1 | 3.506 / 3.491 | 12.581 / 12.74 | 18.047 / 18.134 | +0.1% |
| write | 4,009.7 / 3,981.23 | 7.185 / 7.22 | 15.275 / 15.494 | 20.889 / 21.218 | -0.5% |

Five workloads missed the throughput tolerance. Cached-check and lookup p99
increased by 10.3% and 13.3% respectively. The runtime tracing change was reverted
under Plan 81's recovery rule. The functional implementation and tests remain
at `ccf81b7`.

The [CPU profile](mp13-tracing-profile.md) uses paired controls to estimate the
cost of recording, batching, Protobuf conversion and HTTP export separately.
