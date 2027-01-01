#!/usr/bin/env python3
"""Render the headless Luau CPU and Zstd-1/3 wire chart from cpu-benchmark.json."""

import argparse
import json
import math
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import matplotlib.font_manager as fm
from matplotlib.patches import FancyBboxPatch, Rectangle
from PIL import Image

TOOLS = ["satset", "blinkblox", "netray_compile", "ion", "blink", "courier"]
CPU_WORKLOADS = ["Entities", "Vectors", "Strings", "Booleans", "Mixed", "SingleValue"]

LABELS = {
    "satset": "Satset (runtime, delta)",
    "blinkblox": "BlinkBlox (v1.11.0 2d6e77e, Auto)",
    "netray_compile": "NetRay-C (v0.2.1 667f068, Repeat)",
    "ion": "Ion (v0.2 b4c7cbd, runtime)",
    "blink": "Blink (v0.18.9 86b04ef, AOT)",
    "courier": "Courier (v0.3.2 9d266f0, q-vec3)",
}

SHORT_NAME = {
    "satset": "Satset",
    "blinkblox": "BlinkBlox",
    "netray_compile": "NetRay",
    "ion": "Ion",
    "blink": "Blink",
    "courier": "Courier",
}

BG = "#FFFFFF"
ZEBRA = "#F8FAFC"
DIVIDER = "#CBD5E1"
GRID = "#E2E8F0"

TEXT_PRI = "#0B1B2B"
TEXT_BODY = "#1E293B"
TEXT_MUTED = "#475569"

TEAL = "#169C8E"
TEAL_TEXT = "#0C6B61"
TEAL_SOFT = "#E2F6F3"
LOW_PEER_BG = "#E2E8F0"

COLORS = {
    "satset": TEAL,
    "blinkblox": "#6E5F8F",
    "netray_compile": "#356EA3",
    "ion": "#4B68B8",
    "blink": "#6D5EAD",
    "courier": "#446A91",
}


def pick_font(candidates):
    installed = {f.name for f in fm.fontManager.ttflist}
    for name in candidates:
        if name in installed:
            return name
    return candidates[-1]


SANS = pick_font(["Helvetica Neue", "Arial", "Liberation Sans", "DejaVu Sans"])
MONO = pick_font(["Menlo", "Monaco", "Liberation Mono", "DejaVu Sans Mono"])


def data_bbox(artist, ax, renderer):
    return artist.get_window_extent(renderer=renderer).transformed(ax.transData.inverted())


def draw_rounded_bar(ax, x, y, w, h, facecolor, edgecolor="none", lw=0.0, radius=0.03, zorder=3):
    r = min(radius, h * 0.42, w * 0.45) if w > 0.01 else 0.0
    patch = FancyBboxPatch(
        (x, y), w, h,
        boxstyle=f"round,pad=0,rounding_size={r}",
        facecolor=facecolor, edgecolor=edgecolor, linewidth=lw, zorder=zorder,
    )
    ax.add_patch(patch)
    return patch


def fmt_bytes_pair(z1: float, z3: float) -> str:
    s1 = f"{z1:.2f}" if z1 < 10 else f"{z1:.1f}"
    s3 = f"{z3:.2f}" if z3 < 10 else f"{z3:.1f}"
    return f"{s1} / {s3} B"


def render_cpu_chart(json_path: Path, out_path: Path) -> None:
    payload = json.loads(json_path.read_text(encoding="utf-8"))
    meta = payload["meta"]
    res = payload["results"]
    tools = [t for t in TOOLS if t in res["Entities"]]

    totals = {t: sum(res[w][t]["p50_ms"] for w in CPU_WORKLOADS) for t in tools}
    min_tot = min(totals.values())
    order_cpu = sorted(tools, key=lambda t: totals[t])

    z_rels = {t: [] for t in tools}
    for w in CPU_WORKLOADS:
        mz = min(res[w][t]["zstd_b_pkt"] for t in tools)
        for t in tools:
            z_rels[t].append(res[w][t]["zstd_b_pkt"] / mz)
    z_gm = {t: math.exp(sum(math.log(v) for v in z_rels[t]) / len(CPU_WORKLOADS)) for t in tools}
    order_z = sorted(tools, key=lambda t: z_gm[t])

    fig_w, fig_h = 14.40, 12.25
    fig = plt.figure(figsize=(fig_w, fig_h), dpi=220, facecolor=BG)
    ax = fig.add_axes([0, 0, 1, 1], facecolor=BG)
    ax.set_xlim(0, fig_w)
    ax.set_ylim(0, fig_h)
    ax.invert_yaxis()
    ax.axis("off")

    fig.canvas.draw()
    renderer = fig.canvas.get_renderer()

    variant = meta.get("payload_variant", "moving")
    title = "Satset Packet Benchmark (Headless)"
    ver = f"v{meta['satset_version']}"
    title_obj = ax.text(0.40, 0.52, title, fontfamily=SANS, fontsize=22.5, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    title_bbox = data_bbox(title_obj, ax, renderer)
    ver_x = title_bbox.x1 + 0.16
    ver_obj = ax.text(ver_x + 0.08, 0.52, ver, fontfamily=MONO, fontsize=8.8, fontweight="bold", color="#FFFFFF", va="center", ha="left", zorder=4)
    ver_bbox = data_bbox(ver_obj, ax, renderer)
    pw = (ver_bbox.x1 - ver_bbox.x0) + 0.16
    draw_rounded_bar(ax, ver_x, 0.52 - 0.106, pw, 0.212, facecolor=TEAL, radius=0.045, zorder=3)
    ax.text(14.00, 0.52, f"git {meta.get('git_sha', 'head')}  ·  {variant}", fontfamily=MONO, fontsize=8.4, color=TEXT_MUTED, va="center", ha="right")

    sub = (
        f"Luau {meta['luau_version']} {meta['flags']}  ·  {meta['cpu']} ({meta.get('os', '')})  ·  "
        f"{meta['passes']} interleaved passes × {meta['frames_per_pass']} frames × {meta['events_per_frame']} events  ·  fire + flush + decode"
    )
    ax.text(0.40, 0.84, sub, fontfamily=SANS, fontsize=8.4, color=TEXT_MUTED, va="center", ha="left")
    ax.plot([0.40, 4.95], [1.03, 1.03], color=TEAL, lw=2.0, solid_capstyle="round")
    ax.plot([5.07, 14.00], [1.03, 1.03], color=DIVIDER, lw=0.95)

    ax.text(0.40, 1.34, "OVERALL 6-WORKLOAD CPU TIME & ZSTD-1 WIRE", fontfamily=SANS, fontsize=10.1, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    ax.text(0.40, 1.59, "Runtime libraries compared with AOT-compiled peers (opt-in delta modes noted). Lower CPU and smaller wire are better.", fontfamily=SANS, fontsize=8.3, color=TEXT_MUTED, va="center", ha="left")

    lx0, lbw = 3.20, 2.55
    cpu_max = math.ceil(max(totals.values()) * 1.18)
    ax.text(0.40, 1.90, "Total CPU p50 (ms, lower is less CPU)", fontfamily=SANS, fontsize=8.2, fontweight="bold", color=TEXT_MUTED, va="center", ha="left")
    y0, step, bh = 2.14, 0.34, 0.225
    yb = y0 + len(tools) * step - 0.06
    tick_step = 2 if cpu_max <= 12 else (4 if cpu_max <= 24 else 5)
    for tk in range(0, cpu_max + 1, tick_step):
        tx = lx0 + (tk / cpu_max) * lbw
        if tk > 0:
            ax.plot([tx, tx], [y0 - 0.04, yb], color=GRID, lw=0.6, zorder=1)
        ax.text(tx, yb + 0.13, f"{tk}ms", fontfamily=MONO, fontsize=7.5, color=TEXT_MUTED, va="center", ha="center")

    for i, t in enumerate(order_cpu):
        ry = y0 + i * step
        ym = ry + bh * 0.5
        ax.text(lx0 - 0.10, ym, LABELS[t], fontfamily=SANS, fontsize=8.2, fontweight="bold" if t == "satset" else "normal", color=TEXT_PRI if t == "satset" else TEXT_BODY, va="center", ha="right")
        w_in = max((totals[t] / cpu_max) * lbw, 0.12)
        draw_rounded_bar(ax, lx0, ry, w_in, bh, facecolor=COLORS[t], zorder=3)
        rel = totals[t] / min_tot
        ax.text(lx0 + w_in + 0.09, ym, f"{totals[t]:.2f} ms ({rel:.2f}×)", fontfamily=MONO, fontsize=8.0, fontweight="bold" if i == 0 else "normal", color=TEAL_TEXT if (i == 0 and t == "satset") else TEXT_BODY, va="center", ha="left")

    rx0, rbw = 10.22, 3.00
    z_max = math.ceil(max(z_gm.values()) * 1.15)
    ax.text(7.42, 1.90, "Zstd-1 Wire Geomean (1.00× = smallest)", fontfamily=SANS, fontsize=8.2, fontweight="bold", color=TEXT_MUTED, va="center", ha="left")
    z_step = 2 if z_max <= 10 else (4 if z_max <= 24 else 6)
    for tk in range(0, z_max + 1, z_step):
        tx = rx0 + (tk / z_max) * rbw
        if tk > 0:
            ax.plot([tx, tx], [y0 - 0.04, yb], color=GRID, lw=0.6, zorder=1)
        ax.text(tx, yb + 0.13, f"{tk}×", fontfamily=MONO, fontsize=7.5, color=TEXT_MUTED, va="center", ha="center")

    for i, t in enumerate(order_z):
        ry = y0 + i * step
        ym = ry + bh * 0.5
        ax.text(rx0 - 0.10, ym, LABELS[t], fontfamily=SANS, fontsize=8.2, fontweight="bold" if t == "satset" else "normal", color=TEXT_PRI if t == "satset" else TEXT_BODY, va="center", ha="right")
        w_in = max((z_gm[t] / z_max) * rbw, 0.16)
        draw_rounded_bar(ax, rx0, ry, w_in, bh, facecolor=COLORS[t], zorder=3)
        ax.text(rx0 + w_in + 0.09, ym, f"{z_gm[t]:.2f}×", fontfamily=MONO, fontsize=8.0, fontweight="bold" if i == 0 else "normal", color=TEAL_TEXT if (i == 0 and t == "satset") else TEXT_BODY, va="center", ha="left")

    ax.plot([0.40, 14.00], [4.48, 4.48], color=DIVIDER, lw=0.95)
    ax.text(0.40, 4.72, "PER-WORKLOAD CPU p50 (ms) AND ZSTD-1 / ZSTD-3 WIRE (BYTES PER EVENT)", fontfamily=SANS, fontsize=10.1, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    ax.text(0.40, 4.97, f"{variant.capitalize()} payload variant. Shaded cell marks the lowest p50 CPU time (or smallest wire) in that row.", fontfamily=SANS, fontsize=8.3, color=TEXT_MUTED, va="center", ha="left")

    col_ws = [1.44, 1.38, 1.38, 1.38, 1.38, 1.38, 1.38, 1.94, 1.94]
    cxs = []
    pos = 0.40
    for wc in col_ws:
        cxs.append(pos)
        pos += wc

    hdrs = ["Workload", "Satset", "BlinkBlox", "NetRay-C", "Ion", "Blink", "Courier", "Satset Z1 / Z3", "Best Peer Z1 / Z3"]
    yh = 5.28
    for ci, htxt in enumerate(hdrs):
        ax.text(cxs[ci] + (0.04 if ci == 0 else col_ws[ci] * 0.5), yh, htxt, fontfamily=SANS, fontsize=8.0, fontweight="bold" if ci in (1, 7) else "normal", color=TEAL_TEXT if ci in (1, 7) else TEXT_MUTED, va="center", ha="left" if ci == 0 else "center")
    ax.plot([0.40, 14.00], [yh + 0.14, yh + 0.14], color=TEXT_PRI, lw=1.0)

    def draw_center_pill(text_obj, cx, y, facecolor, edgecolor="none", lw=0.0):
        bbox = data_bbox(text_obj, ax, renderer)
        pw = (bbox.x1 - bbox.x0) + 0.14
        draw_rounded_bar(ax, cx - pw * 0.5, y - 0.0975, pw, 0.195, facecolor=facecolor, edgecolor=edgecolor, lw=lw, radius=0.032, zorder=1.2)

    yr = yh + 0.34
    for idx, wl in enumerate(CPU_WORKLOADS):
        if idx % 2 == 1:
            ax.add_patch(Rectangle((0.40, yr - 0.15), 13.60, 0.30, facecolor=ZEBRA, edgecolor="none", zorder=0.4))
        row_d = res[wl]
        min_cpu = min(row_d[t]["p50_ms"] for t in tools)
        ax.text(cxs[0] + 0.04, yr, wl, fontfamily=SANS, fontsize=8.4, fontweight="bold", color=TEXT_BODY, va="center", ha="left", zorder=2)
        for ti, t in enumerate(tools):
            v = row_d[t]["p50_ms"]
            v_txt = f"{v:.3f} ms"
            is_low = abs(v - min_cpu) < 1e-6
            cx = cxs[ti + 1] + col_ws[ti + 1] * 0.5
            txt_obj = ax.text(cx, yr, v_txt, fontfamily=MONO, fontsize=7.8, fontweight="bold" if is_low else "normal", color=TEAL_TEXT if (is_low and t == "satset") else (TEXT_PRI if is_low else TEXT_BODY), va="center", ha="center", zorder=2)
            if is_low:
                draw_center_pill(txt_obj, cx, yr, facecolor=TEAL_SOFT if t == "satset" else LOW_PEER_BG)

        sat_z1 = row_d["satset"]["zstd_b_pkt"]
        sat_z3 = row_d["satset"].get("zstd3_b_pkt", sat_z1)
        peer_z1 = min(row_d[t]["zstd_b_pkt"] for t in tools if t != "satset")
        peer_z3 = min(row_d[t].get("zstd3_b_pkt", row_d[t]["zstd_b_pkt"]) for t in tools if t != "satset")
        cx_sat = cxs[7] + col_ws[7] * 0.5
        sz_obj = ax.text(cx_sat, yr, fmt_bytes_pair(sat_z1, sat_z3), fontfamily=MONO, fontsize=7.8, fontweight="bold" if sat_z1 <= peer_z1 else "normal", color=TEAL_TEXT if sat_z1 <= peer_z1 else TEXT_BODY, va="center", ha="center", zorder=2)
        if sat_z1 <= peer_z1:
            draw_center_pill(sz_obj, cx_sat, yr, facecolor=TEAL_SOFT, edgecolor=TEAL, lw=0.65)
        ax.text(cxs[8] + col_ws[8] * 0.5, yr, fmt_bytes_pair(peer_z1, peer_z3), fontfamily=MONO, fontsize=7.8, color=TEXT_MUTED, va="center", ha="center", zorder=2)
        yr += 0.325

    ax.plot([0.40, 14.00], [7.54, 7.54], color=DIVIDER, lw=0.95)
    ax.text(0.40, 7.78, "PER-WORKLOAD CPU BREAKDOWN (TOTAL p50, SPLIT fire / flush / decode p50)", fontfamily=SANS, fontsize=10.1, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
    ax.text(0.40, 8.03, "Labels show total p50 ms and (fire / flush / decode) median ms. Delta compression CPU cost shows inside flush and decode.", fontfamily=SANS, fontsize=8.3, color=TEXT_MUTED, va="center", ha="left")

    rows = [("Entities", "Vectors", "Strings"), ("Booleans", "Mixed", "SingleValue")]
    panel_w = 4.30
    gutter = 0.35
    for r, row_wls in enumerate(rows):
        y_top = 8.34 + r * 1.62
        for c, wl in enumerate(row_wls):
            px = 0.40 + c * (panel_w + gutter)
            row_d = res[wl]
            w_max = max(row_d[t]["p50_ms"] for t in tools)
            ax.text(px, y_top + 0.08, wl, fontfamily=SANS, fontsize=9.2, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
            ax.text(px + panel_w, y_top + 0.08, f"min {min(row_d[t]['p50_ms'] for t in tools):.3f} ms", fontfamily=MONO, fontsize=7.6, color=TEXT_MUTED, va="center", ha="right")
            ax.plot([px, px + panel_w], [y_top + 0.21, y_top + 0.21], color=DIVIDER, lw=0.8)

            bx0, bw = px + 0.80, 1.50
            ys, step_p, bh_p = y_top + 0.30, 0.184, 0.124
            for ti, t in enumerate(tools):
                ry = ys + ti * step_p
                ym = ry + bh_p * 0.5
                v = row_d[t]["p50_ms"]
                fi = row_d[t].get("fire_ms_p50")
                fl = row_d[t].get("flush_ms_p50")
                de = row_d[t].get("decode_ms_p50")
                p95 = row_d[t]["p95_ms"]
                ax.text(bx0 - 0.08, ym, SHORT_NAME[t], fontfamily=SANS, fontsize=7.6, fontweight="bold" if t == "satset" else "normal", color=TEXT_PRI if t == "satset" else TEXT_BODY, va="center", ha="right")
                w_in = max((v / w_max) * bw, 0.08)
                draw_rounded_bar(ax, bx0, ry, w_in, bh_p, facecolor=COLORS[t], zorder=3)
                if fi is not None and fl is not None and de is not None:
                    detail = f"{v:.3f} ({fi:.2f}/{fl:.2f}/{de:.2f})"
                else:
                    detail = f"{v:.3f} ms (p95 {p95:.3f})"
                ax.text(bx0 + w_in + 0.07, ym, detail, fontfamily=MONO, fontsize=6.4, color=TEAL_TEXT if t == "satset" else TEXT_MUTED, va="center", ha="left")

    ax.plot([0.40, 14.00], [11.68, 11.68], color=DIVIDER, lw=0.9)
    ax.text(0.40, 11.94, "Published by .github/workflows/benchmarks.yml  ·  6 of 14 Studio libraries run without Roblox runtime APIs  ·  Ion (v0.2 b4c7cbd) unmodified", fontfamily=SANS, fontsize=7.8, color=TEXT_MUTED, va="center", ha="left")
    ax.text(14.00, 11.94, f"Satset {ver}", fontfamily=MONO, fontsize=7.8, fontweight="bold", color=TEXT_PRI, va="center", ha="right")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out_path, dpi=220, facecolor=BG)
    plt.close(fig)
    im = Image.open(out_path)
    print(f"SAVED CHART: {out_path} | {im.width}x{im.height} | W/H={im.width / im.height:.3f} | corner={im.getpixel((0, 0))} | {out_path.stat().st_size:,} bytes")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    args = ap.parse_args()
    render_cpu_chart(args.input, args.out)


if __name__ == "__main__":
    main()
