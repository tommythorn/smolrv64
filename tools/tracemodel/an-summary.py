#!/usr/bin/env python3
"""Total tracemodel's analyzer lines (an-pred, an-misc, an-ren) over GB5's single-core section.

    an-summary.py <simpoints.txt> <out dir>

A point's counts are scaled by its weight times its subtest's length, as summary.py does; per-subtest
figures are printed for the prediction lines. Mispredicts are per 1,000 instructions.
"""
import os, sys
from collections import defaultdict

sp, out = sys.argv[1], sys.argv[2]
points, span = [], {}
for line in open(sp):
    f = line.rstrip("\n").split("\t")
    if f[0] == "point": points.append((f[1], float(f[3]), f[4]))
    elif f[0] == "range": span[f[1]] = int(f[3]) - int(f[2])

T = defaultdict(float); sub_t = defaultdict(lambda: defaultdict(float))
for sub, w, ck in points:
    p = os.path.join(out, ck + ".tsv")
    if not os.path.exists(p): print("missing", ck); continue
    for line in open(p):
        f = line.rstrip("\n").split("\t")
        if not f[0].startswith("an-"): continue
        kv = dict(x.rsplit("=", 1) for x in f[1:]); n = int(kv["insns"]); k = span[sub] * w / n
        for a, b in kv.items():
            if a == "insns" and f[0] != "an-pred": continue
            v = float(b.split("/")[0])
            T[a] += v * k; sub_t[sub][a] += v * k
def pk(t, a): return 1e3 * t[a] / t["insns"]
pred = ["id-gh64K+ras", "id-p8-64K+ras", "yags-core", "yags-core-ind", "yags-core-ret", "yags-4x", "ref-gs16K", "ref-gs64K"]
print("mispredicts per kI (trace ID predictors vs a per-branch gshare + ideal indirect BTB + 16-deep RAS)")
print("%-22s" % "subtest" + "".join("%13s" % a for a in pred) + "%13s%13s%13s%13s" % ("ref16-total", "ref64-total", "yags-total", "yags4x-total"))
for sub in list(dict.fromkeys(s for s, _, _ in points)) + ["ALL"]:
    t = T if sub == "ALL" else sub_t[sub]
    if not t["insns"]: continue
    print("%-22s" % sub + "".join("%13.3f" % pk(t, a) for a in pred) + "%13.3f" % (pk(t, "ref-gs16K") + pk(t, "ref-ind") + pk(t, "ref-ret")) + "%13.3f" % (pk(t, "ref-gs64K") + pk(t, "ref-ind") + pk(t, "ref-ret")) + "%13.3f%13.3f" % (pk(t, "yags-core") + pk(t, "yags-core-ind") + pk(t, "yags-core-ret"), pk(t, "yags-4x") + pk(t, "yags-4x-ind") + pk(t, "yags-4x-ret")))
print()
n = T["insns"]
print("traces/kI %.1f  insns/trace %.2f" % (1e3 * T["traces"] / n, n / T["traces"]))
print("cond branches/kI %.1f; dynamic share whose static branch is >=99%% one way %.1f%%, >=99.9%% %.1f%%"
      % (1e3 * T["condbr"] / n, 100 * T["bias99"] / T["condbr"], 100 * T["bias999"] / T["condbr"]))
print("jalr/kI %.2f (returns %.2f); non-return jalr whose target register an auipc/lui wrote: in the trace %.2f/kI, anywhere %.2f/kI"
      % (1e3 * T["jalr"] / n, 1e3 * T["ret"] / n, 1e3 * T["jalr_const_tr"] / n, 1e3 * T["jalr_const_any"] / n))
print("trace starts in a new page: %.2f/kI" % (1e3 * T["page_changes"] / n))
print("rename groups of 4 from the trace start (no merging): uops/group %.2f, sources/uop %.2f, produced in the group %.1f%% (d1 %.1f%% d2 %.1f%% d3 %.1f%%),"
      % (T["g_uops"] / T["groups"], T["srcs"] / T["g_uops"], 100 * T["src_in_grp"] / T["srcs"], 100 * T["d1"] / T["srcs"], 100 * T["d2"] / T["srcs"], 100 * T["d3"] / T["srcs"]))
print("   produced earlier in the trace %.1f%%; distinct live-in registers/group %.2f; dests overwritten in the group %.1f%% (unread %.2f%%)"
      % (100 * T["src_in_tr"] / T["srcs"], T["livein"] / T["groups"], 100 * T["dead_w"] / T["dests"], 100 * T["dead_true"] / T["dests"]))
