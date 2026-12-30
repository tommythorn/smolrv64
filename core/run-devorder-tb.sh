#!/usr/bin/env bash
# A store to a device register, a load of another register of the same device, on the whole SoC
# (workloads/fphammer/devorder.c): the load must not pass the store.
#   ./run-devorder-tb.sh        # DEVORDER-TB PASS or FAIL
set -u
cd "$(dirname "$0")"
make -s -C ../workloads/fphammer devorder.bin || { echo "DEVORDER-TB FAIL (build)"; exit 1; }
OUT=$(BUILD=${BUILD:-0} FW=$(pwd)/../workloads/fphammer/devorder.bin CYC=200000 timeout 1200 ./run-linux.sh 2>&1)
if grep -q 'devorder: ok' <<<"$OUT"; then echo "DEVORDER-TB PASS"; exit 0; fi
grep -a 'devorder\|TIMEOUT\|Fatal\|BUILD' <<<"$OUT" | head -20
echo "DEVORDER-TB FAIL"; exit 1
