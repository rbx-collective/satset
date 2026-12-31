# Architecture

This document describes Satset's internal data flow. It follows packets and channels from the public API call through serialization, batching, transport, validation, and dispatch.

For a high-level overview, see the [data flow diagram in the README](../../README.md#architecture).

## Terminology

Satset uses three distinct terms across this document.

- **Event**. The user-facing action of calling `:fireServer`, `:fireClient`, `:fireAllClients`, `:fireAllExcept`, or `:fireGroup` on a packet. Listeners receive decoded events.
- **Message**. One encoded binary payload unit produced by the runtime from an event, or one channel state delta update.
- **Batch**. The committed Luau `buffer` sent in one transport call during `PostSimulation`. A batch holds one or more messages, with optional run grouping and reliable delta or transpose encoding.

## Module Overview

Satset is organized into four layers:

| Layer | Modules | Responsibility |
| :--- | :--- | :--- |
| **Networking** | `Packet`, `Group`, `Channel`, `Audience` | Public-facing API. Handles definitions, dispatch, listener registration, and fanout walking. |
| **Serialization** | `SchemaCompiler`, `Serializer`, `Sanitizer`, `Types` | Converts Luau tables into flat binary buffers and back. |
| **Core** | `Batcher`, `Guard`, `Bridge`, `Connection`, `Transport` | Frame-level batching, rate limiting, listener wiring, and packet transport. |
| **Transport** | `RemoteEvent`, `UnreliableRemoteEvent` | Roblox-native wire protocol. |

`Bridge` uses Roblox remotes by default. Tests may pass a packet transport to
`Satset.start({ transport = mock })`. The transport boundary carries committed
buffers only; serialization and batching stay inside Satset.

`Connection` owns listener handles for packets and channels. A disconnect that
happens while a dispatch walk is running is recorded and cleaned up after the
walk finishes, so mid-disconnect listeners never fire half-removed state.

## Packet Lifecycle (Stateless)

The following diagram traces a single reliable `fireServer()` event from the client to the server.

```mermaid
sequenceDiagram
    participant Dev as Developer
    participant PK as Packet
    participant SC as SchemaCompiler
    participant SR as Serializer
    participant BT as Batcher
    participant BR as Bridge
    participant RE as RemoteEvent
    participant GD as Guard
    participant SN as Sanitizer

    Dev->>PK: fireServer(data)
    PK->>SR: calculateSize(compiledSchema, data)
    SR->>SC: uses field order and offsets
    PK->>BT: allocateForServer(packetId, size, reliable)
    BT-->>PK: buffer, offset
    PK->>SR: encodeInto(compiledSchema, data, buffer, offset)

    Note over BT: PostSimulation fires once per frame

    BT->>BT: commitStream(queue)
    BT->>BT: compact repeated packet-id message runs
    BT->>BT: choose raw, XOR, byte-sub, or transposed delta
    Note right of BT: Wire: [u16 count+flags][message...] or [run marker, id, count, messages...]
    BT->>BR: sendToServer(true, batchBuffer)
    BR->>RE: FireServer(batchBuffer)

    Note over RE: Crosses the network boundary

    RE->>BT: OnServerEvent(player, batchBuffer)
    BT->>BT: decode reliable delta
    BT->>GD: decoded batchBuffer
    GD->>GD: consume(player) once per batch via token bucket
    alt Token available
        GD->>PK: _dispatch(batchBuffer, player)
        PK->>BT: processBatch(batchBuffer, player, _dispatchSingle, _dispatchRun)
        loop For each message or grouped run
            BT->>PK: _dispatchSingle(...) or _dispatchRun(...)
            PK->>SR: decode (pcall unless decodeSafe)
            SR->>SN: inline bounds checks and float sanitization
            SR-->>PK: decoded event table
            PK->>Dev: listener(data, sender) or listenServer(player, data) via pcall
            Note over PK: event table constructed only if listeners exist
        end
    else Token exhausted
        GD--xPK: batch dropped silently
    end
```

## Group Fanout

`Packet:fireGroup` resolves the current server-owned membership, encodes the
event into one message in the first player's stream, and copies those message
bytes into the remaining member streams. It does not infer audiences from
previous sends. The first-target choice and the per-player copies belong to
the `Audience` module, which the other fanout entry points on Packet share.

Each member still uses the normal per-player queue. This keeps reliable delta
history and unreliable sequence tracking separate for every player.

### Wire Format (Reliable Batch)

The reliable batch header stores a 12-bit message or run count plus four flags in the high bits:

- `0x1000`. Delta bytes use modular byte subtraction (`(cur - prev) & 0xFF`) instead of XOR.
- `0x2000`. The run's delta bytes are transposed, and the run bytes carry the shape.
- `0x4000`. The batch is tracked for reliable delta state.
- `0x8000`. The payload after the header is delta data.
- `0x0FFF`. Count mask (4,095 top-level items per batch; the 5-byte long run wire header supports up to 65,535 messages, while the sender splits streams at 4,095 queued messages before compaction).

```luau
[u16 packetCountAndFlags]
  [u8 packetId][u16 payloadSize][...payload bytes] (Variable-size message)
  [u8 packetId][...payload bytes] (Fixed-size message - size header omitted)
  ...
```

When a reliable batch contains repeated messages with the same packet id, Satset can compact that run. Runs up to 255 messages use a three-byte header:

```luau
[u8 0][u8 packetId][u8 runCount][payload][payload]...
```

Longer runs use a five-byte header:

```luau
[u8 0][u8 0][u8 packetId][u16 runCount][payload][payload]...
```

Packet id `0` is reserved internally. When `debugGcEnabled` is off, `Packet._dispatchRun` handles both fixed-size and variable-size runs and returns `(nextCursor, decodedBytes)` to the batcher.

Direct same-size batches keep per-peer history. General payloads use modular byte subtraction and transpose single-run uniform-width batches (`>= 16` rows, `>= 512` bytes, width `>= 2`) whenever the batch changed. Bitpacked payloads stay on XOR so single-bit flips do not borrow across adjacent bits, transposing when zero bytes reach at least 25% of the transposed region. Text payloads use XOR at `>= 97.5%` zero bytes, use transposed byte subtraction when uniform-width runs (`>= 16` rows, `>= 512` bytes, width `>= 4`) show repeated vertical byte deltas across adjacent rows, and stay raw otherwise. Broadcast reliable batches stay raw because they do not have one receiver history.

### Wire Format (Unreliable Batch)

Unreliable batches include a sequence number for stale batch detection. If the batch exceeds 900 bytes, Satset commits the current stream and starts a new batch with its own sequence number.

```luau
[u16 sequenceNumber][u16 messageCount]
  [u8 packetId][u16 payloadSize][...payload bytes] (Variable-size message)
  [u8 packetId][...payload bytes] (Fixed-size message)
  ...
```

## Channel Lifecycle (Stateful)

Channels handle state sync for fixed-size schemas. A channel writes entity state into a buffer, marks changed fields in a 32-bit bitmask, and sends the dirty bytes during `PostSimulation`. The flush leaves the channel through the mounted transport: Bridge creates the two dedicated channel remotes during init and hands them out as an adapter, and `Satset.start()` calls `Channel.mount(Bridge.channelTransport())` after the batcher is ready.

```mermaid
sequenceDiagram
    participant Dev as Developer
    participant CH as Channel
    participant SC as SchemaCompiler
    participant SB as StateBuffer
    participant BM as Bitmask
    participant BR as Bridge
    participant URE as UnreliableRemoteEvent
    participant Client as Client Subscriber

    Dev->>CH: entity:set("health", 85)
    CH->>SC: lookup fieldDef by name
    SC-->>CH: field offset=2, index=1
    CH->>SB: write u16 at offset 2
    CH->>BM: dirtyMask = bor(mask, lshift(1, 1))

    Note over CH: PostSimulation fires once per frame

    CH->>CH: _flush()
    alt dirty entities exist
        CH->>CH: write section (keyframe, delta, or destroy)
        Note right of CH: Wire: [0xFF][u8 channelId][u8 flags][u32 batchSeq][u16 count][delta-varint IDs][payload]
        CH->>BR: payload buffer
        Note over CH,BR: flush runs through the mounted channel adapter
        BR->>URE: FireAllClients(sectionBuffer)
    else no dirty entities
        Note right of CH: No changes, nothing sent
    end

    Note over URE: Crosses the network boundary

    URE->>Client: OnClientEvent(sectionBuffer)
    Client->>CH: _applyUpdate(sectionBuffer)
    CH->>CH: validate entire batch (pass 1)
    alt KIND_KEYFRAME (1)
        CH->>SB: copy or untranspose full state
    else KIND_DELTA (2)
        CH->>SB: patch columns (with optional sub-delta add and untranspose)
    else KIND_DESTROY (0)
        CH->>SB: delete entity buffer and record tombstone seq on unreliable lanes
    end
    CH->>Dev: subscriber(entityId, reconstructedState)
```

### Wire Format (Channel Section)

```luau
[u8 0xFF][u8 channelId][u8 flags][u32 batchSeq][u16 count][delta-varint IDs][section body]
```

`flags` holds the section kind in bits 0..1 (`0` destroy, `1` keyframe, `2` delta), `FLAG_SUB_DELTA` (`0x04`) for reliable wrapping byte-sub deltas, and `FLAG_TRANSPOSED` (`0x08`) when keyframes (`stateSize > 1`) or multi-byte delta columns have at least 8 rows. `batchSeq` is a channel-wide wrapping `u32` sequence number. Clients reject older or duplicate updates and skip delta rows for entities that have not received an initial keyframe yet, without discarding valid rows in the same section. Clients also keep decoding legacy 11-byte per-entity frames (`[u8 channelId][u32 entityId][u16 seq][u32 mask]`) while the entity's last sequence fits in `u16`.

### Resync Mechanism

Channels periodically send a full keyframe to prevent client-side state drift caused by dropped unreliable packets. The default interval is 5 seconds, configurable via `resyncInterval` in the channel definition. During a resync frame, all entities in the channel receive a full state payload regardless of their dirty mask.

## Validation Pipeline

Satset validates incoming data before it reaches a game listener:

1. **Out-of-bounds shielding**. Packet decoding runs inside a protected call unless the schema is marked `decodeSafe` (built-in non-throwing types with inline bounds checks). If a payload forces a read past the end of the buffer, decoding fails cleanly and Satset drops the malformed message.
2. **Allocation caps**. Variable-length types such as arrays, strings, and maps cap allocations against the remaining bytes in the buffer.
3. **Float sanitization**. Floating-point types (`f16`, `f32`, `f64`, `Vector2`, `Vector3`, `Vector3F16`, and `CFrame` positions) clamp `NaN` and `±Infinity` to `0` through `Types` and `Sanitizer.sanitizeFloat`.
4. **Inline schema bounds checks**. Compiled schema decoders and `Serializer` check remaining bytes before reading fixed-size fields.

## Batching

Satset's batching engine is configured through the `batching` table in `Satset.start()`.

### Runtime Defaults

The current default commits reliable traffic at the frame flush. It does not split reliable traffic by size unless you opt into a positive `reliableThreshold`.

```luau
batching = {
    reliableThreshold = 0, -- Commit reliable traffic at frame flush
    unreliableThreshold = 900, -- Split unreliable traffic around the safe payload size
    maxPacketsPerFrame = 0, -- No per-frame send cap
}
```

`maxPacketsPerFrame` caps how many committed batches each queue can send in one frame. A value of `0` means no cap. The benchmark uses the defaults above.
