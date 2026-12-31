-- Channel.mount() client side: receive hooks feeding Channel._applyUpdate.
-- A fabricated frame travels the mock transport exactly as the server would
-- send it, so subscribers see the decoded state without any Roblox instance.

local origRequire = require
local env = getfenv(0) :: any

local flushCallbacks: { () -> () } = {}

env.game = {
	GetService = function(_, name: string)
		assert(name == "RunService", "client channel test only stubs RunService")
		return {
			IsServer = function()
				return false
			end,
			IsClient = function()
				return true
			end,
			PostSimulation = {
				Connect = function(_, callback)
					table.insert(flushCallbacks, callback)
					return { Disconnect = function() end }
				end,
			},
		}
	end,
}

local Sanitizer = origRequire("../src/Serialization/Sanitizer")

local serializationDir: any = {
	Sanitizer = { __module = Sanitizer },
}
local typesMod: any = {}
local coreDir: any = {}
local networkingDir: any = {}
local rootDir: any = {
	Types = typesMod,
	Serialization = serializationDir,
	Core = coreDir,
	Networking = networkingDir,
}
serializationDir.Parent = rootDir
coreDir.Parent = rootDir
networkingDir.Parent = rootDir

local scriptTree = { Parent = rootDir }

env.require = function(target: any)
	if typeof(target) == "table" and target.__module then
		return target.__module
	end
	return origRequire(target)
end
env.script = scriptTree

local Types = origRequire("../src/Types")
typesMod.__module = Types

scriptTree.Parent = serializationDir
local SchemaCompiler = origRequire("../src/Serialization/SchemaCompiler")
serializationDir.SchemaCompiler = { __module = SchemaCompiler }

scriptTree.Parent = coreDir
local CoreConnection = origRequire("../src/Core/Connection")
coreDir.Connection = { __module = CoreConnection }

scriptTree.Parent = networkingDir
local Group = origRequire("../src/Networking/Group")
networkingDir.Group = { __module = Group }

local Channel = origRequire("../src/Networking/Channel")
networkingDir.Channel = { __module = Channel }

local MockTransport = origRequire("./MockTransport")

local network = MockTransport.new()
local clientHandle = network:addClient({ name = "pevi" })
local serverSend = network:server():channelTransport().sendChannel

Channel.mount(clientHandle:channelTransport())
assert(#flushCallbacks == 0, "client mount installed server flush work")

local ClientHealth: any = Channel.defineChannel({
	name = "ClientHealth",
	schema = {
		hp = Types.u8,
	},
	unreliable = false,
})

local updates: { { entityId: number, state: { [string]: any } } } = {}
ClientHealth:subscribe(function(entityId: number, state: { [string]: any })
	table.insert(updates, { entityId = entityId, state = state })
end)

-- Server-shaped 11-byte channel frame: id u8, entityId u32, seq u16, mask u32, state bytes.
local autoSeq: { [string]: number } = {}
local function nextAutoSeq(channelId: number, entityId: number): number
	local key = `{channelId}:{entityId}`
	local seq = bit32.band((autoSeq[key] or 0) + 1, 0xFFFF)
	autoSeq[key] = seq
	return seq
end

local function frame(entityId: number, mask: number, hp: number, explicitSeq: number?): buffer
	local b = buffer.create(12)
	buffer.writeu8(b, 0, 1)
	buffer.writeu32(b, 1, entityId)
	buffer.writeu16(b, 5, explicitSeq or nextAutoSeq(1, entityId))
	buffer.writeu32(b, 7, mask)
	buffer.writeu8(b, 11, hp)
	return b
end

serverSend(true, frame(42, 0xFFFFFFFF, 90))
assert(#updates == 1, "the keyframe did not reach the subscriber")
assert(updates[1].entityId == 42, "keyframe carried the wrong entity id")
assert(updates[1].state.hp == 90, "keyframe state mismatch")

serverSend(true, frame(42, 1, 80))
assert(#updates == 2, "the delta did not reach the subscriber")
assert(updates[2].state.hp == 80, "delta state mismatch")

-- Anything that is not a buffer stops at the mount's receive guard.
serverSend(true, 42)
serverSend(true, nil)
assert(#updates == 2, "a non-buffer payload reached the subscriber")

-- A frame for a channel this client never defined is dropped quietly.
serverSend(
	true,
	(function()
		local b = buffer.create(12)
		buffer.writeu8(b, 0, 99)
		buffer.writeu32(b, 1, 42)
		buffer.writeu16(b, 5, 1)
		buffer.writeu32(b, 7, 0xFFFFFFFF)
		buffer.writeu8(b, 11, 10)
		return b
	end)()
)
assert(#updates == 2, "an unknown channel id reached the subscriber")

local function destroyFrame(channelId: number, entityId: number, totalLen: number?, explicitSeq: number?): buffer
	local b = buffer.create(totalLen or 11)
	buffer.writeu8(b, 0, channelId)
	buffer.writeu32(b, 1, entityId)
	buffer.writeu16(b, 5, explicitSeq or nextAutoSeq(channelId, entityId))
	buffer.writeu32(b, 7, 0)
	return b
end

local removedIds: { number } = {}
local clientDef = Channel._getRegistry()[1]
local subDuringRemovalConn: any = nil
local remConn1: any = nil
remConn1 = ClientHealth:onRemoved(function(entityId: number)
	assert(clientDef.clientState[entityId] == nil, "clientState was not cleared before onRemoved")
	table.insert(removedIds, entityId)
	remConn1:Disconnect()
end)

-- malformed mask == 0 frames (len ~= 11) get dropped
serverSend(true, destroyFrame(1, 42, 12))
serverSend(true, buffer.create(10))
assert(clientDef.clientState[42] ~= nil, "malformed destroy cleared live clientState")
assert(#removedIds == 0, "malformed destroy triggered onRemoved")
assert(#updates == 2, "malformed destroy triggered subscribe")

-- valid 11-byte tombstone clears clientState and notifies onRemoved once
serverSend(true, destroyFrame(1, 42))
assert(clientDef.clientState[42] == nil, "valid destroy did not free clientState")
assert(#removedIds == 1 and removedIds[1] == 42, "valid destroy did not notify onRemoved")
assert(#updates == 2, "valid destroy triggered subscribe")

-- duplicate or unknown tombstones do nothing
local duplicateRemoved = 0
local dupConn = ClientHealth:onRemoved(function()
	duplicateRemoved += 1
end)
serverSend(true, destroyFrame(1, 42))
serverSend(true, destroyFrame(1, 999))
assert(duplicateRemoved == 0, "duplicate or unknown tombstone triggered onRemoved")
dupConn:Disconnect()

-- error isolation and cross-list disconnect safety
local warnings: { string } = {}
local origWarn = env.warn
env.warn = function(msg: any)
	table.insert(warnings, tostring(msg))
end

local subHits = 0
local remHits = 0
local subConn: any = nil
local remErrConn = ClientHealth:onRemoved(function()
	if subConn then
		subConn:Disconnect()
	end
	error("boom removal")
end)
local remAfterErrConn = ClientHealth:onRemoved(function()
	remHits += 1
end)
subConn = ClientHealth:subscribe(function()
	subHits += 1
	if subDuringRemovalConn then
		subDuringRemovalConn:Disconnect()
	end
end)
local remCheckSub = ClientHealth:onRemoved(function()
	-- disconnected during subscribe dispatch
end)
subDuringRemovalConn = remCheckSub

serverSend(true, frame(55, 0xFFFFFFFF, 66))
assert(subHits == 1, "subscribe did not run before removal disconnect")
serverSend(true, destroyFrame(1, 55))
env.warn = origWarn

assert(remHits == 1, "error in first onRemoved listener blocked second listener")
assert(
	#warnings == 1 and string.find(warnings[1], "removal subscriber error", 1, true) ~= nil,
	"missing removal error warn"
)
assert(clientDef.clientState[55] == nil, "clientState[55] not freed after erroring listener")

-- subConn was disconnected inside onRemoved so next update skips it
serverSend(true, frame(56, 0xFFFFFFFF, 77))
assert(subHits == 1, "subConn disconnected during onRemoved still ran")

remErrConn:Disconnect()
remAfterErrConn:Disconnect()

-- #56: multi-record batch [keyframe, delta, destroy] in one buffer
local function concatBuffers(parts: { buffer }): buffer
	local total = 0
	for _, p in parts do
		total += buffer.len(p)
	end
	local out = buffer.create(total)
	local cursor = 0
	for _, p in parts do
		local n = buffer.len(p)
		buffer.copy(out, cursor, p, 0, n)
		cursor += n
	end
	return out
end

local batchUpdates: { { entityId: number, hp: number } } = {}
local batchRemoved: { number } = {}
local bSub = ClientHealth:subscribe(function(id: number, state: { [string]: any })
	table.insert(batchUpdates, { entityId = id, hp = state.hp })
end)
local bRem = ClientHealth:onRemoved(function(id: number)
	table.insert(batchRemoved, id)
end)

serverSend(
	true,
	concatBuffers({
		frame(700, 0xFFFFFFFF, 40),
		frame(700, 1, 55),
		destroyFrame(1, 700),
	})
)
assert(#batchUpdates == 2, `expected 2 batch updates, got {#batchUpdates}`)
assert(batchUpdates[1].entityId == 700 and batchUpdates[1].hp == 40, "batch keyframe mismatch")
assert(batchUpdates[2].entityId == 700 and batchUpdates[2].hp == 55, "batch delta mismatch")
assert(#batchRemoved == 1 and batchRemoved[1] == 700, "batch destroy did not fire onRemoved")
assert(clientDef.clientState[700] == nil, "batch destroy left clientState behind")

-- #56: atomic pass-1 rejection drops whole batch with zero state changes or callbacks
serverSend(true, frame(701, 0xFFFFFFFF, 10))
local beforeUpdates = #batchUpdates
local beforeRemoved = #batchRemoved

-- truncated tail after valid delta
serverSend(
	true,
	concatBuffers({
		frame(701, 1, 99),
		buffer.create(5),
	})
)
-- invalid mask bit 0x2 on 1-field schema after valid update + destroy
serverSend(
	true,
	concatBuffers({
		frame(701, 1, 88),
		destroyFrame(1, 701),
		frame(702, 2, 12),
	})
)
-- trailing garbage byte after valid record
serverSend(
	true,
	concatBuffers({
		frame(701, 1, 77),
		buffer.create(1),
	})
)

assert(#batchUpdates == beforeUpdates, "corrupt multi-record batch fired subscribe")
assert(#batchRemoved == beforeRemoved, "corrupt multi-record batch fired onRemoved")
assert(clientDef.clientState[701] ~= nil, "corrupt multi-record batch cleared live clientState")
assert(buffer.readu8(clientDef.clientState[701], 0) == 10, "corrupt multi-record batch mutated clientState")

-- cross-channel batch [ch2 keyframe, ch1 delta, ch2 destroy] in one buffer
local ClientUnrel: any = Channel.defineChannel({
	name = "ClientUnrel",
	schema = { val = Types.u8 },
	unreliable = true,
})
local unrelDef = Channel._getRegistry()[2]
local unrelUpdates: { { entityId: number, val: number } } = {}
local unrelRemoved: { number } = {}
local uSub = ClientUnrel:subscribe(function(id: number, state: { [string]: any })
	table.insert(unrelUpdates, { entityId = id, val = state.val })
end)
local uRem = ClientUnrel:onRemoved(function(id: number)
	table.insert(unrelRemoved, id)
end)

local function frameCh2(entityId: number, mask: number, val: number, explicitSeq: number?): buffer
	local b = buffer.create(12)
	buffer.writeu8(b, 0, 2)
	buffer.writeu32(b, 1, entityId)
	buffer.writeu16(b, 5, explicitSeq or nextAutoSeq(2, entityId))
	buffer.writeu32(b, 7, mask)
	buffer.writeu8(b, 11, val)
	return b
end

serverSend(
	true,
	concatBuffers({
		frameCh2(800, 0xFFFFFFFF, 33),
		frame(701, 1, 22),
		destroyFrame(2, 800),
	})
)
assert(
	#unrelUpdates == 1 and unrelUpdates[1].entityId == 800 and unrelUpdates[1].val == 33,
	"cross-ch2 keyframe mismatch"
)
assert(#unrelRemoved == 1 and unrelRemoved[1] == 800, "cross-ch2 destroy did not fire onRemoved")
assert(unrelDef.clientState[800] == nil, "cross-ch2 destroy left clientState behind")
assert(batchUpdates[#batchUpdates].entityId == 701 and batchUpdates[#batchUpdates].hp == 22, "cross-ch1 delta mismatch")

-- exact 11-byte bad-mask record (0 payload bytes, invalid bit 0x2) rejects batch atomically
local function badMaskRecord(channelId: number, entityId: number, mask: number): buffer
	local b = buffer.create(11)
	buffer.writeu8(b, 0, channelId)
	buffer.writeu32(b, 1, entityId)
	buffer.writeu16(b, 5, 1)
	buffer.writeu32(b, 7, mask)
	return b
end

local beforeCh1Updates = #batchUpdates
local beforeCh1Removed = #batchRemoved
local beforeCh2Updates = #unrelUpdates
local beforeCh2Removed = #unrelRemoved

serverSend(
	true,
	concatBuffers({
		frame(701, 1, 99),
		badMaskRecord(1, 702, 2),
	})
)
serverSend(
	true,
	concatBuffers({
		frame(701, 1, 99),
		badMaskRecord(2, 801, 2),
	})
)
assert(#batchUpdates == beforeCh1Updates and #batchRemoved == beforeCh1Removed, "11-byte bad-mask fired ch1 callbacks")
assert(#unrelUpdates == beforeCh2Updates and #unrelRemoved == beforeCh2Removed, "11-byte bad-mask fired ch2 callbacks")
assert(buffer.readu8(clientDef.clientState[701], 0) == 22, "11-byte bad-mask mutated ch1 clientState")
assert(unrelDef.clientState[801] == nil, "11-byte bad-mask mutated ch2 clientState")

-- #57: delta before first keyframe is skipped per-record without allocating zeroed state
local beforeUnseenUpdates = #unrelUpdates
serverSend(
	false,
	concatBuffers({
		frameCh2(900, 1, 77, 5), -- delta for unseen entity 900 -> skip
		frameCh2(901, 0xFFFFFFFF, 44, 1), -- valid keyframe in same batch -> apply
	})
)
assert(unrelDef.clientState[900] == nil, "delta before keyframe allocated zeroed clientState")
assert(
	unrelDef.clientState[901] ~= nil and buffer.readu8(unrelDef.clientState[901], 0) == 44,
	"skipping unseen delta dropped sibling keyframe in same batch"
)
assert(
	#unrelUpdates == beforeUnseenUpdates + 1 and unrelUpdates[#unrelUpdates].entityId == 901,
	"delta before keyframe fired subscribe"
)

-- #57: duplicate and older u16 unreliable updates are dropped
local beforeOrderUpdates = #unrelUpdates
serverSend(false, frameCh2(901, 1, 50, 3)) -- newer: apply
serverSend(false, frameCh2(901, 1, 11, 3)) -- duplicate: drop
serverSend(false, frameCh2(901, 1, 12, 2)) -- older: drop
assert(buffer.readu8(unrelDef.clientState[901], 0) == 50, "stale or duplicate unreliable delta overwrote newer state")
assert(#unrelUpdates == beforeOrderUpdates + 1, "stale or duplicate unreliable delta fired subscribe")

-- #57: u16 wrap-around ordering (65535 -> 0 -> 1, and 65530 -> 5)
serverSend(false, frameCh2(902, 0xFFFFFFFF, 10, 65535))
serverSend(false, frameCh2(902, 1, 20, 0))
serverSend(false, frameCh2(902, 1, 30, 1))
serverSend(false, frameCh2(902, 1, 99, 65535)) -- older across wrap: drop
serverSend(false, frameCh2(902, 1, 98, 65534)) -- older across wrap: drop
assert(buffer.readu8(unrelDef.clientState[902], 0) == 30, "u16 wrap-around 65535->0->1 failed")

serverSend(false, frameCh2(903, 0xFFFFFFFF, 10, 65530))
serverSend(false, frameCh2(903, 1, 40, 5))
serverSend(false, frameCh2(903, 1, 97, 65529)) -- older across wrap: drop
assert(buffer.readu8(unrelDef.clientState[903], 0) == 40, "u16 wrap-around 65530->5 failed")

-- #57: stale unreliable keyframe/delta after reliable destroy tombstone cannot resurrect entity
local beforeGhostSubs = #unrelUpdates
local beforeGhostRems = #unrelRemoved
serverSend(true, destroyFrame(2, 901, 11, 4)) -- reliable tombstone seq 4 > last seq 3
assert(unrelDef.clientState[901] == nil, "tombstone did not clear entity 901")
assert(#unrelRemoved == beforeGhostRems + 1, "tombstone did not fire onRemoved for 901")

serverSend(false, frameCh2(901, 0xFFFFFFFF, 88, 3)) -- delayed keyframe seq 3 -> drop
serverSend(false, frameCh2(901, 1, 89, 2)) -- delayed delta seq 2 -> drop
assert(unrelDef.clientState[901] == nil, "stale unreliable packet resurrected destroyed entity 901")
assert(#unrelUpdates == beforeGhostSubs, "stale unreliable packet after destroy fired subscribe")

-- #57: tombstone arriving before delayed unreliable keyframe suppresses resurrection with 0 onRemoved
beforeGhostSubs = #unrelUpdates
beforeGhostRems = #unrelRemoved
serverSend(true, destroyFrame(2, 904, 11, 5))
serverSend(false, frameCh2(904, 0xFFFFFFFF, 66, 4)) -- delayed keyframe seq 4 -> drop
assert(unrelDef.clientState[904] == nil, "delayed keyframe resurrected entity 904 after early tombstone")
assert(#unrelUpdates == beforeGhostSubs, "suppressed keyframe fired subscribe")
assert(#unrelRemoved == beforeGhostRems, "tombstone for unseen entity fired onRemoved")

-- Blocker #3 regression: duplicate entityId in clientTombRing (512 slots) must not evict newer tombstone seq
do
	serverSend(false, frameCh2(1, 0xFFFFFFFF, 10, 1))
	serverSend(true, destroyFrame(2, 1, 11, 2)) -- slot 1
	local staleKf = frameCh2(1, 0xFFFFFFFF, 30, 3)
	serverSend(false, staleKf)
	for id = 2000, 2509 do
		serverSend(true, destroyFrame(2, id, 11, 1)) -- fills slots 2..511
	end
	serverSend(true, destroyFrame(2, 1, 11, 4)) -- moves slot of entity 1 to 512
	serverSend(true, destroyFrame(2, 2510, 11, 1)) -- wraps to slot 1, must NOT evict entity 1 (slot 512)
	local subsBefore = #unrelUpdates
	serverSend(false, staleKf)
	assert(unrelDef.clientState[1] == nil, "duplicate ring entry evicted clientSeq[1] and resurrected ghost")
	assert(#unrelUpdates == subsBefore, "delayed keyframe after ring wrap fired subscribe")
end

-- Major #4 regression: separate per-channel snapshot buffers let valid ch1 hydrate even when ch99 is unknown
do
	local unknownSnap = buffer.create(12)
	buffer.writeu8(unknownSnap, 0, 99)
	buffer.writeu32(unknownSnap, 1, 1)
	buffer.writeu16(unknownSnap, 5, 1)
	buffer.writeu32(unknownSnap, 7, 0xFFFFFFFF)
	buffer.writeu8(unknownSnap, 11, 5)
	serverSend(true, frame(950, 0xFFFFFFFF, 61, 1))
	serverSend(true, unknownSnap)
	assert(
		clientDef.clientState[950] ~= nil and buffer.readu8(clientDef.clientState[950], 0) == 61,
		"unknown channel snapshot prevented valid channel 1 hydration"
	)
end

-- Adversarial Pass-1 malformed section atomicity suite (valid section prefix + corrupted tail must drop all).
do
	local SecCh: any = Channel.defineChannel({
		name = "ClientSectionSec",
		schema = {
			a = Types.u8,
			b = Types.u16,
		},
		unreliable = false,
	})
	local secChId = #Channel._getRegistry()
	local secDef = Channel._getRegistry()[secChId]
	local secCalls = 0
	local secConn = SecCh:subscribe(function()
		secCalls += 1
	end)

	local function makeValidPrefix(): buffer
		local b = buffer.create(13) -- 9 hdr + 1 id (10) + 3 state bytes
		buffer.writeu8(b, 0, 0xFF)
		buffer.writeu8(b, 1, secChId)
		buffer.writeu8(b, 2, 1) -- KIND_KEYFRAME
		buffer.writeu32(b, 3, 10)
		buffer.writeu16(b, 7, 1)
		buffer.writeu8(b, 9, 10)
		buffer.writeu8(b, 10, 77)
		buffer.writeu16(b, 11, 333)
		return b
	end

	local function concat(a: buffer, b: buffer): buffer
		local out = buffer.create(buffer.len(a) + buffer.len(b))
		buffer.copy(out, 0, a, 0, buffer.len(a))
		buffer.copy(out, buffer.len(a), b, 0, buffer.len(b))
		return out
	end

	local function expectDropped(label: string, payload: buffer)
		local before = secCalls
		serverSend(true, payload)
		assert(secDef.clientState[10] == nil, `{label}: valid prefix mutated clientState`)
		assert(secCalls == before, `{label}: valid prefix fired subscribe`)
	end

	local chB = string.char(secChId)
	local validPrefix = makeValidPrefix()
	local cases: { { any } } = {
		{ "short header", buffer.fromstring("\xff" .. chB .. "\x01") },
		{ "unknown channel", buffer.fromstring("\xff\x7f\x00\x01\x00\x00\x00\x01\x00\x01") },
		{ "count zero", buffer.fromstring("\xff" .. chB .. "\x00\x01\x00\x00\x00\x00\x00") },
		{ "reserved flags", buffer.fromstring("\xff" .. chB .. "\x10\x01\x00\x00\x00\x01\x00\x01") },
		{ "invalid kind 3", buffer.fromstring("\xff" .. chB .. "\x03\x01\x00\x00\x00\x01\x00\x01") },
		{ "sub-delta on keyframe", buffer.fromstring("\xff" .. chB .. "\x05\x01\x00\x00\x00\x01\x00\x01\x00\x00\x00") },
		{ "transpose on destroy", buffer.fromstring("\xff" .. chB .. "\x08\x01\x00\x00\x00\x01\x00\x01") },
		{ "truncated varint", buffer.fromstring("\xff" .. chB .. "\x00\x01\x00\x00\x00\x01\x00\x80") },
		{
			"overflow varint byte5",
			buffer.fromstring("\xff" .. chB .. "\x00\x01\x00\x00\x00\x01\x00\x80\x80\x80\x80\x10"),
		},
		{ "overlong varint zero", buffer.fromstring("\xff" .. chB .. "\x00\x01\x00\x00\x00\x01\x00\x80\x00") },
		{ "overlong varint one", buffer.fromstring("\xff" .. chB .. "\x00\x01\x00\x00\x00\x01\x00\x81\x00") },
		{
			"overlong varint byte5 zero",
			buffer.fromstring("\xff" .. chB .. "\x00\x01\x00\x00\x00\x01\x00\x81\x80\x80\x80\x00"),
		},
		{
			"sub-delta on unreliable channel",
			buffer.fromstring("\xff\x02\x06\x01\x00\x00\x00\x01\x00\x01\x01\x01\x05"),
		},
		{ "duplicate id delta=0", buffer.fromstring("\xff" .. chB .. "\x00\x01\x00\x00\x00\x02\x00\x05\x00") },
		{
			"u32 id overflow",
			buffer.fromstring("\xff" .. chB .. "\x00\x01\x00\x00\x00\x02\x00\xff\xff\xff\xff\x0f\x01"),
		},
		{ "presentMask zero", buffer.fromstring("\xff" .. chB .. "\x02\x01\x00\x00\x00\x01\x00\x01\x00\x00") },
		{ "invalid field bit", buffer.fromstring("\xff" .. chB .. "\x02\x01\x00\x00\x00\x01\x00\x01\x04\x00") },
		{ "covered not subset", buffer.fromstring("\xff" .. chB .. "\x02\x01\x00\x00\x00\x01\x00\x01\x01\x02") },
		{
			"nonzero bitmap pad",
			-- count=3 (lastMask=0x07), f0 covered (skips needRowCheck), f1 bitmap=0x09 (popcount=2 < 3, bit 3 set).
			buffer.fromstring(
				"\xff" .. chB .. "\x02\x01\x00\x00\x00\x03\x00\x01\x01\x01\x03\x01\x11\x22\x33\x09\x01\x00\x02\x00"
			),
		},
		{
			"zero popcount partial",
			buffer.fromstring("\xff" .. chB .. "\x02\x01\x00\x00\x00\x02\x00\x01\x01\x03\x01\x00\x01\x02\x00\x03\x00"),
		},
		{
			"full popcount partial",
			buffer.fromstring("\xff" .. chB .. "\x02\x01\x00\x00\x00\x02\x00\x01\x01\x03\x01\x03\x01\x02\x00\x03\x00"),
		},
		{
			"ghost row zero fields",
			buffer.fromstring("\xff" .. chB .. "\x02\x01\x00\x00\x00\x02\x00\x01\x01\x03\x00\x01\x01\x01\x02\x00"),
		},
		{ "truncated data bytes", buffer.fromstring("\xff" .. chB .. "\x01\x01\x00\x00\x00\x01\x00\x01\x05\x06") },
	}
	for _, caseItem in cases do
		expectDropped(caseItem[1], concat(validPrefix, caseItem[2]))
	end

	-- Confirm a valid keyframe + valid sub-delta section applies and wraps u8 cleanly.
	serverSend(true, validPrefix)
	assert(
		secDef.clientState[10] ~= nil and buffer.readu8(secDef.clientState[10], 0) == 77,
		"valid section keyframe failed"
	)
	local subDelta = buffer.fromstring("\xff" .. chB .. "\x06\x0b\x00\x00\x00\x01\x00\x0a\x01\x01\xf6") -- + (-10 mod 256) => 67
	serverSend(true, subDelta)
	assert(buffer.readu8(secDef.clientState[10], 0) == 67, "valid section sub-delta wrap failed")
	-- Duplicate batchSeq must be ignored.
	serverSend(true, subDelta)
	assert(buffer.readu8(secDef.clientState[10], 0) == 67, "duplicate section batchSeq mutated state")

	-- Legacy u16 record cannot regress clientSeq once a section batchSeq > 0xFFFF.
	local highKf = buffer.create(13)
	buffer.writeu8(highKf, 0, 0xFF)
	buffer.writeu8(highKf, 1, secChId)
	buffer.writeu8(highKf, 2, 1)
	buffer.writeu32(highKf, 3, 0x00020005)
	buffer.writeu16(highKf, 7, 1)
	buffer.writeu8(highKf, 9, 10)
	buffer.writeu8(highKf, 10, 91)
	buffer.writeu16(highKf, 11, 500)
	serverSend(true, highKf)
	assert(secDef.clientSeq[10] == 0x00020005, "high batchSeq did not record")
	local legacyLow = buffer.create(14)
	buffer.writeu8(legacyLow, 0, secChId)
	buffer.writeu32(legacyLow, 1, 10)
	buffer.writeu16(legacyLow, 5, 6)
	buffer.writeu32(legacyLow, 7, 0xFFFFFFFF)
	buffer.writeu8(legacyLow, 11, 12)
	buffer.writeu16(legacyLow, 12, 12)
	serverSend(true, legacyLow)
	assert(
		secDef.clientSeq[10] == 0x00020005 and buffer.readu8(secDef.clientState[10], 0) == 91,
		"legacy u16 frame regressed u32 batchSeq"
	)

	-- Blocker 3 regression: re-entrant KIND_DELTA cannot double-apply sub-delta or regress seq after destroy.
	local reCh: any = Channel.defineChannel({
		name = "ClientReentDelta",
		schema = { hp = Types.u8 },
		unreliable = true,
	})
	local reChId = #Channel._getRegistry()
	local reDef = Channel._getRegistry()[reChId]
	local reChB = string.char(reChId)
	local reMode = "none"
	local reHits = 0
	local reRemoved = 0
	local subDelta2 = buffer.fromstring("\xff" .. reChB .. "\x02\x02\x00\x00\x00\x02\x00\x01\x01\x01\x01\x0f\x14")
	local destroy2Seq3 = buffer.fromstring("\xff" .. reChB .. "\x00\x03\x00\x00\x00\x01\x00\x02")
	local nestedDelta = buffer.fromstring("\xff" .. reChB .. "\x02\x04\x00\x00\x00\x01\x00\x01\x01\x01\x33")
	local reConn = reCh:subscribe(function(id: number, _state: { [string]: any })
		if id == 1 and reMode == "destroy" then
			reMode = "done"
			serverSend(true, destroy2Seq3)
		elseif id == 1 and reMode == "nested" then
			reMode = "done"
			serverSend(true, nestedDelta)
		elseif id == 2 and reRemoved > 0 then
			reHits += 1
		end
	end)
	local reRemConn = reCh:onRemoved(function(id: number)
		if id == 2 then
			reRemoved += 1
		end
	end)
	serverSend(true, buffer.fromstring("\xff" .. reChB .. "\x01\x01\x00\x00\x00\x02\x00\x01\x01\x0a\x0a"))
	-- Verify nested valid delta works cleanly while applyingDepth > 1.
	reMode = "nested"
	serverSend(true, subDelta2)
	assert(buffer.readu8(reDef.clientState[1], 0) == 0x33, "nested delta (applyingDepth > 1) did not apply")
	assert(buffer.readu8(reDef.clientState[2], 0) == 0x14, "outer delta row 2 did not apply after nested call")

	-- Reliable sub-delta re-entrancy must never double-apply entity 2.
	local reRel: any = Channel.defineChannel({
		name = "ClientReentRelSub",
		schema = { hp = Types.u8 },
		unreliable = false,
	})
	local rrId = #Channel._getRegistry()
	local rrDef = Channel._getRegistry()[rrId]
	local rrB = string.char(rrId)
	local rrSub = buffer.fromstring("\xff" .. rrB .. "\x06\x02\x00\x00\x00\x02\x00\x01\x01\x01\x01\x05\x05")
	local rrFired = false
	local rrConn = reRel:subscribe(function(id: number)
		if id == 1 and not rrFired then
			rrFired = true
			serverSend(true, rrSub)
		end
	end)
	serverSend(true, buffer.fromstring("\xff" .. rrB .. "\x01\x01\x00\x00\x00\x02\x00\x01\x01\x0a\x0a"))
	serverSend(true, rrSub)
	assert(
		buffer.readu8(rrDef.clientState[2], 0) == 15,
		`re-entrant sub-delta double-applied entity 2: got {buffer.readu8(rrDef.clientState[2], 0)}`
	)
	rrConn:Disconnect()

	-- Re-entrant destroy for entity 2 during entity 1 subscribe must not regress seq or fire ghost subscribe.
	serverSend(true, buffer.fromstring("\xff" .. reChB .. "\x01\x01\x00\x00\x00\x02\x00\x01\x01\x0a\x0a"))
	reDef.clientState[1] = nil
	reDef.clientSeq[1] = nil
	reDef.clientState[2] = nil
	reDef.clientSeq[2] = nil
	reRemoved = 0
	reHits = 0
	serverSend(true, buffer.fromstring("\xff" .. reChB .. "\x01\x01\x00\x00\x00\x02\x00\x01\x01\x0a\x0a"))
	reMode = "destroy"
	serverSend(true, subDelta2)
	assert(reRemoved == 1, "re-entrant destroy did not fire onRemoved")
	assert(reHits == 0, "ghost subscribe fired for entity 2 after re-entrant destroy")
	assert(reDef.clientSeq[2] == 3, `clientSeq[2] regressed from 3 to {tostring(reDef.clientSeq[2])}`)
	reConn:Disconnect()
	reRemConn:Disconnect()

	-- Multi-type transposed round-trip (u8, f16, f32, Vector3F16, Vector3) + sparse partial-bitmap delta with rejected row.
	local prevVec3 = env.Vector3
	env.Vector3 = origRequire("@lune/roblox").Vector3
	local mtCh: any = Channel.defineChannel({
		name = "ClientMultiTrans",
		schema = {
			a = Types.u8,
			b = Types.f16,
			c = Types.f32,
			d = Types.Vector3F16,
			e = Types.Vector3,
		},
		unreliable = false,
	})
	local mtId = #Channel._getRegistry()
	local mtDef = Channel._getRegistry()[mtId]
	local mtSeen: { [number]: { [string]: any } } = {}
	local mtConn = mtCh:subscribe(function(id: number, st: { [string]: any })
		mtSeen[id] = st
	end)
	-- Keyframe with 10 rows (ids 1..10), transposed (FLAG_TRANSPOSED | KIND_KEYFRAME = 0x09), stateSize = 25.
	local mtSize = mtDef.compiled.fixedSize :: number
	local rawRows = table.create(10)
	for r = 1, 10 do
		local rb = buffer.create(mtSize)
		Types.u8.write(rb, mtDef.compiled.fieldsByName.a.offset, r * 3)
		Types.f16.write(rb, mtDef.compiled.fieldsByName.b.offset, r * 0.5)
		Types.f32.write(rb, mtDef.compiled.fieldsByName.c.offset, r * 1.25)
		Types.Vector3F16.write(rb, mtDef.compiled.fieldsByName.d.offset, env.Vector3.new(r, r * 0.5, -r))
		Types.Vector3.write(rb, mtDef.compiled.fieldsByName.e.offset, env.Vector3.new(r * 2, r + 0.25, -r * 0.5))
		rawRows[r] = rb
	end
	local kfBuf = buffer.create(9 + 10 + 10 * mtSize)
	buffer.writeu8(kfBuf, 0, 0xFF)
	buffer.writeu8(kfBuf, 1, mtId)
	buffer.writeu8(kfBuf, 2, 0x09)
	buffer.writeu32(kfBuf, 3, 1)
	buffer.writeu16(kfBuf, 7, 10)
	for r = 1, 10 do
		buffer.writeu8(kfBuf, 9 + r - 1, 1)
	end
	for byteIdx = 0, mtSize - 1 do
		for r = 1, 10 do
			buffer.writeu8(kfBuf, 19 + byteIdx * 10 + r - 1, buffer.readu8(rawRows[r], byteIdx))
		end
	end
	serverSend(true, kfBuf)
	for r = 1, 10 do
		assert(mtSeen[r] ~= nil, `missing transposed keyframe row {r}`)
		assert(mtSeen[r].a == r * 3, `row {r} u8 mismatch`)
		assert(mtSeen[r].b == r * 0.5, `row {r} f16 mismatch`)
		assert(mtSeen[r].c == r * 1.25, `row {r} f32 mismatch`)
		assert(mtSeen[r].d == env.Vector3.new(r, r * 0.5, -r), `row {r} Vector3F16 mismatch`)
		assert(mtSeen[r].e == env.Vector3.new(r * 2, r + 0.25, -r * 0.5), `row {r} Vector3 mismatch`)
	end
	-- Sparse partial-bitmap delta: mark row 2 stale by advancing clientSeq[2] = 5, send seq = 2 affecting rows 1..10.
	mtDef.clientSeq[2] = 5
	local bOff = mtDef.compiled.fieldsByName.b.offset
	local dOff = mtDef.compiled.fieldsByName.d.offset
	local aIdxBit = bit32.lshift(1, mtDef.compiled.fieldsByName.a.index)
	local bIdxBit = bit32.lshift(1, mtDef.compiled.fieldsByName.b.index)
	local dIdxBit = bit32.lshift(1, mtDef.compiled.fieldsByName.d.index)
	-- present=a|b|d, covered=a|d, partial=b (rows 1,3..9 => 8 rows transposed)
	local bmBuf = buffer.create(9 + 10 + 2 + 10 + 2 + 8 * 2 + 10 * 6)
	local oMt = 0
	buffer.writeu8(bmBuf, oMt, 0xFF)
	buffer.writeu8(bmBuf, oMt + 1, mtId)
	buffer.writeu8(bmBuf, oMt + 2, 0x0E) -- KIND_DELTA | FLAG_SUB_DELTA | FLAG_TRANSPOSED
	buffer.writeu32(bmBuf, oMt + 3, 2)
	buffer.writeu16(bmBuf, oMt + 7, 10)
	oMt = 9
	for _ = 1, 10 do
		buffer.writeu8(bmBuf, oMt, 1)
		oMt += 1
	end
	buffer.writeu8(bmBuf, oMt, bit32.bor(aIdxBit, bIdxBit, dIdxBit))
	buffer.writeu8(bmBuf, oMt + 1, bit32.bor(aIdxBit, dIdxBit))
	oMt += 2
	-- Column order follows compiled.fields (alphabetical: a, b, c, d, e).
	for r = 1, 10 do
		buffer.writeu8(bmBuf, oMt + r - 1, 1) -- a + 1
	end
	oMt += 10
	-- Bitmap for rows 1, 3..9 = 0b11111101 (0xFD), 0b00000001 (0x01) -> 8 rows.
	buffer.writeu8(bmBuf, oMt, 0xFD)
	buffer.writeu8(bmBuf, oMt + 1, 0x01)
	oMt += 2
	local bSubRows = table.create(8)
	local bRowIds = { 1, 3, 4, 5, 6, 7, 8, 9 }
	for k = 1, 8 do
		local id = bRowIds[k]
		local nb = buffer.create(2)
		Types.f16.write(nb, 0, id * 0.5 + 1.0)
		local sb = buffer.create(2)
		buffer.writeu8(sb, 0, bit32.band(buffer.readu8(nb, 0) - buffer.readu8(rawRows[id], bOff), 0xFF))
		buffer.writeu8(sb, 1, bit32.band(buffer.readu8(nb, 1) - buffer.readu8(rawRows[id], bOff + 1), 0xFF))
		bSubRows[k] = sb
	end
	for byteIdx = 0, 1 do
		for k = 1, 8 do
			buffer.writeu8(bmBuf, oMt + byteIdx * 8 + k - 1, buffer.readu8(bSubRows[k], byteIdx))
		end
	end
	oMt += 16
	local dSubRows = table.create(10)
	for r = 1, 10 do
		local nd = buffer.create(6)
		Types.Vector3F16.write(nd, 0, env.Vector3.new(r + 1, r * 0.5 + 0.5, -r - 1))
		local sd = buffer.create(6)
		for bi = 0, 5 do
			buffer.writeu8(sd, bi, bit32.band(buffer.readu8(nd, bi) - buffer.readu8(rawRows[r], dOff + bi), 0xFF))
		end
		dSubRows[r] = sd
	end
	for byteIdx = 0, 5 do
		for r = 1, 10 do
			buffer.writeu8(bmBuf, oMt + byteIdx * 10 + r - 1, buffer.readu8(dSubRows[r], byteIdx))
		end
	end
	serverSend(true, bmBuf)
	assert(
		mtSeen[2].a == 6 and mtSeen[2].b == 1.0 and mtSeen[2].d == env.Vector3.new(2, 1, -2),
		"rejected row 2 was mutated"
	)
	assert(
		mtSeen[1].a == 4 and mtSeen[1].b == 1.5 and mtSeen[1].d == env.Vector3.new(2, 1, -2),
		"row 1 sparse transposed delta mismatch"
	)
	assert(
		mtSeen[9].a == 28 and mtSeen[9].b == 5.5 and mtSeen[9].d == env.Vector3.new(10, 5, -10),
		"row 9 sparse transposed delta mismatch"
	)
	assert(
		mtSeen[10].a == 31 and mtSeen[10].b == 5.0 and mtSeen[10].d == env.Vector3.new(11, 5.5, -11),
		"row 10 non-partial field changed"
	)
	mtConn:Disconnect()
	env.Vector3 = prevVec3

	-- Throwing custom .read() is isolated via pcall and never leaks applyingDepth.
	local badOnce = true
	local throwingType: Types.Type<number> = {
		read = function(b: buffer, o: number): number
			if badOnce and buffer.readu8(b, o) == 1 then
				badOnce = false
				error("boom read")
			end
			return buffer.readu8(b, o)
		end,
		write = buffer.writeu8,
		size = 1,
		getSize = function()
			return 1
		end,
		isFixed = true,
	}
	local throwCh: any = Channel.defineChannel({
		name = "ClientThrowingRead",
		schema = { v = throwingType },
		unreliable = false,
	})
	local tId = #Channel._getRegistry()
	local tB = string.char(tId)
	local tGot: { [number]: number } = {}
	local tConn = throwCh:subscribe(function(id: number, st: { [string]: any })
		tGot[id] = st.v
	end)
	local savedWarn = env.warn
	local tWarns = 0
	env.warn = function()
		tWarns += 1
	end
	serverSend(true, buffer.fromstring("\xff" .. tB .. "\x01\x01\x00\x00\x00\x02\x00\x01\x01\x01\x02"))
	env.warn = savedWarn
	assert(tWarns == 1, "throwing custom read did not warn")
	assert(tGot[1] == nil and tGot[2] == 2, "throwing custom read aborted sibling row 2")
	tConn:Disconnect()

	secConn:Disconnect()
end

uSub:Disconnect()
uRem:Disconnect()
bSub:Disconnect()
bRem:Disconnect()

print("channel client mount tests passed")
