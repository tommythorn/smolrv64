#!/usr/bin/env bash
# Unit TB for the trace store (ts_store): a random trace graph, its oracle, misses and fills,
# stale next-row predictions and random redirects. Seconds.
#   ./run-ts-tb.sh        # TS-TB PASS or FAIL
set -euo pipefail
cd "$(dirname "$0")"
# RB=5: 32 rows for 120 traces, every way evicted all the time; RB=14: the shipping geometry
for rb in 5 14; do
   verilator --binary --timing -sv -Wall \
      -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
      -Wno-TIMESCALEMOD -Wno-PROCASSINIT -Wno-BLKSEQ -Wno-INITIALDLY -Wno-SIDEEFFECT -GRB=$rb \
      --top-module tb --Mdir obj_dir_ts$rb -o tb_ts ts_store.v tb_ts_store.v > /tmp/tstb_build$rb.log 2>&1 \
      || { echo "BUILD FAILED (RB=$rb)"; grep -E '%(Error|Warning)' /tmp/tstb_build$rb.log | head; exit 1; }
   echo "RB=$rb: $(./obj_dir_ts$rb/tb_ts 2>&1 | grep -E 'TS-TB|Fatal|ts_store:')"
done
