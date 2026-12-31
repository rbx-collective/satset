--!strict
--!native
--!optimize 2
--!nolint LocalShadow
--#selene: allow(shadowing)
-- Name: Server
-- Purpose: Generated runtime for server networking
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
type NetRoot = typeof(Types.NetServer)
type NetStats = typeof(Types.NetStats)
type Connection = typeof(Types.Connection)
type BenchEntity = typeof(Types.BenchEntity)
type BenchMixed = typeof(Types.BenchMixed)
type Net_Booleans_reliable_ServerApi = typeof(Types.Net_Booleans_reliable_ServerApi)
type Net_Booleans_reliable_ServerEventCallback = typeof(Types.Net_Booleans_reliable_ServerEventCallback)
type Net_Entities_reliable_ServerApi = typeof(Types.Net_Entities_reliable_ServerApi)
type Net_Entities_reliable_ServerEventCallback = typeof(Types.Net_Entities_reliable_ServerEventCallback)
type Net_Vectors_reliable_ServerApi = typeof(Types.Net_Vectors_reliable_ServerApi)
type Net_Vectors_reliable_ServerEventCallback = typeof(Types.Net_Vectors_reliable_ServerEventCallback)
type Net_Strings_reliable_ServerApi = typeof(Types.Net_Strings_reliable_ServerApi)
type Net_Strings_reliable_ServerEventCallback = typeof(Types.Net_Strings_reliable_ServerEventCallback)
type Net_Mixed_reliable_ServerApi = typeof(Types.Net_Mixed_reliable_ServerApi)
type Net_Mixed_reliable_ServerEventCallback = typeof(Types.Net_Mixed_reliable_ServerEventCallback)
type Net_SingleValue_reliable_ServerApi = typeof(Types.Net_SingleValue_reliable_ServerApi)
type Net_SingleValue_reliable_ServerEventCallback = typeof(Types.Net_SingleValue_reliable_ServerEventCallback)

local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
-- Roblox can collect the last reference to a connected Player, which would empty the weak tables below.
local ConnectedPlayers = {}
Players.PlayerAdded:Connect(function(player) ConnectedPlayers[player] = true end)
Players.PlayerRemoving:Connect(function(player) ConnectedPlayers[player] = nil end)
for _, player in Players:GetPlayers() do ConnectedPlayers[player] = true end

local function FindOrCreateRemote(className, remoteName)
    local existing = ReplicatedStorage:FindFirstChild(remoteName)
    if existing ~= nil then
        if existing.ClassName ~= className then
            error(("Remote '%s' exists as '%s', expected '%s'"):format(remoteName, existing.ClassName, className))
        end
        return existing
    end
    local remote = Instance.new(className)
    remote.Name = remoteName
    remote.Parent = ReplicatedStorage
    return remote
end

local Reliable = FindOrCreateRemote("RemoteEvent", "NetRay_RELIABLE") :: RemoteEvent
local Unreliable = FindOrCreateRemote("UnreliableRemoteEvent", "NetRay_UNRELIABLE") :: UnreliableRemoteEvent
local FunctionRemote = FindOrCreateRemote("RemoteFunction", "NetRay_FUNCTION") :: RemoteFunction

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
local ReceiveBudgets = setmetatable({}, { __mode = "k" })
local function Admit(player, byteCost, messageCost)
    return true
end
local create = buffer.create
local copy = buffer.copy
local len = buffer.len
local writeu8 = buffer.writeu8

local readu8 = buffer.readu8
local readu16 = buffer.readu16
local readu32 = buffer.readu32
local function readf16(payload, offset)
    local bits = readu16(payload, offset)
    local sign = if bit32.band(bits, 32768) ~= 0 then -1 else 1
    local exp = bit32.band(bit32.rshift(bits, 10), 31)
    local mant = bit32.band(bits, 1023)
    if exp == 0 then
        if mant == 0 then
            return sign * 0
        end
        return sign * (mant / 1024) * (2 ^ -14)
    end
    if exp == 31 then
        if mant == 0 then
            return sign * math.huge
        end
        return 0 / 0
    end
    return sign * (1 + mant / 1024) * (2 ^ (exp - 15))
end

local readstring = buffer.readstring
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
local function FlushReliable()
    if RELIABLE_QUEUE_SIZE == 0 then return end
    local outputSize = RELIABLE_CURSOR
    local index = 1
    while index <= RELIABLE_QUEUE_SIZE do
        local last = index
        local messageId = RELIABLE_IDS[index]
        while last < RELIABLE_QUEUE_SIZE and RELIABLE_IDS[last + 1] == messageId do last += 1 end
        local count = last - index + 1
        local savings = count * 1 - (2 * 1 + VarUIntSize(count))
        if savings > 0 then outputSize -= savings end
        index = last + 1
    end
    local payloadToSend = create(outputSize)
    local outputOffset = 0
    local sourceOffset = 0
    index = 1
    while index <= RELIABLE_QUEUE_SIZE do
        local last = index
        local messageId = RELIABLE_IDS[index]
        while last < RELIABLE_QUEUE_SIZE and RELIABLE_IDS[last + 1] == messageId do last += 1 end
        local count = last - index + 1
        if count * 1 > 2 * 1 + VarUIntSize(count) then
            writeu8(payloadToSend, outputOffset, SEGMENT_MARKER_ID)
            writeu8(payloadToSend, outputOffset + 1, messageId)
            outputOffset = WriteVarUInt(payloadToSend, outputOffset + 2 * 1, count)
            for bodyIndex = index, last do
                local bodyStart = sourceOffset + 1
                local bodyEnd = RELIABLE_ENDS[bodyIndex]
                local bodySize = bodyEnd - bodyStart
                copy(payloadToSend, outputOffset, RELIABLE_ARENA, bodyStart, bodySize)
                outputOffset += bodySize
                sourceOffset = bodyEnd
            end
        else
            local runEnd = RELIABLE_ENDS[last]
            local runSize = runEnd - sourceOffset
            copy(payloadToSend, outputOffset, RELIABLE_ARENA, sourceOffset, runSize)
            outputOffset += runSize
            sourceOffset = runEnd
        end
        index = last + 1
    end
    RELIABLE_CURSOR = 0
    RELIABLE_QUEUE_SIZE = 0
    table.clear(RELIABLE_ENDS)
    table.clear(RELIABLE_IDS)
    Reliable:FireAllClients(payloadToSend)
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
    Unreliable:FireAllClients(payloadToSend)
end

local RELIABLE_TARGETS = {}
local RELIABLE_TARGET_IDS = {}
local RELIABLE_TARGET_COUNT = 0
local RELIABLE_TARGET_ARENA = create(DEFAULT_ARENA_CAPACITY)
local function FlushReliableTargets()
    if next(RELIABLE_TARGET_IDS) == nil then return end
    local pending = RELIABLE_TARGETS
    RELIABLE_TARGETS, RELIABLE_TARGET_COUNT = {}, 0
    table.clear(RELIABLE_TARGET_IDS)
    for player, queue in pending do
        local total = #queue
        local first = 1
        while first <= total do
            local last = first
            local bytes = len(queue[first][1])
            while last < total and last - first + 1 < MAX_BATCH_MESSAGES do
                local nextBytes = bytes + len(queue[last + 1][1])
                if nextBytes > MaxBatchBytes then break end
                bytes = nextBytes
                last += 1
            end
            if bytes > len(RELIABLE_TARGET_ARENA) then
                RELIABLE_TARGET_ARENA = create(math.max(bytes, len(RELIABLE_TARGET_ARENA) * 2))
            end
            local arena = RELIABLE_TARGET_ARENA
            local offset = 0
            local index = first
            while index <= last do
                local id = queue[index][2]
                local runEnd = index
                while runEnd < last and queue[runEnd + 1][2] == id do runEnd += 1 end
                local count = runEnd - index + 1
                local grouped = count * 1 > 2 * 1 + VarUIntSize(count)
                if grouped then
                    writeu8(arena, offset, SEGMENT_MARKER_ID)
                    writeu8(arena, offset + 1, id)
                    offset = WriteVarUInt(arena, offset + 2 * 1, count)
                end
                for recordIndex = index, runEnd do
                    if not grouped then
                        writeu8(arena, offset, id)
                        offset += 1
                    end
                    local body = queue[recordIndex][1]
                    local bodyBytes = len(body) - 1
                    copy(arena, offset, body, 1, bodyBytes)
                    offset += bodyBytes
                end
                index = runEnd + 1
            end
            local payload = create(offset)
            copy(payload, 0, arena, 0, offset)
            local ok, failure = pcall(Reliable.FireClient, Reliable, player, payload)
            if not ok then
                RELIABLE_DROPPED += last - first + 1
                ReportError(failure)
            end
            first = last + 1
        end
    end
end
local function QueueReliableTarget(player, record)
    local queue = RELIABLE_TARGETS[player]
    if queue == nil then queue = {}; RELIABLE_TARGETS[player] = queue end
    queue[#queue + 1] = record
    RELIABLE_TARGET_IDS[record[2]] = true
    RELIABLE_TARGET_COUNT += 1
end
Players.PlayerRemoving:Connect(function(player)
    local queue = RELIABLE_TARGETS[player]
    if queue then RELIABLE_TARGET_COUNT -= #queue; RELIABLE_TARGETS[player] = nil end
end)

local UNRELIABLE_TARGETS = {}
local UNRELIABLE_TARGET_IDS = {}
local UNRELIABLE_TARGET_COUNT = 0
local UNRELIABLE_TARGET_ARENA = create(DEFAULT_ARENA_CAPACITY)
local function FlushUnreliableTargets()
    if next(UNRELIABLE_TARGET_IDS) == nil then return end
    local pending = UNRELIABLE_TARGETS
    UNRELIABLE_TARGETS, UNRELIABLE_TARGET_COUNT = {}, 0
    table.clear(UNRELIABLE_TARGET_IDS)
    for player, queue in pending do
        local total = #queue
        local first = 1
        while first <= total do
            local last = first
            local bytes = len(queue[first][1])
            while last < total and last - first + 1 < MAX_BATCH_MESSAGES do
                local nextBytes = bytes + len(queue[last + 1][1])
                if nextBytes > MaxUnreliableBytes then break end
                bytes = nextBytes
                last += 1
            end
            if bytes > len(UNRELIABLE_TARGET_ARENA) then
                UNRELIABLE_TARGET_ARENA = create(math.max(bytes, len(UNRELIABLE_TARGET_ARENA) * 2))
            end
            local arena = UNRELIABLE_TARGET_ARENA
            local offset = 0
            local index = first
            while index <= last do
                local id = queue[index][2]
                local runEnd = index
                while runEnd < last and queue[runEnd + 1][2] == id do runEnd += 1 end
                local count = runEnd - index + 1
                local grouped = count * 1 > 2 * 1 + VarUIntSize(count)
                if grouped then
                    writeu8(arena, offset, SEGMENT_MARKER_ID)
                    writeu8(arena, offset + 1, id)
                    offset = WriteVarUInt(arena, offset + 2 * 1, count)
                end
                for recordIndex = index, runEnd do
                    if not grouped then
                        writeu8(arena, offset, id)
                        offset += 1
                    end
                    local body = queue[recordIndex][1]
                    local bodyBytes = len(body) - 1
                    copy(arena, offset, body, 1, bodyBytes)
                    offset += bodyBytes
                end
                index = runEnd + 1
            end
            local payload = create(offset)
            copy(payload, 0, arena, 0, offset)
            local ok, failure = pcall(Unreliable.FireClient, Unreliable, player, payload)
            if not ok then
                UNRELIABLE_DROPPED += last - first + 1
                ReportError(failure)
            end
            first = last + 1
        end
    end
end
local function QueueUnreliableTarget(player, record)
    local queue = UNRELIABLE_TARGETS[player]
    if queue == nil then queue = {}; UNRELIABLE_TARGETS[player] = queue end
    queue[#queue + 1] = record
    UNRELIABLE_TARGET_IDS[record[2]] = true
    UNRELIABLE_TARGET_COUNT += 1
end
Players.PlayerRemoving:Connect(function(player)
    local queue = UNRELIABLE_TARGETS[player]
    if queue then UNRELIABLE_TARGET_COUNT -= #queue; UNRELIABLE_TARGETS[player] = nil end
end)

do
local Net_Booleans_reliable_1: Net_Booleans_reliable_ServerApi = {} :: Net_Booleans_reliable_ServerApi
local MESSAGE_ID_Net_Booleans_reliable_1 = 1

local function Decode_Net_Booleans_reliable_1(payload, payloadLength, offset, decodeBudget)
    decodeBudget = decodeBudget or { remaining = MaxDecodeWork }
    local decoded_data
    local arrayCount_1 = 1000
    if arrayCount_1 < 1000 then
        error(ERR_SCHEMA)
    end
    if arrayCount_1 > 1000 or ((arrayCount_1 + 7) // 8) > payloadLength - offset then error(ERR_BOUNDS) end
    decodeBudget.remaining -= arrayCount_1
    if decodeBudget.remaining < 0 then error(ERR_BOUNDS) end
    local arrayValues_3 = table.create(arrayCount_1)
    local arrayFixedBlock_5 = offset
    local arrayFixedBlockNext_6 = arrayFixedBlock_5 + 125
    if arrayFixedBlockNext_6 > payloadLength then
        error(ERR_BOUNDS)
    end
    offset = arrayFixedBlockNext_6
    local arrayPackedCursor_7 = arrayFixedBlock_5
    local boolIndex_8 = 1
    for _ = 1, arrayCount_1 // 8 do
        local boolByte_9 = readu8(payload, arrayPackedCursor_7)
        arrayValues_3[boolIndex_8] = band(boolByte_9, 1) ~= 0
        arrayValues_3[boolIndex_8 + 1] = band(boolByte_9, 2) ~= 0
        arrayValues_3[boolIndex_8 + 2] = band(boolByte_9, 4) ~= 0
        arrayValues_3[boolIndex_8 + 3] = band(boolByte_9, 8) ~= 0
        arrayValues_3[boolIndex_8 + 4] = band(boolByte_9, 16) ~= 0
        arrayValues_3[boolIndex_8 + 5] = band(boolByte_9, 32) ~= 0
        arrayValues_3[boolIndex_8 + 6] = band(boolByte_9, 64) ~= 0
        arrayValues_3[boolIndex_8 + 7] = band(boolByte_9, 128) ~= 0
        boolIndex_8 += 8
        arrayPackedCursor_7 += 1
    end
    if boolIndex_8 <= arrayCount_1 then
        local boolByte_9 = readu8(payload, arrayPackedCursor_7)
        for boolIndex_8 = boolIndex_8, arrayCount_1 do
            arrayValues_3[boolIndex_8] = band(boolByte_9, 1) ~= 0
            boolByte_9 = rshift(boolByte_9, 1)
        end
        arrayPackedCursor_7 += 1
    end
    decoded_data = arrayValues_3
    return decoded_data, offset
end

local Handler_Net_Booleans_reliable_1: ((player: Player, data: { boolean }) -> ())? = nil
local HandlerToken_Net_Booleans_reliable_1 = 0

function Net_Booleans_reliable_1.On(callback: Net_Booleans_reliable_ServerEventCallback): Connection
    if type(callback) ~= "function" then error(ERR_TYPE) end
    HandlerToken_Net_Booleans_reliable_1 += 1
    local token = HandlerToken_Net_Booleans_reliable_1
    Handler_Net_Booleans_reliable_1 = callback
    return CreateConnection(function()
        if HandlerToken_Net_Booleans_reliable_1 == token then
            HandlerToken_Net_Booleans_reliable_1 += 1
            Handler_Net_Booleans_reliable_1 = nil
        end
    end)
end

RELIABLE_DISPATCH[1] = function(player, payload, payloadLength, offset, decodeBudget)
    if offset >= payloadLength then error(ERR_BOUNDS) end
    local mode = readu8(payload, offset)
    local history = decodeBudget.compression
    if history == nil then history = __nr_newHistory(); decodeBudget.compression = history end
    local decoded_data, nextOffset
    if mode == 0 or mode == 3 then
        decoded_data, nextOffset = Decode_Net_Booleans_reliable_1(payload, payloadLength, offset + 1, decodeBudget)
        __nr_commitFull(history, 1, payload, offset + 1, nextOffset - offset - 1, mode == 3)
    else
        local body, incomingNext = __nr_decompress(history, 1, payload, offset, CompressionEvents[1], mode)
        if body == nil then error("Missing compression baseline") end
        decoded_data, nextOffset = Decode_Net_Booleans_reliable_1(body, len(body), 0, decodeBudget)
        if nextOffset ~= len(body) then error(ERR_BOUNDS) end
        nextOffset = incomingNext
    end
    local callback = Handler_Net_Booleans_reliable_1
    if callback == nil then
        return nextOffset
    end
    xpcall(callback, ReportError, player, decoded_data)
    return nextOffset
end

APIs[1] = Net_Booleans_reliable_1
end
do
local Net_Entities_reliable_2: Net_Entities_reliable_ServerApi = {} :: Net_Entities_reliable_ServerApi
local MESSAGE_ID_Net_Entities_reliable_2 = 2

local function Decode_Net_Entities_reliable_2(payload, payloadLength, offset, decodeBudget)
    decodeBudget = decodeBudget or { remaining = MaxDecodeWork }
    local decoded_data
    local arrayCount_1 = 100
    if arrayCount_1 < 100 then
        error(ERR_SCHEMA)
    end
    if arrayCount_1 > 100 or arrayCount_1 * 6 > payloadLength - offset then error(ERR_BOUNDS) end
    decodeBudget.remaining -= arrayCount_1
    if decodeBudget.remaining < 0 then error(ERR_BOUNDS) end
    local arrayValues_3 = table.create(arrayCount_1)
    local arrayFixedBlock_5 = offset
    local arrayFixedBlockNext_6 = arrayFixedBlock_5 + 600
    if arrayFixedBlockNext_6 > payloadLength then
        error(ERR_BOUNDS)
    end
    offset = arrayFixedBlockNext_6
    local arrayElementBase_7 = arrayFixedBlock_5
    for arrayIndex_2 = 1, arrayCount_1 do
        local arrayValue_4
        arrayValue_4 = { ["id"] = readu8(payload, arrayElementBase_7), ["x"] = readu8(payload, arrayElementBase_7 + 1), ["y"] = readu8(payload, arrayElementBase_7 + 2), ["z"] = readu8(payload, arrayElementBase_7 + 3), ["orientation"] = readu8(payload, arrayElementBase_7 + 4), ["animation"] = readu8(payload, arrayElementBase_7 + 5) }
        arrayValues_3[arrayIndex_2] = arrayValue_4
        arrayElementBase_7 += 6
    end
    decoded_data = arrayValues_3
    return decoded_data, offset
end

local Handler_Net_Entities_reliable_2: ((player: Player, data: { BenchEntity }) -> ())? = nil
local HandlerToken_Net_Entities_reliable_2 = 0

function Net_Entities_reliable_2.On(callback: Net_Entities_reliable_ServerEventCallback): Connection
    if type(callback) ~= "function" then error(ERR_TYPE) end
    HandlerToken_Net_Entities_reliable_2 += 1
    local token = HandlerToken_Net_Entities_reliable_2
    Handler_Net_Entities_reliable_2 = callback
    return CreateConnection(function()
        if HandlerToken_Net_Entities_reliable_2 == token then
            HandlerToken_Net_Entities_reliable_2 += 1
            Handler_Net_Entities_reliable_2 = nil
        end
    end)
end

RELIABLE_DISPATCH[2] = function(player, payload, payloadLength, offset, decodeBudget)
    if offset >= payloadLength then error(ERR_BOUNDS) end
    local mode = readu8(payload, offset)
    local history = decodeBudget.compression
    if history == nil then history = __nr_newHistory(); decodeBudget.compression = history end
    local decoded_data, nextOffset
    if mode == 0 or mode == 3 then
        decoded_data, nextOffset = Decode_Net_Entities_reliable_2(payload, payloadLength, offset + 1, decodeBudget)
        __nr_commitFull(history, 2, payload, offset + 1, nextOffset - offset - 1, mode == 3)
    else
        local body, incomingNext = __nr_decompress(history, 2, payload, offset, CompressionEvents[2], mode)
        if body == nil then error("Missing compression baseline") end
        decoded_data, nextOffset = Decode_Net_Entities_reliable_2(body, len(body), 0, decodeBudget)
        if nextOffset ~= len(body) then error(ERR_BOUNDS) end
        nextOffset = incomingNext
    end
    local callback = Handler_Net_Entities_reliable_2
    if callback == nil then
        return nextOffset
    end
    xpcall(callback, ReportError, player, decoded_data)
    return nextOffset
end

APIs[2] = Net_Entities_reliable_2
end
do
local Net_Vectors_reliable_3: Net_Vectors_reliable_ServerApi = {} :: Net_Vectors_reliable_ServerApi
local MESSAGE_ID_Net_Vectors_reliable_3 = 3

local function Decode_Net_Vectors_reliable_3(payload, payloadLength, offset, decodeBudget)
    decodeBudget = decodeBudget or { remaining = MaxDecodeWork }
    local decoded_data
    local prefixCursor_1 = offset
    local fixedCursor_2 = prefixCursor_1
    local varCursor_3 = fixedCursor_2
    if varCursor_3 > payloadLength then
        error(ERR_BOUNDS)
    end
    if 100 > 100 or 100 * 1 > payloadLength - varCursor_3 then error(ERR_BOUNDS) end
    decodeBudget.remaining -= 100
    if decodeBudget.remaining < 0 then error(ERR_BOUNDS) end
    local arrayValues_5 = table.create(100)
    for arrayIndex_4 = 1, 100 do
        local arrayValue_6
        local vectorNext_7 = varCursor_3 + 6
        if vectorNext_7 > payloadLength then
            error(ERR_BOUNDS)
        end
        local vectorX_8 = readf16(payload, varCursor_3)
        local vectorY_9 = readf16(payload, varCursor_3 + 2)
        local vectorZ_10 = readf16(payload, varCursor_3 + 4)
        arrayValue_6 = Vector3.new(vectorX_8, vectorY_9, vectorZ_10)
        varCursor_3 = vectorNext_7
        arrayValues_5[arrayIndex_4] = arrayValue_6
    end
    decoded_data = arrayValues_5
    offset = varCursor_3
    return decoded_data, offset
end

local Handler_Net_Vectors_reliable_3: ((player: Player, data: { Vector3 }) -> ())? = nil
local HandlerToken_Net_Vectors_reliable_3 = 0

function Net_Vectors_reliable_3.On(callback: Net_Vectors_reliable_ServerEventCallback): Connection
    if type(callback) ~= "function" then error(ERR_TYPE) end
    HandlerToken_Net_Vectors_reliable_3 += 1
    local token = HandlerToken_Net_Vectors_reliable_3
    Handler_Net_Vectors_reliable_3 = callback
    return CreateConnection(function()
        if HandlerToken_Net_Vectors_reliable_3 == token then
            HandlerToken_Net_Vectors_reliable_3 += 1
            Handler_Net_Vectors_reliable_3 = nil
        end
    end)
end

RELIABLE_DISPATCH[3] = function(player, payload, payloadLength, offset, decodeBudget)
    if offset >= payloadLength then error(ERR_BOUNDS) end
    local mode = readu8(payload, offset)
    local history = decodeBudget.compression
    if history == nil then history = __nr_newHistory(); decodeBudget.compression = history end
    local decoded_data, nextOffset
    if mode == 0 or mode == 3 then
        decoded_data, nextOffset = Decode_Net_Vectors_reliable_3(payload, payloadLength, offset + 1, decodeBudget)
        __nr_commitFull(history, 3, payload, offset + 1, nextOffset - offset - 1, mode == 3)
    else
        local body, incomingNext = __nr_decompress(history, 3, payload, offset, CompressionEvents[3], mode)
        if body == nil then error("Missing compression baseline") end
        decoded_data, nextOffset = Decode_Net_Vectors_reliable_3(body, len(body), 0, decodeBudget)
        if nextOffset ~= len(body) then error(ERR_BOUNDS) end
        nextOffset = incomingNext
    end
    local callback = Handler_Net_Vectors_reliable_3
    if callback == nil then
        return nextOffset
    end
    xpcall(callback, ReportError, player, decoded_data)
    return nextOffset
end

APIs[3] = Net_Vectors_reliable_3
end
do
local Net_Strings_reliable_4: Net_Strings_reliable_ServerApi = {} :: Net_Strings_reliable_ServerApi
local MESSAGE_ID_Net_Strings_reliable_4 = 4

local function Decode_Net_Strings_reliable_4(payload, payloadLength, offset, decodeBudget)
    decodeBudget = decodeBudget or { remaining = MaxDecodeWork }
    local decoded_data
    local prefixCursor_1 = offset
    local fixedCursor_2 = prefixCursor_1
    local varCursor_3 = fixedCursor_2
    if varCursor_3 > payloadLength then
        error(ERR_BOUNDS)
    end
    if 100 > 100 or 100 * 1 > payloadLength - varCursor_3 then error(ERR_BOUNDS) end
    decodeBudget.remaining -= 100
    if decodeBudget.remaining < 0 then error(ERR_BOUNDS) end
    local arrayValues_5 = table.create(100)
    for arrayIndex_4 = 1, 100 do
        local arrayValue_6
        local lengthNext_9 = varCursor_3 + 1
        if lengthNext_9 > payloadLength then error(ERR_BOUNDS) end
        local stringLen_7 = readu8(payload, varCursor_3) + 8
        varCursor_3 = lengthNext_9
        if stringLen_7 < 8 then
            error(ERR_SCHEMA)
        end
        if stringLen_7 > 32 then
            error(ERR_SCHEMA)
        end
        local stringNext_8 = varCursor_3 + stringLen_7
        if stringNext_8 > payloadLength then
            error(ERR_BOUNDS)
        end
        arrayValue_6 = readstring(payload, varCursor_3, stringLen_7)
        varCursor_3 = stringNext_8
        arrayValues_5[arrayIndex_4] = arrayValue_6
    end
    decoded_data = arrayValues_5
    offset = varCursor_3
    return decoded_data, offset
end

local Handler_Net_Strings_reliable_4: ((player: Player, data: { string }) -> ())? = nil
local HandlerToken_Net_Strings_reliable_4 = 0

function Net_Strings_reliable_4.On(callback: Net_Strings_reliable_ServerEventCallback): Connection
    if type(callback) ~= "function" then error(ERR_TYPE) end
    HandlerToken_Net_Strings_reliable_4 += 1
    local token = HandlerToken_Net_Strings_reliable_4
    Handler_Net_Strings_reliable_4 = callback
    return CreateConnection(function()
        if HandlerToken_Net_Strings_reliable_4 == token then
            HandlerToken_Net_Strings_reliable_4 += 1
            Handler_Net_Strings_reliable_4 = nil
        end
    end)
end

RELIABLE_DISPATCH[4] = function(player, payload, payloadLength, offset, decodeBudget)
    if offset >= payloadLength then error(ERR_BOUNDS) end
    local mode = readu8(payload, offset)
    local history = decodeBudget.compression
    if history == nil then history = __nr_newHistory(); decodeBudget.compression = history end
    local decoded_data, nextOffset
    if mode == 0 or mode == 3 then
        decoded_data, nextOffset = Decode_Net_Strings_reliable_4(payload, payloadLength, offset + 1, decodeBudget)
        __nr_commitFull(history, 4, payload, offset + 1, nextOffset - offset - 1, mode == 3)
    else
        local body, incomingNext = __nr_decompress(history, 4, payload, offset, CompressionEvents[4], mode)
        if body == nil then error("Missing compression baseline") end
        decoded_data, nextOffset = Decode_Net_Strings_reliable_4(body, len(body), 0, decodeBudget)
        if nextOffset ~= len(body) then error(ERR_BOUNDS) end
        nextOffset = incomingNext
    end
    local callback = Handler_Net_Strings_reliable_4
    if callback == nil then
        return nextOffset
    end
    xpcall(callback, ReportError, player, decoded_data)
    return nextOffset
end

APIs[4] = Net_Strings_reliable_4
end
do
local Net_Mixed_reliable_5: Net_Mixed_reliable_ServerApi = {} :: Net_Mixed_reliable_ServerApi
local MESSAGE_ID_Net_Mixed_reliable_5 = 5

local function Decode_Net_Mixed_reliable_5(payload, payloadLength, offset, decodeBudget)
    local decoded_data
    local prefixCursor_1 = offset
    local lengthNext_3 = prefixCursor_1 + 1
    if lengthNext_3 > payloadLength then error(ERR_BOUNDS) end
    local stringLen_2 = readu8(payload, prefixCursor_1)
    prefixCursor_1 = lengthNext_3
    if stringLen_2 > 32 then
        error(ERR_SCHEMA)
    end
    local fixedCursor_4 = prefixCursor_1
    local varCursor_5 = fixedCursor_4 + 5
    if varCursor_5 > payloadLength then
        error(ERR_BOUNDS)
    end
    local structValue_6 = {}
    local structField_7
    structField_7 = (readu8(payload, fixedCursor_4) :: u8)
    fixedCursor_4 += 1
    structValue_6["id"] = structField_7
    local structField_8
    structField_8 = (readu8(payload, fixedCursor_4) :: u8)
    fixedCursor_4 += 1
    structValue_6["health"] = structField_8
    local structField_9
    local vectorNext_10 = varCursor_5 + 6
    if vectorNext_10 > payloadLength then
        error(ERR_BOUNDS)
    end
    local vectorX_11 = readf16(payload, varCursor_5)
    local vectorY_12 = readf16(payload, varCursor_5 + 2)
    local vectorZ_13 = readf16(payload, varCursor_5 + 4)
    structField_9 = Vector3.new(vectorX_11, vectorY_12, vectorZ_13)
    varCursor_5 = vectorNext_10
    structValue_6["position"] = structField_9
    local structField_14
    local vectorNext_15 = varCursor_5 + 6
    if vectorNext_15 > payloadLength then
        error(ERR_BOUNDS)
    end
    local vectorX_16 = readf16(payload, varCursor_5)
    local vectorY_17 = readf16(payload, varCursor_5 + 2)
    local vectorZ_18 = readf16(payload, varCursor_5 + 4)
    structField_14 = Vector3.new(vectorX_16, vectorY_17, vectorZ_18)
    varCursor_5 = vectorNext_15
    structValue_6["velocity"] = structField_14
    local structField_19
    local stringNext_20 = varCursor_5 + stringLen_2
    if stringNext_20 > payloadLength then
        error(ERR_BOUNDS)
    end
    structField_19 = readstring(payload, varCursor_5, stringLen_2)
    varCursor_5 = stringNext_20
    structValue_6["name"] = structField_19
    local structField_21
    local rawBool_22 = readu8(payload, fixedCursor_4)
    fixedCursor_4 += 1
    structField_21 = rawBool_22 == 1
    structValue_6["isRunning"] = structField_21
    local structField_23
    structField_23 = (readu8(payload, fixedCursor_4) :: u8)
    fixedCursor_4 += 1
    structValue_6["animation"] = structField_23
    local structField_24
    structField_24 = (readu8(payload, fixedCursor_4) :: u8)
    fixedCursor_4 += 1
    structValue_6["team"] = structField_24
    decoded_data = structValue_6
    offset = varCursor_5
    return decoded_data, offset
end

local Handler_Net_Mixed_reliable_5: ((player: Player, data: BenchMixed) -> ())? = nil
local HandlerToken_Net_Mixed_reliable_5 = 0

function Net_Mixed_reliable_5.On(callback: Net_Mixed_reliable_ServerEventCallback): Connection
    if type(callback) ~= "function" then error(ERR_TYPE) end
    HandlerToken_Net_Mixed_reliable_5 += 1
    local token = HandlerToken_Net_Mixed_reliable_5
    Handler_Net_Mixed_reliable_5 = callback
    return CreateConnection(function()
        if HandlerToken_Net_Mixed_reliable_5 == token then
            HandlerToken_Net_Mixed_reliable_5 += 1
            Handler_Net_Mixed_reliable_5 = nil
        end
    end)
end

RELIABLE_DISPATCH[5] = function(player, payload, payloadLength, offset, decodeBudget)
    if offset >= payloadLength then error(ERR_BOUNDS) end
    local mode = readu8(payload, offset)
    local history = decodeBudget.compression
    if history == nil then history = __nr_newHistory(); decodeBudget.compression = history end
    local decoded_data, nextOffset
    if mode == 0 or mode == 3 then
        decoded_data, nextOffset = Decode_Net_Mixed_reliable_5(payload, payloadLength, offset + 1, decodeBudget)
        __nr_commitFull(history, 5, payload, offset + 1, nextOffset - offset - 1, mode == 3)
    else
        local body, incomingNext = __nr_decompress(history, 5, payload, offset, CompressionEvents[5], mode)
        if body == nil then error("Missing compression baseline") end
        decoded_data, nextOffset = Decode_Net_Mixed_reliable_5(body, len(body), 0, decodeBudget)
        if nextOffset ~= len(body) then error(ERR_BOUNDS) end
        nextOffset = incomingNext
    end
    local callback = Handler_Net_Mixed_reliable_5
    if callback == nil then
        return nextOffset
    end
    xpcall(callback, ReportError, player, decoded_data)
    return nextOffset
end

APIs[5] = Net_Mixed_reliable_5
end
do
local Net_SingleValue_reliable_6: Net_SingleValue_reliable_ServerApi = {} :: Net_SingleValue_reliable_ServerApi
local MESSAGE_ID_Net_SingleValue_reliable_6 = 6

local function Decode_Net_SingleValue_reliable_6(payload, payloadLength, offset, decodeBudget)
    local decoded_data
    local fixedBlock_1 = offset
    local fixedBlockNext_2 = fixedBlock_1 + 1
    if fixedBlockNext_2 > payloadLength then
        error(ERR_BOUNDS)
    end
    offset = fixedBlockNext_2
    decoded_data = (readu8(payload, fixedBlock_1) :: u8)
    return decoded_data, offset
end

local Handler_Net_SingleValue_reliable_6: ((player: Player, data: u8) -> ())? = nil
local HandlerToken_Net_SingleValue_reliable_6 = 0

function Net_SingleValue_reliable_6.On(callback: Net_SingleValue_reliable_ServerEventCallback): Connection
    if type(callback) ~= "function" then error(ERR_TYPE) end
    HandlerToken_Net_SingleValue_reliable_6 += 1
    local token = HandlerToken_Net_SingleValue_reliable_6
    Handler_Net_SingleValue_reliable_6 = callback
    return CreateConnection(function()
        if HandlerToken_Net_SingleValue_reliable_6 == token then
            HandlerToken_Net_SingleValue_reliable_6 += 1
            Handler_Net_SingleValue_reliable_6 = nil
        end
    end)
end

RELIABLE_DISPATCH[6] = function(player, payload, payloadLength, offset, decodeBudget)
    if offset >= payloadLength then error(ERR_BOUNDS) end
    local mode = readu8(payload, offset)
    local history = decodeBudget.compression
    if history == nil then history = __nr_newHistory(); decodeBudget.compression = history end
    local decoded_data, nextOffset
    if mode == 0 or mode == 3 then
        decoded_data, nextOffset = Decode_Net_SingleValue_reliable_6(payload, payloadLength, offset + 1, decodeBudget)
        __nr_commitFull(history, 6, payload, offset + 1, nextOffset - offset - 1, mode == 3)
    else
        local body, incomingNext = __nr_decompress(history, 6, payload, offset, CompressionEvents[6], mode)
        if body == nil then error("Missing compression baseline") end
        decoded_data, nextOffset = Decode_Net_SingleValue_reliable_6(body, len(body), 0, decodeBudget)
        if nextOffset ~= len(body) then error(ERR_BOUNDS) end
        nextOffset = incomingNext
    end
    local callback = Handler_Net_SingleValue_reliable_6
    if callback == nil then
        return nextOffset
    end
    xpcall(callback, ReportError, player, decoded_data)
    return nextOffset
end

APIs[6] = Net_SingleValue_reliable_6
end
local function StepReplication()
    FlushReliable()
    FlushReliableTargets()
    FlushUnreliable()
    FlushUnreliableTargets()
end

RunService.Heartbeat:Connect(StepReplication)

local function ReceiveReliable(player, payload)
    if not Admit(player, typeof(payload) == "buffer" and len(payload) or 0, 0) then return end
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
    local decodeBudget = { remaining = MaxDecodeWork }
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
        if not Admit(player, nil, segmentCount) then return end
        remainingMessages -= segmentCount
        for _segmentIndex = 1, segmentCount do
            local nextOffset = dispatch(player, payload, payloadLength, offset, decodeBudget)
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
Reliable.OnServerEvent:Connect(function(...)
    local ok, failure = pcall(ReceiveReliable, ...)
    if not ok then ReportError(failure) end
end)

local function ReceiveUnreliable(player, payload)
    if not Admit(player, typeof(payload) == "buffer" and len(payload) or 0, 0) then return end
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
    local decodeBudget = { remaining = MaxDecodeWork }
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
        if not Admit(player, nil, segmentCount) then return end
        remainingMessages -= segmentCount
        for _segmentIndex = 1, segmentCount do
            local nextOffset = dispatch(player, payload, payloadLength, offset, decodeBudget)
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
Unreliable.OnServerEvent:Connect(function(...)
    local ok, failure = pcall(ReceiveUnreliable, ...)
    if not ok then ReportError(failure) end
end)

FunctionRemote.OnServerInvoke = function(player, payload, ...)
    if not Admit(player, typeof(payload) == "buffer" and len(payload) or 0, 1) then error(ERR_BOUNDS) end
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
    return dispatch(player, payload, payloadLength)
end

local Stats: NetStats = {
    GetReliableDropped = function() return RELIABLE_DROPPED end,
    GetUnreliableDropped = function() return UNRELIABLE_DROPPED end,
    GetReliableQueueSize = function() return RELIABLE_QUEUE_SIZE + RELIABLE_TARGET_COUNT end,
    GetUnreliableQueueSize = function() return UNRELIABLE_QUEUE_SIZE + UNRELIABLE_TARGET_COUNT end,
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
local NetTyped: NetRoot = Net

return table.freeze(NetTyped)
