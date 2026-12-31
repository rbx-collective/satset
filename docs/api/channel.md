# Channel API

Objects returned by `Satset.defineChannel`. Channels sync fixed-size state through keyframes and dirty-field updates.

## Configuration

```luau
type ChannelConfig = {
    name: string,
    schema: { [string]: any },
    unreliable: boolean?, -- Use UnreliableRemoteEvent (default: true)
    resyncInterval: number?, -- Seconds between full keyframes (default: 5)
    group: Group?, -- Optional default audience for created entities (server only)
}
```

> [!IMPORTANT]
> Channels only support **fixed-size types**. Satset pre-computes field offsets and writes updates into the entity buffer.
> There is a limit of **32 fields** per channel because dirty tracking uses a 32-bit bitmask.

## Methods (Channel Object)

### `:create(entityId: number, initialData: table?, target: (Group | Player)?): Entity`

**Server Only.** Creates a stateful entity instance. The first flush sends a full keyframe.

- **entityId.** Unique integer identifier in `[0, 4294967295]` (for example, `player.UserId` or a numeric ID). Invalid values error before mutating existing entities.
- **initialData.** Optional initial state.
- **target.** Optional `Group` or connected `Player` audience. When omitted, the entity uses `config.group` if set, otherwise broadcasts globally. Passing a disconnected `Player` instance creates a silent empty scope; passing a destroyed `Group` (or omitting `target` after `config.group` was destroyed) or an invalid type errors before modifying existing entities.

### `:subscribe(callback: (entityId: number, state: table) -> ()): Connection`

**Client Only.** Registers a listener for state updates. Returns a `Connection` with `:Disconnect()` and `:disconnect()` methods. Subscribers are wrapped in `pcall`.

### `:onRemoved(callback: (entityId: number) -> ()): Connection`

**Client Only.** Registers a listener that runs when a server destroy message deletes a known entity from client state. Returns a `Connection` with `:Disconnect()` and `:disconnect()` methods. Listeners are wrapped in `pcall`.

## Entity Object

Returned by `:create()`. Represents a single stateful instance on the server.

### `:set(fieldName: string, value: any)`

Updates a field. Writes whose encoded bytes match the current stored bytes are skipped and do not mark the field dirty (including quantized `f16` ties and identical `NaN` bit patterns). Otherwise the next flush sends that field, unless the entity is due for a keyframe.

### `:get(fieldName: string): any`

Returns the current value of a field from the local buffer.

### `:getAll(): table`

Returns a dictionary containing the full current state.

### `:setAudience(target: (Group | Player)?)`

Changes which clients receive this entity starting at the next flush. Leaving clients receive a reliable destroy section (`kind = 0`), clients entering a scoped audience receive a reliable full keyframe, and staying clients keep their state. Passing `nil` resets the entity to `config.group` if configured (erroring if `config.group` was destroyed), or global broadcast on the channel's configured lane (`unreliable` when `unreliable = true`). Passing a destroyed `Group` or invalid type errors; passing a disconnected `Player` enters an empty scope. Calling `:setAudience()` on a destroyed handle does nothing.

### `:destroy()`

Marks the entity dead and stops syncing it. If the entity was already flushed to clients, the next flush packs a reliable destroy section (`0xFF` tag, 9-byte header, delta-varint IDs, `kind = 0`) to every viewer (broadcast once for global entities, or sent per viewer for scoped entities) that deletes client state and notifies `:onRemoved()` listeners. Calling `:destroy()` again or calling `:set()` on a destroyed handle does nothing.

## Module Functions

### `Channel.syncPlayer(player)`

**Server Only.** Packs one reliable snapshot buffer per non-empty channel containing every alive, synced entity visible to `player` (globally flushed, member of the entity's live `Group`, or targeted directly at `player`) and sends each through `transport.sendChannelToClient(true, player, payload)`. Each section carries the channel's latest wrapping `u32` `batchSeq`, and reliable channels snapshot `prevSentBuffer` when present so pending byte-sub deltas stay consistent. Returns immediately if `player` is not a connected `Player` instance (or plain-table mock outside Roblox).

### `Channel.requestSync()`

**Client Only.** Sends the one-time ready signal over `transport.sendChannelReady()` so the server hydrates this client. When `task.defer` is available, Satset schedules this automatically after mounting and defining a channel.

### `Channel.removePlayer(player)`

**Server Only.** Clears a player's hydration state, per-player staging buffers, dirty markers, pending scoped destroy entries, entity viewer entries, and any matching `player` scope so rejoin state and references do not leak. `Satset.start()` calls this automatically on `Players.PlayerRemoving`; standalone `Channel.mount()` callers must call both `Group._removePlayer(player)` and `Channel.removePlayer(player)` on leave.

## ChannelTransport

Adapters passed to `Channel.mount()` or `Satset.start({ channelTransport = ... })` require `sendChannel` and `onChannel`. Three optional hooks power late-join hydration and visibility scoping:

- `sendChannelToClient?(reliable: boolean, player: Player, payload: buffer)`
- `sendChannelReady?()`
- `onChannelReady?(callback: (player: Player) -> ()): Connection`

`Bridge.channelTransport()` implements all five over `__SatsetChannelReliable` and `__SatsetChannelUnreliable` without adding new remotes. If a custom transport omits `sendChannelToClient`, scoped entities warn once and drop rather than falling back to broadcast.
