#!/usr/bin/env python3
"""Verify a DTS's timebase-frequency against the CLINT rate the RTL actually produces.

The DTB's timebase-frequency is what Linux uses for EVERY deadline -- scheduler ticks, TCP
timeouts, NFS retries. It is not a free parameter: it must equal the rate the CLINT really
ticks at, which is

    probe_clk = (1_000_000_000 // PROBE_CLK_DIV8) * 8      # smolrv64_shell.v / rv_soc_top.v
    SCALE_DIV = probe_clk // 501_253                       # integer -> NOT exact
    real      = probe_clk // SCALE_DIV

The integer SCALE_DIV is the trap. At DIV8=120 the arithmetic lands exactly on 501253, which
is where that constant came from. At DIV8=72 the real rate is 502765, so the DTS was 0.302%
fast from the 111 MHz milestone (2026-08) until 2026-08-19 -- the GB5 run carried it. The DTS
comment said "MUST track SCALE_DIV" the whole time; nothing checked that it did.

    tools/check-dts-timebase.py 72 workloads/ubuntu/ubuntu-nfs.dts
"""
import re, sys, pathlib

def real_rate(div8):
    hz = (1_000_000_000 // div8) * 8
    return hz, hz // (hz // 501_253)


# GENERATE, so the formula above has exactly one home. The clock variants used to be
# hand-copied files differing only in timebase-frequency -- five of them byte-identical
# apart from that number, and every one of them carrying the same stale model string.
# A number that must equal what the RTL produces should be computed from the RTL's own
# parameter, not typed in seven times.
UART_IRQ = "\t\tinterrupts = <10>;\n\t\tinterrupt-parent = <&plic>;"

def rtl_id():
    """Short commit for the model string.

    A GB5 result page is often the ONLY surviving record of a run, and it shows `model`
    and nothing else about the hardware. Without the commit in there, attributing a score
    to RTL means remembering by hand which build was on the board that day -- and two
    runs of the SAME commit already differ 7.4% on AES-XTS, so guessing wrong is easy and
    invisible. Dirty tree is marked: an uncommitted build is not attributable at all.
    """
    import subprocess
    try:
        h = subprocess.run(["git", "rev-parse", "--short", "HEAD"], capture_output=True,
                           text=True, check=True).stdout.strip()
        # Only DESIGN sources count. This repo tracks Vivado's run and cache output, so a
        # plain `git status` is dirty after every single build and the marker would fire
        # always -- which is the same as never. Scope it to what actually changes the RTL.
        d = subprocess.run(["git", "status", "--porcelain", "--untracked-files=no", "--",
                            "core", "src", "platforms/xcku5p", "platforms/rk-xcku5p-f-v1.2/rk_xcku5p.srcs"],
                           capture_output=True, text=True, check=True).stdout.strip()
        return h + ("-dirty" if d else "")
    except Exception:
        return "unknown"

# The root file system: an NFS export (the kernel's own DHCP brings the link up) or the SD card's
# first partition (the root's own networking takes over; no DHCP wait without a cable).
# --nfsroot=[SERVER:]PATH names the export, %s in it the board; without SERVER the kernel mounts
# from the DHCP reply's next-server, as the monitor's TFTP does (the release's trees). The default
# is the development server's, one root per board so two boards never write one tree.
# NFS 4.2 with 1 MiB transfers: the nfsroot default is 4.0 and 4 KiB, an RPC per 4 KiB read.
NFSROOT  = "192.168.1.145:/srv/ubuntu-26.10/ubuntu-root-%s"
ROOT_NFS = "root=/dev/nfs nfsroot=%s,vers=4.2,tcp,rsize=1048576,wsize=1048576 ip=dhcp"
ROOT_SD  = "root=/dev/vda1 rootwait"

# The sound device (virtio_snd.v): every board has it, the HDMI board alone an output for it, so
# only that board's tree lists it.
SOUND = """
		/* The sound device: one output stream, played as 44.1 kHz 16-bit stereo on HDMI
		 * (virtio_snd.v, hdmi_symbols.v). */
		virtio_snd: virtio@10007000 {
			compatible = "virtio,mmio";
			reg = <0 0x10007000 0 0x1000>;
			interrupts = <13>;
			interrupt-parent = <&plic>;
			dma-coherent;
			status = "okay";
		};
"""

# Each board: its memory node, its framebuffer region (the top 16 MiB of 2 GiB, or of the board's
# memory when it has less; the monitor puts the frame there), its NFS root and its model suffix.
# 2 GiB fits both RK boards; 4 GiB needs their 16 Gb parts (src/dram_window.vh).
BOARDS = {
    "2g":   ("reg = <0 0x80000000 0 0x80000000>; // 2 GiB, the framebuffer included", "ff000000", "2g", ""),
    "4g":   ("reg = <0 0x80000000 1 0x00000000>; // 4 GiB, the framebuffer included", "ff000000", "4g", " (4 GiB)"),
    "hdmi": ("reg = <0 0x80000000 0 0x40000000>; // 1 GiB, the framebuffer included", "bf000000", "hdmi", " (HDMI-XCKU5P, 1 GiB)"),
}

def generate(div8, tmpl, out, polled=False, rtl=None, sd_root=False, board="2g", nfsroot=NFSROOT):
    hz, tb = real_rate(div8)
    txt = pathlib.Path(tmpl).read_text()
    txt = txt.replace("@TIMEBASE@", str(tb))
    mem, fb, root, suffix = BOARDS[board]
    txt = txt.replace("@ROOT@", ROOT_SD if sd_root else ROOT_NFS % (nfsroot.replace("%s", root)))
    txt = txt.replace("@MODEL@", "SmolRV64 %s @ %.2f MHz%s%s%s"
                      % (rtl or rtl_id(), hz / 1e6, " (polled UART)" if polled else "",
                         " (SD root)" if sd_root else "", suffix))
    txt = txt.replace("@MEMORY@", mem)
    txt = txt.replace("@FB@", fb)
    txt = txt.replace("@UART_IRQ@", "" if polled else UART_IRQ)
    txt = txt.replace("@SOUND@", SOUND if board == "hdmi" else "")
    txt = txt.replace("@GENERATED@",
                      "Generated by tools/check-dts-timebase.py --gen %d -- do not edit." % div8)
    pathlib.Path(out).write_text(txt)
    print("  %s: DIV8=%d -> timebase-frequency=%d (%s Hz)%s"
          % (out, div8, tb, format(hz, ","), " polled" if polled else ""))

def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "--gen":
        args = [x for x in sys.argv[2:] if not x.startswith("--")]
        opt = lambda k: next((x[len(k):] for x in sys.argv[2:] if x.startswith(k)), None)
        board = "4g" if "--4g" in sys.argv else "hdmi" if "--hdmi" in sys.argv else "2g"
        generate(int(args[0]), args[1], args[2], polled="--polled" in sys.argv, rtl=opt("--rtl="),
                 sd_root="--sd-root" in sys.argv, board=board, nfsroot=opt("--nfsroot=") or NFSROOT)
        return
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    div8 = int(sys.argv[1])
    hz, want = real_rate(div8)
    bad = 0
    for f in sys.argv[2:]:
        p = pathlib.Path(f)
        if not p.exists():
            print(f"  {f}: MISSING"); bad = 1; continue
        m = re.search(r"timebase-frequency\s*=\s*<\s*(\d+)\s*>", p.read_text())
        if not m:
            print(f"  {f}: no timebase-frequency"); continue
        got = int(m.group(1))
        if got != want:
            err = 100.0 * (got - want) / want
            print(f"  {f}: timebase-frequency={got} but PROBE_CLK_DIV8={div8} "
                  f"({hz:,} Hz) really ticks at {want} ({err:+.3f}% off)")
            bad = 1
        else:
            print(f"  {f}: timebase-frequency={got} ok for DIV8={div8} ({hz:,} Hz)")
    sys.exit(bad)

main()
