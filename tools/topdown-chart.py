#!/usr/bin/env python3
"""Draw a SimPoint run's top-down as stacked bars, in issue slots, as an SVG.

  tools/topdown-chart.py ~/exp-results/<tag> > topdown.svg

<tag> is a SimPoint run of tools/exp.sh (SET=sp, gb6sp or gb7sp); the points file is the one whose
points the logs are, as tools/exp-table.py finds it. Every bar is one window's 4 x cycles slots,
so the four parts end at the bar's end:

  Retiring          the uops the ROB commits (TOPDOWN-SIM's retired uops)
  Bad speculation   4 a cycle of bs:redirect and bs:recover, and the uops dispatched outside a
                    redirect's cycle that never commit (the wrong path)
  Front-end         4 a cycle of fe:*, and the empty slots of a dispatching cycle whose next slot
                    had no instruction in the queue or ended the group at a decode resteer
  Back-end          4 a cycle of be:*, and the empty slots of a dispatching cycle whose next slot
                    waited on a credit or a group rule (DISP-SIM's cuts)

Ticks inside a part mark its causes, always in the legend's order, named where there is room.
The diamond is the window's IPC in instructions against the width (4): a cracked instruction's
extra uops put the green's end right of it. A subtest's bar weights its points by their cycles
(weight x CPI) and the top bar the subtests by theirs, as exp-table.py totals them. A run from
before the bench counted retired uops takes the retired instructions instead, and says so.
No dependencies; the SVG is written by hand.
"""
import glob, os, re, sys

W = 4
CATS = [("Retiring", "#2f9e44", "#fff", []),
        ("Bad speculation", "#e03131", "#fff", ["redirect", "recovery", "wrong path"]),
        ("Front-end", "#7048e8", "#fff", ["iMMU", "no bytes", "resteer", "row steer", "I$ miss", "I$ wait", "fill decode", "fill relook", "short rows", "link", "in flight", "handover", "other", "freeze", "align", "decode", "short group"]),
        ("Back-end", "#f2c200", "#000", ["vector", "FP dep", "load dep", "M op", "queues full",
                                          "serialize", "cut group"])]
FE_CYC = {"fe:immu": "iMMU", "fe:icache": "no bytes", "fe:align": "align", "fe:queue": "decode", "fe:other": "decode"}
BE_CYC = {"be:vec": "vector", "be:dep-fp": "FP dep", "be:dep-load": "load dep", "be:M-mem": "M op",
          "be:M-other": "M op", "be:rob-full": "queues full", "be:iq-full": "queues full",
          "be:regs": "queues full", "be:rename": "queues full", "be:sq-full": "queues full", "be:lq-full": "queues full",
          "be:serialize": "serialize", "be:held": "serialize"}

def point(path):
    """{(category, cause): slots}, IPC, whether retiring is uops, from one log"""
    t = open(path, errors="replace").read()
    m = re.search(r"MEASURE window: (\d+) retires in (\d+) cycles", t)
    if not m or "TOPDOWN-SIM  closed" not in t: return None
    ins, cyc = int(m.group(1)), int(m.group(2))
    td = {k: int(v) for k, v in re.findall(r"^TOPDOWN-SIM +(\S+:\S+) +(\d+) ", t, re.M)}
    dn = int(re.search(r"the ok:N cycles dispatch (\d+) instructions", t).group(1))
    u = re.search(r"retired uops=(\d+)", t)
    ru = int(u.group(1)) if u else ins
    s = {("Retiring", ""): ru}
    s[("Bad speculation", "redirect")] = W * td.get("bs:redirect", 0)
    s[("Bad speculation", "recovery")] = W * (td.get("bs:recover", 0) + td.get("bs:drain", 0))   # bs:drain: its name before f235e079
    s[("Bad speculation", "wrong path")] = max(dn - ru, 0)
    for k in td:
        if not (k.startswith("ok:") or k in FE_CYC or k in BE_CYC or k in ("bs:redirect", "bs:recover", "bs:drain")):
            sys.exit(f"{path}: top-down cause {k} has no place in the chart")
    for k, v in td.items():
        if k in FE_CYC: s[("Front-end", FE_CYC[k])] = s.get(("Front-end", FE_CYC[k]), 0) + W * v
        if k in BE_CYC: s[("Back-end", BE_CYC[k])] = s.get(("Back-end", BE_CYC[k]), 0) + W * v
    # the empty slots of the ok:N cycles, by the reason the slot after the group's last was cut
    empty = sum((W - n) * td.get(f"ok:{n}", 0) for n in range(1, W + 1))
    # TSFE-SIM splits fe:icache ("no bytes") under the trace cache; its parts sum to it (the bench checks)
    m = re.search(r"^TSFE-SIM fe:icache cycles: (.*)$", t, re.M)
    if m:
        ts = {a: int(b) for a, b in re.findall(r"([\w-]+)=(\d+)", m.group(1))}
        if sum(ts.values()) != td.get("fe:icache", 0):
            sys.exit(f"{path}: TSFE-SIM sums to {sum(ts.values())}, fe:icache is {td.get('fe:icache', 0)}")
        names = {"resteer": "resteer", "row-steer": "row steer", "build-icmiss": "I$ miss", "build-icwait": "I$ wait",
                 "build-decode": "fill decode", "build-restart": "fill relook", "short-rows": "short rows", "freeze": "freeze",
                 "short-link": "link", "short-flight": "in flight", "short-handover": "handover", "short-other": "other"}
        s.pop(("Front-end", "no bytes"), None)
        for k, v in ts.items():
            s[("Front-end", names[k])] = W * v
    fe_cut = be_cut = 0
    for k, rest in re.findall(r"^DISP-SIM slot (\w) cut behind a dispatching slot \w, cycles: (.*)$", t, re.M):
        n = ord(k) - ord("A")          # the group dispatched n, the slots n..W-1 are empty
        rule, credit = rest.split("|")
        r = {a: int(b) for a, b in re.findall(r"(\w+)=(\d+)", rule)}
        c = sum(int(b) for b in re.findall(r"=(\d+)", credit))
        fe_cut += (W - n) * r.get("resteer", 0)
        be_cut += (W - n) * (r.get("alone", 0) + r.get("load", 0) + r.get("store", 0) + r.get("divide", 0) + c)
    # DISP-SIM counts its cuts a stage ahead of td_k's ok:N cycles, so at the window's edges (and in
    # the fetch ring's era) its cuts can exceed the empty slots they explain: then they share them
    if fe_cut + be_cut > empty:
        k = empty / (fe_cut + be_cut); fe_cut *= k; be_cut *= k
    short = empty - fe_cut - be_cut
    s[("Front-end", "short group")] = short + fe_cut
    s[("Back-end", "cut group")] = be_cut
    tot = sum(s.values())
    if abs(tot - W * cyc) > 0.001 * W * cyc:
        sys.exit(f"{path}: {tot} slots counted of {W * cyc}")
    return {k: v / tot for k, v in s.items()}, ins / cyc, bool(u)

def points_file(d):
    here = os.path.join(os.environ.get("TREE") or os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."), "workloads")
    runs = {os.path.basename(p)[:-4] for p in glob.glob(os.path.join(d, "sp*.log"))}
    best = None
    for f in ("gb5/simpoints.txt", "gbsp/gb6-simpoints.txt", "gbsp/gb7-simpoints.txt"):
        f = os.path.join(here, f)
        if not os.path.exists(f): continue
        n = sum(("sp" + l.split("\t")[4].strip()) in runs for l in open(f) if l.startswith("point\t"))
        if n and (best is None or n > best[0]): best = (n, f)
    return best[1]

def mix(parts):   # [(cycles share, fractions)] -> fractions
    tot = sum(w for w, _ in parts); out = {}
    for w, f in parts:
        for k, v in f.items(): out[k] = out.get(k, 0) + v * w / tot
    return out

d = sys.argv[1].rstrip("/")
pf = points_file(d)
rng, pts = {}, {}
for line in open(pf):
    f = line.rstrip("\n").split("\t")
    if f[0] == "range": rng[f[1]] = int(f[3]) - int(f[2])
    elif f[0] == "point": pts.setdefault(f[1], []).append((float(f[3]), os.path.join(d, f"sp{f[4]}.log")))
rows, top, uops, missing = [], [], True, 0
for sub, ps in pts.items():
    got = []
    for w, p in ps:
        r = point(p) if os.path.exists(p) else None
        if r is None: missing += 1; continue
        got.append((w, r)); uops &= r[2]
    if not got: continue
    sw = sum(w for w, _ in got); cpi = sum(w * (1 / r[1]) for w, r in got) / sw
    srow = (sub, mix([(w / r[1], r[0]) for w, r in got]), 1 / cpi, True)
    rows.append(srow)
    for w, r in got: rows.append((f"{100 * w / sw:.0f}%", r[0], r[1], False))
    top.append((rng[sub] * cpi, srow[1], rng[sub]))
allf = mix([(c, f) for c, f, _ in top]); allipc = sum(n for _, _, n in top) / sum(c for c, _, _ in top)
rows.insert(0, ("single-core", allf, allipc, True))

# ---- the SVG
LW, BW, RH, BH, X0 = 150, 820, 15, 11, 160
legend_h = 22 * len(CATS) + 10
y0 = 72 + legend_h
H = y0 + sum(RH + (8 if r[3] else 0) for r in rows) + 30
out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{X0 + BW + 60}" height="{H}" font-family="Helvetica, Arial, sans-serif">',
       f'<rect width="100%" height="100%" fill="#fff"/>']
name = os.path.basename(d); gb = re.search(r"(gb\d|gb5)", os.path.basename(pf)) or re.search(r"gb\d", pf)
title = f"{'Geekbench ' + gb.group(0)[2] if gb else 'GB5'} single-core SimPoints: top-down in issue slots ({W} a cycle), {name}"
out.append(f'<text x="10" y="22" font-size="15" font-weight="bold">{title}</text>')
notes = ["each bar is its window's slots; ticks mark the causes in a part; ◆ is IPC against 4; a point is labelled with its weight in its subtest"]
if not uops: notes.append("RETIRING IS RETIRED INSTRUCTIONS: this run predates the bench's uop count, so a cracked instruction's extra uops read as wrong path")
if missing: notes.append(f"{missing} points missing")
for i, n in enumerate(notes): out.append(f'<text x="10" y="{40 + 14 * i}" font-size="11" fill="#444">{n}</text>')
for i, (c, col, tc, causes) in enumerate(CATS):
    y = 68 + 22 * i
    out.append(f'<rect x="10" y="{y}" width="14" height="12" fill="{col}"/>')
    out.append(f'<text x="30" y="{y + 10}" font-size="11" font-weight="bold">{c}</text>')
    if causes: out.append(f'<text x="135" y="{y + 10}" font-size="11">{" | ".join(causes)}</text>')
y = y0
for label, f, ipc, bold in rows:
    if bold: y += 8
    out.append(f'<text x="{X0 - 8}" y="{y + BH - 2}" font-size="{11 if bold else 9.5}" text-anchor="end"'
               + (' font-weight="bold"' if bold else ' fill="#555"') + f'>{label}</text>')
    x = X0
    for c, col, tc, causes in CATS:
        part = sum(v for (k, _), v in f.items() if k == c)
        out.append(f'<rect x="{x:.2f}" y="{y}" width="{part * BW:.2f}" height="{BH}" fill="{col}"/>')
        cx = x
        for j, cause in enumerate(causes):
            v = f.get((c, cause), 0)
            if j and v > 0 and cx > x:
                out.append(f'<line x1="{cx:.2f}" y1="{y}" x2="{cx:.2f}" y2="{y + BH}" stroke="#000" stroke-opacity="0.45" stroke-width="0.8"/>')
            if v * BW > 6.2 * len(cause) + 4:
                out.append(f'<text x="{cx + v * BW / 2:.2f}" y="{y + BH - 2.5}" font-size="8" text-anchor="middle" fill="{tc}">{cause}</text>')
            cx += v * BW
        if not causes and part * BW > 40:
            out.append(f'<text x="{x + 3:.2f}" y="{y + BH - 2.5}" font-size="8" fill="{tc}">{100 * part:.0f}%</text>')
        x += part * BW
    dx = X0 + min(ipc / W, 1) * BW; dy = y + BH / 2
    out.append(f'<path d="M{dx:.2f} {dy - 5.5:.2f} L{dx + 4:.2f} {dy:.2f} L{dx:.2f} {dy + 5.5:.2f} L{dx - 4:.2f} {dy:.2f} Z" fill="#000" stroke="#fff" stroke-width="0.8"/>')
    out.append(f'<text x="{X0 + BW + 6}" y="{y + BH - 2}" font-size="9.5" fill="#333">{ipc:.2f}</text>')
    y += RH
out.append(f'<text x="{X0 + BW + 6}" y="{y0 - 4}" font-size="9.5" fill="#333">IPC</text>')
out.append("</svg>")
print("\n".join(out))
for label, f, ipc, bold in rows:
    if bold:
        print(f"{label:24s} IPC {ipc:5.2f}  " + "  ".join(f"{c[:3]} {100 * sum(v for (k, _), v in f.items() if k == c):5.1f}%" for c, *_ in CATS), file=sys.stderr)
