// mmio -- accesses below DRAM, by address: holes, the read-only windows, the local SRAM, and atomics
// on device registers.
//
// Where no device is, a load returns 0 and a write is dropped, as by a read-only window. Such a
// write once got no accept: it stayed in the store queue, and the hart stopped behind it. The
// holes border on what is decoded; the SRAM, below DRAM like the devices, is memory. A word
// atomic on a device once named the containing doubleword, as one to memory does, and so reached the
// register below its own. Bare-metal M-mode. Prints `mmio: ok`; a hang prints nothing.

typedef unsigned char  uint8_t;
typedef unsigned int   uint32_t;
typedef unsigned long  uint64_t;

#define UART      ((volatile uint8_t *)0x10000000)
#define LSR_THRE  0x20
static void putc_(uint8_t c) { while (!(UART[5] & LSR_THRE)); UART[0] = c; }
static void puts_(const char *s) { while (*s) { if (*s == '\n') putc_('\r'); putc_(*s++); } }
static void puthex(uint64_t v) { for (int i = 60; i >= 0; i -= 4) putc_("0123456789abcdef"[(v >> i) & 15]); }

#define R32(a)      (*(volatile uint32_t *)(a))
#define R64(a)      (*(volatile uint64_t *)(a))
#define SWAP32(a,v) __atomic_exchange_n(&R32(a), v, __ATOMIC_RELAXED)
#define SWAP64(a,v) __atomic_exchange_n(&R64(a), v, __ATOMIC_RELAXED)

static void check(uint64_t a, uint64_t got, uint64_t want) {
    if (got == want) return;
    puts_("mmio: FAIL at "); puthex(a); puts_(": "); puthex(got); puts_(", not "); puthex(want); puts_("\n");
    for (;;);
}

// whether the doubleword at a holds what is written to it, by a store and by an atomic
static void writes(uint64_t a, int kept) {
    uint64_t v = R64(a);
    R64(a) = ~v;        check(a, R64(a), kept ? ~v : v);
    R64(a) = v;         check(a, SWAP64(a, ~v), v);
                        check(a, R64(a), kept ? ~v : v);
    R64(a) = v;
    uint32_t w = R32(a + 4);
    R32(a + 4) = ~w;    check(a + 4, R32(a + 4), kept ? ~w : w);
}

static const uint64_t hole[] = { 0x1000, 0x02010000, 0x10000010, 0x10001000, 0x10008000, 0x6ffffff8, 0x70040000, 0x7ffffff8 };
static const uint64_t ro[]   = { 0x1000e000, 0x1000f000 };     // the integrity log, the build id
static const uint64_t sram[] = { 0x70000000, 0x7003fff8 };

// word atomics on registers in the upper half of a doubleword: the value read is the register's, and
// the register below keeps its own
static void atomics(void) {
    R64(0x02004000) = 0x0123456789abcdef;                              // CLINT: mtimecmp
    check(0x02004004, SWAP32(0x02004004, 0x11223344), 0x01234567);
    check(0x02004000, R64(0x02004000), 0x1122334489abcdef);
    R64(0x0200bff8) = 0x755660000;                                     // mtime, which counts on
    check(0x0200bffc, SWAP32(0x0200bffc, 9), 7);
    check(0x0200bff8, R64(0x0200bff8) >> 16, 0x95566);
    R32(0x0c000004) = 6;                                               // PLIC: a source's priority
    check(0x0c000004, SWAP32(0x0c000004, 2), 6);
    check(0x0c000004, R32(0x0c000004), 2);
    R32(0x0c201000) = 3;                                               // the threshold, below claim / complete
    SWAP32(0x0c201004, 0);
    check(0x0c201000, R32(0x0c201000), 3);
}

int main(void) {
    for (uint64_t i = 0; i < sizeof hole / 8; i++) { writes(hole[i], 0); check(hole[i], R64(hole[i]), 0); }
    for (uint64_t i = 0; i < sizeof ro / 8; i++)   writes(ro[i], 0);
    for (uint64_t i = 0; i < sizeof sram / 8; i++) {
        writes(sram[i], 1);
        R64(sram[i]) = 1;
        __asm__ volatile ("cbo.zero (%0)" :: "r"(sram[i]) : "memory");
        check(sram[i], R64(sram[i]), 0);
    }
    atomics();
    puts_("mmio: ok\n");
    for (;;);
}
