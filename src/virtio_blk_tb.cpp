// Build & run:
//   verilator --cc --exe --build -Mdir obj_dir_blk \
//     -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDSIGNAL \
//     -GSD_SLOW_HALF=3 -GSD_FAST_HALF=4 -GSD_INIT_TICKS=20   (halves >=3: miso_sync margin) \
//     --top-module virtio_blk_dma_top src/virtio_blk_dma_top.v src/virtio_blk.v src/sd_spi_host.v \
//     src/dma_master.v src/virtio_blk_tb.cpp
//   ./obj_dir_blk/Vvirtio_blk_dma_top
//
// Drives virtio_blk with a behavioral AXI slave (sparse 64-bit word DDR, bursts) for
// the vring + guest buffers, and the behavioral SD card (sd_card_model.h) on
// the SD pins as the persistent backing store. Exercises the full path:
//   1. T_IN  (read):  SD sector -> block buffer -> guest DATA buffer
//   2. T_OUT (write): guest DATA buffer -> block buffer -> SD sector
//   3. round trip: write a sector, then read it back, bytes match
// and first, with the slot empty: the card's init fails, and requests are answered, not held.
#include "Vvirtio_blk_dma_top.h"
#include "verilated.h"
#include "sd_spi_card_model.h"
#include <cstdio>
#include <cstdint>
#include <unordered_map>

// ---- sparse 8-byte-word memory (device AXI address space) -----------------
static std::unordered_map<uint32_t, uint64_t> g_mem;
static uint64_t mem_rd64(uint32_t addr) {
    auto it = g_mem.find(addr >> 3);
    return it == g_mem.end() ? 0 : it->second;
}
static void mem_wr64(uint32_t addr, uint64_t data, uint8_t strb) {
    uint64_t w = mem_rd64(addr);
    for (int b = 0; b < 8; b++)
        if (strb & (1u << b)) { w &= ~(0xffULL << (b*8)); w |= (data & (0xffULL << (b*8))); }
    g_mem[addr >> 3] = w;
}
static void mem_wr_bytes(uint32_t addr, const uint8_t* p, int n) {
    for (int i = 0; i < n; i++) {
        uint32_t a = addr + i;
        uint64_t w = mem_rd64(a & ~7u);
        w &= ~(0xffULL << ((a & 7) * 8));
        w |= ((uint64_t)p[i]) << ((a & 7) * 8);
        g_mem[(a & ~7u) >> 3] = w;
    }
}
static uint8_t mem_rd_byte(uint32_t a) { return (uint8_t)(mem_rd64(a & ~7u) >> ((a & 7) * 8)); }
static void mem_wr16(uint32_t a, uint16_t v){ uint8_t b[2]={(uint8_t)v,(uint8_t)(v>>8)}; mem_wr_bytes(a,b,2);}
static uint16_t mem_rd16(uint32_t a){ return mem_rd_byte(a) | (mem_rd_byte(a+1)<<8); }
static uint32_t mem_rd32(uint32_t a){ uint32_t v=0; for(int i=0;i<4;i++) v|=mem_rd_byte(a+i)<<(8*i); return v;}

static Vvirtio_blk_dma_top* dut;
static void check(bool ok, const char* m);
static SpiSdCard card;
static bool card_in = false;    // the slot is empty until Test 0 is done
// the AXI slave: one read burst and one write burst at a time, a beat a cycle
static bool s_rvalid = false; static uint32_t r_addr = 0; static int r_left = 0;
static bool w_act = false; static uint32_t w_addr = 0; static int w_left = 0;
static bool s_bvalid = false;

static void tick() {
    dut->sd_miso = card_in ? (card.miso & 1) : 1;   // an empty slot: MISO pulled high

    dut->m_axi_arready = !s_rvalid; dut->m_axi_awready = !w_act && !s_bvalid; dut->m_axi_wready = w_act;
    dut->m_axi_rvalid = s_rvalid; dut->m_axi_rdata = mem_rd64(r_addr);
    dut->m_axi_rresp = 0; dut->m_axi_rlast = r_left == 0; dut->m_axi_rid = 1;
    dut->m_axi_bvalid = s_bvalid; dut->m_axi_bresp = 0; dut->m_axi_bid = 1;
    dut->clock = 0; dut->eval();

    bool ar_hs = dut->m_axi_arvalid && dut->m_axi_arready;
    bool aw_hs = dut->m_axi_awvalid && dut->m_axi_awready;
    bool w_hs  = dut->m_axi_wvalid  && dut->m_axi_wready;
    bool r_hs  = dut->m_axi_rvalid  && dut->m_axi_rready;
    bool b_hs  = dut->m_axi_bvalid  && dut->m_axi_bready;
    uint32_t araddr = dut->m_axi_araddr, awaddr = dut->m_axi_awaddr;
    int arlen = dut->m_axi_arlen, awlen = dut->m_axi_awlen;
    uint64_t wdata = dut->m_axi_wdata; uint8_t wstrb = dut->m_axi_wstrb; bool wlast = dut->m_axi_wlast;

    dut->clock = 1; dut->eval();

    if (r_hs) { if (r_left == 0) s_rvalid = false; else { r_left--; r_addr += 8; } }
    if (ar_hs) { r_addr = araddr; r_left = arlen; s_rvalid = true; }
    if (b_hs) s_bvalid = false;
    if (aw_hs) { w_act = true; w_addr = awaddr; w_left = awlen; }
    if (w_hs) {
        mem_wr64(w_addr, wdata, wstrb); w_addr += 8;
        check(wlast == (w_left == 0), "a write burst's wlast is not on its last beat");
        if (wlast) { w_act = false; s_bvalid = true; } else w_left--;
    }

    if (card_in) card.clock_edge(dut->sd_sck, dut->sd_cs_n, dut->sd_mosi);
}

// ---- vring layout (device addresses) --------------------------------------
// The device sees guest physical addresses inside the DRAM window and emits the AXI address
// PA ^ 0x8000_0000 (dram_window.vh): this bench's memory is keyed by that AXI address, so
// its offsets below are what the device's bus carries, and GUEST + offset is what the
// descriptors and queue registers carry.
static const uint64_t GUEST = 0x80000000ull;
static const uint32_t DESC = 0x2000, AVAIL = 0x3000, USED = 0x4000;
static const uint32_t HDR = 0x5000, DATA = 0x6000, STATUS = 0x7000;
static const uint16_t F_NEXT = 1, F_WRITE = 2;

static void set_desc(int i, uint64_t addr, uint32_t len, uint16_t flags, uint16_t next) {
    uint8_t b[16];
    uint64_t pa = GUEST + addr;
    for (int k=0;k<8;k++) b[k]=(uint8_t)(pa>>(8*k));
    for (int k=0;k<4;k++) b[8+k]=(uint8_t)(len>>(8*k));
    b[12]=(uint8_t)flags; b[13]=(uint8_t)(flags>>8);
    b[14]=(uint8_t)next;  b[15]=(uint8_t)(next>>8);
    mem_wr_bytes(DESC + i*16, b, 16);
}
static void set_blk_hdr(uint32_t type, uint64_t sector) {
    uint8_t b[16] = {0};
    for (int k=0;k<4;k++) b[k]=(uint8_t)(type>>(8*k));
    for (int k=0;k<8;k++) b[8+k]=(uint8_t)(sector>>(8*k));
    mem_wr_bytes(HDR, b, 16);
}

static int fails = 0;
static void check(bool ok, const char* m) { if(!ok){ printf("FAIL: %s\n",m); fails++; } }

static long run_request(uint16_t avail_idx, uint16_t expect_used_idx, long budget = 3000000) {
    mem_wr16(AVAIL + 0, 0);
    mem_wr16(AVAIL + 4 + (avail_idx-1)*2, 0);      // avail.ring[slot] = head desc 0
    mem_wr16(AVAIL + 2, avail_idx);                // avail.idx (publish)
    dut->queue_notify_pulse = 1; dut->queue_notify_value = 0; tick();
    dut->queue_notify_pulse = 0;
    for (long i = 0; i < budget; i++) {            // the default covers SD init + xfer
        tick();
        if (mem_rd16(USED + 2) == expect_used_idx) return i;
    }
    check(false, "request timed out (used.idx never advanced)");
    return budget;
}

// Reset the device (and its SD host, which then initialises the card again), then set the
// queue up as a driver does, its rings empty.
static void start() {
    dut->reset = 1; dut->device_status = 0; dut->queue_notify_pulse = 0;
    dut->queue_num = 0; dut->queue_ready = 0;
    dut->queue_desc = 0; dut->queue_driver = 0; dut->queue_device = 0;
    for (int i = 0; i < 8; i++) tick();
    dut->reset = 0;
    mem_wr16(AVAIL + 2, 0); mem_wr16(USED + 2, 0);
    dut->queue_num = 8; dut->queue_ready = 1;
    dut->queue_desc = GUEST + DESC; dut->queue_driver = GUEST + AVAIL; dut->queue_device = GUEST + USED;
    dut->device_status = 0x0f; // ACK|DRIVER|FEATURES_OK|DRIVER_OK
    for (int i = 0; i < 4; i++) tick();
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    dut = new Vvirtio_blk_dma_top;

    // ---- Test 0: no card. Nothing answers ACMD41, the init gives up, and the device answers
    //      every request: the capacity is 0, so GET_ID (udev's serial read) and a read are IOERR.
    start();
    set_blk_hdr(8 /*T_GET_ID*/, 0);
    set_desc(0, HDR, 16, F_NEXT, 1); set_desc(1, DATA, 20, F_NEXT | F_WRITE, 2); set_desc(2, STATUS, 1, F_WRITE, 0);
    mem_wr_bytes(STATUS, (const uint8_t*)"\xff", 1);
    long t = run_request(1, 1, 50000000);           // after the init has given up
    printf("no card: the init gave up and GET_ID was answered after %ld cycles\n", t);
    check(mem_rd_byte(STATUS) == 1, "no card: GET_ID status == S_IOERR");
    set_blk_hdr(0 /*T_IN*/, 3);
    set_desc(0, HDR, 16, F_NEXT, 1); set_desc(1, DATA, 512, F_NEXT | F_WRITE, 2); set_desc(2, STATUS, 1, F_WRITE, 0);
    mem_wr_bytes(STATUS, (const uint8_t*)"\xff", 1);
    run_request(2, 2);
    check(mem_rd_byte(STATUS) == 1, "no card: read status == S_IOERR");
    check(dut->capacity_sectors == 0, "no card: capacity == 0");

    card_in = true;   // the card goes in; the device starts over and initialises it
    start();

    // ---- Test 1: READ (T_IN) SD sector 3 -> DATA buffer -------------------
    const uint32_t SECT = 3;
    std::array<uint8_t,512> patt;
    for (int i = 0; i < 512; i++) patt[i] = (uint8_t)(i*7 + 1);
    card.store[SECT] = patt;

    set_blk_hdr(0 /*T_IN*/, SECT);
    set_desc(0, HDR,    16,  F_NEXT,            1);
    set_desc(1, DATA,   512, F_NEXT | F_WRITE,  2);
    set_desc(2, STATUS, 1,   F_WRITE,           0);
    for (int i = 0; i < 512; i++) mem_wr_bytes(DATA + i, (const uint8_t*)"\0", 1);
    run_request(1, 1);

    bool data_ok = true;
    for (int i = 0; i < 512; i++) if (mem_rd_byte(DATA + i) != patt[i]) data_ok = false;
    check(data_ok, "read: DATA buffer == SD sector");
    check(mem_rd_byte(STATUS) == 0, "read: status == S_OK");
    check(mem_rd16(USED + 4) == 0, "read: used.ring[0].id == head desc 0");
    check(mem_rd32(USED + 8) == 513, "read: used.ring[0].len == 512+1");

    // ---- Test 2: WRITE (T_OUT) DATA buffer -> SD sector 5 -----------------
    const uint32_t SECT2 = 5;
    std::array<uint8_t,512> patt2;
    for (int i = 0; i < 512; i++) patt2[i] = (uint8_t)(i ^ 0xa5);
    mem_wr_bytes(DATA, patt2.data(), 512);
    set_blk_hdr(1 /*T_OUT*/, SECT2);
    set_desc(0, HDR,    16,  F_NEXT,   1);
    set_desc(1, DATA,   512, F_NEXT,   2);
    set_desc(2, STATUS, 1,   F_WRITE,  0);
    mem_wr_bytes(STATUS, (const uint8_t*)"\xff", 1);
    run_request(2, 2);

    check(card.store.count(SECT2) && card.store[SECT2] == patt2,
          "write: SD sector == DATA buffer");
    check(mem_rd_byte(STATUS) == 0, "write: status == S_OK");
    check(mem_rd32(USED + 8 + 8) == 1, "write: used.ring[1].len == 1 (status only)");

    // ---- Test 3: round trip -- write sector 9, read it back ---------------
    const uint32_t SECT3 = 9;
    std::array<uint8_t,512> patt3;
    for (int i = 0; i < 512; i++) patt3[i] = (uint8_t)(0x13 + i*5 + (i>>5));
    mem_wr_bytes(DATA, patt3.data(), 512);
    set_blk_hdr(1 /*T_OUT*/, SECT3);
    set_desc(0, HDR, 16, F_NEXT, 1); set_desc(1, DATA, 512, F_NEXT, 2); set_desc(2, STATUS, 1, F_WRITE, 0);
    run_request(3, 3);

    for (int i = 0; i < 512; i++) mem_wr_bytes(DATA + i, (const uint8_t*)"\0", 1);
    set_blk_hdr(0 /*T_IN*/, SECT3);
    set_desc(0, HDR, 16, F_NEXT, 1); set_desc(1, DATA, 512, F_NEXT | F_WRITE, 2); set_desc(2, STATUS, 1, F_WRITE, 0);
    run_request(4, 4);

    bool rt_ok = true;
    for (int i = 0; i < 512; i++) if (mem_rd_byte(DATA + i) != patt3[i]) rt_ok = false;
    check(rt_ok, "round trip: read-back == written");

    // ---- Test 4: multi-sector READ (4 contiguous sectors -> one CMD18) ----
    {
        const uint32_t MSECT = 40; const int N = 4;
        std::array<uint8_t,512> mp[N];
        for (int s = 0; s < N; s++) {
            for (int i = 0; i < 512; i++) mp[s][i] = (uint8_t)(s*53 + i*3 + 7);
            card.store[MSECT + s] = mp[s];
        }
        set_blk_hdr(0 /*T_IN*/, MSECT);
        set_desc(0, HDR,    16,    F_NEXT,           1);
        set_desc(1, DATA,   512*N, F_NEXT | F_WRITE, 2);
        set_desc(2, STATUS, 1,     F_WRITE,          0);
        for (int i = 0; i < 512*N; i++) mem_wr_bytes(DATA + i, (const uint8_t*)"\0", 1);
        run_request(5, 5);
        bool ok = true;
        for (int s = 0; s < N; s++)
            for (int i = 0; i < 512; i++)
                if (mem_rd_byte(DATA + s*512 + i) != mp[s][i]) ok = false;
        check(ok, "multi-read: 4 sectors == SD store");
        check(mem_rd_byte(STATUS) == 0, "multi-read: status == S_OK");
    }

    // ---- Test 5: multi-sector WRITE (4 contiguous sectors -> one CMD25) ----
    {
        const uint32_t MSECT = 60; const int N = 4;
        std::array<uint8_t,512> mp[N];
        for (int s = 0; s < N; s++)
            for (int i = 0; i < 512; i++) mp[s][i] = (uint8_t)(0xA0 ^ (s*7) ^ i);
        for (int s = 0; s < N; s++) mem_wr_bytes(DATA + s*512, mp[s].data(), 512);
        set_blk_hdr(1 /*T_OUT*/, MSECT);
        set_desc(0, HDR,    16,    F_NEXT,  1);
        set_desc(1, DATA,   512*N, F_NEXT,  2);
        set_desc(2, STATUS, 1,     F_WRITE, 0);
        run_request(6, 6);
        bool ok = true;
        for (int s = 0; s < N; s++)
            if (!card.store.count(MSECT + s) || card.store[MSECT + s] != mp[s]) ok = false;
        check(ok, "multi-write: 4 SD sectors == DATA buffer");
        check(mem_rd_byte(STATUS) == 0, "multi-write: status == S_OK");
    }

    // ---- Test 6: the driver resets the device (status 0, the SD host runs on) at points of a
    //      4-sector read, then reads or writes other sectors. They must get their own data. -------
    {
        std::array<uint8_t,512> a[4], b[4];
        for (int s = 0; s < 4; s++) for (int i = 0; i < 512; i++) { a[s][i] = (uint8_t)(s*17 + i*11 + 3); b[s][i] = (uint8_t)(0xC0 ^ (s*29) ^ (i*3)); }
        int rd_bad = 0, wr_bad = 0, n = 0;
        for (long cut = 500; cut < 200000; cut += 9973, n++) {
            const bool write = n & 1;
            for (int s = 0; s < 4; s++) { card.store[80 + s] = a[s]; card.store[90 + s] = write ? a[0] : b[s]; }
            for (int k = 0; k < 2; k++) {                       // the read that is cut off, then the next request
                dut->device_status = 0; for (int i = 0; i < 100; i++) tick();
                mem_wr16(AVAIL + 2, 0); mem_wr16(USED + 2, 0);
                dut->device_status = 0x0f; tick();
                const bool w = k == 1 && write;
                for (int s = 0; s < 4; s++) mem_wr_bytes(DATA + s*512, w ? b[s].data() : std::array<uint8_t,512>{}.data(), 512);
                set_blk_hdr(w ? 1 /*T_OUT*/ : 0 /*T_IN*/, k == 0 ? 80 : 90);
                set_desc(0, HDR, 16, F_NEXT, 1); set_desc(1, DATA, 512*4, w ? F_NEXT : F_NEXT | F_WRITE, 2); set_desc(2, STATUS, 1, F_WRITE, 0);
                mem_wr_bytes(STATUS, (const uint8_t*)"\xff", 1);
                if (k == 0) {
                    mem_wr16(AVAIL + 4, 0); mem_wr16(AVAIL + 2, 1);
                    dut->queue_notify_pulse = 1; tick(); dut->queue_notify_pulse = 0;
                    for (long i = 0; i < cut; i++) tick();
                } else run_request(1, 1);
            }
            bool ok = mem_rd_byte(STATUS) == 0;
            for (int s = 0; s < 4; s++)
                if (write) ok = ok && card.store[90 + s] == b[s];
                else for (int i = 0; i < 512; i++) ok = ok && mem_rd_byte(DATA + s*512 + i) == b[s][i];
            if (!ok) (write ? wr_bad : rd_bad)++;
        }
        printf("device reset within a read: %d cut off, wrong after it: %d reads, %d writes\n", n, rd_bad, wr_bad);
        check(rd_bad == 0, "device reset: the next read got other sectors");
        check(wr_bad == 0, "device reset: the next write did not reach its sectors");
    }

    printf("%s (%d failure(s))\n", fails ? "virtio_blk: FAIL" : "virtio_blk: PASS", fails);
    delete dut;
    return fails ? 1 : 0;
}
