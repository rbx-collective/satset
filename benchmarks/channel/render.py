#!/usr/bin/env python3
"""Render headless CPU and Studio Channel benchmark charts."""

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

WORKLOADS = ["Entities100", "Entities300", "Entities300Sparse"]
CPU_TOOLS = ["satset_reliable", "satset_unreliable", "lync_set", "replecs_jecs", "charm_sync", "raw_delta"]
BUFFER_TOOLS = {"satset_reliable", "satset_unreliable", "lync_set", "replecs_jecs"}
STUDIO_TOOLS = [
    "satset_reliable",
    "satset_unreliable",
    "lync_set",
    "replecs_jecs",
    "virtualnet",
    "replica",
    "charm_sync",
    "roblox_attributes",
    "raw_delta",
]

STUDIO_LABELS = {
    "satset_reliable": "Satset Reliable",
    "satset_unreliable": "Satset Unreliable",
    "lync_set": "Lync (v4.0.3 4cd65a8)",
    "replecs_jecs": "Replecs (v0.4.0-rc.5 8ff0a47) + Jecs (v1.0.15 c1c8e69)",
    "charm_sync": "Charm-Sync (v0.4.1 af4eb52)",
    "replica": "Replica (main 9cae236, WriteLib)",
    "virtualnet": "VirtualNet (v0.1.2 4e7d72b)",
    "roblox_attributes": "Roblox Attributes",
    "raw_delta": "Raw RemoteEvent",
}

CPU_LABELS = {
    "satset_reliable": "Satset Reliable",
    "satset_unreliable": "Satset Unreliable",
    "lync_set": "Lync (v4.0.3 4cd65a8)",
    "replecs_jecs": "Replecs (v0.4.0-rc.5 8ff0a47)",
    "charm_sync": "Charm-Sync (v0.4.1 af4eb52)",
    "raw_delta": "Raw RemoteEvent",
}

SHORT_NAME = {
    "satset_reliable": "Satset Reliable",
    "satset_unreliable": "Satset Unreliable",
    "lync_set": "Lync",
    "replecs_jecs": "Replecs",
    "charm_sync": "Charm",
    "replica": "Replica",
    "virtualnet": "VNet",
    "roblox_attributes": "Attrs",
    "raw_delta": "Raw",
}

BG = "#FFFFFF"
ZEBRA = "#F8FAFC"
DIVIDER = "#CBD5E1"
GRID = "#E2E8F0"

TEXT_PRI = "#0B1B2B"
TEXT_BODY = "#1E293B"
TEXT_MUTED = "#475569"

TEAL = "#169C8E"
TEAL_LIGHT = "#34B8AA"
TEAL_TEXT = "#0C6B61"
TEAL_SOFT = "#E2F6F3"
LOW_PEER_BG = "#E2E8F0"

COLORS = {
    "satset_reliable": TEAL,
    "satset_unreliable": TEAL_LIGHT,
    "lync_set": "#356EA3",
    "replecs_jecs": "#6E5F8F",
    "charm_sync": "#4B68B8",
    "replica": "#8A5A7B",
    "virtualnet": "#446A91",
    "roblox_attributes": "#B7791F",
    "raw_delta": "#64748B",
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
        (x, y),
        w,
        h,
        boxstyle=f"round,pad=0,rounding_size={r}",
        facecolor=facecolor,
        edgecolor=edgecolor,
        linewidth=lw,
        zorder=zorder,
    )
    ax.add_patch(patch)
    return patch


def fmt_pair(z1: float, z3: float) -> str:
    s1 = f"{z1:.2f}" if z1 < 10 else f"{z1:.1f}"
    s3 = f"{z3:.2f}" if z3 < 10 else f"{z3:.1f}"
    return f"{s1} / {s3} B"


def draw_header(fig, ax, renderer, title: str, ver: str, right_tag: str, subtitle: str, fig_w: float):
    title_obj = ax.text(
        0.40, 0.52, title, fontfamily=SANS, fontsize=22.0, fontweight="bold", color=TEXT_PRI, va="center", ha="left"
    )
    tb = data_bbox(title_obj, ax, renderer)
    ver_x = tb.x1 + 0.16
    ver_obj = ax.text(
        ver_x + 0.08,
        0.52,
        ver,
        fontfamily=MONO,
        fontsize=8.8,
        fontweight="bold",
        color="#FFFFFF",
        va="center",
        ha="left",
        zorder=4,
    )
    vb = data_bbox(ver_obj, ax, renderer)
    pw = (vb.x1 - vb.x0) + 0.16
    draw_rounded_bar(ax, ver_x, 0.52 - 0.106, pw, 0.212, facecolor=TEAL, radius=0.045, zorder=3)
    ax.text(fig_w - 0.40, 0.52, right_tag, fontfamily=MONO, fontsize=8.4, color=TEXT_MUTED, va="center", ha="right")
    ax.text(0.40, 0.84, subtitle, fontfamily=SANS, fontsize=8.3, color=TEXT_MUTED, va="center", ha="left")
    ax.plot([0.40, 4.95], [1.03, 1.03], color=TEAL, lw=2.0, solid_capstyle="round")
    ax.plot([5.07, fig_w - 0.40], [1.03, 1.03], color=DIVIDER, lw=0.95)


def render_cpu(json_path: Path, out_path: Path) -> None:
    payload = json.loads(json_path.read_text(encoding="utf-8"))
    meta = payload["meta"]
    res = payload["results"]
    tools = [t for t in CPU_TOOLS if t in res["Entities100"]]
    buf_tools = [t for t in tools if t in BUFFER_TOOLS and res["Entities100"][t].get("zstd3_b_update") is not None]

    totals = {t: sum(res[w][t]["p50_ms"] for w in WORKLOADS) for t in tools}
    min_tot = min(totals.values())
    order_cpu = sorted(tools, key=lambda t: totals[t])

    z_rels = {t: [] for t in buf_tools}
    for w in WORKLOADS:
        mz = min(res[w][t]["zstd3_b_update"] for t in buf_tools)
        for t in buf_tools:
            z_rels[t].append(res[w][t]["zstd3_b_update"] / mz)
    z_gm = {t: math.exp(sum(math.log(v) for v in z_rels[t]) / len(WORKLOADS)) for t in buf_tools}
    order_z = sorted(buf_tools, key=lambda t: z_gm[t])

    fig_w, fig_h = 14.40, 10.60
    fig = plt.figure(figsize=(fig_w, fig_h), dpi=220, facecolor=BG)
    ax = fig.add_axes([0, 0, 1, 1], facecolor=BG)
    ax.set_xlim(0, fig_w)
    ax.set_ylim(0, fig_h)
    ax.invert_yaxis()
    ax.axis("off")
    fig.canvas.draw()
    renderer = fig.canvas.get_renderer()

    ver = f"v{meta['satset_version']}"
    sub = (
        f"Luau {meta['luau_version']} {meta['flags']}  ·  {meta['cpu']} ({meta.get('os', '')})  ·  "
        f"{meta['passes']} interleaved passes × {meta['frames_per_pass']} frames  ·  mutate + flush + decode"
    )
    draw_header(
        fig,
        ax,
        renderer,
        "Satset Channel Benchmark (Headless)",
        ver,
        f"git {meta.get('git_sha', 'head')}  ·  server-to-client state sync",
        sub,
        fig_w,
    )

    ax.text(
        0.40,
        1.34,
        "Overall 3-Workload CPU Time and Zstd-3 Wire",
        fontfamily=SANS,
        fontsize=10.4,
        fontweight="bold",
        color=TEXT_PRI,
        va="center",
        ha="left",
    )
    ax.text(
        0.40,
        1.59,
        "Lower CPU and smaller compressed wire are better. Lua-table codecs report CPU, GC, and calls/frame only.",
        fontfamily=SANS,
        fontsize=8.3,
        color=TEXT_MUTED,
        va="center",
        ha="left",
    )

    lx0, lbw = 2.80, 2.95
    cpu_max = math.ceil(max(totals.values()) * 1.25 * 10) / 10
    ax.text(
        0.40,
        1.90,
        "Total CPU p50 (ms, lower is less CPU)",
        fontfamily=SANS,
        fontsize=8.2,
        fontweight="bold",
        color=TEXT_MUTED,
        va="center",
        ha="left",
    )
    y0, step, bh = 2.14, 0.34, 0.225
    yb = y0 + len(tools) * step - 0.06
    for idx_t in range(0, 5):
        tk = cpu_max * idx_t / 4
        tx = lx0 + (tk / cpu_max) * lbw
        if idx_t > 0:
            ax.plot([tx, tx], [y0 - 0.04, yb], color=GRID, lw=0.6, zorder=1)
        ax.text(tx, yb + 0.13, f"{tk:.2f}ms", fontfamily=MONO, fontsize=7.3, color=TEXT_MUTED, va="center", ha="center")

    for i, t in enumerate(order_cpu):
        ry = y0 + i * step
        ym = ry + bh * 0.5
        is_sat = t.startswith("satset_")
        ax.text(
            lx0 - 0.10,
            ym,
            CPU_LABELS[t],
            fontfamily=SANS,
            fontsize=8.0,
            fontweight="bold" if is_sat else "normal",
            color=TEXT_PRI if is_sat else TEXT_BODY,
            va="center",
            ha="right",
        )
        w_in = max((totals[t] / cpu_max) * lbw, 0.08)
        draw_rounded_bar(ax, lx0, ry, w_in, bh, facecolor=COLORS[t], zorder=3)
        rel = totals[t] / min_tot
        ax.text(
            lx0 + w_in + 0.09,
            ym,
            f"{totals[t]:.3f} ms ({rel:.2f}×)",
            fontfamily=MONO,
            fontsize=7.9,
            fontweight="bold" if is_sat else "normal",
            color=TEAL_TEXT if is_sat else TEXT_BODY,
            va="center",
            ha="left",
        )

    rx0, rbw = 9.90, 3.30
    z_max = math.ceil(max(z_gm.values()) * 1.18)
    ax.text(
        7.55,
        1.90,
        "Zstd-3 Wire Geomean (1.00× = smallest)",
        fontfamily=SANS,
        fontsize=8.2,
        fontweight="bold",
        color=TEXT_MUTED,
        va="center",
        ha="left",
    )
    yb_z = y0 + len(buf_tools) * step - 0.06
    for tk in range(0, z_max + 1):
        tx = rx0 + (tk / z_max) * rbw
        if tk > 0:
            ax.plot([tx, tx], [y0 - 0.04, yb_z], color=GRID, lw=0.6, zorder=1)
        ax.text(tx, yb_z + 0.13, f"{tk}×", fontfamily=MONO, fontsize=7.5, color=TEXT_MUTED, va="center", ha="center")

    for i, t in enumerate(order_z):
        ry = y0 + i * step
        ym = ry + bh * 0.5
        is_sat = t.startswith("satset_")
        ax.text(
            rx0 - 0.10,
            ym,
            CPU_LABELS[t],
            fontfamily=SANS,
            fontsize=8.0,
            fontweight="bold" if is_sat else "normal",
            color=TEXT_PRI if is_sat else TEXT_BODY,
            va="center",
            ha="right",
        )
        w_in = max((z_gm[t] / z_max) * rbw, 0.14)
        draw_rounded_bar(ax, rx0, ry, w_in, bh, facecolor=COLORS[t], zorder=3)
        ax.text(
            rx0 + w_in + 0.09,
            ym,
            f"{z_gm[t]:.2f}×",
            fontfamily=MONO,
            fontsize=8.0,
            fontweight="bold" if i == 0 else "normal",
            color=TEAL_TEXT if i == 0 else TEXT_BODY,
            va="center",
            ha="left",
        )

    ax.plot([0.40, fig_w - 0.40], [4.52, 4.52], color=DIVIDER, lw=0.95)
    ax.text(
        0.40,
        4.78,
        "Per-Workload CPU p50, GC+, and Zstd-1 / Zstd-3 Wire",
        fontfamily=SANS,
        fontsize=10.4,
        fontweight="bold",
        color=TEXT_PRI,
        va="center",
        ha="left",
    )
    ax.text(
        0.40,
        5.03,
        "Buffer-backed codecs list Zstd-1 / Zstd-3 bytes per update. Round-trip integrity verified via --verify (18/18, bad = 0).",
        fontfamily=SANS,
        fontsize=8.3,
        color=TEXT_MUTED,
        va="center",
        ha="left",
    )

    col_ws = [1.55, 1.72, 1.85, 1.25, 1.25, 1.25, 1.25, 3.48]
    cxs = []
    pos = 0.40
    for wc in col_ws:
        cxs.append(pos)
        pos += wc

    hdrs = [
        "Workload",
        *[SHORT_NAME[t] for t in tools],
        "Best Wire Z1 / Z3 (Satset Reliable)",
    ]
    yh = 5.36
    for ci, htxt in enumerate(hdrs):
        is_hi = ci in (1, 2, len(hdrs) - 1)
        ax.text(
            cxs[ci] + (0.04 if ci == 0 else col_ws[ci] * 0.5),
            yh,
            htxt,
            fontfamily=SANS,
            fontsize=8.0,
            fontweight="bold" if is_hi else "normal",
            color=TEAL_TEXT if ci in (1, len(hdrs) - 1) else TEXT_MUTED,
            va="center",
            ha="left" if ci == 0 else "center",
        )
    ax.plot([0.40, fig_w - 0.40], [yh + 0.14, yh + 0.14], color=TEXT_PRI, lw=1.0)

    def draw_pill(txt_obj, cx, y, facecolor, edgecolor="none", lw=0.0):
        bb = data_bbox(txt_obj, ax, renderer)
        pw = (bb.x1 - bb.x0) + 0.14
        draw_rounded_bar(
            ax, cx - pw * 0.5, y - 0.105, pw, 0.21, facecolor=facecolor, edgecolor=edgecolor, lw=lw, radius=0.032, zorder=1.2
        )

    yr = yh + 0.36
    for idx, wl in enumerate(WORKLOADS):
        if idx % 2 == 1:
            ax.add_patch(Rectangle((0.40, yr - 0.17), fig_w - 0.80, 0.34, facecolor=ZEBRA, edgecolor="none", zorder=0.4))
        row_d = res[wl]
        min_cpu = min(row_d[t]["p50_ms"] for t in tools)
        ax.text(cxs[0] + 0.04, yr, wl, fontfamily=SANS, fontsize=8.4, fontweight="bold", color=TEXT_BODY, va="center", ha="left", zorder=2)
        for ti, t in enumerate(tools):
            r = row_d[t]
            is_low = abs(r["p50_ms"] - min_cpu) < 1e-6
            cx = cxs[ti + 1] + col_ws[ti + 1] * 0.5
            txt = f"{r['p50_ms']:.3f} ms"
            tobj = ax.text(
                cx,
                yr,
                txt,
                fontfamily=MONO,
                fontsize=7.6,
                fontweight="bold" if is_low or t.startswith("satset_") else "normal",
                color=TEAL_TEXT if t.startswith("satset_") else (TEXT_PRI if is_low else TEXT_BODY),
                va="center",
                ha="center",
                zorder=2,
            )
            if is_low:
                draw_pill(tobj, cx, yr, facecolor=TEAL_SOFT if t.startswith("satset_") else LOW_PEER_BG)
        sr = row_d["satset_reliable"]
        wobj = ax.text(
            cxs[-1] + col_ws[-1] * 0.5,
            yr,
            f"{fmt_pair(sr['zstd1_b_update'], sr['zstd3_b_update'])}  ({sr['est_kbs_zstd3']:.1f} Kbps)",
            fontfamily=MONO,
            fontsize=7.6,
            fontweight="bold",
            color=TEAL_TEXT,
            va="center",
            ha="center",
            zorder=2,
        )
        draw_pill(wobj, cxs[-1] + col_ws[-1] * 0.5, yr, facecolor=TEAL_SOFT, edgecolor=TEAL, lw=0.6)
        yr += 0.36

    ax.plot([0.40, fig_w - 0.40], [6.76, 6.76], color=DIVIDER, lw=0.95)
    ax.text(
        0.40,
        7.04,
        "Per-Workload CPU Breakdown and GC+ Allocation",
        fontfamily=SANS,
        fontsize=10.4,
        fontweight="bold",
        color=TEXT_PRI,
        va="center",
        ha="left",
    )
    ax.text(
        0.40,
        7.29,
        "Labels show total p50 ms, (mutate / flush / decode), and positive GC bytes per update from the isolated GC pass.",
        fontfamily=SANS,
        fontsize=8.3,
        color=TEXT_MUTED,
        va="center",
        ha="left",
    )

    panel_w = 4.30
    gutter = 0.35
    y_top = 7.62
    for c, wl in enumerate(WORKLOADS):
        px = 0.40 + c * (panel_w + gutter)
        row_d = res[wl]
        w_max = max(row_d[t]["p50_ms"] for t in tools)
        ax.text(px, y_top + 0.08, wl, fontfamily=SANS, fontsize=9.4, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
        ax.text(
            px + panel_w,
            y_top + 0.08,
            f"min {min(row_d[t]['p50_ms'] for t in tools):.3f} ms",
            fontfamily=MONO,
            fontsize=7.6,
            color=TEXT_MUTED,
            va="center",
            ha="right",
        )
        ax.plot([px, px + panel_w], [y_top + 0.22, y_top + 0.22], color=DIVIDER, lw=0.8)
        bx0, bw = px + 1.16, 1.08
        ys, step_p, bh_p = y_top + 0.36, 0.30, 0.165
        for ti, t in enumerate(tools):
            ry = ys + ti * step_p
            ym = ry + bh_p * 0.5
            r = row_d[t]
            is_sat = t.startswith("satset_")
            ax.text(
                bx0 - 0.07,
                ym,
                SHORT_NAME[t],
                fontfamily=SANS,
                fontsize=7.3,
                fontweight="bold" if is_sat else "normal",
                color=TEXT_PRI if is_sat else TEXT_BODY,
                va="center",
                ha="right",
            )
            w_in = max((r["p50_ms"] / w_max) * bw, 0.07)
            draw_rounded_bar(ax, bx0, ry, w_in, bh_p, facecolor=COLORS[t], zorder=3)
            detail = (
                f"{r['p50_ms']:.3f} ({r['mutate_ms_p50']:.2f}/{r['flush_ms_p50']:.2f}/{r['decode_ms_p50']:.2f}) "
                f"{r['gc_pos_b_update']:.0f} B"
            )
            ax.text(
                bx0 + w_in + 0.05,
                ym,
                detail,
                fontfamily=MONO,
                fontsize=6.2,
                color=TEAL_TEXT if is_sat else TEXT_MUTED,
                va="center",
                ha="left",
            )

    ax.plot([0.40, fig_w - 0.40], [10.02, 10.02], color=DIVIDER, lw=0.9)
    ax.text(
        0.40,
        10.28,
        "Pins: Lync (v4.0.3 4cd65a8)  ·  Replecs (v0.4.0-rc.5 8ff0a47) + Jecs (v1.0.15 c1c8e69)  ·  Charm (v0.11.1 af4eb52) + Charm-Sync (v0.4.1 af4eb52)  ·  Raw Delta",
        fontfamily=SANS,
        fontsize=7.5,
        color=TEXT_MUTED,
        va="center",
        ha="left",
    )
    ax.text(fig_w - 0.40, 10.28, f"Satset {ver}", fontfamily=MONO, fontsize=7.8, fontweight="bold", color=TEXT_PRI, va="center", ha="right")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out_path, dpi=220, facecolor=BG)
    plt.close(fig)
    im = Image.open(out_path)
    print(f"SAVED CPU CHART: {out_path} | {im.width}x{im.height} | {out_path.stat().st_size:,} bytes")


def render_studio(json_path: Path, out_path: Path) -> None:
    payload = json.loads(json_path.read_text(encoding="utf-8"))
    meta = payload.get("meta", {})
    res = payload["results"]
    tools = [t for t in STUDIO_TOOLS if any(t in res.get(w, {}) for w in WORKLOADS)]

    fig_w, fig_h = 14.40, 9.38
    fig = plt.figure(figsize=(fig_w, fig_h), dpi=220, facecolor=BG)
    ax = fig.add_axes([0, 0, 1, 1], facecolor=BG)
    ax.set_xlim(0, fig_w)
    ax.set_ylim(0, fig_h)
    ax.invert_yaxis()
    ax.axis("off")
    fig.canvas.draw()
    renderer = fig.canvas.get_renderer()

    ver = f"v{meta.get('satset_version', '0.8.0-rc.2')}"
    sub = (
        f"Roblox Studio server-to-client  ·  {meta.get('runs', 3)}-run median  ·  "
        f"{meta.get('frames', 600)} frames per cell  ·  Server DataSendKbps normalized to 60 FPS"
    )
    draw_header(
        fig,
        ax,
        renderer,
        "Satset Channel Benchmark (Studio)",
        ver,
        f"git {meta.get('git_sha', 'head')}  ·  server-to-client state sync",
        sub,
        fig_w,
    )

    panel_w = 4.30
    gutter = 0.35
    y_top = 1.40
    ax.text(
        0.40,
        y_top - 0.14,
        "Server DataSendKbps p50 (Normalized to 60 FPS, Lower Is Better)",
        fontfamily=SANS,
        fontsize=10.2,
        fontweight="bold",
        color=TEXT_PRI,
        va="center",
        ha="left",
    )

    for c, wl in enumerate(WORKLOADS):
        px = 0.40 + c * (panel_w + gutter)
        row_d = res.get(wl, {})
        vals = [row_d[t]["send_kbps_p50"] for t in tools if t in row_d]
        w_max = max(vals) * 1.15 if vals else 1.0
        ax.text(px, y_top + 0.16, wl, fontfamily=SANS, fontsize=9.4, fontweight="bold", color=TEXT_PRI, va="center", ha="left")
        ax.plot([px, px + panel_w], [y_top + 0.31, y_top + 0.31], color=DIVIDER, lw=0.8)
        bx0, bw = px + 1.18, 1.72
        ys, step_p, bh_p = y_top + 0.46, 0.33, 0.205
        ordered = sorted([t for t in tools if t in row_d], key=lambda t: row_d[t]["send_kbps_p50"])
        for ti, t in enumerate(ordered):
            ry = ys + ti * step_p
            ym = ry + bh_p * 0.5
            r = row_d[t]
            is_sat = t.startswith("satset_")
            ax.text(
                bx0 - 0.08,
                ym,
                SHORT_NAME[t],
                fontfamily=SANS,
                fontsize=7.3,
                fontweight="bold" if is_sat else "normal",
                color=TEXT_PRI if is_sat else TEXT_BODY,
                va="center",
                ha="right",
            )
            w_in = max((r["send_kbps_p50"] / w_max) * bw, 0.08)
            draw_rounded_bar(ax, bx0, ry, w_in, bh_p, facecolor=COLORS[t], zorder=3)
            label = f"{r['send_kbps_p50']:.2f} Kbps"
            if r.get("recv_kbps_p50") is not None:
                label += f" ({r['recv_kbps_p50']:.1f} rx)"
            ax.text(
                bx0 + w_in + 0.06,
                ym,
                label,
                fontfamily=MONO,
                fontsize=6.6,
                color=TEAL_TEXT if is_sat else TEXT_MUTED,
                va="center",
                ha="left",
            )

    ax.plot([0.40, fig_w - 0.40], [5.00, 5.00], color=DIVIDER, lw=0.95)
    ax.text(
        0.40,
        5.26,
        "Measured Wire, GC+, Calls per Frame, and Min FPS (Entities300)",
        fontfamily=SANS,
        fontsize=10.2,
        fontweight="bold",
        color=TEXT_PRI,
        va="center",
        ha="left",
    )
    e300 = res.get("Entities300", {})
    col_ws = [4.25, 2.25, 1.38, 1.38, 1.28, 1.56, 1.50]
    cxs = []
    pos = 0.40
    for wc in col_ws:
        cxs.append(pos)
        pos += wc
    has_spread = any(e300.get(t, {}).get("send_kbps_min") is not None for t in tools)
    hdrs = [
        "Library",
        "Send Kbps p50 [min-max]" if has_spread else "Send Kbps p50",
        "Recv Kbps p50",
        "Wire B/Update",
        "Calls/Frame",
        "Server GC+ B/u",
        "Min FPS (S/C)",
    ]
    yh = 5.60
    for ci, htxt in enumerate(hdrs):
        ax.text(
            cxs[ci] + (0.04 if ci == 0 else col_ws[ci] * 0.5),
            yh,
            htxt,
            fontfamily=SANS,
            fontsize=8.0,
            fontweight="bold" if ci in (0, 1) else "normal",
            color=TEXT_MUTED,
            va="center",
            ha="left" if ci == 0 else "center",
        )
    ax.plot([0.40, fig_w - 0.40], [yh + 0.14, yh + 0.14], color=TEXT_PRI, lw=1.0)
    yr = yh + 0.34
    for idx, t in enumerate(sorted([t for t in tools if t in e300], key=lambda t: e300[t]["send_kbps_p50"])):
        if idx % 2 == 1:
            ax.add_patch(Rectangle((0.40, yr - 0.15), fig_w - 0.80, 0.30, facecolor=ZEBRA, edgecolor="none", zorder=0.4))
        r = e300[t]
        is_sat = t.startswith("satset_")
        ax.text(cxs[0] + 0.04, yr, STUDIO_LABELS[t], fontfamily=SANS, fontsize=7.6, fontweight="bold" if is_sat else "normal", color=TEAL_TEXT if is_sat else TEXT_BODY, va="center", ha="left")
        send_s = (
            f"{r['send_kbps_p50']:.2f} [{r['send_kbps_min']:.1f}-{r['send_kbps_max']:.1f}]"
            if r.get("send_kbps_min") is not None and r.get("send_kbps_max") is not None
            else f"{r['send_kbps_p50']:.2f}"
        )
        ax.text(cxs[1] + col_ws[1] * 0.5, yr, send_s, fontfamily=MONO, fontsize=7.6, fontweight="bold" if is_sat else "normal", color=TEAL_TEXT if is_sat else TEXT_BODY, va="center", ha="center")
        ax.text(cxs[2] + col_ws[2] * 0.5, yr, f"{r.get('recv_kbps_p50', 0):.2f}", fontfamily=MONO, fontsize=8.0, color=TEXT_BODY, va="center", ha="center")
        wire_s = f"{r['wire_b_update']:.2f} B" if r.get("wire_b_update") is not None else ("engine" if t == "roblox_attributes" else "lua-table")
        ax.text(cxs[3] + col_ws[3] * 0.5, yr, wire_s, fontfamily=MONO, fontsize=7.9, color=TEXT_BODY, va="center", ha="center")
        ax.text(cxs[4] + col_ws[4] * 0.5, yr, f"{r.get('calls_per_frame', 0):.2f}", fontfamily=MONO, fontsize=8.0, color=TEXT_BODY, va="center", ha="center")
        ax.text(cxs[5] + col_ws[5] * 0.5, yr, f"{r.get('server_gc_pos_b_update', 0):.1f}", fontfamily=MONO, fontsize=8.0, color=TEXT_BODY, va="center", ha="center")
        fps_s = f"{r.get('min_fps_min', r.get('min_fps', 0)):.0f} / {r.get('client_min_fps_min', r.get('client_min_fps', 0)):.0f}"
        ax.text(cxs[6] + col_ws[6] * 0.5, yr, fps_s, fontfamily=MONO, fontsize=8.0, color=TEXT_BODY, va="center", ha="center")
        yr += 0.315

    ax.plot([0.40, fig_w - 0.40], [8.80, 8.80], color=DIVIDER, lw=0.9)
    ax.text(
        0.40,
        9.06,
        "All cells validate every entity update (bad = 0). Lync budget lifted; Replecs uses 6B f16 and VirtualNet uses 6B quantized vectors.",
        fontfamily=SANS,
        fontsize=7.7,
        color=TEXT_MUTED,
        va="center",
        ha="left",
    )
    ax.text(fig_w - 0.40, 9.06, f"Satset {ver}", fontfamily=MONO, fontsize=7.8, fontweight="bold", color=TEXT_PRI, va="center", ha="right")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out_path, dpi=220, facecolor=BG)
    plt.close(fig)
    im = Image.open(out_path)
    print(f"SAVED STUDIO CHART: {out_path} | {im.width}x{im.height} | {out_path.stat().st_size:,} bytes")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["cpu", "studio"], required=True)
    ap.add_argument("--input", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    args = ap.parse_args()
    if args.mode == "cpu":
        render_cpu(args.input, args.out)
    else:
        render_studio(args.input, args.out)


if __name__ == "__main__":
    main()
