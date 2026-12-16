# Sourced by the Geekbench runners: EV, the counter set they count (the Top-Down set unless EV names
# another), and the check that the PMU counts it whole. cycles and instructions take their own
# counters, the raw events the 12 general ones (3..14; 15..31 count the top-down causes). A set that
# does not fit multiplexes: perf rotates the counters through OpenSBI every 4 ms, which costs a
# CPU-bound job 12.8% on the board. The check counts the set over a short loop and exits before the
# run if any count ran under 95% of the loop (a count that fits reads 98..100: perf truncates a
# start a few ms late) or if cycles cannot be cycles (more than 8 instructions to one).
EV=${EV:-cycles,instructions,r0401,r0407,r0402,r0408,r0403,r0404,r0405,r0317,r0006,r0007,r0102,r0112}
if perf stat -x, -e "$EV" -- sh -c 'i=0; while [ $i -lt 20000 ]; do i=$((i + 1)); done' 2>&1 |
      awk -F, '$3 != "" { if ($5 == "" || $5 + 0 < 95) bad = bad " " $3 "@" $5; n[$3] = $1 + 0 }
               END { if (n["cycles"] != "" && n["instructions"] > 8 * n["cycles"]) bad = bad " cycles"
                     if (bad != "") print bad; exit bad == "" }'; then
   echo "events.sh: the PMU does not count $EV whole (the events above): not run"; exit 1
fi
