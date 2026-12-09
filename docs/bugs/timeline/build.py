#!/usr/bin/env python3
"""Build timeline.svg, the timeline of the formal verification work in #17865.

Times are US Pacific (the Mac's time zone). Edit EVENTS, then run:
    python3 -I build.py
"""
import html
import os

HERE = os.path.dirname(os.path.abspath(__file__))

# Categorical slots 1-4 of the reference palette, in fixed order, each with a shape.
KINDS = {
    "milestone": ("Milestone", "#257de0", "circle"),
    "new": ("New bugs found", "#f47230", "diamond"),
    "cause": ("Causes of reported bugs", "#00b894", "square"),
    "github": ("On GitHub", "#f2a600", "triangle"),
}

# (day, time, kind, label, detail[, count]). A "~" time is approximate.
EVENTS = [
    ("Mon 7 Dec", "20:45", "milestone", "Read the article. No earlier Argo Workflows issue about TLA+ or Lean.", ""),
    ("Mon 7 Dec", "20:50", "milestone", "Round 1 starts: 3 TLA+ agents and 1 go2lean agent", ""),
    ("Mon 7 Dec", "~20:59", "new", "2 new bugs in the hot worker pool", "TLA+", 2),
    ("Mon 7 Dec", "~21:25", "new", "3 new bugs in workflow/sync", "TLA+, all confirmed by a Go test", 3),
    ("Mon 7 Dec", "~21:25", "new", "3 new bugs in pure functions: paging, durations, int32", "go2lean, all confirmed by a Go test", 3),
    ("Mon 7 Dec", "~21:28", "new", "2 new bugs in task results", "TLA+, 1 candidate dropped after its Go test", 2),
    ("Mon 7 Dec", "21:51", "github", "#17865 opened with the 10 bugs", ""),
    ("Mon 7 Dec", "21:53", "milestone", "Models, proofs and Go tests saved on the fork", ""),
    ("Tue 8 Dec", "01:56", "github", "ricCap checks all 10 bugs against v4.0.16, v4.1.7 and main", "wants a pre-release check"),
    ("Tue 8 Dec", "~10:20", "milestone", "345 open bugs ranked by thumbs-up", ""),
    ("Tue 8 Dec", "10:32", "github", "#17865 tracks 22 open bugs as sub-issues", ""),
    ("Tue 8 Dec", "12:42", "milestone", "Shared starting branch formal-verification pushed", "fv-check 22 of 22, 9 Go tests"),
    ("Tue 8 Dec", "20:27", "milestone", "4 TLA+ groups start on machine-68", "go2lean groups wait for a new release"),
    ("Tue 8 Dec", "20:30", "github", "Scorecard and timeline on #17865", ""),
    ("Tue 8 Dec", "20:50", "cause", "Pod GC and sync: #12039 fixed on main, #11588 in part", "TLA+, fix proposed for #11588", 2),
    ("Tue 8 Dec", "20:50", "new", "3 new bugs: a lock queue leak and 2 pod GC bugs", "TLA+, all confirmed by a Go test", 3),
    ("Tue 8 Dec", "20:52", "cause", "Cron: #14071 and #14022 explained, no cause for #10683", "TLA+, fixes proposed", 2),
    ("Tue 8 Dec", "20:52", "new", "1 new bug: a restart empties the Cron active list", "TLA+, confirmed by a Go test", 1),
    ("Tue 8 Dec", "20:58", "cause", "Daemons and hooks: #15088 explained, #14544 in part, #12911 fixed on main", "TLA+, fixes proposed; #11072 not reproduced", 3),
    ("Tue 8 Dec", "20:58", "new", "1 new bug: a restart loses the delayed SIGKILL of a daemon", "TLA+, model only", 1),
    ("Tue 8 Dec", "20:58", "cause", "Stuck in Running: #14878 explained, #11808 fixed on main, no cause for #15034 and #13238", "TLA+", 2),
    ("Tue 8 Dec", "20:58", "new", "1 new bug: an ended workflow keeps its parallelism slot", "TLA+, confirmed by a Go test, fix proposed", 1),
    ("Tue 8 Dec", "21:05", "github", "Scorecard updated: 3 of 22 issues done", ""),
    ("Tue 8 Dec", "21:20", "milestone", "Commits on the group branches use Alex's name for DCO", ""),
    ("Tue 8 Dec", "21:25", "milestone", "All TLA+ groups done: 11 of 22 tracked issues", "11 wait for go2lean"),
    ("Tue 8 Dec", "21:08", "github", "Causes posted on 9 reported issues", "6 causes found or partly found, 3 already fixed on main"),
]

SURFACE, TEXT, TEXT2, GRID = "#ffffff", "#191919", "#666666", "#e5e5e5"


def marker(shape, x, y, color):
    r = 6
    ring = f'stroke="{SURFACE}" stroke-width="2"'
    if shape == "circle":
        return f'<circle cx="{x}" cy="{y}" r="{r}" fill="{color}" {ring}/>'
    if shape == "square":
        return f'<rect x="{x - r + 1}" y="{y - r + 1}" width="{2 * r - 2}" height="{2 * r - 2}" rx="2" fill="{color}" {ring}/>'
    if shape == "diamond":
        return f'<polygon points="{x},{y - r - 1} {x + r + 1},{y} {x},{y + r + 1} {x - r - 1},{y}" fill="{color}" {ring}/>'
    return f'<polygon points="{x},{y - r - 1} {x + r + 1},{y + r} {x - r - 1},{y + r}" fill="{color}" {ring}/>'


def svg():
    _, NEW, CAUSE = table()
    w, row, top, x_time, x_line, x_text = 940, 30, 86, 92, 112, 130
    days = []
    for e in EVENTS:
        if not days or days[-1] != e[0]:
            days.append(e[0])
    h = top + row * (len(EVENTS) + len(days)) + 20
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}" '
           f'font-family="-apple-system, Helvetica, Arial, sans-serif" role="img" aria-label="Timeline of the formal verification work">',
           f'<rect width="{w}" height="{h}" fill="{SURFACE}"/>',
           f'<text x="24" y="32" font-size="18" font-weight="600" fill="{TEXT}">Formal verification of Argo Workflows: timeline</text>',
           f'<text x="24" y="52" font-size="12" fill="{TEXT2}">Times are US Pacific. A \u201c~\u201d time is approximate. {NEW} new bugs, {CAUSE} reported bugs explained.</text>']
    lx = 24
    for key in KINDS:
        name, color, shape = KINDS[key]
        out.append(marker(shape, lx + 6, 70, color))
        out.append(f'<text x="{lx + 18}" y="74" font-size="12" fill="{TEXT}">{html.escape(name)}</text>')
        lx += 30 + 7 * len(name)
    y, day = top, None
    first_y = None
    for d, t, kind, label, detail, *_ in EVENTS:
        if d != day:
            day = d
            y += row
            out.append(f'<text x="24" y="{y - 8}" font-size="13" font-weight="600" fill="{TEXT}">{d}</text>')
            out.append(f'<line x1="24" y1="{y - 2}" x2="{w - 24}" y2="{y - 2}" stroke="{GRID}" stroke-width="1"/>')
        y += row
        first_y = first_y or y
        name, color, shape = KINDS[kind]
        out.append(f'<text x="{x_time}" y="{y - 8 + 4}" font-size="12" fill="{TEXT2}" text-anchor="end">{t}</text>')
        out.append(marker(shape, x_line, y - 8, color))
        lab = html.escape(label)
        out.append(f'<text x="{x_text}" y="{y - 4}" font-size="13" fill="{TEXT}">{lab}'
                   + (f'<tspan fill="{TEXT2}" font-size="12">  ·  {html.escape(detail)}</tspan>' if detail else '')
                   + f'<title>{t} {d}: {name}: {lab}</title></text>')
    out.insert(4, f'<line x1="{x_line}" y1="{top + row}" x2="{x_line}" y2="{y - 8}" stroke="{GRID}" stroke-width="2"/>')
    out.append("</svg>")
    return "\n".join(out)


def table():
    rows = ["| Day | Time | Type | Event | New bugs (total) | Reported bugs explained (total) |", "|---|---|---|---|---|---|"]
    new = cause = 0
    for d, t, kind, label, detail, *n in EVENTS:
        if kind == "new":
            new += n[0]
        if kind == "cause":
            cause += n[0]
        ev = label + (f" ({detail})" if detail else "")
        rows.append(f"| {d} | {t} | {KINDS[kind][0]} | {ev} | {new} | {cause} |")
    return "\n".join(rows), new, cause


def main():
    open(os.path.join(HERE, "timeline.svg"), "w").write(svg())
    _, new, cause = table()
    print(f"new={new} cause={cause}")


if __name__ == "__main__":
    main()
