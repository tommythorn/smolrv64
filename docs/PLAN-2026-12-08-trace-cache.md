# A predecoded trace store in half the UltraRAM (scope, 2026-12-08)

Status: scoping. Nothing here is built or measured yet; every number marked *estimate* is
arithmetic from the current RTL, and the measurements in "What decides it" settle them.

## The idea

The frontend stops decoding on the hot path. A **miss path** builds traces one instruction at
a time: fetch, expand, decode, (fuse), append. The hot path reads already aligned, expanded and
decoded uops from a **trace store** and hands them to rename. The store is a 2-way set-associative
array of eight-uop blocks, one block per URAM row, indexed by a trace's start address; its tags are
read in sequence with the row (the POR section below). Simmerv's own store, a ring with two hash
tables and an epoch, was the starting point and is measured against it below.

What it removes (per lane, today `IW` = 4), from `core/smolrv64_frontend.v`:

| removed | where | copies |
|---|---|---|
| the fetch ring and its next-head loop (25 levels, the 10-26 frequency census) | `smolrv64_fring` `u_ring` | 1 |
| the aligner and its alignment mux | `fetch` `u_fetch` → `aligner` `u_al` | 1 |
| the decoupling queues: `QR_RECW` (~252 bits) and the head records, `2*IW` read ports each | `smolrv64_bankq` `u_q`, `u_qsh` | 1 each (the trace store buffers instead; a small skid may stay) |
| the pre-queue decode: RVC expansion, operands, exec class | `smolrv64_dslot` `u_ds` (`decode_slot` → `rvc_expand`, `decode_operands`, `decode_exec`) | `IW` |
| the queue-head decode (option B below only) | `smolrv64_dslot` `u_hd`, `u_hh` (QHEAD) | `IW` + 1 |
| the branch scan that finds a fetch block's end | fetch / predecode | 1 |

The miss path keeps **one** decoder. Its time is not on the clock's critical path, so it can
also **fuse**: it sees a whole trace, takes several cycles per instruction if it needs them,
and finds pairs the slot decoders cannot (10-24: AES is 24% fusable, add → ld).

## Where it lives: half of the URAM column

The L2's data is all 64 URAM288s, the XCKU5P's one column, the die's full height through the middle
of the core: eight cascades of eight, one cascade per 64 bits of the 512-bit line, read latency 5
(input register + cascade 4). Split every cascade 4 + 4:

| half | geometry | size |
|---|---|---|
| L2 | 8 cascades × 4 deep: 16 K lines of 64 B (`rv_l2` `SB` = 11, 2048 sets × 8 ways) | 1 MiB |
| trace store | 8 cascades × 4 deep, 72 bits each (the L2 uses 64 of them): 16 K rows × 576 bits | 1.125 MiB |

A shorter cascade should also read faster than today's 8-deep one (to be checked, M4).

### The uop format decides capacity and what is saved

A row is 576 bits. The queue's record today, `QR_RECW` (core/smolrv64_irec.vh), is ~252 bits,
but 160 of them are the PC, the predicted target and the predict details. A trace stores none of
them: the PC is the trace's start plus an offset, a direct target is the PC plus the immediate,
and prediction comes from the predictor at fetch.

| option | uop | per row | capacity | removed |
|---|---|---|---|---|
| **A, compact** | an instruction in 64 bits or fewer (the account below) | 9 | 144 K uops | ring, aligner, `IW` pre-queue decoders |
| **B, decoded** | the record's static fields (`IR_RECW` without PCs, predict details and seq): ~190 bits (`IR_RECW` = 161 + 4 × `AREG_W` 7, less 25 if the vector state is not per uop), 144 only if squeezed | 3 (4 if 144) | 48-64 K uops | the above + the `IW` + 1 head decoders |

**Option A's uop, bit by bit** (from `QR_REC`, core/smolrv64_irec.vh). One entry per *instruction*:
the cracker runs after the store, so a vector instruction cracked into 128 uops is one entry.

| field | bits | why it is stored |
|---|--:|---|
| the expanded instruction without its low `11` | 30 | |
| RVC | 1 | the size: link address, fall-through, `auipc` |
| PC offset in the page, in halfwords | 11 | rebuilding it from the trace start costs an add per taken jump, serially |
| trace end | 1 | traces are packed end to end |
| fusion idiom | 3 | the fill decides; the head joins the adjacent pair |
| dispatch class (`gc`) | 16 | computed by the fill instead of at the head, as the queue does today |
| **total** | **62** | 9 per 576-bit row, packed across the 72-bit columns |

Not stored per instruction: `vz` + `vtype` (10, in the trace's key: a trace ends at a `vset`); the
vl version (5, dynamic: applied after the store); the uop index and last bit (11, the cracker is
after the store); a branch's direction (the next instruction's offset is or is not this one's plus
its size); `illegal` (FS/VS Off, 2 bits in the key); faults (delivered, never stored); the PC's high
bits, the predicted next PC, the predict details and the seq. Without `gc` it is 46 bits, 12 per row
(192 K); that choice is open (Tommy 12-09: 64 bits or fewer for now).

Either is far above the I$'s reach (128 KiB, about 40 K instructions with RVC). A is the safer first
step: it keeps the head decoders, but takes out the wide alignment and expansion, which is the
part with the long timing paths. B saves more and stores fused uops naturally.

### Then the I$ may go

The miss path could fill from the L2 directly (a line's first beat 8 cycles after the request),
with a line buffer, instead of from a 128 KiB I$. That frees its block RAM (data alone is
1,048,576 bits) for the store's tags and the next-row predictor and takes
the first-level iTLB and the I$ tags off the hot path: translation and permission are checked once,
at fill. Whether trace misses are rare enough to pay the extra latency per fill is M3's answer.

## The store: 2-way blocks of eight uops (Tommy's POR, 2026-12-10)

The store is URAM-sized and has no ring. A trace lives in a block of eight uop slots, one block per
576-bit row, in a 2-way set-associative array with LRU replacement, indexed by the trace's start
address and checked by tag. The tag is read in sequence with the row (no way mux on the data), which
costs one cycle; a way predictor at the branch can win it back. A trace ends at eight instructions, a
taken CTI, any jump, a trap, a page boundary or a serialising instruction.

A ring packs traces end to end and wastes nothing to fragmentation, but it has FIFO replacement, so
it cannot keep a hot trace past its pointer, and its redirect needs the hash lookup. Measured against
it (the block results below), blocks lose at 16 K slots and cost little at URAM capacity, and the
redirect is one indexed read. Groups do not merge across trace ends: a trace is the unit whose
dispatch work the fill precomputes, and a merge would undo that (Tommy: "yet another reason to forgo
it").

## The hard parts

- **URAM latency vs the fetch loop.** A row read takes 3-5 cycles, so the next row cannot depend on
  the data the current read returns. The steady state needs a **next-row predictor** with a 1-cycle loop,
  keyed by the current row, whose answer the trace store's data confirms later (a trace cache's
  next-trace predictor). The tag read, then the row, is only needed on a miss or a mispredict. The redirect penalty becomes predictor → URAM → rename, against today's
  I$ → ring/aligner → decode → queue: about the same if the decode stages really disappear (M4).
- **Decode depends on dynamic state.** `mstatus.FS`/`VS` Off makes an FP or vector op decode illegal,
  and the vector decode state (`vst`) carries `vtype`-derived cracking across instructions. Either
  those bits are part of a trace's key, or the checks move after the store, to rename. A trace may not
  span a `vset`.
- **Invalidation.** `fence.i`, `sfence.vma` and a `satp` write that changes the address space bump a
  generation. The tags carry it, and a walker scrubs old generations. The key is {VA, ASID,
  privilege, the decode-state bits above}. A trace never crosses a page, and a fetch fault is
  delivered, never stored.
- **Wrong-path fills.** A fill follows the predicted path, so a mispredicted path can allocate.
  A redirect aborts the trace being filled.
- **Placement.** The frontend has to sit beside the trace store's half of the column, and the
  L2's ports beside the other half.

## What decides it

| # | measurement | how | cost |
|---|---|---|---|
| M1 | **what is removed**: LUTs and flops of `u_ring` + `u_fetch` + `u_q` + `u_qsh` + `IW` × `u_ds` (+ `IW` × `u_hd` + `u_hh` for B) + the iTLB first level and the I$ tags | out-of-context synthesis of the current tree, `report_utilization -hierarchical` | ~1 h, no full build |
| M2 | **what halving the L2 costs**: `SB` = 11, against 2 MiB's measured 2.75% of GB5 single-core cycles (Clang 9.5%) | the 77 SimPoints + the boot in the lockstep, the same DDR model; check the `smolrv64_uram_be` depth parameter first | sim hours |
| M3 | **does the store hold the footprint**: hit rate, fills per 1000 instructions, uops delivered per cycle with a 1-instruction-per-cycle fill, one ring vs fast + slow, options A vs B | a trace-driven model fed by the retired stream of the SimPoints, the boot and a rustc build | a day to write |
| M4 | **latency**: a 4-deep URAM cascade's read latency at 166.67 MHz in the column, the next-row predictor's loop, the redirect penalty against today's | OOC of the store + predictor | half a day |
| M5 | **fusion's upside**: fusable pairs per 1000 instructions over the same streams | the M3 model | with M3 |

Proceed to RTL if M1's removed column and M5's upside outweigh M2 and M3's cycle cost. Tommy sets
that threshold.

## Results

### M1: what is removed (2026-12-08)

`make ooc MODULE=smolrv64_core HIER=1` on main 34b0e851. Each module is synthesised separately, so the
figures run a little high: the core totals 131.8 K LUTs here, the frontend (`fe`) 17.7 K.

| removed | LUTs | notes |
|---|---|---|
| `u_fetch` (the aligner `u_al` is 642 of it) | 2,444 | |
| `u_ring` | 1,380 | 96 LUTRAM |
| 4 × `u_ds` | 3,008 | |
| `u_q` | 1,339 | 480 LUTRAM |
| **option A** | **8,171** | |
| 4 × `u_hd` | 4,511 | option B only |
| **option B** | **12,682** | |
| `rv_icache` (128 KiB), if the miss path fills from the L2 | 2,720 | 1,985 FFs, 34 BRAM36 (`make ooc MODULE=rv_icache HIER=1`) |

Not counted: part of the frontend's own logic (2,536 LUTs, 2,340 FFs), and everything the store
adds (the fill decoder, 750-1,130 LUTs; the hashes; the next-row predictor; the walker; fusion).

### M3 and M5: the trace model (2026-12-09)

`tools/tracemodel/`: Simmerv's cosim library restores a checkpoint and feeds the retired stream to
ten store models at once (BB or SB traces; 128 K slots for option A, 48 K for B, 16 K for scale; one
ring or fast + slow at 1:1; 2 × 16 K or 2 × 8 K hash entries; flush on `fence.i` only, or also on
`sfence.vma`). A trace holds at most 16 instructions; a miss costs 10 cycles per line the 4-line
buffer lacks, plus one cycle per instruction; a hit delivers 4 uops a cycle from one trace. A
"fill cycle" below is a miss-path cycle. Each figure is an upper bound on the cost, since the
backend hides some of them.

**GB5's single-core section** (`run-sp.sh`: the 77 SimPoints, 20 M warm + 50 M measured each,
weighted as `tools/exp-table.py` weights cycles):

| model | misses /kI | fill cycles /kI | uops a delivery cycle | instructions a trace |
|---|---|---|---|---|
| BB-A, one ring | 0.011 | 0.120 | 3.46 | 8.6 |
| SB-A, one ring | 0.007 | 0.114 | 3.59 | 10.2 |
| SB-B, one ring | 0.019 | 0.284 | 3.59 | 10.2 |
| SB-B, fast + slow | 0.016 | 0.243 | 3.59 | 10.2 |
| SB-A, 2 × 8 K hash entries | 0.009 | 0.149 | | |
| SB-A, flushed on `sfence.vma` too | 0.140 | 2.175 | | |
| SB, 16 K slots | 0.108 | 1.648 | | |

Against the section's 463.8 G cycles (l2-1m-sp) over 688.4 G instructions, SB-A's fill cycles are
0.017% and SB-B's 0.04%. Only Clang needs the capacity: 4.8 fill cycles per 1000 instructions for A
(0.45% of Clang's cycles), 17.4 for B (1.6%), 118 for 16 K slots (11%). The section runs no `fence.i`.

**The many-process case:** the tiny128 systemd image (ld.so, dash, `ldd`, `systemd --version`),
150 M instructions from a checkpoint at 300 M, the userspace phase:

| model | misses /kI | fill cycles /kI |
|---|---|---|
| SB-A, one ring | 2.72 | 40.9 |
| SB-B, one ring | 3.59 | 53.6 |
| SB-A, fast + slow | 2.71 | 40.7 |
| SB, 16 K slots | 5.47 | 82.4 |
| SB-A, flushed on `sfence.vma` too | 18.2 | 270 |
| SB-A, never flushed by `fence.i` (the filter's bound) | 1.18 | 18.8 |
| SB-B, never flushed by `fence.i` | 2.39 | 35.9 |

At a CPI of 1.5-2 (not measured for this phase), that is ~2-3% of its cycles for SB-A, against 0.02% on
GB5. About half is `fence.i`: the phase runs **1,273 of them (8.5 per million instructions)** and
23,694 `sfence.vma`, and every `fence.i` empties the store. Linux issues `fence.i` whenever it maps a
page-cache page executable (`flush_icache_pte`), and such a page is new, so it holds no traces. The other half is
new processes' first-touch code, built one instruction a cycle (today's I$ misses on it too), and for B
some capacity.

**Two design consequences:**

- **`fence.i` empties the store only if code was written.** A bitmap over physical pages (1 GiB / 4 KiB =
  256 K bits, a few block RAMs) marks the pages traces were built from. A store or a DMA write to a marked
  page sets a sticky flag, and `fence.i` flushes only when that flag is set. Each trace records its page's
  PA at fill.
- **`sfence.vma` cannot flush.** It runs 374 times per G instructions on GB5 and 158 per M in the
  many-process phase. A trace is keyed by VA and ASID, and a trace start is confirmed by the iTLB
  (which `sfence.vma` flushes as it does today) against the trace's recorded PA. The check runs during
  the URAM read, which is 3-5 cycles, so it costs no extra cycle.

**Fusion (M5):** adjacent pairs in a trace whose second instruction reads the first's result.

| idiom | GB5 section | systemd phase |
|---|---|---|
| ALU result → branch | 3.46% | 3.76% |
| add / shNadd → load through it, same rd | 2.95% | 0.14% |
| the same, another rd | 0.50% | 0.29% |
| slli + srli | 0.63% | 0.03% |
| store pair | 0.53% | 5.77% |
| load pair | 0.50% | 5.87% |
| auipc + addi / load / jalr | 0.14% | 2.94% |
| lui + addi | 0.08% | 0.14% |
| **all** | **8.79%** | **18.94%** |

(Percent of instructions that are the first half of a fusable pair.) Load and store pairs need two
register writes or two memory slots, so they are not plain fusion on this core. The single-destination
idioms are 7.3% of GB5's instructions and 7.0% of the systemd phase's.

### M2: a 1 MiB L2

`SB` = 11 (branch `wip/l2-1m`, nothing else changed) against main 34b0e851, the 77 SimPoints
(20M warm + 50M measured each), weighted:

| subtest | cycles, 1 MiB | cycles, 2 MiB | change |
|---|--:|--:|--:|
| Speech Recognition | 12,991,634,972 | 12,590,633,943 | +3.18% |
| N-Body Physics | 25,611,646,680 | 25,059,997,731 | +2.20% |
| Navigation | 18,588,525,320 | 18,309,476,788 | +1.52% |
| Gaussian Blur | 112,812,577,538 | 111,913,651,219 | +0.80% |
| Text Compression | 22,122,767,658 | 21,964,894,022 | +0.72% |
| Image Inpainting | 9,662,267,261 | 9,594,140,191 | +0.71% |
| Clang | 9,832,606,676 | 9,780,320,674 | +0.53% |
| the other 14 | | | -0.01% to +0.35% |
| **single-core** | **463,773,903,977** | **461,256,755,563** | **+0.55%** |

Half the L2 costs 0.55% of GB5 single-core cycles, a fifth of the 2.75% the whole 2 MiB L2
measured; Clang loses 0.53% of its 9.5%. The first MiB holds most of what the L2 is worth. With SB-A's own fill cost from M3 (0.017% of GB5 cycles) the trace store
costs GB5 about 0.57% in cycles. The boot was not run in the lockstep for M2; the systemd phase's
L2 sensitivity is not measured.

### M4: latency (2026-12-10)

The first `core/ts_store.v` (the ring version; the POR's store replaced it, below) was the store's read side alone:
16 K rows × 576 bits in eight cascades of four URAM288s, the next-row predictor (16 K × 15 in block
RAM, read without its output register, so its loop is one cycle), and the redirect's two hash tables
(8 K entries each, 45 bits: valid, a 30-bit tag, the row). `make ooc MODULE=ts_store GENERICS="RL=n"`,
166.67 MHz, alone on the die:

| path | slack | notes |
|---|--:|---|
| the next-row loop: predictor RAM → mux → its own address | **+2.42 ns** | 5 levels, 1.83 ns of it the RAM's clock-to-out |
| the redirect: hash RAM → tag compare → the row register | +1.10 ns | 11 levels; the worst path of the module |
| the URAM's address in / data out, `RL` = 3 | +1.77 / +3.19 ns | the address through the predictor run's fanout-replicated row register |
| the same at `RL` = 4 (the block RAM run) | +3.17 / +3.78 ns | |
| the whole module at `RL` = 3 / 4 / 5 | +0.99 / +1.19 / +0.75 | the first runs, with the predictor in distributed RAM (4.6 K LUTs); the variation is placement |

27 BRAM36 (20 for the hash tables, 7 for the predictor), 32 URAM288, 154 LUTs. A 4-deep cascade reads
in 3 cycles at this clock, the address register included.

**The redirect penalty.** Today (main 34b0e851, Dhrystone, all 16 mispredicts in a 3,000-cycle pipe
trace alike): the branch resolves at R, fetch restarts at R + 2, the first right-path instruction is in
the bundle register at R + 10 and dispatches at R + 13. The store's path from the same restart:
the hash read (1), the tag compare (1), the row address register (1), the URAM (`RL` = 3) puts the row
out at R + 7; the head's decode and the IR are the part this does not measure: at today's 3 cycles
from the bundle register to the IR, dispatch is at **R + 10, 3 cycles sooner**, without the I$, the
ring or the aligner. Registering the redirect PC once more before the hash costs one of them.

Not measured: the store in the full design, where the URAM column is fixed in the middle of the die
and the predictor's block RAM must sit beside it; the fill path; the walker.

### Blocks against the ring (2026-12-10)

The tracemodel's block models, GB5's single-core SimPoints, fill cycles per 1000 instructions:

| slots | ring | 2-way LRU, blocks of 8 | direct-mapped blocks |
|---|--:|--:|--:|
| 16 K | 1.65 | 3.65 | 20-37 |
| 128 K | 0.114 | 0.171 | |

Blocks of 8 beat blocks of 16: fragmentation leaves 32% of the slots empty at 8 and 55% at 16. In the
systemd userspace phase the ring takes 82 and 2w-b8 105 at 16 K, and 41 against 46 at 128 K. Against
GB5's 1.77 restarts per 1000 instructions (Clang 10.4, l2-1m-sp), a block store's indexed redirect pays
for its fragmentation at URAM capacity. The `RL` = 2 cascade closes out of context (+1.866 ns), which
puts dispatch at R + 8 after a resolve at R, against today's R + 13, and at R + 7 with the way predicted.

### What else the store can cache (2026-12-10)

The point of the store is to do work once at fill and keep it. These candidates were measured with the
tracemodel's analyzer (`an-summary.py`), on GB5's single-core SimPoints (weighted by SimPoint weight
and span) and on 150 M instructions of the systemd userspace phase, with SB traces of at most 8
instructions (6.55 instructions per trace on GB5).

- **The fill path.** The double decode leaves the hit path, and the fill builds one instruction a
  cycle (M1's 8.2 K or 12.7 K LUTs). An instruction cache under the fill path buys nothing on GB5
  (0.171 to 0.146 fill cycles/kI with 16 KiB) and about 1% of the userspace phase's cycles (45.7 to
  38.9 with 16 KiB, 37.1 with 64 KiB): the 1 MiB L2 serves the fill.
- **Rename work.** In groups of four (no merging), 30% / 32% of the sources are produced inside the
  group (25% by the previous instruction), a group has 3.2 / 1.7 live-ins, and 22% / 11% of the map
  writes are overwritten inside the group. All three can be stored with the trace: intra-group
  producer distances, the live-in list, the writes the map can skip. Truly dead writes are 0.1-0.2%.
- **Translation per page.** A trace never crosses a page; 6.1 / 70 trace starts per 1000 instructions
  enter a new page, so one iTLB check per page change, not per fetch.
- **Static branches.** 74% / 80% of the dynamic conditional branches come from static branches that go
  one way at least 99% of the time: candidates for promotion (the trace stores the direction, the
  predictor is not consulted).
- **Constant-target `jalr`.** An `auipc`/`lui`-fed non-return `jalr` (the PLT stub) is 0.26 / 6.8 per 1000
  instructions, 88% of the userspace phase's non-return `jalr`s: the fill can store its target.

### Trace-level prediction loses to YAGS (2026-12-10)

**What trace-level prediction assumes.** A next-trace predictor (Jacobson, Rotenberg and Smith, 1997)
replaces the per-branch direction predictor and the BTB with one table: indexed by a hash of the last
few trace IDs (start address and the path through its branches), it returns the next trace's whole ID.
One prediction a cycle covers every branch in a trace, and a hit names the next row directly. Three
things work against it:

- **Its learning is split.** One static branch sits in many traces (each start and path through it is
  a different ID), and each copy learns separately; a per-branch predictor trains one entry per branch
  and history.
- **Its successor is combinatorial.** The next ID is the product of every branch's outcome in the
  trace, so a trace with three branches has up to eight successors to learn, against three 2-bit
  decisions.
- **An entry is wide.** It holds a whole successor ID (16 bits or more) where YAGS keeps a 2-bit
  counter and an 8-bit tag.

**The core's predictor** (`smolrv64_predictor.v`) is YAGS: the BTB's 2-bit counter is the bimodal
choice (2 K entries, 2-way skewed, a conditional allocated only when it resolves taken); the corrector
(2 K entries, 8-bit tags, 8 banks by halfword) is indexed by the previous pair's row XOR an 11-bit
folded path history, allocated when the bimodal choice was wrong on a BTB hit; returns use an 8-deep
RAS.

**Mispredicts per 1000 instructions** (direction, indirect targets and returns; the YAGS model trains
in order and at once, with a 2-way LRU BTB, so the core does somewhat worse):

| predictor | state | GB5 SimPoints | userspace |
|---|---|--:|--:|
| the core's YAGS | ~24 Kbit of direction state | 2.26 | 4.35 |
| YAGS × 4 (8 K BTB, 8 K corrector, 13-bit history) | | **1.93** | **3.20** |
| gshare 64 K, ideal indirect, 16-deep RAS | 128 Kbit | 1.88 | 4.20 |
| next trace from the last 8 trace IDs, 64 K entries, RAS | ~1 Mbit | 2.22 | 5.38 |
| next trace from the last 3, 64 K | | 3.00 | 4.74 |

The best trace predictor needs about 40 times the state to match the core's YAGS on GB5, and is still
24% worse on the userspace phase. So a row keeps both successors (taken and not taken) and YAGS
chooses between them; the BTB's direct targets are what the store makes redundant. On the userspace
phase the 8-deep RAS misses 0.22 returns per 1000 instructions, against 0.035 at 16 deep.

### Dispatch without tail merging: 1×4 with rotation stays (2026-12-10)

A trace store without tail merging ends a dispatch group at every predicted-taken CTI. The
experiment switch `SMOLRV64_EXP_CUT` does this in today's core. Two questions follow. First: does it
pay to split the four lanes into two pairs (2×2), where a ready instruction can issue on either lane of
its pair? Second: is the lane rotation, lane = (`lc` + j) mod 4, worth its logic? Every run below is
on GB5's 77 single-core SimPoints (20 M warm + 50 M measured each, weighted). The table gives
single-core cycles against main 34b0e851, which is 1×4 with rotation, and whose groups continue past
a taken CTI:

| core | groups continue | groups cut |
|---|--:|--:|
| 1×4, rotation | (main) | +0.47% |
| 1×4, rotation by 0 or 2 only | | +0.92% |
| 1×4, no rotation | | +1.55% |
| 2×2, rotation | −0.90% | −0.67% |
| 2×2, no rotation | −0.82% | −0.35% |

**The cut costs 0.47%.** **2×2 gains 0.8-1.1% over 1×4 when both are cut, and 0.35-0.90% against main**, all of it in integer code
(AES −3 to −4.5%, Horizon Detection −2.5 to −3.4%). Tommy: this is within the noise and not a reason to
build 2×2, and simplicity comes first (area, pipeline stages, cycle time). The core stays 1×4.

**Rotation.** Without rotation, slot j always goes to lane j. The first slots are the busiest. The
shares of dispatched instructions, weighted over all 21 subtests, are s0 36.0%, s1 26.3%, s2 21.3% and
s3 16.4%. A flat out-of-context synthesis, place and route of `smolrv64_core` (cut, IW = 4, 6 ns) gives:

| lane mapping | LUTs | FFs | cycles against full rotation |
|---|--:|--:|--:|
| full rotation (4 positions) | 131,292 | 35,742 | |
| rotation by 0 or 2 | 131,259 | 35,657 | +0.45% |
| none | 130,511 | 35,475 | +1.08% (AES +5.3%) |

The whole rotation is 781 LUTs and 267 FFs, 0.6% of the core, and rotation is on none of the worst paths. The
worst path is the FMA's `sh1` reset from `f_insn` with rotation, and a front-end queue write without it.
The difference in slack between the three runs (−0.571 to −0.748 ns) depends on where the placer put
those paths. Rotation by 0 or 2 replaces each 4:1 mux with a 2:1 mux, and saves 33 LUTs: a 4:1 mux is
one 6-input LUT per bit, and so is a 2:1 mux.

Tommy's alternative pairs the hottest slot with the coldest: the order is identity, or reversed
(s0↔s3, s1↔s2). That pairing balances the lanes at 52/48, against rotation by 2's 57/43. Its cycle
cost is *estimated* at 0.1-0.15% over full rotation: scaled from the other two mappings' cost by how
far each leaves its busiest lane above 25%. It was not built. A reversed row cannot keep program order
in the ROB tag {row, wrap, column}, so it needs either the tag re-encoded or the steering decoupled
from the ROB column. Full rotation is cheaper than either.

### The POR's store in RTL (2026-12-11)

`core/ts_store.v` is now the POR's store: the read and fill sides, and the delivery to dispatch. The
core does not instantiate it yet. Its design:

- **Geometry.** 8 K sets × 2 ways of 576-bit rows in 32 URAM288s. A trace is keyed by its start
  address A (VA[38:1]) and a 19-bit context: ASID, privilege, and FS and VS off.
- **Set and tag.** The set is A's low 26 bits folded in half, and the tag is A[37:13]. The pair gives A
  back, so a hit is exact.
- **A row.** Eight 62-bit uops, then n − 1, a stop bit, and both successors' A: 576 bits exactly.
  Stop marks a trace that ends in an indirect jump, a trap or a serialising instruction; the core
  redirects after it.
- **The next-row loop.** `pred[row]` is a block RAM read in one cycle; its address register is the
  loop's own register. It predicts the next row, and with it the way.
- **The confirm, the tags read in sequence.** When a row arrives, the direction predictor picks its
  successor's A, and the tags are looked up for that A. A cycle later, the next row is checked against
  the answer. A mismatch restarts at the lookup's row and trains `pred`; a miss stops the store and
  reports the address. The confirm alone keeps delivery correct: a bench variant that never squashes
  rows in flight still passes, and only gets slower.
- **Delivery.** An 8-row FIFO; dispatch takes uops 0-3 of a row, then 4-7.
- **Fill.** The fill side writes the row for the last miss, its tag and LRU bit, and trains its
  predecessor's prediction. The next redirect, with `redir_link`, trains the filled row's own.

**The bench** (`core/run-ts-tb.sh`, 4 s) walks a random graph of 80 traces crowded into 20 sets. It
checks every half row delivered against an oracle: 200,000 traces, 3,234 misses served as the core
will serve them (drain, fill, deliver from the fill side, redirect with the link), and 7,183 redirects.
Each random redirect changes every branch direction, so the predictions go stale: 6,850 restarts. Four
of six injected bugs fail it. The two that pass are a tag's valid bit ignored (the bench never
invalidates a way) and the squash of rows in flight, which is redundant with the confirm.

**Out of context** (`make ooc MODULE=ts_store GENERICS="RL=3"`, 6 ns):

| resource | used |
|---|--:|
| LUTs | 681: 372 logic, 309 LUTRAM (the FIFO) |
| FFs | 1,471: the confirm stage's row, the URAM read pipeline |
| block RAM | 27.5 RAMB36: two tag ways (8 K × 45), `pred` (16 K × 15), LRU |
| URAM288 | 32 |
| worst slack | **+0.878 ns** |

The worst path is a tag RAM (8 K deep: seven cascaded RAMB36) → the tag compare → the LRU write
enable.

**The fill side** is `core/ts_fill.v`:
- **Fetch.** It builds one instruction a cycle from two 64-byte lines. A line goes to the slot its
  parity names, so `pc[5:0]` indexes the pair directly, and a 32-bit instruction may straddle the two.
- **Decode.** One decode slot, `smolrv64_dslot`.
- **The row.** Each uop is written into its slot in place. The row goes out the cycle after its last
  uop, one idle cycle a trace.
- **Ends and successors.** A trace ends as the store's rows require, and the fill goes on to the
  successor the predictor picked.

`core/run-tsfill-tb.sh` (7 s) checks 100,000 rows of a random program against an oracle. The program
mixes addi, c.addi, beq, jal and jalr, straddles lines and crosses a page. All five injected bugs fail
it.

Out of context: **1,844 LUTs**, 1,703 FFs, **+0.058 ns**. The worst path runs from `pc` through the
line pair, the decode and the immediate to the target adder (24 levels). It is not in a loop, so a
register can split it if the full design needs one. The hierarchical run splits its 1,605 LUTs into the
decode slot's 658 and 947 of fetch, adders and control. A first version took 2,272 LUTs: it swapped
the line pair with a 1,024-bit mux and inserted each uop into the row with a 496-bit mux.

**The area account against M1** (option A; LUTs):

| | LUTs |
|---|--:|
| removed: `u_fetch`, `u_ring`, 4 × `u_ds`, `u_q` (M1) | −8,171 |
| the store: its loop, confirm and delivery FIFO | +681 |
| the fill side: fetch, one decode slot, row assembly | +1,844 |
| **net** | **−5,646 (4.3% of the core)** |

Not yet counted: what connects the store to the core. That is the dispatch side's reading of
`u_uops`, the predictor's port for `dir`, the fill's line port to the L2, and the frontend's remaining
control, which today's `fe` holds (M1's uncounted 2,536 LUTs).

The block RAM moves rather than grows: the store's 27.5 RAMB36 against the I$'s 34, if the fill fetches
from the L2.

## Integration (2026-12-12)

Tommy, 12-12: integrate, to measure what the store does to performance. Three stages, each one
measured on its own:

1. **The store feeds the fetch register.** `ts_store`, `ts_fill` and a row predictor take the
   place of `u_fetch`, `u_ring` and `u_bp`; everything from the fetch register (`fb`) on stays: the
   cracker, the queue, the slot decoders, dispatch. The fill still reads through the iMMU and the I$,
   so translation, permissions and fetch faults stay as they are. Built under `SMOLRV64_TS`, so one
   tree measures both. This stage answers the performance question.
2. **Rows to the IR.** Option A's area: the uop carries the expanded instruction and `gc`, and
   `u_ds` and `u_q` go.
3. **The fill reads the L2.** The I$ goes; `sfence.vma` stops emptying the store (the recorded PA
   is checked against the iTLB); `fence.i` empties it only if code was written.

### What the core requires of the frontend

- **The predict details** are `{rsp, ghr, yhit, yctr, yidx, way, hit, ctr}` (32 bits). `rsp` and
  `ghr` are the state before the instruction. On a mispredict the core restores
  `rsp + rsp_step(call/return)` and, if the instruction was taken, `phist_step(ghr, last halfword)`.
  On a head redirect (a trap, an xret, `fence.i`, a CSR write that redirects) it restores the retired
  RAS pointer and a history of 0. `weak_cond` reads `hit` and the counters, to hold page walks and I$
  fills behind a weakly predicted branch. Training gets the details back without `rsp` and `ghr`.
- **The exec check** compares each CTI's actual next PC with its predicted one (`pk`: 0 fall-through,
  1 the bundle's target, 2 this PC). Nothing checks other instructions, so the stream between two
  CTIs must be sequential. A JAL whose predicted next PC is not its target is a decode redirect; a
  trace ends at every JAL with its target as the successor, so that never happens.
- **The core redirects after** every trap, xret, `fence.i`, `sfence.vma`, `satp` write, a write that
  changes FS, VS, MPRV, MPP, SUM or MXR, and a few context CSRs (`csr_file.v` `redir_valid`). Other
  CSR writes do not redirect. **So no trace needs to stop:** a trace ends at a serialising or CSR
  instruction and continues at its fall-through, and the core's redirect corrects it when it must.
- **`imem_freeze`** covers `fence.i` (the I$'s invalidation), `sfence.vma`, a `satp` write and a
  change of the translating regime. A privilege change alone does not freeze.
- **The interrupt pseudo-op** is slot 0 alone, `0x7F00_0073`, at the next instruction's PC, `pk` = 2;
  `irq_taken` is its push. **The fetch-fault op** is slot 0 with no valid slots, at the faulting
  instruction's PC (`fault_hi` when the fault is its second halfword's).

### Stage 1's design

- **The key** is {A, privilege, FS off, VS off, an 8-bit epoch}. A freeze bumps the epoch and kills
  the fill; when the epoch wraps, a walker clears the tags (8 K cycles, once per 256 freezes).
- **A row names its own start.** The not-taken successor is the last instruction's fall-through,
  which the row gives, so its 38 bits hold the row's own A instead: a row's branch address is known
  from the row alone. The stop bit goes: the row's last instruction says what it is.
- **The row predictor** (`ts_pred`) predicts each row's last instruction, keyed by its last
  halfword's address as the core trains it:
  - a conditional branch: the bimodal counters (4 K × 2) and the YAGS corrector (2 K, 8-bit tags,
    indexed by the address and the history);
  - a return: the RAS (8 deep); a call pushes its fall-through;
  - any other `jalr`: an indirect-target table (512, trained by resolves);
  - a JAL: its target.
  
  The history steps by `phist_step` at each row predicted to end in a taken transfer. The tables are
  read the cycle before the row arrives: the row's last halfword comes from the URAM a cycle earlier
  than the store uses it (one more pipeline stage), and the history in the read address is the
  previous row's outcome, computed that same cycle. A row squashed at the confirm restores the state
  from before it.
- **Branches inside a trace** keep the direction the fill gave them (not taken). The predict details
  of such a branch carry its row instead of corrector fields (`hit` = 0, so it is never weak). When one
  resolves taken and the bimodal counter, trained, now says taken, the row's tag is cleared and the
  next visit rebuilds the trace, ending at that branch.
- **A miss** starts the fill at the missing A. The fill builds one row, the store writes it and looks
  the address up again, and the row is delivered from the store. The fill reads 16-byte chunks
  through the iMMU and the I$, one request at a time, and uses the bimodal counters for the branches
  it puts inside a trace. A fault ends the row before the faulting instruction; a fault at a row's
  first instruction is delivered as the fault op, and the store waits for the trap's redirect.
- **The uop** stores the raw instruction (30 bits, or 16 for RVC), its RVC bit and its page offset:
  stage 1 keeps the slot decoders, which expand and decode it.
