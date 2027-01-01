<div align="center">

![Satset Banner](docs/assets/satset-banner.jpeg)

# Sat·Set

![CI](https://github.com/rbx-collective/satset/actions/workflows/build.yml/badge.svg)
![Version](https://img.shields.io/github/v/release/rbx-collective/satset?label=version&color=orange)
![Platform](https://img.shields.io/badge/platform-Roblox-00A2FF)
![License](https://img.shields.io/github/license/rbx-collective/satset?color=blue)

</div>

**sat·set** /sat-sèt/ *adjective (slang)*: Indonesian slang for doing something quickly.

> *"Sat set, sampai."* means "Swiftly done."

Satset is a buffer-backed networking library for [Roblox](https://roblox.com). It handles packet serialization, batching, rate limiting, and state sync. The public API covers stateless events (Packets) and bitmask-tracked state (Channels). Packets can also target explicit server-owned Groups.

Satset keeps packet data in Luau `buffer` objects until the API boundary. Packet listeners receive decoded tables. Channel subscribers receive reconstructed state tables.

> [!TIP]
> **Using Satset in your game?** [Open a showcase issue](https://github.com/rbx-collective/satset/issues/new?template=showcase.md) and we'd love to feature it here.

# Performance Benchmarks

Studio and headless CPU benchmarks run separately so CI can refresh CPU numbers on every push to `main` without mixing runner hardware with local Studio captures.

## Studio Benchmarks

14 libraries run across 600 frames and 200 events per frame (120,000 events per row) in 3 clean-VM passes each for Moving and Static. Public limits are lifted, vector precision matches where supported, opt-in delta modes are enabled across rivals, and all 13 networking libraries report measured buffer sizes. On Moving bandwidth, Satset (`1.01x`) ties BlinkBlox (`v1.11.0 2d6e77e`, `1.00x`, `ReliableDelta = "Auto"`). On Static, Satset ranks first overall (`1.03x` vs `1.06x` for BlinkBlox `v1.11.0 2d6e77e` and `1.50x` for Warp `v1.1.0-pre8 fb28e9a` on the published run).

![Satset Packet Benchmark (Studio)](https://raw.githubusercontent.com/rbx-collective/satset/assets/benchmarks-studio.png)

Full tables live in [Benchmarks.md](benchmarks/Benchmarks.md). Raw Studio captures are in [moving-benchmark.json](benchmarks/moving-benchmark.json), [static-benchmark.json](benchmarks/static-benchmark.json), and [studio-spreads.json](benchmarks/studio-spreads.json).

## Headless CPU Benchmarks

The 6 libraries that run without Roblox runtime APIs (`Satset`, `BlinkBlox (v1.11.0 2d6e77e)`, `NetRay-Compile (v0.2.1 667f068)`, `Ion (v0.2 b4c7cbd)`, `Blink (v0.18.9 86b04ef)`, and `Courier (v0.3.2 9d266f0)`) execute in [benchmarks/cpu/benchmark.py](benchmarks/cpu/benchmark.py) under Luau `0.751 --codegen -O2` with split `fire`/`flush`/`decode` timings and `zstd -1`/`zstd -3` wire sizes. GitHub Actions publishes the chart and JSON to the `assets` branch on each push to `main`.

![Satset Packet Benchmark (Headless)](https://raw.githubusercontent.com/rbx-collective/satset/assets/cpu-benchmarks.png)

Raw CI output is in [cpu-benchmark.json](https://raw.githubusercontent.com/rbx-collective/satset/assets/cpu-benchmark.json).

## Channel State Sync Benchmarks

9 tools run server-to-client state sync across 3 600-frame workloads (`Entities100`, `Entities300`, `Entities300Sparse`) in 3 clean-VM Studio passes (`bad = 0` and `finalBad = 0` on all 81 cells). `Satset Reliable` (`resyncInterval = 5`) leads all 3 Studio workloads at `17.10`, `30.85`, and `9.48` Kbps p50 with `8.2` to `12.5` B/update server GC+, ahead of `Lync (v4.0.3 4cd65a8)` (`38.01`, `101.66`, `13.41` Kbps), `Satset Unreliable` (`38.90`, `119.85`, `15.32` Kbps), `VirtualNet (v0.1.2 4e7d72b)` (`49.47`, `136.20`, `18.52` Kbps), and `Replecs (v0.4.0-rc.5 8ff0a47) + Jecs (v1.0.15 c1c8e69)` (`58.21`, `167.03`, `24.10` Kbps).

![Satset Channel Benchmark (Studio)](https://raw.githubusercontent.com/rbx-collective/satset/assets/benchmarks-channel-studio.png)

6 of those tools also run headless in [benchmarks/channel/benchmark.py](benchmarks/channel/benchmark.py) under Luau `0.751 --codegen -O2` (`0.259 ms` total p50 for `Satset Reliable` vs `0.551 ms` for `Lync (v4.0.3 4cd65a8)` and `1.170 ms` for `Replecs (v0.4.0-rc.5 8ff0a47) + Jecs (v1.0.15 c1c8e69)`).

![Satset Channel Benchmark (Headless)](https://raw.githubusercontent.com/rbx-collective/satset/assets/channel-cpu-benchmarks.png)

Full tables, trade-offs, and lifted limits live in [Benchmarks.md](benchmarks/Benchmarks.md). Raw Channel data is in [channel-studio-benchmark.json](benchmarks/channel/channel-studio-benchmark.json) and [channel-cpu-benchmark.json](https://raw.githubusercontent.com/rbx-collective/satset/assets/channel-cpu-benchmark.json).

# Documentation

Technical documentation lives in the `docs/` directory:

- **[Architecture & Getting Started](docs/guide/getting-started.md)**: High-level overview and initialization.
- **[API Reference](docs/api/satset.md)**: `Satset` namespace, packets, groups, channels, guards, and types.
- **[Development Patterns](docs/guide/development-patterns.md)**: Design rules and performance constraints.
- **[Security & Guard](docs/guide/security.md)**: Documentation on the token bucket rate limiting implementation.
- **[Serialization Types](docs/api/types.md)**: Available data types for buffer-backed schemas.

# Contributing

Before opening a pull request, read the **[Contribution Guide](CONTRIBUTING.md)** and **[Development Patterns](docs/guide/development-patterns.md)**.

Run the local test suite with:

```sh
lune run tests/transport.luau
lune run tests/group-fanout.luau
lune run tests/listeners.luau
lune run tests/schema.luau
lune run tests/batcher-delta.luau
lune run tests/connection.luau
lune run tests/channel-server.luau
lune run tests/channel-client.luau
lune run tests/wire-golden.luau
```

# Features

## Hybrid Networking Engine

Satset has two public networking APIs:

- **Packets (Stateless)**. One-off events such as character actions or effects. Satset batches them every frame.
- **Channels (Stateful)**. State sync for fixed-size schemas. Channels write state into a buffer, mark dirty fields with a bitmask, and send changed bytes between keyframes.

Groups are a server-owned audience for Packets. They do not change the Packet
or Channel model.

Satset distinguishes three terms (see [Terminology](docs/guide/introduction.md#terminology)):

- **Event**. The user-facing action of calling a packet `:fire*` method.
- **Message**. One encoded binary payload unit produced from an event, or one channel state delta update.
- **Batch**. The committed Luau `buffer` sent in one transport call during `PostSimulation`, carrying one or more messages.

## Implementation Details

- **Buffer-backed batching**. Outgoing events are encoded into binary messages inside Luau buffers and committed as exact-size batches before transport.
- **Reliable run grouping**. Same-packet reliable message runs share one packet id and one run count.
- **Adaptive reliable delta**. Direct reliable batches track the previous same-size batch. General payloads use modular byte subtraction and transpose single-run uniform-width batches when bytes change. Bitpacked payloads stay on XOR and transpose when zero bytes dominate. Text payloads use XOR when nearly identical, transposed byte subtraction when adjacent rows share repeating byte deltas, and stay raw otherwise. Broadcast reliable batches stay raw.
- **Nested structs**. Use `Satset.struct(schema)` to build reusable type objects.
- **ByteNet-style aliases**. `string`, `uint8`, `float64`, and related names map to Satset's shorthand types.
- **Packet dispatch**. Incoming batches are decoded in place. Each packet listener receives a decoded event table.
- **Bounds checks**. Payload errors are caught through protected calls before game code receives data.
- **Buffer safety**. Dynamic data, such as strings and arrays, is capped against the physical buffer size.
- **Float sanitization**. Floating-point types (`f16`, `f32`, `f64`, `Vector2`, `Vector3`, `Vector3F16`, and `CFrame` positions) clamp `NaN` and `±Infinity` to `0`.
- **Header stripping**. Fixed-size schemas omit per-message size headers.
- **Guard**. Built-in server-side rate limiting through a token bucket, consuming one token per incoming client batch.

# Architecture

The following diagram shows how data flows through Satset's internal modules, from the public API down to the wire.

```mermaid
flowchart TB
    subgraph API["Public API"]
        DP["definePacket()"]
        DG["defineGroup()"]
        DC["defineChannel()"]
        ST["struct()"]
    end

    subgraph Serialization
        SC["SchemaCompiler"]
        SR["Serializer"]
        SN["Sanitizer"]
        TP["Types"]
    end

    subgraph Core
        BT["Batcher"]
        GD["Guard"]
        BR["Bridge"]
        TR["Transport interface"]
    end

    subgraph Networking
        PK["Packet"]
        GR["Group"]
        CH["Channel"]
        AU["Audience"]
    end

    subgraph Transport["Wire"]
        RE["RemoteEvent"]
        URE["UnreliableRemoteEvent"]
        CRE["Channel RemoteEvent"]
        CURE["Channel UnreliableRemoteEvent"]
    end

    DP --> PK
    DG --> GR
    DC --> CH
    GR -->|"current members"| PK

    PK -->|"calculateSize(schema, data)"| SR
    ST -->|"compile nested"| SC
    SR --> SC
    SR --> SN
    SC --> TP
    TP --> SN

    PK -->|"allocate stream slot"| BT
    PK -->|"encodeInto(buffer, offset)"| SR
    PK -->|"fanout helper"| AU
    AU -->|"allocate per player"| BT

    BT -->|"flush, group, delta"| BR
    TR -.->|"optional injection"| BR

    CH -->|"mounted flush"| BR

    BR -->|"default transport"| RE
    BR -->|"default transport"| URE
    BR -->|"channel adapter"| CRE
    BR -->|"channel adapter"| CURE

    RE -->|"incoming payload"| GD
    URE -->|"incoming payload"| GD
    GD -->|"consume(player)"| PK

    CRE -->|"incoming buffer"| CH
    CURE -->|"incoming buffer"| CH

    SN -.->|"bounds + float checks"| SR
    SN -.->|"float checks"| TP
```

For a detailed step-by-step walkthrough of a packet's lifecycle, see the [Architecture Guide](docs/guide/architecture.md).

# Usage

## Installation

Add Satset to your `wally.toml`:

```toml
satset = "protheeuz/satset@0.7.0"
```

Then run `wally install`.

## Initialization

Satset must be started once on both the **Server** and **Client** before defining
packets, groups, or channels.

```luau
-- In your main Server/Client entry point
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Satset = require(ReplicatedStorage.Packages.Satset)
 
Satset.start({
    guard = {
        maxTokens = 1000,
        refillRate = 500,
        studioBypass = true,
    },
    batching = {
        reliableThreshold = 0, -- Commit reliable traffic at the frame flush
        unreliableThreshold = 900, -- Keep UnreliableRemoteEvent payloads small
        maxPacketsPerFrame = 0, -- No per-frame send cap
    }
})
```

## Packets (Stateless Events)

Packets are for "fire-and-forget" events like combat hits, chat messages, or UI triggers.

**Shared Definition:**

```luau
-- ReplicatedStorage/Networking/Packets.luau
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Satset = require(ReplicatedStorage.Packages.Satset)
local Types = Satset.Types
 
return {
    Damage = Satset.definePacket({
        name = "Damage",
        schema = {
            targetId = Types.u32,
            amount = Types.u16,
            critical = Types.bool
        },
        reliable = true
    })
}
```

**Server Usage:**

```luau
local Satset = require(game:GetService("ReplicatedStorage").Packages.Satset)
local Packets = require(path.to.Shared.Packets)
 
-- Sending to specific client
Packets.Damage:fireClient(player, { targetId = 123, amount = 50, critical = true })

-- One encode, then fanout through each member's packet stream
local RedTeam = Satset.defineGroup("RedTeam")
RedTeam:add(player)
Packets.Damage:fireGroup(RedTeam, { targetId = 123, amount = 50, critical = true })
 
-- Listening to client events
Packets.Damage:listenServer(function(player, data)
    print(player.Name .. " dealt " .. data.amount .. " damage!")
end)
```

**Client Usage:**

```luau
local Packets = require(path.to.Shared.Packets)
 
-- Sending to server
Packets.Damage:fireServer({ targetId = 456, amount = 25, critical = false })
 
-- Listening to server events
Packets.Damage:listen(function(data)
    print("Took " .. data.amount .. " damage!")
end)
```

## Channels (Stateful Sync)

Channels are for data that has state, such as health or positions. The first flush sends a full keyframe. Later flushes send only fields marked by the dirty bitmask.

**Shared Definition:**

```luau
-- ReplicatedStorage/Networking/Channels.luau
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Satset = require(ReplicatedStorage.Packages.Satset)
local Types = Satset.Types
 
return {
    PlayerState = Satset.defineChannel({
        name = "PlayerState",
        schema = {
            health = Types.u8,
            position = Types.Vector3Quantized(2048)
        },
        unreliable = true,
        resyncInterval = 5 -- Periodic keyframe after dropped unreliable updates
    })
}
```

**Server Usage:**

```luau
local Channels = require(path.to.Shared.Channels)
 
-- Create state for a player
local entity = Channels.PlayerState:create(player.UserId, {
    health = 100,
    position = Vector3.new(0, 5, 0)
})
 
-- Only changed fields are sent on the next flush
entity:set("health", 85) 
```

**Client Usage:**

```luau
local Channels = require(path.to.Shared.Channels)
 
Channels.PlayerState:subscribe(function(entityId, state)
    print("Entity", entityId, "updated. Health:", state.health)
end)
```

# License

Satset is distributed under the terms of the [MIT License](LICENSE).

When Satset is integrated into external projects, we ask that you honor the license agreement and include Satset attribution into the user-facing product documentation.
