# SmolRV64
![SmolRV64 running QHD X11, Quake, mp3s, ...](docs/images/desktop.jpg)

SmolRV64 is a 64-bit RISC-V application processor, written from scratch in Verilog, that
implements RVA23U64, boots stock Ubuntu 26.10 on a Kintex UltraScale+ FPGA at 166.67 MHz and
runs Geekbench on it.
It is a four-wide out-of-order machine with register renaming, a vector unit (VLEN 128), a decoupled fetch stream
over a virtually tagged 128 KiB instruction cache, a scheduler per lane, a load queue and a senior
store queue, non-blocking tagged loads into a non-blocking 128 KiB data cache, a tagged
four-deep FPU pipeline, a 2 MiB second-level cache in UltraRAM, and coherent DMA: every
device's line is cleaned or flushed in the caches before it moves. Every committed
instruction is checked in lockstep against an independent ISA model, and every non-trivial
change has to boot Ubuntu to a login prompt on the board with zero faults before it lands.

![Geekbench 5 single-core score over time](docs/images/gb5-progress.svg)

![Geekbench 5 single-core scores per subtest](docs/images/gb5-single-core.svg)

![Geekbench 6 single-core score over time](docs/images/gb6-progress.svg)

![Geekbench 6 single-core scores per subtest, geekbench_riscv64 against the core without V](docs/images/gb6-single-core.svg)

| | |
|---|---|
| Geekbench 5.4.1, board, 2026-12-28 | **21** single-core (Integer 25, Crypto 2, Floating Point 15), **21** multi-core ([every subtest](workloads/gb5/result-2026-12-28.md)), on the HDMI-XCKU5P (1 GiB); the last run counted by `perf stat`, [2026-12-15](workloads/gb5/result-2026-12-15.md), took the whole suite in 1 h 26 min at IPC 1.49 |
| Geekbench 6.7.1, board (4 GiB), 2027-01-01 | **15** single-core, **15** multi-core ([every subtest](workloads/gb6/result-2027-01-01.md)); a1403707 running `geekbench_riscv64`, the build without vector kernels, in 12 h 36 min at IPC 0.58; the vector build, `geekbench_rv64gcv`, scores 13 single-core on the same bitstream ([2026-12-30](workloads/gb6/result-2026-12-30.md)) |
| Geekbench 7.0.0, board (4 GiB), 2026-12-29 | **12** single-core, **10** multi-core ([every subtest](workloads/gb7/result-2026-12-29.md)); a1403707, the RISC-V preview's `rvv zvkb` build |
| Memory, board, 2026-12-15 | a dependent load **3.1** cycles from the D$, **21.2** from the L2, 43.0 from DRAM with a second-level dTLB lookup (74.0 with a page walk); sequential reads 7.73 bytes a cycle in the D$, 3.71 from the L2, 3.38 from DRAM, writes 7.89, 5.71 and 5.04 (`tools/board/membench/summary.sh`, beside every Geekbench run) |
| Dhrystone 2.1, the RTL in lockstep simulation, 2026-10-31 | **3.09** DMIPS/MHz: 184.2 cycles a run, DMIPS being runs a second over 1757 (riscv-tests' Dhrystone at `-O2` with the full `-march`; `make run B=dhrystone` in [workloads/rvbench](workloads/rvbench)); with an ideal frontend 3.58 (159.0 cycles, `make ideal B=dhrystone`): the frontend at 86% of ideal |
| CoreMark 1.0, the RTL in lockstep simulation, 2026-10-31 | **5.51** CoreMark/MHz: 181,341 cycles an iteration, the standard 2K performance run's CRCs (`-O2` with the full `-march`; `make run B=coremark`); with an ideal frontend 6.96 (143,756 cycles): 79% |
| `sha256sum` of a 30 MB file, board, 2026-11-07 | IPC 3.07 to 3.10 over three runs, 23 cycles per byte (`perf stat` on a tmpfs file; 1.56 to 1.63 and 43 on 2026-09-25) |
| Clock | 166.67 MHz on the XCKU5P (a 6.000 ns cycle), closed four-wide; DDR4 at 333 MHz |
| ISA | RVA23U64: RV64IMAFDCV, VLEN 128, with Zvbb, Zvfhmin and Zvkt and RVA23's scalar extensions (the device tree's `riscv,isa` lists them all) |
| Software | OpenSBI and mainline Linux; Ubuntu 26.10, built for RVA23, boots over an NFS root through the core's own virtio-net, and so does 25.04 |

**Why three bars are so short.** Gaussian Blur, Structure from Motion and Machine Learning
score 2, 4 and 1. They are SIMD-shaped kernels: Machine Learning executes about six billion
scalar instructions per image, where Geekbench's reference machine uses SIMD. Its hot loop, a
naive SGEMM, walks a column of a matrix at a 2048- or 4096-byte stride, which puts every
element of a column in one set of the data cache, whose 32 ways hold 32 of them; the
2048-entry dTLB keeps the walk out of the page walker. These scores predate the vector unit.

## Why it is interesting

**A real out-of-order core sized for an FPGA.** SmolRV64 is what an R10000-style machine
looks like when every structure is chosen by what a Kintex LUT, LUTRAM or block RAM does well
([the specification](docs/SmolRV64-Spec.md) is the normative description, and every number below
is read off the RTL or measured with the workload named):

- **Four-wide dispatch and retire behind a trace store.** The frontend delivers predecoded
  traces, single-entry and multiple-exit runs of up to eight instructions that go on through
  jumps and strongly taken branches and end at calls and returns, from 16 K rows in half the
  part's UltraRAMs, a row a cycle, steered by a next-row loop in block RAM; a miss builds the
  trace an instruction a cycle through the instruction cache. Up to four RVC or 32-bit
  instructions a cycle go from it into a 16-entry decoupling queue; up to four are
  renamed and dispatched a cycle, consecutive instructions to consecutive lanes (the lanes
  rotate, so each takes every fourth with no steering), and up to four retire.
- **A status-only reorder buffer.** 64 rows of four, of which 232 entries are live at once
  (the 9-bit sequence number that orders restarts bounds the window), 25 bits each: the
  destination and its new and previous mappings -- no values, no PCs, no operands. A second,
  *irrevocable* pointer walks ahead of the head over completed entries and commits stores
  early, so a store never holds retirement for the cache's write. A mispredict recovers from
  its resolve: a walk from the tail back to the branch restores each dead entry's previous
  mapping and returns its register, and a kill by age drops the dead ops everywhere at once
  while fetch restarts; a branch that reaches the head first squashes there.
- **A physical register file sharded by writer.** Six shards of 64 registers, one write port
  each: one per lane, written by that lane's write register alone (its ALU and multiply
  results, and every load, divide, CSR and FP integer result it lands), and two for FP (the FP
  loads', the FP stage's). Duplication buys read ports, nine per integer shard; sharding by
  writer is what buys write ports.
- **A scheduler per lane, no age matrix.** Four integer schedulers of ten entries, one per lane,
  and an eight-entry FP scheduler behind an eight-entry FIFO. Each selects by fixed priority
  with wake-at-select, so a dependent issues the cycle after its producer, and an op's operand
  bypass is its scheduler's registered wake match, so the execute cycle compares no tag. An
  address generator may issue on a load's data-cache lookup before it answers: a load's result
  used as an address is three cycles away, any other use four. Entries hold only physical
  register tags and ready bits; the execute payload sits in a separate LUTRAM indexed by
  scheduler entry, never by ROB slot.
- **Rename with a map copy per lane.** A speculative map in one copy per rename slot (a register
  names the copy that holds its newest mapping) and a committed map, per-shard free lists with a
  speculative and a committed head; the walk restores the map after a mispredict, and after a
  squash at the head a sweep rewrites the registers renamed since from the committed map.
- **Loads that leave the pipeline.** Loads and stores generate their address in their lane and
  reach memory through a 16-entry load queue and a 32-entry store queue; stage M takes them in
  the order their addresses arrive and starts a load's access in the same cycle when no older
  store is in its way. A store that holds every byte of a younger load forwards them; a load
  may go ahead of older stores whose addresses are unknown unless a 256-entry table of 2-bit
  counters says it has collided before. Up to 16 loads are in flight to the data cache at once,
  matched by the load-queue tag they carry. The store queue is senior to retirement: a
  committed store's ROB slot retires while its bytes drain behind it, and a redirect flushes
  only the uncommitted tail.
- **System operations at the head, from flops.** CSR accesses, fences and the traps decided
  at dispatch (illegal instructions, fetch faults) wait in a one-entry system queue and fire
  when they reach the ROB head, from registers, so none of them sits in the memory stage's
  completion path; the memory stage holds only loads, stores, AMOs and cache operations.
  Each lane multiplies in three cycles; divides run in their own stage and land by tag.
- **A tagged, four-deep FPU of its own.** `fp_fma` (the FMA group and every conversion, one
  datapath, 6 cycles) and `fp_divsqrt` (a shared digit recurrence) with four operations in
  flight, results returned by tag and out of order, and its own scheduler and execute stage, so FP
  arithmetic never enters the memory stage and cannot block it; FP operations issue out of
  order among themselves.
- **Prediction at the trace's end.** A 4096-entry bimodal table, a 2048-entry YAGS corrector
  indexed by an 11-bit path history carried with each instruction, an 8-entry return stack and
  a 512-entry indirect-target table predict each row's last instruction, keyed by its last
  halfword; a branch inside a trace takes its bimodal counter's saturated direction, and a row
  whose inside branch leaves saturation is dropped and rebuilt. A 32-entry training queue
  trains each prediction once it can no longer be squashed.
- **Caches built from what the part has.** A 128 KiB two-way instruction cache that is
  virtually indexed and hits on its virtual tag and an epoch, reconciling by physical tag
  only on a miss, so a hit needs no translation; it reads a 16-byte pair every cycle, stores
  probe it, so `fence.i` keeps it unless a device has written memory since, and its 64-byte
  lines sit in even/odd 64-bit block-RAM banks. A 128 KiB, 32-way write-back data cache, its
  set inside the page offset so no line can have a synonym, that never blocks on a miss: two
  lookups a cycle, one for a load, answered by tag two cycles later, and one for a committed
  store, which writes its bytes into the one block RAM that holds them or merges them into its
  line's fill; a store queue that takes a store every cycle; eight miss registers whose merge
  buffers let loads and stores join a line in flight; hits under misses; two write-back lines;
  and a waiter table that replays each blocked requester, round robin, when what it waits on
  frees. A not-recently-used bit per line picks the way to fill. Its data lies diagonally over
  32 block RAMs, so a load reads one 64-bit word of each and a dirty line comes out whole in
  one cycle. Page-table walks read through the data cache, so a walk always sees dirty
  page-table entries.
- **A 1 MiB L2 in the core's clock.** Half of the part's UltraRAMs (the trace store has the
  other half), 8 ways of 2048 sets,
  between both caches and DRAM: a load that misses the data cache and hits the L2 takes 21
  cycles where DRAM takes 34. Misses do not block it (eight in flight, their lines passed up
  beat by beat as they arrive), write-backs land in it, and a DMA master's line is cleaned or
  flushed in it after the data cache.
- **Virtual memory as Linux expects it.** Sv39 with hardware page-table walkers, a
  64-entry dTLB and iTLB, each backed by a second level (2048 and 512 entries: 8 MiB and 2 MiB
  of reach), superpages, Ssvnapot leaves, Svpbmt non-cacheable mappings plus Zicbom
  and Zicboz cache-management operations. Misaligned loads and stores are handled in hardware,
  including across cache lines. Every physical address the core holds is 33 bits, the
  top of its 4 GiB DRAM window, and wider for a larger one: the MMUs range-check every resolved
  physical address and fault rather than drop the access.
- **Interrupts through the trap path.** An external or timer interrupt is injected as a
  pseudo-op that traps in stage M, so traps, faults and interrupts share one precise
  mechanism; a pending interrupt waits out a page-straddling fetch rather than abandoning
  it.

**An SoC that runs the real thing.** CLINT, PLIC, an NS16550A UART hardwired to 3 Mb/s (2 Mb/s on the HDMI-XCKU5P) with a 4 KiB receive FIFO,
virtio-blk backed by an SD card over SPI, virtio-net over RGMII with an eight-slot receive
ring and word-wide DMA, a virtio keyboard and mouse fed by USB devices through a Pico (see
[Virtio devices](#virtio-devices)), a 256 KiB boot SRAM holding a ROM monitor that boots over TFTP or from the
SD card or takes an XMODEM upload and has a memory-integrity command set and a DRAM test, the L2, and one 512-bit line port into DDR4 (2 GiB, or 4 GiB on a board with 16 Gb
parts) with a hardware latency monitor on it, through our own DDR4 controller on the DDR4 IP's physical layer. Ubuntu boots to `login:` over an NFS root; the board has run for days at a
time.

**Verification that is part of the design.**

- **Lockstep cosimulation against [Simmerv](https://github.com/tommythorn/simmerv).** A DPI
  bridge hands every retiring instruction to the ISA model and compares PC, destination,
  value, privilege, traps and memory effects. It runs the tiny128 Linux boot (300 million
  cycles is the required length), the Geekbench image's kernel boot (over 400 million),
  a glibc userspace harness (ld.so, dash, coreutils, four iterations of a checksum), and
  systemd's own loader through 20 shared libraries, because the small boot never runs that
  code.
- **206 always-on invariants.** Every "this cannot happen" in the RTL is a `$fatal`, never
  an `ifdef`: tagged responses matched to their requester, a load never starting while the
  live alias check holds it, the scheduler's payload compared against the pipeline every
  cycle, the two ROB pointers never crossing, nothing that changes memory started off the
  ROB head. Detection latency, not defect rate, is what costs days.
- **The same invariants on the board.** An integrity log latches the caches', the LSU's and
  the frontend's invariants into sticky hardware bits, with the first one's cycle; Linux
  reads it back after every board run, and a nonzero log fails the gate however clean the
  console looked.
- **Random programs in lockstep.** `workloads/memrand` generates random streams of loads,
  stores, AMOs, LR/SC, FP, CBOs, fences, page remaps over aliased mappings and wrong-path
  memory operations, with a DMA agent interrupting through the PLIC, and judges every load
  and store byte against the ISA model.
- **A lint gate with teeth.** Width truncation, incomplete case, latches, combinational
  loops, undriven and multiply-driven nets, missing pins: all errors, with waivers that must
  name a file. The generated perf-event file and the device tree's timebase are checked in
  the same gate.
- **Unit benches** for the data cache (random loads, stores, walks, uncached accesses and
  CBOs with synonyms and remaps against a golden memory: 120 runs over in-order and
  reordering memory and five latency shapes), the
  instruction cache (random remaps and fence.i against a byte image), the load and store
  queues together (85 directed checks plus a constrained-random program-order model), the
  scheduler, the CBO-behind-stores hang, the virtio-net DMA at every alignment and the
  Ethernet receive engine across two clocks; 240 riscv-tests under Verilator with the real
  FPU.
- **Netlist and RAM checks.** The post-synthesis netlist boots the ROM monitor under xsim
  before a bitstream is built, and a manifest of arrays that must infer as RAM fails the
  build if one comes back as flops. Vivado can fold a RAM read port to zero in a netlist
  that every RTL simulation passes; these checks catch it in minutes.
- **The board is the last gate.** `tools/gate.sh` builds at the shipping configuration,
  programs the board, boots Ubuntu and passes only on `login:` with zero kernel or
  userspace faults; the evidence is banked per commit.
- **The rules are written down.** [docs/rtl-rules.md](docs/rtl-rules.md) derives every
  rule from the project's own defect record, with the commit that paid for it.

**Observability on hardware.** 49 performance events through 13 `mhpmcounter`s, exposed to
Linux `perf` by a generated event file. Sscofpmf's overflow interrupt and privilege filters
make every counter a sampling source, so `perf record -g` profiles on the board. One classifier charges every cycle to exactly one of
dispatching, bad speculation, front-end or back-end, with the back-end split into memory,
ROB full and a full scheduler or queue, and the front-end's latency cycles apart; the
events count it, so a `perf stat` run is a Top-Down report that closes to the cycle count.
The simulator prints the same classifier's finer causes. The same counters, sampled every
10 s across a Geekbench run, give a breakdown per subtest.

## Virtio devices

All I/O beyond the console UART is virtio-mmio (transport version 2, not legacy). Each device
has its own 4 KiB page in the memory controller's 333 MHz domain and its own PLIC source.
Its DMA master snoops every line before it moves it -- cleaned in the data cache and the L2 for
a read, flushed for a write -- so the device tree marks every device `dma-coherent`. Every device offers `VIRTIO_F_VERSION_1` and `VIRTIO_F_ACCESS_PLATFORM`.

| Device | Address | PLIC source | Queues | Backend |
|---|---|---|---|---|
| virtio-blk (ID 2) | `0x1000_2000` | 11 | one, 64 entries | an SD card over SPI at 23.8 MHz |
| virtio-net (ID 1) | `0x1000_3000` | 12 | receive and transmit, 256 entries each | an RTL8211F gigabit PHY over RGMII |
| virtio-input (ID 18) | `0x1000_4000` | 4 | eventq and statusq, 64 entries each | USB keyboards and mice through a Pico, and the UART |

**virtio-blk** (`src/virtio_blk.v`) walks Linux's three-descriptor request (header, data,
status). It moves the data one 512-byte sector at a time between the guest's buffer and the
card. The data segment must be one descriptor, 8-byte aligned and a whole number of sectors,
which Linux's block layer always provides. The capacity comes from the card's CSD; with no card
in the slot it is 0, and every request is answered with an I/O error rather than held. The SPI
clock divider is writable at `0x1000_1100`, and a debug word at `0x1000_2F00` reads the
capacity, the backend's state, or the last read's R1 and timeout.

**virtio-net** (`src/virtio_net.v`, `src/eth_*.v`) offers one feature, `VIRTIO_NET_F_MAC`: the
board's MAC, `02:53` and 32 bits folded from the FPGA's factory device DNA, so each board keeps
one address across boots, in Linux and in the monitor alike. Received frames wait in an
eight-slot ring, which absorbs a back-to-back gigabit burst, and both directions DMA 8-byte
words. Ubuntu's NFS root runs through it.

**virtio-input** (`src/virtio_input.v`) is one device that is both keyboard and mouse:
- **Config space:** every key code 1-255, `BTN_LEFT` through `BTN_EXTRA`, and `REL_X`,
  `REL_Y` and `REL_WHEEL`. It also offers `EV_REP`, so the guest autorepeats.
- **Event sources:**
  - The HID line comes from a Raspberry Pi Pico running [tools/hid-bridge](tools/hid-bridge).
    The Pico is the USB host for any number of keyboards and mice and sends finished Linux input
    events at 1 Mb/s on header J1 pin 4. The bridge's README has the wiring and the line format.
  - The serial console is the second source, once key[1] steers UART RX to the keyboard. Its
    bytes, including xterm escape sequences, are translated into key presses.
- **Delivery:** events are delivered only while the driver runs, and up to 64 wait for a
  posted buffer. A full queue and a malformed frame are counted at `0x1000_4F00` and
  `0x1000_4F04`, never lost silently.

## Performance

Geekbench 5 on the board is the target metric: the scores above, with every subtest's rate
in [workloads/gb5/result-2026-12-28.md](workloads/gb5/result-2026-12-28.md). The whole-run
IPC from `perf stat` is the number comparable across builds, and the subtest rates are what
the scores follow.

Geekbench 6.7.1 on a1403707 (2027-01-01, the 4 GiB board): 15 single-core, 15 multi-core with
`geekbench_riscv64`, every subtest's rate in [workloads/gb6/result-2027-01-01.md](workloads/gb6/result-2027-01-01.md).
On the same bitstream the vector build, `geekbench_rv64gcv`, scores 13
([workloads/gb6/result-2026-12-30.md](workloads/gb6/result-2026-12-30.md)): its vector kernels run
Object Remover at 41% of the scalar code's rate, Ray Tracer at 49%, PDF Renderer at 83% and HDR at
88%, and the whole suite takes 15.8% more cycles for 23.5% fewer instructions, with 37% of its
cycles on the vector unit (31% even in the scalar build, through glibc 2.44's RVV string and memory
functions). Against the core without V, 2ed18026 (10 single-core,
[workloads/gb6/result-2026-10-16.md](workloads/gb6/result-2026-10-16.md)), twelve subtests score
higher, Clang 30 to 47, Navigation 48 to 63 and Photo Library 3 to 11 among them; Horizon Detection,
Photo Filter and Structure from Motion score lower.

Geekbench 7.0.0 on a1403707 (2026-12-29, the 4 GiB board): 12 single-core, 10 multi-core, with
every subtest's rate in [workloads/gb7/result-2026-12-29.md](workloads/gb7/result-2026-12-29.md).
Against 11c639ff's run of 2026-12-07 nine subtests score higher and none lower, Clang most (34 to
42); its floating-point subtests wait on the vector unit for a quarter to a half of their cycles.

The plans behind the design, with every item justified by a measurement on this core,
are [docs/PLAN-2026-09-05-ipc.md](docs/PLAN-2026-09-05-ipc.md),
[docs/PLAN-2026-09-24-frontend-stage4.md](docs/PLAN-2026-09-24-frontend-stage4.md) (the fetch ring, the
`-DSMOLRV64_FRING` build) and [docs/PLAN-2026-12-08-trace-cache.md](docs/PLAN-2026-12-08-trace-cache.md)
(the trace store); the
direction from here, four uniform execution lanes behind a front end that never stalls past
its fetch queue, is [docs/PLAN-2026-10-01-uniform-lanes.md](docs/PLAN-2026-10-01-uniform-lanes.md).
SPEC results will be added as they are run.

## Running it on a board

Each [release](https://github.com/tommythorn/smolrv64/releases) holds what a board needs to boot
Ubuntu 26.10:

| File | Contents |
|---|---|
| `smolrv64-rk-xcku5p.bit`, `smolrv64-hdmi-xcku5p.bit` | The FPGA image, with the ROM monitor, for the RK-XCKU5P-F v1.2 (2 GiB) and the HDMI-XCKU5P (1 GiB) |
| `fw_payload.bin` | OpenSBI and Linux, the same for both boards |
| `rk-xcku5p-sd.dtb`, `hdmi-xcku5p-sd.dtb` | The device tree with the root file system on the SD card |
| `rk-xcku5p-nfs.dtb`, `hdmi-xcku5p-nfs.dtb` | The device tree with the root file system over NFS |
| `hid-bridge-pico.uf2`, `hid-bridge-pico_w.uf2` | The firmware that makes a Pico or a Pico W the board's USB keyboard and mouse host |
| `nfs-root.sh`, `MANIFEST.txt`, `SHA256SUMS` | The NFS root's setup, what each file was built from, the checksums |

You also need:

- **Ubuntu 26.10's riscv64 server image:**
  [ubuntu-26.10-preinstalled-server-riscv64.img.xz](https://cdimage.ubuntu.com/releases/26.10/release/ubuntu-26.10-preinstalled-server-riscv64.img.xz)
  (1.4 GB; SHA-256 `ea14d57f67d6e3226acb38d93cf9811046a8699e4ed72aa3375343f31d7ea9c6`). It is used
  as it is: the payload carries its own kernel.
- **[openFPGALoader](https://github.com/trabucayre/openFPGALoader)** to load the bitstream over
  JTAG, on any OS: `openFPGALoader -c ft2232 smolrv64-rk-xcku5p.bit` on the RK-XCKU5P-F, whose JTAG
  cable is an FT2232, or `openFPGALoader -c digilent_hs2 smolrv64-hdmi-xcku5p.bit` on the
  HDMI-XCKU5P (`--ftdi-serial` picks one of several cables). The load lasts until the next power
  cycle.
- **Vivado**, only to keep the bitstream across power cycles: from this repository,
  `make -C platforms/rk-xcku5p-f-v1.2 flash BIT=smolrv64-rk-xcku5p.bit` writes it into the board's
  configuration flash (`platforms/hdmi-xcku5p` for the other board; `XILINX=` names where Vivado
  is installed when it is not `~/Xilinx`). The free ML Standard edition covers the XCKU5P.
- **A serial console**, 8N1: on the RK-XCKU5P-F the JTAG cable's second port at 3 Mb/s, on
  the HDMI-XCKU5P the CP2105's first port at 2 Mb/s (`screen /dev/ttyUSB1 3000000`, say).
  The monitor's prompt also appears on the screen (VGA on the RK-XCKU5P-F's 40-pin header, HDMI on
  the other). Linux's console is the screen; the serial line gets the kernel's messages and a login
  of its own.

Once the bitstream is loaded, the monitor waits at its prompt:

```
smolrv64 monitor  rtl=bddd926b fw=0020261115210850 err=0000000000000000
go: boot over TFTP (or key[0]); B: from the SD card; ? for help
>
```

Either way, the first boot runs cloud-init, which creates the user `ubuntu` with the password
`ubuntu`; the first login asks for a new one.

### SD card: the easiest

1. Write the image to an SD card of 8 GB or more:
   ```
   xzcat ubuntu-26.10-preinstalled-server-riscv64.img.xz | sudo dd of=/dev/sdX bs=4M conv=fsync status=progress
   ```
2. Put the payload and the board's SD device tree into `/smolrv64` on the card's EFI System
   Partition, partition 15 (labelled `UEFI`, 100 MB free):
   ```
   sudo blockdev --rereadpt /dev/sdX                       # the card's new partition table
   sudo mount /dev/sdX15 /mnt
   sudo mkdir /mnt/smolrv64
   sudo cp fw_payload.bin /mnt/smolrv64/
   sudo cp rk-xcku5p-sd.dtb /mnt/smolrv64/smolrv64.dtb     # hdmi-xcku5p-sd.dtb on the HDMI-XCKU5P
   sudo umount /mnt
   ```
3. Put the card in the board and type `B` and Enter at the prompt. The monitor loads the two files
   from the card and starts Linux, whose root is the card's first partition. On the first boot,
   cloud-init also grows that partition to fill the card.

### NFS root and TFTP: the best

The board loads the payload over TFTP and mounts its root file system over NFS from a Linux server
on its network. That is faster than the SD card, an SPI link at 23.8 MHz that moves at most
3 MB/s, and the board's files are the server's.

1. **TFTP.** Install a TFTP server (`tftpd-hpa` serves `/srv/tftp`) and put the payload and the
   board's NFS device tree where a bare `go` looks: the top directory for the RK-XCKU5P-F, `hdmi/`
   for the HDMI-XCKU5P (`go <dir>` names any other):
   ```
   cp fw_payload.bin /srv/tftp/
   cp rk-xcku5p-nfs.dtb /srv/tftp/smolrv64.dtb
   ```
2. **The NFS root.** Install an NFS server (`nfs-kernel-server`), make the root from the image with
   `nfs-root.sh`, which copies its root partition and takes the SD card's mounts out of its
   `/etc/fstab`, and export it. The device tree mounts `/srv/smolrv64`:
   ```
   sudo ./nfs-root.sh ubuntu-26.10-preinstalled-server-riscv64.img.xz /srv/smolrv64
   echo '/srv/smolrv64 192.168.1.0/24(rw,sync,no_root_squash,no_subtree_check)' | sudo tee -a /etc/exports
   sudo exportfs -ra
   ```
   One root serves one board: two boards booting the same root corrupt it.
3. **The server's address.** The board takes its address by DHCP, and both the monitor's TFTP and
   Linux's NFS mount go to the server the DHCP reply names as *next-server*. Set it to the server's
   address in your DHCP server: `dhcp-boot=smolrv64,server,192.168.1.10` for dnsmasq,
   `next-server 192.168.1.10;` for ISC dhcpd. The monitor prints the server it uses:
   `net: 192.168.1.180 from DHCP for 02:53:..., TFTP from 192.168.1.10 (next-server)`.
   Many home routers cannot set next-server; on such a network, boot from the SD card, or make
   dnsmasq on the server the network's DHCP server.
4. Type `go` at the prompt, or press key[0].

To use another export path or a fixed server, generate the device tree with
`tools/check-dts-timebase.py --gen 48 [--hdmi] --nfsroot=SERVER:/PATH workloads/ubuntu/ubuntu-nfs.dts.in out.dts`
and compile it with `dtc`. `release/make-release.sh` builds a release from met builds.

### The screen, its keyboard and mouse, and X

Linux's console is the screen (`console=tty0` is the last `console=` in the device tree's
bootargs). The kernel's messages also go to the serial line, which has its own login on `ttyS0`.
The screen runs at the mode the monitor set: 640x480 at 60 Hz on the RK-XCKU5P-F and 1280x720 at
50 Hz on the HDMI-XCKU5P, unless a `V` line with an X11 modeline came before the boot
(`tools/vga-mode.py` prints the line for a mode). The screen's keyboard and mouse are the
virtio-input device, which takes input from two sources.

**The serial terminal as the keyboard.** Press key[1] to send what you type in the serial
terminal to the virtio keyboard instead of the UART. key[1] is the button labelled KEY2 on the
RK-XCKU5P-F and the second of the four on the HDMI-XCKU5P. Your keys then go to the screen: its
text console (Ubuntu's login on `tty1`) or X. The serial terminal still shows what the board
prints to the serial line. Press key[1] again to give the input back to the UART, where the
serial line's login reads it. Every reset starts with the input on the UART.
The board turns the terminal's bytes back into key presses:
- printable ASCII (US layout) and control characters;
- xterm escape sequences with their modifiers: the arrows, Home, End, Page Up and Down, Insert,
  Delete and the function keys;
- ESC followed by a byte is Alt with that key, and an ESC followed by nothing for 1 ms is the
  Esc key.

**USB keyboards and mice through a Raspberry Pi Pico.** A Pico running
[tools/hid-bridge](tools/hid-bridge) is the USB host for any number of keyboards and mice. They
plug in directly or through a hub, on the Pico's micro-USB port through an OTG adapter. The Pico
sends their events to the board over one wire at 1 Mb/s.

1. Flash the release's firmware, `hid-bridge-pico.uf2` for a Pico or `hid-bridge-pico_w.uf2` for
   a Pico W: hold BOOTSEL while you plug the Pico into a computer, then copy the file to the drive
   that appears. After that, the Pico's USB port is a host port, for the keyboards and mice. The
   bridge's [README](tools/hid-bridge/README.md) builds it from source.
2. Connect it to the board while the board's power is off:

   | Pico | RK-XCKU5P-F, 40-pin header J1 | HDMI-XCKU5P |
   |---|---|---|
   | pin 6, GP4 (UART1 TX) | pin 4, IO1_P | PMOD0_0, header J1 pin 1 (3.3 V) |
   | pin 38, GND | pin 1, GND | a GND pin of the same PMOD |
   | pin 40, VBUS | pin 2, +5V | not connected |

   On the RK-XCKU5P-F, the board's +5V on VBUS powers the Pico and the USB devices on its port.
   The HDMI-XCKU5P has no easily reached +5V, so there the Pico's port takes a powered OTG USB
   hub, which powers the Pico and the devices; only GND and the serial line go to the board.

The Pico's UART0 (GP0, pin 1, 115.2 kb/s) logs the devices as they attach. The bridge's
[README](tools/hid-bridge/README.md) describes the line.

**X.** Ubuntu's server image has no X. X runs on the board's framebuffer through Xorg's fbdev
driver and finds the virtio keyboard and mouse through libinput, with no configuration file.
Install X and a light desktop, for example LXDE:
```
sudo apt install xserver-xorg xserver-xorg-video-fbdev xinit lxde-core
```
Then log in on the screen's console and run `startx /usr/bin/startlxde`. If you prefer a
graphical login, install a display manager such as `sddm`.

## Building and testing

```
git clone --recursive https://github.com/tommythorn/smolrv64
cd smolrv64
src/lint.sh                                   # lint: clean
core/run-vl.sh                           # riscv-tests under Verilator: pass=240 fail=0
core/run-directed.sh                     # directed tests for what riscv-tests never does
for t in core/run-*-tb.sh; do $t; done   # the core's unit benches
src/run-tb.sh                                 # the shared blocks' and devices' benches
core/run-linux.sh                        # boot Linux (tiny128 initramfs) under Verilator
CYC=300000000 core/run-cosim-linux.sh    # the same boot in lockstep with simmerv
```

The lockstep runs need a [Simmerv](https://github.com/tommythorn/simmerv) checkout at
`~/simmerv` (or `SIMMERV_DIR`) built with its cosim library. Verilator 5.x is the
simulator; the cross toolchain is `riscv64-linux-gnu-gcc`.

The FPGA flow is headless Vivado 2025.1 in `platforms/rk-xcku5p-f-v1.2/`:

```
make -C platforms/rk-xcku5p-f-v1.2            # synth + impl + bitstream at the shipping configuration
make -C platforms/rk-xcku5p-f-v1.2 program    # program the board over JTAG
make -C platforms/rk-xcku5p-f-v1.2 timing     # the routed checkpoint's worst paths
make -C platforms/rk-xcku5p-f-v1.2 census     # every near-critical endpoint, grouped into families
tools/gate.sh                                 # build, program, boot Ubuntu to login:, judge
```

The board boots through the ROM monitor, which turns the screen on at reset (640x480 VGA, the
device tree's framebuffer; 1280x720 HDMI on the HDMI-XCKU5P): a splash, and a console that shows
everything it prints; `V` followed by an X11 modeline sets another mode, up to a 166.67 MHz pixel clock (`tools/vga-mode.py` prints
the line), and the monitor writes the mode into the device tree it boots Linux with. It waits at
its prompt. `go [dir]`, or key[0], boots over TFTP from the server the DHCP reply names as
next-server: the monitor takes an address by DHCP and runs `dir/boot.txt`, monitor commands
that load the OpenSBI+Linux payload and the device tree (`N<addr> <file>`) and jump to the
payload; without `boot.txt` it loads `fw_payload.bin` at `0x8000_0000` and `smolrv64.dtb` at
`0xfeff_f000`. `B` boots the same way from the SD card's EFI System Partition
(`/smolrv64/boot.txt`, or the two files without one; `workloads/sdboot/install-esp.sh` puts them there), and
`workloads/ubuntu/ubuntu-boot.sh` uploads over the serial console at 3 Mb/s. The device tree
decides the root filesystem: `ubuntu-nfs.dtb` mounts NFS, `ubuntu-sd.dtb` the SD card's first
partition (both `make -C workloads/ubuntu dtbs`). `M` at the prompt tests the DRAM, all of it, pass
after pass until a key: the data lines, the address lines, every word holding its own address,
random data at full bandwidth, and random data in a scattered order that opens a row on nearly
every access; `M <addr> <len> [n]` tests a range for n passes.
On the board,
`perf-smol top <cmd>` (installed in `~/bin` by `tools/perf-smol-install.sh`) runs a command
under the Top-Down events and prints the report, and `perf-smol rec td <cmd>` shows which
functions lose the cycles and to what; `perf-smol` alone prints its help, and
`docs/SmolRV64-Spec.md` §11, "Reading the report", explains each line.

## Repository layout

| Path | Contents |
|---|---|
| `core/` | The core and its SoC top (`rv_soc_top.v`), the caches and the memory-port arbiter, the core's testbenches and run scripts |
| `src/` | The blocks the core shares (fetch, aligner, decode, ALU, MMU, CSRs, the FPU wrapper), the SoC devices (CLINT, PLIC, UART, virtio, Ethernet, SD, the DDR line bridge), their benches, the lint gate, the cosim DPI |
| `platforms/rk-xcku5p-f-v1.2/` | The FPGA build: top level, constraints, the scripted Vivado flow, the timing and utilization reports, the ILA debug cores |
| `release/` | `make-release.sh`, which assembles a release from met builds, and `nfs-root.sh` |
| `tools/` | The gate, the netlist boot, the RAM and function-read checks, the perf event sets and CPI stack, the Geekbench trace and chart tools, the frontend and predictor models |
| `workloads/` | The Linux images and device trees (tiny128, Ubuntu over NFS, Geekbench), the glibc and systemd cosim harnesses, the ROM monitor, the bare-metal microbenchmarks |
| `tests/` | riscv-tests binaries |
| `docs/` | The specification (`SmolRV64-Spec.md`, normative), `rtl-rules.md`, the current plans, and `history/`, the dated design records |

## Licensing

SmolRV64 is released under the **Apache License, Version 2.0**. See [LICENSE](LICENSE)
for the full text and [NOTICE](NOTICE) for copyright and third-party attribution.
