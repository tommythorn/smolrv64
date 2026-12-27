// sramnc -- uncached stores to the on-chip SRAM.
//
// A store through a page that Svpbmt marks NC or IO must change only its own bytes of the SRAM's
// 64-byte line. Runs in M-mode; the stores translate as S-mode's (MPRV). Prints `sramnc: ok`.

typedef unsigned char  uint8_t;
typedef unsigned long  uint64_t;

#define UART      ((volatile uint8_t *)0x10000000)
#define LSR_THRE  0x20
static void putc_(uint8_t c) { while (!(UART[5] & LSR_THRE)); UART[0] = c; }
static void puts_(const char *s) { while (*s) { if (*s == '\n') putc_('\r'); putc_(*s++); } }
static void puthex(uint64_t v) { for (int i = 60; i >= 0; i -= 4) putc_("0123456789abcdef"[v >> i & 15]); }

#define LINE  ((volatile uint64_t *)0x70001000)
#define STORE(op) __asm__ volatile ("csrs mstatus, %0; " op " %1, 0(%2); csrc mstatus, %0" \
                                    :: "r"(1ul << 17), "r"(v), "r"(va) : "memory")

static uint64_t root[512] __attribute__((aligned(4096)));

int main(void) {
    int bad = 0;
    // Sv39 gigapages: VA (t + 1) << 30 maps PA 0x4000_0000 with PBMT = t (0 PMA, 1 NC, 2 IO)
    for (uint64_t t = 0; t < 3; t++) root[t + 1] = t << 61 | 0x40000000 >> 2 | 0xc7;
    __asm__ volatile ("csrs 0x30a, %0" :: "r"(1ul << 62));                              // menvcfg.PBMTE
    __asm__ volatile ("csrw satp, %0; sfence.vma" :: "r"(8ul << 60 | (uint64_t)root >> 12) : "memory");
    __asm__ volatile ("csrc mstatus, %0; csrs mstatus, %1" :: "r"(3ul << 11), "r"(1ul << 11));   // MPP = S

    for (uint64_t t = 0; t < 3; t++)
        for (int lg = 0; lg < 4; lg++)
            for (uint64_t off = 0; off < 64; off += 1ul << lg) {
                uint64_t want[8], v = 0xf1e2d3c4b5a69788, va = ((t + 1) << 30) + 0x30001000 + off;
                for (int i = 0; i < 8; i++) LINE[i] = want[i] = 0x0101010101010101 * (i + 1);
                __asm__ volatile ("fence; cbo.flush (%0); fence" :: "r"(LINE) : "memory");
                if (lg == 0) STORE("sb"); else if (lg == 1) STORE("sh"); else if (lg == 2) STORE("sw"); else STORE("sd");
                __asm__ volatile ("fence" ::: "memory");
                for (int b = 0; b < 1 << lg; b++) ((uint8_t *)want)[off + b] = v >> 8 * b;
                for (int i = 0; i < 8; i++)
                    if (LINE[i] != want[i] && !bad++) {
                        puts_("sramnc: PBMT "); putc_('0' + t); puts_(", "); putc_('0' + (1 << lg)); puts_(" bytes at "); puthex(0x70001000 + off);
                        puts_(": doubleword "); putc_('0' + i); puts_(" is "); puthex(LINE[i]); puts_(", expected "); puthex(want[i]); puts_("\n");
                    }
            }
    puts_(bad ? "sramnc: FAIL\n" : "sramnc: ok\n");
    for (;;);
}
