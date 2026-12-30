#!/usr/bin/env bash
# A page table entry changes to another page with the other U bit, without sfence.vma, on the whole
# SoC (workloads/fphammer/remap.c): the I$ must not serve the old page to the mode that only the
# new entry allows.
#   ./run-remap-tb.sh        # REMAP-TB PASS or FAIL
set -u
cd "$(dirname "$0")"
make -s -C ../workloads/fphammer remap.bin || { echo "REMAP-TB FAIL (build)"; exit 1; }
OUT=$(BUILD=${BUILD:-0} FW=$(pwd)/../workloads/fphammer/remap.bin CYC=100000 timeout 1200 ./run-linux.sh 2>&1)
if grep -q 'remap: ok' <<<"$OUT"; then echo "REMAP-TB PASS"; exit 0; fi
grep -a 'remap\|TIMEOUT\|Fatal\|BUILD' <<<"$OUT" | head -5
echo "REMAP-TB FAIL"; exit 1
