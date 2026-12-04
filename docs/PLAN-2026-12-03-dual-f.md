# Two vector results a cycle: a second in-core F lane

Status: PLAN, 2026-12-03. Tommy approved the study ("yes you may"); from §6's numbers he chose the
double-pumped write, (a) below ("go with the double-pumped write").

## 1. Why

GB6 single-core RVV profile on the 2g board (d5e2540d, perf at 250 Hz, File Compression through Clang):
Photo Library is 163 K of 585 K samples and 42% of its samples sit at vector instructions. Its int8 MAC
loop (0x513b80..0x513cc0: four rows of `vle8.v` m2, `vwmul.vx` e8 m2 -> e16 m4, `vwadd.wv` e16 m4 ->
e32 m8) is 26% of Photo Library. On the 2g board (`PHOTO=1` vbench) it takes 155 cycles an iteration.

The lockstep bench (`photo.S`, 64 iterations) puts every iteration's F-stage cycles at 150: 64
`vwadd.wv` uops (in-core), 32 `vwmul.vx` hand-offs to smolrv64_vmd, 24 unit-stride packs, 8 move-ins,
4 ends, 4 base move-ins, 14 idle. Each of the first 128 is a register the one `icr` lands, so the loop
sits at 85% of the vector file's one write a cycle and of F's one uop a cycle. The levers left inside
one lane are worth 0.5-2% of Photo Library each (recorded in the vector lever queue). A second lane
that completes a second, independent uop a cycle is the one lever that moves the loop.

## 2. What F is now (smolrv64_core, line numbers at wt-ctl)

- Dispatch FIFO (`stg_*_f` + `u_fsq`, 8 in program order, 1121-1153, 1410-1472) into the out-of-order
  scheduler `u_iq_f` (smolrv64_iq, NF 8, 5 sources, 3 wake ports `{ew_v, wk_fe, wk_ld}`, 1192-1204),
  one pick a cycle into `j_*` (1309-1335), then F (3979-4003). Lane hand-offs (`hx_*`, `hl_*`:
  int-to-FP ops, move-ins, VL uops) take F ahead of `j_*`.
- Operands: the FP PRF's 3 F-port reads (`j_ps1..3`) and the vector file's 4 (`vrf`, 64 x 128
  LUTRAM, `vrr_a/b/m/d` at `j_ps1..4`, 4573-4589; the spec's table says 3R and is stale), the VL file
  at `j_ps5`. Only `icr` bypasses into them (`vby`).
- Result: `icr` (3302-3353, 3900-3920) takes F's in-core result, else smolrv64_vmd's (`vr_go`), else
  the FPU's integer result; it lands into the vector file (`vr_we`, 4579), the FP PRF's FE port, the
  VL file or an integer lane's landing buffer. Early wake `ew_v` as `icr` takes it; ROB completion port
  2 at `ft_rob`.
- Allocation: SH_V's free list is a FIFO of 64 (smolrv64_rename 451-640); parity is arbitrary after
  churn, so a physical register says nothing about a bank.

## 3. The design

**F2, a second lane for the quick operations.** A uop of the quick class (`is_vq`: the unmasked
OPIVV/OPIVI integer add, subtract, reverse subtract, min/max, logic, compares, and the widening add and
subtract, `is_vqw`), with a vector destination and no scalar (.vv, .vi, .wv), dispatches to F2 instead
of F. F2 is its own dispatch FIFO, scheduler and select register (a second `smolrv64_iq`, 3 sources:
vs1, vs2, the old destination, and the vl version), one stage that runs the quick-op datapath (today's
`vq_*`, 3455-3525, made a module both lanes instantiate), and its own result register `icr2`, which
lands only into the vector file. Everything else stays on F: the FPU and FP ops, hand-offs, move-ins,
smolrv64_vmd, smolrv64_vu and smolrv64_vfp, packs and extracts, element-wise uops, permutations, mask
ops, any FP-kind or integer destination.

- The MAC loop then splits 64 (F2: the `vwadd.wv` uops) against 72 (F: hand-offs to smolrv64_vmd, packs,
  move-ins, ends). Expected 155 -> ~85-95 cycles an iteration.
- YCbCr (`YCC=1`, 134 cycles): its `vwcvtu`/`vwcvt` (widening adds of zero), `vadd.vv`, `vmax.vx` with
  x0 (an immediate-free .vx of zero once wip/xz lands: no scalar), about a third of its F uops.
- Upsampling: `vwaddu.wv` x2 (16), `vadd.vv` x2 (16), `vadd.vi` x2 (16) of its F uops.
- .vx quick ops (a scalar in VH0) stay on F: F2 would need a fourth FP PRF read. A later step if the
  profile asks.

**The vector file's second write.** A copy of a LUTRAM file adds read ports, never write ports; the
ways to a second writer, each with its cost:

- (a) **Double-pumped write (recommended).** One file; its write port on ui_clk (333.33 MHz, the
  phase-aligned 2x that probe_clk divides from), `icr`'s landing on one edge and `icr2`'s on the
  mid-cycle edge. Read ports are F's 4 and F2's 3 on the one copy: today's 172 RAM64M (yosys) grow
  by F2's three, and nothing selects between copies. Tommy's idea of 2026-10-26 for the integer PRF;
  its OOC there (4 shards x 64 x 64, 9 read copies, `~/smolrv64-attic/2026-10-27/prf2x/`) closed at
  +0.803 ns for +291 LUTs, with `set_max_delay 6.0 -from clk2x -to clk` on the RAMs' WCLK->O arcs:
  valid because a register written mid-cycle is read through the bypass that half cycle and other
  addresses' outputs do not move (an always-on assertion guards any same-cycle reader).
- (b) **Shards by writer.** F2's uops rename into a second vector shard (SH_V2, its own free list), so
  each shard has one writer; a read selects the shard by its tag. Every read port on both shards.
- (c) **Live value table.** Two copies, one per landing, every read port on both, a 64-entry table of
  flops naming the copy with each register's latest value (`core/smolrv64_vrf.v`, measured below).

(b) and (c) cost the same reads (a 32-deep LUTRAM costs a 64-deep one's LUTs) and a 2:1 select on each
of the seven 128-bit reads; (c) needs no rename change. (a) costs a clock domain on the write path.

**Wake, pending, completion.** `icr2` wakes as it takes its result, into both schedulers (`u_iq_f`
gains a fourth wake port; F2's has `{ew_v, ew2_v, wk_ld}`: it needs no FP or integer wakes) and the
dispatch FIFOs; the pending table and the vector-ready tracking take a second clear; the ROB takes a
completion port for F2 at its ROB index. Both result registers bypass into all seven vector reads.

**Kill.** F2's ops cannot trap and complete in one cycle; `j2`/`f2`/`icr2` die by `dead()` as F's do,
and F2 holds no op the release must wait for (no in-flight table entry).

## 4. Increments

0. Measure (§6): out-of-context the second scheduler (smolrv64_iq at F2's generics), the vector file
   double-pumped and as a live value table, and the quick-op datapath as a module. No core change.
1. Refactor, cycle-identical: the quick-op datapath into `smolrv64_vq` (F instantiates it), the vector
   file into `smolrv64_vrf` with its live value table and a second write port tied off. Gate: the usual
   (riscv, vtest, locksteps, both boards); cycle counts of `photo.S`/`ycc.S` unchanged.
2. F2: dispatch steering, FIFO, scheduler, stage, `icr2`, the wake/pending/completion ports. Gate as
   above; measure `PHOTO=1`, `YCC=1`, `WIDE=1` on the 2g board; then a GB6 RVV profile.
3. Only if the profile asks: .vx quick ops on F2 (a fourth FP PRF read), smolrv64_vmd's returns
   through `icr2` when F2 is idle.

## 5. Risks

- Timing: the vector file's reads gain a 2:1 copy select and a third bypass source; F's operand
  registers load from them. The schedulers carry the core's critical paths; F2's is a second small
  one, not a wider pick in `u_iq_f`.
- Area (§6): two copies of every vector-file read port, F2's scheduler and FIFO, the quick-op
  datapath, a fourth wake port in `u_iq_f`, a ROB completion port.
- Ordering: none new. The quick ops read and write renamed vector registers only; F2 is out of order
  with F as `u_iq_f` already is within itself.

## 6. Numbers for the decision

To measure (increment 0), each with its workload named:

| item | how | result |
|---|---|---|
| F2 scheduler | `make ooc MODULE=smolrv64_iq`, NSRC 4, NWB 3, 6.0 ns | 1,073 LUTs, 531 flops, WNS +2.804 |
| F's scheduler, a fourth wake port | the same, NSRC 5, NWB 4 against NWB 3 | 1,283 -> 1,433 LUTs, WNS +2.505 -> +2.353 |
| vector file, today (1W 4R) | `ooc_vrf2x` MODE 0, 6.0 ns | 592 LUTs (all LUTRAM), WNS +3.391 |
| vector file, double-pumped write, 7R | `ooc_vrf2x` MODE 1, write port on a 3.0 ns phase-aligned clock | 1,104 LUTs (1,036 LUTRAM), WNS +1.138 (the 3.0 ns write) |
| vector file, LVT, 2W 7R | `ooc_vrf2x` MODE 2, 6.0 ns | 2,723 LUTs (2,072 LUTRAM), WNS +2.300 |
| quick-op datapath (`core/smolrv64_vq.v`) | OOC between flops, 6.0 ns | 1,926 LUTs, 50 CARRY8, WNS +1.462 |
| result path, wake/ROB ports | estimate from the above; confirmed by increment 2's build | -- |
| MAC loop | lockstep bench `photo.S` at increment 2 | -- |

## 7. Increment 2, first results (lockstep benches, M5)

The F2 lane as built (`wip/f2`): `smolrv64_fq` (F's FIFO and head as a module, F2 a second
instance), `is_f2` steering at dispatch, the two stages sharing F's credits, `u_iq_f2` (8 entries, 4
sources), j2, f2, `icr2` into the vector file's second landing, one broadcast at icr2's take (`wk2`:
`u_iq_f`'s fourth wake port, the pending table's third F-side clear), a ROB completion port. vtest
5869 OK, riscv 240/0, directed PASS.

| bench (lockstep, riscv bench) | F alone | with F2 |
|---|---|---|
| `photo.S` (64 iterations of the MAC loop) | 96 us (150 cycles an iteration) | 71 us (~111) |
| `ycc` | 8034 cycles | 7032 |
| `ups` | 8901 cycles | 8064 |

**What bounds the MAC loop now is SH_V's size, not F.** The riscv bench's `+dstall` count:
photo's dispatch stalls 1,878 cycles of ~7,100 on rename, 1,851 of them with SH_V's free list at its
low-water mark (ups 611, ycc 469); F's credits stall it 69. The loop keeps 32 architectural vector
registers live (two m8 accumulators, two m4 products, four m2 rows), so 32 of SH_V's 64 physical
registers, less the low-water mark's 8, carry the ~120 vector renames an iteration. With F it was
F's 150 uops an iteration that hid this; F2 exposes it. Doubling the stages' FIFOs (FQ 16) moves
photo by nothing (72 us).

A larger SH_V is not vector-only: a physical register is {shard, 6-bit index} with every shard code
taken (lanes 0..3, FL, FF, V, VL), so more than 64 vector registers widens every tag (the integer
schedulers' wake compares included) or needs a second vector shard code. The options are Tommy's.

