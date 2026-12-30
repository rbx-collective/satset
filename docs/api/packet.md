# Packet API

Objects returned by `Satset.definePacket`. Calling a `:fire*` method triggers one event. Satset encodes that event into a binary message and queues it in the frame batch. See [Terminology](../guide/introduction.md#terminology) for the full breakdown.

## Methods

### `:fireServer(data: table)`

**Client Only.** Fires an event toward the server. Satset encodes it into a message and sends the batch during `PostSimulation`.

### `:fireClient(player: Player, data: table)`

**Server Only.** Fires an event for a specific player by queueing a message in that player's batch. Disconnected `Player` instances whose `Parent` is no longer `Players` are dropped silently before stream allocation so late sends do not recreate per-player streams. Non-`Player` instances and non-table values throw an error (plain tables pass through for Lune test mocks).

### `:fireAllClients(data: table)`

**Server Only.** Fires an event for all connected players. An empty server does nothing.

Reliable messages share one broadcast batch. Unreliable events are encoded into one message, then copied into each player's stream with `buffer.copy` so per-player unreliable sequence numbers stay independent.

### `:fireAllExcept(exceptPlayer: Player, data: table)`

**Server Only.** Fires an event for all players except the specified player. Encodes the event into one message and copies its raw bytes into each recipient's stream buffer.

### `:fireGroup(group: Group, data: table)`

**Server Only.** Fires an event for every current member of a server-owned [Group](./group.md). Encodes the event into one message and copies its bytes into each member's stream buffer. An empty group does nothing. A destroyed group is rejected.

### `:listen(callback: (data: table, sender: Player?) -> ()): Connection`

Registers a listener for decoded events on the packet. Returns a `Connection` with `:Disconnect()` and `:disconnect()` methods. Listener calls are wrapped in `pcall`. Errors are reported through `warn`.

- **data**. The decoded event payload.
- **sender**. The player who sent the batch (Server only).

### `:listenServer(callback: (player: Player, data: table) -> ()): Connection`

**Server Only.** Registers a listener with Roblox's server argument order. Returns a `Connection` with `:Disconnect()` and `:disconnect()` methods.

- **player**. The player who sent the batch.
- **data**. The decoded event payload.
