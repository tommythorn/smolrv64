#!/bin/bash
# Lockstep the core against Simmerv on Simmerv's vector differential tests, one image a test
# (tools/vtest-gen.py), and tally them: OK, DIVERGE (the first mismatch is in <out>/t<n>.log), or
# TIMEOUT. Run from the repository; the lockstep binary is core/run-cosim.sh's (built if stale).
#
#   tools/vtest.sh [out dir] [regex over the index]     e.g. tools/vtest.sh /tmp/vt 'vadd|vsub'
#   JOBS=n (default nproc/2), CYC=cycles a test (default 200000)
set -u
root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-/tmp/vtest}; pat=${2:-.}
jobs=${JOBS:-$(( $(nproc) / 2 ))}; cyc=${CYC:-200000}
CC=$(command -v riscv64-unknown-elf-gcc || command -v riscv64-elf-gcc || command -v riscv64-linux-gnu-gcc)
python3 "$root/tools/vtest-gen.py" "$out" > /dev/null || exit 1
BIN=$root/core/obj_dir_smolrv64_cosim/tb_smolrv64_cosim
build() {
   n=$1
   "$CC" -march=rv64gcv_zfh_zfa_zvfh_zvbb_zvkb_zba_zbb_zbs_zcb_zabha_zacas_zawrs_zimop_zcmop -mabi=lp64d -mcmodel=medany -nostdlib -nostartfiles -static \
         -no-pie -Wl,--build-id=none -T "$root/core/directed/vmv.ld" -o "$out/t$n.elf" "$out/t$n.S" 2> "$out/t$n.log" \
      || return 1
   "${CC%gcc}objcopy" -O binary "$out/t$n.elf" "$out/t$n.bin"
   od -An -v -tx1 "$out/t$n.bin" > "$out/t$n.hex"
}
# the lockstep binary, from this tree: run-cosim.sh rebuilds a stale one before it runs a test
build 0 || { echo "vtest: t0 does not assemble"; exit 1; }
(cd "$root/core" && TESTDIR="$out" ./run-cosim.sh t0 > "$out/build.log" 2>&1)
grep -q "t0 " "$out/build.log" || { echo "vtest: the lockstep binary did not build (see $out/build.log)"; exit 1; }
one() {
   n=$1
   build "$n" || { echo "$n BUILD"; return; }
   r=$(timeout 120 "$BIN" +hex="$out/t$n.hex" +tohost=80001000 +cycles=$cyc +reset_pc=80000000 > "$out/t$n.log" 2>&1; echo $?)
   if grep -q 'RISCV-TEST PASS' "$out/t$n.log"; then echo "$n OK"
   elif grep -q 'MISMATCH\|Fatal\|fatal' "$out/t$n.log"; then echo "$n DIVERGE"
   else echo "$n TIMEOUT($r)"; fi
}
export -f one build; export out cyc BIN CC root
grep -E "$pat" "$out/index.txt" | cut -d' ' -f1 | xargs -P "$jobs" -I{} bash -c 'one {}' | sort -n > "$out/results.txt"
join <(sort -k1,1 "$out/results.txt") <(sort -k1,1 "$out/index.txt") | sort -n > "$out/table.txt"
awk '{print $2}' "$out/results.txt" | sed 's/(.*//' | sort | uniq -c
