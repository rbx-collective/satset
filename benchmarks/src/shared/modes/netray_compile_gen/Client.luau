--!strict
--!native
--!optimize 2
--!nolint LocalShadow
--#selene: allow(shadowing)
-- Name: Client
-- Purpose: Generated runtime for client networking
-- Generated-by: NetRay-Compiler
-- Version: 0.2.1

local Types = require(script.Parent.Types)
type u8 = typeof(Types.u8)
type i8 = typeof(Types.i8)
type u16 = typeof(Types.u16)
type i16 = typeof(Types.i16)
type u32 = typeof(Types.u32)
type i32 = typeof(Types.i32)
type f16 = typeof(Types.f16)
type f32 = typeof(Types.f32)
type f64 = typeof(Types.f64)
type NetRoot = typeof(Types.NetClient)
type NetStats = typeof(Types.NetStats)
type Connection = typeof(Types.Connection)
type BenchEntity = typeof(Types.BenchEntity)
type BenchMixed = typeof(Types.BenchMixed)
type Net_Booleans_reliable_ClientApi = typeof(Types.Net_Booleans_reliable_ClientApi)
type Net_Booleans_reliable_ClientEventCallback = typeof(Types.Net_Booleans_reliable_ClientEventCallback)
type Net_Entities_reliable_ClientApi = typeof(Types.Net_Entities_reliable_ClientApi)
type Net_Entities_reliable_ClientEventCallback = typeof(Types.Net_Entities_reliable_ClientEventCallback)
type Net_Vectors_reliable_ClientApi = typeof(Types.Net_Vectors_reliable_ClientApi)
type Net_Vectors_reliable_ClientEventCallback = typeof(Types.Net_Vectors_reliable_ClientEventCallback)
type Net_Strings_reliable_ClientApi = typeof(Types.Net_Strings_reliable_ClientApi)
type Net_Strings_reliable_ClientEventCallback = typeof(Types.Net_Strings_reliable_ClientEventCallback)
type Net_Mixed_reliable_ClientApi = typeof(Types.Net_Mixed_reliable_ClientApi)
type Net_Mixed_reliable_ClientEventCallback = typeof(Types.Net_Mixed_reliable_ClientEventCallback)
type Net_SingleValue_reliable_ClientApi = typeof(Types.Net_SingleValue_reliable_ClientApi)
type Net_SingleValue_reliable_ClientEventCallback = typeof(Types.Net_SingleValue_reliable_ClientEventCallback)

local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Reliable = ReplicatedStorage:WaitForChild("NetRay_RELIABLE") :: RemoteEvent
local Unreliable = ReplicatedStorage:WaitForChild("NetRay_UNRELIABLE") :: UnreliableRemoteEvent
local FunctionRemote = ReplicatedStorage:WaitForChild("NetRay_FUNCTION") :: RemoteFunction

local function WithCount(...)
    return select("#", ...), ...
end

local MAX_BATCH_MESSAGES = math.huge
local DEFAULT_ARENA_CAPACITY = 256
local MaxBatchBytes = math.huge
local MaxUnreliableBytes = 900
local MaxPollingMessages = math.huge
local MaxDecodeWork = math.huge
local LastErrorTime = -math.huge
local function ReportError(message)
    local now = os.clock()
    if now - LastErrorTime >= 1 then LastErrorTime = now; warn(message) end
end
local create = buffer.create
local copy = buffer.copy
local len = buffer.len
local writeu8 = buffer.writeu8
local writeu16 = buffer.writeu16
local function writef16(payload, offset, value)
    local sign = 0
    if value < 0 or (value == 0 and 1 / value < 0) then
        sign = 32768
        value = -value
    end
    if value ~= value then
        writeu16(payload, offset, sign + 32256)
        return
    end
    if value == math.huge then
        writeu16(payload, offset, sign + 31744)
        return
    end
    if value == 0 then
        writeu16(payload, offset, sign)
        return
    end
    local fraction, exponent = math.frexp(value)
    local exp = exponent - 1
    local mant = fraction * 2 - 1
    local halfExp = exp + 15
    local halfMant
    if halfExp <= 0 then
        local scaled = value / (2 ^ -24)
        halfMant = math.floor(scaled)
        local remainder = scaled - halfMant
        if remainder > 0.5 or (remainder == 0.5 and halfMant % 2 ~= 0) then halfMant += 1 end
        writeu16(payload, offset, sign + halfMant)
        return
    end
    if halfExp >= 31 then
        writeu16(payload, offset, sign + 31744)
        return
    end
    local scaled = mant * 1024
    halfMant = math.floor(scaled)
    local remainder = scaled - halfMant
    if remainder > 0.5 or (remainder == 0.5 and halfMant % 2 ~= 0) then halfMant += 1 end
    if halfMant >= 1024 then
        halfMant = 0
        halfExp += 1
        if halfExp >= 31 then
            writeu16(payload, offset, sign + 31744)
            return
        end
    end
    writeu16(payload, offset, sign + halfExp * 1024 + halfMant)
end

local writestring = buffer.writestring
local readu8 = buffer.readu8
local readu16 = buffer.readu16
local readu32 = buffer.readu32

local band = bit32.band
local bor = bit32.bor
local rshift = bit32.rshift
local lshift = bit32.lshift

local ERR_BOUNDS = "E_BOUNDS"
local ERR_SCHEMA = "E_SCHEMA"
local ERR_TAG = "E_TAG"
local ERR_TYPE = "E_TYPE"
local SEGMENT_MARKER_ID = 0

local function VarUIntSize(value)
    if value < 128 then return 1 end
    if value < 16384 then return 2 end
    if value < 2097152 then return 3 end
    if value < 268435456 then return 4 end
    return 5
end

local function WriteVarUInt(payload, offset, value)
    if value < 128 then
        writeu8(payload, offset, value)
        return offset + 1
    end
    if value < 16384 then
        writeu8(payload, offset, bor(band(value, 127), 128))
        writeu8(payload, offset + 1, band(rshift(value, 7), 127))
        return offset + 2
    end
    if value < 2097152 then
        writeu8(payload, offset, bor(band(value, 127), 128))
        writeu8(payload, offset + 1, bor(band(rshift(value, 7), 127), 128))
        writeu8(payload, offset + 2, band(rshift(value, 14), 127))
        return offset + 3
    end
    if value < 268435456 then
        writeu8(payload, offset, bor(band(value, 127), 128))
        writeu8(payload, offset + 1, bor(band(rshift(value, 7), 127), 128))
        writeu8(payload, offset + 2, bor(band(rshift(value, 14), 127), 128))
        writeu8(payload, offset + 3, band(rshift(value, 21), 127))
        return offset + 4
    end
    writeu8(payload, offset, bor(band(value, 127), 128))
    writeu8(payload, offset + 1, bor(band(rshift(value, 7), 127), 128))
    writeu8(payload, offset + 2, bor(band(rshift(value, 14), 127), 128))
    writeu8(payload, offset + 3, bor(band(rshift(value, 21), 127), 128))
    writeu8(payload, offset + 4, band(rshift(value, 28), 15))
    return offset + 5
end

local function ReadVarUInt(payload, payloadLength, offset)
    local next1 = offset + 1
    if next1 > payloadLength then error(ERR_BOUNDS) end
    local b1 = readu8(payload, offset)
    if b1 < 128 then return b1, next1 end
    local next2 = next1 + 1
    if next2 > payloadLength then error(ERR_BOUNDS) end
    local b2 = readu8(payload, next1)
    local value = band(b1, 127) + lshift(band(b2, 127), 7)
    if b2 < 128 then return value, next2 end
    local next3 = next2 + 1
    if next3 > payloadLength then error(ERR_BOUNDS) end
    local b3 = readu8(payload, next2)
    value += lshift(band(b3, 127), 14)
    if b3 < 128 then return value, next3 end
    local next4 = next3 + 1
    if next4 > payloadLength then error(ERR_BOUNDS) end
    local b4 = readu8(payload, next3)
    value += lshift(band(b4, 127), 21)
    if b4 < 128 then return value, next4 end
    local next5 = next4 + 1
    if next5 > payloadLength then error(ERR_BOUNDS) end
    local b5 = readu8(payload, next4)
    if b5 >= 16 then error(ERR_SCHEMA) end
    value += lshift(b5, 28)
    return value, next5
end

local function CreateConnection(disconnectFn: () -> ()): Connection
    local active = true
    local connection = {} :: any
    connection.Connected = true
    function connection:Disconnect()
        if not active then
            return
        end
        active = false
        connection.Connected = false
        disconnectFn()
    end
    return connection :: Connection
end

local APIs = {}
local MAX_RELIABLE_ID = 6
local MAX_UNRELIABLE_ID = 0
local MAX_FUNCTION_ID = 0
local RELIABLE_DISPATCH = table.create(MAX_RELIABLE_ID)
local UNRELIABLE_DISPATCH = table.create(MAX_UNRELIABLE_ID)
local FUNCTION_DISPATCH = table.create(MAX_FUNCTION_ID)

-- The first record of a new history also clears whatever the receiver still holds.
local function __nr_newHistory()
    return { values = {}, bytes = 0, count = 0, fresh = true }
end

-- Keyed events keep one baseline per first value, stored beside the event's ID.
local function __nr_baselineId(id, source, offset, keyBytes)
    if keyBytes == 1 then return id + 65536 * (1 + buffer.readu8(source, offset)) end
    if keyBytes == 2 then return id + 65536 * (1 + buffer.readu16(source, offset)) end
    return id + 65536 * (1 + buffer.readu32(source, offset))
end

local function __nr_commitFull(state, id, source, offset, length, reset)
    if reset then state.values, state.bytes, state.count, state.fresh = {}, 0, 0, false end
    if length > MaxBatchBytes then return end
    local previous = state.values[id]
    if previous == nil or buffer.len(previous) ~= length then
        local count = state.count + (previous and 0 or 1)
        local bytes = state.bytes - (previous and buffer.len(previous) or 0) + length
        assert(bytes <= MaxBatchBytes, "Compression baseline budget exceeded")
        assert(count <= 4096, "Compression baseline entry budget exceeded")
        previous = buffer.create(length)
        state.values[id], state.bytes, state.count = previous, bytes, count
    end
    buffer.copy(previous, 0, source, offset, length)
end

local function __nr_equalBytes(a, aOffset, b, bOffset, length)
    local index = 0
    while index + 4 <= length do
        if buffer.readu32(a, aOffset + index) ~= buffer.readu32(b, bOffset + index) then return false end
        index += 4
    end
    while index < length do
        if buffer.readu8(a, aOffset + index) ~= buffer.readu8(b, bOffset + index) then return false end
        index += 1
    end
    return true
end

-- Writes one record and returns the offset after it. The output needs room for a full record, its mode and a mask.
local function __nr_compress(state, id, source, offset, length, event, output, at, stream)
    local keyBytes = event and event.key or 0
    if keyBytes > 0 then id = __nr_baselineId(id, source, offset, keyBytes) end
    local previous = state.values[id]
    local mode = stream
    if previous and buffer.len(previous) == length then
        local maskOffset = at + 1 + keyBytes
        local finish
        if event then
            finish = event.delta(previous, source, offset, output, maskOffset)
            if finish == maskOffset + event.mask then finish = maskOffset; mode += 1 else mode += 2 end
        elseif __nr_equalBytes(previous, 0, source, offset, length) then
            finish = maskOffset
            mode += 1
        else
            buffer.copy(previous, 0, source, offset, length)
        end
        if finish and finish <= at + length then
            buffer.writeu8(output, at, mode)
            if keyBytes > 0 then buffer.copy(output, at + 1, source, offset, keyBytes) end
            return finish
        end
        mode = stream
    else
        local reset = length <= MaxBatchBytes and (state.fresh or state.bytes - (previous and buffer.len(previous) or 0) + length > MaxBatchBytes or (not previous and state.count >= 4096))
        __nr_commitFull(state, id, source, offset, length, reset)
        if reset then mode += 3 end
    end
    buffer.writeu8(output, at, mode)
    buffer.copy(output, at + 1, source, offset, length)
    return at + 1 + length
end

-- Recipients of one record usually hold the same baseline buffer, so the record keeps the last result for the next one.
-- Baselines are shared between players here and must be replaced, never changed.
local function __nr_compressTarget(state, id, record, offset, length, event, output, at)
    local body = record[1]
    local baselineId = id
    if event and event.key > 0 then baselineId = __nr_baselineId(id, body, offset, event.key) end
    local previous = state.values[baselineId]
    local known = previous and buffer.len(previous) == length
    if known then
        if record.previous == previous then
            state.values[baselineId] = record.baseline
            buffer.copy(output, at, record.encoded)
            return at + buffer.len(record.encoded)
        end
        local own = buffer.create(length)
        buffer.copy(own, 0, previous)
        state.values[baselineId] = own
    end
    local finish = __nr_compress(state, id, body, offset, length, event, output, at, 0)
    if known and buffer.readu8(output, at) == 1 then state.values[baselineId] = previous end
    if record.shared then
        if known then
            local encoded = buffer.create(finish - at)
            buffer.copy(encoded, 0, output, at, finish - at)
            record.previous, record.encoded, record.baseline = previous, encoded, state.values[baselineId]
        elseif state.values[baselineId] then
            record.full = record.full or state.values[baselineId]
            state.values[baselineId] = record.full
        end
    end
    return finish
end

-- Returns the updated baseline, or nil when it is missing, then the offset after the record.
local function __nr_decompress(state, id, payload, offset, event, mode)
    local keyBytes = event and event.key or 0
    if keyBytes > 0 then id = __nr_baselineId(id, payload, offset + 1, keyBytes) end
    local previous = state.values[id]
    offset += 1 + keyBytes
    if mode == 1 then return previous, offset end
    assert(mode == 2 and event, "Invalid compression mode")
    return previous, event.apply(previous or event.scratch, payload, offset)
end
local CompressionEvents = {}

CompressionEvents[1] = false
CompressionEvents[2] = false
CompressionEvents[3] = false
CompressionEvents[4] = false
CompressionEvents[5] = false
CompressionEvents[6] = false
local RELIABLE_ARENA_CAPACITY = 0
local RELIABLE_ARENA = create(RELIABLE_ARENA_CAPACITY)
local RELIABLE_CURSOR = 0
local RELIABLE_QUEUE_SIZE = 0
local RELIABLE_DROPPED = 0
local RELIABLE_ENDS = {}
local RELIABLE_IDS = {}
local RELIABLE_OUTPUT = create(DEFAULT_ARENA_CAPACITY)
local function EncodeReliable(history, stream)
    local required = RELIABLE_CURSOR + RELIABLE_QUEUE_SIZE + 1
    if required > len(RELIABLE_OUTPUT) then RELIABLE_OUTPUT = create(math.max(required, len(RELIABLE_OUTPUT) * 2)) end
    local output = RELIABLE_OUTPUT
    local offset, sourceOffset, index = 0, 0, 1
    while index <= RELIABLE_QUEUE_SIZE do
        local last = index
        local messageId = RELIABLE_IDS[index]
        while last < RELIABLE_QUEUE_SIZE and RELIABLE_IDS[last + 1] == messageId do last += 1 end
        local count = last - index + 1
        local event = CompressionEvents[messageId]
        local grouped = count * 1 > 2 * 1 + VarUIntSize(count)
        if grouped then
            writeu8(output, offset, SEGMENT_MARKER_ID)
            writeu8(output, offset + 1, messageId)
            offset = WriteVarUInt(output, offset + 2 * 1, count)
        end
        for bodyIndex = index, last do
            if not grouped then
                writeu8(output, offset, messageId)
                offset += 1
            end
            local bodyStart = sourceOffset + 1
            sourceOffset = RELIABLE_ENDS[bodyIndex]
            if event ~= nil then
                offset = __nr_compress(history, messageId, RELIABLE_ARENA, bodyStart, sourceOffset - bodyStart, event, output, offset, stream)
            else
                copy(output, offset, RELIABLE_ARENA, bodyStart, sourceOffset - bodyStart)
                offset += sourceOffset - bodyStart
            end
        end
        index = last + 1
    end
    local payload = create(offset)
    copy(payload, 0, output, 0, offset)
    return payload
end

-- Satset bench measurement hook: counts real FireServer calls and buffer bytes.
local __satsetDebugStats = { clientSendCalls = 0, clientRawBytes = 0 }
local function FlushReliable()
    if RELIABLE_QUEUE_SIZE == 0 then return end
    local payloadToSend = EncodeReliable(__nr_newHistory(), 0)
    RELIABLE_CURSOR = 0
    RELIABLE_QUEUE_SIZE = 0
    table.clear(RELIABLE_ENDS)
    table.clear(RELIABLE_IDS)
    __satsetDebugStats.clientSendCalls += 1
    __satsetDebugStats.clientRawBytes += buffer.len(payloadToSend)
    Reliable:FireServer(payloadToSend)
end

local UNRELIABLE_ARENA_CAPACITY = 0
local UNRELIABLE_ARENA = create(UNRELIABLE_ARENA_CAPACITY)
local UNRELIABLE_CURSOR = 0
local UNRELIABLE_QUEUE_SIZE = 0
local UNRELIABLE_DROPPED = 0
local UNRELIABLE_ENDS = {}
local UNRELIABLE_IDS = {}
local function FlushUnreliable()
    if UNRELIABLE_QUEUE_SIZE == 0 then return end
    local outputSize = UNRELIABLE_CURSOR
    local index = 1
    while index <= UNRELIABLE_QUEUE_SIZE do
        local last = index
        local messageId = UNRELIABLE_IDS[index]
        while last < UNRELIABLE_QUEUE_SIZE and UNRELIABLE_IDS[last + 1] == messageId do last += 1 end
        local count = last - index + 1
        local savings = count * 1 - (2 * 1 + VarUIntSize(count))
        if savings > 0 then outputSize -= savings end
        index = last + 1
    end
    local payloadToSend = create(outputSize)
    local outputOffset = 0
    local sourceOffset = 0
    index = 1
    while index <= UNRELIABLE_QUEUE_SIZE do
        local last = index
        local messageId = UNRELIABLE_IDS[index]
        while last < UNRELIABLE_QUEUE_SIZE and UNRELIABLE_IDS[last + 1] == messageId do last += 1 end
        local count = last - index + 1
        if count * 1 > 2 * 1 + VarUIntSize(count) then
            writeu8(payloadToSend, outputOffset, SEGMENT_MARKER_ID)
            writeu8(payloadToSend, outputOffset + 1, messageId)
            outputOffset = WriteVarUInt(payloadToSend, outputOffset + 2 * 1, count)
            for bodyIndex = index, last do
                local bodyStart = sourceOffset + 1
                local bodyEnd = UNRELIABLE_ENDS[bodyIndex]
                local bodySize = bodyEnd - bodyStart
                copy(payloadToSend, outputOffset, UNRELIABLE_ARENA, bodyStart, bodySize)
                outputOffset += bodySize
                sourceOffset = bodyEnd
            end
        else
            local runEnd = UNRELIABLE_ENDS[last]
            local runSize = runEnd - sourceOffset
            copy(payloadToSend, outputOffset, UNRELIABLE_ARENA, sourceOffset, runSize)
            outputOffset += runSize
            sourceOffset = runEnd
        end
        index = last + 1
    end
    UNRELIABLE_CURSOR = 0
    UNRELIABLE_QUEUE_SIZE = 0
    table.clear(UNRELIABLE_ENDS)
    table.clear(UNRELIABLE_IDS)
    Unreliable:FireServer(payloadToSend)
end

do
local Net_Booleans_reliable_1: Net_Booleans_reliable_ClientApi = {} :: Net_Booleans_reliable_ClientApi
local MESSAGE_ID_Net_Booleans_reliable_1 = 1

local Handler_Net_Booleans_reliable_1: ((data: { boolean }) -> ())? = nil
local HandlerToken_Net_Booleans_reliable_1 = 0

function Net_Booleans_reliable_1.Fire(p_data: { boolean }): boolean
    local arrayLen_1 = #p_data
    if arrayLen_1 ~= 1000 then
        error(ERR_SCHEMA)
    end
    local __nr_totalSize = 126
    if __nr_totalSize > (MaxBatchBytes - 1) then RELIABLE_DROPPED += 1; ReportError("NetRay outgoing message exceeds byte limit"); return false end
    if RELIABLE_QUEUE_SIZE >= MAX_BATCH_MESSAGES or RELIABLE_CURSOR + __nr_totalSize + RELIABLE_QUEUE_SIZE + 1 > MaxBatchBytes then FlushReliable() end
    local __nr_base = RELIABLE_CURSOR
    local __nr_required = __nr_base + __nr_totalSize
    if __nr_required > RELIABLE_ARENA_CAPACITY then
        local nextCapacity = math.max(DEFAULT_ARENA_CAPACITY, RELIABLE_ARENA_CAPACITY)
        while nextCapacity < __nr_required do
            nextCapacity *= 2
        end
        nextCapacity = math.min(nextCapacity, MaxBatchBytes)
        local nextArena = create(nextCapacity)
        if RELIABLE_CURSOR > 0 then
            copy(nextArena, 0, RELIABLE_ARENA, 0, RELIABLE_CURSOR)
        end
        RELIABLE_ARENA = nextArena
        RELIABLE_ARENA_CAPACITY = nextCapacity
    end
    local __nr_payload = RELIABLE_ARENA
    writeu8(__nr_payload, __nr_base, MESSAGE_ID_Net_Booleans_reliable_1)
    local __nr_p = __nr_base + 1
    local boolIndex_3 = 1
    for _ = 1, 1000 // 8 do
        writeu8(__nr_payload, __nr_p,
            (if p_data[boolIndex_3] then 1 else 0) +
            (if p_data[boolIndex_3 + 1] then 2 else 0) +
            (if p_data[boolIndex_3 + 2] then 4 else 0) +
            (if p_data[boolIndex_3 + 3] then 8 else 0) +
            (if p_data[boolIndex_3 + 4] then 16 else 0) +
            (if p_data[boolIndex_3 + 5] then 32 else 0) +
            (if p_data[boolIndex_3 + 6] then 64 else 0) +
            (if p_data[boolIndex_3 + 7] then 128 else 0)
        )
        boolIndex_3 += 8
        __nr_p += 1
    end
    if boolIndex_3 <= 1000 then
        local boolByte_4, boolMask_5 = 0, 1
        for boolIndex_3 = boolIndex_3, 1000 do
            if p_data[boolIndex_3] then boolByte_4 += boolMask_5 end
            boolMask_5 *= 2
        end
        writeu8(__nr_payload, __nr_p, boolByte_4)
        __nr_p += 1
    end
    RELIABLE_CURSOR = __nr_required
    RELIABLE_QUEUE_SIZE += 1
    RELIABLE_ENDS[RELIABLE_QUEUE_SIZE] = __nr_required
    RELIABLE_IDS[RELIABLE_QUEUE_SIZE] = MESSAGE_ID_Net_Booleans_reliable_1
    return true
end

APIs[1] = Net_Booleans_reliable_1
end
do
local Net_Entities_reliable_2: Net_Entities_reliable_ClientApi = {} :: Net_Entities_reliable_ClientApi
local MESSAGE_ID_Net_Entities_reliable_2 = 2

local Handler_Net_Entities_reliable_2: ((data: { BenchEntity }) -> ())? = nil
local HandlerToken_Net_Entities_reliable_2 = 0

function Net_Entities_reliable_2.Fire(p_data: { BenchEntity }): boolean
    local arrayLen_1 = #p_data
    if arrayLen_1 ~= 100 then
        error(ERR_SCHEMA)
    end
    local __nr_totalSize = 601
    if __nr_totalSize > (MaxBatchBytes - 1) then RELIABLE_DROPPED += 1; ReportError("NetRay outgoing message exceeds byte limit"); return false end
    if RELIABLE_QUEUE_SIZE >= MAX_BATCH_MESSAGES or RELIABLE_CURSOR + __nr_totalSize + RELIABLE_QUEUE_SIZE + 1 > MaxBatchBytes then FlushReliable() end
    local __nr_base = RELIABLE_CURSOR
    local __nr_required = __nr_base + __nr_totalSize
    if __nr_required > RELIABLE_ARENA_CAPACITY then
        local nextCapacity = math.max(DEFAULT_ARENA_CAPACITY, RELIABLE_ARENA_CAPACITY)
        while nextCapacity < __nr_required do
            nextCapacity *= 2
        end
        nextCapacity = math.min(nextCapacity, MaxBatchBytes)
        local nextArena = create(nextCapacity)
        if RELIABLE_CURSOR > 0 then
            copy(nextArena, 0, RELIABLE_ARENA, 0, RELIABLE_CURSOR)
        end
        RELIABLE_ARENA = nextArena
        RELIABLE_ARENA_CAPACITY = nextCapacity
    end
    local __nr_payload = RELIABLE_ARENA
    writeu8(__nr_payload, __nr_base, MESSAGE_ID_Net_Entities_reliable_2)
    local __nr_p = __nr_base + 1
    for arrayIndex_2 = 1, 100 do
        writeu8(__nr_payload, __nr_p, p_data[arrayIndex_2].id)
        __nr_p += 1
        writeu8(__nr_payload, __nr_p, p_data[arrayIndex_2].x)
        __nr_p += 1
        writeu8(__nr_payload, __nr_p, p_data[arrayIndex_2].y)
        __nr_p += 1
        writeu8(__nr_payload, __nr_p, p_data[arrayIndex_2].z)
        __nr_p += 1
        writeu8(__nr_payload, __nr_p, p_data[arrayIndex_2].orientation)
        __nr_p += 1
        writeu8(__nr_payload, __nr_p, p_data[arrayIndex_2].animation)
        __nr_p += 1
    end
    RELIABLE_CURSOR = __nr_required
    RELIABLE_QUEUE_SIZE += 1
    RELIABLE_ENDS[RELIABLE_QUEUE_SIZE] = __nr_required
    RELIABLE_IDS[RELIABLE_QUEUE_SIZE] = MESSAGE_ID_Net_Entities_reliable_2
    return true
end

APIs[2] = Net_Entities_reliable_2
end
do
local Net_Vectors_reliable_3: Net_Vectors_reliable_ClientApi = {} :: Net_Vectors_reliable_ClientApi
local MESSAGE_ID_Net_Vectors_reliable_3 = 3

local Handler_Net_Vectors_reliable_3: ((data: { Vector3 }) -> ())? = nil
local HandlerToken_Net_Vectors_reliable_3 = 0

function Net_Vectors_reliable_3.Fire(p_data: { Vector3 }): boolean
    local __nr_prefixSize = 0
    local __nr_varSize = 0
    local arrayLen_1 = #p_data
    if arrayLen_1 ~= 100 then
        error(ERR_SCHEMA)
    end
    for arrayIndex_2 = 1, arrayLen_1 do
        local vectorValue_4 = p_data[arrayIndex_2]
        __nr_varSize += 6
    end
    local __nr_totalSize = 1 + __nr_prefixSize + __nr_varSize
    if __nr_totalSize > (MaxBatchBytes - 1) then RELIABLE_DROPPED += 1; ReportError("NetRay outgoing message exceeds byte limit"); return false end
    if RELIABLE_QUEUE_SIZE >= MAX_BATCH_MESSAGES or RELIABLE_CURSOR + __nr_totalSize + RELIABLE_QUEUE_SIZE + 1 > MaxBatchBytes then FlushReliable() end
    local __nr_base = RELIABLE_CURSOR
    local __nr_required = __nr_base + __nr_totalSize
    if __nr_required > RELIABLE_ARENA_CAPACITY then
        local nextCapacity = math.max(DEFAULT_ARENA_CAPACITY, RELIABLE_ARENA_CAPACITY)
        while nextCapacity < __nr_required do
            nextCapacity *= 2
        end
        nextCapacity = math.min(nextCapacity, MaxBatchBytes)
        local nextArena = create(nextCapacity)
        if RELIABLE_CURSOR > 0 then
            copy(nextArena, 0, RELIABLE_ARENA, 0, RELIABLE_CURSOR)
        end
        RELIABLE_ARENA = nextArena
        RELIABLE_ARENA_CAPACITY = nextCapacity
    end
    local __nr_payload = RELIABLE_ARENA
    writeu8(__nr_payload, __nr_base, MESSAGE_ID_Net_Vectors_reliable_3)
    local __nr_prefix = __nr_base + 1
    local __nr_fixed = __nr_prefix + __nr_prefixSize
    local __nr_var = __nr_fixed
    for arrayIndex_5 = 1, 100 do
        local vectorValue_6 = p_data[arrayIndex_5]
        writef16(__nr_payload, __nr_var, vectorValue_6.X)
        __nr_var += 2
        writef16(__nr_payload, __nr_var, vectorValue_6.Y)
        __nr_var += 2
        writef16(__nr_payload, __nr_var, vectorValue_6.Z)
        __nr_var += 2
    end
    RELIABLE_CURSOR = __nr_required
    RELIABLE_QUEUE_SIZE += 1
    RELIABLE_ENDS[RELIABLE_QUEUE_SIZE] = __nr_required
    RELIABLE_IDS[RELIABLE_QUEUE_SIZE] = MESSAGE_ID_Net_Vectors_reliable_3
    return true
end

APIs[3] = Net_Vectors_reliable_3
end
do
local Net_Strings_reliable_4: Net_Strings_reliable_ClientApi = {} :: Net_Strings_reliable_ClientApi
local MESSAGE_ID_Net_Strings_reliable_4 = 4

local Handler_Net_Strings_reliable_4: ((data: { string }) -> ())? = nil
local HandlerToken_Net_Strings_reliable_4 = 0

function Net_Strings_reliable_4.Fire(p_data: { string }): boolean
    local __nr_prefixSize = 0
    local __nr_varSize = 0
    local arrayLen_1 = #p_data
    if arrayLen_1 ~= 100 then
        error(ERR_SCHEMA)
    end
    for arrayIndex_2 = 1, arrayLen_1 do
        local stringLen_4 = #p_data[arrayIndex_2]
        if stringLen_4 < 8 then
            error(ERR_SCHEMA)
        end
        if stringLen_4 > 32 then
            error(ERR_SCHEMA)
        end
        __nr_varSize += 1 + stringLen_4
    end
    local __nr_totalSize = 1 + __nr_prefixSize + __nr_varSize
    if __nr_totalSize > (MaxBatchBytes - 1) then RELIABLE_DROPPED += 1; ReportError("NetRay outgoing message exceeds byte limit"); return false end
    if RELIABLE_QUEUE_SIZE >= MAX_BATCH_MESSAGES or RELIABLE_CURSOR + __nr_totalSize + RELIABLE_QUEUE_SIZE + 1 > MaxBatchBytes then FlushReliable() end
    local __nr_base = RELIABLE_CURSOR
    local __nr_required = __nr_base + __nr_totalSize
    if __nr_required > RELIABLE_ARENA_CAPACITY then
        local nextCapacity = math.max(DEFAULT_ARENA_CAPACITY, RELIABLE_ARENA_CAPACITY)
        while nextCapacity < __nr_required do
            nextCapacity *= 2
        end
        nextCapacity = math.min(nextCapacity, MaxBatchBytes)
        local nextArena = create(nextCapacity)
        if RELIABLE_CURSOR > 0 then
            copy(nextArena, 0, RELIABLE_ARENA, 0, RELIABLE_CURSOR)
        end
        RELIABLE_ARENA = nextArena
        RELIABLE_ARENA_CAPACITY = nextCapacity
    end
    local __nr_payload = RELIABLE_ARENA
    writeu8(__nr_payload, __nr_base, MESSAGE_ID_Net_Strings_reliable_4)
    local __nr_prefix = __nr_base + 1
    local __nr_fixed = __nr_prefix + __nr_prefixSize
    local __nr_var = __nr_fixed
    for arrayIndex_5 = 1, 100 do
        local stringLen_6 = #p_data[arrayIndex_5]
        local stringBase_7 = __nr_var
        writeu8(__nr_payload, stringBase_7, (stringLen_6 - 8))
        writestring(__nr_payload, stringBase_7 + 1, p_data[arrayIndex_5])
        __nr_var = stringBase_7 + 1 + stringLen_6
    end
    RELIABLE_CURSOR = __nr_required
    RELIABLE_QUEUE_SIZE += 1
    RELIABLE_ENDS[RELIABLE_QUEUE_SIZE] = __nr_required
    RELIABLE_IDS[RELIABLE_QUEUE_SIZE] = MESSAGE_ID_Net_Strings_reliable_4
    return true
end

APIs[4] = Net_Strings_reliable_4
end
do
local Net_Mixed_reliable_5: Net_Mixed_reliable_ClientApi = {} :: Net_Mixed_reliable_ClientApi
local MESSAGE_ID_Net_Mixed_reliable_5 = 5

local Handler_Net_Mixed_reliable_5: ((data: BenchMixed) -> ())? = nil
local HandlerToken_Net_Mixed_reliable_5 = 0

function Net_Mixed_reliable_5.Fire(p_data: BenchMixed): boolean
    local __nr_prefixSize = 0
    local __nr_varSize = 0
    local vectorValue_1 = p_data.position
    __nr_varSize += 6
    local vectorValue_2 = p_data.velocity
    __nr_varSize += 6
    local stringLen_3 = #p_data.name
    if stringLen_3 > 32 then
        error(ERR_SCHEMA)
    end
    __nr_prefixSize += 1
    __nr_varSize += stringLen_3
    local __nr_totalSize = 1 + __nr_prefixSize + 5 + __nr_varSize
    if __nr_totalSize > (MaxBatchBytes - 1) then RELIABLE_DROPPED += 1; ReportError("NetRay outgoing message exceeds byte limit"); return false end
    if RELIABLE_QUEUE_SIZE >= MAX_BATCH_MESSAGES or RELIABLE_CURSOR + __nr_totalSize + RELIABLE_QUEUE_SIZE + 1 > MaxBatchBytes then FlushReliable() end
    local __nr_base = RELIABLE_CURSOR
    local __nr_required = __nr_base + __nr_totalSize
    if __nr_required > RELIABLE_ARENA_CAPACITY then
        local nextCapacity = math.max(DEFAULT_ARENA_CAPACITY, RELIABLE_ARENA_CAPACITY)
        while nextCapacity < __nr_required do
            nextCapacity *= 2
        end
        nextCapacity = math.min(nextCapacity, MaxBatchBytes)
        local nextArena = create(nextCapacity)
        if RELIABLE_CURSOR > 0 then
            copy(nextArena, 0, RELIABLE_ARENA, 0, RELIABLE_CURSOR)
        end
        RELIABLE_ARENA = nextArena
        RELIABLE_ARENA_CAPACITY = nextCapacity
    end
    local __nr_payload = RELIABLE_ARENA
    writeu8(__nr_payload, __nr_base, MESSAGE_ID_Net_Mixed_reliable_5)
    local __nr_prefix = __nr_base + 1
    local __nr_fixed = __nr_prefix + __nr_prefixSize
    local __nr_var = __nr_fixed + 5
    writeu8(__nr_payload, __nr_fixed, p_data.id)
    __nr_fixed += 1
    writeu8(__nr_payload, __nr_fixed, p_data.health)
    __nr_fixed += 1
    local vectorValue_4 = p_data.position
    writef16(__nr_payload, __nr_var, vectorValue_4.X)
    __nr_var += 2
    writef16(__nr_payload, __nr_var, vectorValue_4.Y)
    __nr_var += 2
    writef16(__nr_payload, __nr_var, vectorValue_4.Z)
    __nr_var += 2
    local vectorValue_5 = p_data.velocity
    writef16(__nr_payload, __nr_var, vectorValue_5.X)
    __nr_var += 2
    writef16(__nr_payload, __nr_var, vectorValue_5.Y)
    __nr_var += 2
    writef16(__nr_payload, __nr_var, vectorValue_5.Z)
    __nr_var += 2
    writeu8(__nr_payload, __nr_prefix, stringLen_3)
    __nr_prefix += 1
    writestring(__nr_payload, __nr_var, p_data.name)
    __nr_var += stringLen_3
    writeu8(__nr_payload, __nr_fixed, p_data.isRunning and 1 or 0)
    __nr_fixed += 1
    writeu8(__nr_payload, __nr_fixed, p_data.animation)
    __nr_fixed += 1
    writeu8(__nr_payload, __nr_fixed, p_data.team)
    __nr_fixed += 1
    RELIABLE_CURSOR = __nr_required
    RELIABLE_QUEUE_SIZE += 1
    RELIABLE_ENDS[RELIABLE_QUEUE_SIZE] = __nr_required
    RELIABLE_IDS[RELIABLE_QUEUE_SIZE] = MESSAGE_ID_Net_Mixed_reliable_5
    return true
end

APIs[5] = Net_Mixed_reliable_5
end
do
local Net_SingleValue_reliable_6: Net_SingleValue_reliable_ClientApi = {} :: Net_SingleValue_reliable_ClientApi
local MESSAGE_ID_Net_SingleValue_reliable_6 = 6

local Handler_Net_SingleValue_reliable_6: ((data: u8) -> ())? = nil
local HandlerToken_Net_SingleValue_reliable_6 = 0

function Net_SingleValue_reliable_6.Fire(p_data: u8): boolean
    local __nr_totalSize = 2
    if __nr_totalSize > (MaxBatchBytes - 1) then RELIABLE_DROPPED += 1; ReportError("NetRay outgoing message exceeds byte limit"); return false end
    if RELIABLE_QUEUE_SIZE >= MAX_BATCH_MESSAGES or RELIABLE_CURSOR + __nr_totalSize + RELIABLE_QUEUE_SIZE + 1 > MaxBatchBytes then FlushReliable() end
    local __nr_base = RELIABLE_CURSOR
    local __nr_required = __nr_base + __nr_totalSize
    if __nr_required > RELIABLE_ARENA_CAPACITY then
        local nextCapacity = math.max(DEFAULT_ARENA_CAPACITY, RELIABLE_ARENA_CAPACITY)
        while nextCapacity < __nr_required do
            nextCapacity *= 2
        end
        nextCapacity = math.min(nextCapacity, MaxBatchBytes)
        local nextArena = create(nextCapacity)
        if RELIABLE_CURSOR > 0 then
            copy(nextArena, 0, RELIABLE_ARENA, 0, RELIABLE_CURSOR)
        end
        RELIABLE_ARENA = nextArena
        RELIABLE_ARENA_CAPACITY = nextCapacity
    end
    local __nr_payload = RELIABLE_ARENA
    writeu8(__nr_payload, __nr_base, MESSAGE_ID_Net_SingleValue_reliable_6)
    local __nr_p = __nr_base + 1
    local fixedWriteBase_1 = __nr_p
    writeu8(__nr_payload, fixedWriteBase_1, p_data)
    RELIABLE_CURSOR = __nr_required
    RELIABLE_QUEUE_SIZE += 1
    RELIABLE_ENDS[RELIABLE_QUEUE_SIZE] = __nr_required
    RELIABLE_IDS[RELIABLE_QUEUE_SIZE] = MESSAGE_ID_Net_SingleValue_reliable_6
    return true
end

APIs[6] = Net_SingleValue_reliable_6
end
local function StepReplication()
    FlushReliable()
    FlushUnreliable()
end

RunService.Heartbeat:Connect(StepReplication)

local function ReceiveReliable(payload)
    if typeof(payload) ~= "buffer" then
        return
    end
    local payloadLength = len(payload)
    if payloadLength > MaxBatchBytes then return end
    if payloadLength < 1 then
        return
    end
    local offset = 0
    local remainingMessages = MAX_BATCH_MESSAGES
    while offset < payloadLength do
        local messageId = readu8(payload, offset)
        offset += 1
        local segmentCount = 1
        local dispatch
        if messageId == SEGMENT_MARKER_ID then
            if offset >= payloadLength then
                return
            end
            messageId = readu8(payload, offset)
            offset += 1
            dispatch = RELIABLE_DISPATCH[messageId]
            if dispatch == nil then
                return
            end
            segmentCount, offset = ReadVarUInt(payload, payloadLength, offset)
            if segmentCount < 1 then
                return
            end
        else
            dispatch = RELIABLE_DISPATCH[messageId]
            if dispatch == nil then
                return
            end
        end
        if segmentCount > remainingMessages then return end
        remainingMessages -= segmentCount
        for _segmentIndex = 1, segmentCount do
            local nextOffset = dispatch(payload, payloadLength, offset)
            if type(nextOffset) ~= "number" then
                return
            end
            if nextOffset < offset or nextOffset > payloadLength then
                return
            end
            offset = nextOffset
        end
    end
end
Reliable.OnClientEvent:Connect(function(...)
    local ok, failure = pcall(ReceiveReliable, ...)
    if not ok then ReportError(failure) end
end)

local function ReceiveUnreliable(payload)
    if typeof(payload) ~= "buffer" then
        return
    end
    local payloadLength = len(payload)
    if payloadLength > MaxUnreliableBytes then return end
    if payloadLength < 1 then
        return
    end
    local offset = 0
    local remainingMessages = MAX_BATCH_MESSAGES
    while offset < payloadLength do
        local messageId = readu8(payload, offset)
        offset += 1
        local segmentCount = 1
        local dispatch
        if messageId == SEGMENT_MARKER_ID then
            if offset >= payloadLength then
                return
            end
            messageId = readu8(payload, offset)
            offset += 1
            dispatch = UNRELIABLE_DISPATCH[messageId]
            if dispatch == nil then
                return
            end
            segmentCount, offset = ReadVarUInt(payload, payloadLength, offset)
            if segmentCount < 1 then
                return
            end
        else
            dispatch = UNRELIABLE_DISPATCH[messageId]
            if dispatch == nil then
                return
            end
        end
        if segmentCount > remainingMessages then return end
        remainingMessages -= segmentCount
        for _segmentIndex = 1, segmentCount do
            local nextOffset = dispatch(payload, payloadLength, offset)
            if type(nextOffset) ~= "number" then
                return
            end
            if nextOffset < offset or nextOffset > payloadLength then
                return
            end
            offset = nextOffset
        end
    end
end
Unreliable.OnClientEvent:Connect(function(...)
    local ok, failure = pcall(ReceiveUnreliable, ...)
    if not ok then ReportError(failure) end
end)

FunctionRemote.OnClientInvoke = function(payload, ...)
    if typeof(payload) ~= "buffer" then
        error(ERR_TYPE)
    end
    local payloadLength = len(payload)
    if payloadLength > MaxBatchBytes then error(ERR_BOUNDS) end
    if payloadLength < 1 then
        error(ERR_BOUNDS)
    end
    local messageId = readu8(payload, 0)
    local dispatch = FUNCTION_DISPATCH[messageId]
    if dispatch == nil then
        error(ERR_SCHEMA)
    end
    return dispatch(payload, payloadLength)
end

local Stats: NetStats = {
    GetReliableDropped = function() return RELIABLE_DROPPED end,
    GetUnreliableDropped = function() return UNRELIABLE_DROPPED end,
    GetReliableQueueSize = function() return RELIABLE_QUEUE_SIZE end,
    GetUnreliableQueueSize = function() return UNRELIABLE_QUEUE_SIZE end,
}

local Net = {
Booleans = APIs[1],
Entities = APIs[2],
Vectors = APIs[3],
Strings = APIs[4],
Mixed = APIs[5],
SingleValue = APIs[6],
}

Net.StepReplication = StepReplication
Net.Stats = Stats
Net.resetDebugStats = function()
	__satsetDebugStats.clientSendCalls = 0
	__satsetDebugStats.clientRawBytes = 0
end
Net.getDebugStats = function()
	return {
		clientSendCalls = __satsetDebugStats.clientSendCalls,
		clientRawBytes = __satsetDebugStats.clientRawBytes,
	}
end
local NetTyped: NetRoot = Net

return table.freeze(NetTyped)
