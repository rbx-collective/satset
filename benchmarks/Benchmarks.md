# [**Satset**](https://github.com/rbx-collective/satset) Networking Benchmarks

**Last updated:** December 31, 2026 (Satset `v0.7.0`)

The Studio benchmark sends 200 events per frame for 600 frames. A complete row sends and receives 120,000 events. The report keeps Roblox's `Stats.DataSendKbps` unit as Kbps.

![Satset Studio Benchmarks](../docs/assets/benchmarks-studio.png)

The two Studio result files answer different questions.

- **Static** reuses the same payload for every event and frame. It measures the best case for repeated-data compression and stable batch reuse.
- **Moving** changes payload values by frame and event slot. Vectors move, entity fields change, booleans flip, and strings rotate through changing suffixes. It is the better reference for active game state.

Lower bandwidth, GC, duration, and drain values are better. Wire bytes are descriptive rather than a direct score because Roblox can compress the final buffer after the library sends it.

Ion (`v0.2`, `OpenLuau/Ion @ b4c7cbd`) joins the roster this round alongside the 13 existing libraries (14 total, with 13 completed rows plus Relay).

## Reading The Tables

- **Kbps p50** is normalized to a 60 FPS baseline by the benchmark runner.
- **GC B/packet** is positive GC movement across the API call and the following frame cycle, divided by sent events. It includes deferred batching work. A zero value means no increase was visible at `gcinfo()` resolution.
- **Wire B/packet** is the adapter-observed buffer size. A `~` prefix marks a schema estimate because that library does not expose its final buffer to the adapter.
- **Duration** is the time used to submit the fixed 600-frame workload.
- **Drain** is the time after submission until outgoing bandwidth returns near baseline.
- **Min FPS** is the worst recorded one-second frame bucket. The runner samples completed frames in `PostSimulation` about once a second.
- Partial and skipped rows appear last in every table and are not included in complete-row comparisons.

## Static Summary

| Payload | Lowest complete | **Satset** Kbps p50 | **Satset** GC B/packet | **Satset** wire B/packet | Min FPS |
| :--- | :--- | ---: | ---: | ---: | ---: |
| Vectors | Satset (2.73) | 2.73 | 20.16 | 602.025 | 60 |
| Booleans | Satset (2.53) | 2.53 | 16.23 | 127.025 | 60 |
| Mixed | Warp (2.47, 501 sends) | 2.56 | 16.09 | 29.025 | 60 |
| Entities | Satset (2.80) | 2.80 | 16.03 | 602.025 | 60 |
| SingleValue | Satset (2.41) | 2.41 | 16.01 | 1.025 | 60 |
| Strings | Satset (3.40) | 3.40 | 33.91 | 2,266.025 | 60 |

## Moving Summary

| Payload | Lowest complete | **Satset** Kbps p50 | **Satset** GC B/packet | **Satset** wire B/packet | Min FPS |
| :--- | :--- | ---: | ---: | ---: | ---: |
| Vectors | Satset (1,294.89) | 1,294.89 | 19.29 | 602.025 | 60 |
| Booleans | Satset (14.84) | 14.84 | 17.45 | 127.025 | 60 |
| Mixed | Satset (47.57) | 47.57 | 15.21 | 29.025 | 60 |
| Entities | Satset (399.16) | 399.16 | 17.92 | 602.025 | 60 |
| SingleValue | Satset (5.93) | 5.93 | 8.72 | 1.025 | 60 |
| Strings | VirtualNet (1,355.97) | 1,365.86 | 33.31 | 2,318.025 | 60 |

The static result shows how strongly repeated bytes affect Roblox transport compression. The moving result removes most of that advantage. Compare both before choosing a library for a workload.

## Static Results

### Vectors

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: 100 `Vector3` positions per event.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 2.73 | 20.16 | 602.025 | 10.00 | 3.32 | 60 | 120K / 120K |
| [Warp][warp] | 6.02 | 1,824.13 | 602.015 | 10.02 | 3.88 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 38.99 | 73.75 | ~603.010 | 10.02 | 5.28 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 72.68 | 1,176.10 | 1,200.020 | 10.02 | 5.82 | 60 | 120K / 120K |
| [Zap][zap] | 72.70 | 3,570.88 | 1,203.000 | 10.02 | 5.77 | 60 | 120K / 120K |
| [Blink][blink] | 72.84 | 5,344.94 | 1,203.000 | 10.01 | 5.95 | 60 | 120K / 120K |
| [Courier][courier] | 72.85 | 1,177.69 | ~1,202.000 | 10.02 | 5.83 | 60 | 120K / 120K |
| [Jolt][jolt] | 72.89 | 1,182.48 | ~1,205.000 | 10.02 | 5.85 | 60 | 120K / 120K |
| [Lync][lync] | 72.91 | 2,290.02 | ~1,200.500 | 10.01 | 5.80 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 73.22 | 20.88 | ~1,200.000 | 10.02 | 5.83 | 60 | 120K / 120K |
| [Ion][ion] | 77.10 | 600.90 | 602.000 | 10.02 | 5.97 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 3,844.97 | 1,188.07 | ~1,202.000 | 10.02 | 6.47 | 60 | 120K / 120K |
| Roblox | 106,157.40 | 15.12 | ~1,202.000 | 10.00 | 6.07 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.

### Booleans

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: 1,000 boolean flags per event.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 2.53 | 16.23 | 127.025 | 10.00 | 3.29 | 60 | 120K / 120K |
| [Warp][warp] | 3.29 | 517.36 | 128.016 | 10.02 | 3.52 | 60 | 120K / 120K |
| [Ion][ion] | 10.14 | 139.87 | 128.000 | 10.01 | 4.23 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 10.31 | 74.00 | ~1,003.010 | 10.02 | 4.18 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 10.38 | 137.12 | 125.020 | 10.02 | 4.22 | 60 | 120K / 120K |
| [Jolt][jolt] | 10.55 | 140.50 | ~131.000 | 10.01 | 4.18 | 60 | 120K / 120K |
| [Courier][courier] | 10.59 | 138.49 | ~127.005 | 10.02 | 4.25 | 60 | 120K / 120K |
| [Lync][lync] | 11.14 | 251.00 | ~125.040 | 10.01 | 4.38 | 60 | 120K / 120K |
| [Zap][zap] | 29.50 | 3,403.22 | 1,003.000 | 10.02 | 5.05 | 60 | 120K / 120K |
| [Blink][blink] | 29.62 | 3,884.71 | 1,003.000 | 10.02 | 4.99 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 39.72 | 141.49 | ~128.000 | 10.02 | 5.45 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 2,324.70 | 21.09 | ~1,000.000 | 10.01 | 8.85 | 60 | 120K / 120K |
| Roblox | 87,807.64 | 15.13 | ~1,002.000 | 10.00 | 6.38 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 1,000. No schema option raises the cap.

### Mixed

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: one player-state table per event with two ids, health, two `Vector3`s, a name string, a boolean, and small integers.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| [Warp][warp] | 2.47 | 233.07 | 30.017 | 10.02 | 3.26 | 60 | 120K / 120K |
| **Satset** | 2.56 | 16.09 | 29.025 | 10.00 | 3.23 | 60 | 120K / 120K |
| [Ion][ion] | 4.04 | 45.31 | 30.000 | 10.02 | 3.57 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 4.29 | 78.87 | ~31.010 | 10.01 | 3.62 | 60 | 120K / 120K |
| [Blink][blink] | 5.18 | 233.79 | 43.000 | 10.02 | 3.82 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 5.27 | 56.20 | 41.020 | 10.01 | 3.75 | 60 | 120K / 120K |
| [Zap][zap] | 5.30 | 208.71 | 43.000 | 10.02 | 3.73 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 5.52 | 15.43 | ~41.000 | 10.02 | 3.80 | 60 | 120K / 120K |
| [Lync][lync] | 6.08 | 94.78 | ~40.035 | 10.02 | 3.85 | 60 | 120K / 120K |
| [Jolt][jolt] | 9.62 | 414.83 | ~114.000 | 10.02 | 4.17 | 60 | 120K / 120K |
| [Courier][courier] | 10.50 | 55.42 | ~40.250 | 10.01 | 4.25 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 18.85 | 58.60 | ~42.000 | 10.01 | 4.67 | 60 | 120K / 120K |
| Roblox | 3,143.39 | 15.18 | ~42.000 | 10.02 | 6.05 | 60 | 120K / 120K |
| [Relay][relay] | 1,002.27 | 420.40 | ~45.000 | 10.00 | 5.95 | 60 | 120K / 24,542 |

> [!NOTE]
> Relay runs at its built-in admission limit here. Its token bucket accepts at most 4,096 burst with 2,048 refill a second per player at the API ceiling, and the bench demands 12,000 a second. The row records 24,542 of 120,000 received and stays partial.
> Warp posted 2.47 Kbps p50 against Satset's 2.56 by coalescing into 501 encoded batches across 600 frames. Satset sent 600 commits (one per frame) with lower p95 (2.66 vs 2.85) and 14x lower GC (16.09 vs 233.07 B/packet).

### Entities

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: 100 entities with six u8 fields each, one player or NPC sync per event.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 2.80 | 16.03 | 602.025 | 10.00 | 3.33 | 60 | 120K / 120K |
| [Warp][warp] | 8.12 | 1,844.76 | 602.016 | 10.01 | 4.38 | 60 | 120K / 120K |
| [Courier][courier] | 38.89 | 598.23 | ~602.000 | 10.02 | 5.42 | 60 | 120K / 120K |
| [Blink][blink] | 39.06 | 2,614.56 | 603.000 | 10.02 | 5.30 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 39.10 | 73.83 | ~603.010 | 10.01 | 5.37 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 39.10 | 595.71 | 600.020 | 10.02 | 5.27 | 60 | 120K / 120K |
| [Zap][zap] | 39.11 | 1,856.64 | 603.000 | 10.02 | 5.27 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 39.47 | 18.29 | ~600.000 | 10.02 | 5.38 | 60 | 120K / 120K |
| [Lync][lync] | 39.70 | 1,169.77 | ~600.200 | 10.02 | 5.45 | 60 | 120K / 120K |
| [Jolt][jolt] | 41.34 | 1,410.71 | ~643.000 | 10.01 | 5.33 | 60 | 120K / 120K |
| [Ion][ion] | 77.40 | 600.83 | 602.000 | 10.02 | 5.95 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 690.93 | 601.72 | ~602.000 | 10.02 | 6.24 | 60 | 120K / 120K |
| Roblox | 363,966.16 | 15.12 | ~602.000 | 12.39 | 7.66 | 47 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.
> Roblox writes the full unpacked table payload over `RemoteEvent` on this row at 363,966.16 Kbps p50, about 130,000 times Satset's 2.80, with the frame rate falling to 47 FPS. Treat it as the baseline.

### SingleValue

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: one integer between 1 and 255.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 2.41 | 16.01 | 1.025 | 10.00 | 3.23 | 60 | 120K / 120K |
| [Warp][warp] | 2.54 | 156.14 | 2.020 | 10.02 | 3.28 | 60 | 120K / 120K |
| [Ion][ion] | 2.56 | 14.67 | 2.000 | 10.02 | 3.28 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 2.63 | 16.18 | 1.020 | 10.01 | 3.30 | 60 | 120K / 120K |
| [Blink][blink] | 2.65 | 24.07 | 2.000 | 10.02 | 3.32 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 2.68 | 79.14 | ~2.010 | 10.01 | 3.28 | 60 | 120K / 120K |
| [Zap][zap] | 2.69 | 16.78 | 2.000 | 10.02 | 3.27 | 60 | 120K / 120K |
| [Jolt][jolt] | 2.74 | 20.17 | ~5.000 | 10.01 | 3.27 | 60 | 120K / 120K |
| [Courier][courier] | 2.98 | 16.55 | ~1.375 | 10.02 | 3.43 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 3.00 | 7.12 | ~1.000 | 10.02 | 3.38 | 60 | 120K / 120K |
| [Lync][lync] | 3.76 | 24.13 | ~1.035 | 10.02 | 3.43 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 8.35 | 18.26 | ~2.000 | 10.01 | 4.12 | 60 | 120K / 120K |
| Roblox | 228.68 | 15.12 | ~1.000 | 10.02 | 5.90 | 60 | 120K / 120K |
| [Relay][relay] | 355.76 | 90.54 | ~4.000 | 10.00 | 6.00 | 60 | 120K / 24,540 |

> [!NOTE]
> Relay runs at its built-in admission limit here, with 4,096 burst and 2,048 refill a second. The row records 24,540 of 120,000 received and stays partial.

### Strings

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: 100 random strings of 8 to 32 characters per event.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 3.40 | 33.91 | 2,266.025 | 10.00 | 3.50 | 60 | 120K / 120K |
| [Warp][warp] | 7.32 | 5,958.71 | 2,166.019 | 10.02 | 4.03 | 60 | 120K / 120K |
| [Lync][lync] | 96.10 | 4,082.13 | ~2,165.000 | 10.01 | 6.05 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 96.15 | 27.40 | ~2,164.000 | 10.02 | 5.85 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 96.45 | 2,107.32 | 2,164.020 | 10.02 | 5.88 | 60 | 120K / 120K |
| [Courier][courier] | 96.56 | 2,073.76 | ~2,141.000 | 10.01 | 6.08 | 60 | 120K / 120K |
| [Jolt][jolt] | 96.61 | 6,588.05 | ~2,169.000 | 10.02 | 6.00 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 96.81 | 5,770.17 | ~2,267.010 | 10.01 | 5.90 | 60 | 120K / 120K |
| [Zap][zap] | 100.56 | 6,659.87 | 2,267.000 | 10.01 | 6.07 | 60 | 120K / 120K |
| [Blink][blink] | 101.02 | 8,170.33 | 2,267.000 | 10.02 | 6.07 | 60 | 120K / 120K |
| [Ion][ion] | 765.29 | 2,159.06 | 2,166.000 | 10.01 | 6.12 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 33,290.28 | 2,131.24 | ~2,166.000 | 10.02 | 6.23 | 60 | 120K / 120K |
| Roblox | 130,247.70 | 11.69 | ~2,266.000 | 10.00 | 6.63 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.
> BlinkBlox posts 33,290.28 Kbps p50 while its encoding estimate, ~2,166.000 B/packet, matches the packed-string rows around it. The volume appears after the send call, not in the schema.
## Moving Results

### Vectors

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: 100 `Vector3` positions per event, redrawn every frame and slot.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 1,294.89 | 19.29 | 602.025 | 10.00 | 9.30 | 60 | 120K / 120K |
| [Warp][warp] | 2,651.04 | 1,846.80 | 602.020 | 10.01 | 8.95 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 3,753.35 | 77.40 | ~603.010 | 10.01 | 9.04 | 60 | 120K / 120K |
| [Ion][ion] | 4,890.95 | 598.63 | 602.000 | 10.02 | 9.68 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 7,742.76 | 20.68 | ~1,200.000 | 10.00 | 10.07 | 60 | 120K / 120K |
| [Blink][blink] | 7,749.77 | 4,443.34 | 1,203.000 | 10.02 | 9.83 | 60 | 120K / 120K |
| [Zap][zap] | 7,768.91 | 3,443.05 | 1,203.000 | 10.01 | 9.83 | 60 | 120K / 120K |
| [Jolt][jolt] | 7,775.84 | 1,110.66 | ~1,205.000 | 10.01 | 9.83 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 7,803.98 | 1,112.30 | 1,200.020 | 10.02 | 10.02 | 60 | 120K / 120K |
| [Courier][courier] | 7,824.37 | 1,107.56 | ~1,202.000 | 10.01 | 10.27 | 60 | 120K / 120K |
| [Lync][lync] | 8,093.43 | 2,253.33 | ~1,200.500 | 10.02 | 10.05 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 20,704.09 | 1,118.11 | ~1,202.000 | 10.02 | 7.07 | 60 | 120K / 120K |
| Roblox | 144,639.21 | 14.28 | ~1,202.000 | 10.02 | 5.92 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.

### Booleans

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: 1,000 boolean flags per event, redrawn every frame and slot.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 14.84 | 17.45 | 127.025 | 10.00 | 4.42 | 60 | 120K / 120K |
| [Warp][warp] | 18.33 | 541.61 | 128.020 | 10.02 | 4.67 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 206.27 | 112.64 | 125.020 | 10.02 | 6.58 | 60 | 120K / 120K |
| [Jolt][jolt] | 206.87 | 116.33 | ~131.000 | 10.02 | 6.50 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 207.98 | 67.38 | ~1,003.010 | 10.02 | 6.62 | 60 | 120K / 120K |
| [Ion][ion] | 208.10 | 144.52 | 128.000 | 10.01 | 6.67 | 60 | 120K / 120K |
| [Lync][lync] | 209.13 | 218.03 | ~125.040 | 10.27 | 6.58 | 56 | 120K / 120K |
| [Courier][courier] | 209.59 | 114.67 | ~127.005 | 10.02 | 6.55 | 60 | 120K / 120K |
| [Blink][blink] | 258.25 | 4,193.43 | 1,003.000 | 10.01 | 6.93 | 60 | 120K / 120K |
| [Zap][zap] | 258.89 | 3,641.57 | 1,003.000 | 10.02 | 6.90 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 687.66 | 22.33 | ~1,000.000 | 10.00 | 7.65 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 724.30 | 117.27 | ~128.000 | 10.01 | 6.48 | 60 | 120K / 120K |
| Roblox | 88,401.16 | 15.43 | ~1,002.000 | 10.02 | 6.55 | 60 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 1,000. No schema option raises the cap.

### Mixed

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: one redrawn player-state table per event.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 47.57 | 15.21 | 29.025 | 10.00 | 5.68 | 60 | 120K / 120K |
| [Warp][warp] | 91.44 | 233.80 | 30.018 | 11.00 | 6.12 | 57 | 120K / 120K |
| [QuickNet][quicknet] | 126.38 | 75.88 | ~31.010 | 10.02 | 6.32 | 60 | 120K / 120K |
| [Ion][ion] | 129.24 | 43.43 | 30.000 | 10.02 | 6.18 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 213.64 | 53.40 | 41.020 | 10.02 | 6.67 | 60 | 120K / 120K |
| [Zap][zap] | 217.19 | 213.58 | 43.000 | 10.02 | 6.83 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 220.14 | 14.74 | ~41.000 | 10.00 | 6.85 | 60 | 120K / 120K |
| [Blink][blink] | 221.05 | 236.00 | 43.000 | 10.02 | 6.85 | 60 | 120K / 120K |
| [Lync][lync] | 225.94 | 97.36 | ~40.035 | 10.04 | 6.70 | 59 | 120K / 120K |
| [Jolt][jolt] | 228.97 | 411.90 | ~114.000 | 10.02 | 6.73 | 60 | 120K / 120K |
| [Courier][courier] | 246.30 | 53.11 | ~40.250 | 10.03 | 6.78 | 59 | 120K / 120K |
| [BlinkBlox][blinkblox] | 257.73 | 56.24 | ~42.000 | 10.02 | 5.92 | 60 | 120K / 120K |
| Roblox | 3,090.70 | 14.51 | ~42.000 | 10.02 | 5.92 | 60 | 120K / 120K |
| [Relay][relay] | 1,015.23 | 423.76 | ~45.000 | 10.02 | 6.13 | 60 | 120K / 24,542 |

> [!NOTE]
> Relay runs at its built-in admission limit here, with 4,096 burst and 2,048 refill a second per player at the API ceiling against the 12,000 a second the bench demands. The row records 24,542 of 120,000 received and stays partial.

### Entities

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: 100 entities with redrawing u8 fields each.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 399.16 | 17.92 | 602.025 | 10.00 | 7.57 | 60 | 120K / 120K |
| [Warp][warp] | 1,639.60 | 1,969.83 | 602.019 | 10.05 | 8.48 | 59 | 120K / 120K |
| [Courier][courier] | 7,191.51 | 618.99 | ~602.000 | 10.02 | 9.90 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 7,197.36 | 617.24 | 600.020 | 10.01 | 9.82 | 60 | 120K / 120K |
| [Lync][lync] | 7,210.33 | 1,223.77 | ~600.200 | 10.20 | 9.80 | 56 | 120K / 120K |
| [Blink][blink] | 7,212.91 | 2,736.58 | 603.000 | 10.01 | 10.02 | 60 | 120K / 120K |
| [Zap][zap] | 7,214.17 | 1,926.27 | 603.000 | 10.02 | 10.30 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 7,216.82 | 80.87 | ~603.010 | 10.02 | 10.02 | 60 | 120K / 120K |
| [VirtualNet][virtualnet] | 7,238.34 | 20.14 | ~600.000 | 10.00 | 9.82 | 60 | 120K / 120K |
| [Jolt][jolt] | 7,316.43 | 1,492.22 | ~643.000 | 10.03 | 10.38 | 59 | 120K / 120K |
| [Ion][ion] | 7,377.31 | 621.07 | 602.000 | 10.01 | 9.03 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 10,269.68 | 627.27 | ~602.000 | 10.02 | 7.62 | 60 | 120K / 120K |
| Roblox | 390,990.92 | 17.15 | ~602.000 | 14.35 | 7.72 | 41 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.
> Satset transposed delta on 549 of 600 commits (66.1 MB) in 10.00 s at 60 Min FPS (down from 71.63 s in v0.6.0). Bandwidth sits at 399.16 Kbps p50 against Warp's 1,639.60 and 7,191.51 or more for every other library.

### SingleValue

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: one redrawn integer between 1 and 255.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| **Satset** | 5.93 | 8.72 | 1.025 | 10.00 | 3.95 | 60 | 120K / 120K |
| [Warp][warp] | 8.62 | 150.38 | 2.016 | 10.03 | 4.33 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 13.72 | 16.19 | 1.020 | 10.02 | 4.42 | 60 | 120K / 120K |
| [Lync][lync] | 13.89 | 24.12 | ~1.035 | 11.23 | 4.35 | 56 | 120K / 120K |
| [VirtualNet][virtualnet] | 13.96 | 15.15 | ~1.000 | 10.00 | 4.58 | 60 | 120K / 120K |
| [Courier][courier] | 17.98 | 16.54 | ~1.375 | 10.02 | 5.72 | 60 | 120K / 120K |
| [Ion][ion] | 20.26 | 17.20 | 2.000 | 10.02 | 4.88 | 60 | 120K / 120K |
| [Blink][blink] | 20.49 | 24.06 | 2.000 | 10.02 | 4.93 | 60 | 120K / 120K |
| [Zap][zap] | 20.51 | 22.14 | 2.000 | 10.01 | 4.83 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 20.57 | 73.20 | ~2.010 | 10.02 | 4.68 | 60 | 120K / 120K |
| [BlinkBlox][blinkblox] | 23.90 | 18.30 | ~2.000 | 10.02 | 5.18 | 60 | 120K / 120K |
| [Jolt][jolt] | 36.81 | 20.19 | ~5.000 | 10.01 | 5.44 | 60 | 120K / 120K |
| Roblox | 226.59 | 15.13 | ~1.000 | 10.65 | 6.16 | 55 | 120K / 120K |
| [Relay][relay] | 353.63 | 75.89 | ~4.000 | 10.73 | 5.83 | 57 | 120K / 26,009 |

> [!NOTE]
> Relay runs at its built-in admission limit here, with 4,096 burst and 2,048 refill a second. The row records 26,009 of 120,000 received and stays partial.

### Strings

Rows rank by Kbps p50, lowest first. Lower is better for Kbps p50, GC B/packet, Duration (s), and Drain (s). Min FPS is the exception, and a higher value is better.
Payload: 100 redrawn strings of 8 to 32 characters per event.

| Library | Kbps p50 | GC B/packet | Wire B/packet | Duration (s) | Drain (s) | Min FPS | Sent / received |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| [VirtualNet][virtualnet] | 1,355.97 | 26.83 | ~2,216.000 | 10.00 | 8.27 | 60 | 120K / 120K |
| [NetRayCompile][netray-compile] | 1,360.20 | 2,068.25 | 2,216.020 | 10.02 | 8.30 | 60 | 120K / 120K |
| [Courier][courier] | 1,361.61 | 2,061.01 | ~2,193.000 | 10.02 | 9.00 | 60 | 120K / 120K |
| [Blink][blink] | 1,364.64 | 7,894.93 | 2,319.000 | 10.01 | 8.55 | 60 | 120K / 120K |
| **Satset** | 1,365.86 | 33.31 | 2,318.025 | 10.00 | 8.35 | 60 | 120K / 120K |
| [Jolt][jolt] | 1,366.03 | 6,287.69 | ~2,221.000 | 10.01 | 8.32 | 60 | 120K / 120K |
| [Lync][lync] | 1,366.60 | 3,854.35 | ~2,217.000 | 10.01 | 8.38 | 60 | 120K / 120K |
| [Zap][zap] | 1,368.36 | 6,403.71 | 2,319.000 | 10.01 | 8.32 | 60 | 120K / 120K |
| [QuickNet][quicknet] | 1,378.08 | 6,302.16 | ~2,319.010 | 10.01 | 8.47 | 60 | 120K / 120K |
| [Warp][warp] | 2,269.70 | 5,784.35 | 2,218.018 | 10.02 | 9.00 | 60 | 120K / 120K |
| [Ion][ion] | 2,735.92 | 2,109.61 | 2,218.000 | 10.03 | 7.33 | 59 | 120K / 120K |
| [BlinkBlox][blinkblox] | 45,910.68 | 2,057.33 | ~2,218.000 | 10.02 | 6.27 | 60 | 120K / 120K |
| Roblox | 246,953.88 | 14.34 | ~2,266.000 | 11.20 | 6.67 | 57 | 120K / 120K |
| [Relay][relay] | skipped | - | - | - | - | - | - |

> [!NOTE]
> Relay skips this payload because its arrays cap at 64 elements and the payload holds 100. No schema option raises the cap.
> VirtualNet records 1,355.97 Kbps p50 and Satset records 1,365.86 Kbps p50 (9.90 Kbps or 0.73% higher). Satset finishes in 10.00 s at 60 Min FPS (down from 15.25 s and 38 Min FPS in v0.6.0) with 33.31 GC B/packet.
> BlinkBlox posts 45,910.68 Kbps p50, about 17 times Ion's 2,735.92, under the same pattern as its static Strings row.
## Method

- Environment: local Roblox Studio with one player.
- Workload: 600 frames, 200 events per frame, 120,000 events for a completed row.
- Payload definitions: `benchmarks/src/shared/benches`.
- Variant logic: `benchmarks/src/shared/PayloadVariants.luau`.
- Adapter implementations: `benchmarks/src/shared/modes`.
- Runtime selection: `benchmarks/src/shared/BenchmarkConfig.luau`.
- Validation: the server checks the first payload and counts every received event. An undeclared sent-versus-received shortfall errors the run, and the relay Mixed and SingleValue cells are the two declared partial cases.

Static sends the benchmark fixture unchanged. Moving generates a new value for every frame and slot. The moving generator changes values deterministically, so each library receives the same logical workload.

The GC metric records positive movement because net GC can become negative when a collection runs during a sample. It does not prove that a path is allocation-free. It gives a comparable view of visible allocation pressure under this runner.

Wire shape is measured before Roblox transport compression. It explains what each adapter submits, while `Stats.DataSendKbps` reports what Studio observes after the engine handles the send. Use both values. Neither replaces the other.

### Version pins

| Library | Pin |
| :--- | :--- |
| [Ion][ion] | v0.2 (b4c7cbd) |
| [Warp][warp] | 1.1.0-pre8 |
| [QuickNet][quicknet] | v0.4.0-beta |
| [NetRayCompile][netray-compile] | v0.2.0 |
| [Zap][zap] | v0.6.29 |
| [Courier][courier] | v0.2.0 |
| [BlinkBlox][blinkblox] | v1.3.6 |
| [Blink][blink] | v0.18.9 |
| [Relay][relay] | v0.2.0 |
| [VirtualNet][virtualnet] | v0.1.2 |
| [Jolt][jolt] | v4.4.1 |
| [Lync][lync] | v4.0.3 |

### Run-day vendor patches

Three libraries needed patches on run day to complete this workload. Encoded bytes stay as compiled everywhere, and the changed values only clear size or rate guards. Each patch site in the vendored sources carries a `Satset bench patch` comment block stating what changed and why.

- **BlinkBlox.** The generated server applies a fixed inbound budget (128 packets accepted a second) with no schema option or public setter. Both call sites now read 256 MiB a second. Without the patch, roughly 2,000 packets a second get refused and every BlinkBlox row is invalid.
- **VirtualNet.** The receive-side `MAX_PACKET_SIZE` guard sat below this workload's batch sizes. The guard now reads 268,435,456. Encoding is untouched because the check is receive-side only.
- **Jolt.** `MAX_RAW_BUFFER_SIZE` sat at 262,144, and the Strings stream hands one ~434 KB buffer per heartbeat, which the vendor guard drops silently. The value now reads 268,435,456.
- **Relay.** No code change. Its token bucket runs at the largest values the API accepts, 4,096 burst with 2,048 refill a second per player. The admitted share is recorded as the two partial rows.
- **Ion.** No code change in `benchmarks/src/shared/modes/ion/lib/`. It runs unmodified upstream `OpenLuau/Ion @ b4c7cbd`. The thin adapter in `init.luau` wraps `IonTransport.open` only to count `buffer.len(data)` on client sends and uses `Ion.vec3f16` and `Ion.str(255)` for matched precision.

The Satset measurement hooks on Warp's Stream Xor stay from the earlier rounds, and encoded bytes are unchanged.

Local zstd runs act as a layout filter and calibration aid, not as Studio scores. Official Studio numbers come only from the Studio captures.

### Static three-run check and frame grouping

The static capture ran three full Studio passes (Run 1 to Run 3). Repeated static payloads compress close to Roblox's 2.3 to 2.6 Kbps framing floor, where small pass variance shifts row order. Run 1 also carried a 33 to 49 ms client timer startup offset that was removed before Run 2 and Run 3. Run 3 is the published capture in `static-benchmark.json`. On Static, Warp grouped multiple frames into 460 to 595 sends instead of 600 per-frame commits.

## Headless CPU Benchmarks

The CI workflow `.github/workflows/benchmarks.yml` runs [benchmarks/cpu/benchmark.py](./cpu/benchmark.py) on `ubuntu-latest` with Luau `0.751 --codegen -O2` and `zstd -1`. Five of the 14 Studio libraries run in headless Luau without Roblox runtime APIs (`Satset`, `NetRay-Compile`, `Ion v0.2`, `Blink`, and `Courier`). Each push to `main` touching library or benchmark sources verifies all 30 contract checks and publishes updated artifacts to the `assets` branch.

![Satset Headless CPU Benchmarks](https://raw.githubusercontent.com/rbx-collective/satset/assets/cpu-benchmarks.png)

## Raw Data

- [static-benchmark.json](./static-benchmark.json)
- [moving-benchmark.json](./moving-benchmark.json)
- [cpu-benchmark.json](https://raw.githubusercontent.com/rbx-collective/satset/assets/cpu-benchmark.json) (CI-published on the `assets` branch)

## Running In Roblox Studio

The benchmark place is [satset-benchmark.rbxl](./satset-benchmark.rbxl).

1. Open the place and connect Rojo to this repository.
2. Set `groupSmokeTest = false` in `BenchmarkConfig.luau`.
3. Choose `payloadVariant = "static"` or `"moving"`.
4. Enable the payloads and libraries required for the run. Official captures keep `stringsContentCheck = false`.
5. Start Play with one local player and wait for `Generated results`.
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
