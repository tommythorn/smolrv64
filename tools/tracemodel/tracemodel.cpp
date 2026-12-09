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
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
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
    default: break;
    }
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
struct Cfg { const char* name; bool sb; uint64_t slots; uint64_t fast; uint32_t hbits; bool flush_sfence; bool flush_fencei = true; };

struct Trace { uint64_t key = 0, abs = 0, seq = 0; uint32_t len = 0; uint8_t ring = 0, uses = 0; bool live = false;
               int8_t tab = -1; uint32_t slot = 0; std::vector<uint64_t> pcs; };

struct Ring { uint64_t size = 0, head = 0, waste = 0; std::deque<std::pair<int, uint64_t>> order; };   // {id, seq}, oldest first

struct Model {
    Cfg cfg; std::vector<Trace> tr; std::vector<int> freeids; Ring ring[2]; std::vector<int> h[2];
    uint64_t seq = 0; bool counting = false;
    // the stream position: following a trace (cur >= 0), building one (bld), or at a start
    int cur = -1; uint64_t cur_seq = 0; uint32_t idx = 0; bool building = false; Trace bt; uint64_t lines[LBUF] = {}; int lnext = 0;
    // counts
    uint64_t n = 0, uses = 0, misses = 0, fill_insn = 0, fill_cyc = 0, dlv_cyc = 0, early = 0, flushes = 0,
             promoted = 0, built = 0, built_len = 0, hash_evict = 0, exit_len = 0;

    explicit Model(const Cfg& c) : cfg(c) {
        ring[0].size = c.fast ? c.fast : c.slots; ring[1].size = c.fast ? c.slots - c.fast : 0;
        h[0].assign(1u << c.hbits, -1); h[1].assign(1u << c.hbits, -1);
    }
    uint32_t hix(int t, uint64_t k) const {
        uint64_t m = (1ull << cfg.hbits) - 1, p = k >> 3;   // k = {pc, prv}: drop prv and the halfword bit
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
        for (int t = 0; t < 2; t++) { int id = h[t][hix(t, k)]; if (id >= 0 && tr[id].live && tr[id].key == k) return id; }
        return -1;
    }
    void insert(Trace&& nt) {
        int id; if (!freeids.empty()) { id = freeids.back(); freeids.pop_back(); } else { id = (int)tr.size(); tr.emplace_back(); }
        tr[id] = std::move(nt); Trace& t = tr[id]; t.live = true; t.seq = ++seq; t.ring = 0; t.uses = 1;
        if (counting) { built++; built_len += t.len; }
        // a slot naming this key, else an empty or dead one, else the older of the two
        int pick = -1; uint32_t s[2] = {hix(0, t.key), hix(1, t.key)};
        for (int k = 0; k < 2 && pick < 0; k++) { int o = h[k][s[k]]; if (o >= 0 && tr[o].live && tr[o].key == t.key) pick = k; }
        for (int k = 0; k < 2 && pick < 0; k++) { int o = h[k][s[k]]; if (o < 0 || !tr[o].live) pick = k; }
        if (pick < 0) pick = tr[h[0][s[0]]].seq < tr[h[1][s[1]]].seq ? 0 : 1;
        int old = h[pick][s[pick]];
        if (old >= 0 && tr[old].live) { if (counting && tr[old].key != t.key) hash_evict++; kill(old); }
        t.tab = (int8_t)pick; t.slot = s[pick]; h[pick][s[pick]] = id;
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
            if (id >= 0) { cur = id; cur_seq = tr[id].seq; idx = 0; if (tr[id].uses < 255) tr[id].uses++; if (counting) uses++; }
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
            if (counting) { fill_insn++; fill_cyc += 1 + (line_hit(r.pc) ? 0 : FILL_LAT); } else line_hit(r.pc);
            bt.pcs.push_back(r.pc); bt.len++;
            uint64_t page = bt.pcs[0] >> 12;
            bool end = ends_always(d.c) || bt.len == MAXL || ((r.pc + len) >> 12) != page || (r.pc + len - 1) >> 12 != page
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
    };
    std::vector<Model> ms; for (auto& c : cfgs) ms.emplace_back(c);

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
        if (k == warm) for (auto& m : ms) m.counting = true;
        Dec d = decode(r.insn);
        for (auto& m : ms) m.step(r, d);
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
    std::printf("#model\tinsns\tuses\tmisses\tfill_insn\tfill_cyc\tdlv_cyc\tearly\tflushes\tpromoted\tbuilt\tbuilt_len\thash_evict\twaste\texit_len\n");
    for (auto& m : ms)
        std::printf("%s\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\t%llu\n", m.cfg.name,
            (unsigned long long)m.n, (unsigned long long)m.uses, (unsigned long long)m.misses, (unsigned long long)m.fill_insn,
            (unsigned long long)m.fill_cyc, (unsigned long long)m.dlv_cyc, (unsigned long long)m.early, (unsigned long long)m.flushes,
            (unsigned long long)m.promoted, (unsigned long long)m.built, (unsigned long long)m.built_len, (unsigned long long)m.hash_evict,
            (unsigned long long)(m.ring[0].waste + m.ring[1].waste), (unsigned long long)m.exit_len);
    for (int s = 0; s < 2; s++) {
        std::printf("fusion-%s\t%llu", s ? "SB" : "BB", (unsigned long long)fi);
        for (int f = 0; f < NFU; f++) std::printf("\t%s=%llu", FU_NAME[f], (unsigned long long)fu[s][f]);
        std::printf("\n");
    }
    std::printf("stream\tinsns=%llu\ttraps=%llu\tsfence.vma=%llu\tfence.i=%llu\n", (unsigned long long)fi,
                (unsigned long long)traps, (unsigned long long)sfences, (unsigned long long)fenceis);
    if (ctx) simmerv_destroy(ctx);
    return 0;
}
