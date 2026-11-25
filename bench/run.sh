#!/usr/bin/env bash
# Step 6, concurrency: throughput and latency of BM25, vector and hybrid search at 1, 8 and 32
# concurrent clients, with pgbench. Run from the repository root on a client inside the cluster's
# VPC, after sql/01-06. Connection comes from the standard PG* environment variables.
#
# usage: bench/run.sh [seconds per run, default 60]
# output: bench/results/summary.csv and one pgbench log per run
set -euo pipefail

DURATION="${1:-60}"
CLIENTS=(1 8 32)
OUT=bench/results
mkdir -p "$OUT"

psql -X -v ON_ERROR_STOP=1 -q -f bench/setup.sql
echo "method,clients,tps,latency_avg_ms,latency_stddev_ms" > "$OUT/summary.csv"
failed=0

for method in bm25 vector hybrid; do
  for clients in "${CLIENTS[@]}"; do
    threads=$(( clients < 8 ? clients : 8 ))
    log="$OUT/$method-c$clients.log"
    # hybrid_search() sets hnsw.ef_search itself; the plain vector query needs it per session.
    options=""
    if [ "$method" = vector ]; then
      options="-c hnsw.ef_search=100"
    fi
    if ! PGOPTIONS="$options" pgbench -n -M prepared -c "$clients" -j "$threads" \
        -T "$DURATION" -P 10 -f "bench/$method.pgbench" > "$log" 2>&1; then
      echo "$method,$clients,FAILED,," | tee -a "$OUT/summary.csv"
      failed=$((failed + 1))
      continue
    fi
    tps=$(awk '/^tps = /{print $3}' "$log")
    avg=$(awk '/^latency average = /{print $4}' "$log")
    sd=$(awk '/^latency stddev = /{print $4}' "$log")
    echo "$method,$clients,$tps,$avg,$sd" | tee -a "$OUT/summary.csv"
  done
done
if [ "$failed" -gt 0 ]; then
  echo "$failed pgbench run(s) failed; see the logs in $OUT" >&2
  exit 1
fi
