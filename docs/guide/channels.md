# Channels

Channels are Satset's state sync path. A packet represents an event. A channel represents the current state of an object. For dynamic, server-owned player audiences that receive multiple event types, use a [Group](../api/group.md) with `Packet:fireGroup`.

## Delta Compression

Channels send a full keyframe first. After that, `:set()` compares the encoded field bytes against the current entity buffer and skips unchanged writes (including quantized `f16` ties and identical `NaN` bit patterns). Changed fields mark a 32-bit dirty bitmask.

On global-only non-resync frames, each flush scans only dirty entities. On resync frames or channels with scoped entities, it walks live entities in that channel. Updates pack into columnar sections with a `0xFF` tag, a 9-byte header, sorted delta-varint entity IDs, field masks, and optional presence bitmaps. Keyframes with `stateSize > 1` and delta columns wider than 1 byte transpose by byte plane when they have 8 or more rows, on both reliable and unreliable lanes. Reliable channels encode deltas with wrapping byte subtraction against each entity's last flushed bytes (`prevSentBuffer`), so late-join snapshots stay consistent with pending deltas. Unreliable sections split at 900 bytes unless a single entity record exceeds 900 bytes, and periodic keyframes reset drift after dropped unreliable updates.

Clients validate every section and legacy 11-byte record before mutating any entity state or invoking callbacks. If any section is truncated, references an unknown channel, sets reserved flags, sets `FLAG_SUB_DELTA` on an unreliable channel, encodes overlong varints or non-zero bitmap padding, leaves ghost rows with zero fields, or leaves trailing bytes, the whole batch is dropped.

Each section uses a 9-byte header (`tag: u8 = 0xFF`, `channelId: u8`, `flags: u8`, `batchSeq: u32`, `count: u16`) with a channel-wide wrapping `u32` sequence. Clients still decode legacy 11-byte per-entity frames (`channelId`, `entityId`, `seq: u16`, `mask: u32`) while the entity's last sequence fits in `u16`; once a section `batchSeq` passes `0xFFFF`, legacy frames for that entity are dropped so sequence numbers cannot regress. Clients drop duplicate or older updates and skip delta records for entities that have not received an initial keyframe yet, without discarding other valid entries in the same section. Unreliable channels retain a bounded ring of `512` destroyed entity sequences on clients so delayed packets cannot resurrect removed entities.

## Late-Join Hydration

After a client mounts a channel transport and defines at least one channel, Satset schedules a one-time ready signal with `task.defer` through `transport.sendChannelReady()` (`Bridge.channelTransport()` rides `__SatsetChannelReliable`). The server responds once per player (until `Players.PlayerRemoving` clears it) with one reliable keyframe snapshot per non-empty channel. Define startup channels synchronously before yielding so they are registered before the deferred ready signal fires. Custom headless transports can trigger the same path explicitly with `Channel.requestSync()` on the client or `Channel.syncPlayer(player)` on the server.

## Visibility Scoping

By default, channels replicate every entity globally. To restrict replication to a subset of players, pass a `Group` in `config.group`, pass a `Group` or connected `Player` as the third argument to `channel:create(entityId, initialData, target)`, or switch live entities with `entity:setAudience(target)`.

- **Entering a scope.** New viewers of a `Group` or `Player` scope receive a reliable full keyframe on the next flush.
- **Leaving a scope.** Departed viewers receive a reliable destroy section (`kind = 0`) on the next flush, including after `Group:remove()` and `Group:destroy()`.
- **Global and scoped changes.** Moving a globally synced entity to a `Group` or `Player` sends destroy records to non-members; moving it back with `entity:setAudience(nil)` resets to `config.group` (or global broadcast on the channel's configured lane when `config.group` is unset).
- **Late-join hydration.** `Channel.syncPlayer(player)` sends only entities that are synced and currently visible to `player`.
- **Single-send batching.** Per-player scoped updates pack into one reliable buffer per frame and chunk unreliable updates at 900 bytes per player. When a player receives both entering keyframes (reliable) and unreliable deltas in the same frame, those flush as one reliable buffer plus unreliable chunk(s).
- **Missing targeted transport.** Custom adapters that omit `sendChannelToClient` warn once and drop scoped sends instead of broadcasting them.

## Definition

```luau
local Satset = require(game:GetService("ReplicatedStorage").Packages.Satset)
local Types = Satset.Types

local PlayerState = Satset.defineChannel({
    name = "PlayerState",
    schema = {
        health = Types.u8,
        mana = Types.u8,
        level = Types.u16,
    },
    unreliable = true,
    resyncInterval = 5
})
```

## Updating State (Server)

```luau
-- Create state for a player
local entity = PlayerState:create(player.UserId, {
    health = 100,
    mana = 50,
})

-- The next flush sends only the 1-byte health field
entity:set("health", 95)
```

## Reading State (Client)

```luau
PlayerState:subscribe(function(entityId, state)
    print("Entity " .. entityId .. " health: " .. state.health)
end)

PlayerState:onRemoved(function(entityId)
    print("Entity " .. entityId .. " removed")
end)
```

Calling `entity:destroy()` on a synced entity sends a reliable destroy section (`0xFF` tag, 9-byte header, delta-varint IDs, `kind = 0`) on the next flush, even when the channel uses `unreliable = true`. Clients delete the stored entity buffer before invoking `:onRemoved()` listeners.

> [!NOTE]
> Channels write server-side state into a buffer and mark a bitmask. Client subscribers still receive a normal table, because that is the public API boundary.

## Transport

Channel sync does not share the packet remotes. Pass `channelTransport` to `Satset.start()` (or call `Channel.mount()` before `Satset.start()`) to mount a custom adapter without creating Roblox channel remotes. Passing both `transport` and `channelTransport` skips `ReplicatedStorage` entirely.

When `channelTransport` is omitted and no earlier mount exists, `Satset.start()` creates or awaits Bridge's two dedicated channel remotes (`__SatsetChannelReliable` and `__SatsetChannelUnreliable`) and mounts them through `Bridge.channelTransport()`.

- The server installs its flush step on `PostSimulation`, after the packet flush, so the two steps run within one simulation step.
- The client subscribes to both channel remotes and drops payloads that are not buffers before they reach the decoder.

`mount()` is idempotent, so the first mount stays.

## Constraints

- **Fixed-size only.** Channels do not support variable-length types like strings or arrays.
- **32 field limit.** A single channel can have at most 32 fields because dirty tracking uses one 32-bit mask.
- **254 channel limit.** Channel ID `0xFF` is reserved as the section tag, so at most 254 channels can be defined.
- **Entity ID range.** `entityId` must be an integer in `[0, 4294967295]`.
