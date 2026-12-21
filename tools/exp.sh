#!/usr/bin/env bash
# One command for a performance experiment: the standard measurements of a tree, spread over the
# simulation hosts, compared with the baseline's.
#
#   tools/exp.sh <tag> [<tree>]     # measure <tree> (default: this checkout) as <tag>
#   tools/exp.sh main               # the baseline: run it once per main commit, on main's tree
#   BASE=<tag> tools/exp.sh ...     # compare against another tag (default: main-<main's hash>)
#   tools/exp.sh -t <tag> [<base>]  # print a finished experiment's table again
#   SET=sp tools/exp.sh <tag> ...   # GB5's single-core section as SimPoints instead (fastmac, M5, mercury)
#   SET=gb6sp|gb7sp tools/exp.sh ...   # Geekbench 6's or 7's (workloads/gbsp/<gb>-simpoints.txt, <ckpt dir>/<set>/)
#   SP_HOSTS=mercury|fastmac|m5|coffee  # ...all of them on one host (the others busy)
#   RUNS='pdf boot60m' tools/exp.sh <tag> ...   # only the named runs of the set
#
# The set: the 60 M Linux lockstep (retires; the lockstep is the correctness check), Dhrystone and
# CoreMark in lockstep (workloads/rvbench, cycles), the four pi checkpoint slices and the five GB5
# checkpoint slices (20 M retires warm, 50 M measured; cycles). M5 runs the locksteps and pi,
# fastmac the GB5 slices. SET=sp runs workloads/gb5/simpoints.txt's 77 by the hosts' measured
# throughput (2026-10-21: a point takes 674 s on fastmac 12 at a time, 764 s on M5 9 at a time,
# 1046 s on mercury 12 at a time): of every seven three on fastmac, two on M5, two on mercury --
# or, when no Vivado build runs on coffee (Tommy, 2026-10-20: sims on coffee only between builds),
# of every nine two more on coffee (mercury: 192.168.1.166, Linux, its checkpoints and trees on
# its local disk, /scratch/tommy; M5 and coffee: ~/gb5ck/sp),
# points instead (the same 20 + 50 M each), and the table totals them into each subtest's cycles.
# All runs start together, at most J at a time per kind, the kinds side by side: the runners build
# a stale model once under their build lock and then run from it together. The tree is copied
# with rsync (tracked and untracked-not-ignored files, no platforms/), so an uncommitted edit is
# measured as it stands. Results land in ~/exp-results/<tag>/ on coffee: a
# log per run, and the table in table.txt; the hosts' copies go once the logs are in. A tag is
# used once: an earlier experiment's logs would land in the new one's table.
# The split is a first guess: a host whose SimPoints have all started takes, while it runs fewer
# than its share at a time, the points another host has not started (queued, or waiting there for
# memory), each point moving once. A run claims its name as it books its memory (tools/simmem.sh,
# this checkout's: it goes with the tree, which may predate the claim), and a steal claims the name
# on the slow host first, so a point runs on one host only.
set -u
here=${EXP_HERE:-$(cd "$(dirname "$0")/.." && pwd)}
# It runs from a private copy: bash reads a script as it executes, and an edit to this file would
# reach the experiments still waiting in it. The copy deletes itself (the open file stays readable).
if [ -z "${EXP_HERE:-}" ]; then c=$(mktemp); cp "$0" "$c"; EXP_HERE=$here exec bash "$c" "$@"; fi
case $0 in /tmp/*|"${TMPDIR:-/tmp}"/*) rm -f "$0" ;; esac
R=$HOME/exp-results
O="-o ControlMaster=no -o BatchMode=yes -o ConnectTimeout=20"
M5_OPT="$O -o HostKeyAlias=192.168.1.110"; M5_IP=$(getent hosts M5.local | awk '{print $1; exit}')
FM_OPT="$O -o HostKeyAlias=192.168.1.107"; FM_IP=$(getent hosts fastmac.local | awk '{print $1; exit}')   # DHCP: by name
MC_OPT="$O"; MC_IP=192.168.1.166
M5_ROOT=exp; FM_ROOT=/Volumes/tommy/exp; MC_ROOT=/scratch/tommy/exp          # M5's under its $HOME
M5_CK='$HOME/gb5ck'; FM_CK=/Volumes/tommy/gb5ck; MC_CK=/scratch/tommy/gb5ck   # <ckpt>.ckpt, pi/ck/<n>.ckpt, sp/<n>.ckpt
CF_ROOT=$HOME/exp-runs; CF_CK=$HOME/gb5ck      # coffee itself, local, between builds
cf_build() { ps -eo comm | grep -qx vivado || ps -eo args | grep -qE '[t]ools/gate\.sh|[b]oard-gate\.sh'; }   # a gate in any phase is a build
# a SimPoint set: its points file, its checkpoints (<ckpt dir>/<set>/<instret>.ckpt) and its run kind
# (the bench's memory: GB7's 4095 MiB need 4 GiB)
case ${SET:-} in
   sp)    SP_FILE=workloads/gb5/simpoints.txt;     SP_KIND=gb5 ;;
   gb6sp) SP_FILE=workloads/gbsp/gb6-simpoints.txt; SP_KIND=gb5 ;;
   gb7sp) SP_FILE=workloads/gbsp/gb7-simpoints.txt; SP_KIND=gb7 ;;
   "")    ;;
   *)     echo "exp: SET is sp, gb6sp or gb7sp, not $SET"; exit 1 ;;
esac
cf_ok=0; [ -n "${SET:-}" ] && ! cf_build && [ -d "$CF_CK/$SET" ] && cf_ok=1

table() { python3 "$here/tools/exp-table.py" "$R/$1" ${2:+"$R/$2"}; }
if [ "${1:-}" = "-t" ]; then table "${2:?tag}" "${3:-}"; exit; fi
tag=${1:?usage: tools/exp.sh <tag> [<tree>]}
tree=$(cd "${2:-$here}" && pwd)
if [ "$tag" = main ]; then tag=main-$(git -C "$tree" rev-parse --short=8 HEAD); fi
[ -e "$R/$tag" ] && { echo "exp $tag: $R/$tag exists: a tag is used once"; exit 1; }
base=${BASE:-main-$(git -C "$here" rev-parse --short=8 origin/main)}
mkdir -p "$R/$tag"
echo "exp $tag: $tree at $(git -C "$tree" rev-parse --short=8 HEAD)$( [ -n "$(git -C "$tree" status --porcelain -- core src | grep -v '^??')" ] && echo ' with edits')"

# the rvbench binaries are built here (the hosts have no RISC-V toolchain)
make -s -C "$tree/workloads/rvbench" dhrystone.bin coremark.bin > /dev/null || exit 1
tohost() { riscv64-linux-gnu-nm "$tree/workloads/rvbench/$1.elf" | awk '$3 == "tohost" {print $1}'; }
m5_runs="boot60m:boot:60000000 dhry:rvb:dhrystone,$(tohost dhrystone) coremark:rvb:coremark,$(tohost coremark) pi450:pi:450000000 pi700:pi:700000000 pi950:pi:950000000 pi1150:pi:1150000000"
fm_runs="nav:gb5:140000000000 html5:gb5:154500000000 sqlite:gb5:161000000000 pdf:gb5:171000000000 camera:gb5:202000000000"
mc_runs="";  cf_runs=""
if [ -n "${SET:-}" ]; then   # a point's checkpoint is <set>/<instret>.ckpt
   # a host takes points when it answers and holds every checkpoint file coffee holds (rsync puts
   # a file in place only when it is whole, so a copy under way has files missing; a run's stub.*
   # are its own); of each round fastmac takes three and M5, coffee (free of builds) and mercury two
   ck_files="find . -type f ! -name '.*' ! -name 'stub.*' | LC_ALL=C sort | cksum"
   want=$(cd "$CF_CK/$SET" && eval "$ck_files")
   has() { [ "$(ssh -o ConnectTimeout=5 $1 $2 "cd $3/$SET && $ck_files" 2>/dev/null)" = "$want" ]; }
   fm_ok=0; has "$FM_OPT" "$FM_IP" "$FM_CK" && fm_ok=1
   m5_ok=0; [ -n "$M5_IP" ] && has "$M5_OPT" "$M5_IP" "$M5_CK" && m5_ok=1
   mc_ok=0; has "$MC_OPT" "$MC_IP" "$MC_CK" && mc_ok=1
   slots=""
   for h in fm:3:fastmac m5:2:M5 cf:2:coffee mc:2:mercury; do IFS=: read w k name <<< "$h"; v=${w}_ok
      if [ ${!v} = 1 ]; then for ((; k > 0; k--)); do slots="$slots $w"; done
      else echo "exp $tag: $name is down, busy or without all of $SET: its points go to the others"; fi
   done
   [ -n "$slots" ] || { echo "exp $tag: no host can run $SET"; exit 1; }
   pts() { awk -F'\t' -v h="$1" -v slots="$slots" -v set="$SET" -v kind=$SP_KIND 'BEGIN { ns = split(slots, s, " ") }
              $1 == "point" { w = s[n++ % ns + 1]; if (h == "all" || h == w) printf " sp%s:%s:%s/%s", $5, kind, set, $5 }' "$here/$SP_FILE"; }
   m5_runs="";  fm_runs=""
   case ${SP_HOSTS:-} in
      mercury) mc_runs=$(pts all) ;;
      fastmac) fm_runs=$(pts all) ;;
      m5)      m5_runs=$(pts all) ;;
      coffee)  [ $cf_ok = 1 ] || { echo "exp $tag: a build runs on coffee (or no checkpoints there): no sims"; exit 1; }
               cf_runs=$(pts all) ;;
      *)       fm_runs=$(pts fm);  m5_runs=$(pts m5);  mc_runs=$(pts mc);  cf_runs=$(pts cf) ;;
   esac
fi
if [ -n "${RUNS:-}" ]; then   # only the runs named
   keep() { local r o=""; for r in $1; do [[ " $RUNS " == *" ${r%%:*} "* ]] && o="$o $r"; done; echo "$o"; }
   m5_runs=$(keep "$m5_runs");  fm_runs=$(keep "$fm_runs");  mc_runs=$(keep "$mc_runs");  cf_runs=$(keep "$cf_runs")
fi

# the hosts that have runs: a host with none gets no tree, no runner and no wait, so an unreachable
# one does not stop an experiment it has no part in (SP_HOSTS=m5 with fastmac down)
declare -A H_OPT=([M5]="$M5_OPT" [fastmac]="$FM_OPT" [mercury]="$MC_OPT") H_IP=([M5]="$M5_IP" [fastmac]="$FM_IP" [mercury]="$MC_IP")
declare -A H_ROOT=([M5]="$M5_ROOT" [fastmac]="$FM_ROOT" [mercury]="$MC_ROOT" [coffee]="$CF_ROOT")
declare -A H_CK=([M5]="$M5_CK" [fastmac]="$FM_CK" [mercury]="$MC_CK" [coffee]="$CF_CK")
declare -A H_J=([M5]=9 [fastmac]=12 [mercury]=12 [coffee]=10)
declare -A H_RUNS=([M5]="$m5_runs" [fastmac]="$fm_runs" [mercury]="$mc_runs" [coffee]="$cf_runs")
hosts=""; for h in M5 fastmac mercury coffee; do [ -n "${H_RUNS[$h]// /}" ] && hosts="$hosts $h"; done
h_root() { case ${H_ROOT[$1]} in /*) echo "${H_ROOT[$1]}" ;; *) echo "\$HOME/${H_ROOT[$1]}" ;; esac; }   # M5's is under its $HOME
hx() {   # <host> <command>: the command on the host (coffee: here), with this shell's stdin
   if [ "$1" = coffee ]; then bash -c "$2"; else ssh ${H_OPT[$1]} ${H_IP[$1]} "$2"; fi
}

# the tree and the rvbench binaries, to each host that has runs
list=$(mktemp)
(cd "$tree" && git ls-files -co --exclude-standard | grep -v '^platforms/') > "$list"
echo workloads/rvbench/dhrystone.bin >> "$list";  echo workloads/rvbench/coremark.bin >> "$list"
for h in $hosts; do
   if [ $h = coffee ]; then mkdir -p "$CF_ROOT/$tag" && rsync -a --files-from="$list" "$tree/" "$CF_ROOT/$tag/" &&
      cp "$here/tools/simmem.sh" "$CF_ROOT/$tag/tools/" || exit 1
   else rsync -a --files-from="$list" -e "ssh ${H_OPT[$h]}" "$tree/" "${H_IP[$h]}:${H_ROOT[$h]}/$tag/" &&
      rsync -a -e "ssh ${H_OPT[$h]}" "$here/tools/simmem.sh" "${H_IP[$h]}:${H_ROOT[$h]}/$tag/tools/" || exit 1; fi
done
rm -f "$list"

runner() {   # <tree> <out> <ckpt dir> <parallel runs> <runs: name:kind:arg ...>
   local t=$1 o=$2 ck=$3 j=$4 k r n kk a rs; shift 4
   cat <<'HEAD'
#!/bin/bash
# With no argument, the runs below. `probe` lists the claims (C; S: one another host took) and the
# finished runs (D); `steal <name ...>` claims runs for another host and prints those it got;
# `take <name:kind:arg ...>` runs runs taken from another host.
export PATH=/opt/homebrew/bin:$HOME/.cargo.arm64-darwin/bin:$HOME/install/x86_64-linux/bin:$HOME/.cargo.x86_64-linux/bin:$PATH
HEAD
   echo "T=$t; O=$o; CK=$ck; J=$j"
   cat <<'BODY'
run() {   # <name> <kind> <arg>: the run claims its name as it books its memory (tools/simmem.sh)
   [ -d $O/$1.claim ] && return              # another host took it
   export SIMMEM_CLAIM=$O/$1.claim
   case $2 in
      boot) CYC=$3 ./run-cosim-linux.sh ;;
      rvb)  FW=$T/workloads/rvbench/${3%,*}.bin INITRD= CYC=400000000 \
               PLUSARGS="+tohost=${3#*,}" ./run-cosim-linux.sh ;;
      pi)   CKPT=$CK/pi/ck/$3.ckpt CYC=0 ./run-linux.sh +measure_from=20000000 +max_retires=70000000 ;;
      gb5)  CKPT=$CK/$3.ckpt MEM_LG2=31 CYC=0 ./run-linux.sh +measure_from=20000000 +max_retires=70000000 ;;
      gb7)  CKPT=$CK/$3.ckpt MEM_LG2=32 CYC=0 ./run-linux.sh +measure_from=20000000 +max_retires=70000000 ;;
   esac > $O/$1.log 2>&1
   local rc=$?
   if [ -e $O/$1.claim/stolen ]; then rm -f $O/$1.log; else echo "rc=$rc" >> $O/$1.log; fi
}
kind() {  # <kind> <name:arg ...>: the runs in parallel, J at a time; each runner books its memory
          # before it starts (tools/simmem.sh), so several experiments can share a host
   local k=$1 n a r; shift
   for r in "$@"; do
      IFS=: read n a <<< "$r"
      while [ $(jobs -pr | wc -l) -ge $J ]; do sleep 10; done
      run $n $k $a &
   done
   wait
}
take() {  # <name:kind:arg ...>
   local r n k a
   for r in "$@"; do
      IFS=: read n k a <<< "$r"
      while [ $(jobs -pr | wc -l) -ge $J ]; do sleep 10; done
      run $n $k $a &
   done
   wait
}
case ${1:-} in
   probe) cd $O 2>/dev/null || exit 0
          for c in *.claim; do
             [ -d "$c" ] || continue
             if [ -e "$c/stolen" ]; then echo "S ${c%.claim}"; else echo "C ${c%.claim}"; fi
          done
          grep -l '^rc=' *.log 2>/dev/null | sed 's/\.log$//; s/^/D /'
          exit 0 ;;
   steal) shift; mkdir -p $O && cd $O || exit 1
          for n in "$@"; do mkdir $n.claim 2>/dev/null && touch $n.claim/stolen && echo $n; done
          exit 0 ;;
   take)  shift; mkdir -p $O; cd $T/core || exit 1
          take "$@"; exit 0 ;;
esac
mkdir -p $O; cd $T/core || exit 1
BODY
   for k in boot rvb pi gb5 gb7; do
      rs=""
      for r in "$@"; do IFS=: read n kk a <<< "$r"; [ "$kk" = "$k" ] && rs="$rs $n:$a"; done
      [ -n "$rs" ] && echo "kind $k$rs &"
   done
   echo 'wait'
   echo 'echo EXP-DONE > $O/done'
}
for h in $hosts; do
   r=${H_ROOT[$h]}
   runner "$(h_root $h)/$tag" "$(h_root $h)/$tag.out" "${H_CK[$h]}" ${H_J[$h]} ${H_RUNS[$h]} |
      hx $h "rm -rf $r/$tag.out; cat > $r/$tag.sh; chmod +x $r/$tag.sh; (nohup $r/$tag.sh > /dev/null 2>&1 < /dev/null &)" || exit 1
done
echo "exp $tag: running on${hosts} ($(date +%H:%M))"

# Wait for every run, never silently. Every 2 minutes each host lists its claims and finished
# runs; a host whose own runs have all started and that runs fewer than its J at a time takes the
# SimPoints another host has not started (coffee not while it builds), each point moving once. A
# host that fails 5 probes running ends the wait, and so do 12 hours in which no run finished: one
# GB7 SimPoint runs up to 7.9 hours (coffee, 12-20), and several experiments sharing the hosts take far
# longer than one alone.
declare -A SPEC MOVED HAS FAILS; total=0
for h in $hosts; do
   HAS[$h]=" "
   for r in ${H_RUNS[$h]}; do SPEC[${r%%:*}]=$r; HAS[$h]+="${r%%:*} "; total=$((total + 1)); done
done
ndone=-1; end=0
while :; do
   for a in M5:M5.local fastmac:fastmac.local; do   # DHCP: by name, at every probe
      ip=$(getent hosts ${a#*:} | awk '{print $1; exit}'); [ -n "$ip" ] && H_IP[${a%%:*}]=$ip
   done
   declare -A RUN=() PEND=(); fin=0; all=1
   for h in $hosts; do
      out=$(hx $h "$(h_root $h)/$tag.sh probe; echo PROBE-END" < /dev/null 2>&1)
      if [[ $out != *PROBE-END* ]]; then
         FAILS[$h]=$(( ${FAILS[$h]:-0} + 1 )); all=0
         [ ${FAILS[$h]} -ge 5 ] && { echo "exp $tag: $h failed 5 probes running: $out"; exit 1; }
         continue
      fi
      FAILS[$h]=0
      c=" $(awk '$1 == "C" {printf "%s ", $2}' <<< "$out")"; d=" $(awk '$1 == "D" {printf "%s ", $2}' <<< "$out")"
      st=" $(awk '$1 == "S" {printf "%s ", $2}' <<< "$out")"
      fin=$(( fin + $(wc -w <<< "$d") ))
      RUN[$h]=0; for n in $c; do [[ $d == *" $n "* ]] || RUN[$h]=$(( ${RUN[$h]} + 1 )); done
      PEND[$h]=" "; for n in ${HAS[$h]}; do [[ "$c$st$d" == *" $n "* ]] || PEND[$h]+="$n "; done
   done
   [ $all = 1 ] && [ $fin -ge $total ] && break
   if [ $fin != $ndone ]; then
      ndone=$fin; end=$(( $(date +%s) + 43200 )); echo "exp $tag: $fin of $total runs done ($(date +%H:%M))"
   fi
   [ $(date +%s) -gt $end ] && { echo "exp $tag: no run finished in 12 hours"; exit 1; }
   if [ -n "${SET:-}" ]; then
      for t in $hosts; do
         [ -n "${RUN[$t]:-}" ] && [ -z "${PEND[$t]// /}" ] || continue
         [ $t = coffee ] && cf_build && continue
         free=$(( ${H_J[$t]} - ${RUN[$t]} ))
         for s in $hosts; do
            [ $free -gt 0 ] || break
            [ $s != $t ] && [ -n "${PEND[$s]:-}" ] && [ -n "${PEND[$s]// /}" ] || continue
            want=""; k=0
            for n in ${PEND[$s]}; do [ -z "${MOVED[$n]:-}" ] && [ $k -lt $free ] && { want+=" $n"; k=$((k + 1)); }; done
            [ -n "$want" ] || continue
            took=$(hx $s "$(h_root $s)/$tag.sh steal$want" < /dev/null) || continue
            [ -n "$took" ] || continue
            specs=""
            for n in $took; do
               specs+=" ${SPEC[$n]}"; MOVED[$n]=1; HAS[$s]=${HAS[$s]/ $n / }; HAS[$t]+="$n "; PEND[$s]=${PEND[$s]/ $n / }
               free=$((free - 1))
            done
            hx $t "(nohup $(h_root $t)/$tag.sh take$specs > /dev/null 2>&1 < /dev/null &)" < /dev/null ||
               { echo "exp $tag: $t did not take$specs (claimed away from $s: they run nowhere)"; exit 1; }
            echo "exp $tag: $s -> $t:" $took "($(date +%H:%M))"
         done
      done
   fi
   sleep 120
done
got=1
for h in $hosts; do
   if [ $h = coffee ]; then rsync -a --exclude='*.claim' "$CF_ROOT/$tag.out/" "$R/$tag/" || got=0
   else rsync -a --exclude='*.claim' -e "ssh ${H_OPT[$h]}" "${H_IP[$h]}:${H_ROOT[$h]}/$tag.out/" "$R/$tag/" || got=0; fi
done
[ -d "$R/$base" ] && [ "$base" != "$tag" ] || base=""
table "$tag" "$base" | tee "$R/$tag/table.txt"
# The hosts keep nothing of an experiment whose logs are all here: its tree (with the model built
# in it), its logs and its runner go. One that failed or did not finish keeps them, to look at.
if [ $got = 1 ]; then
   for h in $hosts; do r=${H_ROOT[$h]}; hx $h "rm -rf $r/$tag $r/$tag.out $r/$tag.sh" < /dev/null; done
fi
