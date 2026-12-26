# MasterPlan 13 legacy benchmark fixture

The preserved ADR 11 reference `09a7d6b` predates migration 0003. The load
driver applies current migrations to both fixture databases. This migration
replaced the raw-identifier B-tree access paths with hash-expression indexes
that the reference's predicates do not match. The final write workload adds
new tuples, so repeated misses can make the reference hold pooled connections
while scanning an increasingly large relation.

On a disposable PostgreSQL 18 database with 350,000 tuples, the following
representative write lookup used these access paths.

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT id FROM relation_tuple
WHERE object_type = 'space' AND object_id = 'w-new-object'
  AND relation = 'viewer' AND subject_type = 'user' AND subject_id = 'writer-1'
  AND coalesce(subject_relation, '') = '' AND deleted_xid IS NULL
LIMIT 1;
```

| Fixture | Plan | Shared buffers | Execution time |
| --- | --- | ---: | ---: |
| Before migration 0003 | Index Scan using `relation_tuple_object_hist_idx` | 3 | 0.034 ms |
| After migration 0003 | Parallel Seq Scan, 116,667 rows filtered per worker | 4,321 | 8.803 ms |
| Current schema with compatibility indexes | Index Scan using `bench_legacy_tuple_object_hist_idx` | 3 | 0.027 ms |

`--legacy-tuple-indexes` adds the raw-identifier indexes symmetrically before
seeding. The current hash exclusion constraint still enforces tuple identity.
The preserved `09a7d6b` binary has SHA-256
`f94601709d49d94b0ef50064e379b35dbb43a0108c61f7fc17c0537cf8f61862`.
The driver for the controls has SHA-256
`7dd2d9c47131f2f76a85310fc46179359e9efb5451c23c76e8294b185c706749`.

Three short paired rounds at 32 threads (1 second warm-up and 3 seconds
measured per workload) passed across all seven workloads when the reference
ran against itself. Limiting the candidate to `EN_POOL_SIZE=1` regressed all
six database workloads, including write throughput by 82.7%. Both controls
recorded zero request errors. [Self-comparison](mp13-legacy-index-control.json) ·
[One-connection comparison](mp13-legacy-index-pool-size-1.json)
