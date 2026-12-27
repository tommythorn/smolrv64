#!/usr/bin/env bash
# cbo.clean, cbo.flush and cbo.inval on device registers, on the whole SoC
# (workloads/fphammer/cbodev.c): they must complete and leave the registers as they are.
#   ./run-cbodev-tb.sh         # CBODEV-TB PASS or FAIL
set -u
cd "$(dirname "$0")"
make -s -C ../workloads/fphammer cbodev.bin || { echo "CBODEV-TB FAIL (build)"; exit 1; }
OUT=$(BUILD=${BUILD:-0} FW=$(pwd)/../workloads/fphammer/cbodev.bin CYC=200000 timeout 1200 ./run-linux.sh 2>&1)
if grep -q 'cbodev: ok' <<<"$OUT"; then echo "CBODEV-TB PASS"; exit 0; fi
grep -a 'cbodev\|TIMEOUT\|Fatal\|BUILD' <<<"$OUT" | head -20
echo "CBODEV-TB FAIL"; exit 1
