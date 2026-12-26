// remap -- a page table entry changes to another page with the other U bit, without sfence.vma.
//
// Until the sfence.vma a fetch may use the old entry or the new one, each as a whole. The mode that
// only the new entry allows takes a page fault or runs the new page, never the old page. The I$ hits
// on the virtual tag alone: a line fetched under the old entry once served this fetch while the iMMU
// checked the new entry. For each direction, prints what ran before the change, after it and after
// the sfence.vma (1: the old page, 2: the new page, 0: a page fault), then `remap: ok`.

typedef unsigned char  uint8_t;
typedef unsigned long  uint64_t;

#define UART      ((volatile uint8_t *)0x10000000)
#define LSR_THRE  0x20
static void putc_(uint8_t c) { while (!(UART[5] & LSR_THRE)); UART[0] = c; }
static void puts_(const char *s) { while (*s) { if (*s == '\n') putc_('\r'); putc_(*s++); } }

#define LEAF      0xcf                     // D A X W R V
#define USER      0x10
#define SPP       0x100                    // sstatus: sret returns to S-mode
#define VA        0x40000000UL             // the page that changes

// page tables, in .data: crt0.s zeroes .bss by doublewords from wherever it starts, and a misaligned
// store across a page traps
#define TABLE(t)  static volatile uint64_t t[512] __attribute__((aligned(4096), section(".data")))
TABLE(l2); TABLE(l1); TABLE(l0);
extern char page[2][4096];
__asm__ (".balign 4096; page: li a0, 1; ebreak; .balign 4096; li a0, 2; ebreak; .balign 4096");

// runs the page at VA in S-mode (spp = SPP) or in U-mode (0)
static uint64_t run(uint64_t spp) {
    register uint64_t a0 __asm__("a0") = 0;
    __asm__ volatile ("la t0, 1f; csrw stvec, t0; csrw sepc, %1; csrc sstatus, %2; csrs sstatus, %3; sret; .balign 4; 1:"
                      : "+r"(a0) : "r"(VA), "r"(SPP), "r"(spp) : "t0", "memory");
    return a0;
}

int main(void) {
    int ok = 1;
    l2[0] = LEAF;                                             // the devices...
    l2[2] = 0x80000000UL >> 2 | LEAF;                         // ...and this program
    l2[1] = (uint64_t)l1 >> 2 | 1;
    l1[0] = (uint64_t)l0 >> 2 | 1;
    __asm__ volatile ("csrw satp, %0; sfence.vma; csrw medeleg, %1; csrc mstatus, %2; csrs mstatus, %3;"
                      "la t0, 1f; csrw mepc, t0; mret; 1:"    // in S-mode from here on
                      :: "r"(8UL << 60 | (uint64_t)l2 >> 12), "r"(1 << 12 | 1 << 3), "r"(3 << 11), "r"(1 << 11) : "t0", "memory");
    for (uint64_t from = 0; from <= SPP; from += SPP) {       // the mode that the old entry allows
        uint64_t to = SPP - from, ran[3];
        l0[0] = (uint64_t)page[0] >> 2 | LEAF | (from ? 0 : USER);
        __asm__ volatile ("sfence.vma");
        ran[0] = run(from);
        l0[0] = (uint64_t)page[1] >> 2 | LEAF | (to ? 0 : USER);
        ran[1] = run(to);
        __asm__ volatile ("sfence.vma");
        ran[2] = run(to);
        puts_(from ? "remap: S to U" : "remap: U to S");
        for (int i = 0; i < 3; i++) { putc_(' '); putc_('0' + ran[i]); }
        puts_("\n");
        ok &= ran[0] == 1 && ran[1] != 1 && ran[2] == 2;
    }
    puts_(ok ? "remap: ok\n" : "remap: FAIL\n");
    for (;;);
}
