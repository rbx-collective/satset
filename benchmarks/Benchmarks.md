# [**Satset**](https://github.com/rbx-collective/satset) Networking Benchmarks

**Last updated.** December 31, 2026 (Satset `v0.8.0-rc.1`)

The Studio benchmark sends 200 events per frame for 600 frames. A complete row sends and receives 120,000 events. Both Moving and Static ran three independent clean-VM passes on AC power with `satsetDebugGc = false`. Reported bandwidth keeps Roblox's `Stats.DataSendKbps` unit as Kbps.

![Satset Studio Benchmarks](../docs/assets/benchmarks-studio.png)

The two Studio suites answer different questions.

- **Static.** Reuses the same payload for every event and frame. It measures repeated-data compression and stable batch reuse near Roblox's framing floor.
- **Moving.** Changes payload values by frame and event slot. Vectors move, entity fields change, booleans flip, and strings rotate through changing suffixes. It is the better reference for active game state.

**Headline result.** With public limits lifted, vector precision matched where supported, and opt-in delta modes enabled across rivals, **Moving bandwidth is a dead heat between BlinkBlox `v1.11.0` (`1.00x`) and Satset (`1.01x`)**. Across three-run medians, Satset wins `Vectors` (889.58 vs 891.38), `Booleans` (14.64 vs 14.94), and `Strings` (121.39 vs 121.98), while BlinkBlox wins `Mixed` (41.81 vs 42.26), `Entities` (68.96 vs 69.10), and `SingleValue` (2.81 vs 2.93). On **Static**, Satset ranks first overall on the published Run 3 (`1.03x` vs `1.06x` for BlinkBlox and `1.50x` for Warp; Warp spans `1.18x` to `1.50x`, median `1.45x`, across the three runs). In the **6-library headless CPU harness** (Apple M3, Luau `0.751 --codegen -O2`), Satset runs at **7.09 ms** total p50 against **15.71 ms** for BlinkBlox (**2.22x faster**), and posts lower Studio GC than BlinkBlox on 4 to 5 of 6 workloads in every run (Moving `5/6`, `4/6`, `4/6`; Static `5/6`, `5/6`, `5/6`).

All 13 networking libraries now report measured buffer sizes (`byteSource = "measured-buffer"`). Only the raw Roblox baseline uses a schema estimate (`~`).

## Reading The Tables

- **Published run.** `moving-benchmark.json` holds Moving Run 1 (Satset geomean `1.0099x`, median of 3 runs). `static-benchmark.json` holds Static Run 3 (Satset geomean `1.0291x`, median of 3 runs).
- **Kbps p50 [min-max].** Normalized to a 60 FPS baseline by the runner. Brackets show the minimum and maximum p50 across all three runs.
- **GC B/packet.** Positive GC movement across the API call and the following frame cycle, divided by sent events. Includes deferred batching work.
- **Wire B/packet.** Pre-compression bytes submitted by the client transport hook, divided by sent events. A `~` prefix marks a schema estimate (Roblox baseline only). Warp's `Wire B/packet` includes its 2-byte Xor header (`encodedBytes`), while Warp's `Bytes/call` uses `rawBytes` (2 bytes lower per send). `NetRayCompile` records post-`Repeat` (pre-Roblox-Zstd) bytes, and `Relay` `SingleValue` records 1 byte for its scalar `u8` send.
- **Calls/frame and Bytes/call.** Client transport send calls per frame and average pre-compression bytes per send call.
- **Duration.** Time used to submit the fixed 600-frame workload.
- **Drain.** Time after submission until outgoing bandwidth returns near baseline.
- **Min FPS.** Worst recorded one-second frame bucket in `PostSimulation`.
- **Sent / received.** Server-verified event counts. Every non-skipped run passed first and last payload validation (`ValidationBad = 0`), backed by a separate 5-frame all-payload validation pass (`bad = 0` on all complete libraries; Relay validates `idx == 1` only on its two partial cases).

## Static Summary

| Payload | Lowest complete (published run) | **Satset** Kbps p50 [min-max] | **Satset** GC B/packet | **Satset** wire B/packet | Min FPS |
| :--- | :--- | ---: | ---: | ---: | ---: |
| Vectors | BlinkBlox (2.78) | 2.81 [2.80-2.91] | 20.12 | 602.025 | 60 |
| Booleans | Satset (2.63) | 2.63 [2.61-2.63] | 16.22 | 127.025 | 60 |
| Mixed | Warp (2.42, 592 sends) | 2.74 [2.36-2.74] | 16.06 | 29.025 | 60 |
| Entities | Satset (2.67) | 2.67 [2.67-2.77] | 16.04 | 602.025 | 60 |
| SingleValue | Ion (2.46) | 2.55 [2.40-2.62] | 15.14 | 1.025 | 60 |
| Strings | BlinkBlox (3.43) | 3.43 [3.43-3.52] | 33.89 | 2,266.025 | 60 |

## Moving Summary

| Payload | Lowest complete (published run) | **Satset** Kbps p50 [min-max] | **Satset** GC B/packet | **Satset** wire B/packet | Min FPS |
| :--- | :--- | ---: | ---: | ---: | ---: |
| Vectors | Satset (889.58) | 889.58 [888.74-889.97] | 19.04 | 602.025 | 60 |
| Booleans | Satset (14.64) | 14.64 [14.64-14.78] | 17.39 | 127.025 | 60 |
| Mixed | BlinkBlox (41.81) | 42.29 [42.07-42.29] | 15.19 | 29.025 | 60 |
| Entities | Satset (69.10) | 69.10 [68.59-69.29] | 17.89 | 602.025 | 60 |
| SingleValue | BlinkBlox (2.79) | 2.93 [2.91-2.98] | 14.72 | 1.025 | 60 |
| Strings | Satset (121.50) | 121.50 [121.27-121.50] | 33.08 | 2,318.025 | 60 |

## Static Results

### Vectors

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: 100 `Vector3` positions per event (`f16`, quantized `i16`, or `f32` per library capability).

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| [BlinkBlox][blinkblox] | 2.78 [2.78-3.06] | 22.66 | 600.020 | 1.00 | 120,004 | 10.02 | 3.35 | 60 | 120K / 120K |
| **Satset** | 2.81 [2.80-2.91] | 20.12 | 602.025 | 1.00 | 120,405 | 10.02 | 3.30 | 60 | 120K / 120K |
| [Warp][warp] | 4.12 [2.72-6.09] | 1,901.45 | 602.019 | 0.94 | 127,409 | 10.03 | 4.03 | 59 | 120K / 120K |
| [Blink][blink] | 38.82 [38.82-39.04] | 2,594.80 | 601.000 | 1.00 | 120,200 | 10.01 | 5.22 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 38.87 [38.83-38.87] | 27.01 | 4.020 | 1.00 | 804.0 | 10.01 | 5.23 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 38.99 [38.99-39.21] | 73.05 | 603.010 | 1.00 | 120,602 | 10.02 | 5.32 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 39.20 [39.20-39.53] | 18.24 | 600.000 | 1.00 | 120,000 | 10.02 | 5.23 | 60 | 120K / 120K |
| [Lync][lync] | 39.76 [39.57-39.90] | 1,174.54 | 600.200 | 1.00 | 120,040 | 10.02 | 5.30 | 60 | 120K / 120K |
| [Zap][zap] | 72.62 [72.59-72.73] | 3,567.07 | 1,201.000 | 1.00 | 240,200 | 10.02 | 5.73 | 60 | 120K / 120K |
| [Jolt][jolt] | 72.89 [72.89-72.98] | 1,183.69 | 1,205.000 | 1.00 | 241,000 | 10.07 | 5.78 | 57 | 120K / 120K |
| [Ion][ion] | 77.04 [76.90-77.10] | 600.70 | 602.000 | 2.00 | 60,200 | 10.02 | 5.85 | 60 | 120K / 120K |
| [Courier][courier] | 261.25 [261.25-261.70] | 16.03 | 537.875 | 1.00 | 107,575 | 10.00 | 6.77 | 60 | 120K / 120K |
| Roblox | 123,368.07 [103,704.29-123,368.07] | 15.12 | ~1,202.000 | - | - | 10.02 | 5.95 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.

### Booleans

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: 1,000 boolean flags per event.

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 2.63 [2.61-2.63] | 16.22 | 127.025 | 1.00 | 25,405 | 10.00 | 3.25 | 60 | 120K / 120K |
| [Warp][warp] | 2.65 [2.60-2.68] | 510.72 | 128.020 | 1.00 | 25,602 | 10.02 | 3.25 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 2.83 [2.70-2.83] | 16.70 | 125.020 | 1.00 | 25,004 | 10.01 | 3.30 | 60 | 120K / 120K |
| [Courier][courier] | 10.27 [10.18-10.27] | 15.34 | 126.000 | 1.00 | 25,200 | 10.00 | 4.18 | 60 | 120K / 120K |
| [Zap][zap] | 10.32 [10.32-10.45] | 454.93 | 126.000 | 1.00 | 25,200 | 10.01 | 4.03 | 60 | 120K / 120K |
| [Ion][ion] | 10.35 [10.27-10.36] | 133.19 | 128.000 | 1.00 | 25,600 | 10.01 | 4.18 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 10.38 [10.38-10.41] | 18.95 | 1.645 | 1.00 | 329.0 | 10.02 | 4.15 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 10.40 [10.40-10.61] | 79.35 | 128.010 | 1.00 | 25,602 | 10.02 | 4.29 | 60 | 120K / 120K |
| [Jolt][jolt] | 10.60 [10.43-10.66] | 134.13 | 131.000 | 1.00 | 26,200 | 10.47 | 4.14 | 57 | 120K / 120K |
| [Lync][lync] | 11.32 [11.32-11.44] | 262.43 | 125.040 | 1.00 | 25,008 | 10.02 | 4.21 | 60 | 120K / 120K |
| [Blink][blink] | 2,311.51 [2,306.11-2,312.62] | 3,917.75 | 1,001.000 | 1.00 | 200,200 | 10.02 | 8.97 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 2,329.87 [2,326.97-2,329.87] | 21.14 | 1,000.000 | 1.00 | 200,000 | 10.02 | 9.40 | 60 | 120K / 120K |
| Roblox | 87,838.14 [87,838.14-89,563.27] | 15.12 | ~1,002.000 | - | - | 11.20 | 6.48 | 57 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 1,000. No schema option raises the cap.

### Mixed

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: One player-state table per event with two ids, health, two `Vector3`s, a name string, a boolean, and small integers.

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| [Warp][warp] | 2.42 [2.28-2.55] | 228.30 | 30.020 | 0.99 | 6,083 | 11.20 | 3.28 | 57 | 120K / 120K |
| [BlinkBlox][blinkblox] | 2.61 [2.61-2.80] | 15.56 | 29.020 | 1.00 | 5,804 | 10.02 | 3.33 | 60 | 120K / 120K |
| **Satset** | 2.74 [2.36-2.74] | 16.06 | 29.025 | 1.00 | 5,805 | 10.00 | 3.28 | 60 | 120K / 120K |
| [Ion][ion] | 4.16 [4.16-4.32] | 45.32 | 30.000 | 1.00 | 6,000 | 10.02 | 3.53 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 4.22 [4.22-4.47] | 74.27 | 30.010 | 1.00 | 6,002 | 10.02 | 3.53 | 60 | 120K / 120K |
| [Blink][blink] | 4.36 [4.36-4.46] | 148.37 | 30.000 | 1.00 | 6,000 | 10.02 | 3.60 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 4.50 [4.27-4.50] | 18.03 | 1.165 | 1.00 | 233.0 | 10.55 | 3.55 | 55 | 120K / 120K |
| [VirtualNet][virtualnet] | 4.83 [4.52-4.83] | 15.25 | 29.000 | 1.00 | 5,800 | 11.17 | 3.67 | 58 | 120K / 120K |
| [Zap][zap] | 4.95 [4.95-5.03] | 211.41 | 42.000 | 1.00 | 8,400 | 10.02 | 3.72 | 60 | 120K / 120K |
| [Lync][lync] | 5.19 [5.12-5.19] | 73.22 | 28.035 | 1.00 | 5,607 | 10.02 | 3.68 | 60 | 120K / 120K |
| [Jolt][jolt] | 9.50 [9.42-9.63] | 121.90 | 114.000 | 1.00 | 22,800 | 10.02 | 4.12 | 60 | 120K / 120K |
| [Courier][courier] | 11.12 [10.87-11.12] | 15.18 | 26.875 | 1.00 | 5,375 | 10.00 | 4.25 | 60 | 120K / 120K |
| Roblox | 3,062.61 [3,002.64-3,181.05] | 15.17 | ~42.000 | - | - | 10.02 | 5.88 | 60 | 120K / 120K |
| [Relay][relay] | 792.59 [790.78-798.07] | 1,096.64 | 33.000 | 200.00 | 33.0 | 10.02 | 5.95 | 60 | 120K / 24,543 |

> [!NOTE]
> Relay runs at its API ceiling of 4,096 burst and 2,048 refill a second per player. It delivered 24,543 of 120,000 events and stays partial.

### Entities

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: 100 entity state structs per event (`id`, `x`, `y`, `z`, `orientation`, `animation` as `u8`).

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 2.67 [2.67-2.77] | 16.04 | 602.025 | 1.00 | 120,405 | 10.00 | 3.37 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 2.96 [2.86-2.96] | 22.66 | 600.020 | 1.00 | 120,004 | 10.01 | 3.30 | 60 | 120K / 120K |
| [Warp][warp] | 5.97 [2.73-5.97] | 1,841.07 | 602.018 | 0.88 | 136,304 | 10.02 | 4.73 | 60 | 120K / 120K |
| [Courier][courier] | 38.88 [38.79-38.89] | 16.13 | 601.000 | 1.00 | 120,200 | 10.00 | 5.28 | 60 | 120K / 120K |
| [Blink][blink] | 38.99 [38.99-39.13] | 2,602.92 | 601.000 | 1.00 | 120,200 | 10.02 | 5.23 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 39.03 [38.89-39.03] | 23.75 | 4.020 | 1.00 | 804.0 | 10.01 | 5.35 | 60 | 120K / 120K |
| [Zap][zap] | 39.04 [38.94-39.04] | 1,851.58 | 601.000 | 1.00 | 120,200 | 10.02 | 5.29 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 39.04 [38.89-39.21] | 73.55 | 603.010 | 1.00 | 120,602 | 10.01 | 5.43 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 39.36 [39.26-39.41] | 17.89 | 600.000 | 1.00 | 120,000 | 10.02 | 5.18 | 60 | 120K / 120K |
| [Lync][lync] | 39.91 [39.65-39.91] | 1,185.21 | 600.200 | 1.00 | 120,040 | 10.02 | 5.28 | 60 | 120K / 120K |
| [Jolt][jolt] | 41.12 [41.12-41.54] | 1,410.59 | 643.000 | 1.00 | 128,600 | 10.01 | 5.45 | 60 | 120K / 120K |
| [Ion][ion] | 76.99 [76.99-77.20] | 596.92 | 602.000 | 2.00 | 60,200 | 10.02 | 5.87 | 60 | 120K / 120K |
| Roblox | 367,712.63 [363,569.28-367,712.63] | 14.76 | ~602.000 | - | - | 12.71 | 7.74 | 46 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.

### SingleValue

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: One `u8` value per event.

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| [Ion][ion] | 2.46 [2.46-2.59] | 17.20 | 2.000 | 1.00 | 400.0 | 10.02 | 3.18 | 60 | 120K / 120K |
| [Warp][warp] | 2.51 [2.18-2.53] | 153.00 | 2.019 | 0.95 | 424.5 | 10.22 | 3.17 | 57 | 120K / 120K |
| [Zap][zap] | 2.52 [2.52-2.61] | 22.14 | 2.000 | 1.00 | 400.0 | 10.02 | 3.25 | 60 | 120K / 120K |
| **Satset** | 2.55 [2.40-2.62] | 15.14 | 1.025 | 1.00 | 205.0 | 10.00 | 3.20 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 2.58 [2.58-2.80] | 17.83 | 1.025 | 1.00 | 205.0 | 10.02 | 3.32 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 2.66 [2.60-2.69] | 67.03 | 2.010 | 1.00 | 402.0 | 10.02 | 3.26 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 2.66 [2.49-2.66] | 15.15 | 1.020 | 1.00 | 204.0 | 10.02 | 3.27 | 60 | 120K / 120K |
| [Blink][blink] | 2.75 [2.52-2.75] | 24.06 | 2.000 | 1.00 | 400.0 | 10.02 | 3.25 | 60 | 120K / 120K |
| [Jolt][jolt] | 2.76 [2.61-2.80] | 20.16 | 5.000 | 1.00 | 1,000 | 10.02 | 3.30 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 3.06 [2.85-3.06] | 15.13 | 1.000 | 1.00 | 200.0 | 10.02 | 3.27 | 60 | 120K / 120K |
| [Courier][courier] | 3.10 [2.95-3.11] | 15.11 | 1.375 | 1.00 | 275.0 | 10.00 | 3.42 | 60 | 120K / 120K |
| [Lync][lync] | 3.67 [3.45-3.67] | 24.12 | 1.035 | 1.00 | 207.0 | 10.02 | 3.50 | 60 | 120K / 120K |
| Roblox | 226.85 [226.69-227.46] | 15.14 | ~1.000 | - | - | 11.18 | 5.97 | 57 | 120K / 120K |
| [Relay][relay] | 352.50 [352.46-353.88] | 80.49 | 1.000 | 200.00 | 1.0 | 10.02 | 5.83 | 60 | 120K / 24,543 |

> [!NOTE]
> Relay runs at its API ceiling of 4,096 burst and 2,048 refill a second per player. It delivered 24,543 of 120,000 events and stays partial.

### Strings

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: 100 redrawn strings of 8 to 32 characters per event.

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| [BlinkBlox][blinkblox] | 3.43 [3.28-3.48] | 37.92 | 2,164.020 | 1.00 | 432,804 | 10.01 | 3.52 | 60 | 120K / 120K |
| **Satset** | 3.43 [3.43-3.52] | 33.89 | 2,266.025 | 1.00 | 453,205 | 10.00 | 3.45 | 60 | 120K / 120K |
| [Warp][warp] | 11.57 [3.84-13.15] | 5,830.73 | 2,166.018 | 0.88 | 494,146 | 10.02 | 4.73 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 94.72 [94.72-94.95] | 48.59 | 11.840 | 1.00 | 2,368 | 10.01 | 5.90 | 60 | 120K / 120K |
| [Lync][lync] | 95.80 [95.80-96.38] | 4,073.79 | 2,165.000 | 1.00 | 433,000 | 10.02 | 5.73 | 60 | 120K / 120K |
| [Zap][zap] | 96.02 [96.02-96.11] | 6,635.89 | 2,165.000 | 1.00 | 433,000 | 10.01 | 6.02 | 60 | 120K / 120K |
| [Blink][blink] | 96.37 [96.03-96.37] | 8,169.51 | 2,165.000 | 1.00 | 433,000 | 10.02 | 5.93 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 96.37 [96.13-96.37] | 27.41 | 2,164.000 | 1.00 | 432,800 | 10.02 | 5.78 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 96.73 [96.65-96.95] | 5,747.27 | 2,167.010 | 1.00 | 433,402 | 10.02 | 5.85 | 60 | 120K / 120K |
| [Jolt][jolt] | 96.96 [96.82-97.05] | 6,628.33 | 2,169.000 | 1.00 | 433,800 | 10.02 | 5.80 | 60 | 120K / 120K |
| [Courier][courier] | 137.24 [136.79-137.24] | 18.72 | 2,139.375 | 1.00 | 427,875 | 10.00 | 6.30 | 60 | 120K / 120K |
| [Ion][ion] | 764.44 [764.44-771.29] | 2,152.21 | 2,166.000 | 7.00 | 61,886 | 10.01 | 6.03 | 60 | 120K / 120K |
| Roblox | 170,146.77 [159,056.71-175,262.56] | 15.13 | ~2,266.000 | - | - | 10.02 | 6.65 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.

## Moving Results

### Vectors

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: 100 `Vector3` positions per event (`f16`, quantized `i16`, or `f32` per library capability).

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 889.58 [888.74-889.97] | 19.04 | 602.025 | 1.00 | 120,405 | 10.00 | 8.09 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 892.59 [889.84-892.59] | 21.87 | 600.020 | 1.00 | 120,004 | 10.01 | 8.05 | 60 | 120K / 120K |
| [Warp][warp] | 2,652.52 [2,651.97-2,716.35] | 1,849.10 | 602.020 | 0.99 | 122,029 | 10.02 | 8.85 | 60 | 120K / 120K |
| [Blink][blink] | 3,664.67 [3,663.85-3,697.30] | 2,545.72 | 601.000 | 1.00 | 120,200 | 10.02 | 9.23 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 3,695.23 [3,684.96-3,698.36] | 599.16 | 601.020 | 1.00 | 120,204 | 10.02 | 9.42 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 3,748.96 [3,697.06-3,748.96] | 76.03 | 603.010 | 1.00 | 120,602 | 10.02 | 9.10 | 60 | 120K / 120K |
| [Lync][lync] | 4,299.73 [4,235.01-4,299.73] | 1,115.77 | 600.200 | 1.00 | 120,040 | 10.01 | 9.52 | 60 | 120K / 120K |
| [Ion][ion] | 4,910.98 [4,889.60-4,920.30] | 596.61 | 602.000 | 2.00 | 60,200 | 10.02 | 8.98 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 6,063.03 [6,041.54-6,063.03] | 17.50 | 600.000 | 1.00 | 120,000 | 10.00 | 9.63 | 60 | 120K / 120K |
| [Courier][courier] | 6,453.45 [6,453.45-6,456.35] | 15.26 | 537.875 | 1.00 | 107,575 | 10.02 | 9.77 | 60 | 120K / 120K |
| [Jolt][jolt] | 7,780.70 [7,780.70-7,805.60] | 1,165.58 | 1,205.000 | 1.00 | 241,000 | 10.02 | 10.22 | 60 | 120K / 120K |
| [Zap][zap] | 7,798.13 [7,783.27-7,802.76] | 3,505.15 | 1,201.000 | 1.00 | 240,200 | 10.02 | 9.90 | 60 | 120K / 120K |
| Roblox | 140,917.82 [140,917.82-145,690.84] | 14.35 | ~1,202.000 | - | - | 10.01 | 6.17 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.

### Booleans

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: 1,000 boolean flags per event.

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 14.64 [14.64-14.78] | 17.39 | 127.025 | 1.00 | 25,405 | 10.00 | 4.53 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 14.78 [14.78-15.03] | 17.75 | 125.020 | 1.00 | 25,004 | 10.01 | 4.60 | 60 | 120K / 120K |
| [Warp][warp] | 37.74 [18.54-37.74] | 537.97 | 128.016 | 0.81 | 31,672 | 10.01 | 5.40 | 60 | 120K / 120K |
| [Courier][courier] | 207.21 [207.21-207.57] | 15.76 | 126.000 | 1.00 | 25,200 | 10.01 | 6.65 | 60 | 120K / 120K |
| [Zap][zap] | 207.45 [206.72-207.52] | 375.21 | 126.000 | 1.00 | 25,200 | 10.01 | 6.47 | 60 | 120K / 120K |
| [Jolt][jolt] | 207.72 [206.57-207.72] | 147.52 | 131.000 | 1.00 | 26,200 | 10.02 | 6.53 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 207.97 [207.97-208.07] | 144.45 | 126.020 | 1.00 | 25,204 | 10.01 | 7.07 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 208.29 [207.75-208.98] | 80.36 | 128.010 | 1.00 | 25,602 | 10.01 | 6.73 | 60 | 120K / 120K |
| [Ion][ion] | 208.31 [207.99-208.39] | 115.29 | 128.000 | 1.00 | 25,600 | 10.02 | 6.75 | 60 | 120K / 120K |
| [Lync][lync] | 209.86 [208.99-209.86] | 273.13 | 125.040 | 1.00 | 25,008 | 10.02 | 6.60 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 685.35 [685.35-689.42] | 22.14 | 1,000.000 | 1.00 | 200,000 | 10.00 | 7.63 | 60 | 120K / 120K |
| [Blink][blink] | 1,873.67 [1,868.16-1,875.75] | 4,191.40 | 1,001.000 | 1.00 | 200,200 | 10.02 | 8.70 | 60 | 120K / 120K |
| Roblox | 87,423.86 [87,423.86-88,445.75] | 16.19 | ~1,002.000 | - | - | 10.01 | 6.65 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 1,000. No schema option raises the cap.
> Blink uses fixed `boolean[1000]` without bitpacking (1 byte per bool, no 2-byte length anchor), so its moving row lands at 1,873.67 Kbps 3-run median.

### Mixed

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: One player-state table per event with two ids, health, two `Vector3`s, a name string, a boolean, and small integers.

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| [BlinkBlox][blinkblox] | 41.81 [41.80-41.88] | 14.99 | 29.020 | 1.00 | 5,804 | 10.02 | 5.45 | 60 | 120K / 120K |
| **Satset** | 42.29 [42.07-42.29] | 15.19 | 29.025 | 1.00 | 5,805 | 10.00 | 5.55 | 60 | 120K / 120K |
| [Warp][warp] | 90.76 [86.12-90.76] | 235.61 | 30.017 | 0.84 | 7,173 | 10.01 | 5.85 | 60 | 120K / 120K |
| [Lync][lync] | 108.58 [108.12-108.58] | 73.81 | 28.035 | 1.00 | 5,607 | 10.02 | 6.13 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 125.82 [125.48-126.15] | 75.53 | 30.010 | 1.00 | 6,002 | 10.02 | 6.25 | 60 | 120K / 120K |
| [Blink][blink] | 126.67 [126.67-127.53] | 163.10 | 30.000 | 1.00 | 6,000 | 10.02 | 6.35 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 126.82 [126.82-127.20] | 44.88 | 30.020 | 1.00 | 6,004 | 10.02 | 6.18 | 60 | 120K / 120K |
| [Ion][ion] | 128.87 [128.77-128.87] | 43.36 | 30.000 | 1.00 | 6,000 | 10.02 | 6.38 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 134.55 [134.55-134.89] | 14.55 | 29.000 | 1.00 | 5,800 | 10.00 | 6.28 | 60 | 120K / 120K |
| [Courier][courier] | 187.17 [187.17-188.36] | 14.69 | 26.875 | 1.00 | 5,375 | 10.02 | 6.60 | 60 | 120K / 120K |
| [Zap][zap] | 217.01 [216.69-217.53] | 211.43 | 42.000 | 1.00 | 8,400 | 10.02 | 6.82 | 60 | 120K / 120K |
| [Jolt][jolt] | 229.78 [229.09-229.78] | 123.86 | 114.000 | 1.00 | 22,800 | 10.02 | 6.72 | 60 | 120K / 120K |
| Roblox | 3,301.94 [2,991.31-3,301.94] | 14.43 | ~42.000 | - | - | 10.01 | 5.87 | 60 | 120K / 120K |
| [Relay][relay] | 790.63 [784.96-790.63] | 1,103.27 | 33.000 | 200.00 | 33.0 | 10.01 | 5.93 | 60 | 120K / 24,542 |

> [!NOTE]
> Relay runs at its API ceiling of 4,096 burst and 2,048 refill a second per player. It delivered 24,542 of 120,000 events and stays partial.

### Entities

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: 100 entity state structs per event (`id`, `x`, `y`, `z`, `orientation`, `animation` as `u8`).

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 69.10 [68.59-69.29] | 17.89 | 602.025 | 1.00 | 120,405 | 10.00 | 5.77 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 69.33 [68.60-69.33] | 24.28 | 600.020 | 1.00 | 120,004 | 10.01 | 5.72 | 60 | 120K / 120K |
| [Warp][warp] | 3,804.99 [1,644.00-3,804.99] | 1,948.40 | 602.014 | 0.68 | 178,372 | 10.02 | 9.44 | 60 | 120K / 120K |
| [Courier][courier] | 7,163.92 [7,163.92-7,187.27] | 17.82 | 601.000 | 1.00 | 120,200 | 10.01 | 9.68 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 7,185.42 [7,178.90-7,217.21] | 20.26 | 600.000 | 1.00 | 120,000 | 10.00 | 9.88 | 60 | 120K / 120K |
| [Lync][lync] | 7,204.21 [7,175.41-7,204.21] | 1,225.44 | 600.200 | 1.00 | 120,040 | 10.18 | 9.92 | 58 | 120K / 120K |
| [Zap][zap] | 7,207.01 [7,201.53-7,221.67] | 1,922.58 | 601.000 | 1.00 | 120,200 | 10.01 | 9.70 | 60 | 120K / 120K |
| [Blink][blink] | 7,213.76 [7,185.64-7,234.94] | 2,734.34 | 601.000 | 1.00 | 120,200 | 10.02 | 9.85 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 7,224.98 [7,189.41-7,224.98] | 622.69 | 601.020 | 1.00 | 120,204 | 10.01 | 10.20 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 7,241.70 [7,204.57-7,254.15] | 80.75 | 603.010 | 1.00 | 120,602 | 10.01 | 9.55 | 60 | 120K / 120K |
| [Jolt][jolt] | 7,251.82 [7,251.81-7,261.54] | 1,492.10 | 643.000 | 1.00 | 128,600 | 10.02 | 9.78 | 60 | 120K / 120K |
| [Ion][ion] | 7,401.92 [7,401.92-7,445.94] | 622.00 | 602.000 | 2.00 | 60,200 | 10.01 | 9.03 | 60 | 120K / 120K |
| Roblox | 385,746.86 [385,746.86-403,150.80] | 17.02 | ~602.000 | - | - | 14.38 | 7.72 | 41 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.

### SingleValue

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: One `u8` value per event.

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| [BlinkBlox][blinkblox] | 2.79 [2.79-2.82] | 15.15 | 1.020 | 1.00 | 204.0 | 10.01 | 3.25 | 60 | 120K / 120K |
| **Satset** | 2.93 [2.91-2.98] | 14.72 | 1.025 | 1.00 | 205.0 | 10.00 | 3.30 | 60 | 120K / 120K |
| [Warp][warp] | 6.19 [6.19-7.77] | 152.03 | 2.012 | 0.62 | 643.7 | 10.02 | 4.15 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 13.84 [13.84-13.90] | 11.02 | 1.000 | 1.00 | 200.0 | 10.00 | 4.55 | 60 | 120K / 120K |
| [Lync][lync] | 14.04 [13.71-14.04] | 24.13 | 1.035 | 1.00 | 207.0 | 10.01 | 4.62 | 60 | 120K / 120K |
| [Courier][courier] | 17.65 [17.65-17.88] | 15.12 | 1.375 | 1.00 | 275.0 | 10.02 | 4.72 | 60 | 120K / 120K |
| [Ion][ion] | 20.38 [20.32-20.48] | 17.21 | 2.000 | 1.00 | 400.0 | 10.02 | 4.82 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 20.42 [20.42-20.80] | 79.16 | 2.010 | 1.00 | 402.0 | 10.02 | 4.83 | 60 | 120K / 120K |
| [Zap][zap] | 20.47 [20.47-20.69] | 22.13 | 2.000 | 1.00 | 400.0 | 10.02 | 4.72 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 20.71 [20.71-20.88] | 13.42 | 2.020 | 1.00 | 404.0 | 10.02 | 4.70 | 60 | 120K / 120K |
| [Blink][blink] | 20.74 [20.49-20.74] | 24.06 | 2.000 | 1.00 | 400.0 | 10.02 | 4.75 | 60 | 120K / 120K |
| [Jolt][jolt] | 37.00 [36.85-37.20] | 20.21 | 5.000 | 1.00 | 1,000 | 10.02 | 5.33 | 60 | 120K / 120K |
| Roblox | 227.93 [227.26-227.94] | 15.12 | ~1.000 | - | - | 10.02 | 6.03 | 60 | 120K / 120K |
| [Relay][relay] | 353.04 [350.44-355.07] | 78.88 | 1.000 | 200.00 | 1.0 | 10.02 | 5.85 | 60 | 120K / 24,543 |

> [!NOTE]
> Relay runs at its API ceiling of 4,096 burst and 2,048 refill a second per player. It delivered 24,543 of 120,000 events and stays partial.

### Strings

Rows rank by published-run Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Higher is better for Min FPS.
Payload: 100 redrawn strings of 8 to 32 characters per event.

| Library | Kbps p50 [min-max] | GC B/packet | Wire B/packet | Calls/frame | Bytes/call | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 121.50 [121.27-121.50] | 33.08 | 2,318.025 | 1.00 | 463,605 | 10.00 | 6.12 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 121.82 [121.82-122.24] | 40.85 | 2,216.020 | 1.00 | 443,204 | 10.01 | 6.07 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 1,353.75 [1,353.15-1,355.40] | 26.53 | 2,216.000 | 1.00 | 443,200 | 10.00 | 8.18 | 60 | 120K / 120K |
| [Jolt][jolt] | 1,364.52 [1,364.52-1,365.86] | 6,374.58 | 2,221.000 | 1.00 | 444,200 | 10.01 | 8.17 | 60 | 120K / 120K |
| [Lync][lync] | 1,364.76 [1,364.76-1,370.04] | 4,084.84 | 2,217.000 | 1.00 | 443,400 | 10.02 | 8.32 | 60 | 120K / 120K |
| [Zap][zap] | 1,370.07 [1,367.95-1,370.07] | 6,442.04 | 2,217.000 | 1.00 | 443,400 | 10.02 | 8.42 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 1,370.20 [1,370.20-1,374.83] | 6,525.90 | 2,219.010 | 1.00 | 443,802 | 10.01 | 8.28 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 1,373.58 [1,367.55-1,373.58] | 2,101.65 | 2,217.020 | 1.00 | 443,404 | 10.01 | 8.30 | 60 | 120K / 120K |
| [Blink][blink] | 1,379.98 [1,375.09-1,379.98] | 7,987.29 | 2,217.000 | 1.00 | 443,400 | 10.01 | 8.18 | 60 | 120K / 120K |
| [Courier][courier] | 1,408.58 [1,408.58-1,410.97] | 17.56 | 2,191.375 | 1.00 | 438,275 | 10.01 | 8.33 | 60 | 120K / 120K |
| [Warp][warp] | 2,214.68 [2,214.68-2,314.47] | 5,631.65 | 2,218.018 | 0.91 | 486,583 | 10.02 | 8.72 | 60 | 120K / 120K |
| [Ion][ion] | 2,768.31 [2,736.27-2,768.31] | 2,021.45 | 2,218.000 | 7.00 | 63,371 | 10.01 | 7.28 | 60 | 120K / 120K |
| Roblox | 246,979.31 [246,979.31-251,391.18] | 14.22 | ~2,266.000 | - | - | 10.01 | 6.62 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.
> Satset encodes moving Strings with transposed byte subtraction, bringing bandwidth on the published Run 1 to 121.50 Kbps (121.27 to 121.50 across 3 runs) against 121.82 Kbps for BlinkBlox (`ReliableDelta = "Auto"`, 121.82 to 122.24 across 3 runs).

## Method

- **Environment.** Local Roblox Studio with one local player on AC power (`caffeinate -diu` active during captures).
- **Workload.** 600 frames, 200 events per frame, 120,000 events per completed row.
- **Payload definitions.** `benchmarks/src/shared/benches`.
- **Variant logic.** `benchmarks/src/shared/PayloadVariants.luau`.
- **Adapter implementations.** `benchmarks/src/shared/modes`.
- **Runtime selection.** `benchmarks/src/shared/BenchmarkConfig.luau`.
- **Validation.** Timed runs validate payload #1 and payload #120,000 with per-axis `<= 1.0` tolerance for quantized/f16 vectors and fail loudly on any mismatch or undeclared shortfall. A separate 5-frame `validateAllPayloads = true` pass checks every decoded event on all 13 complete libraries (`idx == 1` only on Relay's two partial cases).
- **Profiler isolation.** Satset's internal per-event `gcinfo()` debug profiler stays off during timed runs (`satsetDebugGc = false`), matching every rival adapter.

### Library Capabilities, Precision, And Lifted Limits

| Library | Version pin | Vector type | Opt-in compression | Lifted limits / vendor patches | Wire counter |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Satset** | `v0.8.0-rc.1` | `Vector3F16` (6 B) | Reliable byte-sub delta + transpose (on by default) | `reliableThreshold = 0`, `maxPacketsPerFrame = 0`, `satsetDebugGc = false` | `measured-buffer` |
| [BlinkBlox][blinkblox] | `v1.11.0` | `vector<f16>` (6 B) | `ReliableDelta = "Auto"`, `BatchUnreliable = true` | Schema options: `MaxPacketSize = 2097152`, `MaxEventsPerPacket = 2048`, `InboundBytesPerSecond = 1073741824`, `InboundBurst = 1073741824` (no vendor patch) | `measured-buffer` |
| [Warp][warp] | `1.1.0-pre8` | `vector3` (`f16`, 6 B) | Stream Xor (built in) | Default transport with frame grouping (466 to 600 sends Static; 374 to 600 Moving) | `measured-buffer` |
| [QuickNet][quicknet] | `v0.4.0-beta` | `Vector3F16` (6 B) | None | Public API `SetRateLimit(1_000_000, 1)`, `Config.DebugMode = false` | `measured-buffer` |
| [NetRayCompile][netray-compile] | `v0.2.1` | `vector<f16>` (6 B) | `Compression: Repeat` | Schema options: `MaxBatchBytes = 0`, `MaxBatchMessages = 0`, `MaxDecodeWork = 0`, `DecodeStruct = Table` | `measured-buffer` |
| [Lync][lync] | `v4.0.3` | `Lync.vec3(Lync.quant(-2048, 2048, 0.25))` (6 B) | None | Fixed arrays, no vendor patch | `measured-buffer` |
| [Ion][ion] | `v0.2` (`b4c7cbd`) | `Ion.vec3f16` (6 B) | None | Unmodified upstream `OpenLuau/Ion @ b4c7cbd`; `Ion.str(255)` | `measured-buffer` |
| [Courier][courier] | `v0.3.2` | `vector(-2048..2048, 0.25)` (43-bit) | `@aligned` byte-whole arrays | `Courier.Config.MaxFrameBytes = 1048576` before binding | `measured-buffer` |
| [Zap][zap] | `v0.6.29` | `Vector3` (`f32`, 12 B; no `f16` type) | None | Fixed arrays, `call: SingleSync` | `measured-buffer` |
| [Blink][blink] | `v0.18.9` | `vector<f16>` (6 B) | None | Fixed arrays, `Call: SingleSync` | `measured-buffer` |
| [Jolt][jolt] | `v4.4.1` | `f32` (12 B, schemaless) | None | Vendor patch in `jolt/lib/Utils/Constants.luau`: `MAX_RAW_BUFFER_SIZE = 268435456` (receipt guard only; encoding untouched) | `measured-buffer` |
| [VirtualNet][virtualnet] | `v0.1.2` (`4e7d72b`; internal `VERSION = "0.1.0"`) | `t.qvec3_i16(16)` (6 B) | `transpose = true` on 5 multi-byte workloads | Vendor patch in `virtualnet/lib/Wire/Codec.luau`: `MAX_PACKET_SIZE = 268435456` (receipt guard only; encoding untouched) | `measured-buffer` |
| [Relay][relay] | `v0.3.1` | `s.quantizedVector3(-2048, 2048, 0.25)` | None | API ceiling `capacity = 4096`, `refillPerSecond = 2048` per player; 64-element array cap skips 4 array workloads | `measured-buffer` |
| Roblox | Built-in `RemoteEvent` | `Vector3` (`f32`, 12 B) | None | Raw engine baseline | `schema-estimate` |

### Run-day vendor patches

Only two external libraries carry a code patch to clear receive-only size guards that have no public option or setter. Each site carries a `Satset bench patch` comment in the vendored source, and neither touches encoded wire bytes. In addition, `QuickNet/Config.luau` sets `DebugMode = false` so logging does not distort timed runs.

- **VirtualNet.** `benchmarks/src/shared/modes/virtualnet/lib/Wire/Codec.luau` raises `MAX_PACKET_SIZE` from `262144` to `268435456` (checked on receive only).
- **Jolt.** `benchmarks/src/shared/modes/jolt/lib/Utils/Constants.luau` raises `MAX_RAW_BUFFER_SIZE` from `262144` to `268435456` so the ~434 KB Strings frame reaches decode instead of dropping silently.

All other libraries lift limits through public schema options or runtime configuration. Thin transport hooks record `clientSendCalls` and `clientRawBytes` without changing encoded bytes.

## Headless CPU Benchmarks

Six of the 14 Studio libraries run in headless Luau without Roblox runtime APIs (`Satset`, `BlinkBlox`, `NetRay-Compile`, `Ion v0.2`, `Blink`, and `Courier`). `benchmarks/cpu/benchmark.py` runs 5 interleaved passes of 30 frames by 200 events under Luau `0.751 --codegen -O2` and verifies 36/36 decode round-trip checks on both Moving and Static variants before timing.

Timings split `fire`, `flush`, and `decode` p50 in milliseconds so the CPU cost of delta compression is visible directly inside `flush` and `decode`. On Moving `Strings`, for example, Satset spends `0.48 ms` in `flush` and `1.52 ms` in `decode` (`2.543 ms` total), and BlinkBlox (`ReliableDelta = "Auto"`) spends `0.60 ms` in `flush` and `2.35 ms` in `decode` (`3.543 ms` total). NetRay-C (`Compression: Repeat`) finds few cross-frame repeats on Moving `Strings` and spends `0.06 ms` in `flush` and `1.20 ms` in `decode` (`1.790 ms` total, `2,217.02` raw B/ev), whereas on Static `Strings` it compresses to `11.84` raw B/ev (`0.42 ms` in `flush`). Cross-frame delta compression trades extra CPU on Moving `Strings` for roughly 11x smaller `zstd -1` wire bytes (`10.0 B/ev` vs `114.2 B/ev`).

### Moving Headless CPU (Apple M3, Luau 0.751 `--codegen -O2`)

| Workload | Satset tot (f/fl/d) | BlinkBlox tot (f/fl/d) | NetRay-C tot (f/fl/d) | Ion v0.2 tot (f/fl/d) | Blink tot (f/fl/d) | Courier tot (f/fl/d) | Satset Z1 / Z3 B/ev | Best Peer Z1 / Z3 B/ev |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Vectors | 0.687 (0.25/0.08/0.35) | 8.391 (6.96/0.16/1.26) | 3.459 (1.85/0.04/1.56) | 2.235 (1.05/0.01/1.17) | 7.864 (6.74/0.02/1.11) | 3.327 (1.55/0.00/1.78) | 71.90 / 68.61 | 72.08 / 68.88 |
| Booleans | 1.152 (0.32/0.03/0.81) | 1.102 (0.26/0.03/0.82) | 1.424 (0.39/0.02/1.02) | 1.128 (0.35/0.01/0.78) | 2.254 (0.82/0.03/1.30) | 1.822 (0.27/0.00/1.56) | 1.10 / 1.05 | 1.11 / 1.06 |
| Mixed | 0.161 (0.08/0.01/0.07) | 0.271 (0.18/0.01/0.08) | 0.162 (0.04/0.02/0.10) | 0.148 (0.06/0.00/0.09) | 0.264 (0.17/0.00/0.10) | 0.168 (0.06/0.00/0.11) | 3.46 / 3.21 | 3.49 / 3.20 |
| Entities | 2.507 (0.48/0.09/1.96) | 2.365 (0.37/0.16/1.85) | 2.769 (0.36/0.05/2.36) | 2.897 (0.61/0.01/2.28) | 4.353 (0.45/0.03/3.88) | 2.596 (0.37/0.01/2.24) | 5.83 / 5.29 | 5.87 / 5.59 |
| SingleValue | 0.037 (0.01/0.00/0.02) | 0.038 (0.01/0.00/0.03) | 0.041 (0.00/0.02/0.02) | 0.018 (0.01/0.00/0.01) | 0.030 (0.01/0.00/0.02) | 0.048 (0.01/0.00/0.04) | 0.15 / 0.15 | 0.14 / 0.14 |
| Strings | 2.543 (0.57/0.48/1.52) | 3.543 (0.58/0.60/2.35) | 1.790 (0.53/0.06/1.20) | 1.794 (0.59/0.01/1.16) | 2.158 (0.79/0.02/1.34) | 2.038 (0.47/0.01/1.56) | 10.02 / 8.90 | 10.07 / 8.97 |
| **Total** | **7.09 ms** | 15.71 ms | 9.64 ms | 8.22 ms | 16.92 ms | 10.00 ms | - | - |

### Static Headless CPU (Apple M3, Luau 0.751 `--codegen -O2`)

| Workload | Satset tot (f/fl/d) | BlinkBlox tot (f/fl/d) | NetRay-C tot (f/fl/d) | Ion v0.2 tot (f/fl/d) | Blink tot (f/fl/d) | Courier tot (f/fl/d) | Satset Z1 / Z3 B/ev | Best Peer Z1 / Z3 B/ev |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Vectors | 0.602 (0.26/0.06/0.27) | 8.142 (6.77/0.16/1.20) | 3.320 (1.68/0.12/1.52) | 2.003 (0.85/0.00/1.15) | 7.654 (6.58/0.01/1.06) | 3.251 (1.53/0.00/1.71) | 0.12 / 0.12 | 0.13 / 0.13 |
| Booleans | 0.656 (0.29/0.02/0.35) | 0.658 (0.25/0.03/0.37) | 0.980 (0.36/0.03/0.59) | 0.721 (0.33/0.00/0.39) | 1.846 (0.71/0.02/1.12) | 1.385 (0.24/0.00/1.14) | 0.12 / 0.12 | 0.12 / 0.12 |
| Mixed | 0.150 (0.08/0.01/0.06) | 0.266 (0.18/0.01/0.08) | 0.145 (0.03/0.01/0.10) | 0.151 (0.06/0.00/0.09) | 0.261 (0.17/0.00/0.09) | 0.169 (0.05/0.00/0.11) | 0.12 / 0.12 | 0.12 / 0.12 |
| Entities | 1.323 (0.35/0.04/0.92) | 1.212 (0.22/0.16/0.83) | 1.740 (0.20/0.12/1.42) | 2.172 (0.53/0.00/1.63) | 3.231 (0.25/0.01/2.97) | 1.789 (0.20/0.00/1.57) | 0.12 / 0.12 | 0.13 / 0.13 |
| SingleValue | 0.037 (0.01/0.00/0.02) | 0.039 (0.01/0.00/0.03) | 0.033 (0.00/0.01/0.02) | 0.018 (0.01/0.00/0.01) | 0.029 (0.01/0.00/0.02) | 0.049 (0.01/0.00/0.04) | 0.12 / 0.12 | 0.11 / 0.11 |
| Strings | 1.660 (0.55/0.24/0.86) | 2.575 (0.64/0.43/1.54) | 1.729 (0.50/0.42/0.81) | 1.461 (0.64/0.00/0.82) | 1.850 (0.84/0.03/0.99) | 1.652 (0.43/0.01/1.21) | 0.18 / 0.18 | 0.17 / 0.17 |
| **Total** | **4.43 ms** | 12.89 ms | 7.95 ms | 6.53 ms | 14.87 ms | 8.29 ms | - | - |

The CI workflow `.github/workflows/benchmarks.yml` refreshes the `assets` branch on pushes to `main` touching library, schema, or benchmark sources.

![Satset Headless CPU Benchmarks](https://raw.githubusercontent.com/rbx-collective/satset/assets/cpu-benchmarks.png)

## Raw Data

- [static-benchmark.json](./static-benchmark.json) (median run of 3)
- [moving-benchmark.json](./moving-benchmark.json) (median run of 3)
- [studio-spreads.json](./studio-spreads.json) (3-run min/median/max spreads)
- [cpu-benchmark.json](https://raw.githubusercontent.com/rbx-collective/satset/assets/cpu-benchmark.json) (CI-published on the `assets` branch)

## Running In Roblox Studio

The benchmark place is [satset-benchmark.rbxl](./satset-benchmark.rbxl).

1. Open the place and connect Rojo to `benchmarks/default.project.json`.
2. Set `groupSmokeTest = false` and `satsetDebugGc = false` in `BenchmarkConfig.luau`.
3. Choose `payloadVariant = "static"` or `"moving"`.
4. Enable the payloads and libraries required for the run. Official captures keep `stringsContentCheck = false` and `validateAllPayloads = false`.
5. Keep AC power attached and run Play with one local player until `Generated results` prints.
6. Copy `game.Result.Value` into the matching JSON file.

## Source Links

- [Ion][ion]
- [Warp][warp]
- [QuickNet][quicknet]
- [NetRayCompile][netray-compile]
- [Zap][zap]
- [Courier][courier]
- [BlinkBlox][blinkblox]
- [Blink][blink]
- [Relay][relay]
- [VirtualNet][virtualnet]
- [Jolt][jolt]
- [Lync][lync]

[ion]: https://github.com/OpenLuau/Ion
[warp]: https://devforum.roblox.com/t/warp-very-fast-powerful-networking-library/2779813
[quicknet]: https://github.com/breadboardengineer1234/QuickNet
[netray-compile]: https://github.com/AstaWasTaken/NetRay-Compile
[zap]: https://zap.redblox.dev
[courier]: https://github.com/XoifaiI/Courier
[blinkblox]: https://github.com/XopoIII/BlinkBlox
[blink]: https://devforum.roblox.com/t/blink-an-idl-compiler-written-in-luau-for-roblox-buffer-networking-0185/2959671
[relay]: https://github.com/steven-dinh/relay
[virtualnet]: https://github.com/Virtualdesign0/VirtualNet
[jolt]: https://github.com/ToriumSlurs/Jolt
[lync]: https://github.com/Axp3cter/Lync
