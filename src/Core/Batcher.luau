--!native
--!optimize 2
-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- Batcher — handles frame-level batching, dynamic segmentation, and rate-limited flushing.

local RunService = game:GetService("RunService")

local Bridge = require(script.Parent.Bridge)

-- [ Constants ]

local IS_SERVER = RunService:IsServer()

-- UnreliableRemoteEvent has a limit around 1000 bytes.
-- We cap at 900 to stay safe.
local RELIABLE_SPLIT_THRESHOLD = 0
local UNRELIABLE_SPLIT_THRESHOLD = 900
local MAX_PACKETS_PER_FRAME = 0 -- 0 means no per-frame cap
local INITIAL_WORKING_SIZE = 65536
local EXACT_BUFFER_POOL_MAX_PER_SIZE = 8
local EXACT_BUFFER_POOL_MAX_SIZE_CLASSES = 64
local EXACT_BUFFER_POOL_MAX_BYTES = 4 * 1024 * 1024
local EXACT_BUFFER_POOL_MAX_BUFFER_SIZE = 512 * 1024
local RELIABLE_RUN_MARKER = 0
local RELIABLE_LONG_RUN_MARKER = 0
local RELIABLE_SHORT_RUN_MAX = 255
local RELIABLE_HEADER_SIZE = 2
local RELIABLE_SHORT_GROUP_HEADER_SIZE = 3
local RELIABLE_LONG_GROUP_HEADER_SIZE = 5
-- High header bits select tracking, delta codec (XOR or byte sub), and transpose; 4095 top-level items per batch
local RELIABLE_DELTA_FLAG = 0x8000
local RELIABLE_TRACKED_FLAG = 0x4000
local RELIABLE_TRANSPOSED_FLAG = 0x2000
local RELIABLE_SUB_FLAG = 0x1000
local RELIABLE_COUNT_MASK = 0x0FFF
local COMPRESSION_GENERAL = 0
local COMPRESSION_TEXT = 1
local COMPRESSION_BITPACKED = 2
local TEXT_DELTA_MIN_ZERO_RATIO = 0.975
local TEXT_TRANSPOSE_SAMPLE_BYTES = 4096
local TRANSPOSE_MIN_ROWS = 16
local TRANSPOSE_MIN_BYTES = 512
local TRANSPOSE_MIN_ZERO_RATIO = 0.25

type Stream = {
	b: buffer,
	capacity: number,
	cursor: number,
	count: number,
	textBytes: number,
	bitpackedBytes: number,
	singleRunPacketId: number, -- 0 = empty, >0 = single reliable id, -1 = mixed ids
	uniformSize: number, -- -1 = mixed sizes, >=0 = common payload size
}

type DeltaEntry = {
	previous: buffer,
	scratch: buffer?,
	len: number,
}

type TransposeShape = {
	offset: number,
	width: number,
	rows: number,
}

local function newStream(cursor: number): Stream
	return {
		b = buffer.create(INITIAL_WORKING_SIZE),
		capacity = INITIAL_WORKING_SIZE,
		cursor = cursor,
		count = 0,
		textBytes = 0,
		bitpackedBytes = 0,
		singleRunPacketId = 0,
		uniformSize = -1,
	}
end

export type DebugStats = {
	reliableCommits: number,
	reliableCommitBytes: number,
	unreliableCommits: number,
	unreliableCommitBytes: number,
	streamGrowths: number,
	streamGrowthBytes: number,
	adapterGcKb: number,
	adapterGcSamples: number,
	sendGcKb: number,
	sendGcSamples: number,
	commitGcKb: number,
	commitGcSamples: number,
	receiveDecodeGcKb: number,
	receiveDecodeGcSamples: number,
	packetDecodeGcKb: number,
	packetDecodeGcSamples: number,
	listenerCallGcKb: number,
	listenerCallGcSamples: number,
	listenerDispatchGcKb: number,
	listenerDispatchGcSamples: number,
	exactBufferPoolHits: number,
	exactBufferPoolMisses: number,
	exactBufferPoolAcceptedReleases: number,
	exactBufferPoolRejectedBySizeCap: number,
	exactBufferPoolRejectedByPerSizeCap: number,
	exactBufferPoolRejectedBySizeClassCap: number,
	exactBufferPoolRejectedByTotalByteCap: number,
	exactBufferPoolBytes: number,
	exactBufferPoolSizeClasses: number,
	groupedRuns: number,
	groupedPackets: number,
	groupedHeaderBytesSaved: number,
	ungroupedPackets: number,
	groupedDecodeBytes: number,
	deltaEncoded: number,
	deltaDecoded: number,
	deltaSkipped: number,
	deltaInputBytes: number,
	deltaZeroBytes: number,
	deltaStoredBytes: number,
	deltaRawChosen: number,
	deltaXorChosen: number,
	deltaSubChosen: number,
	deltaTransposed: number,
	deltaTransposedBytes: number,
}

export type DebugGcBucket =
	"adapter"
	| "send"
	| "commit"
	| "receiveDecode"
	| "packetDecode"
	| "listenerCall"
	| "listenerDispatch"

local serverReliableStream = newStream(2)
local serverUnreliableStream = newStream(4)
local serverReliableBatches: { buffer } = {}
local serverUnreliableBatches: { buffer } = {}

local clientReliableStreams: { [Player]: Stream } = {}
local clientUnreliableStreams: { [Player]: Stream } = {}
local clientReliableBatches: { [Player]: { buffer } } = {}
local clientUnreliableBatches: { [Player]: { buffer } } = {}

local broadcastReliableStream = newStream(2)
local broadcastReliableBatches: { buffer } = {}

local serverSeqCounters: { [Player]: number } = {}
local clientSeqCounter: number = 0

local lastReceivedSeq: { [Player]: number } = {}
local lastServerSeq: number = 0
local clientReliableOutDelta: DeltaEntry? = nil
local clientReliableInDeltaByPlayer: { [Player]: DeltaEntry } = {}
local serverReliableOutDeltaByPlayer: { [Player]: DeltaEntry } = {}
local serverReliableInDelta: DeltaEntry? = nil

local packetFixedSizes: { [number]: number } = {}
local packetCompressionProfiles: { [number]: number } = {}
local batchCompressionProfiles: { [buffer]: number } = {}
local batchTransposeShapes: { [buffer]: TransposeShape } = {}
local exactBufferPool: { [number]: { buffer } } = {}
local exactBufferReleaseQueue: { buffer } = {}
local exactBufferPoolBytes = 0
local exactBufferPoolSizeClasses = 0

local function freshDebugStats(): DebugStats
	-- The benchmark JSON reads these names directly, so this stays flat
	return {
		reliableCommits = 0,
		reliableCommitBytes = 0,
		unreliableCommits = 0,
		unreliableCommitBytes = 0,
		streamGrowths = 0,
		streamGrowthBytes = 0,
		adapterGcKb = 0,
		adapterGcSamples = 0,
		sendGcKb = 0,
		sendGcSamples = 0,
		commitGcKb = 0,
		commitGcSamples = 0,
		receiveDecodeGcKb = 0,
		receiveDecodeGcSamples = 0,
		packetDecodeGcKb = 0,
		packetDecodeGcSamples = 0,
		listenerCallGcKb = 0,
		listenerCallGcSamples = 0,
		listenerDispatchGcKb = 0,
		listenerDispatchGcSamples = 0,
		exactBufferPoolHits = 0,
		exactBufferPoolMisses = 0,
		exactBufferPoolAcceptedReleases = 0,
		exactBufferPoolRejectedBySizeCap = 0,
		exactBufferPoolRejectedByPerSizeCap = 0,
		exactBufferPoolRejectedBySizeClassCap = 0,
		exactBufferPoolRejectedByTotalByteCap = 0,
		exactBufferPoolBytes = 0,
		exactBufferPoolSizeClasses = 0,
		groupedRuns = 0,
		groupedPackets = 0,
		groupedHeaderBytesSaved = 0,
		ungroupedPackets = 0,
		groupedDecodeBytes = 0,
		deltaEncoded = 0,
		deltaDecoded = 0,
		deltaSkipped = 0,
		deltaInputBytes = 0,
		deltaZeroBytes = 0,
		deltaStoredBytes = 0,
		deltaRawChosen = 0,
		deltaXorChosen = 0,
		deltaSubChosen = 0,
		deltaTransposed = 0,
		deltaTransposedBytes = 0,
	}
end

local debugStats: DebugStats = freshDebugStats()
local debugGcEnabled = false

local Batcher = {}
Batcher._debugGcEnabled = false

function Batcher.registerFixedSize(id: number, size: number)
	packetFixedSizes[id] = size
end

function Batcher.registerCompressionProfile(id: number, profile: string)
	if profile == "text" then
		packetCompressionProfiles[id] = COMPRESSION_TEXT
	elseif profile == "bitpacked" then
		packetCompressionProfiles[id] = COMPRESSION_BITPACKED
	else
		packetCompressionProfiles[id] = nil
	end
end

export type BatchingConfig = {
	reliableThreshold: number?,
	unreliableThreshold: number?,
	maxPacketsPerFrame: number?,
}

function Batcher.configure(config: BatchingConfig)
	if config.reliableThreshold then
		RELIABLE_SPLIT_THRESHOLD = config.reliableThreshold
	end
	if config.unreliableThreshold then
		UNRELIABLE_SPLIT_THRESHOLD = config.unreliableThreshold
	end
	if config.maxPacketsPerFrame ~= nil then
		MAX_PACKETS_PER_FRAME = config.maxPacketsPerFrame
	end
end

local function recordCommit(reliable: boolean, byteCount: number)
	if reliable then
		debugStats.reliableCommits += 1
		debugStats.reliableCommitBytes += byteCount
	else
		debugStats.unreliableCommits += 1
		debugStats.unreliableCommitBytes += byteCount
	end
end

local function recordGcDelta(bucket: DebugGcBucket, deltaKb: number)
	if bucket == "adapter" then
		debugStats.adapterGcKb += deltaKb
		debugStats.adapterGcSamples += 1
	elseif bucket == "send" then
		debugStats.sendGcKb += deltaKb
		debugStats.sendGcSamples += 1
	elseif bucket == "commit" then
		debugStats.commitGcKb += deltaKb
		debugStats.commitGcSamples += 1
	elseif bucket == "receiveDecode" then
		debugStats.receiveDecodeGcKb += deltaKb
		debugStats.receiveDecodeGcSamples += 1
	elseif bucket == "packetDecode" then
		debugStats.packetDecodeGcKb += deltaKb
		debugStats.packetDecodeGcSamples += 1
	elseif bucket == "listenerCall" then
		debugStats.listenerCallGcKb += deltaKb
		debugStats.listenerCallGcSamples += 1
	elseif bucket == "listenerDispatch" then
		debugStats.listenerDispatchGcKb += deltaKb
		debugStats.listenerDispatchGcSamples += 1
	end
end

function Batcher.setDebugGcEnabled(enabled: boolean)
	debugGcEnabled = enabled
	Batcher._debugGcEnabled = enabled
end

function Batcher.beginDebugGc(): number?
	if not debugGcEnabled then
		return nil
	end

	return gcinfo()
end

function Batcher.recordDebugGc(bucket: DebugGcBucket, beforeKb: number?)
	if not debugGcEnabled or beforeKb == nil then
		return
	end

	recordGcDelta(bucket, gcinfo() - beforeKb)
end

function Batcher.getDebugStats(): DebugStats
	local stats = table.clone(debugStats) :: DebugStats
	stats.exactBufferPoolBytes = exactBufferPoolBytes
	stats.exactBufferPoolSizeClasses = exactBufferPoolSizeClasses
	return stats
end

function Batcher.resetDebugStats()
	debugStats = freshDebugStats()
end

local function acquireExactBuffer(size: number): buffer
	local bucket = exactBufferPool[size]
	if bucket then
		local index = #bucket
		local pooled = bucket[index]
		if pooled then
			bucket[index] = nil
			exactBufferPoolBytes -= size
			debugStats.exactBufferPoolHits += 1
			return pooled
		end
	end

	debugStats.exactBufferPoolMisses += 1
	return buffer.create(size)
end

local function reserveExactBufferSizeClass(): boolean
	if exactBufferPoolSizeClasses < EXACT_BUFFER_POOL_MAX_SIZE_CLASSES then
		return true
	end

	for size, bucket in exactBufferPool do
		if #bucket == 0 then
			exactBufferPool[size] = nil
			exactBufferPoolSizeClasses -= 1
			return true
		end
	end

	return false
end

local function releaseExactBuffer(b: buffer)
	batchCompressionProfiles[b] = nil
	batchTransposeShapes[b] = nil
	local size = buffer.len(b)
	if size > EXACT_BUFFER_POOL_MAX_BUFFER_SIZE then
		debugStats.exactBufferPoolRejectedBySizeCap += 1
		return
	end

	if exactBufferPoolBytes + size > EXACT_BUFFER_POOL_MAX_BYTES then
		debugStats.exactBufferPoolRejectedByTotalByteCap += 1
		return
	end

	local bucket = exactBufferPool[size]
	if not bucket then
		if not reserveExactBufferSizeClass() then
			debugStats.exactBufferPoolRejectedBySizeClassCap += 1
			return
		end

		bucket = table.create(EXACT_BUFFER_POOL_MAX_PER_SIZE)
		exactBufferPool[size] = bucket
		exactBufferPoolSizeClasses += 1
	elseif #bucket >= EXACT_BUFFER_POOL_MAX_PER_SIZE then
		debugStats.exactBufferPoolRejectedByPerSizeCap += 1
		return
	end

	table.insert(bucket, b)
	exactBufferPoolBytes += size
	debugStats.exactBufferPoolAcceptedReleases += 1
end

local function deferExactBufferRelease(b: buffer)
	table.insert(exactBufferReleaseQueue, b)
end

local function drainExactBufferReleaseQueue()
	for _, batch in exactBufferReleaseQueue do
		releaseExactBuffer(batch)
	end

	table.clear(exactBufferReleaseQueue)
end

local function releaseQueuedBatches(batches: { buffer }?)
	if not batches then
		return
	end

	for _, batch in batches do
		releaseExactBuffer(batch)
	end

	table.clear(batches)
end

local function readReliableHeader(b: buffer): (number, boolean, boolean, boolean, boolean)
	local header = buffer.readu16(b, 0)
	return bit32.band(header, RELIABLE_COUNT_MASK),
		bit32.band(header, RELIABLE_TRACKED_FLAG) ~= 0,
		bit32.band(header, RELIABLE_DELTA_FLAG) ~= 0,
		bit32.band(header, RELIABLE_TRANSPOSED_FLAG) ~= 0,
		bit32.band(header, RELIABLE_SUB_FLAG) ~= 0
end

local function writeReliableHeader(b: buffer, itemCount: number, flags: number)
	buffer.writeu16(b, 0, bit32.bor(flags, bit32.band(itemCount, RELIABLE_COUNT_MASK)))
end

local function getDeltaBuffer(existing: buffer?, len: number): buffer
	if existing and buffer.len(existing) >= len then
		return existing
	end

	return buffer.create(len)
end

local function storeDeltaOriginal(entry: DeltaEntry?, src: buffer, len: number): DeltaEntry
	local previous = getDeltaBuffer(if entry then entry.previous else nil, len)
	buffer.copy(previous, 0, src, 0, len)
	debugStats.deltaStoredBytes += len

	if entry then
		entry.previous = previous
		entry.len = len
		return entry
	end

	return {
		previous = previous,
		scratch = nil,
		len = len,
	}
end

local function xorBufferTo(src: buffer, previous: buffer, dst: buffer, len: number)
	-- header stays raw so the receiver can decide whether delta decode is allowed
	if len <= RELIABLE_HEADER_SIZE then
		return
	end

	local end16 = len - ((len - RELIABLE_HEADER_SIZE) % 16)
	for offset = RELIABLE_HEADER_SIZE, end16 - 16, 16 do
		buffer.writeu32(dst, offset, bit32.bxor(buffer.readu32(src, offset), buffer.readu32(previous, offset)))
		buffer.writeu32(
			dst,
			offset + 4,
			bit32.bxor(buffer.readu32(src, offset + 4), buffer.readu32(previous, offset + 4))
		)
		buffer.writeu32(
			dst,
			offset + 8,
			bit32.bxor(buffer.readu32(src, offset + 8), buffer.readu32(previous, offset + 8))
		)
		buffer.writeu32(
			dst,
			offset + 12,
			bit32.bxor(buffer.readu32(src, offset + 12), buffer.readu32(previous, offset + 12))
		)
	end

	local wordEnd = len - ((len - RELIABLE_HEADER_SIZE) % 4)
	for offset = end16, wordEnd - 4, 4 do
		buffer.writeu32(dst, offset, bit32.bxor(buffer.readu32(src, offset), buffer.readu32(previous, offset)))
	end

	for offset = wordEnd, len - 1 do
		buffer.writeu8(dst, offset, bit32.bxor(buffer.readu8(src, offset), buffer.readu8(previous, offset)))
	end
end

local function xorBufferToCountZeros(src: buffer, previous: buffer, dst: buffer, len: number): number
	local zeroBytes = 0
	if len <= RELIABLE_HEADER_SIZE then
		return zeroBytes
	end

	local end16 = len - ((len - RELIABLE_HEADER_SIZE) % 16)
	for offset = RELIABLE_HEADER_SIZE, end16 - 16, 16 do
		local e0 = bit32.bxor(buffer.readu32(src, offset), buffer.readu32(previous, offset))
		local e1 = bit32.bxor(buffer.readu32(src, offset + 4), buffer.readu32(previous, offset + 4))
		local e2 = bit32.bxor(buffer.readu32(src, offset + 8), buffer.readu32(previous, offset + 8))
		local e3 = bit32.bxor(buffer.readu32(src, offset + 12), buffer.readu32(previous, offset + 12))
		buffer.writeu32(dst, offset, e0)
		buffer.writeu32(dst, offset + 4, e1)
		buffer.writeu32(dst, offset + 8, e2)
		buffer.writeu32(dst, offset + 12, e3)

		-- SWAR zero-byte lanes stay strictly below 2^32 to avoid double-to-u32 overflow
		local z0 = bit32.band(bit32.bnot(bit32.bor(bit32.band(e0, 0x7F7F7F7F) + 0x7F7F7F7F, e0)), 0x80808080)
		local z1 = bit32.band(bit32.bnot(bit32.bor(bit32.band(e1, 0x7F7F7F7F) + 0x7F7F7F7F, e1)), 0x80808080)
		local z2 = bit32.band(bit32.bnot(bit32.bor(bit32.band(e2, 0x7F7F7F7F) + 0x7F7F7F7F, e2)), 0x80808080)
		local z3 = bit32.band(bit32.bnot(bit32.bor(bit32.band(e3, 0x7F7F7F7F) + 0x7F7F7F7F, e3)), 0x80808080)
		local sum = bit32.rshift(z0, 7) + bit32.rshift(z1, 7) + bit32.rshift(z2, 7) + bit32.rshift(z3, 7)
		sum += bit32.rshift(sum, 16)
		zeroBytes += bit32.band(sum + bit32.rshift(sum, 8), 0x1F)
	end

	local wordEnd = len - ((len - RELIABLE_HEADER_SIZE) % 4)
	for offset = end16, wordEnd - 4, 4 do
		local encoded = bit32.bxor(buffer.readu32(src, offset), buffer.readu32(previous, offset))
		buffer.writeu32(dst, offset, encoded)
		local z = bit32.band(bit32.bnot(bit32.bor(bit32.band(encoded, 0x7F7F7F7F) + 0x7F7F7F7F, encoded)), 0x80808080)
		local sum = bit32.rshift(z, 7)
		sum += bit32.rshift(sum, 16)
		zeroBytes += bit32.band(sum + bit32.rshift(sum, 8), 0x07)
	end

	for offset = wordEnd, len - 1 do
		local encoded = bit32.bxor(buffer.readu8(src, offset), buffer.readu8(previous, offset))
		buffer.writeu8(dst, offset, encoded)
		if encoded == 0 then
			zeroBytes += 1
		end
	end

	return zeroBytes
end

local function subBufferTo(src: buffer, previous: buffer, dst: buffer, len: number): boolean
	if len <= RELIABLE_HEADER_SIZE then
		return false
	end

	local anyNonZero = 0
	local end16 = len - ((len - RELIABLE_HEADER_SIZE) % 16)
	for offset = RELIABLE_HEADER_SIZE, end16 - 16, 16 do
		local a0, b0 = buffer.readu32(src, offset), buffer.readu32(previous, offset)
		-- SWAR lane sub keeps borrow inside each byte so words stay in [0x01010101, 0xFFFFFFFF]
		local d0 = bit32.bxor(
			bit32.bor(a0, 0x80808080) - bit32.band(b0, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a0, b0)), 0x80808080)
		)
		buffer.writeu32(dst, offset, d0)

		local a1, b1 = buffer.readu32(src, offset + 4), buffer.readu32(previous, offset + 4)
		local d1 = bit32.bxor(
			bit32.bor(a1, 0x80808080) - bit32.band(b1, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a1, b1)), 0x80808080)
		)
		buffer.writeu32(dst, offset + 4, d1)

		local a2, b2 = buffer.readu32(src, offset + 8), buffer.readu32(previous, offset + 8)
		local d2 = bit32.bxor(
			bit32.bor(a2, 0x80808080) - bit32.band(b2, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a2, b2)), 0x80808080)
		)
		buffer.writeu32(dst, offset + 8, d2)

		local a3, b3 = buffer.readu32(src, offset + 12), buffer.readu32(previous, offset + 12)
		local d3 = bit32.bxor(
			bit32.bor(a3, 0x80808080) - bit32.band(b3, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a3, b3)), 0x80808080)
		)
		buffer.writeu32(dst, offset + 12, d3)

		anyNonZero = bit32.bor(anyNonZero, bit32.bor(bit32.bor(d0, d1), bit32.bor(d2, d3)))
	end

	local wordEnd = len - ((len - RELIABLE_HEADER_SIZE) % 4)
	for offset = end16, wordEnd - 4, 4 do
		local a, b = buffer.readu32(src, offset), buffer.readu32(previous, offset)
		local d = bit32.bxor(
			bit32.bor(a, 0x80808080) - bit32.band(b, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a, b)), 0x80808080)
		)
		buffer.writeu32(dst, offset, d)
		anyNonZero = bit32.bor(anyNonZero, d)
	end

	for offset = wordEnd, len - 1 do
		local d = bit32.band(buffer.readu8(src, offset) - buffer.readu8(previous, offset), 0xFF)
		buffer.writeu8(dst, offset, d)
		anyNonZero = bit32.bor(anyNonZero, d)
	end

	return anyNonZero ~= 0
end

local function subBufferToCountZeros(src: buffer, previous: buffer, dst: buffer, len: number): number
	local zeroBytes = 0
	if len <= RELIABLE_HEADER_SIZE then
		return zeroBytes
	end

	local end16 = len - ((len - RELIABLE_HEADER_SIZE) % 16)
	for offset = RELIABLE_HEADER_SIZE, end16 - 16, 16 do
		local a0, b0 = buffer.readu32(src, offset), buffer.readu32(previous, offset)
		local d0 = bit32.bxor(
			bit32.bor(a0, 0x80808080) - bit32.band(b0, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a0, b0)), 0x80808080)
		)
		buffer.writeu32(dst, offset, d0)

		local a1, b1 = buffer.readu32(src, offset + 4), buffer.readu32(previous, offset + 4)
		local d1 = bit32.bxor(
			bit32.bor(a1, 0x80808080) - bit32.band(b1, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a1, b1)), 0x80808080)
		)
		buffer.writeu32(dst, offset + 4, d1)

		local a2, b2 = buffer.readu32(src, offset + 8), buffer.readu32(previous, offset + 8)
		local d2 = bit32.bxor(
			bit32.bor(a2, 0x80808080) - bit32.band(b2, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a2, b2)), 0x80808080)
		)
		buffer.writeu32(dst, offset + 8, d2)

		local a3, b3 = buffer.readu32(src, offset + 12), buffer.readu32(previous, offset + 12)
		local d3 = bit32.bxor(
			bit32.bor(a3, 0x80808080) - bit32.band(b3, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a3, b3)), 0x80808080)
		)
		buffer.writeu32(dst, offset + 12, d3)

		local z0 = bit32.band(bit32.bnot(bit32.bor(bit32.band(d0, 0x7F7F7F7F) + 0x7F7F7F7F, d0)), 0x80808080)
		local z1 = bit32.band(bit32.bnot(bit32.bor(bit32.band(d1, 0x7F7F7F7F) + 0x7F7F7F7F, d1)), 0x80808080)
		local z2 = bit32.band(bit32.bnot(bit32.bor(bit32.band(d2, 0x7F7F7F7F) + 0x7F7F7F7F, d2)), 0x80808080)
		local z3 = bit32.band(bit32.bnot(bit32.bor(bit32.band(d3, 0x7F7F7F7F) + 0x7F7F7F7F, d3)), 0x80808080)
		local sum = bit32.rshift(z0, 7) + bit32.rshift(z1, 7) + bit32.rshift(z2, 7) + bit32.rshift(z3, 7)
		sum += bit32.rshift(sum, 16)
		zeroBytes += bit32.band(sum + bit32.rshift(sum, 8), 0x1F)
	end

	local wordEnd = len - ((len - RELIABLE_HEADER_SIZE) % 4)
	for offset = end16, wordEnd - 4, 4 do
		local a, b = buffer.readu32(src, offset), buffer.readu32(previous, offset)
		local d = bit32.bxor(
			bit32.bor(a, 0x80808080) - bit32.band(b, 0x7F7F7F7F),
			bit32.band(bit32.bnot(bit32.bxor(a, b)), 0x80808080)
		)
		buffer.writeu32(dst, offset, d)
		local z = bit32.band(bit32.bnot(bit32.bor(bit32.band(d, 0x7F7F7F7F) + 0x7F7F7F7F, d)), 0x80808080)
		local sum = bit32.rshift(z, 7)
		sum += bit32.rshift(sum, 16)
		zeroBytes += bit32.band(sum + bit32.rshift(sum, 8), 0x07)
	end

	for offset = wordEnd, len - 1 do
		local d = bit32.band(buffer.readu8(src, offset) - buffer.readu8(previous, offset), 0xFF)
		buffer.writeu8(dst, offset, d)
		if d == 0 then
			zeroBytes += 1
		end
	end

	return zeroBytes
end

local function addBufferTo(src: buffer, previous: buffer, dst: buffer, len: number)
	if len <= RELIABLE_HEADER_SIZE then
		return
	end

	local end16 = len - ((len - RELIABLE_HEADER_SIZE) % 16)
	for offset = RELIABLE_HEADER_SIZE, end16 - 16, 16 do
		local a0, b0 = buffer.readu32(src, offset), buffer.readu32(previous, offset)
		buffer.writeu32(
			dst,
			offset,
			bit32.bxor(
				bit32.band(a0, 0x7F7F7F7F) + bit32.band(b0, 0x7F7F7F7F),
				bit32.band(bit32.bxor(a0, b0), 0x80808080)
			)
		)
		local a1, b1 = buffer.readu32(src, offset + 4), buffer.readu32(previous, offset + 4)
		buffer.writeu32(
			dst,
			offset + 4,
			bit32.bxor(
				bit32.band(a1, 0x7F7F7F7F) + bit32.band(b1, 0x7F7F7F7F),
				bit32.band(bit32.bxor(a1, b1), 0x80808080)
			)
		)
		local a2, b2 = buffer.readu32(src, offset + 8), buffer.readu32(previous, offset + 8)
		buffer.writeu32(
			dst,
			offset + 8,
			bit32.bxor(
				bit32.band(a2, 0x7F7F7F7F) + bit32.band(b2, 0x7F7F7F7F),
				bit32.band(bit32.bxor(a2, b2), 0x80808080)
			)
		)
		local a3, b3 = buffer.readu32(src, offset + 12), buffer.readu32(previous, offset + 12)
		buffer.writeu32(
			dst,
			offset + 12,
			bit32.bxor(
				bit32.band(a3, 0x7F7F7F7F) + bit32.band(b3, 0x7F7F7F7F),
				bit32.band(bit32.bxor(a3, b3), 0x80808080)
			)
		)
	end

	local wordEnd = len - ((len - RELIABLE_HEADER_SIZE) % 4)
	for offset = end16, wordEnd - 4, 4 do
		local a, b = buffer.readu32(src, offset), buffer.readu32(previous, offset)
		buffer.writeu32(
			dst,
			offset,
			bit32.bxor(bit32.band(a, 0x7F7F7F7F) + bit32.band(b, 0x7F7F7F7F), bit32.band(bit32.bxor(a, b), 0x80808080))
		)
	end

	for offset = wordEnd, len - 1 do
		buffer.writeu8(dst, offset, bit32.band(buffer.readu8(src, offset) + buffer.readu8(previous, offset), 0xFF))
	end
end

local function countXorZeroBytes(current: buffer, previous: buffer, len: number, maxNonZero: number?): number
	local zeroBytes = 0
	if len <= RELIABLE_HEADER_SIZE then
		return zeroBytes
	end

	local nonZeroBytes = 0
	local end16 = len - ((len - RELIABLE_HEADER_SIZE) % 16)
	for offset = RELIABLE_HEADER_SIZE, end16 - 16, 16 do
		local e0 = bit32.bxor(buffer.readu32(current, offset), buffer.readu32(previous, offset))
		local e1 = bit32.bxor(buffer.readu32(current, offset + 4), buffer.readu32(previous, offset + 4))
		local e2 = bit32.bxor(buffer.readu32(current, offset + 8), buffer.readu32(previous, offset + 8))
		local e3 = bit32.bxor(buffer.readu32(current, offset + 12), buffer.readu32(previous, offset + 12))

		local z0 = bit32.band(bit32.bnot(bit32.bor(bit32.band(e0, 0x7F7F7F7F) + 0x7F7F7F7F, e0)), 0x80808080)
		local z1 = bit32.band(bit32.bnot(bit32.bor(bit32.band(e1, 0x7F7F7F7F) + 0x7F7F7F7F, e1)), 0x80808080)
		local z2 = bit32.band(bit32.bnot(bit32.bor(bit32.band(e2, 0x7F7F7F7F) + 0x7F7F7F7F, e2)), 0x80808080)
		local z3 = bit32.band(bit32.bnot(bit32.bor(bit32.band(e3, 0x7F7F7F7F) + 0x7F7F7F7F, e3)), 0x80808080)
		local sum = bit32.rshift(z0, 7) + bit32.rshift(z1, 7) + bit32.rshift(z2, 7) + bit32.rshift(z3, 7)
		sum += bit32.rshift(sum, 16)
		local z = bit32.band(sum + bit32.rshift(sum, 8), 0x1F)
		zeroBytes += z

		if maxNonZero then
			nonZeroBytes += 16 - z
			if nonZeroBytes > maxNonZero then
				return zeroBytes
			end
		end
	end

	local wordEnd = len - ((len - RELIABLE_HEADER_SIZE) % 4)
	for offset = end16, wordEnd - 4, 4 do
		local encoded = bit32.bxor(buffer.readu32(current, offset), buffer.readu32(previous, offset))
		local z = bit32.band(bit32.bnot(bit32.bor(bit32.band(encoded, 0x7F7F7F7F) + 0x7F7F7F7F, encoded)), 0x80808080)
		local sum = bit32.rshift(z, 7)
		sum += bit32.rshift(sum, 16)
		zeroBytes += bit32.band(sum + bit32.rshift(sum, 8), 0x07)
	end

	for offset = wordEnd, len - 1 do
		if bit32.bxor(buffer.readu8(current, offset), buffer.readu8(previous, offset)) == 0 then
			zeroBytes += 1
		end
	end

	return zeroBytes
end

local function transposeMatrixTo(
	src: buffer,
	srcOffset: number,
	srcRows: number,
	srcCols: number,
	dst: buffer,
	dstOffset: number
): boolean
	local matrixLen = srcRows * srcCols
	if src == dst or srcOffset + matrixLen > buffer.len(src) or dstOffset + matrixLen > buffer.len(dst) then
		return false
	end

	local fullRows = srcRows - (srcRows % 4)
	local fullCols = srcCols - (srcCols % 4)
	local stride1 = srcCols
	local stride2 = srcCols * 2
	local stride3 = srcCols * 3
	local stride4 = srcCols * 4
	local dstStride1 = srcRows
	local dstStride2 = srcRows * 2
	local dstStride3 = srcRows * 3

	-- 4x4 byte-block butterfly keeps 2-arg bit32 calls on FASTCALL2
	for col = 0, fullCols - 1, 4 do
		local dstBase = dstOffset + col * srcRows
		local srcPos = srcOffset + col
		for row = 0, fullRows - 1, 4 do
			local w0 = buffer.readu32(src, srcPos)
			local w1 = buffer.readu32(src, srcPos + stride1)
			local w2 = buffer.readu32(src, srcPos + stride2)
			local w3 = buffer.readu32(src, srcPos + stride3)
			srcPos += stride4

			local t0 = bit32.bor(bit32.band(w0, 0x00FF00FF), bit32.lshift(bit32.band(w1, 0x00FF00FF), 8))
			local t1 = bit32.bor(bit32.band(bit32.rshift(w0, 8), 0x00FF00FF), bit32.band(w1, 0xFF00FF00))
			local t2 = bit32.bor(bit32.band(w2, 0x00FF00FF), bit32.lshift(bit32.band(w3, 0x00FF00FF), 8))
			local t3 = bit32.bor(bit32.band(bit32.rshift(w2, 8), 0x00FF00FF), bit32.band(w3, 0xFF00FF00))

			local dstPos = dstBase + row
			buffer.writeu32(dst, dstPos, bit32.bor(bit32.band(t0, 0xFFFF), bit32.lshift(t2, 16)))
			buffer.writeu32(dst, dstPos + dstStride1, bit32.bor(bit32.band(t1, 0xFFFF), bit32.lshift(t3, 16)))
			buffer.writeu32(dst, dstPos + dstStride2, bit32.bor(bit32.rshift(t0, 16), bit32.band(t2, 0xFFFF0000)))
			buffer.writeu32(dst, dstPos + dstStride3, bit32.bor(bit32.rshift(t1, 16), bit32.band(t3, 0xFFFF0000)))
		end
	end

	for col = fullCols, srcCols - 1 do
		local dstBase = dstOffset + col * srcRows
		local srcPos = srcOffset + col
		for row = 0, srcRows - 1 do
			buffer.writeu8(dst, dstBase + row, buffer.readu8(src, srcPos))
			srcPos += srcCols
		end
	end

	for row = fullRows, srcRows - 1 do
		local srcBase = srcOffset + row * srcCols
		local dstBase = dstOffset + row
		for col = 0, fullCols - 1 do
			buffer.writeu8(dst, dstBase + col * srcRows, buffer.readu8(src, srcBase + col))
		end
	end

	return true
end

local function subTransposeMatrixTo(
	current: buffer,
	previous: buffer,
	dst: buffer,
	offset: number,
	srcRows: number,
	srcCols: number
): (boolean, boolean)
	local matrixLen = srcRows * srcCols
	if
		current == dst
		or previous == dst
		or offset + matrixLen > buffer.len(current)
		or offset + matrixLen > buffer.len(previous)
		or offset + matrixLen > buffer.len(dst)
	then
		return false, false
	end

	local fullRows = srcRows - (srcRows % 4)
	local fullCols = srcCols - (srcCols % 4)
	local stride1 = srcCols
	local stride2 = srcCols * 2
	local stride3 = srcCols * 3
	local stride4 = srcCols * 4
	local dstStride1 = srcRows
	local dstStride2 = srcRows * 2
	local dstStride3 = srcRows * 3
	local anyNonZero = 0

	for col = 0, fullCols - 1, 4 do
		local dstBase = offset + col * srcRows
		local srcPos = offset + col
		for row = 0, fullRows - 1, 4 do
			local a0, b0 = buffer.readu32(current, srcPos), buffer.readu32(previous, srcPos)
			local w0 = bit32.bxor(
				bit32.bor(a0, 0x80808080) - bit32.band(b0, 0x7F7F7F7F),
				bit32.band(bit32.bnot(bit32.bxor(a0, b0)), 0x80808080)
			)
			local a1, b1 = buffer.readu32(current, srcPos + stride1), buffer.readu32(previous, srcPos + stride1)
			local w1 = bit32.bxor(
				bit32.bor(a1, 0x80808080) - bit32.band(b1, 0x7F7F7F7F),
				bit32.band(bit32.bnot(bit32.bxor(a1, b1)), 0x80808080)
			)
			local a2, b2 = buffer.readu32(current, srcPos + stride2), buffer.readu32(previous, srcPos + stride2)
			local w2 = bit32.bxor(
				bit32.bor(a2, 0x80808080) - bit32.band(b2, 0x7F7F7F7F),
				bit32.band(bit32.bnot(bit32.bxor(a2, b2)), 0x80808080)
			)
			local a3, b3 = buffer.readu32(current, srcPos + stride3), buffer.readu32(previous, srcPos + stride3)
			local w3 = bit32.bxor(
				bit32.bor(a3, 0x80808080) - bit32.band(b3, 0x7F7F7F7F),
				bit32.band(bit32.bnot(bit32.bxor(a3, b3)), 0x80808080)
			)
			srcPos += stride4

			anyNonZero = bit32.bor(anyNonZero, bit32.bor(bit32.bor(w0, w1), bit32.bor(w2, w3)))

			local t0 = bit32.bor(bit32.band(w0, 0x00FF00FF), bit32.lshift(bit32.band(w1, 0x00FF00FF), 8))
			local t1 = bit32.bor(bit32.band(bit32.rshift(w0, 8), 0x00FF00FF), bit32.band(w1, 0xFF00FF00))
			local t2 = bit32.bor(bit32.band(w2, 0x00FF00FF), bit32.lshift(bit32.band(w3, 0x00FF00FF), 8))
			local t3 = bit32.bor(bit32.band(bit32.rshift(w2, 8), 0x00FF00FF), bit32.band(w3, 0xFF00FF00))

			local dstPos = dstBase + row
			buffer.writeu32(dst, dstPos, bit32.bor(bit32.band(t0, 0xFFFF), bit32.lshift(t2, 16)))
			buffer.writeu32(dst, dstPos + dstStride1, bit32.bor(bit32.band(t1, 0xFFFF), bit32.lshift(t3, 16)))
			buffer.writeu32(dst, dstPos + dstStride2, bit32.bor(bit32.rshift(t0, 16), bit32.band(t2, 0xFFFF0000)))
			buffer.writeu32(dst, dstPos + dstStride3, bit32.bor(bit32.rshift(t1, 16), bit32.band(t3, 0xFFFF0000)))
		end
	end

	for col = fullCols, srcCols - 1 do
		local dstBase = offset + col * srcRows
		local srcPos = offset + col
		for row = 0, srcRows - 1 do
			local d = bit32.band(buffer.readu8(current, srcPos) - buffer.readu8(previous, srcPos), 0xFF)
			anyNonZero = bit32.bor(anyNonZero, d)
			buffer.writeu8(dst, dstBase + row, d)
			srcPos += srcCols
		end
	end

	for row = fullRows, srcRows - 1 do
		local srcBase = offset + row * srcCols
		local dstBase = offset + row
		for col = 0, fullCols - 1 do
			local srcPos = srcBase + col
			local d = bit32.band(buffer.readu8(current, srcPos) - buffer.readu8(previous, srcPos), 0xFF)
			anyNonZero = bit32.bor(anyNonZero, d)
			buffer.writeu8(dst, dstBase + col * srcRows, d)
		end
	end

	return true, anyNonZero ~= 0
end

local function untransposeAddMatrixTo(
	src: buffer,
	previous: buffer,
	dst: buffer,
	offset: number,
	srcRows: number,
	srcCols: number
): boolean
	local matrixLen = srcRows * srcCols
	if
		src == dst
		or previous == dst
		or offset + matrixLen > buffer.len(src)
		or offset + matrixLen > buffer.len(previous)
		or offset + matrixLen > buffer.len(dst)
	then
		return false
	end

	local fullRows = srcRows - (srcRows % 4)
	local fullCols = srcCols - (srcCols % 4)
	local stride1 = srcCols
	local stride2 = srcCols * 2
	local stride3 = srcCols * 3
	local stride4 = srcCols * 4
	local dstStride1 = srcRows
	local dstStride2 = srcRows * 2
	local dstStride3 = srcRows * 3

	for col = 0, fullCols - 1, 4 do
		local dstBase = offset + col * srcRows
		local srcPos = offset + col
		for row = 0, fullRows - 1, 4 do
			local w0 = buffer.readu32(src, srcPos)
			local w1 = buffer.readu32(src, srcPos + stride1)
			local w2 = buffer.readu32(src, srcPos + stride2)
			local w3 = buffer.readu32(src, srcPos + stride3)
			srcPos += stride4

			local t0 = bit32.bor(bit32.band(w0, 0x00FF00FF), bit32.lshift(bit32.band(w1, 0x00FF00FF), 8))
			local t1 = bit32.bor(bit32.band(bit32.rshift(w0, 8), 0x00FF00FF), bit32.band(w1, 0xFF00FF00))
			local t2 = bit32.bor(bit32.band(w2, 0x00FF00FF), bit32.lshift(bit32.band(w3, 0x00FF00FF), 8))
			local t3 = bit32.bor(bit32.band(bit32.rshift(w2, 8), 0x00FF00FF), bit32.band(w3, 0xFF00FF00))

			local o0 = bit32.bor(bit32.band(t0, 0xFFFF), bit32.lshift(t2, 16))
			local o1 = bit32.bor(bit32.band(t1, 0xFFFF), bit32.lshift(t3, 16))
			local o2 = bit32.bor(bit32.rshift(t0, 16), bit32.band(t2, 0xFFFF0000))
			local o3 = bit32.bor(bit32.rshift(t1, 16), bit32.band(t3, 0xFFFF0000))

			local dstPos = dstBase + row
			local p0 = buffer.readu32(previous, dstPos)
			buffer.writeu32(
				dst,
				dstPos,
				bit32.bxor(
					bit32.band(o0, 0x7F7F7F7F) + bit32.band(p0, 0x7F7F7F7F),
					bit32.band(bit32.bxor(o0, p0), 0x80808080)
				)
			)
			local dstPos1 = dstPos + dstStride1
			local p1 = buffer.readu32(previous, dstPos1)
			buffer.writeu32(
				dst,
				dstPos1,
				bit32.bxor(
					bit32.band(o1, 0x7F7F7F7F) + bit32.band(p1, 0x7F7F7F7F),
					bit32.band(bit32.bxor(o1, p1), 0x80808080)
				)
			)
			local dstPos2 = dstPos + dstStride2
			local p2 = buffer.readu32(previous, dstPos2)
			buffer.writeu32(
				dst,
				dstPos2,
				bit32.bxor(
					bit32.band(o2, 0x7F7F7F7F) + bit32.band(p2, 0x7F7F7F7F),
					bit32.band(bit32.bxor(o2, p2), 0x80808080)
				)
			)
			local dstPos3 = dstPos + dstStride3
			local p3 = buffer.readu32(previous, dstPos3)
			buffer.writeu32(
				dst,
				dstPos3,
				bit32.bxor(
					bit32.band(o3, 0x7F7F7F7F) + bit32.band(p3, 0x7F7F7F7F),
					bit32.band(bit32.bxor(o3, p3), 0x80808080)
				)
			)
		end
	end

	for col = fullCols, srcCols - 1 do
		local dstBase = offset + col * srcRows
		local srcPos = offset + col
		for row = 0, srcRows - 1 do
			local dstPos = dstBase + row
			buffer.writeu8(dst, dstPos, bit32.band(buffer.readu8(src, srcPos) + buffer.readu8(previous, dstPos), 0xFF))
			srcPos += srcCols
		end
	end

	for row = fullRows, srcRows - 1 do
		local srcBase = offset + row * srcCols
		local dstBase = offset + row
		for col = 0, fullCols - 1 do
			local dstPos = dstBase + col * srcRows
			buffer.writeu8(
				dst,
				dstPos,
				bit32.band(buffer.readu8(src, srcBase + col) + buffer.readu8(previous, dstPos), 0xFF)
			)
		end
	end

	return true
end

local function untransposeXorMatrixTo(
	src: buffer,
	previous: buffer,
	dst: buffer,
	offset: number,
	srcRows: number,
	srcCols: number
): boolean
	local matrixLen = srcRows * srcCols
	if
		src == dst
		or previous == dst
		or offset + matrixLen > buffer.len(src)
		or offset + matrixLen > buffer.len(previous)
		or offset + matrixLen > buffer.len(dst)
	then
		return false
	end

	local fullRows = srcRows - (srcRows % 4)
	local fullCols = srcCols - (srcCols % 4)
	local stride1 = srcCols
	local stride2 = srcCols * 2
	local stride3 = srcCols * 3
	local stride4 = srcCols * 4
	local dstStride1 = srcRows
	local dstStride2 = srcRows * 2
	local dstStride3 = srcRows * 3

	for col = 0, fullCols - 1, 4 do
		local dstBase = offset + col * srcRows
		local srcPos = offset + col
		for row = 0, fullRows - 1, 4 do
			local w0 = buffer.readu32(src, srcPos)
			local w1 = buffer.readu32(src, srcPos + stride1)
			local w2 = buffer.readu32(src, srcPos + stride2)
			local w3 = buffer.readu32(src, srcPos + stride3)
			srcPos += stride4

			local t0 = bit32.bor(bit32.band(w0, 0x00FF00FF), bit32.lshift(bit32.band(w1, 0x00FF00FF), 8))
			local t1 = bit32.bor(bit32.band(bit32.rshift(w0, 8), 0x00FF00FF), bit32.band(w1, 0xFF00FF00))
			local t2 = bit32.bor(bit32.band(w2, 0x00FF00FF), bit32.lshift(bit32.band(w3, 0x00FF00FF), 8))
			local t3 = bit32.bor(bit32.band(bit32.rshift(w2, 8), 0x00FF00FF), bit32.band(w3, 0xFF00FF00))

			local dstPos = dstBase + row
			buffer.writeu32(
				dst,
				dstPos,
				bit32.bxor(bit32.bor(bit32.band(t0, 0xFFFF), bit32.lshift(t2, 16)), buffer.readu32(previous, dstPos))
			)
			local dstPos1 = dstPos + dstStride1
			buffer.writeu32(
				dst,
				dstPos1,
				bit32.bxor(bit32.bor(bit32.band(t1, 0xFFFF), bit32.lshift(t3, 16)), buffer.readu32(previous, dstPos1))
			)
			local dstPos2 = dstPos + dstStride2
			buffer.writeu32(
				dst,
				dstPos2,
				bit32.bxor(
					bit32.bor(bit32.rshift(t0, 16), bit32.band(t2, 0xFFFF0000)),
					buffer.readu32(previous, dstPos2)
				)
			)
			local dstPos3 = dstPos + dstStride3
			buffer.writeu32(
				dst,
				dstPos3,
				bit32.bxor(
					bit32.bor(bit32.rshift(t1, 16), bit32.band(t3, 0xFFFF0000)),
					buffer.readu32(previous, dstPos3)
				)
			)
		end
	end

	for col = fullCols, srcCols - 1 do
		local dstBase = offset + col * srcRows
		local srcPos = offset + col
		for row = 0, srcRows - 1 do
			local dstPos = dstBase + row
			buffer.writeu8(dst, dstPos, bit32.bxor(buffer.readu8(src, srcPos), buffer.readu8(previous, dstPos)))
			srcPos += srcCols
		end
	end

	for row = fullRows, srcRows - 1 do
		local srcBase = offset + row * srcCols
		local dstBase = offset + row
		for col = 0, fullCols - 1 do
			local dstPos = dstBase + col * srcRows
			buffer.writeu8(dst, dstPos, bit32.bxor(buffer.readu8(src, srcBase + col), buffer.readu8(previous, dstPos)))
		end
	end

	return true
end

local function shouldTransposeText(current: buffer, previous: buffer, shape: TransposeShape): boolean
	-- Independent chat strings stay raw for zstd substring matching even with shared prefixes;
	-- only uniform text whose non-zero byte deltas repeat across adjacent rows transposes cleanly
	local width = shape.width
	local checkCols = math.min(width, TEXT_TRANSPOSE_SAMPLE_BYTES)
	local sampleRows = math.min(shape.rows - 1, math.max(1, TEXT_TRANSPOSE_SAMPLE_BYTES // checkCols))
	local zeroCount = 0
	local changed = 0
	local matchedDelta = 0

	for row = 0, sampleRows - 1 do
		local row0 = shape.offset + row * width
		local row1 = row0 + width
		for col = 0, checkCols - 1 do
			local d0 = bit32.band(buffer.readu8(current, row0 + col) - buffer.readu8(previous, row0 + col), 0xFF)
			if d0 == 0 then
				zeroCount += 1
			else
				changed += 1
				local d1 = bit32.band(buffer.readu8(current, row1 + col) - buffer.readu8(previous, row1 + col), 0xFF)
				if d1 == d0 then
					matchedDelta += 1
				end
			end
		end
	end

	local totalChecked = sampleRows * checkCols
	return zeroCount * 2 >= totalChecked and (changed == 0 or matchedDelta * 2 >= changed)
end

local function readTransposeShape(batch: buffer, logicalLen: number): TransposeShape?
	if
		logicalLen < 5
		or logicalLen > buffer.len(batch)
		or bit32.band(buffer.readu16(batch, 0), RELIABLE_COUNT_MASK) ~= 1
	then
		return nil
	end

	if buffer.readu8(batch, 2) ~= RELIABLE_RUN_MARKER then
		return nil
	end

	local packetId = buffer.readu8(batch, 3)
	local rows: number
	local offset: number
	if packetId == RELIABLE_LONG_RUN_MARKER then
		if logicalLen < 7 then
			return nil
		end
		packetId = buffer.readu8(batch, 4)
		rows = buffer.readu16(batch, 5)
		offset = 7
	else
		rows = buffer.readu8(batch, 4)
		offset = 5
	end

	-- The sender flags transposed runs of any profile; decode derives the
	-- shape from these bytes only and never rechecks the profile table
	if rows < 2 then
		return nil
	end

	local matrixLen = logicalLen - offset
	if matrixLen <= 0 or matrixLen % rows ~= 0 then
		return nil
	end

	return {
		offset = offset,
		width = matrixLen // rows,
		rows = rows,
	}
end

local function previousMatchesTransposeShape(previous: buffer, logicalLen: number, shape: TransposeShape): boolean
	if
		logicalLen < shape.offset
		or logicalLen > buffer.len(previous)
		or bit32.band(buffer.readu16(previous, 0), RELIABLE_COUNT_MASK) ~= 1
		or buffer.readu8(previous, 2) ~= RELIABLE_RUN_MARKER
	then
		return false
	end

	local packetId = buffer.readu8(previous, 3)
	if shape.offset == 7 then
		return packetId == RELIABLE_LONG_RUN_MARKER and buffer.readu16(previous, 5) == shape.rows
	elseif shape.offset == 5 then
		return packetId ~= RELIABLE_LONG_RUN_MARKER and buffer.readu8(previous, 4) == shape.rows
	end

	return false
end

local function finalizeTransposedDelta(
	deltaSrc: buffer,
	batch: buffer,
	shape: TransposeShape,
	payloadLen: number,
	flags: number
): number
	if transposeMatrixTo(deltaSrc, shape.offset, shape.rows, shape.width, batch, shape.offset) then
		buffer.copy(batch, RELIABLE_HEADER_SIZE, deltaSrc, RELIABLE_HEADER_SIZE, shape.offset - RELIABLE_HEADER_SIZE)
		debugStats.deltaTransposed += 1
		debugStats.deltaTransposedBytes += shape.width * shape.rows
		return bit32.bor(flags, RELIABLE_TRANSPOSED_FLAG)
	end
	buffer.copy(batch, RELIABLE_HEADER_SIZE, deltaSrc, RELIABLE_HEADER_SIZE, payloadLen)
	return flags
end

local function encodeReliableDelta(entry: DeltaEntry?, batch: buffer): DeltaEntry
	local len = buffer.len(batch)
	local itemCount = readReliableHeader(batch)
	local compressionProfile = batchCompressionProfiles[batch] or COMPRESSION_GENERAL
	local transposeShape = batchTransposeShapes[batch]
	batchCompressionProfiles[batch] = nil
	batchTransposeShapes[batch] = nil

	debugStats.deltaInputBytes += len

	if not entry or entry.len ~= len then
		debugStats.deltaSkipped += 1
		local stored = storeDeltaOriginal(entry, batch, len)
		writeReliableHeader(batch, itemCount, RELIABLE_TRACKED_FLAG)
		return stored
	end

	local scratch = getDeltaBuffer(entry.scratch, len)
	buffer.copy(scratch, 0, batch, 0, len)

	local previous = entry.previous
	local payloadLen = len - RELIABLE_HEADER_SIZE
	local transposeBytes = if transposeShape then transposeShape.width * transposeShape.rows else 0
	-- decode derives the untranspose shape from previous, so only transpose when previous matches it exactly
	local canTransposeShape = transposeShape ~= nil
		and transposeShape.width >= 2
		and transposeBytes >= TRANSPOSE_MIN_BYTES
		and previousMatchesTransposeShape(previous, len, transposeShape :: TransposeShape)

	if compressionProfile == COMPRESSION_TEXT then
		local textMinZeros = math.floor(payloadLen * TEXT_DELTA_MIN_ZERO_RATIO)
		-- early exit only when debug zero-byte accounting is off so debugStats.deltaZeroBytes stays exact
		local maxNonZero = if debugGcEnabled then nil else payloadLen - textMinZeros
		local zeroBytes = countXorZeroBytes(batch, previous, len, maxNonZero)
		if debugGcEnabled then
			debugStats.deltaZeroBytes += zeroBytes
		end

		if zeroBytes >= textMinZeros then
			if zeroBytes == payloadLen then
				buffer.fill(batch, RELIABLE_HEADER_SIZE, 0, payloadLen)
			else
				xorBufferTo(batch, previous, batch, len)
			end
			writeReliableHeader(batch, itemCount, bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG))
			debugStats.deltaEncoded += 1
			debugStats.deltaXorChosen += 1
		elseif
			canTransposeShape
			and (transposeShape :: TransposeShape).width >= 4
			and shouldTransposeText(batch, previous, transposeShape :: TransposeShape)
		then
			local shape = transposeShape :: TransposeShape
			local flags = bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, RELIABLE_SUB_FLAG))
			if debugGcEnabled then
				subBufferTo(scratch, previous, previous, len)
				flags = finalizeTransposedDelta(previous, batch, shape, payloadLen, flags)
			else
				for pos = RELIABLE_HEADER_SIZE, shape.offset - 1 do
					buffer.writeu8(
						batch,
						pos,
						bit32.band(buffer.readu8(scratch, pos) - buffer.readu8(previous, pos), 0xFF)
					)
				end
				local ok = subTransposeMatrixTo(scratch, previous, batch, shape.offset, shape.rows, shape.width)
				if ok then
					debugStats.deltaTransposed += 1
					debugStats.deltaTransposedBytes += shape.width * shape.rows
					flags = bit32.bor(flags, RELIABLE_TRANSPOSED_FLAG)
				else
					subBufferTo(scratch, previous, batch, len)
				end
			end
			writeReliableHeader(batch, itemCount, flags)
			debugStats.deltaEncoded += 1
			debugStats.deltaSubChosen += 1
		else
			writeReliableHeader(batch, itemCount, RELIABLE_TRACKED_FLAG)
			debugStats.deltaRawChosen += 1
		end
	elseif compressionProfile == COMPRESSION_BITPACKED then
		-- bitpacked bools stay XOR so single-bit flips never borrow across adjacent bits
		local flags = bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG)
		if canTransposeShape then
			local shape = transposeShape :: TransposeShape
			local zeroBytes = xorBufferToCountZeros(scratch, previous, previous, len)
			if debugGcEnabled then
				debugStats.deltaZeroBytes += zeroBytes
			end
			if zeroBytes == payloadLen then
				buffer.fill(batch, RELIABLE_HEADER_SIZE, 0, payloadLen)
			elseif zeroBytes >= math.floor(transposeBytes * TRANSPOSE_MIN_ZERO_RATIO) then
				flags = finalizeTransposedDelta(previous, batch, shape, payloadLen, flags)
			else
				buffer.copy(batch, RELIABLE_HEADER_SIZE, previous, RELIABLE_HEADER_SIZE, payloadLen)
			end
		else
			if debugGcEnabled then
				debugStats.deltaZeroBytes += xorBufferToCountZeros(batch, previous, batch, len)
			else
				xorBufferTo(batch, previous, batch, len)
			end
		end
		writeReliableHeader(batch, itemCount, flags)
		debugStats.deltaEncoded += 1
		debugStats.deltaXorChosen += 1
	else
		local flags = bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, RELIABLE_SUB_FLAG))
		if canTransposeShape then
			local shape = transposeShape :: TransposeShape
			if debugGcEnabled then
				local zeroBytes = subBufferToCountZeros(scratch, previous, previous, len)
				debugStats.deltaZeroBytes += zeroBytes
				if zeroBytes == payloadLen then
					buffer.fill(batch, RELIABLE_HEADER_SIZE, 0, payloadLen)
				else
					flags = finalizeTransposedDelta(previous, batch, shape, payloadLen, flags)
				end
			else
				local prefixNonZero = false
				for pos = RELIABLE_HEADER_SIZE, shape.offset - 1 do
					local d = bit32.band(buffer.readu8(scratch, pos) - buffer.readu8(previous, pos), 0xFF)
					buffer.writeu8(batch, pos, d)
					if d ~= 0 then
						prefixNonZero = true
					end
				end
				local ok, matrixNonZero =
					subTransposeMatrixTo(scratch, previous, batch, shape.offset, shape.rows, shape.width)
				if ok then
					if prefixNonZero or matrixNonZero then
						debugStats.deltaTransposed += 1
						debugStats.deltaTransposedBytes += shape.width * shape.rows
						flags = bit32.bor(flags, RELIABLE_TRANSPOSED_FLAG)
					end
				else
					subBufferTo(scratch, previous, batch, len)
				end
			end
		else
			if debugGcEnabled then
				debugStats.deltaZeroBytes += subBufferToCountZeros(batch, previous, batch, len)
			else
				subBufferTo(batch, previous, batch, len)
			end
		end
		writeReliableHeader(batch, itemCount, flags)
		debugStats.deltaEncoded += 1
		debugStats.deltaSubChosen += 1
	end

	entry.scratch = previous
	entry.previous = scratch
	entry.len = len
	debugStats.deltaStoredBytes += len

	return entry
end

local function decodeReliableDelta(entry: DeltaEntry?, batch: buffer): (DeltaEntry?, boolean)
	local len = buffer.len(batch)
	if len < 2 then
		return entry, true
	end

	local itemCount, isTracked, isDelta, isTransposed, isSub = readReliableHeader(batch)

	if not isTracked then
		return entry, true
	end

	if not isDelta then
		debugStats.deltaSkipped += 1
		writeReliableHeader(batch, itemCount, 0)
		return storeDeltaOriginal(entry, batch, len), true
	end

	if not entry or entry.len ~= len then
		debugStats.deltaSkipped += 1
		return entry, false
	end

	local scratch = getDeltaBuffer(entry.scratch, len)
	local previous = entry.previous
	if isTransposed then
		-- Delta history buffers keep their capacity when a later batch is
		-- smaller, so shape parsing must use the stored logical length
		local shape = readTransposeShape(previous, entry.len)
		if not shape then
			debugStats.deltaSkipped += 1
			return entry, false
		end
		local ok = if isSub
			then untransposeAddMatrixTo(batch, previous, scratch, shape.offset, shape.width, shape.rows)
			else untransposeXorMatrixTo(batch, previous, scratch, shape.offset, shape.width, shape.rows)
		if not ok then
			debugStats.deltaSkipped += 1
			return entry, false
		end
		if isSub then
			for pos = RELIABLE_HEADER_SIZE, shape.offset - 1 do
				buffer.writeu8(scratch, pos, bit32.band(buffer.readu8(batch, pos) + buffer.readu8(previous, pos), 0xFF))
			end
		else
			for pos = RELIABLE_HEADER_SIZE, shape.offset - 1 do
				buffer.writeu8(scratch, pos, bit32.bxor(buffer.readu8(batch, pos), buffer.readu8(previous, pos)))
			end
		end
		writeReliableHeader(scratch, itemCount, 0)
		buffer.copy(batch, 0, scratch, 0, len)
	else
		if isSub then
			addBufferTo(batch, previous, batch, len)
		else
			xorBufferTo(batch, previous, batch, len)
		end
		writeReliableHeader(batch, itemCount, 0)
		buffer.copy(scratch, 0, batch, 0, len)
	end

	entry.scratch = previous
	entry.previous = scratch
	entry.len = len
	debugStats.deltaStoredBytes += len
	debugStats.deltaDecoded += 1

	return entry, true
end

local function encodeClientReliableDelta(batch: buffer)
	clientReliableOutDelta = encodeReliableDelta(clientReliableOutDelta, batch)
end

local function decodeClientReliableDelta(player: Player, batch: buffer): boolean
	local entry, ok = decodeReliableDelta(clientReliableInDeltaByPlayer[player], batch)
	if entry then
		clientReliableInDeltaByPlayer[player] = entry
	else
		clientReliableInDeltaByPlayer[player] = nil
	end
	return ok
end

local function encodeServerReliableDelta(player: Player, batch: buffer)
	serverReliableOutDeltaByPlayer[player] = encodeReliableDelta(serverReliableOutDeltaByPlayer[player], batch)
end

local function decodeServerReliableDelta(batch: buffer): boolean
	local entry, ok = decodeReliableDelta(serverReliableInDelta, batch)
	serverReliableInDelta = entry
	return ok
end

function Batcher.decodeClientReliablePayload(player: Player, batch: buffer): boolean
	return decodeClientReliableDelta(player, batch)
end

function Batcher.decodeServerReliablePayload(batch: buffer): boolean
	return decodeServerReliableDelta(batch)
end

local function readReliableEntry(b: buffer, cursor: number, limit: number): (number?, number, number, number, number)
	if cursor + 1 > limit then
		return nil, cursor, 0, cursor, 0
	end

	local packetId = buffer.readu8(b, cursor)
	local payloadOffset = cursor + 1
	local payloadLen = packetFixedSizes[packetId]
	local headerBytes = 1

	if not payloadLen then
		if cursor + 3 > limit then
			return nil, cursor, 0, cursor, 0
		end

		payloadLen = buffer.readu16(b, payloadOffset)
		payloadOffset += 2
		headerBytes = 3
	end

	local nextCursor = payloadOffset + payloadLen
	if nextCursor > limit then
		return nil, cursor, 0, cursor, 0
	end

	return packetId, payloadOffset, payloadLen, nextCursor, headerBytes
end

local function measureReliableRun(b: buffer, runStart: number, limit: number): (number?, number, number, number, number)
	local packetId, _, payloadLen, runEnd, headerBytes = readReliableEntry(b, runStart, limit)
	if not packetId then
		return nil, 0, runStart, 0, 0
	end

	local runCount = 1
	local payloadBytes = payloadLen
	local normalHeaderBytes = headerBytes

	while runEnd < limit and runCount < 65535 do
		local nextPacketId = buffer.readu8(b, runEnd)
		if nextPacketId ~= packetId then
			break
		end

		local parsedPacketId, _, nextPayloadLen, nextCursor, nextHeaderBytes = readReliableEntry(b, runEnd, limit)
		if not parsedPacketId then
			return nil, 0, runStart, 0, 0
		end

		runCount += 1
		payloadBytes += nextPayloadLen
		normalHeaderBytes += nextHeaderBytes
		runEnd = nextCursor
	end

	return packetId, runCount, runEnd, payloadBytes, normalHeaderBytes
end

local function reliableGroupHeaderSize(runCount: number): number
	return if runCount <= RELIABLE_SHORT_RUN_MAX
		then RELIABLE_SHORT_GROUP_HEADER_SIZE
		else RELIABLE_LONG_GROUP_HEADER_SIZE
end

local function writeSingleRunCompacted(src: buffer, out: buffer, packetId: number, runCount: number, fixedLen: number?)
	writeReliableHeader(out, 1, 0)
	buffer.writeu8(out, 2, RELIABLE_RUN_MARKER)
	local dst: number
	if runCount <= RELIABLE_SHORT_RUN_MAX then
		buffer.writeu8(out, 3, packetId)
		buffer.writeu8(out, 4, runCount)
		dst = 5
	else
		buffer.writeu8(out, 3, RELIABLE_LONG_RUN_MARKER)
		buffer.writeu8(out, 4, packetId)
		buffer.writeu16(out, 5, runCount)
		dst = 7
	end

	if fixedLen ~= nil then
		if fixedLen == 1 then
			local srcPos = 3
			for _ = 1, runCount do
				buffer.writeu8(out, dst, buffer.readu8(src, srcPos))
				dst += 1
				srcPos += 2
			end
		elseif fixedLen == 2 then
			local srcPos = 3
			for _ = 1, runCount do
				buffer.writeu16(out, dst, buffer.readu16(src, srcPos))
				dst += 2
				srcPos += 3
			end
		elseif fixedLen == 4 then
			local srcPos = 3
			for _ = 1, runCount do
				buffer.writeu32(out, dst, buffer.readu32(src, srcPos))
				dst += 4
				srcPos += 5
			end
		elseif fixedLen > 0 then
			local srcPos = 3
			local stride = 1 + fixedLen
			for _ = 1, runCount do
				buffer.copy(out, dst, src, srcPos, fixedLen)
				dst += fixedLen
				srcPos += stride
			end
		end
	else
		local srcPos = 2
		for _ = 1, runCount do
			local len = buffer.readu16(src, srcPos + 1)
			if len > 0 then
				buffer.copy(out, dst, src, srcPos + 3, len)
				dst += len
			end
			srcPos += 3 + len
		end
	end
end

local function measureReliableCompaction(stream: Stream)
	local cursor = 2
	local limit = stream.cursor
	local itemCount = 0
	local compactedSize = 2
	local groupedRuns = 0
	local groupedPackets = 0
	local groupedHeaderBytesSaved = 0
	local ungroupedPackets = 0

	while cursor < limit do
		local packetId, runCount, runEnd, payloadBytes, normalHeaderBytes = measureReliableRun(stream.b, cursor, limit)
		if not packetId then
			return stream.count, stream.cursor, 0, 0, 0, stream.count
		end

		local groupHeaderBytes = reliableGroupHeaderSize(runCount)
		if normalHeaderBytes > groupHeaderBytes then
			itemCount += 1
			compactedSize += groupHeaderBytes + payloadBytes
			groupedRuns += 1
			groupedPackets += runCount
			groupedHeaderBytesSaved += normalHeaderBytes - groupHeaderBytes
		else
			itemCount += runCount
			compactedSize += runEnd - cursor
			ungroupedPackets += runCount
		end

		cursor = runEnd
	end

	return itemCount, compactedSize, groupedRuns, groupedPackets, groupedHeaderBytesSaved, ungroupedPackets
end

local function copyReliableGroupedRun(
	source: buffer,
	out: buffer,
	writeCursor: number,
	runStart: number,
	runEnd: number,
	packetId: number,
	runCount: number
)
	buffer.writeu8(out, writeCursor, RELIABLE_RUN_MARKER)
	if runCount <= RELIABLE_SHORT_RUN_MAX then
		buffer.writeu8(out, writeCursor + 1, packetId)
		buffer.writeu8(out, writeCursor + 2, runCount)
		writeCursor += RELIABLE_SHORT_GROUP_HEADER_SIZE
	else
		buffer.writeu8(out, writeCursor + 1, RELIABLE_LONG_RUN_MARKER)
		buffer.writeu8(out, writeCursor + 2, packetId)
		buffer.writeu16(out, writeCursor + 3, runCount)
		writeCursor += RELIABLE_LONG_GROUP_HEADER_SIZE
	end

	local cursor = runStart
	while cursor < runEnd do
		local parsedPacketId, payloadOffset, payloadLen, nextCursor, _ = readReliableEntry(source, cursor, runEnd)
		if not parsedPacketId then
			return writeCursor
		end

		if payloadLen > 0 then
			buffer.copy(out, writeCursor, source, payloadOffset, payloadLen)
			writeCursor += payloadLen
		end

		cursor = nextCursor
	end

	return writeCursor
end

local function writeReliableCompacted(stream: Stream, out: buffer, itemCount: number)
	writeReliableHeader(out, itemCount, 0)

	local cursor = 2
	local writeCursor = 2
	local limit = stream.cursor

	while cursor < limit do
		local packetId, runCount, runEnd, _, normalHeaderBytes = measureReliableRun(stream.b, cursor, limit)
		if not packetId then
			return
		end

		if normalHeaderBytes > reliableGroupHeaderSize(runCount) then
			writeCursor = copyReliableGroupedRun(stream.b, out, writeCursor, cursor, runEnd, packetId, runCount)
		else
			local runSize = runEnd - cursor
			buffer.copy(out, writeCursor, stream.b, cursor, runSize)
			writeCursor += runSize
		end

		cursor = runEnd
	end
end

local function commitStream(stream: Stream, reliable: boolean, seqCounter: number?): (buffer?, number?)
	if stream.count == 0 then
		return nil, seqCounter
	end

	local nextSeq = seqCounter
	local itemCount = stream.count
	local exactSize = stream.cursor
	local groupedRuns = 0
	local groupedPackets = 0
	local groupedHeaderBytesSaved = 0
	local ungroupedPackets = 0
	local compressionProfile = COMPRESSION_GENERAL
	local singleRunId = stream.singleRunPacketId
	local singleRunFixedLen: number? = nil
	local singleRunGrouped = false
	local transposeShape: TransposeShape? = nil

	if reliable then
		if singleRunId > 0 then
			local runCount = stream.count
			singleRunFixedLen = packetFixedSizes[singleRunId]
			local normalHeaderBytes = runCount * (if singleRunFixedLen then 1 else 3)
			local payloadBytes = (stream.cursor - 2) - normalHeaderBytes
			local groupHeaderBytes = reliableGroupHeaderSize(runCount)
			if normalHeaderBytes > groupHeaderBytes then
				itemCount = 1
				exactSize = 2 + groupHeaderBytes + payloadBytes
				groupedRuns = 1
				groupedPackets = runCount
				groupedHeaderBytesSaved = normalHeaderBytes - groupHeaderBytes
				ungroupedPackets = 0
				singleRunGrouped = true
				if runCount >= TRANSPOSE_MIN_ROWS and stream.uniformSize >= 2 then
					transposeShape = {
						offset = 2 + groupHeaderBytes,
						width = stream.uniformSize,
						rows = runCount,
					}
				end
			else
				itemCount = runCount
				exactSize = stream.cursor
				ungroupedPackets = runCount
			end
		else
			itemCount, exactSize, groupedRuns, groupedPackets, groupedHeaderBytesSaved, ungroupedPackets =
				measureReliableCompaction(stream)
		end
	else
		local val = ((seqCounter or 0) + 1) % 65536
		buffer.writeu16(stream.b, 0, val)
		buffer.writeu16(stream.b, 2, stream.count)
		nextSeq = val
	end

	local gcStart: number? = if debugGcEnabled then gcinfo() else nil
	local exactBuffer = acquireExactBuffer(exactSize)
	if reliable then
		if singleRunGrouped then
			writeSingleRunCompacted(stream.b, exactBuffer, singleRunId, stream.count, singleRunFixedLen)
		elseif groupedRuns > 0 then
			writeReliableCompacted(stream, exactBuffer, itemCount)
		else
			writeReliableHeader(stream.b, itemCount, 0)
			buffer.copy(exactBuffer, 0, stream.b, 0, stream.cursor)
		end
	else
		buffer.copy(exactBuffer, 0, stream.b, 0, stream.cursor)
	end
	if debugGcEnabled and gcStart ~= nil then
		recordGcDelta("commit", gcinfo() - gcStart)
	end
	recordCommit(reliable, exactSize)

	if reliable then
		local payloadBytes = math.max(exactSize - 2, 1)
		if stream.textBytes * 4 >= payloadBytes * 3 then
			compressionProfile = COMPRESSION_TEXT
		elseif stream.bitpackedBytes * 4 >= payloadBytes * 3 then
			compressionProfile = COMPRESSION_BITPACKED
		end
		batchCompressionProfiles[exactBuffer] = compressionProfile
		if transposeShape then
			batchTransposeShapes[exactBuffer] = transposeShape
		end

		debugStats.groupedRuns += groupedRuns
		debugStats.groupedPackets += groupedPackets
		debugStats.groupedHeaderBytesSaved += groupedHeaderBytesSaved
		debugStats.ungroupedPackets += ungroupedPackets
	end

	-- Reset stream for next frame. Reuse the existing working buffer
	-- to avoid re-allocation when the load is stable across frames.
	stream.count = 0
	stream.cursor = reliable and 2 or 4
	stream.textBytes = 0
	stream.bitpackedBytes = 0
	stream.singleRunPacketId = 0
	stream.uniformSize = -1

	return exactBuffer, nextSeq
end

local function allocateInStream(
	stream: Stream,
	packetId: number,
	size: number,
	splitThreshold: number,
	reliable: boolean,
	seqCounter: number?,
	queueTo: { buffer }
): (buffer, number, number?)
	local isFixed = packetFixedSizes[packetId] ~= nil
	local entrySize = 1 + (isFixed and 0 or 2) + size

	if
		stream.count > 0
		and (
			(splitThreshold > 0 and stream.cursor + entrySize > splitThreshold)
			or (reliable and stream.count >= RELIABLE_COUNT_MASK)
		)
	then
		local exactBuffer, newSeq = commitStream(stream, reliable, seqCounter)
		if exactBuffer then
			table.insert(queueTo, exactBuffer)
		end
		if newSeq then
			seqCounter = newSeq
		end
	end

	if stream.cursor + entrySize > stream.capacity then
		local gcStart: number? = if debugGcEnabled then gcinfo() else nil
		local newSize = math.max(stream.capacity * 2, stream.cursor + entrySize)
		local newB = buffer.create(newSize)
		buffer.copy(newB, 0, stream.b, 0, stream.cursor)
		if debugGcEnabled and gcStart ~= nil then
			recordGcDelta("send", gcinfo() - gcStart)
		end
		stream.b = newB
		stream.capacity = newSize
		debugStats.streamGrowths += 1
		debugStats.streamGrowthBytes += newSize
	end

	local offset = stream.cursor
	buffer.writeu8(stream.b, offset, packetId)

	if not isFixed then
		buffer.writeu16(stream.b, offset + 1, size)
		offset += 2
	end

	if reliable then
		if stream.count == 0 then
			stream.singleRunPacketId = if packetId > 0 then packetId else -1
			stream.uniformSize = size
		else
			if stream.singleRunPacketId ~= packetId then
				stream.singleRunPacketId = -1
			end
			if stream.uniformSize ~= size then
				stream.uniformSize = -1
			end
		end

		local compressionProfile = packetCompressionProfiles[packetId]
		if compressionProfile then
			if compressionProfile == COMPRESSION_TEXT then
				stream.textBytes += size
			elseif compressionProfile == COMPRESSION_BITPACKED then
				stream.bitpackedBytes += size
			end
		end
	end

	stream.cursor += entrySize
	stream.count += 1

	return stream.b, offset + 1, seqCounter
end

type DispatchFn = (packetId: number, b: buffer, offset: number, sender: Player?, needsConsumed: boolean?) -> number?
type DispatchRunFn = (
	packetId: number,
	b: buffer,
	offset: number,
	runCount: number,
	fixedPayloadLen: number?,
	sender: Player?
) -> (number?, number)

-- [ Internal API ]

function Batcher.processBatch(b: buffer, sender: Player?, dispatch: DispatchFn, dispatchRun: DispatchRunFn?)
	local gcStart: number? = if debugGcEnabled then gcinfo() else nil
	local cursor = 0
	local bufLen = buffer.len(b)

	if bufLen < 2 then
		if debugGcEnabled and gcStart ~= nil then
			recordGcDelta("receiveDecode", gcinfo() - gcStart)
		end
		return
	end

	local count = bit32.band(buffer.readu16(b, cursor), RELIABLE_COUNT_MASK)
	cursor += 2

	for _ = 1, count do
		if cursor + 1 > bufLen then
			break
		end

		local id = buffer.readu8(b, cursor)
		cursor += 1

		if id == RELIABLE_RUN_MARKER then
			if cursor + 2 > bufLen then
				if debugGcEnabled and gcStart ~= nil then
					recordGcDelta("receiveDecode", gcinfo() - gcStart)
				end
				return
			end

			local runPacketId = buffer.readu8(b, cursor)
			local runCount: number

			if runPacketId == RELIABLE_LONG_RUN_MARKER then
				if cursor + 4 > bufLen then
					if debugGcEnabled and gcStart ~= nil then
						recordGcDelta("receiveDecode", gcinfo() - gcStart)
					end
					return
				end

				runPacketId = buffer.readu8(b, cursor + 1)
				runCount = buffer.readu16(b, cursor + 2)
				cursor += 4
			else
				runCount = buffer.readu8(b, cursor + 1)
				cursor += 2
			end

			if runPacketId == 0 or runCount == 0 then
				if debugGcEnabled and gcStart ~= nil then
					recordGcDelta("receiveDecode", gcinfo() - gcStart)
				end
				return
			end

			local fixedPayloadLen = packetFixedSizes[runPacketId]
			if dispatchRun and not debugGcEnabled then
				local nextCursor, decodedBytes = dispatchRun(runPacketId, b, cursor, runCount, fixedPayloadLen, sender)
				if decodedBytes > 0 then
					debugStats.groupedDecodeBytes += decodedBytes
				end
				if not nextCursor then
					return
				end
				cursor = nextCursor
				continue
			end

			if fixedPayloadLen then
				for _ = 1, runCount do
					if cursor + fixedPayloadLen > bufLen then
						if debugGcEnabled and gcStart ~= nil then
							recordGcDelta("receiveDecode", gcinfo() - gcStart)
						end
						return
					end

					local payloadOffset = cursor
					cursor += fixedPayloadLen
					debugStats.groupedDecodeBytes += fixedPayloadLen

					if debugGcEnabled and gcStart ~= nil then
						recordGcDelta("receiveDecode", gcinfo() - gcStart)
					end
					dispatch(runPacketId, b, payloadOffset, sender)
					gcStart = if debugGcEnabled then gcinfo() else nil
				end
			else
				for _ = 1, runCount do
					if cursor >= bufLen then
						if debugGcEnabled and gcStart ~= nil then
							recordGcDelta("receiveDecode", gcinfo() - gcStart)
						end
						return
					end

					local payloadOffset = cursor

					if debugGcEnabled and gcStart ~= nil then
						recordGcDelta("receiveDecode", gcinfo() - gcStart)
					end
					local consumedBytes = dispatch(runPacketId, b, payloadOffset, sender, true)
					if not consumedBytes or consumedBytes <= 0 or payloadOffset + consumedBytes > bufLen then
						return
					end

					cursor += consumedBytes
					debugStats.groupedDecodeBytes += consumedBytes
					gcStart = if debugGcEnabled then gcinfo() else nil
				end
			end

			continue
		end

		local payloadLen = packetFixedSizes[id]
		if not payloadLen then
			if cursor + 2 > bufLen then
				break
			end
			payloadLen = buffer.readu16(b, cursor)
			cursor += 2
		end

		if cursor + payloadLen > bufLen then
			break
		end

		local payloadOffset = cursor
		cursor += payloadLen

		if debugGcEnabled and gcStart ~= nil then
			recordGcDelta("receiveDecode", gcinfo() - gcStart)
		end
		dispatch(id, b, payloadOffset, sender)
		gcStart = if debugGcEnabled then gcinfo() else nil
	end

	if debugGcEnabled and gcStart ~= nil then
		recordGcDelta("receiveDecode", gcinfo() - gcStart)
	end
end

function Batcher.processUnreliableBatch(b: buffer, sender: Player?, dispatch: DispatchFn)
	local gcStart: number? = if debugGcEnabled then gcinfo() else nil
	local bufLen = buffer.len(b)
	if bufLen < 4 then
		if debugGcEnabled and gcStart ~= nil then
			recordGcDelta("receiveDecode", gcinfo() - gcStart)
		end
		return
	end

	local seq = buffer.readu16(b, 0)

	local lastSeq: number
	if IS_SERVER then
		lastSeq = lastReceivedSeq[sender :: Player] or 0
	else
		lastSeq = lastServerSeq
	end

	-- We use a half-window comparison to handle 16-bit wraparound correctly.
	local diff = (seq - lastSeq) % 65536
	if diff == 0 or diff > 32768 then
		if debugGcEnabled and gcStart ~= nil then
			recordGcDelta("receiveDecode", gcinfo() - gcStart)
		end
		return -- Stale or duplicate.
	end

	if IS_SERVER then
		lastReceivedSeq[sender :: Player] = seq
	else
		lastServerSeq = seq
	end

	local cursor = 2

	local count = buffer.readu16(b, cursor)
	cursor += 2

	for _ = 1, count do
		if cursor + 1 > bufLen then
			break
		end

		local id = buffer.readu8(b, cursor)
		cursor += 1

		local payloadLen = packetFixedSizes[id]
		if not payloadLen then
			if cursor + 2 > bufLen then
				break
			end
			payloadLen = buffer.readu16(b, cursor)
			cursor += 2
		end

		if cursor + payloadLen > bufLen then
			break
		end

		local payloadOffset = cursor
		cursor += payloadLen

		if debugGcEnabled and gcStart ~= nil then
			recordGcDelta("receiveDecode", gcinfo() - gcStart)
		end
		dispatch(id, b, payloadOffset, sender)
		gcStart = if debugGcEnabled then gcinfo() else nil
	end

	if debugGcEnabled and gcStart ~= nil then
		recordGcDelta("receiveDecode", gcinfo() - gcStart)
	end
end

-- [ Enqueue API ]

function Batcher.allocateForPlayer(player: Player, packetId: number, size: number, reliable: boolean): (buffer, number)
	if reliable then
		local stream = clientReliableStreams[player]
		if not stream then
			stream = newStream(2)
			clientReliableStreams[player] = stream
		end
		local batches = clientReliableBatches[player]
		if not batches then
			batches = {}
			clientReliableBatches[player] = batches
		end

		local b, offset = allocateInStream(stream, packetId, size, RELIABLE_SPLIT_THRESHOLD, true, nil, batches)
		return b, offset
	else
		local stream = clientUnreliableStreams[player]
		if not stream then
			stream = newStream(4)
			clientUnreliableStreams[player] = stream
		end
		local batches = clientUnreliableBatches[player]
		if not batches then
			batches = {}
			clientUnreliableBatches[player] = batches
		end

		local seq = serverSeqCounters[player] or 0
		local b, offset, newSeq =
			allocateInStream(stream, packetId, size, UNRELIABLE_SPLIT_THRESHOLD, false, seq, batches)
		serverSeqCounters[player] = newSeq :: number
		return b, offset
	end
end

function Batcher.allocateForAllPlayers(packetId: number, size: number): (buffer, number)
	local b, offset = allocateInStream(
		broadcastReliableStream,
		packetId,
		size,
		RELIABLE_SPLIT_THRESHOLD,
		true,
		nil,
		broadcastReliableBatches
	)
	return b, offset
end

function Batcher.allocateForServer(packetId: number, size: number, reliable: boolean): (buffer, number)
	if reliable then
		local stream = serverReliableStream
		local isFixed = packetFixedSizes[packetId] ~= nil
		local entrySize = 1 + (if isFixed then 0 else 2) + size
		local count = stream.count
		local cursor = stream.cursor
		if
			count < RELIABLE_COUNT_MASK
			and (count == 0 or RELIABLE_SPLIT_THRESHOLD <= 0 or cursor + entrySize <= RELIABLE_SPLIT_THRESHOLD)
			and cursor + entrySize <= stream.capacity
		then
			local b = stream.b
			buffer.writeu8(b, cursor, packetId)
			local payloadOffset = cursor + 1
			if not isFixed then
				buffer.writeu16(b, payloadOffset, size)
				payloadOffset += 2
			end
			if count == 0 then
				stream.singleRunPacketId = if packetId > 0 then packetId else -1
				stream.uniformSize = size
			else
				if stream.singleRunPacketId ~= packetId then
					stream.singleRunPacketId = -1
				end
				if stream.uniformSize ~= size then
					stream.uniformSize = -1
				end
			end
			local compressionProfile = packetCompressionProfiles[packetId]
			if compressionProfile then
				if compressionProfile == COMPRESSION_TEXT then
					stream.textBytes += size
				elseif compressionProfile == COMPRESSION_BITPACKED then
					stream.bitpackedBytes += size
				end
			end
			stream.cursor = cursor + entrySize
			stream.count = count + 1
			return b, payloadOffset
		end
		local b, offset =
			allocateInStream(stream, packetId, size, RELIABLE_SPLIT_THRESHOLD, true, nil, serverReliableBatches)
		return b, offset
	else
		local b, offset, newSeq = allocateInStream(
			serverUnreliableStream,
			packetId,
			size,
			UNRELIABLE_SPLIT_THRESHOLD,
			false,
			clientSeqCounter,
			serverUnreliableBatches
		)
		clientSeqCounter = newSeq :: number
		return b, offset
	end
end

-- [ Flush ]

local function flush()
	drainExactBufferReleaseQueue()

	if IS_SERVER then
		for player, stream in clientReliableStreams do
			local exact, _ = commitStream(stream, true)
			local batches = clientReliableBatches[player]
			if batches then
				if exact then
					table.insert(batches, exact)
				end

				local sentThisFrame = 0
				local i = 1
				while i <= #batches do
					local batch = batches[i]
					encodeServerReliableDelta(player, batch)
					Bridge.sendToClient(true, player, batch)
					deferExactBufferRelease(batch)
					sentThisFrame += 1
					table.remove(batches, i)

					if MAX_PACKETS_PER_FRAME > 0 and sentThisFrame >= MAX_PACKETS_PER_FRAME then
						break
					end
				end
			elseif exact then
				encodeServerReliableDelta(player, exact)
				Bridge.sendToClient(true, player, exact)
				deferExactBufferRelease(exact)
			end
		end

		for player, stream in clientUnreliableStreams do
			local seq = serverSeqCounters[player] or 0
			local exact, newSeq = commitStream(stream, false, seq)
			serverSeqCounters[player] = newSeq :: number

			local batches = clientUnreliableBatches[player]
			if batches then
				if exact then
					table.insert(batches, exact)
				end

				local sentThisFrame = 0
				local i = 1
				while i <= #batches do
					local batch = batches[i]
					Bridge.sendToClient(false, player, batch)
					deferExactBufferRelease(batch)
					sentThisFrame += 1
					table.remove(batches, i)

					if MAX_PACKETS_PER_FRAME > 0 and sentThisFrame >= MAX_PACKETS_PER_FRAME then
						break
					end
				end
			elseif exact then
				Bridge.sendToClient(false, player, exact)
				deferExactBufferRelease(exact)
			end
		end

		local exact, _ = commitStream(broadcastReliableStream, true)
		if exact then
			table.insert(broadcastReliableBatches, exact)
		end

		local sentThisFrame = 0
		local i = 1
		while i <= #broadcastReliableBatches do
			local batch = broadcastReliableBatches[i]
			Bridge.sendToAllClients(true, batch)
			deferExactBufferRelease(batch)
			sentThisFrame += 1
			table.remove(broadcastReliableBatches, i)

			if MAX_PACKETS_PER_FRAME > 0 and sentThisFrame >= MAX_PACKETS_PER_FRAME then
				break
			end
		end
	else
		local exactR, _ = commitStream(serverReliableStream, true)
		if exactR then
			table.insert(serverReliableBatches, exactR)
		end

		local sentThisFrame = 0
		local i = 1
		while i <= #serverReliableBatches do
			local batch = serverReliableBatches[i]
			encodeClientReliableDelta(batch)
			Bridge.sendToServer(true, batch)
			deferExactBufferRelease(batch)
			sentThisFrame += 1
			table.remove(serverReliableBatches, i)

			if MAX_PACKETS_PER_FRAME > 0 and sentThisFrame >= MAX_PACKETS_PER_FRAME then
				break
			end
		end

		local exactU, newSeq = commitStream(serverUnreliableStream, false, clientSeqCounter)
		clientSeqCounter = newSeq :: number
		if exactU then
			table.insert(serverUnreliableBatches, exactU)
		end

		i = 1
		local sentThisFrameU = 0
		while i <= #serverUnreliableBatches do
			local batch = serverUnreliableBatches[i]
			Bridge.sendToServer(false, batch)
			deferExactBufferRelease(batch)
			sentThisFrameU += 1
			table.remove(serverUnreliableBatches, i)

			if MAX_PACKETS_PER_FRAME > 0 and sentThisFrameU >= MAX_PACKETS_PER_FRAME then
				break
			end
		end
	end
end

function Batcher.init()
	RunService.PostSimulation:Connect(flush)
end

function Batcher.removePlayer(player: Player)
	releaseQueuedBatches(clientReliableBatches[player])
	releaseQueuedBatches(clientUnreliableBatches[player])
	clientReliableStreams[player] = nil
	clientUnreliableStreams[player] = nil
	clientReliableBatches[player] = nil
	clientUnreliableBatches[player] = nil
	serverSeqCounters[player] = nil
	lastReceivedSeq[player] = nil
	clientReliableInDeltaByPlayer[player] = nil
	serverReliableOutDeltaByPlayer[player] = nil
end

return Batcher
