#!/usr/bin/env bash
# Accesses below DRAM on the whole SoC (workloads/fphammer/mmio.c): where no device is, each one
# ends, a load with 0 and a write dropped. A hang is the failure mode, so the run is bounded.
#   ./run-mmio-tb.sh        # MMIO-TB PASS or FAIL
set -u
cd "$(dirname "$0")"
make -s -C ../workloads/fphammer mmio.bin || { echo "MMIO-TB FAIL (build)"; exit 1; }
OUT=$(BUILD=${BUILD:-0} FW=$(pwd)/../workloads/fphammer/mmio.bin CYC=100000 timeout 1200 ./run-linux.sh 2>&1)
if grep -q 'mmio: ok' <<<"$OUT"; then echo "MMIO-TB PASS"; exit 0; fi
grep -a 'mmio\|TIMEOUT\|Fatal\|BUILD' <<<"$OUT" | head -5
echo "MMIO-TB FAIL"; exit 1
