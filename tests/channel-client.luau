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

uSub:Disconnect()
uRem:Disconnect()
bSub:Disconnect()
bRem:Disconnect()

print("channel client mount tests passed")
