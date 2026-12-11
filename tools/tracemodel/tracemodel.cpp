// tracemodel: a trace store fed by Simmerv's retired stream (docs/PLAN-2026-12-08-trace-cache.md, M3/M5).
//
//   tracemodel <ckpt dir> [warm=20000000] [measure=50000000]
//   simmerv-cli -n -t ... | tracemodel - [warm] [measure=0: to the end]
//
// Restores an architectural checkpoint into Simmerv's cosim library (or reads the CLI's `-t` lines:
// seq, privilege, pc, encoding; a jump after an instruction that does not transfer control is a
// trap or an interrupt), retires `warm` instructions
// into every model (they fill, nothing is counted), then counts `measure` more. Every model sees the
// same stream. Output: one tab-separated line per model and one fusion line, on stdout.
//
// A model is a trace store: one ring (or a fast and a slow ring) of uop slots, traces packed end to
// end at any length, and two hash tables (direct and skewed) from a trace's start key to the trace.
// A trace is a basic block (BB: up to and including the first control transfer) or a superblock
// (SB: through not-taken branches, up to and including the first taken one; a later run that leaves
// it early exits there). Either ends at MAXL instructions, before a page crossing, before a trap,
// and after a SYSTEM op or fence.i. A miss builds the trace one instruction a cycle from a small line
// buffer; a line not in it costs FILL_LAT cycles first. A hit delivers W uops a cycle from one trace.
// fence.i (unless the model says not: an upper bound for a written-code filter) and sfence.vma
// (where the model says so) kill every trace.
//
// A block model instead holds each trace in a fixed block of `blk` slots, a trace ending at `blk`
// instructions; the slots a trace leaves empty are fragmentation. The blocks are the hash tables
// themselves: direct-mapped, indexed by the PC's low bits, or two ways, the second indexed by the
// skewed hash. A trace lives until a new one needs its block (the least recently used of the two).
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <deque>
#include <unordered_map>
#include <string>
#include <vector>
#include "simmerv_cosim.h"

static const int MAXL = 16;          // instructions in a trace, at most
static const int W = 4;              // uops a cycle from a hit
static const int FILL_LAT = 10;      // cycles to a line not in the line buffer (an L2 hit's first beat + 2)
static const int LBUF = 4;           // lines in the miss path's line buffer

// ---- the instruction, as far as traces and fusion need it ----------------------------------------
enum Cls : uint8_t { OTHER, LUI, AUIPC, ADDI, ADDIW, SLLI, SRX, ADD, SHADD, ALU, ALUI, LOAD, STORE,
                     BRANCH, JAL, JALR, SYSTEM, FENCEI, SFENCE };
struct Dec { Cls c = OTHER; uint8_t rd = 0, rs1 = 0, rs2 = 0, sz = 0; int32_t imm = 0; };

static inline uint32_t bits(uint32_t x, int hi, int lo) { return (x >> lo) & ((1u << (hi - lo + 1)) - 1); }

static Dec dec32(uint32_t i) {
    Dec d; uint32_t op = i & 0x7f, f3 = bits(i, 14, 12), f7 = i >> 25;
    d.rd = bits(i, 11, 7); d.rs1 = bits(i, 19, 15); d.rs2 = bits(i, 24, 20);
    int32_t immI = (int32_t)i >> 20, immS = (((int32_t)i >> 25) << 5) | (int32_t)bits(i, 11, 7);
    switch (op) {
    case 0x37: d.c = LUI; break;
    case 0x17: d.c = AUIPC; break;
    case 0x13: d.imm = immI;
        d.c = f3 == 0 ? ADDI : f3 == 1 ? SLLI : f3 == 5 ? SRX : ALUI; break;
    case 0x1b: d.imm = immI; d.c = f3 == 0 ? ADDIW : ALUI; break;
    case 0x33: d.c = (f3 == 0 && f7 == 0) ? ADD : (f7 == 0x10 && (f3 & 1) == 0 && f3) ? SHADD : ALU; break;
    case 0x3b: d.c = (f7 == 0x04 && f3 == 0) || (f7 == 0x10 && (f3 & 1) == 0 && f3) ? SHADD : ALU; break;
    case 0x03: d.c = LOAD; d.imm = immI; d.sz = 1u << (f3 & 3); d.rs2 = 0; break;
    case 0x23: d.c = STORE; d.imm = immS; d.sz = 1u << (f3 & 3); d.rd = 0; break;
    case 0x63: d.c = BRANCH; d.rd = 0; break;
    case 0x6f: d.c = JAL; break;
    case 0x67: d.c = JALR; break;
    case 0x73: d.c = (f3 == 0 && f7 == 0x09) ? SFENCE : SYSTEM; break;
    case 0x0f: d.c = f3 == 1 ? FENCEI : OTHER; break;
    case 0x07: d.rd += 32; d.rs2 = 0; break;                                   // FP loads
    case 0x27: d.rs2 += 32; d.rd = 0; break;                                   // FP stores
    case 0x43: case 0x47: case 0x4b: case 0x4f: d.rd += 32; d.rs1 += 32; d.rs2 += 32; break;
    case 0x53: {                                                               // FP ops: some read or write the integer file
        bool rd_int = f7 == 0x60 || f7 == 0x61 || f7 == 0x70 || f7 == 0x71 || f7 == 0x50 || f7 == 0x51 || f7 == 0x72 || f7 == 0x73;
        bool rs_int = f7 == 0x68 || f7 == 0x69 || f7 == 0x78 || f7 == 0x79 || f7 == 0x6a || f7 == 0x6b;
        if (!rd_int) d.rd += 32;
        if (!rs_int) { d.rs1 += 32; d.rs2 += 32; } else d.rs2 = 0;
        break; }
    case 0x57: d.rd = d.rs1 = d.rs2 = 0; break;                                // vector: not counted
    case 0x2f: break;
    default: d.rd = d.rs1 = d.rs2 = 0; break;
    }
    // the formats without the fields: U and J have no sources, I none second
    if (op == 0x37 || op == 0x17 || op == 0x6f) d.rs1 = d.rs2 = 0;
    if (op == 0x13 || op == 0x1b || op == 0x03 || op == 0x67 || op == 0x73 || op == 0x0f) d.rs2 = 0;
    if (op == 0x0f || op == 0x73) d.rs1 = d.rs2 = 0, d.rd = (op == 0x73 && f3) ? d.rd : 0;
    return d;
}

static Dec dec16(uint32_t i) {
    Dec d; uint32_t q = i & 3, f3 = bits(i, 15, 13), r = bits(i, 11, 7), r2 = bits(i, 6, 2);
    uint8_t rp1 = 8 + bits(i, 9, 7), rp2 = 8 + bits(i, 4, 2);
    int32_t ci = (int32_t)((bits(i, 12, 12) << 5) | bits(i, 6, 2)); if (ci & 32) ci -= 64;
    if (q == 0) {
        if (f3 == 2 || f3 == 3 || f3 == 6 || f3 == 7) {
            bool dw = f3 & 1;
            int32_t off = dw ? (int32_t)((bits(i, 6, 5) << 6) | (bits(i, 12, 10) << 3))
                             : (int32_t)((bits(i, 5, 5) << 6) | (bits(i, 12, 10) << 3) | (bits(i, 6, 6) << 2));
            d.rs1 = rp1; d.imm = off; d.sz = dw ? 8 : 4;
            if (f3 < 4) { d.c = LOAD; d.rd = rp2; } else { d.c = STORE; d.rs2 = rp2; }
        } else if (f3 == 0) { d.c = ADDI; d.rd = rp2; d.rs1 = 2; }
    } else if (q == 1) {
        switch (f3) {
        case 0: d.c = ADDI; d.rd = d.rs1 = r; d.imm = ci; break;
        case 1: d.c = ADDIW; d.rd = d.rs1 = r; d.imm = ci; break;
        case 2: d.c = ADDI; d.rd = r; d.rs1 = 0; d.imm = ci; break;
        case 3: if (r == 2) { d.c = ADDI; d.rd = d.rs1 = 2; } else { d.c = LUI; d.rd = r; } break;
        case 4: { uint32_t f2 = bits(i, 11, 10); d.rd = d.rs1 = rp1;
                  if (f2 < 2) { d.c = SRX; } else if (f2 == 2) { d.c = ALUI; } else { d.c = ALU; d.rs2 = rp2; } break; }
        case 5: d.c = JAL; d.rd = 0; break;
        case 6: case 7: d.c = BRANCH; d.rs1 = rp1; break;
        }
    } else if (q == 2) {
        switch (f3) {
        case 0: d.c = SLLI; d.rd = d.rs1 = r; d.imm = ci & 63; break;
        case 2: case 3: { bool dw = f3 == 3; d.c = LOAD; d.rd = r; d.rs1 = 2; d.sz = dw ? 8 : 4;
                  d.imm = dw ? (int32_t)((bits(i, 4, 2) << 6) | (bits(i, 12, 12) << 5) | (bits(i, 6, 5) << 3))
                             : (int32_t)((bits(i, 3, 2) << 6) | (bits(i, 12, 12) << 5) | (bits(i, 6, 4) << 2)); break; }
        case 4: if (!bits(i, 12, 12)) { if (r2 == 0) { d.c = JALR; d.rs1 = r; d.rd = 0; } else { d.c = ADD; d.rd = r; d.rs1 = 0; d.rs2 = r2; } }
                else if (r == 0 && r2 == 0) d.c = SYSTEM;
                else if (r2 == 0) { d.c = JALR; d.rs1 = r; d.rd = 1; }
                else { d.c = ADD; d.rd = d.rs1 = r; d.rs2 = r2; }
                break;
        case 6: case 7: { bool dw = f3 == 7; d.c = STORE; d.rs1 = 2; d.rs2 = r2; d.sz = dw ? 8 : 4;
                  d.imm = dw ? (int32_t)((bits(i, 9, 7) << 6) | (bits(i, 12, 10) << 3))
                             : (int32_t)((bits(i, 8, 7) << 6) | (bits(i, 12, 9) << 2)); break; }
        }
    }
    return d;
}

static inline Dec decode(uint32_t insn) { return (insn & 3) == 3 ? dec32(insn) : dec16(insn); }
static inline bool is_cti(Cls c) { return c == BRANCH || c == JAL || c == JALR; }
static inline bool ends_always(Cls c) { return c == SYSTEM || c == FENCEI || c == SFENCE; }

// ---- fusion (M5): adjacent pairs inside a trace whose second reads the first's result --------------
enum Fu { F_LI, F_AUIPC, F_LUIMEM, F_SHIFT, F_IDXLD, F_IDXLD_LOOSE, F_LDP, F_STP, F_CMPBR, NFU };
static const char* FU_NAME[NFU] = {"lui+addi", "auipc+use", "lui+mem", "slli+srli", "add+ld", "add+ld(rd!=)",
                                   "ld-pair", "st-pair", "alu+br"};
static int fuse(const Dec& a, const Dec& b) {
    bool reads = a.rd && (b.rs1 == a.rd || ((b.c == BRANCH || b.c == STORE || b.c == ADD || b.c == SHADD || b.c == ALU) && b.rs2 == a.rd));
    bool same = b.rd == a.rd;
    if (a.c == LUI && (b.c == ADDI || b.c == ADDIW) && b.rs1 == a.rd && same && a.rd) return F_LI;
    if (a.c == AUIPC && a.rd && b.rs1 == a.rd && ((b.c == ADDI && same) || b.c == LOAD || b.c == JALR)) return F_AUIPC;
    if (a.c == LUI && a.rd && (b.c == LOAD || b.c == STORE) && b.rs1 == a.rd) return F_LUIMEM;
    if (a.c == SLLI && b.c == SRX && a.rd && b.rs1 == a.rd && same) return F_SHIFT;
    if ((a.c == ADD || a.c == SHADD) && a.rd && b.c == LOAD && b.rs1 == a.rd) return same ? F_IDXLD : F_IDXLD_LOOSE;
    if (a.c == LOAD && b.c == LOAD && a.sz == b.sz && a.rs1 == b.rs1 && a.rd != a.rs1 && a.rd != b.rd &&
        (b.imm == a.imm + a.sz || b.imm == a.imm - a.sz)) return F_LDP;
    if (a.c == STORE && b.c == STORE && a.sz == b.sz && a.rs1 == b.rs1 &&
        (b.imm == a.imm + a.sz || b.imm == a.imm - a.sz)) return F_STP;
    if ((a.c == ALU || a.c == ALUI || a.c == ADDI || a.c == ADD) && a.rd && b.c == BRANCH && reads) return F_CMPBR;
    return -1;
}

// ---- the trace store --------------------------------------------------------------------------
struct Cfg { const char* name; bool sb; uint64_t slots; uint64_t fast; uint32_t hbits; bool flush_sfence; bool flush_fencei = true;
             uint32_t blk = 0, ways = 0, ic_kib = 0; };   // ic_kib: an I$ of that size in front of the L2 (4-way LRU, 2 cycles)

// a set-associative LRU cache of 64-byte lines
struct SetAssoc {
    uint32_t sets = 0, ways = 0; std::vector<uint64_t> tag, use; uint64_t clk = 0;
    void init(uint64_t bytes, uint32_t w) { ways = w; sets = (uint32_t)(bytes / 64 / w); tag.assign((size_t)sets * w, ~0ull); use.assign((size_t)sets * w, 0); }
    bool access(uint64_t line) {     // true on a hit; a miss installs the line
        uint32_t s = (uint32_t)(line % sets); size_t b = (size_t)s * ways, v = b; ++clk;
        for (uint32_t w = 0; w < ways; w++) { if (tag[b + w] == line) { use[b + w] = clk; return true; } if (use[b + w] < use[v]) v = b + w; }
        tag[v] = line; use[v] = clk; return false;
    }
};
static const int IC_LAT = 2;          // cycles to a line in the I$   // a block model: blk slots a block, 1 or 2 ways of 2^hbits blocks

struct Trace { uint64_t key = 0, abs = 0, seq = 0, last = 0; uint32_t len = 0; uint8_t ring = 0, uses = 0; bool live = false;
               int8_t tab = -1; uint32_t slot = 0; std::vector<uint64_t> pcs; };

struct Ring { uint64_t size = 0, head = 0, waste = 0; std::deque<std::pair<int, uint64_t>> order; };   // {id, seq}, oldest first

struct Model {
    Cfg cfg; std::vector<Trace> tr; std::vector<int> freeids; Ring ring[2]; std::vector<int> h[2];
    uint64_t seq = 0; bool counting = false;
    // the stream position: following a trace (cur >= 0), building one (bld), or at a start
    int cur = -1; uint64_t cur_seq = 0; uint32_t idx = 0; bool building = false; Trace bt; uint64_t lines[LBUF] = {}; int lnext = 0;
    // counts
    uint64_t n = 0, uses = 0, misses = 0, fill_insn = 0, fill_cyc = 0, dlv_cyc = 0, early = 0, flushes = 0,
             promoted = 0, built = 0, built_len = 0, hash_evict = 0, exit_len = 0, frag = 0, ic_miss = 0, l2_miss = 0;
    SetAssoc ic, l2;                 // the fill path's I$ (when the model has one) and the 1 MiB L2, code only

    explicit Model(const Cfg& c) : cfg(c) {
        ring[0].size = c.fast ? c.fast : c.slots; ring[1].size = c.fast ? c.slots - c.fast : 0;
        h[0].assign(1u << c.hbits, -1); h[1].assign(1u << c.hbits, -1);
        if (c.blk && (uint64_t)c.blk * c.ways << c.hbits != c.slots) { std::fprintf(stderr, "%s: blocks != slots\n", c.name); std::exit(2); }
        if (c.ic_kib) ic.init((uint64_t)c.ic_kib << 10, 4);
        l2.init(1ull << 20, 16);
    }
    // the cycles a fill waits for its instruction's line: none in the line buffer, IC_LAT in the I$, else FILL_LAT
    // (an L2 hit; the code-only L2 counts what would go to memory)
    int line_cost(uint64_t pc) {
        if (line_hit(pc)) return 0;
        uint64_t l = pc >> 6;
        if (cfg.ic_kib && ic.access(l)) return IC_LAT;
        if (counting && cfg.ic_kib) ic_miss++;
        if (!l2.access(l) && counting) l2_miss++;
        return FILL_LAT;
    }
    int tabs() const { return cfg.blk && cfg.ways == 1 ? 1 : 2; }
    uint32_t lim() const { return cfg.blk ? cfg.blk : MAXL; }
    uint32_t hix(int t, uint64_t k) const {
        uint64_t m = (1ull << cfg.hbits) - 1, p = k >> 3;   // k = {pc, prv}: drop prv and the halfword bit
        if (t == 0 && cfg.blk) return (uint32_t)(p & m);
        if (t == 0) return (uint32_t)((p ^ (p >> cfg.hbits) ^ (k & 3)) & m);
        uint64_t x = (k >> 1) * 0x9E3779B97F4A7C15ull; return (uint32_t)((x >> 40) & m);
    }
    void kill(int id) {
        Trace& t = tr[id]; if (!t.live) return; t.live = false;
        if (t.tab >= 0 && h[t.tab][t.slot] == id) h[t.tab][t.slot] = -1;
        t.pcs.clear(); freeids.push_back(id);
    }
    // place `len` slots in ring r; whatever the new range overwrites dies, or is promoted
    uint64_t place(int r, int id, uint32_t len) {
        Ring& g = ring[r];
        uint64_t pos = g.head % g.size;
        if (pos + len > g.size) { if (counting) g.waste += g.size - pos; g.head += g.size - pos; }
        uint64_t at = g.head; g.head += len;
        while (!g.order.empty()) {
            int v = g.order.front().first; Trace& t = tr[v];
            if (!t.live || t.ring != r || t.seq != g.order.front().second) { g.order.pop_front(); continue; }
            if (t.abs + g.size >= g.head) break;        // still clear of the new range
            g.order.pop_front();
            if (r == 0 && ring[1].size && t.uses >= 2 && t.len <= ring[1].size) {
                t.ring = 1; t.abs = place(1, v, t.len); ring[1].order.push_back({v, t.seq}); if (counting) promoted++;
            } else kill(v);
        }
        (void)id; return at;
    }
    int lookup(uint64_t k) {
        for (int t = 0; t < tabs(); t++) { int id = h[t][hix(t, k)]; if (id >= 0 && tr[id].live && tr[id].key == k) return id; }
        return -1;
    }
    void insert(Trace&& nt) {
        int id; if (!freeids.empty()) { id = freeids.back(); freeids.pop_back(); } else { id = (int)tr.size(); tr.emplace_back(); }
        tr[id] = std::move(nt); Trace& t = tr[id]; t.live = true; t.seq = ++seq; t.ring = 0; t.uses = 1;
        if (counting) { built++; built_len += t.len; }
        t.last = t.seq;
        // a slot naming this key, else an empty or dead one, else the older of the two (a ring: by
        // build, a block model: by use)
        int pick = -1, ntab = tabs(); uint32_t s[2] = {hix(0, t.key), hix(1, t.key)};
        for (int k = 0; k < ntab && pick < 0; k++) { int o = h[k][s[k]]; if (o >= 0 && tr[o].live && tr[o].key == t.key) pick = k; }
        for (int k = 0; k < ntab && pick < 0; k++) { int o = h[k][s[k]]; if (o < 0 || !tr[o].live) pick = k; }
        if (pick < 0 && ntab == 1) pick = 0;
        if (pick < 0) { const Trace &a = tr[h[0][s[0]]], &b = tr[h[1][s[1]]];
                        pick = cfg.blk ? (a.last < b.last ? 0 : 1) : (a.seq < b.seq ? 0 : 1); }
        int old = h[pick][s[pick]];
        if (old >= 0 && tr[old].live) { if (counting && tr[old].key != t.key) hash_evict++; kill(old); }
        t.tab = (int8_t)pick; t.slot = s[pick]; h[pick][s[pick]] = id;
        if (cfg.blk) { if (counting) frag += cfg.blk - t.len; return; }
        t.abs = place(0, id, t.len); ring[0].order.push_back({id, t.seq});
    }
    void flush() { for (size_t i = 0; i < tr.size(); i++) if (tr[i].live) kill((int)i); for (auto& g : ring) g.order.clear(); if (counting) flushes++; }
    bool line_hit(uint64_t pc) {
        uint64_t l = pc >> 6; for (auto x : lines) if (x == l) return true;
        lines[lnext] = l; lnext = (lnext + 1) % LBUF; return false;
    }
    void end_build() {
        if (building && bt.len) insert(std::move(bt));
        building = false; bt = Trace();
    }
    // one retired instruction
    void step(const SimmervRetire& r, const Dec& d) {
        uint64_t key = (r.pc << 2) | (r.prv & 3);
        if (r.trapped) {                              // nothing retired: the trace (followed or built) ends here
            if (cur >= 0 && counting) dlv_cyc += (idx + W - 1) / W;
            cur = -1; end_build(); return;
        }
        if (counting) n++;
        uint32_t len = (r.insn & 3) == 3 ? 4 : 2;
        bool taken = r.next_pc != r.pc + len;
        if (cur < 0 && !building) {                   // a trace starts here
            int id = lookup(key);
            if (id >= 0) { cur = id; cur_seq = tr[id].seq; idx = 0; tr[id].last = ++seq; if (tr[id].uses < 255) tr[id].uses++; if (counting) uses++; }
            else { building = true; bt = Trace(); bt.key = key; if (counting) misses++; }
        }
        if (cur >= 0) {
            Trace& t = tr[cur];
            bool ok = t.live && t.seq == cur_seq && idx < t.pcs.size() && t.pcs[idx] == r.pc;
            if (!ok) {                                // left the trace (it was killed under us, or a path change)
                if (counting) { dlv_cyc += (idx + W - 1) / W; early++; }
                cur = -1; step_start_again(r, d); return;
            }
            idx++;
            bool last = idx == t.pcs.size(), leave = !last && r.next_pc != t.pcs[idx];
            if (last || leave) { if (counting) { dlv_cyc += (idx + W - 1) / W; exit_len += idx; if (leave) early++; } cur = -1; }
        } else {                                      // building: one instruction a cycle
            { int c = line_cost(r.pc); if (counting) { fill_insn++; fill_cyc += 1 + c; } }
            bt.pcs.push_back(r.pc); bt.len++;
            uint64_t page = bt.pcs[0] >> 12;
            bool end = ends_always(d.c) || bt.len == lim() || ((r.pc + len) >> 12) != page || (r.pc + len - 1) >> 12 != page
                       || (cfg.sb ? (is_cti(d.c) && taken) : is_cti(d.c));
            if (end) end_build();
        }
        if ((cfg.flush_fencei && d.c == FENCEI) || (cfg.flush_sfence && d.c == SFENCE)) { cur = -1; end_build(); flush(); }
    }
    void step_start_again(const SimmervRetire& r, const Dec& d) {
        if (counting) n--;                            // step() counts it again
        step(r, d);
    }
};

// the CLI's trace lines as retire records; the next line's pc is this one's next_pc
struct TextSrc {
    bool have = false, trap_next = false; SimmervRetire nx{}; char buf[512];
    bool parse(SimmervRetire& o) {
        while (std::fgets(buf, sizeof buf, stdin)) {
            unsigned long long seq, pc; unsigned prv, insn; char ins[16];
            size_t n = 0;                             // anything else is the guest's console: to stderr
            if (std::sscanf(buf, " %llu %u %llx %15s", &seq, &prv, &pc, ins) != 4 || ((n = std::strlen(ins)) != 4 && n != 8)
                || std::sscanf(ins, "%x", &insn) != 1) { std::fputs(buf, stderr); continue; }
            std::memset(&o, 0, sizeof o); o.pc = pc; o.prv = (uint8_t)prv; o.insn = insn; return true;
        }
        return false;
    }
    bool read(SimmervRetire& o) {
        if (trap_next) { trap_next = false; std::memset(&o, 0, sizeof o); o.trapped = 1; return true; }
        if (!have) { if (!parse(nx)) return false; have = true; }
        o = nx; uint32_t len = (o.insn & 3) == 3 ? 4 : 2;
        if (parse(nx)) o.next_pc = nx.pc; else { have = false; o.next_pc = o.pc + len; }
        Dec d = decode(o.insn);
        if (o.next_pc != o.pc + len && !is_cti(d.c) && !ends_always(d.c)) trap_next = true;
        return true;
    }
};

// ---- the analyzer: what more a trace could carry (the POR's traces: superblocks of at most 8) ----------
// The stream cut into the POR's traces, and per trace:
//  prediction   the stored path of each start (the last one built) and a next-trace predictor; a trace whose
//               path differs from its start's stored one is one mispredict (an internal branch, or the last
//               one falling through), else a successor other than the predicted one is one. Predictors: the
//               last successor (unbounded, and 16 K untagged entries as the next-row table is), and a path
//               predictor (16 K and 64 K entries indexed by the last three starts, a 2-bit confidence, the
//               16 K last-successor table behind it); each with and without a 16-deep return stack for
//               traces that end in a return. A trap ends a trace and is not predicted.
//  promotion    each static conditional branch's bias: the dynamic share of branches whose static one went
//               one way 99% / 99.9% of the time
//  jalr         a jalr whose rs1 an auipc or lui wrote (with no write between): in the same trace, or anywhere
//  rename       each trace cut into groups of 4 from its start (no merging): sources produced in the group, at
//               which distance, the group's distinct live-in registers, and writes another in the group overwrites
//  pages        a trace starting in another page than the trace before it

// The core's direction predictor, YAGS (smolrv64_predictor.v): the BTB's 2-bit counter is the bimodal
// choice (a conditional is allocated only when it resolves taken, so a BTB miss predicts not taken);
// a tagged corrector holds the bimodal's exceptions (allocated when a BTB-known conditional's bimodal
// guess was wrong, refined when it hit). The corrector's index is the previous 16-byte pair's row bits
// XOR the path history folded, with the halfword's position in its pair as the bank; the path history
// steps at each taken transfer, folding in its last halfword's address, and the index uses it a pair
// late, as the core reads the row ahead. Indirect jumps take the BTB's target, returns an 8-deep RAS.
// Simplifications: the BTB is 2-way set-associative LRU (the core's is skewed), pairs end at a taken
// transfer or a 16-byte boundary (not at a second known CTI), training is immediate and in order.
struct Yags {
    uint32_t sets, yb, ghl; struct B { uint64_t tag = ~0ull, tgt = 0; uint8_t ctr = 0; uint64_t use = 0; }; std::vector<B> btb;
    struct Y { uint8_t tag = 0, ctr = 0; bool v = false; }; std::vector<Y> yc;
    uint64_t clk = 0, ph = 0, ph_lag = 0, pair = ~0ull, ybase = 0; bool was_taken = true; std::vector<uint64_t> ras;
    uint64_t mis_dir = 0, mis_ind = 0, mis_ret = 0;
    Yags(uint32_t btb_entries, uint32_t ybits, uint32_t g) : sets(btb_entries / 2), yb(ybits - 3), ghl(g) { btb.assign(btb_entries, B()); yc.assign(1u << ybits, Y()); }
    B* look(uint64_t lh) { size_t b = (size_t)((lh >> 1) % sets) * 2; for (int w = 0; w < 2; w++) if (btb[b + w].tag == lh) { btb[b + w].use = ++clk; return &btb[b + w]; } return nullptr; }
    B* alloc(uint64_t lh) { size_t b = (size_t)((lh >> 1) % sets) * 2; size_t v = btb[b].use <= btb[b + 1].use ? b : b + 1; btb[v] = B(); btb[v].tag = lh; btb[v].use = ++clk; return &btb[v]; }
    static uint8_t nudge(uint8_t c, bool t) { return t ? (c == 3 ? 3 : c + 1) : (c == 0 ? 0 : c - 1); }
    void step(const SimmervRetire& r, const Dec& d, uint32_t len, bool taken, bool counting) {
        uint64_t lh = r.pc + len - 2;
        if ((lh >> 4) != pair || was_taken) {      // a new pair: the corrector row is the one it leaves
            uint64_t fold = (ph_lag ^ (ph_lag >> yb)) & ((1ull << yb) - 1);
            ybase = ((pair & ((1ull << yb) - 1)) ^ fold); ph_lag = ph; pair = lh >> 4;
        }
        was_taken = false;
        bool cti = d.c == BRANCH || d.c == JAL || d.c == JALR;
        if (!cti) return;
        B* e = look(lh);
        if (d.c == BRANCH) {
            uint32_t yi = (uint32_t)((ybase << 3) | ((lh >> 1) & 7));
            uint8_t yt = (uint8_t)((lh >> 1) ^ (lh >> 9) ^ (lh >> 17) ^ (lh >> 25) ^ (lh >> 33));
            Y& y = yc[yi]; bool yhit = e && y.v && y.tag == yt;
            bool bim = e && e->ctr >= 2, pred = e ? (yhit ? y.ctr >= 2 : bim) : false;
            if (counting && pred != taken) mis_dir++;
            if (e && (yhit || bim != taken)) { y.ctr = nudge(yhit ? y.ctr : (taken ? 2 : 1), taken); y.tag = yt; y.v = true; }
            if (e) e->ctr = nudge(e->ctr, taken); else if (taken) { B* n = alloc(lh); n->ctr = 2; }
        } else {
            bool ret = d.c == JALR && d.rd == 0 && (d.rs1 == 1 || d.rs1 == 5);
            if (ret) { uint64_t p = ras.empty() ? 0 : ras.back(); if (!ras.empty()) ras.pop_back(); if (counting && p != r.next_pc) mis_ret++; }
            else if (d.c == JALR) { if (counting && (!e || e->tgt != r.next_pc)) mis_ind++; }
            if (!e) e = alloc(lh);
            e->tgt = r.next_pc;
            if ((d.rd == 1 || d.rd == 5)) { ras.push_back(r.pc + len); if (ras.size() > 8) ras.erase(ras.begin()); }
        }
        if (taken) { ph = ((ph << 1) ^ ((lh >> 1) & ((1ull << ghl) - 1))) & ((1ull << ghl) - 1); was_taken = true; }
    }
};
struct Analyzer {
    static const int TL = 8;
    bool counting = false;
    // the trace being cut
    std::vector<uint64_t> pcs; std::vector<Dec> ds; uint64_t key = 0, page = ~0ull; bool open = false;
    // prediction state
    std::unordered_map<uint64_t, uint64_t> path_of;          // start -> hash of its stored path
    std::unordered_map<uint64_t, uint64_t> last_ideal;       // start -> last successor
    std::vector<uint64_t> last16; struct PE { uint64_t nx = 0; uint8_t c = 0; }; std::vector<PE> p16, p64;
    uint64_t h1 = 0, h2 = 0;                                 // the two starts before this one
    std::vector<uint64_t> ras;
    struct IE { uint64_t nx = 0; uint8_t c = 0; }; std::vector<IE> n1, n3, n3s, g16, g64, p8;
    uint64_t gsnap = 0, idh[8] = {};          // ID tables: by the last ID, by the last three
    std::unordered_map<uint64_t, uint64_t> start_of, last_id_of;
    uint64_t id1 = 0, id2 = 0, id3 = 0, id_n = 0, id_mis[8] = {}, ras_id_start = 0; bool id_pending = false; int id_prev_exit = 0;
    // counts
    uint64_t n = 0, traces = 0, internal = 0, succ = 0, mis[6][2] = {}, exits[4] = {}, mis_exit[6][4] = {};
    std::unordered_map<uint64_t, std::pair<uint64_t, uint64_t>> bias;   // static branch -> (taken, not)
    uint64_t jalr_all = 0, jalr_ret = 0, jalr_const_tr = 0, jalr_const_any = 0, condbr = 0;
    uint64_t dead_true = 0, groups = 0, g_uops = 0, srcs = 0, src_in_grp = 0, dist[4] = {}, livein = 0, dead_w = 0, dests = 0, src_in_tr = 0;
    uint64_t page_changes = 0;
    int8_t lastw_kind[64] = {};    // per register: 1 when its last writer was an auipc or lui
    Analyzer() { last16.assign(16384, 0); p16.assign(16384, PE()); p64.assign(65536, PE()); n1.assign(16384, IE()); n3.assign(65536, IE()); n3s.assign(8192, IE()); g16.assign(16384, IE()); g64.assign(65536, IE()); p8.assign(65536, IE()); gs16.assign(16384, 1); gs64.assign(65536, 1); }
    static uint64_t mix(uint64_t x) { x ^= x >> 31; x *= 0x7fb5d329728ea185ull; x ^= x >> 27; x *= 0x81dadef4bc2dd44dull; return x ^ (x >> 33); }
    void close(int exit_kind, uint64_t ret_addr) {   // exit: 0 branch/fallthrough, 1 jal, 2 jalr (not a return), 3 return; -1 a trap
        if (!open) return;
        open = false;
        uint64_t ph = 0; for (auto pc : pcs) ph = mix(ph ^ pc);
        if (counting) {
            traces++;
            // the rename groups: 4 uops from the trace's start
            for (size_t g0 = 0; g0 < ds.size(); g0 += 4) {
                size_t g1 = std::min(ds.size(), g0 + 4); groups++; g_uops += g1 - g0;
                uint64_t live = 0;
                for (size_t i = g0; i < g1; i++) {
                    const Dec& d = ds[i]; uint8_t sr[2] = {d.rs1, d.rs2};
                    for (int q = 0; q < 2; q++) {
                        if (!sr[q] || sr[q] == 32) continue;     // x0 (and f0 counts as a real register: 32 is f0, skipped only when 0)
                        srcs++; int dd = 0;
                        for (size_t j = i; j-- > g0; ) if (ds[j].rd == sr[q] && ds[j].rd) { dd = (int)(i - j); break; }
                        if (dd) { src_in_grp++; dist[dd]++; } else live |= 1ull << sr[q];
                        for (size_t j = i; j-- > 0; ) if (ds[j].rd == sr[q] && ds[j].rd) { src_in_tr++; break; }
                    }
                    if (d.rd) { dests++;
                        for (size_t j = i + 1; j < g1; j++) {
                            if (ds[j].rs1 == d.rd || ds[j].rs2 == d.rd) { if (ds[j].rd == d.rd) dead_w++; break; }
                            if (ds[j].rd == d.rd) { dead_w++; dead_true++; break; } } }
                }
                livein += __builtin_popcountll(live);
            }
        }
        if (counting && exit_kind >= 0) exits[exit_kind]++;
        {
            uint64_t id = mix(key ^ mix(ph));
            if (id_pending && counting) {
                id_n++;
                uint64_t i1 = mix(id1), i3 = mix(id1 ^ mix(id2 ^ mix(id3)));
                IE& a = n1[i1 & (n1.size() - 1)]; IE& b = n3[i3 & (n3.size() - 1)];
                uint64_t p1 = a.nx, p3 = b.c >= 2 ? b.nx : p1;
                // the return stack names the start; the path is the one the hybrid names if its start matches, else that start's last path
                uint64_t pr = p3;
                if (id_prev_exit == 3) { auto it = start_of.find(p3); uint64_t rs = ras_id_start;
                    if (it == start_of.end() || it->second != rs) { auto lp = last_id_of.find(rs); pr = lp == last_id_of.end() ? 0 : lp->second; } }
                { IE& c = n3s[i3 & (n3s.size() - 1)]; uint64_t q = c.c >= 2 ? c.nx : p1;
                  if (id_prev_exit == 3) { auto it = start_of.find(q); uint64_t rs = ras_id_start;
                      if (it == start_of.end() || it->second != rs) { auto lp = last_id_of.find(rs); q = lp == last_id_of.end() ? 0 : lp->second; } }
                  if (q != id) id_mis[3]++; }
                {   // history-matched: each falls back to the last-ID table below confidence 2; the return stack as above
                    uint64_t ph8 = 0; for (int q = 0; q < 8; q++) ph8 = mix(ph8 ^ idh[q]);
                    uint64_t ix[3] = {(mix(id1) ^ (gsnap & 0x3fff)) & 16383, (mix(id1) ^ (gsnap & 0xffff)) & 65535, ph8 & 65535};
                    std::vector<IE>* tb[3] = {&g16, &g64, &p8};
                    for (int q = 0; q < 3; q++) {
                        IE& e = (*tb[q])[ix[q]]; uint64_t v = e.c >= 2 ? e.nx : p1;
                        if (id_prev_exit == 3) { auto it = start_of.find(v); uint64_t rs = ras_id_start;
                            if (it == start_of.end() || it->second != rs) { auto lp = last_id_of.find(rs); v = lp == last_id_of.end() ? 0 : lp->second; } }
                        if (v != id) id_mis[4 + q]++;
                    }
                }
                if (p1 != id) id_mis[0]++;
                if (p3 != id) id_mis[1]++;
                if (pr != id) id_mis[2]++;
            }
            if (id_pending || id1) {
                uint64_t i1 = mix(id1), i3 = mix(id1 ^ mix(id2 ^ mix(id3)));
                IE& a = n1[i1 & (n1.size() - 1)]; a.nx = id;
                IE& b = n3[i3 & (n3.size() - 1)];
                for (IE* e : {&b, &n3s[i3 & (n3s.size() - 1)]}) { if (e->nx == id) { if (e->c < 3) e->c++; } else if (e->c) e->c--; else { e->nx = id; e->c = 1; } }
            }
            {
                uint64_t ph8 = 0; for (int q = 0; q < 8; q++) ph8 = mix(ph8 ^ idh[q]);
                uint64_t ix[3] = {(mix(id1) ^ (gsnap & 0x3fff)) & 16383, (mix(id1) ^ (gsnap & 0xffff)) & 65535, ph8 & 65535};
                std::vector<IE>* tb[3] = {&g16, &g64, &p8};
                for (int q = 0; q < 3; q++) { IE& e = (*tb[q])[ix[q]];
                    if (e.nx == id) { if (e.c < 3) e.c++; } else if (e.c) e.c--; else { e.nx = id; e.c = 1; } }
                for (int q = 7; q > 0; q--) idh[q] = idh[q - 1];
                idh[0] = id;
                if (exit_kind < 0) for (int q = 0; q < 8; q++) idh[q] = 0;
            }
            start_of[id] = key; last_id_of[key] = id;
            id3 = id2; id2 = id1; id1 = id;
            if (exit_kind < 0) id1 = id2 = id3 = 0;
        }
        pend_key = key; pend_ph = ph; pend_exit = exit_kind; pend_ret = ret_addr; pend_valid = exit_kind >= 0;
    }
    uint64_t pend_key = 0, pend_ph = 0, pend_ret = 0; int pend_exit = 0; bool pend_valid = false;
    // a trace starts at `k`: settle the one before's prediction
    void start(uint64_t k) {
        if (pend_valid) {
            ras_id_start = ras.empty() ? 0 : ras.back();
            uint64_t pk = pend_key;
            auto it = path_of.find(pk); bool path_ok = it != path_of.end() && it->second == pend_ph;
            if (counting) {
                if (!path_ok) internal++;
                else {
                    uint64_t pr[6];
                    auto li = last_ideal.find(pk); pr[0] = li == last_ideal.end() ? 0 : li->second;
                    uint32_t i16 = (uint32_t)(mix(pk) & 16383); pr[1] = last16[i16];
                    uint64_t ph3 = mix(pk ^ mix(h1 ^ mix(h2)));
                    const PE& a = p16[ph3 & 16383]; pr[2] = a.c >= 2 ? a.nx : pr[1];
                    const PE& b = p64[ph3 & 65535]; pr[3] = b.c >= 2 ? b.nx : pr[1];
                    uint64_t rs = ras.empty() ? 0 : ras.back();
                    pr[4] = pend_exit == 3 ? rs : pr[2]; pr[5] = pend_exit == 3 ? rs : pr[3];
                    for (int m = 0; m < 6; m++) if (pr[m] != k) { mis[m][0]++; mis_exit[m][pend_exit]++; }
                }
            }
            // the ID predictors: the next trace whole (start and path), from the last IDs
            if (counting) id_pending = true;
            id_prev_exit = pend_exit;
            // train
            path_of[pk] = pend_ph;
            last_ideal[pk] = k; last16[mix(pk) & 16383] = k;
            uint64_t ph3 = mix(pk ^ mix(h1 ^ mix(h2)));
            for (auto* t : {&p16, &p64}) { PE& e = (*t)[ph3 & (t->size() - 1)];
                if (e.nx == k) { if (e.c < 3) e.c++; } else if (e.c) e.c--; else { e.nx = k; e.c = 1; } }
            h2 = h1; h1 = pk;
            // the return stack: a return pops; a call (pushed at its trace's end) pushes
            if (pend_exit == 3 && !ras.empty()) ras.pop_back();
            if (pend_ret) { ras.push_back(pend_ret); if (ras.size() > 16) ras.erase(ras.begin()); }
        } else { h2 = h1 = 0; id_pending = false; }
        pend_valid = false;
        key = k; open = true; pcs.clear(); ds.clear();
        uint64_t pg = (k >> 2) >> 12; if (counting && pg != page) page_changes++; page = pg;
    }
    Yags y_core{2048, 11, 11}, y_4x{8192, 13, 13};
    std::vector<uint8_t> gs16, gs64; uint64_t ghist = 0, ref_mis[2] = {}, ref_ind = 0, ref_ret = 0;
    std::unordered_map<uint64_t, uint64_t> ind_tgt; std::vector<uint64_t> ref_ras;
    void ref(const SimmervRetire& r, const Dec& d, uint32_t len, bool taken) {
        if (d.c == BRANCH) {
            uint64_t x = (r.pc >> 1);
            uint8_t& a = gs16[(x ^ ghist) & 16383]; uint8_t& b = gs64[(x ^ (ghist * 3)) & 65535];
            if (counting) { if ((a >= 2) != taken) ref_mis[0]++; if ((b >= 2) != taken) ref_mis[1]++; }
            if (taken) { if (a < 3) a++; if (b < 3) b++; } else { if (a) a--; if (b) b--; }
            ghist = ((ghist << 1) | (taken ? 1 : 0)) & 0xffff;
        } else if (d.c == JALR) {
            bool ret = d.rd == 0 && (d.rs1 == 1 || d.rs1 == 5);
            if (ret) { uint64_t p = ref_ras.empty() ? 0 : ref_ras.back(); if (!ref_ras.empty()) ref_ras.pop_back();
                       if (counting && p != r.next_pc) ref_ret++; }
            else { uint64_t& t = ind_tgt[r.pc]; if (counting && t != r.next_pc) ref_ind++; t = r.next_pc; }
        }
        if ((d.c == JAL || d.c == JALR) && (d.rd == 1 || d.rd == 5)) { ref_ras.push_back(r.pc + len); if (ref_ras.size() > 16) ref_ras.erase(ref_ras.begin()); }
    }
    void step(const SimmervRetire& r, const Dec& d) {
        if (r.trapped) { close(-1, 0); pend_valid = false; return; }
        if (!open) gsnap = ghist;
        { uint32_t l = (r.insn & 3) == 3 ? 4 : 2; bool tk = r.next_pc != r.pc + l; ref(r, d, l, tk); y_core.step(r, d, l, tk, counting); y_4x.step(r, d, l, tk, counting); }
        if (counting) n++;
        uint32_t len = (r.insn & 3) == 3 ? 4 : 2;
        bool taken = r.next_pc != r.pc + len;
        uint64_t k = (r.pc << 2) | (r.prv & 3);
        if (!open) start(k);
        pcs.push_back(r.pc); ds.push_back(d);
        if (counting) {
            if (d.c == BRANCH) { condbr++; auto& b = bias[r.pc]; if (taken) b.first++; else b.second++; }
            if (d.c == JALR) {
                bool ret = d.rd == 0 && (d.rs1 == 1 || d.rs1 == 5);
                jalr_all++; if (ret) jalr_ret++;
                else {
                    if (lastw_kind[d.rs1] == 1) jalr_const_any++;
                    bool in_tr = false;
                    for (size_t j = ds.size() - 1; j-- > 0; ) if (ds[j].rd == d.rs1) { in_tr = ds[j].c == AUIPC || ds[j].c == LUI; break; }
                    if (in_tr) jalr_const_tr++;
                }
            }
        }
        if (d.rd) lastw_kind[d.rd] = (d.c == AUIPC || d.c == LUI) ? 1 : 0;
        uint64_t page_of = r.pc >> 12;
        bool end = ends_always(d.c) || pcs.size() == TL || ((r.pc + len) >> 12) != page_of || (r.pc + len - 1) >> 12 != page_of
                   || (is_cti(d.c) && taken);
        if (end) {
            int ek = 0; uint64_t ret = 0;
            if (d.c == JAL) ek = 1;
            if (d.c == JALR) ek = (d.rd == 0 && (d.rs1 == 1 || d.rs1 == 5)) ? 3 : 2;
            if ((d.c == JAL || d.c == JALR) && (d.rd == 1 || d.rd == 5)) ret = ((r.pc + len) << 2) | (r.prv & 3);
            close(ek, ret);
        }
    }
    void report() {
        auto pk = [&](double x) { return 1e3 * x / (double)n; };
        uint64_t b99 = 0, b999 = 0;
        for (auto& kv : bias) { uint64_t t = kv.second.first + kv.second.second, m = std::max(kv.second.first, kv.second.second);
            if (m * 100 >= t * 99) b99 += t; if (m * 1000 >= t * 999) b999 += t; }
        std::printf("an-pred\tinsns=%llu\ttraces=%llu\tinternal=%llu", (unsigned long long)n, (unsigned long long)traces, (unsigned long long)internal);
        const char* nm[6] = {"last-ideal", "last-16K", "path-16K", "path-64K", "path-16K+ras", "path-64K+ras"};
        for (int m = 0; m < 6; m++) std::printf("\t%s=%llu/%llu/%llu/%llu/%llu", nm[m], (unsigned long long)mis[m][0],
            (unsigned long long)mis_exit[m][0], (unsigned long long)mis_exit[m][1], (unsigned long long)mis_exit[m][2], (unsigned long long)mis_exit[m][3]);
        std::printf("\tid_n=%llu\tid-last=%llu\tid-hyb=%llu\tid-hyb+ras=%llu\tid-hyb8K+ras=%llu\tid-gh16K+ras=%llu\tid-gh64K+ras=%llu\tid-p8-64K+ras=%llu\tyags-core=%llu\tyags-core-ind=%llu\tyags-core-ret=%llu\tyags-4x=%llu\tyags-4x-ind=%llu\tyags-4x-ret=%llu\tref-gs16K=%llu\tref-gs64K=%llu\tref-ind=%llu\tref-ret=%llu", (unsigned long long)id_n, (unsigned long long)id_mis[0], (unsigned long long)id_mis[1], (unsigned long long)id_mis[2],
            (unsigned long long)id_mis[3], (unsigned long long)id_mis[4], (unsigned long long)id_mis[5], (unsigned long long)id_mis[6], (unsigned long long)y_core.mis_dir, (unsigned long long)y_core.mis_ind, (unsigned long long)y_core.mis_ret,
            (unsigned long long)y_4x.mis_dir, (unsigned long long)y_4x.mis_ind, (unsigned long long)y_4x.mis_ret, (unsigned long long)ref_mis[0], (unsigned long long)ref_mis[1], (unsigned long long)ref_ind, (unsigned long long)ref_ret);
        std::printf("\texits=%llu/%llu/%llu/%llu\n", (unsigned long long)exits[0], (unsigned long long)exits[1], (unsigned long long)exits[2], (unsigned long long)exits[3]);
        std::printf("an-misc\tinsns=%llu\tcondbr=%llu\tbias99=%llu\tbias999=%llu\tstatic_br=%zu\tjalr=%llu\tret=%llu\tjalr_const_tr=%llu\tjalr_const_any=%llu\tpage_changes=%llu\n",
            (unsigned long long)n, (unsigned long long)condbr, (unsigned long long)b99, (unsigned long long)b999, bias.size(),
            (unsigned long long)jalr_all, (unsigned long long)jalr_ret, (unsigned long long)jalr_const_tr, (unsigned long long)jalr_const_any,
            (unsigned long long)page_changes);
        std::printf("an-ren\tinsns=%llu\tgroups=%llu\tg_uops=%llu\tsrcs=%llu\tsrc_in_grp=%llu\td1=%llu\td2=%llu\td3=%llu\tlivein=%llu\tdests=%llu\tdead_w=%llu\tsrc_in_tr=%llu\tdead_true=%llu\n",
            (unsigned long long)n, (unsigned long long)groups, (unsigned long long)g_uops, (unsigned long long)srcs, (unsigned long long)src_in_grp,
            (unsigned long long)dist[1], (unsigned long long)dist[2], (unsigned long long)dist[3], (unsigned long long)livein,
            (unsigned long long)dests, (unsigned long long)dead_w, (unsigned long long)src_in_tr, (unsigned long long)dead_true);
        (void)pk;
    }
};

int main(int argc, char** argv) {
    if (argc < 2) { std::fprintf(stderr, "usage: tracemodel <ckpt dir> [warm] [measure]\n"); return 2; }
    uint64_t warm = argc > 2 ? strtoull(argv[2], 0, 0) : 20000000, meas = argc > 3 ? strtoull(argv[3], 0, 0) : 50000000;
    // option A: 8 compact (72-bit) uops a 576-bit row; option B: 3 decoded uops a row; 16 K rows
    const uint64_t A = 8 * 16384, B = 3 * 16384;
    std::vector<Cfg> cfgs = {
        {"BB-A-1ring", false, A, 0, 14, false},       {"BB-B-1ring", false, B, 0, 14, false},
        {"SB-A-1ring", true, A, 0, 14, false},        {"SB-B-1ring", true, B, 0, 14, false},
        {"SB-A-fast/slow", true, A, A / 2, 14, false}, {"SB-B-fast/slow", true, B, B / 2, 14, false},
        {"SB-A-1ring-h8K", true, A, 0, 13, false},    {"SB-A-1ring-sfence", true, A, 0, 14, true},
        {"SB-16K-1ring", true, 16384, 0, 13, false},  {"SB-16K-fast/slow", true, 16384, 8192, 13, false},
        {"SB-A-1ring-nofencei", true, A, 0, 14, false, false}, {"SB-B-1ring-nofencei", true, B, 0, 14, false, false},
        // block models: 16 K slots (a block RAM store), 32 K, and option A's 128 K
        {"SB-16K-DM-b16", true, 16384, 0, 10, false, true, 16, 1}, {"SB-16K-DM-b8", true, 16384, 0, 11, false, true, 8, 1},
        {"SB-16K-2w-b16", true, 16384, 0, 9, false, true, 16, 2},  {"SB-16K-2w-b8", true, 16384, 0, 10, false, true, 8, 2},
        {"SB-32K-1ring", true, 32768, 0, 13, false},
        {"SB-32K-2w-b16", true, 32768, 0, 10, false, true, 16, 2}, {"SB-32K-2w-b8", true, 32768, 0, 11, false, true, 8, 2},
        {"SB-A-2w-b16", true, A, 0, 12, false, true, 16, 2},       {"SB-A-2w-b8", true, A, 0, 13, false, true, 8, 2},
        // the POR's store with an I$ in front of the L2 on its fill path
        {"SB-A-2w-b8-ic16K", true, A, 0, 13, false, true, 8, 2, 16}, {"SB-A-2w-b8-ic32K", true, A, 0, 13, false, true, 8, 2, 32},
        {"SB-A-2w-b8-ic64K", true, A, 0, 13, false, true, 8, 2, 64},
    };
    std::vector<Model> ms; for (auto& c : cfgs) ms.emplace_back(c);
    Analyzer an;

    bool text = std::strcmp(argv[1], "-") == 0; TextSrc ts; SimmervCtx* ctx = nullptr;
    if (text) { if (argc <= 3) meas = 0; }
    else {
        ctx = simmerv_create(1ull << 31);
        if (!ctx) { std::fprintf(stderr, "simmerv_create failed\n"); return 1; }
        simmerv_set_isa(ctx, true, true);
        simmerv_set_extensions(ctx, false, false, false);
        if (simmerv_load_ckpt(ctx, argv[1]) != 0) { std::fprintf(stderr, "load_ckpt %s failed\n", argv[1]); return 1; }
    }

    uint64_t fu[2][NFU] = {}, fi = 0, sfences = 0, fenceis = 0, traps = 0;
    Dec prev; bool have_prev[2] = {false, false};   // [0] BB adjacency, [1] SB adjacency
    bool fused_prev[2] = {false, false};
    SimmervRetire r;
    for (uint64_t k = 0; meas == 0 || k < warm + meas; k++) {
        if (text) { if (!ts.read(r)) break; }
        else if (simmerv_step_retire(ctx, &r) != 0) { std::fprintf(stderr, "step_retire failed at %llu\n", (unsigned long long)k); return 1; }
        bool cnt = k >= warm;
        if (k == warm) { for (auto& m : ms) m.counting = true; an.counting = true; }
        Dec d = decode(r.insn);
        for (auto& m : ms) m.step(r, d);
        an.step(r, d);
        if (!cnt) continue;
        if (r.trapped) { traps++; have_prev[0] = have_prev[1] = false; continue; }
        fi++; if (d.c == SFENCE) sfences++; if (d.c == FENCEI) fenceis++;
        uint32_t len = (r.insn & 3) == 3 ? 4 : 2; bool taken = r.next_pc != r.pc + len;
        for (int s = 0; s < 2; s++) {               // greedy: an instruction fuses at most once
            if (have_prev[s] && !fused_prev[s]) { int f = fuse(prev, d); if (f >= 0) { fu[s][f]++; fused_prev[s] = true; } else fused_prev[s] = false; }
            else fused_prev[s] = false;
        }
        have_prev[0] = !is_cti(d.c) && !ends_always(d.c);
        have_prev[1] = !(is_cti(d.c) && taken) && !ends_always(d.c);
        prev = d;
    }
    std::printf("#model\tinsns\tuses\tmisses\tfill_insn\tfill_cyc\tdlv_cyc\tearly\tflushes\tpromoted\tbuilt\tbuilt_len\thash_evict\twaste\texit_len\tfrag\tic_miss\tl2_miss\n");
    for (auto& m : ms)
        std::printf("%s\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\n", m.cfg.name,
            (unsigned long long)m.n, (unsigned long long)m.uses, (unsigned long long)m.misses, (unsigned long long)m.fill_insn,
            (unsigned long long)m.fill_cyc, (unsigned long long)m.dlv_cyc, (unsigned long long)m.early, (unsigned long long)m.flushes,
            (unsigned long long)m.promoted, (unsigned long long)m.built, (unsigned long long)m.built_len, (unsigned long long)m.hash_evict,
            (unsigned long long)(m.ring[0].waste + m.ring[1].waste), (unsigned long long)m.exit_len, (unsigned long long)m.frag, (unsigned long long)m.ic_miss, (unsigned long long)m.l2_miss);
    for (int s = 0; s < 2; s++) {
        std::printf("fusion-%s\t%llu", s ? "SB" : "BB", (unsigned long long)fi);
        for (int f = 0; f < NFU; f++) std::printf("\t%s=%llu", FU_NAME[f], (unsigned long long)fu[s][f]);
        std::printf("\n");
    }
    std::printf("stream\tinsns=%llu\ttraps=%llu\tsfence.vma=%llu\tfence.i=%llu\n", (unsigned long long)fi,
                (unsigned long long)traps, (unsigned long long)sfences, (unsigned long long)fenceis);
    an.report();
    if (ctx) simmerv_destroy(ctx);
    return 0;
}
