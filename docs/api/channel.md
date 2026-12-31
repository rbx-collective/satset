# Channel API

Objects returned by `Satset.defineChannel`. Channels sync fixed-size state through keyframes and dirty-field updates.

## Configuration

```luau
type ChannelConfig = {
    name: string,
    schema: { [string]: any },
    unreliable: boolean?, -- Use UnreliableRemoteEvent (default: true)
    resyncInterval: number?, -- Seconds between full keyframes (default: 5)
}
```

> [!IMPORTANT]
> Channels only support **fixed-size types**. Satset pre-computes field offsets and writes updates into the entity buffer.
> There is a limit of **32 fields** per channel because dirty tracking uses a 32-bit bitmask.

## Methods (Channel Object)

### `:create(entityId: number, initialData: table?): Entity`

**Server Only.** Creates a stateful entity instance. The first flush sends a full keyframe.

- **entityId**: A unique identifier for the entity (e.g., `player.UserId` or a GUID).
- **initialData**: Optional initial state.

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

### `:destroy()`

Marks the entity dead and stops syncing it. If the entity was already flushed to clients, the next flush packs an 11-byte reliable destroy record (`mask == 0`) that deletes client state and notifies `:onRemoved()` listeners. Calling `:destroy()` again or calling `:set()` on a destroyed handle does nothing.

## Module Functions

### `Channel.syncPlayer(player)`

**Server Only.** Packs one reliable snapshot buffer per non-empty channel containing every alive, synced entity and sends each through `transport.sendChannelToClient(true, player, payload)`. Each record carries the entity's latest `u16` sequence number. Returns immediately if `player` is `nil` or a disconnected `Instance`.

### `Channel.requestSync()`

**Client Only.** Sends the one-time ready signal over `transport.sendChannelReady()` so the server hydrates this client. When `task.defer` is available, Satset schedules this automatically after mounting and defining a channel.

### `Channel.removePlayer(player)`

**Server Only.** Clears a player's hydration flag so future rejoin state does not leak. `Satset.start()` calls this automatically on `Players.PlayerRemoving`.

## ChannelTransport

Adapters passed to `Channel.mount()` or `Satset.start({ channelTransport = ... })` require `sendChannel` and `onChannel`. Three optional hooks power late-join hydration:

- `sendChannelToClient?(reliable: boolean, player: Player, payload: buffer)`
- `sendChannelReady?()`
- `onChannelReady?(callback: (player: Player) -> ()): Connection`

`Bridge.channelTransport()` implements all five over `__SatsetChannelReliable` and `__SatsetChannelUnreliable` without adding new remotes.
