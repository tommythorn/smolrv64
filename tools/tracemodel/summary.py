#!/usr/bin/env python3
"""Total tracemodel's per-SimPoint lines into GB5's single-core section.

    summary.py <simpoints.txt> <out dir> [<exp results dir>]

A point's counts are scaled by its weight times its subtest's length (simpoints.txt's ranges), as
tools/exp-table.py totals cycles, so every figure is per instruction of the whole section. With an
exp results dir (tools/exp.sh SET=sp), the fill cycles are also shown against that run's cycles.
"""
import os, re, sys
from collections import defaultdict

sp, out = sys.argv[1], sys.argv[2]
points, span = [], {}
for line in open(sp):
    f = line.rstrip("\n").split("\t")
    if f[0] == "point": points.append((f[1], float(f[3]), f[4]))
    elif f[0] == "range": span[f[1]] = int(f[3]) - int(f[2])

M = defaultdict(lambda: defaultdict(float))       # model -> field -> scaled total
F = defaultdict(lambda: defaultdict(float))       # fusion-BB/SB -> idiom -> scaled
S = defaultdict(float)
per_sub = defaultdict(lambda: defaultdict(lambda: defaultdict(float)))
missing = []
for sub, w, ck in points:
    p = os.path.join(out, ck + ".tsv")
    if not os.path.exists(p): missing.append(ck); continue
    hdr = None
    for line in open(p):
        f = line.rstrip("\n").split("\t")
        if f[0] == "#model": hdr = f[1:]; continue
        if f[0].startswith("an-"): continue
        if f[0].startswith("fusion-"):
            n = int(f[1]); k = span[sub] * w / n
            F[f[0]]["insns"] += n * k
            for kv in f[2:]:
                a, b = kv.rsplit("=", 1); F[f[0]][a] += int(b) * k
            continue
        if f[0] == "stream":
            kv = dict(x.rsplit("=", 1) for x in f[1:]); n = int(kv["insns"]); k = span[sub] * w / n
            for a, b in kv.items(): S[a] += int(b) * k
            continue
        vals = dict(zip(hdr, map(int, f[1:]))); k = span[sub] * w / vals["insns"]
        for a, b in vals.items():
            M[f[0]][a] += b * k; per_sub[f[0]][sub][a] += b * k
if missing: print(f"missing {len(missing)} points: {' '.join(missing[:5])}...")

print("model                 miss/kI  fill-insn/kI  fill-cyc/kI  uops/dlv-cyc  insn/trace  early/kI  promoted/kI  flush/GI")
for m, v in M.items():
    n = v["insns"]
    print(f"{m:20s} {1e3*v['misses']/n:8.3f} {1e3*v['fill_insn']/n:12.3f} {1e3*v['fill_cyc']/n:12.3f} "
          f"{n/max(v['dlv_cyc'],1):12.2f} {v['exit_len']/max(v['uses'],1):10.2f} {1e3*v['early']/n:9.3f} "
          f"{1e3*v['promoted']/n:11.4f} {1e9*v['flushes']/n:9.2f}")
print("\nfill cycles per 1000 instructions, by subtest (SB-A-1ring, SB-B-1ring, SB-16K-1ring)")
for sub in span:
    row = []
    for m in ("SB-A-1ring", "SB-B-1ring", "SB-16K-1ring"):
        v = per_sub[m].get(sub)
        row.append(f"{1e3*v['fill_cyc']/v['insns']:8.3f}" if v else "       -")
    print(f"  {sub:24s}" + " ".join(row))
for k, v in F.items():
    n = v.pop("insns")
    tot = sum(v.values())
    print(f"\n{k}: fusable pairs {100*tot/n:.2f}% of instructions; " +
          ", ".join(f"{a} {100*b/n:.2f}%" for a, b in sorted(v.items(), key=lambda x: -x[1])))
n = S.pop("insns", 1)
print("\nstream per G instructions: " + ", ".join(f"{a} {1e9*b/n:.1f}" for a, b in S.items()))
