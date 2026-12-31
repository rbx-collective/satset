-- Channel.mount() server side: flush step routing over an injected adapter.
-- The Flush should go through exactly one send per dirty frame, stay keyed to
-- the channel's reliability flag, and leave nothing behind when unmounted.

local roblox = require("@lune/roblox")
local origRequire = require
local env = getfenv(0) :: any
env.Vector3 = roblox.Vector3

local flushCallbacks: { () -> () } = {}

env.game = {
	GetService = function(_, name: string)
		assert(name == "RunService", "server channel test only stubs RunService")
		return {
			IsServer = function()
				return true
			end,
			IsClient = function()
				return false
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
local serverHandle = network:server()

-- Unmounted: a dirty entity is buffered, and no transport receives anything.
local Health: any = Channel.defineChannel({
	name = "ServerHealth",
	schema = {
		hp = Types.u8,
	},
	unreliable = false,
	resyncInterval = math.huge,
})
local healthEntity = Health:create(7, { hp = 90 })

local function runFlushStep()
	for _, callback in flushCallbacks do
		callback()
	end
end

runFlushStep()
assert(network:getStats().broadcastSends == 0, "bytes left the server before mount")

-- The adapter under test records on the way through and forwards to the mock
-- transport.
local sends: { { reliable: any, payload: buffer } } = {}
local targetedSends: { { reliable: any, player: any, payload: buffer } } = {}
local rawAdapter = serverHandle:channelTransport()
local adapter = {
	sendChannel = function(reliable, payload)
		table.insert(sends, { reliable = reliable, payload = payload })
		rawAdapter.sendChannel(reliable, payload)
	end,
	onChannel = rawAdapter.onChannel,
	sendChannelToClient = function(reliable, player, payload)
		table.insert(targetedSends, { reliable = reliable, player = player, payload = payload })
		rawAdapter.sendChannelToClient(reliable, player, payload)
	end,
	onChannelReady = rawAdapter.onChannelReady,
}

assert(not pcall(Channel.mount, {
	sendChannel = function() end,
	onChannel = function() end,
	sendChannelToClient = 123,
}), "Channel.mount accepted non-function sendChannelToClient")
assert(not pcall(Channel.mount, {
	sendChannel = function() end,
	onChannel = function() end,
	sendChannelReady = "bad",
}), "Channel.mount accepted non-function sendChannelReady")
assert(not pcall(Channel.mount, {
	sendChannel = function() end,
	onChannel = function() end,
	onChannelReady = true,
}), "Channel.mount accepted non-function onChannelReady")

Channel.mount(adapter :: any)
assert(not pcall(Channel.mount, {
	sendChannel = function() end,
	onChannel = function() end,
	sendChannelToClient = 123,
}), "Channel.mount accepted non-function sendChannelToClient")
assert(not pcall(Channel.mount, {
	sendChannel = function() end,
	onChannel = function() end,
	sendChannelReady = "bad",
}), "Channel.mount accepted non-function sendChannelReady")
assert(not pcall(Channel.mount, {
	sendChannel = function() end,
	onChannel = function() end,
	onChannelReady = true,
}), "Channel.mount accepted non-function onChannelReady")

Channel.mount(adapter :: any) -- second mount is a no-op

runFlushStep() -- keyframe: the first state is always a full resend
assert(#sends == 1, `flush sent {#sends} payloads, expected 1 keyframe`)

local keyframe = sends[1]
assert(keyframe.reliable == true, "an unreliable=false channel left through the unreliable route")
assert(buffer.len(keyframe.payload) == 12, "keyframe length changed")
assert(buffer.readu8(keyframe.payload, 0) == 1, "channel id mismatch")
assert(buffer.readu32(keyframe.payload, 1) == 7, "entity id mismatch")
assert(buffer.readu16(keyframe.payload, 5) == 1, "keyframe seq mismatch")
assert(buffer.readu32(keyframe.payload, 7) == 0xFFFFFFFF, "keyframe mask is not full")
assert(buffer.readu8(keyframe.payload, 11) == 90, "keyframe state mismatch")

-- One more flush with no changes sends nothing at all.
runFlushStep()
assert(#sends == 1, "a clean frame produced bytes")

-- A dirty field is a delta frame: 11-byte header plus just the changed field.
healthEntity:set("hp", 80)
runFlushStep()
assert(#sends == 2, "delta frame is missing")
local delta = sends[2]
assert(delta.reliable == true, "delta left through the wrong route")
assert(buffer.len(delta.payload) == 12, "delta frame length changed")
assert(buffer.readu8(delta.payload, 0) == 1, "delta channel id mismatch")
assert(buffer.readu32(delta.payload, 1) == 7, "delta entity id mismatch")
assert(buffer.readu16(delta.payload, 5) == 2, "delta seq mismatch")
assert(buffer.readu32(delta.payload, 7) == 1, "delta mask did not flag only the changed field")
assert(buffer.readu8(delta.payload, 11) == 80, "delta state mismatch")

-- An unreliable channel rides the unreliable route.
local Speed: any = Channel.defineChannel({
	name = "ServerSpeed",
	schema = {
		speed = Types.u8,
	},
	unreliable = true,
	resyncInterval = 0, -- every flush is a resync frame
})
Speed:create(100, { speed = 25 })
runFlushStep()
assert(#sends == 3, "the second channel is missing from the flush")
local speedFrame = sends[3]
assert(speedFrame.reliable == false, "an unreliable channel left through the reliable route")
assert(buffer.readu8(speedFrame.payload, 0) == 2, "second channel id mismatch")
assert(buffer.readu32(speedFrame.payload, 1) == 100, "second entity id mismatch")
assert(buffer.readu16(speedFrame.payload, 5) == 1, "speed keyframe seq mismatch")
assert(buffer.readu32(speedFrame.payload, 7) == 0xFFFFFFFF, "speed keyframe mask is not full")
assert(buffer.readu8(speedFrame.payload, 11) == 25, "speed keyframe state mismatch")

assert(network:getStats().broadcastSends == 3, "the mock transport missed the sends")

local function parseBatch(
	payload: buffer
): { { channelId: number, entityId: number, seq: number, mask: number, data: buffer } }
	local reg = Channel._getRegistry()
	local out = {}
	local offset = 0
	local totalLen = buffer.len(payload)
	while offset < totalLen do
		local channelId = buffer.readu8(payload, offset)
		local entityId = buffer.readu32(payload, offset + 1)
		local seq = buffer.readu16(payload, offset + 5)
		local mask = buffer.readu32(payload, offset + 7)
		offset += 11
		local def = reg[channelId]
		assert(def ~= nil, `batch contained unknown channel {channelId}`)

		local payloadSize = 0
		if mask == 0 then
			payloadSize = 0
		elseif mask == 0xFFFFFFFF then
			payloadSize = def.compiled.fixedSize :: number
		else
			for i, field in def.compiled.fields do
				if bit32.band(mask, def.fieldBits[i]) ~= 0 then
					payloadSize += field.type.size
				end
			end
		end

		local data = buffer.create(payloadSize)
		if payloadSize > 0 then
			buffer.copy(data, 0, payload, offset, payloadSize)
		end
		offset += payloadSize

		table.insert(out, {
			channelId = channelId,
			entityId = entityId,
			seq = seq,
			mask = mask,
			data = data,
		})
	end
	assert(offset == totalLen, "batch ended mid-record")
	return out
end

local function sendsFor(
	startIdx: number,
	channelId: number
): { { reliable: any, entityId: number, seq: number, mask: number, data: buffer, payload: buffer } }
	local out = {}
	for i = startIdx, #sends do
		local send = sends[i]
		for _, rec in parseBatch(send.payload) do
			if rec.channelId == channelId then
				table.insert(out, {
					reliable = send.reliable,
					entityId = rec.entityId,
					seq = rec.seq,
					mask = rec.mask,
					data = rec.data,
					payload = send.payload,
				})
			end
		end
	end
	return out
end

-- synced reliable destroy emits 11-byte tombstone (mask == 0) with monotonic seq 3
local start = #sends + 1
healthEntity:destroy()
healthEntity:destroy() -- second destroy is a no-op
healthEntity:set("hp", 11) -- set on dead handle does nothing
runFlushStep()
local relDestroys = sendsFor(start, 1)
assert(#relDestroys == 1, `expected 1 record for Health after reliable destroy, got {#relDestroys}`)
local relDestroy = relDestroys[1]
assert(relDestroy.reliable == true, "reliable destroy took the wrong route")
assert(buffer.len(relDestroy.payload) == 11, "destroy tombstone length must be 11 bytes")
assert(relDestroy.entityId == 7, "destroy entity id mismatch")
assert(relDestroy.seq == 3, `destroy seq must advance to 3, got {relDestroy.seq}`)
assert(relDestroy.mask == 0, "destroy mask must be 0")

-- clean frame after destroy emits nothing for Health
start = #sends + 1
runFlushStep()
assert(#sendsFor(start, 1) == 0, "clean frame after destroy emitted bytes")

-- unreliable channel destroy still takes the reliable lane
local UnrelCh: any = Channel.defineChannel({
	name = "ServerUnrelDestroy",
	schema = {
		val = Types.u8,
	},
	unreliable = true,
	resyncInterval = math.huge,
})
start = #sends + 1
local unrelEntity = UnrelCh:create(200, { val = 55 })
runFlushStep()
local unrelKeyframes = sendsFor(start, 3)
assert(#unrelKeyframes == 1 and unrelKeyframes[1].reliable == false, "unreliable keyframe did not use unreliable lane")
start = #sends + 1
unrelEntity:destroy()
runFlushStep()
local unrelDestroys = sendsFor(start, 3)
assert(#unrelDestroys == 1, `expected 1 record after unreliable destroy, got {#unrelDestroys}`)
assert(unrelDestroys[1].reliable == true, "unreliable channel destroy tombstone did not force reliable lane")
assert(buffer.len(unrelDestroys[1].payload) == 11, "unreliable destroy tombstone length must be 11 bytes")
assert(unrelDestroys[1].entityId == 200, "unreliable destroy entity id mismatch")
assert(unrelDestroys[1].seq == 2, "unreliable destroy seq mismatch")
assert(unrelDestroys[1].mask == 0, "unreliable destroy mask must be 0")

-- create then destroy before first flush sends nothing
start = #sends + 1
local unsynced = Health:create(301, { hp = 12 })
unsynced:destroy()
runFlushStep()
assert(#sendsFor(start, 1) == 0, "unsynced create+destroy emitted bytes")

-- same-frame destroy + recreate drops tombstone and sends fresh keyframe
start = #sends + 1
local reused = Health:create(302, { hp = 10 })
runFlushStep()
local r1 = sendsFor(start, 1)
assert(#r1 == 1 and r1[1].mask == 0xFFFFFFFF, "expected initial keyframe for 302")
start = #sends + 1
reused:destroy()
local reused2 = Health:create(302, { hp = 42 })
runFlushStep()
local r2 = sendsFor(start, 1)
assert(#r2 == 1, "recreate in same frame did not emit keyframe")
assert(r2[1].entityId == 302, "recreate entity id mismatch")
assert(r2[1].mask == 0xFFFFFFFF, "recreate did not emit full keyframe")
assert(buffer.readu8(r2[1].data, 0) == 42, "recreate payload mismatch")

-- destroy -> recreate -> destroy before flush still flushes tombstone
start = #sends + 1
reused2:destroy()
local reused3 = Health:create(302, { hp = 77 })
reused3:destroy()
runFlushStep()
local r3 = sendsFor(start, 1)
assert(#r3 == 1, "destroy-recreate-destroy before flush dropped tombstone")
assert(r3[1].entityId == 302, "tombstone entity id mismatch")
assert(r3[1].mask == 0, "destroy-recreate-destroy did not emit tombstone")

-- overwriting same id makes old handle dead; killing new handle still flushes tombstone
start = #sends + 1
local oldHandle = Health:create(303, { hp = 5 })
runFlushStep()
assert(#sendsFor(start, 1) == 1, "expected keyframe for 303")
start = #sends + 1
local newHandle = Health:create(303, { hp = 88 })
oldHandle:destroy()
runFlushStep()
local r4 = sendsFor(start, 1)
assert(#r4 == 1, "oldHandle destroy killed overwritten entity")
assert(r4[1].entityId == 303, "overwrite entity id mismatch")
assert(r4[1].mask == 0xFFFFFFFF, "overwrite did not send keyframe")
assert(buffer.readu8(r4[1].data, 0) == 88, "overwrite payload mismatch")
start = #sends + 1
newHandle:destroy()
runFlushStep()
local r5 = sendsFor(start, 1)
assert(#r5 == 1, "newHandle destroy did not emit tombstone")
assert(r5[1].entityId == 303 and r5[1].mask == 0, "newHandle tombstone mismatch")

-- #56: 100 reliable creates in one frame pack into one reliable send
start = #sends + 1
local relBatch = {}
for i = 1, 100 do
	relBatch[i] = Health:create(1000 + i, { hp = i % 255 })
end
runFlushStep()
local relBatchSends = 0
for i = start, #sends do
	if sends[i].reliable then
		relBatchSends += 1
	end
end
assert(relBatchSends == 1, `expected 1 batched reliable send for 100 creates, got {relBatchSends}`)
assert(#sendsFor(start, 1) == 100, `expected 100 packed Health records, got {#sendsFor(start, 1)}`)

-- #56: 100 unreliable updates > 900 B split into <= 900 B chunks
local UnrelBatch: any = Channel.defineChannel({
	name = "ServerUnrelBatch",
	schema = {
		hp = Types.u8,
		x = Types.f32,
	},
	unreliable = true,
	resyncInterval = math.huge,
})
for i = 1, 100 do
	UnrelBatch:create(2000 + i, { hp = 50, x = i * 1.0 })
end
-- wait out Speed resync by setting it huge? No, just filter channel 4 and check unreliable send sizes!
start = #sends + 1
runFlushStep()
local unrelChunkCount = 0
local maxUnrelLen = 0
for i = start, #sends do
	if not sends[i].reliable then
		unrelChunkCount += 1
		local len = buffer.len(sends[i].payload)
		if len > maxUnrelLen then
			maxUnrelLen = len
		end
	end
end
assert(unrelChunkCount == 2, `expected 2 unreliable chunks for 1600 B + 12 B Speed, got {unrelChunkCount}`)
assert(maxUnrelLen <= 900, `unreliable chunk exceeded 900 B MTU: {maxUnrelLen}`)
assert(#sendsFor(start, 4) == 100, `expected 100 unreliable records across chunks, got {#sendsFor(start, 4)}`)

-- #56: byte-level no-op skip for u8, f32, Vector3 (12 B), f16 ties, and NaN bit patterns
local rawF32: Types.Type<number> = {
	read = buffer.readf32,
	write = buffer.writef32,
	size = 4,
	getSize = function()
		return 4
	end,
	isFixed = true,
}
local NoopCh: any = Channel.defineChannel({
	name = "ServerNoop",
	schema = {
		hp = Types.u8,
		x = Types.f32,
		raw = rawF32,
		pos = Types.Vector3,
		half = Types.f16,
	},
	unreliable = false,
	resyncInterval = math.huge,
})
local noopEnt = NoopCh:create(3000, {
	hp = 10,
	x = 0,
	raw = 0 / 0,
	pos = Vector3.new(1, 2, 3),
	half = 1.0,
})
runFlushStep() -- flush initial keyframe

start = #sends + 1
noopEnt:set("hp", 10)
noopEnt:set("x", 0)
noopEnt:set("x", 0 / 0) -- Types.f32 sanitizes NaN to 0, so encoded bytes match
noopEnt:set("raw", 0 / 0) -- raw IEEE NaN bytes match previous raw NaN bytes
noopEnt:set("pos", Vector3.new(1, 2, 3))
noopEnt:set("half", 1.0001) -- quantizes to the same f16 bits as 1.0
runFlushStep()
assert(#sendsFor(start, 5) == 0, "identical writes, f16 tie, or NaN tie emitted bytes")

-- real change still emits
start = #sends + 1
noopEnt:set("pos", Vector3.new(1, 2, 4))
runFlushStep()
local posDelta = sendsFor(start, 5)
assert(
	#posDelta == 1 and posDelta[1].mask == bit32.lshift(1, Channel._getRegistry()[5].compiled.fieldsByName.pos.index),
	"Vector3 change did not emit"
)

-- cross-channel reliable batch: unreliable destroy + reliable delta share 1 send
local crossUnrel = UnrelCh:create(400, { val = 10 })
local crossRel = Health:create(401, { hp = 50 })
runFlushStep()

start = #sends + 1
crossUnrel:destroy()
crossRel:set("hp", 75)
runFlushStep()
local crossRelSends = 0
local crossPayload: buffer? = nil
for i = start, #sends do
	if sends[i].reliable then
		crossRelSends += 1
		crossPayload = sends[i].payload
	end
end
assert(crossRelSends == 1 and crossPayload ~= nil, `expected 1 cross-channel reliable send, got {crossRelSends}`)
local crossRecords = parseBatch(crossPayload :: buffer)
assert(#crossRecords == 2, `expected 2 records in cross-channel reliable batch, got {#crossRecords}`)
local sawDestroy400 = false
local sawDelta401 = false
for _, rec in crossRecords do
	if rec.channelId == 3 and rec.entityId == 400 and rec.mask == 0 then
		sawDestroy400 = true
	elseif rec.channelId == 1 and rec.entityId == 401 and rec.mask == 1 and buffer.readu8(rec.data, 0) == 75 then
		sawDelta401 = true
	end
end
assert(sawDestroy400 and sawDelta401, "cross-channel reliable batch missing destroy or delta record")

-- oversized single unreliable record (> 900 B) splits cleanly with no drop or loop
local bigType: Types.Type<number> = {
	read = buffer.readu8,
	write = buffer.writeu8,
	size = 950,
	getSize = function()
		return 950
	end,
	isFixed = true,
}
local BigUnrelCh: any = Channel.defineChannel({
	name = "ServerBigUnrel",
	schema = { payload = bigType },
	unreliable = true,
	resyncInterval = math.huge,
})
BigUnrelCh:create(5001, { payload = 11 })
BigUnrelCh:create(5002, { payload = 22 })
start = #sends + 1
runFlushStep()
local bigSends = {}
for i = start, #sends do
	if not sends[i].reliable then
		for _, rec in parseBatch(sends[i].payload) do
			if rec.channelId == 6 then
				table.insert(bigSends, { len = buffer.len(sends[i].payload), rec = rec })
			end
		end
	end
end
assert(#bigSends == 2, `expected 2 oversized unreliable sends, got {#bigSends}`)
assert(bigSends[1].len == 961 and bigSends[2].len == 961, "oversized unreliable records did not split to 961 B each")
local seenBigValues = {
	[bigSends[1].rec.entityId] = buffer.readu8(bigSends[1].rec.data, 0),
	[bigSends[2].rec.entityId] = buffer.readu8(bigSends[2].rec.data, 0),
}
assert(seenBigValues[5001] == 11 and seenBigValues[5002] == 22, "oversized unreliable record payloads mismatch")

-- #57: seq keeps advancing across destroy -> recreate and wraps u16 cleanly (65535 -> 0 -> 1)
local seqCh = Channel._getRegistry()[1]
local reborn = Health:create(7, { hp = 64 })
start = #sends + 1
runFlushStep()
local rebornRec = sendsFor(start, 1)
assert(#rebornRec == 1 and rebornRec[1].seq == 4, `recreated entity 7 expected seq 4, got {rebornRec[1].seq}`)

seqCh.entitySeq[7] = 65534
reborn:set("hp", 65)
start = #sends + 1
runFlushStep()
assert(sendsFor(start, 1)[1].seq == 65535, "expected seq 65535 before wrap")

reborn:set("hp", 66)
start = #sends + 1
runFlushStep()
assert(sendsFor(start, 1)[1].seq == 0, "expected seq wrap to 0")

reborn:set("hp", 67)
start = #sends + 1
runFlushStep()
assert(sendsFor(start, 1)[1].seq == 1, "expected seq 1 after wrap")

-- #57: late-joiner hydration skips unsynced/dead entities and ignores duplicate ready until removePlayer
local latePlayer = { name = "late" }
local lateAdapter = network:addClient(latePlayer):channelTransport()
local unsyncedLate = Health:create(9001, { hp = 1 }) -- not flushed yet
assert(unsyncedLate ~= nil, "failed to create unsynced entity")
local deadLate = Health:create(9002, { hp = 2 })
runFlushStep() -- flush 9001 & 9002
deadLate:destroy()
runFlushStep() -- tombstone 9002
local neverFlushed = Health:create(9003, { hp = 3 }) -- still unsynced
assert(neverFlushed ~= nil, "failed to create never-flushed entity")

local beforeTarget = #targetedSends
Channel.syncPlayer(nil)
assert(#targetedSends == beforeTarget, "syncPlayer(nil) emitted a snapshot")
lateAdapter.sendChannelReady()
lateAdapter.sendChannelReady() -- duplicate ready must be ignored
local snapSendCount = #targetedSends - beforeTarget
assert(snapSendCount >= 1, "client-ready did not send a snapshot")
local snapByKey: { [string]: any } = {}
for i = beforeTarget + 1, #targetedSends do
	local snapSend = targetedSends[i]
	assert(snapSend.reliable == true and snapSend.player == latePlayer, "snapshot targeted wrong lane or player")
	for _, rec in parseBatch(snapSend.payload) do
		snapByKey[`{rec.channelId}:{rec.entityId}`] = rec
		assert(rec.mask == 0xFFFFFFFF, "snapshot record must be a full keyframe")
	end
end
assert(snapByKey["1:7"] ~= nil and snapByKey["1:7"].seq == 1, "snapshot missed wrapped seq for entity 7")
assert(snapByKey["1:9001"] ~= nil, "snapshot missed synced entity 9001")
assert(snapByKey["1:9002"] == nil, "snapshot included destroyed entity 9002")
assert(snapByKey["1:9003"] == nil, "snapshot included unsynced entity 9003")

Channel.removePlayer(latePlayer)
lateAdapter.sendChannelReady()
assert(#targetedSends == beforeTarget + snapSendCount * 2, "removePlayer did not allow future hydration on rejoin")

-- Blocker #1 regression: same-frame pendingDestroys wrap must never wipe entitySeq[5000]
do
	local TCh: any = Channel.defineChannel({
		name = "ServerTombSameFrame",
		schema = { hp = Types.u8 },
		unreliable = false,
		resyncInterval = math.huge,
	})
	local tChId = 7
	local e5000 = TCh:create(5000, { hp = 1 })
	runFlushStep() -- seq 1
	e5000:destroy()
	runFlushStep() -- seq 2, ring slot 1 = 5000
	e5000 = TCh:create(5000, { hp = 2 })
	runFlushStep() -- seq 3
	for id = 10000, 11022 do
		local tmp = TCh:create(id, { hp = 1 })
		runFlushStep()
		tmp:destroy()
		runFlushStep()
	end
	local e1 = TCh:create(1, { hp = 1 })
	runFlushStep()
	e5000:destroy()
	e1:destroy()
	start = #sends + 1
	runFlushStep()
	local seen5000 = nil
	for _, rec in sendsFor(start, tChId) do
		if rec.entityId == 5000 and rec.mask == 0 then
			seen5000 = rec
		end
	end
	assert(seen5000 ~= nil and seen5000.seq == 4, "same-frame tombstone eviction wiped entitySeq[5000]")
end

-- Blocker #2 regression: duplicate entityId in server tomb ring must not reset entitySeq on wrap
do
	local TCh2: any = Channel.defineChannel({
		name = "ServerTombDupSlot",
		schema = { hp = Types.u8 },
		unreliable = true,
		resyncInterval = math.huge,
	})
	local tCh2Id = 8
	local e1 = TCh2:create(1, { hp = 1 })
	runFlushStep() -- seq 1
	e1:destroy()
	runFlushStep() -- seq 2, slot 1
	e1 = TCh2:create(1, { hp = 2 })
	runFlushStep() -- seq 3
	for v = 4, 10 do
		e1:set("hp", v)
		runFlushStep() -- advances to seq 10
	end
	for id = 2, 1023 do
		local tmp = TCh2:create(id, { hp = 1 })
		runFlushStep()
		tmp:destroy()
		runFlushStep()
	end
	e1:destroy()
	runFlushStep() -- seq 11, moves slot to 1024
	local e1024 = TCh2:create(1024, { hp = 1 })
	runFlushStep()
	e1024:destroy()
	runFlushStep() -- wraps slot 1, must NOT evict entity 1 (its slot is 1024)
	TCh2:create(1, { hp = 99 })
	start = #sends + 1
	runFlushStep()
	local recs = sendsFor(start, tCh2Id)
	assert(#recs == 1 and recs[1].entityId == 1 and recs[1].seq == 12, "server ring wrap reset entitySeq[1]")
end

-- idle _flush() emits 0 buffers once Speed stops forcing resync every frame
Channel._getRegistry()[2].resyncInterval = math.huge
runFlushStep()
assert(#Channel._flush() == 0, "idle _flush() emitted buffers when all channels are clean")

print("channel server mount tests passed")
