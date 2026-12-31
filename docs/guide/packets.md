# Packets

Packets are Satset's stateless event path. Firing a packet triggers an event. Satset encodes that event into a binary message and queues it into the frame batch. On arrival, the receiver decodes each message and passes the table to matching listeners.

## Automatic Batching

When you call `:fireServer()` or `:fireClient()`, Satset encodes the event into a message and queues it instead of sending it immediately. During `PostSimulation`, each queue is committed to one or more batches and sent through the matching remote.

Reliable traffic is committed at the frame flush by default. Direct reliable batches also get two wire-format passes before send:

- runs of repeated same-packet messages share one packet id and one run count;
- same-size batches are compared with the previous batch for that peer;
- general payloads use modular byte subtraction (`SUB`) and transpose uniform-width runs when bytes change;
- bitpacked payloads stay on XOR and transpose when zero bytes dominate;
- text payloads use XOR when nearly identical, transposed byte subtraction when adjacent rows share repeating byte deltas, and stay raw otherwise.

Unreliable batches still split at 900 bytes by default. Fixed-size packet schemas omit per-message payload-size headers.

## Reliability

By default, packets are **reliable**. You can make a packet **unreliable** by setting the `reliable` flag:

```lua
local PositionUpdate = Satset.definePacket({
    name = "PositionUpdate",
    schema = {
        pos = Types.Vector3,
    },
    reliable = false, -- Use UnreliableRemoteEvent
})
```

## Schemas

Packets require a schema to pack and unpack data. Satset's `Types` module provides:

- **Primitives**: `u8`, `u16`, `u32`, `i8`, `i16`, `i32`, `f32`, `f64`, `bool`, `u4`.
- **Composites**: `array(type)`, `optional(type)`, `map(keyType, valType)`, `enum(values)`.
- **Roblox**: `Vector3`, `Vector2`, `Color3`, `CFrame`.
- **Compact forms**: `Vector3Quantized`, `Vector2Quantized`, `CFrame` (18-byte compressed).

Check the [Types API](../api/types.md) for more details.
