# Channels

Channels are Satset's state sync path. A packet represents an event. A channel represents the current state of an object. For dynamic, server-owned player audiences that receive multiple event types, use a [Group](../api/group.md) with `Packet:fireGroup`.

## Delta Compression

Channels send a full keyframe first. After that, `:set()` compares the encoded field bytes against the current entity buffer and skips unchanged writes (including quantized `f16` ties and identical `NaN` bit patterns). Changed fields mark a 32-bit dirty bitmask, and each flush packs records into one reliable buffer per frame and splits unreliable buffers into chunks capped at 900 bytes (unless a single entity record exceeds 900 bytes). Periodic keyframes reset drift after dropped unreliable updates.

Clients validate every record and field mask in a received batch before mutating any entity state or invoking callbacks. If any record is truncated, references an unknown channel, sets an unknown field bit, or leaves trailing bytes, the whole batch is dropped.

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

Calling `entity:destroy()` on a synced entity sends a 9-byte reliable removal message (`mask == 0`) on the next flush, even when the channel uses `unreliable = true`. Clients delete the stored entity buffer before invoking `:onRemoved()` listeners.

> [!NOTE]
> Channels write server-side state into a buffer and mark a bitmask. Client subscribers still receive a normal table, because that is the public API boundary.

## Transport

Channel sync does not share the packet remotes. Pass `channelTransport` to `Satset.start()` (or call `Channel.mount()` before `Satset.start()`) to mount a custom adapter without creating Roblox channel remotes. Passing both `transport` and `channelTransport` skips `ReplicatedStorage` entirely.

When `channelTransport` is omitted and no earlier mount exists, `Satset.start()` creates or awaits Bridge's two dedicated channel remotes (`__SatsetChannelReliable` and `__SatsetChannelUnreliable`) and mounts them through `Bridge.channelTransport()`.

- The server installs its flush step on `PostSimulation`, after the packet flush, so the two steps run within one simulation step.
- The client subscribes to both channel remotes and drops payloads that are not buffers before they reach the decoder.

`mount()` is idempotent, so the first mount stays.

## Constraints

- **Fixed-size only**: Channels do not support variable-length types like strings or arrays.
- **32 field limit**: A single channel can have at most 32 fields because dirty tracking uses one 32-bit mask.
