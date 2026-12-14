#!/usr/bin/env bash
# Read the integrity log (rv_errlog via rv_soc_top's window at 0x1000_E000) from a board that
# is running Linux, over ssh, and name what fired:
#
#   tools/errlog-read.sh <board-ip>
#     errlog: clean  sticky=0000000000000000
#     errlog: FAULT  sticky=0000000000000040 first=dcache.replay (bit 6) at cycle 0x2f1a3b0c00
#             bit 6  dcache.replay      a replay owed with no fill in flight
#
# The bit names are the INTEGRITY LOG tables in rv_dcache.v (D$), rv_icache.v (I$), smolrv64_lsu.v and smolrv64_sq.v,
# in the SoC's fixed assignment (D$ [15:0], I$ [31:16], LSU [47:32]); keep them in step. On a
# bitstream without the log the window reads zero and this says so instead of "clean".
set -u
IP=${1:?board ip}
# The window is read with 64-BIT LOADS. That is the contract rv_soc_top's windows serve: a
# byte load through the device path returns lane 0 replicated ('LLLLLLLL' for the magic,
# 2026-09-21), and python's struct/mmap read is byte loads on this strict-align userland. So
# the reader is a 20-line C program, tools/rdwin.c, that does `volatile uint64_t` loads:
# `rdwin <phys> <nwords>`. Every read sends the source; the board rebuilds the binary (with
# the board root's gcc) in /var/tmp/rdwin when the source differs from the one it was built
# from. The binary lives on the board's own root, not in the home: sudo runs it, and the home
# is an NFS export that squashes root.
W=$(timeout 120 ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no "tommy@$IP" \
      'd=/var/tmp/rdwin; mkdir -p $d && cd $d && cat > new.c &&
       { { cmp -s new.c rdwin.c && [ -x rdwin ]; } || { mv new.c rdwin.c && gcc -O1 -o rdwin rdwin.c; }; } &&
       sudo ./rdwin 0x1000e000 3' < "$(dirname "$0")/rdwin.c" 2>/dev/null
) || { echo "errlog: unreadable (no ssh/gcc//dev/mem on $IP)"; exit 2; }
[ -n "$W" ] || { echo "errlog: unreadable (empty read from $IP)"; exit 2; }
set -- $W
MAGIC=$1; STICKY=$2; FIRST=$3
[ "${MAGIC: -8}" = "4552524c" ] || { echo "errlog: absent (window reads $MAGIC: a bitstream without rv_errlog)"; exit 2; }
CACHE=(orphan slot wdone beat two st_two tag_reuse dead_wait ro_race st_main rsv_vic sq_order st_clean fast xblock iss)
CDESC=("a fill beat for no MSHR" "a read response nothing awaits" "a write completion for no write sent" "beats out of order within a burst" "two valid ways hold one line (the main lookup)" "two valid ways hold one line (the store lookup)" "a requester tag reused while outstanding" "a waiter parked on an MSHR that is not live" "a fill beat written to the line being read out" "a store in both lookups, or a plain store that hits or joins in the main lookup" "a victim an MSHR reserves or the store lookup writes, or no unreserved way" "a store sent back to the queue, or the head issued, as the head leaves" "a store taken while a clean is asked for or under way" "M's load presented while not taken, beside another read, on a busy tag, or a cancel with no fast load" "an outside flush finishing while a line is blocked, or a release with none" "an MSHR's read issued while the MSHR is not live, or a second time")
ICACHE=(dual unused1 l2_orphan align skid_full pa_offset l2_both stamp_dup rc_both)
IDESC=("one line hits in both ways" "(unused)" "an L2 answer with no read outstanding" "a pair not 16-byte aligned" "a request into a full skid" "VA and PA disagree in the page offset" "a demand read and a prefetch outstanding together" "stamping a line the other way already holds" "one physical line resident in both ways")
FE=(ring_head/ts_addr ring_over ring_hold ring_gen ring_orphan ring_marks pq_full pq_empty pair_end fetch_cap fetch_pc bundle slot_order be_zombie be_realloc fp_orphan)
FDESC=("the fetch ring's head is not the fetch PC (trace store: a row delivered for an address its lookup did not ask for)" "fetch consumed more halfwords than the ring holds" "the ring holds more than it reserved" "a kept I\$ answer from a stale generation" "an I\$ answer with no request in flight" "marks held + in flight != predictions queued" "a prediction pushed into a full queue" "the aligner popped an empty prediction queue" "a pair ends before the stream's address" "fetch's page cap disagrees with its oracle" "fetch's pc_q and ipc_q disagree" "a malformed bundle (slot without predecessor, fault beside a slot)" "a slot consumed out of order" "a writeback to a physical register that is not pending (a squashed op's result)" "a physical register allocated while still pending" "an FPU result with nothing in flight, or one overwriting an unconsumed result")
LSU=(dev_spec dev_span tag_reissue tag_orphan tag_reuse ld_done req_early m_spec sq_free_early sq_handoff sq_commit sq_occupancy sq_stray sq_alloc_over sq_kill_order sq_orphan)
LDESC=("a speculative access to a non-DRAM address" "a non-DRAM access straddling an 8-byte word" "a load tag reissued while its response is outstanding" "a fast response carrying a tag nothing is waiting on" "a tag lands and restarts in one cycle" "pt_ld_done disagrees with pt_done & ~store" "req_early on an access that is not a translate-only load" "an AMO or CBO started off the ROB head" "a store-queue entry freed before its handoff" "store-queue handoff pointer outside [head, first uncommitted]" "a store committed with no uncommitted, ready entry, or a dead one" "more stores committed than the store queue holds" "a store-queue entry live outside [head, tail)" "more stores allocated than the store queue had free" "a killed store-queue entry not among the youngest" "the first uncommitted store's ROB slot completed by another port, retired before its commit, or left by an empty ROB; or a slot whose queue class (store, load) is not its instruction's")
name() {   # <bit> -> unit.name and description
   local b=$1
   if   [ "$b" -lt 16 ]; then echo "dcache.${CACHE[$b]:-?}|${CDESC[$b]:-}"
   elif [ "$b" -lt 32 ]; then echo "icache.${ICACHE[$((b-16))]:-?}|${IDESC[$((b-16))]:-}"
   elif [ "$b" -lt 48 ]; then echo "lsu.${LSU[$((b-32))]:-?}|${LDESC[$((b-32))]:-}"
   else echo "frontend.${FE[$((b-48))]:-?}|${FDESC[$((b-48))]:-}"; fi
}
if [ "$STICKY" = "0000000000000000" ]; then echo "errlog: clean  sticky=$STICKY"; exit 0; fi
fidx=$(( (16#$FIRST >> 48) & 0xff )); fcyc=$(( 16#$FIRST & 0xffffffffffff ))
fn=$(name $fidx)
printf 'errlog: FAULT  sticky=%s first=%s (bit %d) at cycle 0x%x\n' "$STICKY" "${fn%%|*}" "$fidx" "$fcyc"
for b in $(seq 0 63); do
   if [ $(( (16#$STICKY >> b) & 1 )) -eq 1 ]; then n=$(name $b); printf '        bit %-2d %-20s %s\n' "$b" "${n%%|*}" "${n#*|}"; fi
done
exit 1
