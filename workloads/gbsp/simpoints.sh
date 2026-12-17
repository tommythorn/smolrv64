#!/bin/bash
# Geekbench 6 or 7's single-core section as SimPoints, from a run.sh bbv run's console and vectors:
#   workloads/gbsp/simpoints.sh gb6|gb7 <dir> > workloads/gbsp/<gb>-simpoints.txt
# A subtest's range runs from the last [instret N] mark before its "Running <subtest>" line to the
# last mark before the next subtest's (the last one's to the last before "Multi-Core"); each range
# gets tools/simpoint.py --kmax 4 and its points. The file has GB5's format (workloads/gb5/simpoints.txt).
set -euo pipefail
gb=${1:?usage: simpoints.sh gb6|gb7 <dir>}; dir=${2:?usage: simpoints.sh gb6|gb7 <dir>}
here=$(cd "$(dirname "$0")/../.." && pwd)
ranges=$(tr -d '\r' < "$dir/$gb.con" | awk '
   /^\[instret [0-9]+\]$/ { m = substr($2, 1, length($2) - 1); next }
   /Single-Core/ { sc = 1; next }
   !sc { next }
   /Multi-Core/ { if (name != "") printf "range\t%s\t%s\t%s\n", name, lo, m; exit }
   /^ *Running / { if (name != "") printf "range\t%s\t%s\t%s\n", name, lo, m
                  name = $0; sub(/^ *Running /, "", name); lo = m }')
[ -n "$ranges" ] || { echo "simpoints.sh: no subtests in $dir/$gb.con" >&2; exit 1; }
[ "$(tr -d '\r' < "$dir/$gb.con" | grep -c 'Multi-Core')" -gt 0 ] || { echo "simpoints.sh: $dir/$gb.con has no Multi-Core line: the section is not finished" >&2; exit 1; }
cat <<EOF
# ${gb^^}'s single-core section as SimPoints (tools/exp.sh with SET=${gb}sp runs them).
# The basic-block vectors: workloads/gbsp/run.sh $gb <img> <dir> bbv (simmerv-cli --insn-time 100
#   --rva23 --vlen 128 --mark-every 100M --bbv 50M), the ranges from its console's "Running <subtest>"
#   marks, and per subtest tools/simpoint.py $gb.bbv --from <first> --to <last> --kmax 4
#   (workloads/gbsp/simpoints.sh). The format is workloads/gb5/simpoints.txt's.
EOF
echo "$ranges"
echo "$ranges" | while IFS=$'\t' read -r _ name lo hi; do
   python3 "$here/tools/simpoint.py" "$dir/$gb.bbv" --from "$lo" --to "$hi" --kmax 4 |
      awk -v n="$name" '!/^#/ && NF == 3 { printf "point\t%s\t%s\t%s\t%s\n", n, $1, $2, $3 }'
done
