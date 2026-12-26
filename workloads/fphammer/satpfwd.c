// satpfwd -- a store, a write of satp to another address space, a load of the same virtual address.
//
// The store queue forwards on the virtual page, and a committed store outlives the redirect of
// the satp write. A store of the old address space must not answer a load of the new one.
// Uncached stores (Svpbmt NC) in front of the store, each to a line that no cache holds, keep it
// in the queue across the write.
//
// M-mode with MPRV set and MPP = S: satp translates the window's loads and stores, not its fetches.
// Each count of uncached stores runs with a fence before the write and without one.
// Prints `satpfwd: ok`.

typedef unsigned char  uint8_t;
typedef unsigned long  uint64_t;

#define UART      ((volatile uint8_t *)0x10000000)
#define LSR_THRE  0x20
static void putc_(uint8_t c) { while (!(UART[5] & LSR_THRE)); UART[0] = c; }
static void puts_(const char *s) { while (*s) { if (*s == '\n') putc_('\r'); putc_(*s++); } }
static void putdec(uint64_t v) { char b[24]; int n = 0; do { b[n++] = '0' + v % 10; v /= 10; } while (v); while (n) putc_(b[--n]); }

#define VA_X   0x40000000UL     // 2 MiB: PA_A in address space 1, PA_B in address space 2
#define VA_NC  0x40200000UL     // 2 MiB: uncached memory in both
#define PA_A   0x80200000UL
#define PA_B   0x80400000UL
#define PA_NC  0x80600000UL
#define STEP   4160             // from one uncached store to the next
#define PTR(pa)       ((uint64_t)(pa) >> 12 << 10 | 0x01)
#define LEAF(pa)      ((uint64_t)(pa) >> 12 << 10 | 0xcf)       // V R W X A D, U=0
#define NC            (1UL << 61)
#define SATP(asid, t) (8UL << 60 | (uint64_t)(asid) << 44 | (uint64_t)(t) >> 12)

static uint64_t root[3][512] __attribute__((aligned(4096)));    // by ASID
static uint64_t mid[3][512]  __attribute__((aligned(4096)));

// All in registers: with MPRV set a spill would go through satp too.
#define WINDOW(FENCE)                                                          \
    "csrw   satp, %[a]\n sfence.vma\n"                                         \
    "csrs   mstatus, %[mprv]\n"                                                \
    "ld     %[r], 0(%[x])\n ld %[r], 0(%[top])\n fence\n"  /* fill the TLB */  \
    "1: sd  zero, 0(%[nc])\n add %[nc], %[nc], %[step]\n addi %[n], %[n], -1\n bnez %[n], 1b\n" \
    "sd     %[v], 0(%[x])\n"                               /* address space 1 */ \
    FENCE                                                                      \
    "csrw   satp, %[b]\n"                                                      \
    "ld     %[r], 0(%[x])\n"                               /* address space 2 */ \
    "csrc   mstatus, %[mprv]\n"
#define RUN(FENCE) __asm__ volatile (WINDOW(FENCE)                             \
    : [r] "=&r"(r), [n] "+&r"(n), [nc] "+&r"(nc)                               \
    : [a] "r"(SATP(1, root[1])), [b] "r"(SATP(2, root[2])), [x] "r"(VA_X), [v] "r"(1UL), \
      [top] "r"(VA_NC + 0x1ffff8), [step] "r"((uint64_t)STEP), [mprv] "r"(1UL << 17) : "memory")

int main(void) {
    uint64_t bad = 0, nc = VA_NC;
    for (int s = 1; s <= 2; s++) {
        root[s][VA_X >> 30] = PTR(mid[s]);
        mid[s][0] = LEAF(s == 1 ? PA_A : PA_B);
        mid[s][1] = LEAF(PA_NC) | NC;
    }
    __asm__ volatile ("csrs 0x30a, %0" :: "r"(1UL << 62));      // menvcfg.PBMTE
    __asm__ volatile ("csrs mstatus, %0" :: "r"(1UL << 11));    // MPP = S
    for (uint64_t k = 1; k <= 8; k++)
        for (int fence = 1; fence >= 0; fence--) {
            uint64_t r, n = k;
            *(volatile uint64_t *)PA_A = 0;
            *(volatile uint64_t *)PA_B = 2;
            if (fence) RUN("fence\n"); else RUN("");
            if (r != 2 || *(volatile uint64_t *)PA_A != 1 || *(volatile uint64_t *)PA_B != 2) {
                bad++;
                puts_("satpfwd: "); putdec(k); puts_(fence ? " uncached stores, fence: read " : " uncached stores: read "); putdec(r); puts_("\n");
            }
        }
    puts_(bad ? "satpfwd: FAIL\n" : "satpfwd: ok\n");
    for (;;);
}
