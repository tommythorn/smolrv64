// devorder -- a store to a device register, then a load of another register of the same device.
//
// Cached stores in front of the pair, each to a line that no cache holds, keep the LSU's store
// register busy, so the device's store waits behind them in the store queue. The load must not
// reach the device before it.
//
// The device is virtio-mmio: DeviceFeatures reads the word that DeviceFeaturesSel selects.
// Each count of cached stores runs with a fence between the pair and without one.
// Prints `devorder: ok`.

typedef unsigned char  uint8_t;
typedef unsigned int   uint32_t;
typedef unsigned long  uint64_t;

#define UART      ((volatile uint8_t *)0x10000000)
#define LSR_THRE  0x20
static void putc_(uint8_t c) { while (!(UART[5] & LSR_THRE)); UART[0] = c; }
static void puts_(const char *s) { while (*s) { if (*s == '\n') putc_('\r'); putc_(*s++); } }
static void putdec(uint64_t v) { char b[24]; int n = 0; do { b[n++] = '0' + v % 10; v /= 10; } while (v); while (n) putc_(b[--n]); }

#define VIRTIO    0x10002000UL
#define FEATURES  0x10          // DeviceFeatures
#define SELECT    0x14          // DeviceFeaturesSel
#define REG(o)    (*(volatile uint32_t *)(VIRTIO + (o)))
#define SYNC()    __asm__ volatile ("fence" ::: "memory")
#define FRESH     0x80200000UL  // memory that nothing else uses
#define MAX       14            // cached stores at most, 128 bytes apart

// Jump over the first MAX - k of the cached stores, 4 bytes each.
#define RUN(FENCE) __asm__ volatile (                                          \
    ".option push\n .option norvc\n"                                           \
    "la     %[t], 1f\n add %[t], %[t], %[skip]\n jr %[t]\n"                    \
    "1: .irp i, 0,1,2,3,4,5,6,7,8,9,10,11,12,13\n sd zero, 128*\\i(%[p])\n .endr\n" \
    "sw     %[s], %[sel](%[dev])\n"                                            \
    FENCE                                                                      \
    "lw     %[r], %[fea](%[dev])\n"                                            \
    ".option pop\n"                                                            \
    : [r] "=&r"(r), [t] "=&r"(t)                                               \
    : [s] "r"(s), [p] "r"(line), [skip] "r"(4 * (MAX - k)), [dev] "r"(VIRTIO), \
      [sel] "i"(SELECT), [fea] "i"(FEATURES) : "memory")

int main(void) {
    uint64_t bad = 0, line = FRESH, t;
    uint32_t want[2];
    for (uint32_t s = 0; s < 2; s++) { REG(SELECT) = s; SYNC(); want[s] = REG(FEATURES); SYNC(); }
    if (want[0] == want[1]) { bad++; puts_("devorder: both feature words are the same\n"); }
    for (uint64_t k = 0; k <= MAX; k++)
        for (int fence = 1; fence >= 0; fence--)
            for (uint32_t s = 0; s < 2; s++, line += 128 * MAX) {
                uint32_t r;
                REG(SELECT) = !s; SYNC(); (void)REG(FEATURES); SYNC();
                if (fence) RUN("fence o, i\n"); else RUN("");
                SYNC();
                if (r != want[s]) {
                    bad++;
                    puts_("devorder: "); putdec(k); puts_(fence ? " cached stores, fence: read " : " cached stores: read "); putdec(r);
                    puts_(", not "); putdec(want[s]); puts_("\n");
                }
            }
    puts_(bad ? "devorder: FAIL\n" : "devorder: ok\n");
    for (;;);
}
