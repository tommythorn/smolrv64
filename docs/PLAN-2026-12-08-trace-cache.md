# A predecoded trace store in half the UltraRAM (scope, 2026-12-08)

Status: scoping. Nothing here is built or measured yet; every number marked *estimate* is
arithmetic from the current RTL, and the measurements in "What decides it" settle them.

## The idea

The frontend stops decoding on the hot path. A **miss path** builds traces one instruction at
a time: fetch, expand, decode, (fuse), append. The hot path reads already aligned, expanded and
decoded uops from a **trace store** and hands them to rename. The structure is Simmerv's:

- the uops live in a **circular buffer**, allocated at a pointer `A` that wraps, with an
  **epoch** `E` bumped at each wrap;
- **two hash tables** (one direct-mapped, one skewed) map a trace's start key to its position
  and the epoch it was written in. An entry is live if `(e == E && pos < A) || (e == E-1 && pos >= A)`;
- a **slow walker** clears dead entries before the epoch wraps far enough to alias.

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
1,048,576 bits) for the hash tables (*estimate*: 2 × 8 K entries × ~80 bits ≈ 36 BRAM36) and takes
the first-level iTLB and the I$ tags off the hot path: translation and permission are checked once,
at fill. Whether trace misses are rare enough to pay the extra latency per fill is M3's answer.

## One ring first; a second ring for hot traces later

The ring is what avoids fragmentation: traces are packed end to end at any length, so the only
waste is the tail where a trace does not fit before the wrap. Nothing in the ring is ever kept past
the pointer. Keeping a trace there would bring fragmentation back and make the allocator search for
free space.

A pure ring is FIFO replacement, so a hot trace dies when the pointer comes round. **Later**, once
one ring works, there are **two rings, fast and slow** (Tommy's generational scheme). A trace
about to be overwritten in the fast ring that has been used more than once is copied (promoted)
to the slow ring. The slow ring keeps no survivors of its own: it is a plain FIFO too. A trace's use
count lives beside its hash entry. M3 measures the one-ring hit rate first, then the two-ring gain.

## The hard parts

- **URAM latency vs the fetch loop.** A row read takes 3-5 cycles, so the next row cannot depend on
  the data the current read returns. The steady state needs a **next-row predictor** with a 1-cycle loop,
  keyed by the current row, whose answer the trace store's data confirms later (a trace cache's
  next-trace predictor). The hash lookup (two dependent reads: table, then row) is only needed on a
  miss or a mispredict. The redirect penalty becomes predictor → URAM → rename, against today's
  I$ → ring/aligner → decode → queue: about the same if the decode stages really disappear (M4).
- **Decode depends on dynamic state.** `mstatus.FS`/`VS` Off makes an FP or vector op decode illegal,
  and the vector decode state (`vst`) carries `vtype`-derived cracking across instructions. Either
  those bits are part of a trace's key, or the checks move after the store, to rename. A trace may not
  span a `vset`.
- **Invalidation.** `fence.i`, `sfence.vma` and a `satp` write that changes the address space bump a
  generation. Hash entries carry it, and the walker scrubs old generations. The key is {VA, ASID,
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

`core/ts_store.v` (on this branch only, nothing instantiates it) is the store's read side alone:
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
