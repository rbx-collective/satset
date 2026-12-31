# Satset API

The main entry point for the library.

## Functions

### `Satset.start(config: SatsetConfig?)`

Starts the networking engine. Call it once on both server and client before defining packets, groups, or channels. Later calls are ignored with a warning.

- **config**: Optional configuration object.
  - **guard**: Guard configuration (see [Guard API](./guard.md)).
  - **batching**: Batching behavior.
    - **reliableThreshold**: (number) Size in bytes before a reliable stream is committed and a new stream begins. Default is `0`, which commits reliable traffic at the frame flush.
    - **unreliableThreshold**: (number) Size in bytes before an unreliable stream is committed and a new stream begins. Default is `900`.
    - **maxPacketsPerFrame**: (number) Maximum committed batches sent per frame for each queue. Default is `0` (no cap).
  - **transport**: Optional packet transport implementing `sendToServer`, `sendToClient`, `sendToAllClients`, `onServer`, and `onClient`. Skips creating or awaiting Roblox packet remotes.
  - **channelTransport**: Optional channel transport implementing `sendChannel` and `onChannel`, plus optional `sendChannelToClient`, `sendChannelReady`, and `onChannelReady` hooks for late-join hydration and visibility scoping. Passing both `transport` and `channelTransport` (or calling `Channel.mount()` before `Satset.start()`) runs Satset without touching `ReplicatedStorage` or creating Roblox remotes.

### `Satset.definePacket(config: PacketConfig): Packet`

Defines a new stateless packet. Calling a `:fire*` method triggers an event that the runtime encodes as a binary message and batches once per frame. Returns a `Packet` object with `fireServer`, `fireClient`, `fireAllClients`, `fireAllExcept`, `fireGroup`, `listen`, and `listenServer` methods.

### `Satset.defineGroup(name: string): Group`

**Server Only.** Creates an explicit packet audience. The server owns
membership through `add`, `remove`, and `destroy`.

See the [Group API](./group.md).

### `Satset.defineChannel(config: ChannelConfig): Channel`

Defines a new stateful channel.

### `Satset.struct(schema: { [string]: Type }): Type`

Wraps a schema table into a reusable `Type` object. This enables nested struct support inside packets and channels.

```luau
local Types = Satset.Types

local PlayerInfo = Satset.struct({
    name = Types.string,
    level = Types.u16,
})

local PartyPacket = Satset.definePacket({
    name = "Party",
    schema = {
        leader = PlayerInfo,
        members = Types.array(PlayerInfo),
    }
})
```

## Properties

### `Satset.Version`

The version string embedded in the installed package.

### `Satset.Types`

Reference to the [Types module](./types.md).

## Performance Context

Startup and packet definitions are O(1) operations. Reliable traffic uses frame batching, run grouping for repeated packet ids, and adaptive same-size delta encoding for direct reliable batches. The [Benchmarks Report](../../benchmarks/Benchmarks.md) separates repeated static payloads from moving payloads and includes bandwidth, GC, wire shape, duration, and drain data.

## Related Guides

- [Introduction and Terminology](../guide/introduction.md#terminology)
- [Getting Started](../guide/getting-started.md)
- [Installation Guide](../guide/installation.md)
- [Group API](./group.md)
