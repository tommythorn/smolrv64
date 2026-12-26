#!/usr/bin/env bash
# A store, a write of satp to another address space, a load of the same virtual address, on the
# whole SoC (workloads/fphammer/satpfwd.c): the store queue must not forward across the write.
#   ./run-satpfwd-tb.sh        # SATPFWD-TB PASS or FAIL
set -u
cd "$(dirname "$0")"
make -s -C ../workloads/fphammer satpfwd.bin || { echo "SATPFWD-TB FAIL (build)"; exit 1; }
OUT=$(BUILD=${BUILD:-0} FW=$(pwd)/../workloads/fphammer/satpfwd.bin CYC=200000 timeout 1200 ./run-linux.sh 2>&1)
if grep -q 'satpfwd: ok' <<<"$OUT"; then echo "SATPFWD-TB PASS"; exit 0; fi
grep -a 'satpfwd\|TIMEOUT\|Fatal\|BUILD' <<<"$OUT" | head -20
echo "SATPFWD-TB FAIL"; exit 1
