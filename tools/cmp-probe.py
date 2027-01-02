#!/usr/bin/env python3
# Compare two probe logs cycle by cycle (hex fields normalised), print the first differing cycles.
import re, sys
def load(p):
    d = {}
    for n, l in enumerate(open(p, errors='replace'), 1):
        m = re.match(r'\[(\d+)\] P (.*)', l)
        if not m: continue
        cyc = int(m.group(1)); fields = {}
        for grp in m.group(2).split():
            if '=' not in grp:
                sys.exit(f"{p}:{n}: probe field without '=': {grp}")
            k, v = grp.split('=', 1)
            fields[k] = [x.lstrip('0') or '0' for x in v.lower().split(',')]
        d[cyc] = fields
    return d
names = {'rn': 'r_valid,r_rd,r_rs1,r_rs2,r_prd,r_sprs1,r_sprs2', 'rnb': 'r_valid_b,r_rd_b,r_prd_b',
         'prf': 'ra1,ra2,rd1,rd2,we_ie,wa_ie,wd_ie,we_ld,wa_ld,wd_ld', 'alu': 'rs1,rs2,imm,pc,result', 'rob': 'd_valid,d_idx,c_valid,d_valid2'}
def label(g, i):
    known = names.get(g, '').split(',')
    return f"{g}.{known[i]}" if i < len(known) and known[i] else f"{g}[{i}]"
def diffs_at(a, b):
    diffs = []
    for g in sorted(set(a) | set(b)):
        if g not in a: diffs.append(f"{g}: only in the second log"); continue
        if g not in b: diffs.append(f"{g}: only in the first log"); continue
        for i in range(max(len(a[g]), len(b[g]))):
            x = a[g][i] if i < len(a[g]) else '<missing>'
            y = b[g][i] if i < len(b[g]) else '<missing>'
            if x != y: diffs.append(f"{label(g, i)}: {x} vs {y}")
    return diffs
def main(argv):
    if len(argv) < 3 or len(argv) > 5:
        sys.exit(f"Usage: {argv[0]} <log-a> <log-b> [max-differing-cycles] [cycle-offset]")
    a, b = load(argv[1]), load(argv[2])
    limit = int(argv[3]) if len(argv) > 3 else 12
    off = int(argv[4]) if len(argv) > 4 else 0
    b = {c - off: v for c, v in b.items()}   # B sampled after the edge: B[c] ~ A[c+off]
    shown = 0
    for cyc in sorted(set(a) & set(b)):
        if shown >= limit: break
        diffs = diffs_at(a[cyc], b[cyc])
        if diffs:
            print(f"[{cyc}] " + " | ".join(diffs)); shown += 1
    if not shown and limit > 0: print("IDENTICAL over", len(set(a) & set(b)), "cycles")
if __name__ == '__main__':
    main(sys.argv)
