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
| **A, compact** | the expanded 32-bit word, RVC flag, PC offset, vector decode state and uop index, trace-end bits: fits 72 | 8 | 128 K uops | ring, aligner, `IW` pre-queue decoders |
| **B, decoded** | the record's static fields (`IR_RECW` without PCs, predict details and seq): ~190 bits (`IR_RECW` = 161 + 4 × `AREG_W` 7, less 25 if the vector state is not per uop), 144 only if squeezed | 3 (4 if 144) | 48-64 K uops | the above + the `IW` + 1 head decoders |

Either is far above the I$'s reach (128 KiB, about 40 K instructions with RVC). A is the safer first
step: it keeps the head decoders, but takes out the wide alignment and expansion, which is the
part with the long timing paths. B saves more and stores fused uops naturally.

### Then the I$ may go

The miss path could fill from the L2 directly (a line's first beat 8 cycles after the request),
with a line buffer, instead of from a 128 KiB I$. That frees its block RAM (data alone is
1,048,576 bits) for the hash tables (*estimate*: 2 × 8 K entries × ~80 bits ≈ 36 BRAM36) and takes
the first-level iTLB and the I$ tags off the hot path: translation and permission are checked once,
at fill. Whether trace misses are rare enough to pay the extra latency per fill is M3's answer.

## Keeping hot traces alive: second chance on the log, with no copy

A pure circular log is FIFO replacement: a hot trace dies when the pointer comes round. Two schemes:

1. **Skip (recommended first).** Each trace has a use bit (BRAM, set on a hit). When `A` reaches a
   trace whose bit is set, the allocator clears the bit, **rewrites that trace's hash entry to
   epoch `E`** (it is now behind `A`, so `E` is live) and jumps past it. Nothing is copied. A trace
   records which hash entry names it (a back pointer). The cost is fragmentation: a new trace that
   does not fit before the next kept one skips ahead, which wastes at most one trace's length per kept
   trace. Links (below) into a re-epoched trace go stale and fall back to the hash lookup, which
   still hits.
2. **Generational.** A nursery log (BRAM) for new traces and a tenured log (URAM). A trace used
   before the nursery overwrites it is copied to the tenured log on URAM's second port. This costs
   copy bandwidth and a second log; it is worth having only if M3 shows that skipping fragments
   badly.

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
| M3 | **does the store hold the footprint**: hit rate, fills per 1000 instructions, uops delivered per cycle with a 1-instruction-per-cycle fill, FIFO vs skip, options A vs B | a trace-driven model fed by the retired stream of the SimPoints, the boot and a rustc build | a day to write |
| M4 | **latency**: a 4-deep URAM cascade's read latency at 166.67 MHz in the column, the next-row predictor's loop, the redirect penalty against today's | OOC of the store + predictor | half a day |
| M5 | **fusion's upside**: fusable pairs per 1000 instructions over the same streams | the M3 model | with M3 |

Proceed to RTL if M1's removed column and M5's upside outweigh M2 and M3's cycle cost. Tommy sets
that threshold.
