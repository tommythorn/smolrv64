#!/usr/bin/env bash
# Run a Geekbench SimPoint image (mkimg.sh) under Simmerv at --insn-time 100, which makes the run
# deterministic: a checkpoint run retraces the basic-block-vector run instruction for instruction.
#
#   workloads/gbsp/run.sh gb6|gb7 <img.cpio> <dir> bbv            # <dir>/<gb>.bbv + <gb>.con, to the multi-core section
#   workloads/gbsp/run.sh gb6|gb7 <img.cpio> <dir> ckpt N[,N...]  # <dir>/N.ckpt/ (simmerv-cli --ckpt-at)
#
# The console (<dir>/<gb>.con) carries Simmerv's 100 M marks between Geekbench's "Running" lines;
# simpoints.sh turns them into <gb>-simpoints.txt's ranges. A bbv run is stopped once the console reaches
# "Multi-Core": the Preview builds take no --single-core.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gb=${1:?gb6|gb7}; img=${2:?img.cpio}; dir=${3:?dir}; mode=${4:?bbv|ckpt}
SIM=${SIM:-$HOME/simmerv/target/release/simmerv-cli}
FW=${FW:-$here/../ubuntu/fw_payload.bin}
case $gb in
   gb6) mem=2048; dtb=$here/gb6sp.dtb,0xfff00000 ;;
   gb7) mem=4096; dtb=$here/gb7sp.dtb,0x17ff00000 ;;
   *) echo "run.sh: gb6 or gb7" >&2; exit 2 ;;
esac
mkdir -p "$dir"
args=(-n -m "$mem" --insn-time 100 --rva23 --vlen 128 -d "$dtb" -i "$img" "$FW,0x80000000")
case $mode in
   bbv)
      con=$dir/$gb.con
      "$SIM" "${args[@]}" --mark-every 100M --bbv "50M:$dir/$gb.bbv" > "$con" 2>&1 < /dev/null & pid=$!
      until grep -q -a "Multi-Core" "$con" || ! kill -0 "$pid" 2>/dev/null; do sleep 20; done
      kill "$pid" 2>/dev/null || true; wait "$pid" || true
      grep -q -a "Multi-Core" "$con" || { echo "run.sh: the run ended before the multi-core section" >&2; exit 1; } ;;
   ckpt)
      "$SIM" "${args[@]}" --ckpt-at "${5:?N[,N...]}:$dir" > "$dir/$gb.ckpt.con" 2>&1 < /dev/null ;;
   *) echo "run.sh: bbv or ckpt" >&2; exit 2 ;;
esac
