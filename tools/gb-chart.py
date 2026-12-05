#!/usr/bin/env python3
"""Render a Geekbench single-core result's per-subtest scores as an SVG bar chart for the README.

  tools/gb-chart.py workloads/gb5/result-2026-11-07.md > docs/images/gb5-single-core.svg
  tools/gb-chart.py workloads/gb6/result-2026-12-04.md workloads/gb6/result-2026-10-16.md \
      > docs/images/gb6-single-core.svg

Reads the `| subtest | score | rate |` table the result files keep (the first row of a name wins),
takes the Geekbench version from the file's first line, groups the rows by Geekbench's own
categories, colours each bar by its category, and prints the measured rate after the score,
because a score of 1 spans a wide range of rates. A second result, when given, is drawn as an
outline on each row, its build named in the subtitle. Horizontal bars, so no text is
rotated: every renderer agrees on that layout. No dependencies; the SVG is written by hand so
the chart is reproducible from the tables alone.
"""
import re, sys

INT, FP = "#2b6cb0", "#2f855a"
CATS = {"5": [("Crypto", "#b5651d", ["AES-XTS"]),
              ("Integer", INT, ["Text Compression", "Image Compression", "Navigation", "HTML5",
                                "SQLite", "PDF Rendering", "Text Rendering", "Clang", "Camera"]),
              ("Floating Point", FP, ["N-Body Physics", "Rigid Body Physics", "Gaussian Blur",
                                      "Face Detection", "Horizon Detection", "Image Inpainting",
                                      "HDR", "Ray Tracing", "Structure from Motion",
                                      "Speech Recognition", "Machine Learning"])],
        "6": [("Integer", INT, ["File Compression", "Navigation", "HTML5 Browser", "PDF Renderer",
                                "Photo Library", "Clang", "Text Processing", "Asset Compression"]),
              ("Floating Point", FP, ["Object Detection", "Background Blur", "Horizon Detection",
                                      "Object Remover", "HDR", "Photo Filter", "Ray Tracer",
                                      "Structure from Motion"])]}

def read(path):
    text = open(path).read()
    rows = {}
    for line in text.splitlines():
        m = re.match(r"\|\s*([^|]+?)\s*\|\s*\**(\d+)\**\s*\|\s*([^|]*?)\s*\|", line)
        if m: rows.setdefault(m.group(1).strip("* "), (int(m.group(2)), m.group(3)))
    return text, rows

def svg(cats, rows, base, title, subtitle):
    left, bar0, rowh, barmax, w = 150, 160, 18, 260, 640
    top = max(10, max(sc for sc, _ in list(rows.values()) + list(base.values())))
    step = next(t for t in (2, 5, 10, 20, 50, 100) if barmax * t / top >= 24)   # labels 24 px apart
    ymax = step * -(-top // step)                                   # the top score, up to a tick
    lines = [f'<text x="12" y="24" font-size="15" font-weight="bold">{title}</text>']
    for i, s in enumerate(subtitle):
        lines.append(f'<text x="12" y="{41+14*i}" fill="#555">{s}</text>')
    y = 46 + 14 * len(subtitle)
    for cat, col, names in cats:
        lines.append(f'<text x="12" y="{y+12}" font-weight="bold" fill="{col}">{cat}</text>')
        y += rowh
        for name in names:
            score, rate = rows.get(name, (0, "?"))
            bw = score * barmax / ymax
            lines.append(f'<text x="{left-6}" y="{y+13}" text-anchor="end">{name}</text>')
            lines.append(f'<rect x="{bar0}" y="{y+3}" width="{bw:.1f}" height="{rowh-6}" fill="{col}"/>')
            if name in base:
                ow = base[name][0] * barmax / ymax
                lines.append(f'<rect x="{bar0}" y="{y+2}" width="{ow:.1f}" height="{rowh-4}" fill="none" '
                             f'stroke="#222" stroke-width="1" stroke-dasharray="3 2"/>')
                bw = max(bw, ow)
            lines.append(f'<text x="{bar0+bw+6:.1f}" y="{y+13}" font-weight="bold">{score}</text>')
            lines.append(f'<text x="{bar0+barmax+30}" y="{y+13}" fill="#666">{rate}</text>')
            y += rowh
        y += 6
    for s in range(0, ymax + 1, step):
        x = bar0 + s * barmax / ymax
        lines.append(f'<line x1="{x:.1f}" y1="{40+14*len(subtitle)}" x2="{x:.1f}" y2="{y}" stroke="#ddd"/>')
        lines.append(f'<text x="{x:.1f}" y="{y+14}" text-anchor="middle" fill="#555">{s}</text>')
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{y+22}" '
            f'font-family="Helvetica, Arial, sans-serif" font-size="12">\n'
            f'<rect width="100%" height="100%" fill="white"/>\n' + "\n".join(lines) + "\n</svg>")

if __name__ == "__main__":
    text, rows = read(sys.argv[1])
    ver = re.search(r"Geekbench (\d)\.([\d.]+)", text.splitlines()[0])
    date = re.search(r"(\d{4}-\d{2}-\d{2})", sys.argv[1])
    sub = [f"SmolRV64 on the XCKU5P at 166.67 MHz, {date.group(1) if date else sys.argv[1]}"]
    if ver.group(1) == "5":
        sub.append(f"single-core {rows['Single-Core'][0]}: Integer {rows['Integer'][0]}, Crypto {rows['Crypto'][0]}, "
                   f"Floating Point {rows['Floating Point'][0]} (a geometric mean; one 0 zeroes it)")
    else:
        sub.append(f"single-core {rows['Single-Core'][0]} (a geometric mean of the subtests)")
    base = {}
    if len(sys.argv) > 2:
        btext, base = read(sys.argv[2])
        sub.append(f"dashed outline: {re.search(r'Board build of (\w+)', btext).group(1)}, "
                   f"single-core {base['Single-Core'][0]}")
    print(svg(CATS[ver.group(1)], rows, base, f"Geekbench {ver.group(1)}.{ver.group(2)} single-core, "
              f"score per subtest", sub))
