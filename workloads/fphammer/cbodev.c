// cbodev -- cbo.clean, cbo.flush and cbo.inval on device registers.
//
// No cache holds these registers, so the operations must complete and leave them as they are.
// Prints `cbodev: ok`.

typedef unsigned char  uint8_t;
typedef unsigned int   uint32_t;
typedef unsigned long  uint64_t;

#define UART      ((volatile uint8_t *)0x10000000)
#define LSR_THRE  0x20
static void putc_(uint8_t c) { while (!(UART[5] & LSR_THRE)); UART[0] = c; }
static void puts_(const char *s) { while (*s) { if (*s == '\n') putc_('\r'); putc_(*s++); } }
static void puthex(uint32_t v) { for (int i = 28; i >= 0; i -= 4) putc_("0123456789abcdef"[v >> i & 15]); }

static const struct { uint64_t addr; uint32_t val; } reg[] = {
    { 0x02004000, 0x12345678 },   // CLINT: mtimecmp, lower half
    { 0x0c000004, 2 },            // PLIC: priority of source 1
    { 0x0c002080, 0x10 },         // PLIC: enables
    { 0x0c201000, 7 },            // PLIC: threshold
    { 0x10002070, 1 },            // virtio-blk: Status
};
static const char *const name[] = { "clean", "flush", "inval" };

int main(void) {
    int bad = 0;
    for (unsigned i = 0; i < sizeof reg / sizeof *reg; i++)
        for (int op = 0; op < 3; op++) {
            volatile uint32_t *r = (volatile uint32_t *)reg[i].addr;
            *r = reg[i].val;
            __asm__ volatile ("fence" ::: "memory");
            if (op == 0)      __asm__ volatile ("cbo.clean (%0)" :: "r"(r) : "memory");
            else if (op == 1) __asm__ volatile ("cbo.flush (%0)" :: "r"(r) : "memory");
            else              __asm__ volatile ("cbo.inval (%0)" :: "r"(r) : "memory");
            __asm__ volatile ("fence" ::: "memory");
            uint32_t v = *r;
            if (v != reg[i].val) {
                bad++;
                puts_("cbodev: cbo."); puts_(name[op]); puts_(" at "); puthex(reg[i].addr);
                puts_(" changed "); puthex(reg[i].val); puts_(" to "); puthex(v); puts_("\n");
            }
        }
    puts_(bad ? "cbodev: FAIL\n" : "cbodev: ok\n");
    for (;;);
}
