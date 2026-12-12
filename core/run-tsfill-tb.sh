#!/usr/bin/env bash
# Unit TB for the trace store's fill side (ts_fill): a random program across a page boundary,
# rows checked against an oracle. Seconds.
#   ./run-tsfill-tb.sh        # TS-FILL-TB PASS or FAIL
set -euo pipefail
cd "$(dirname "$0")"
verilator --binary --timing -sv -Wno-fatal -I. -I../src \
   -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PINCONNECTEMPTY \
   -Wno-TIMESCALEMOD -Wno-PROCASSINIT -Wno-BLKSEQ -Wno-INITIALDLY -Wno-UNUSEDPARAM -Wno-GENUNNAMED -Wno-SIDEEFFECT \
   --top-module tb --Mdir obj_dir_tsfill -o tb_tsfill tb_ts_fill.v ts_fill.v smolrv64_dslot.v \
   $(ls ../src/*.v | grep -v '/tb_') > /tmp/tsfilltb_build.log 2>&1 \
   || { echo "BUILD FAILED"; grep -E '%(Error|Warning)' /tmp/tsfilltb_build.log | head; exit 1; }
./obj_dir_tsfill/tb_tsfill 2>&1 | grep -E 'TS-FILL-TB|Fatal'
