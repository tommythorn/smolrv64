#!/usr/bin/env bash
# Run tracemodel over GB5's 77 SimPoints (workloads/gb5/simpoints.txt), J at a time, 20 M warm and
# 50 M measured each as tools/exp.sh does; then summarise.
#   tools/tracemodel/run-sp.sh <out dir> [ckpt dir=~/gb5ck/sp] [J=3]     (each run holds ~2.4 GB)
set -eu
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd)
out=${1:?usage: run-sp.sh <out dir> [ckpt dir] [J]}; ck=${2:-$HOME/gb5ck/sp}; j=${3:-3}
mkdir -p "$out"
awk -F'\t' '$1 == "point" {print $5}' "$root/workloads/gb5/simpoints.txt" |
   xargs -P "$j" -I{} sh -c '[ -s "$2/{}.tsv" ] || "$1" "$3/{}.ckpt" > "$2/{}.tsv.tmp" 2> "$2/{}.err" && mv "$2/{}.tsv.tmp" "$2/{}.tsv"' _ "$here/tracemodel" "$out" "$ck"
python3 "$here/summary.py" "$root/workloads/gb5/simpoints.txt" "$out"
