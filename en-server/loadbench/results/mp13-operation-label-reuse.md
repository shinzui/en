# Sharing operation labels between metrics and traces

The [capture follow-up](mp13-store-span-capture.md) left the strict candidate
untested on nested checks. Three paired trials per workload gave these median
changes in throughput. Each percentage compares the two servers in its own row.

| Candidate | Control | Nested check | Lookup |
| --- | --- | ---: | ---: |
| Strict completed records | `9873777` | −2.67% | −4.44% |
| Shared labels, request spans only | Separate labels, request spans only | +1.08% | +2.63% |
| Shared labels and strict records | `9873777` | −3.01% | −4.49% |
| Same design with log encoding outside the write lock | `9873777` | −2.32% | −2.97% |

The server originally wrapped the metrics environment a second time. Both
wrappers checked the active schema and classified each outcome. The shared
wrapper invokes a host callback with the labels and result it just recorded,
including on exceptions. The callback annotates the recording request span.
The isolated comparison used the same executable, request attributes, metrics
and exporter on both sides. Sharing labels helped in each pair, but the direct
comparison including store spans still missed the target.

The last build encodes the UTC timestamp and JSON fields directly, forcing the
line before taking the log write lock. It retains request and trace correlation
fields. Both medians cleared the short probe threshold. One lookup trial
was 3.79% below the reference. Only the full comparison can establish acceptance.

## Method

The diagnostic worktree started at `ccf81b7`. The runs used the current tuple
indexes, four GHC capabilities and 32 load threads per server, a three-second
warm-up and six measured seconds per workload. Each pair ran simultaneously
on separate databases and swapped sides on the second trial. The original
server at `9873777` used its normal telemetry path. The scratch servers used
the [compact exporter](mp13-compact-store-spans.md) with default sampling.
The collector accepted and exported all received spans with zero refusals.
The 48 observations had zero request errors and no logged store queue drops
or export failures. [Measurements, pair ratios and digests](mp13-operation-label-reuse.json)

The [full gate](mp13-shared-performance.md) uses a separate build from
`5279ef2` with the profiling controls removed and the normal load driver.
