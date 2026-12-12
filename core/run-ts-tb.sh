#!/usr/bin/env bash
# Unit TB for the trace store (ts_store): a random trace graph, its oracle, misses and fills,
# stale next-row predictions and random redirects. Seconds.
#   ./run-ts-tb.sh        # TS-TB PASS or FAIL
set -euo pipefail
cd "$(dirname "$0")"
verilator --binary --timing -sv -Wall \
   -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \
   -Wno-TIMESCALEMOD -Wno-PROCASSINIT -Wno-BLKSEQ -Wno-INITIALDLY -Wno-SIDEEFFECT \
   --top-module tb --Mdir obj_dir_ts -o tb_ts ts_store.v tb_ts_store.v > /tmp/tstb_build.log 2>&1 \
   || { echo "BUILD FAILED"; grep -E '%(Error|Warning)' /tmp/tstb_build.log | head; exit 1; }
./obj_dir_ts/tb_ts 2>&1 | grep -E 'TS-TB|Fatal|ts_store:'
