#!/usr/bin/env bash
# Uncached (Svpbmt NC and IO) stores to the on-chip SRAM, on the whole SoC
# (workloads/fphammer/sramnc.c): each must change only its own bytes of the line.
#   ./run-sramnc-tb.sh         # SRAMNC-TB PASS or FAIL
set -u
cd "$(dirname "$0")"
make -s -C ../workloads/fphammer sramnc.bin || { echo "SRAMNC-TB FAIL (build)"; exit 1; }
OUT=$(BUILD=${BUILD:-0} FW=$(pwd)/../workloads/fphammer/sramnc.bin CYC=400000 timeout 1200 ./run-linux.sh 2>&1)
if grep -q 'sramnc: ok' <<<"$OUT"; then echo "SRAMNC-TB PASS"; exit 0; fi
grep -a 'sramnc\|TIMEOUT\|Fatal\|BUILD' <<<"$OUT" | head -20
echo "SRAMNC-TB FAIL"; exit 1
