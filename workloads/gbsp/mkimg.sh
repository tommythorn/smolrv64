#!/usr/bin/env bash
# Build a self-contained Geekbench initramfs for SimPoints: GB5's busybox image with an overlay
# appended (the kernel unpacks concatenated archives in order, a later file replacing an earlier):
#   - GB5's own Geekbench files as empty files, so they cost no memory;
#   - the glibc of the boards' Ubuntu root in /lib (Geekbench 6.7 and 7 need a newer one than GB5's);
#   - the build in /root/gbx with its two archives, and an S90geekbench that runs it with --cpu.
#     The run goes on into the multi-core section; run.sh stops the simulator there.
#
#   workloads/gbsp/mkimg.sh gb6 <out.cpio>     # Geekbench 6.7.1, geekbench_rv64gcv
#   workloads/gbsp/mkimg.sh gb7 <out.cpio>     # Geekbench 7.0.0, geekbench_rva23
set -euo pipefail
which=${1:?gb6 or gb7}; out=${2:?out.cpio}
BASE=${BASE:-$HOME/simmerv/linux/img.Geekbench5.cpio}
ROOT=${ROOT:-/srv/ubuntu-26.10/ubuntu-root-2g}
case $which in
   gb6) dir=$HOME/Geekbench-6.7.1-LinuxRISCVPreview; bin=geekbench_rv64gcv; arch=(geekbench.plar geekbench-workload.plar) ;;
   gb7) dir=$HOME/Geekbench-7.0.0-LinuxRISCVPreview; bin=geekbench_rva23;   arch=(geekbench.plxr geekbench-workload.plxr) ;;
   *) echo "mkimg.sh: gb6 or gb7" >&2; exit 2 ;;
esac
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
mkdir -p "$t/root/gb" "$t/root/gbx" "$t/lib" "$t/etc/init.d"
for f in geekbench.plar geekbench5 geekbench_riscv64; do : > "$t/root/gb/$f"; done
for f in libc.so.6 libm.so.6 libgcc_s.so.1 libpthread.so.0 libdl.so.2 librt.so.1 libanl.so.1 libresolv.so.2 libutil.so.1; do
   cp -L "$ROOT/usr/lib/riscv64-linux-gnu/$f" "$t/lib/$f"
done
cp -L "$ROOT/usr/lib/ld-linux-riscv64-lp64d.so.1" "$t/lib/"
cp "$dir/$bin" "$t/root/gbx/"
for a in "${arch[@]}"; do cp "$dir/$a" "$t/root/gbx/"; done
cat > "$t/etc/init.d/S90geekbench" <<EOS
#!/bin/sh
echo "Start running Geekbench: $bin"
cd /root/gbx && ./$bin --cpu
EOS
chmod 755 "$t/etc/init.d/S90geekbench" "$t/root/gbx/$bin"
cp "$BASE" "$out.tmp"
(cd "$t" && find root lib etc | LC_ALL=C sort | cpio -o -H newc -R 0:0 --quiet) >> "$out.tmp"
mv "$out.tmp" "$out"
echo "mkimg.sh: $out $(stat -c %s "$out") bytes"
