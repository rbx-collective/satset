#!/usr/bin/env python3
"""Render the Satset Studio benchmark chart to docs/assets/benchmarks-studio.png."""

import argparse
import json
import math
import statistics
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import matplotlib.font_manager as fm
from matplotlib.patches import FancyBboxPatch, PathPatch, Rectangle
from matplotlib.path import Path as MplPath
from PIL import Image

REPO = Path(__file__).resolve().parents[1]
BENCH_DIR = REPO / "benchmarks"
DEFAULT_OUT = REPO / "docs/assets/benchmarks-studio.png"

WORKLOADS = ["Entities", "Vectors", "Mixed", "Booleans", "SingleValue", "Strings"]

ALL_TOOLS = [
    "satset",
    "warp",
    "quicknet",
    "netray_compile",
    "lync",
    "ion",
    "courier",
    "zap",
    "blink",
    "jolt",
    "virtualnet",
    "blinkblox",
    "relay",
    "roblox",
]

FLOOR_TOOLS = [
    "satset",
    "warp",
    "quicknet",
    "netray_compile",
    "ion",
    "zap",
    "blink",
    "virtualnet",
]

GC_COMPARE_TOOLS = ["satset", "virtualnet", "ion", "warp", "blink"]

# Fallback min and max Kbps p50 from the December 31, 2026 three-run Studio capture when --static-runs is omitted
STATIC_3RUN_OBSERVED = {
    "Entities": {
        "satset": [2.78, 2.99],
        "warp": [8.12, 13.60],
        "quicknet": [38.95, 39.15],
        "netray_compile": [39.06, 39.10],
        "ion": [77.03, 77.40],
        "zap": [39.11, 39.12],
        "blink": [39.06, 39.20],
        "virtualnet": [39.44, 39.47],
    },
    "Vectors": {
        "satset": [2.73, 2.85],
        "warp": [2.72, 6.02],
        "quicknet": [38.99, 39.26],
        "netray_compile": [72.45, 72.68],
        "ion": [77.01, 77.19],
        "zap": [72.70, 72.88],
        "blink": [72.84, 73.12],
        "virtualnet": [72.93, 73.22],
    },
    "Mixed": {
        "satset": [2.40, 2.56],
        "warp": [2.33, 2.65],
        "quicknet": [4.29, 4.43],
        "netray_compile": [4.99, 5.27],
        "ion": [4.04, 4.34],
        "zap": [5.00, 5.30],
        "blink": [5.18, 5.39],
        "virtualnet": [5.52, 5.60],
    },
    "Booleans": {
        "satset": [2.52, 2.60],
        "warp": [2.43, 3.29],
        "quicknet": [10.29, 10.53],
        "netray_compile": [10.31, 10.55],
        "ion": [10.14, 10.48],
        "zap": [29.37, 29.53],
        "blink": [29.38, 29.62],
        "virtualnet": [2324.70, 2330.06],
    },
    "SingleValue": {
        "satset": [2.41, 2.53],
        "warp": [2.38, 2.54],
        "quicknet": [2.60, 2.68],
        "netray_compile": [2.47, 2.63],
        "ion": [2.32, 2.56],
        "zap": [2.57, 2.69],
        "blink": [2.47, 2.65],
        "virtualnet": [3.00, 3.06],
    },
    "Strings": {
        "satset": [3.33, 3.40],
        "warp": [3.78, 11.85],
        "quicknet": [95.88, 97.08],
        "netray_compile": [96.45, 96.62],
        "ion": [765.29, 768.55],
        "zap": [100.56, 100.69],
        "blink": [100.49, 101.02],
        "virtualnet": [96.15, 96.85],
    },
}

DISPLAY_NAME = {
    "satset": "Satset",
    "warp": "Warp",
    "quicknet": "QuickNet",
    "netray_compile": "NetRay-Compile",
    "lync": "Lync",
    "ion": "Ion",
    "courier": "Courier",
    "zap": "Zap",
    "blink": "Blink",
    "jolt": "Jolt",
    "virtualnet": "VirtualNet",
    "blinkblox": "BlinkBlox",
    "relay": "Relay",
    "roblox": "Roblox baseline",
}

SHORT_NAME = {
    "satset": "Satset",
    "warp": "Warp",
    "quicknet": "QuickNet",
    "netray_compile": "NetRay",
    "lync": "Lync",
    "ion": "Ion",
    "courier": "Courier",
    "zap": "Zap",
    "blink": "Blink",
    "jolt": "Jolt",
    "virtualnet": "VirtualNet",
    "blinkblox": "BlinkBlox",
    "relay": "Relay",
    "roblox": "Roblox",
}

BG = "#FFFFFF"
SURFACE = "#F1F5F9"
ZEBRA = "#F8FAFC"
DIVIDER = "#CBD5E1"
GRID = "#E2E8F0"

TEXT_PRI = "#0B1B2B"
TEXT_BODY = "#1E293B"
TEXT_MUTED = "#475569"

TEAL = "#169C8E"
TEAL_TEXT = "#0C6B61"
TEAL_SOFT = "#E2F6F3"
FLOOR_FILL = "#E0F5F2"
FLOOR_LINE = "#137A70"

WARP_AMBER = "#D97724"
WARP_STRIPE = "#FFF3E0"
WARP_EDGE = "#8F4A0E"
WARP_TEXT = "#9A4D0B"

RELAY_BG = "#FCEBEC"
RELAY_EDGE = "#C94A52"
RELAY_TEXT = "#9E2A31"

LOW_PEER_BG = "#E2E8F0"
BREAK_LINE = "#334155"

COLORS = {
    "satset": TEAL,
    "warp": WARP_AMBER,
    "quicknet": "#2B7FA8",
    "netray_compile": "#356EA3",
    "lync": "#2F868A",
    "ion": "#4B68B8",
    "courier": "#446A91",
    "zap": "#5A64AD",
    "blink": "#6D5EAD",
    "jolt": "#53728E",
    "virtualnet": "#3B8572",
    "blinkblox": "#6E5F8F",
    "relay": RELAY_BG,
    "roblox": "#94A3B8",
}


def pick_font(candidates):
    installed = {f.name for f in fm.fontManager.ttflist}
    for name in candidates:
        if name in installed:
            return name
    return candidates[-1]


SANS = pick_font(["Helvetica Neue", "Arial", "DejaVu Sans"])
MONO = pick_font(["Menlo", "Monaco", "DejaVu Sans Mono"])


def load_json(path: Path):
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def load_static_ranges(static_runs_dir: Path | None):
    if static_runs_dir is None:
        return STATIC_3RUN_OBSERVED
    files = [
        static_runs_dir / "static_full_14tools.json",
        static_runs_dir / "static_full_14tools_v2.json",
        static_runs_dir / "static_full_14tools_v3.json",
    ]
    passes = [load_json(p) for p in files]
    ranges = {}
    for wl in WORKLOADS:
        ranges[wl] = {}
        for t in FLOOR_TOOLS:
            if passes[0][wl][t].get("Status") == "skipped":
                continue
            vals = [round(p[wl][t]["NormalizedBandwidth"][0], 2) for p in passes]
            ranges[wl][t] = [min(vals), max(vals)]
    return ranges


def get_calls(row):
    ws = row.get("WireShape") or {}
    for key in ("reliableCommits", "encodeCalls", "sendCalls"):
        val = ws.get(key)
        if val is not None:
            return int(val)
    return None


def get_gc(row):
    gs = row.get("GcShape") or {}
    return gs.get("positiveGcBytesPerPacket")


def is_skipped(row):
    return row.get("Status") == "skipped"


def is_complete(row):
    return (
        not is_skipped(row)
        and row.get("Sent") == 120000
        and row.get("Recieve") == 120000
    )


def fmt_kbps(val):
    if val >= 10000:
        return f"{val / 1000:.0f}k Kbps"
    if val >= 1000:
        return f"{val:,.0f} Kbps"
    if val >= 100:
        return f"{val:.0f} Kbps"
    if val >= 10:
        return f"{val:.1f} Kbps"
    return f"{val:.2f} Kbps"


def fmt_kbps_num(val):
    if val >= 1000:
        return f"{val:,.0f}"
    if val >= 100:
        return f"{val:.1f}"
    return f"{val:.2f}"


def fmt_mult(val):
    if val >= 1000:
        return f"{val / 1000:.1f}k×"
    if val >= 100:
        return f"{val:.0f}×"
    if val >= 10:
        return f"{val:.1f}×"
    return f"{val:.2f}×"


def fmt_gc(val):
    if val >= 100:
        return f"{val:,.0f}"
    return f"{val:.1f}"


def data_bbox(artist, ax, renderer):
    return artist.get_window_extent(renderer=renderer).transformed(ax.transData.inverted())


def compute_suite_stats(data):
    refs = {}
    rels = {t: [] for t in ALL_TOOLS}
    gcs = {t: [] for t in ALL_TOOLS}
    fps_list = {t: [] for t in ALL_TOOLS}
    dur_list = {t: [] for t in ALL_TOOLS}
    full_count = {t: 0 for t in ALL_TOOLS}
    part_count = {t: 0 for t in ALL_TOOLS}

    for w in WORKLOADS:
        comp_bws = [
            data[w][t]["NormalizedBandwidth"][0]
            for t in ALL_TOOLS
            if is_complete(data[w][t])
        ]
        ref = min(comp_bws)
        refs[w] = ref
        for t in ALL_TOOLS:
            row = data[w][t]
            if is_skipped(row):
                continue
            bw = row["NormalizedBandwidth"][0]
            rels[t].append(bw / ref)
            if is_complete(row):
                full_count[t] += 1
            else:
                part_count[t] += 1
            gc = get_gc(row)
            if gc is not None:
                gcs[t].append(gc)
            fr = row.get("Framerate") or []
            if len(fr) > 1:
                fps_list[t].append(fr[1])
            if row.get("Duration") is not None:
                dur_list[t].append(row["Duration"])

    return {
        "refs": refs,
        "geomean": {t: math.exp(sum(math.log(v) for v in rels[t]) / len(rels[t])) if rels[t] else None for t in ALL_TOOLS},
        "avg_gc": {t: sum(gcs[t]) / len(gcs[t]) if gcs[t] else None for t in ALL_TOOLS},
        "worst_fps": {t: min(fps_list[t]) if fps_list[t] else None for t in ALL_TOOLS},
        "max_dur": {t: max(dur_list[t]) if dur_list[t] else None for t in ALL_TOOLS},
        "full_count": full_count,
        "part_count": part_count,
    }


def make_split_clip_path(x, y, w, h, gap=0.056, stub=0.125, slant=0.032):
    bx = x + w - stub - gap
    verts = [
        (x - 0.02, y - 0.02),
        (bx - slant, y - 0.02),
        (bx + slant, y + h + 0.02),
        (x - 0.02, y + h + 0.02),
        (x - 0.02, y - 0.02),
        (bx + gap - slant, y - 0.02),
        (x + w + 0.02, y - 0.02),
        (x + w + 0.02, y + h + 0.02),
        (bx + gap + slant, y + h + 0.02),
        (bx + gap - slant, y - 0.02),
    ]
    codes = [
        MplPath.MOVETO, MplPath.LINETO, MplPath.LINETO, MplPath.LINETO, MplPath.CLOSEPOLY,
        MplPath.MOVETO, MplPath.LINETO, MplPath.LINETO, MplPath.LINETO, MplPath.CLOSEPOLY,
    ]
    return MplPath(verts, codes), bx, gap, slant


def draw_rounded_bar(
    ax, x, y, w, h, facecolor, edgecolor="none", lw=0.0, linestyle="solid",
    radius=0.03, zorder=3, clipped=False, break_color=BREAK_LINE,
):
    r = min(radius, h * 0.42, w * 0.45) if w > 0.01 else 0.0
    if not clipped:
        patch = FancyBboxPatch(
            (x, y), w, h,
            boxstyle=f"round,pad=0,rounding_size={r}",
            facecolor=facecolor, edgecolor=edgecolor, linewidth=lw, linestyle=linestyle, zorder=zorder,
        )
        ax.add_patch(patch)
        return patch

    split_path, bx, gap, slant = make_split_clip_path(x, y, w, h)
    clip_patch = PathPatch(split_path, facecolor="none", edgecolor="none", transform=ax.transData)
    ax.add_patch(clip_patch)
    patch = FancyBboxPatch(
        (x, y), w, h,
        boxstyle=f"round,pad=0,rounding_size={r}",
        facecolor=facecolor, edgecolor=edgecolor, linewidth=lw, linestyle=linestyle, zorder=zorder,
    )
    patch.set_clip_path(clip_patch)
    ax.add_patch(patch)
    for off in (0.0, gap):
        ax.plot([bx + off - slant, bx + off + slant], [y - 0.004, y + h + 0.004], color=break_color, lw=0.95, zorder=zorder + 0.6, solid_capstyle="round")
    return patch


def draw_warp_striped_bar(ax, x, y, w, h, zorder=3, clipped=False):
    r = min(0.03, h * 0.42, w * 0.45)
    outer_clip = None
    if clipped:
        split_path, bx, gap, slant = make_split_clip_path(x, y, w, h)
        outer_clip = PathPatch(split_path, facecolor="none", edgecolor="none", transform=ax.transData)
        ax.add_patch(outer_clip)

    base = FancyBboxPatch((x, y), w, h, boxstyle=f"round,pad=0,rounding_size={r}", facecolor=WARP_AMBER, edgecolor="none", lw=0, zorder=zorder)
    if outer_clip is not None:
        base.set_clip_path(outer_clip)
    ax.add_patch(base)

    hatch = Rectangle((x, y), w, h, facecolor="none", edgecolor=WARP_STRIPE, lw=0.0, hatch="////", alpha=0.35, zorder=zorder + 0.2)
    hatch.set_clip_path(base)
    ax.add_patch(hatch)

    border = FancyBboxPatch((x, y), w, h, boxstyle=f"round,pad=0,rounding_size={r}", facecolor="none", edgecolor=WARP_EDGE, lw=1.0, linestyle=(0, (3.2, 2.0)), zorder=zorder + 0.4)
    if outer_clip is not None:
        border.set_clip_path(outer_clip)
    ax.add_patch(border)

    if clipped:
        for off in (0.0, gap):
            ax.plot([bx + off - slant, bx + off + slant], [y - 0.004, y + h + 0.004], color=WARP_EDGE, lw=0.95, zorder=zorder + 0.6, solid_capstyle="round")


def draw_relay_hatched_bar(ax, x, y, w, h, zorder=3, clipped=False):
    r = min(0.03, h * 0.42, w * 0.45)
    outer_clip = None
    if clipped:
        split_path, bx, gap, slant = make_split_clip_path(x, y, w, h)
        outer_clip = PathPatch(split_path, facecolor="none", edgecolor="none", transform=ax.transData)
        ax.add_patch(outer_clip)

    base = FancyBboxPatch((x, y), w, h, boxstyle=f"round,pad=0,rounding_size={r}", facecolor=RELAY_BG, edgecolor="none", lw=0, zorder=zorder)
    if outer_clip is not None:
        base.set_clip_path(outer_clip)
    ax.add_patch(base)

    hatch = Rectangle((x, y), w, h, facecolor="none", edgecolor=RELAY_EDGE, lw=0.0, hatch="////", alpha=0.35, zorder=zorder + 0.2)
    hatch.set_clip_path(base)
    ax.add_patch(hatch)

    border = FancyBboxPatch((x, y), w, h, boxstyle=f"round,pad=0,rounding_size={r}", facecolor="none", edgecolor=RELAY_EDGE, lw=0.95, zorder=zorder + 0.4)
    if outer_clip is not None:
        border.set_clip_path(outer_clip)
    ax.add_patch(border)

    if clipped:
        for off in (0.0, gap):
            ax.plot([bx + off - slant, bx + off + slant], [y - 0.004, y + h + 0.004], color=RELAY_EDGE, lw=0.95, zorder=zorder + 0.6, solid_capstyle="round")


def draw_header(ax, renderer, version_label: str):
    title_obj = ax.text(0.42, 0.44, "Satset Studio benchmarks", fontfamily=SANS, fontsize=25.5, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    title_bbox = data_bbox(title_obj, ax, renderer)
    ver_x = title_bbox.x1 + 0.18
    ver_obj = ax.text(ver_x + 0.09, 0.44, version_label, fontfamily=MONO, fontsize=9.6, fontweight="bold", color="#FFFFFF", va="center", ha="left", zorder=4)
    ver_bbox = data_bbox(ver_obj, ax, renderer)
    pw = (ver_bbox.x1 - ver_bbox.x0) + 0.18
    draw_rounded_bar(ax, ver_x, 0.44 - 0.115, pw, 0.230, facecolor=TEAL, radius=0.048, zorder=3)
    ax.text(15.18, 0.44, "Measured data only", fontfamily=SANS, fontsize=9.6, color=TEXT_MUTED, va="center", ha="right")

    ax.text(
        0.42, 0.76,
        "Roblox Studio  ·  14 libraries  ·  600 frames × 200 events (120,000 per workload)  ·  Moving & Static (Run 3 of 3)",
        fontfamily=SANS, fontsize=9.5, color=TEXT_MUTED, va="center", ha="left",
    )
    ax.plot([0.42, 5.20], [0.94, 0.94], color=TEAL, lw=2.2, solid_capstyle="round")
    ax.plot([5.32, 15.18], [0.94, 0.94], color=DIVIDER, lw=1.0)

    draw_rounded_bar(ax, 0.42, 1.06, 14.76, 0.38, facecolor=SURFACE, edgecolor=DIVIDER, lw=0.85, radius=0.06, zorder=1)
    ym = 1.25

    lx = 0.64
    draw_rounded_bar(ax, lx, ym - 0.078, 0.38, 0.156, facecolor=TEAL, radius=0.025, zorder=3)
    ax.text(lx + 0.47, ym, "Satset (600 sends)", fontfamily=SANS, fontsize=8.8, fontweight="bold", color=TEXT_PRI, va="center")

    lx = 3.30
    draw_warp_striped_bar(ax, lx, ym - 0.078, 0.38, 0.156, zorder=3)
    ax.text(lx + 0.47, ym, "Warp (grouped frames, <600 sends)", fontfamily=SANS, fontsize=8.8, color=TEXT_BODY, va="center")

    lx = 7.45
    ax.add_patch(Rectangle((lx, ym - 0.084), 0.38, 0.168, facecolor=FLOOR_FILL, edgecolor=FLOOR_LINE, lw=0.85, linestyle=(0, (2.4, 1.8)), zorder=3))
    ax.plot([lx + 0.03, lx + 0.35], [ym, ym], color=TEXT_PRI, lw=1.25, linestyle=(0, (1.8, 1.3)), zorder=4)
    for wx in (lx + 0.03, lx + 0.35):
        ax.plot([wx, wx], [ym - 0.046, ym + 0.046], color=TEXT_PRI, lw=1.25, zorder=4)
    ax.text(lx + 0.47, ym, "3-run static spread (Run 1 to Run 3)", fontfamily=SANS, fontsize=8.8, color=TEXT_BODY, va="center")

    lx = 11.45
    draw_relay_hatched_bar(ax, lx, ym - 0.078, 0.38, 0.156, zorder=3)
    ax.text(lx + 0.47, ym, "Relay (skipped >64 cap or ~20%)", fontfamily=SANS, fontsize=8.8, color=TEXT_BODY, va="center")


def draw_section1_all14(ax, m_stats, s_stats):
    x0, x1 = 0.42, 15.18
    ax.text(x0, 1.72, "ALL 14 LIBRARIES  ·  BANDWIDTH, GC, FRAME RATE & DURATION", fontfamily=SANS, fontsize=10.8, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    ax.text(x0, 1.96, "Sorted by Moving bandwidth (1.00× = lowest complete library). Lower bandwidth, lower GC, lower time, and higher FPS are better.", fontfamily=SANS, fontsize=8.9, color=TEXT_MUTED, va="center", ha="left")

    name_r = 2.10
    bw_x0, bw_w = 2.22, 3.18
    bw_num_r = 6.32
    stat_r = 7.36
    gc_x0, gc_w = 7.58, 2.86
    gc_num_r = 11.42
    fps_r = 12.24
    dur_r = 13.34
    comp_r = 15.14

    yh = 2.24
    ax.text(name_r, yh, "Library", fontfamily=SANS, fontsize=8.6, fontweight="bold", color=TEXT_MUTED, va="center", ha="right")
    ax.text(bw_x0 + bw_w * 0.5, yh, "Moving BW (0 to 10×)", fontfamily=SANS, fontsize=8.6, fontweight="bold", color=TEXT_MUTED, va="center", ha="center")
    ax.text(bw_num_r, yh, "Move", fontfamily=SANS, fontsize=8.6, fontweight="bold", color=TEXT_MUTED, va="center", ha="right")
    ax.text(stat_r, yh, "Static", fontfamily=SANS, fontsize=8.6, fontweight="bold", color=TEXT_MUTED, va="center", ha="right")
    ax.text(gc_x0 + gc_w * 0.5, yh, "Moving Avg GC (0 to 3.4k bytes per event)", fontfamily=SANS, fontsize=8.0, fontweight="bold", color=TEXT_MUTED, va="center", ha="center")
    ax.text(gc_num_r, yh, "GC", fontfamily=SANS, fontsize=8.6, fontweight="bold", color=TEXT_MUTED, va="center", ha="right")
    ax.text(fps_r, yh, "FPS", fontfamily=SANS, fontsize=8.6, fontweight="bold", color=TEXT_MUTED, va="center", ha="right")
    ax.text(dur_r, yh, "Max Time", fontfamily=SANS, fontsize=8.6, fontweight="bold", color=TEXT_MUTED, va="center", ha="right")
    ax.text(comp_r, yh, "Complete", fontfamily=SANS, fontsize=8.6, fontweight="bold", color=TEXT_MUTED, va="center", ha="right")
    ax.plot([x0, x1], [2.36, 2.36], color=TEXT_PRI, lw=1.05)

    comp_non_rbx = sorted(
        [t for t in ALL_TOOLS if t not in ("relay", "roblox")],
        key=lambda t: m_stats["geomean"][t],
    )
    order = comp_non_rbx + ["relay", "roblox"]

    y0 = 2.49
    step = 0.268
    bh = 0.184
    gc_max = 3400.0
    bw_max = 10.0

    for tk in (2, 5, 10):
        tx = bw_x0 + (tk / bw_max) * bw_w
        ax.plot([tx, tx], [y0 - 0.05, y0 + 13 * step + bh + 0.04], color=GRID, lw=0.65, zorder=0.5)
    for gtk in (1000, 2000, 3000):
        tx = gc_x0 + (gtk / gc_max) * gc_w
        ax.plot([tx, tx], [y0 - 0.05, y0 + 13 * step + bh + 0.04], color=GRID, lw=0.65, zorder=0.5)

    for i, t in enumerate(order):
        ry = y0 + i * step
        ym = ry + bh * 0.5
        if t == "satset":
            ax.add_patch(Rectangle((x0, ry - 0.042), x1 - x0, bh + 0.084, facecolor=TEAL_SOFT, alpha=0.68, edgecolor="none", zorder=0.4))
        elif i % 2 == 1:
            ax.add_patch(Rectangle((x0, ry - 0.042), x1 - x0, bh + 0.084, facecolor=ZEBRA, edgecolor="none", zorder=0.3))

        mg = m_stats["geomean"][t]
        sg = s_stats["geomean"][t]
        gc = m_stats["avg_gc"][t]
        fps = m_stats["worst_fps"][t]
        mdur = m_stats["max_dur"][t]
        fc = m_stats["full_count"][t]
        pc = m_stats["part_count"][t]

        ax.text(
            name_r, ym, DISPLAY_NAME[t],
            fontfamily=SANS, fontsize=9.2,
            fontweight="bold" if t == "satset" else "normal",
            color=TEXT_PRI if t == "satset" else (RELAY_TEXT if t == "relay" else (TEXT_MUTED if t == "roblox" else TEXT_BODY)),
            va="center", ha="right",
        )

        if t == "relay":
            draw_relay_hatched_bar(ax, bw_x0, ry, bw_w, bh, zorder=3, clipped=True)
            ax.text(bw_x0 + 0.10, ym, "partial 2 of 6", fontfamily=MONO, fontsize=8.4, fontweight="bold", color=RELAY_TEXT, va="center", ha="left", zorder=6, bbox=dict(boxstyle="round,pad=0.10", facecolor="#FFFFFF", edgecolor="none", alpha=0.90))
        elif t == "warp":
            bw_in = max(min(mg / bw_max, 1.0) * bw_w, 0.16)
            draw_warp_striped_bar(ax, bw_x0, ry, bw_in, bh, zorder=3)
        else:
            clipped = mg > bw_max
            bw_in = max(min(mg / bw_max, 1.0) * bw_w, 0.16)
            draw_rounded_bar(ax, bw_x0, ry, bw_in, bh, facecolor=COLORS[t], zorder=3, clipped=clipped)
            if clipped:
                in_col = TEXT_PRI if t == "roblox" else "#FFFFFF"
                ax.text(bw_x0 + 0.10, ym, "off-scale", fontfamily=MONO, fontsize=8.4, fontweight="bold", color=in_col, va="center", ha="left", zorder=6)

        ax.text(bw_num_r, ym, fmt_mult(mg) + ("*" if t == "relay" else ""), fontfamily=MONO, fontsize=8.8, fontweight="bold" if t == "satset" else "normal", color=TEAL_TEXT if t == "satset" else (RELAY_TEXT if t == "relay" else TEXT_BODY), va="center", ha="right")

        s_txt = fmt_mult(sg) + ("*" if t == "relay" else "")
        ax.text(stat_r, ym, s_txt, fontfamily=MONO, fontsize=8.8, fontweight="bold" if t == "satset" else "normal", color=WARP_TEXT if t == "warp" else (RELAY_TEXT if t == "relay" else (TEAL_TEXT if t == "satset" else TEXT_BODY)), va="center", ha="right")

        gc_in = max(min(gc / gc_max, 1.0) * gc_w, 0.08)
        gc_col = TEAL if t == "satset" else (WARP_AMBER if t == "warp" else (RELAY_EDGE if t == "relay" else COLORS[t]))
        draw_rounded_bar(ax, gc_x0, ry, gc_in, bh, facecolor=gc_col, radius=0.025, zorder=3)
        ax.text(gc_num_r, ym, fmt_gc(gc) + ("*" if t == "relay" else ""), fontfamily=MONO, fontsize=8.8, fontweight="bold" if t in ("satset", "virtualnet", "roblox") else "normal", color=TEAL_TEXT if t == "satset" else (RELAY_TEXT if t == "relay" else TEXT_BODY), va="center", ha="right")

        ax.text(fps_r, ym, f"{fps:.0f}" + ("*" if t == "relay" else ""), fontfamily=MONO, fontsize=8.8, fontweight="bold" if fps >= 60 else "normal", color=TEAL_TEXT if t == "satset" else (RELAY_TEXT if t == "relay" else TEXT_BODY), va="center", ha="right")
        ax.text(dur_r, ym, f"{mdur:.2f}s", fontfamily=MONO, fontsize=8.8, color=TEXT_BODY if mdur <= 10.1 else WARP_TEXT, va="center", ha="right")

        comp_txt = f"{fc} of 6" if fc == 6 else f"{fc} full ({pc}p)"
        ax.text(comp_r, ym, comp_txt, fontfamily=MONO, fontsize=8.5, fontweight="bold" if t == "satset" else "normal", color=TEAL_TEXT if t == "satset" else (RELAY_TEXT if fc < 6 else TEXT_MUTED), va="center", ha="right")

    ax.text(x0, 6.38, "Amber striped Warp rows grouped multiple frames into fewer than 600 sends (460 to 595 on Static).  * Relay skipped 4 array workloads (>64 element cap) and admitted ~20% on 2.", fontfamily=SANS, fontsize=8.3, color=TEXT_MUTED, va="center", ha="left")


def draw_section2_compare(ax, renderer, moving, static, static_ranges):
    x0, x1 = 0.42, 15.18
    cw = x1 - x0

    ax.text(x0, 6.80, "PER-WORKLOAD BANDWIDTH AND GC (5 LIBRARIES)", fontfamily=SANS, fontsize=10.8, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    ax.text(x0, 7.03, "Exact Kbps p50 and GC bytes per event (120,000 events). Shaded GC cell marks the lowest among the 5 libraries shown.", fontfamily=SANS, fontsize=8.9, color=TEXT_MUTED, va="center", ha="left")

    col_ws = [1.50, 1.32, 2.22, 1.18, 1.10, 1.12, 1.02, 1.10, 1.10, 3.10]
    cxs = []
    pos = x0
    for wc in col_ws:
        cxs.append(pos)
        pos += wc

    hdrs = [
        ("Workload", "left"),
        ("Satset Kbps", "right"),
        ("Lowest Complete", "left"),
        ("Peer Med", "right"),
        ("Satset GC", "right"),
        ("VirtNet GC", "right"),
        ("Ion GC", "right"),
        ("Warp GC", "right"),
        ("Blink GC", "right"),
        ("FPS or 3-Run Range", "center"),
    ]
    yh = 7.30
    for i, (htxt, align) in enumerate(hdrs):
        if i == 2:
            ax_x = cxs[i] + 0.16
        elif align == "left":
            ax_x = cxs[i] + 0.04
        elif align == "right":
            ax_x = cxs[i] + col_ws[i] - 0.08
        else:
            ax_x = cxs[i] + col_ws[i] * 0.5
        ax.text(ax_x, yh, htxt, fontfamily=SANS, fontsize=8.4, fontweight="bold" if i in (1, 4) else "normal", color=TEAL_TEXT if i in (1, 4) else TEXT_MUTED, va="center", ha=align)
    ax.plot([x0, x1], [7.42, 7.42], color=TEXT_PRI, lw=1.05)

    def draw_right_pill(text_obj, y, facecolor, edgecolor="none", lw=0.0):
        bbox = data_bbox(text_obj, ax, renderer)
        pw = (bbox.x1 - bbox.x0) + 0.16
        px = bbox.x0 - 0.08
        draw_rounded_bar(ax, px, y - 0.092, pw, 0.184, facecolor=facecolor, edgecolor=edgecolor, lw=lw, radius=0.032, zorder=1.2)

    def draw_group(banner, y_start, data, is_static):
        ax.add_patch(Rectangle((x0, y_start - 0.11), cw, 0.23, facecolor=SURFACE, edgecolor="none", zorder=0.5))
        ax.text(x0 + 0.06, y_start + 0.005, banner, fontfamily=SANS, fontsize=8.4, fontweight="bold", color=TEXT_PRI, va="center", ha="left", zorder=2)
        y = y_start + 0.26
        for idx, w in enumerate(WORKLOADS):
            if idx % 2 == 1:
                ax.add_patch(Rectangle((x0, y - 0.125), cw, 0.25, facecolor=ZEBRA, edgecolor="none", zorder=0.4))
            comp = sorted([t for t in ALL_TOOLS if is_complete(data[w][t])], key=lambda t: data[w][t]["NormalizedBandwidth"][0])
            low_t = comp[0]
            low_bw = data[w][low_t]["NormalizedBandwidth"][0]
            sat_bw = data[w]["satset"]["NormalizedBandwidth"][0]
            comm_peers = [t for t in comp if t not in ("satset", "roblox")]
            peer_med_bw = statistics.median(data[w][t]["NormalizedBandwidth"][0] for t in comm_peers)

            sat_low_bw = low_t == "satset"
            sat_bw_txt = fmt_kbps_num(sat_bw)
            ax.text(cxs[0] + 0.04, y, w, fontfamily=SANS, fontsize=8.8, fontweight="bold", color=TEXT_BODY, va="center", ha="left", zorder=2)
            sat_txt_obj = ax.text(
                cxs[1] + col_ws[1] - 0.08, y, sat_bw_txt,
                fontfamily=MONO, fontsize=8.5,
                fontweight="bold" if sat_low_bw else "normal",
                color=TEAL_TEXT if sat_low_bw else TEXT_BODY,
                va="center", ha="right", zorder=2,
            )
            if sat_low_bw:
                draw_right_pill(sat_txt_obj, y, facecolor=TEAL_SOFT, edgecolor=TEAL, lw=0.7)

            lc = get_calls(data[w][low_t])
            is_grouped = low_t == "warp" and lc is not None and lc < 600
            low_txt = f"{SHORT_NAME[low_t]} {fmt_kbps_num(low_bw)} ({lc}/600)" if is_grouped else f"{SHORT_NAME[low_t]} {fmt_kbps_num(low_bw)}"
            ax.text(cxs[2] + 0.16, y, low_txt, fontfamily=MONO, fontsize=8.3, fontweight="bold" if low_t != "satset" else "normal", color=WARP_TEXT if is_grouped else (TEXT_PRI if low_t != "satset" else TEXT_MUTED), va="center", ha="left", zorder=2)
            ax.text(cxs[3] + col_ws[3] - 0.08, y, fmt_kbps_num(peer_med_bw), fontfamily=MONO, fontsize=8.5, color=TEXT_MUTED, va="center", ha="right", zorder=2)

            gc_vals = {gt: get_gc(data[w][gt]) for gt in GC_COMPARE_TOOLS}
            min_gc = min(gc_vals.values())
            for gi, gt in enumerate(GC_COMPARE_TOOLS):
                ci = 4 + gi
                gv = gc_vals[gt]
                gv_txt = fmt_gc(gv)
                is_low_gc = abs(gv - min_gc) < 1e-6
                gc_obj = ax.text(
                    cxs[ci] + col_ws[ci] - 0.08, y, gv_txt,
                    fontfamily=MONO, fontsize=8.5,
                    fontweight="bold" if is_low_gc else "normal",
                    color=TEAL_TEXT if (is_low_gc and gt == "satset") else (TEXT_PRI if is_low_gc else TEXT_BODY),
                    va="center", ha="right", zorder=2,
                )
                if is_low_gc:
                    draw_right_pill(gc_obj, y, facecolor=TEAL_SOFT if gt == "satset" else LOW_PEER_BG)

            if not is_static:
                sfps = data[w]["satset"]["Framerate"][1]
                sdur = data[w]["satset"]["Duration"]
                fmin = min(data[w][t]["Framerate"][1] for t in comp)
                rng = f"field {fmin:.0f}-60" if fmin < 60 else "field 60"
                ax.text(cxs[9] + col_ws[9] * 0.5, y, f"{sfps:.0f} FPS ({rng}) · {sdur:.1f}s", fontfamily=MONO, fontsize=8.2, color=TEXT_BODY, va="center", ha="center", zorder=2)
            else:
                vmin, vmax = static_ranges[w]["satset"]
                ax.text(cxs[9] + col_ws[9] * 0.5, y, f"Runs 1-3 [{vmin:.2f}-{vmax:.2f}] Kbps", fontfamily=MONO, fontsize=8.2, color=TEXT_MUTED, va="center", ha="center", zorder=2)
            y += 0.260
        return y

    ym_end = draw_group("MOVING  ·  ACTIVE CHANGING PAYLOAD", 7.60, moving, is_static=False)
    draw_group("STATIC  ·  REPEATED PAYLOAD  ·  RUN 3 PUBLISHED", ym_end + 0.12, static, is_static=True)


def draw_static_floor_panel(ax, renderer, x0, panel_w, y0, wl, static_data, static_ranges, x_max, x_ticks):
    label_w = 1.12
    bar_x0 = x0 + label_w + 0.10
    bar_w = panel_w - label_w - 0.18

    title_obj = ax.text(x0, y0 + 0.08, f"Static · {wl}", fontfamily=SANS, fontsize=9.8, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    title_bbox = data_bbox(title_obj, ax, renderer)
    ax.text(title_bbox.x1 + 0.18, y0 + 0.08, "Run 3 · dashed = Run 1 to 3", fontfamily=SANS, fontsize=8.2, color=TEAL_TEXT, va="center", ha="left")
    ax.text(x0 + panel_w, y0 + 0.08, "Kbps p50", fontfamily=MONO, fontsize=8.2, color=TEXT_MUTED, va="center", ha="right")
    ax.plot([x0, x0 + panel_w], [y0 + 0.20, y0 + 0.20], color=DIVIDER, lw=0.85)

    ys = y0 + 0.40
    step = 0.172
    bh = 0.122
    y_bot = ys + len(FLOOR_TOOLS) * step - 0.04

    fx0 = bar_x0 + (2.3 / x_max) * bar_w
    fx1 = bar_x0 + (2.6 / x_max) * bar_w
    ax.add_patch(Rectangle((fx0, ys - 0.025), fx1 - fx0, y_bot - ys + 0.035, facecolor=FLOOR_FILL, edgecolor="none", zorder=0.8))
    for fx in (fx0, fx1):
        ax.plot([fx, fx], [ys - 0.025, y_bot + 0.01], color=FLOOR_LINE, lw=0.85, linestyle=(0, (2.6, 2.0)), zorder=1.2)
    ax.text((fx0 + fx1) * 0.5, y0 + 0.30, "2.3 to 2.6 floor", fontfamily=SANS, fontsize=7.4, fontweight="bold", color=TEAL_TEXT, va="center", ha="center")

    for tk in x_ticks:
        tx = bar_x0 + (tk / x_max) * bar_w
        if tk > 0:
            ax.plot([tx, tx], [ys - 0.02, y_bot], color=GRID, lw=0.6, zorder=0.5)
        ax.text(tx, y_bot + 0.11, f"{tk:g}", fontfamily=MONO, fontsize=7.8, color=TEXT_MUTED, va="center", ha="center")

    for i, t in enumerate(FLOOR_TOOLS):
        ry = ys + i * step
        ym = ry + bh * 0.5
        row = static_data[wl][t]
        ax.text(x0 + label_w - 0.02, ym, SHORT_NAME[t], fontfamily=SANS, fontsize=8.4, fontweight="bold" if t == "satset" else "normal", color=TEXT_PRI if t == "satset" else TEXT_BODY, va="center", ha="right")

        bw_val = row["NormalizedBandwidth"][0]
        calls = get_calls(row)
        coalesced = t == "warp" and calls is not None and calls < 600
        clipped = bw_val > x_max
        bw_in = max(min(bw_val / x_max, 1.0) * bar_w, 0.10)

        if coalesced:
            draw_warp_striped_bar(ax, bar_x0, ry, bw_in, bh, zorder=3, clipped=clipped)
        else:
            draw_rounded_bar(ax, bar_x0, ry, bw_in, bh, facecolor=COLORS[t], zorder=3, clipped=clipped)

        if clipped:
            ax.text(bar_x0 + 0.09, ym, f"{fmt_kbps(bw_val)}  (off-scale)", fontfamily=MONO, fontsize=7.8, fontweight="bold", color="#FFFFFF", va="center", ha="left", zorder=6)
            continue

        vmin, vmax = static_ranges[wl][t]
        wx0 = bar_x0 + (min(vmin, x_max) / x_max) * bar_w
        wx1 = bar_x0 + (min(vmax, x_max) / x_max) * bar_w
        w_shown = (vmax - vmin) >= 0.03 and vmax <= x_max
        if w_shown:
            ax.plot([wx0, wx1], [ym, ym], color="#FFFFFF", lw=2.5, alpha=0.92, zorder=5.3)
            ax.plot([wx0, wx1], [ym, ym], color=TEXT_PRI, lw=1.25, linestyle=(0, (1.8, 1.3)), zorder=5.5)
            for wx in (wx0, wx1):
                ax.plot([wx, wx], [ym - 0.044, ym + 0.044], color="#FFFFFF", lw=2.3, alpha=0.92, zorder=5.4)
                ax.plot([wx, wx], [ym - 0.044, ym + 0.044], color=TEXT_PRI, lw=1.25, zorder=5.6)

        lx = (max(bar_x0 + bw_in, wx1) if w_shown else (bar_x0 + bw_in)) + 0.07
        if coalesced:
            info = f"{bw_val:.2f} · {calls} sends [{vmin:.2f}-{vmax:.2f}]"
            col = WARP_TEXT
        elif w_shown:
            info = f"{bw_val:.2f} [{vmin:.2f}-{vmax:.2f}]"
            col = TEAL_TEXT if t == "satset" else TEXT_BODY
        else:
            info = f"{bw_val:.2f}"
            col = TEXT_BODY
        ax.text(lx, ym, info, fontfamily=MONO, fontsize=7.8, fontweight="bold" if t == "satset" else "normal", color=col, va="center", ha="left", zorder=6)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    ap.add_argument("--static-runs", type=Path, default=None, help="Directory containing the three raw static run JSON files")
    ap.add_argument("--version", type=str, default="v0.7.0")
    args = ap.parse_args()

    moving = load_json(BENCH_DIR / "moving-benchmark.json")
    static = load_json(BENCH_DIR / "static-benchmark.json")
    static_ranges = load_static_ranges(args.static_runs)
    m_stats = compute_suite_stats(moving)
    s_stats = compute_suite_stats(static)

    fig_w, fig_h = 15.60, 14.60
    fig = plt.figure(figsize=(fig_w, fig_h), dpi=220, facecolor=BG)
    ax = fig.add_axes([0, 0, 1, 1], facecolor=BG)
    ax.set_xlim(0, fig_w)
    ax.set_ylim(0, fig_h)
    ax.invert_yaxis()
    ax.axis("off")

    fig.canvas.draw()
    renderer = fig.canvas.get_renderer()

    draw_header(ax, renderer, args.version)
    draw_section1_all14(ax, m_stats, s_stats)

    ax.plot([0.42, 15.18], [6.56, 6.56], color=DIVIDER, lw=0.95)
    draw_section2_compare(ax, renderer, moving, static, static_ranges)

    ax.plot([0.42, 15.18], [11.28, 11.28], color=DIVIDER, lw=0.95)
    ax.text(0.42, 11.50, "STATIC FRAMING FLOOR (3-RUN RANGE & WARP FRAME GROUPING)", fontfamily=SANS, fontsize=10.8, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    ax.text(0.42, 11.73, "Eight complete libraries near Roblox's 2.3 to 2.6 Kbps framing floor. Bars show Run 3; dashed brackets show Run 1 to Run 3.", fontfamily=SANS, fontsize=8.9, color=TEXT_MUTED, va="center", ha="left")

    draw_static_floor_panel(ax, renderer, 0.42, 7.12, 11.98, "Mixed", static, static_ranges, x_max=8.6, x_ticks=[0, 2, 4, 6, 8])
    draw_static_floor_panel(ax, renderer, 8.06, 7.12, 11.98, "SingleValue", static, static_ranges, x_max=6.0, x_ticks=[0, 1, 2, 3, 4, 5, 6])

    ax.plot([0.42, 15.18], [13.98, 13.98], color=DIVIDER, lw=0.9)
    ax.text(0.42, 14.17, "Data from benchmarks/moving-benchmark.json and benchmarks/static-benchmark.json  ·  Ion v0.2 (b4c7cbd) unmodified", fontfamily=SANS, fontsize=8.3, color=TEXT_MUTED, va="center", ha="left")
    ax.text(15.18, 14.17, f"Satset {args.version}", fontfamily=MONO, fontsize=8.4, fontweight="bold", color=TEXT_PRI, va="center", ha="right")
    ax.text(0.42, 14.38, "Static ran three full passes because repeated payloads sit near Roblox's 2.3 to 2.6 Kbps framing floor. Run 1 also carried a 33 to 49 ms timer offset removed before Run 2 and Run 3.", fontfamily=SANS, fontsize=8.1, color=TEXT_MUTED, va="center", ha="left")

    args.out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(args.out, dpi=220, facecolor=BG)
    plt.close(fig)

    im = Image.open(args.out)
    print(f"SAVED: {args.out} | {im.width}x{im.height} | W/H={im.width / im.height:.3f} | corner={im.getpixel((0, 0))} | {args.out.stat().st_size:,} bytes")


if __name__ == "__main__":
    main()
