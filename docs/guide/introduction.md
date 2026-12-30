# Introduction

**Satset** is a buffer-backed networking library for Roblox. It provides stateless packets, server-owned packet groups, stateful channels, schema-based serialization, and server-side rate limiting.

## Why Satset?

Roblox's native `RemoteEvent` system can become expensive for high-frequency data such as character positions or combat state. Satset handles this with:

- **Buffer-backed serialization**: Uses Luau `buffer` for compact binary payloads.
- **Automatic batching**: Queues packet fires and commits them during `PostSimulation`.
- **Stateful channels**: Syncs state changes through bitmask-based dirty fields and periodic keyframes.
- **Server-owned groups**: Sends one packet payload to an explicit set of players.
- **Replaceable packet transport**: Keeps Roblox remotes as the default while allowing tests to inject a small transport implementation.
- **Guard and sanitization**: Applies server-side token buckets, buffer bounds checks, and float sanitization.
- **Plain Luau API**: Works without a code generation step.

## Terminology

Satset separates the user call from what crosses the wire.

- **Event**. The user-facing action of calling `:fireServer`, `:fireClient`, `:fireAllClients`, `:fireAllExcept`, or `:fireGroup` on a packet. Listeners receive decoded events.
- **Message**. One encoded binary payload unit produced by the runtime from an event, or one channel state delta update.
- **Batch**. The committed Luau `buffer` sent in one transport call during `PostSimulation`. A batch holds one or more messages, with optional run grouping and reliable delta or transpose encoding.

## "Sat set, sampai."

The name comes from Indonesian slang for doing something quickly. Satset aims to reduce per-event overhead while keeping the API direct.
