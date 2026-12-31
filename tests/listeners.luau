local origRequire = require
local env = getfenv(0) :: any

local roblox = origRequire("@lune/roblox")
env.Vector2 = roblox.Vector2
env.Vector3 = roblox.Vector3
env.Color3 = roblox.Color3
env.CFrame = roblox.CFrame

local currentPlayers: { any } = {}

env.game = {
	GetService = function(_, name: string)
		if name == "RunService" then
			return {
				IsServer = function()
					return true
				end,
				IsClient = function()
					return false
				end,
				PostSimulation = {
					Connect = function()
						return { Disconnect = function() end }
					end,
				},
			}
		elseif name == "Players" then
			return {
				GetPlayers = function()
					return currentPlayers
				end,
				PlayerRemoving = {
					Connect = function()
						return { Disconnect = function() end }
					end,
				},
			}
		elseif name == "ReplicatedStorage" then
			return {
				FindFirstChild = function()
					return nil
				end,
			}
		end
		error(`mock game:GetService unknown service: {name}`)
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
local scriptTree = {
	Parent = serializationDir,
}
serializationDir.Parent = rootDir
coreDir.Parent = rootDir
networkingDir.Parent = rootDir

env.require = function(target: any)
	if typeof(target) == "table" and target.__module then
		return target.__module
	end
	return origRequire(target)
end
env.script = scriptTree

scriptTree.Parent = rootDir
local Types = origRequire("../src/Types")
typesMod.__module = Types

scriptTree.Parent = serializationDir
local SchemaCompiler = origRequire("../src/Serialization/SchemaCompiler")
serializationDir.SchemaCompiler = { __module = SchemaCompiler }
local Serializer = origRequire("../src/Serialization/Serializer")
serializationDir.Serializer = { __module = Serializer }

scriptTree.Parent = coreDir
local Transport = origRequire("../src/Core/Transport")
coreDir.Transport = { __module = Transport }

local Bridge = origRequire("../src/Core/Bridge")
coreDir.Bridge = { __module = Bridge }

local Batcher = origRequire("../src/Core/Batcher")
coreDir.Batcher = { __module = Batcher }

local CoreConnection = origRequire("../src/Core/Connection")
coreDir.Connection = { __module = CoreConnection }

scriptTree.Parent = networkingDir
local Group = origRequire("../src/Networking/Group")
networkingDir.Group = { __module = Group }

local Audience = origRequire("../src/Networking/Audience")
networkingDir.Audience = { __module = Audience }

local Packet = origRequire("../src/Networking/Packet")

local PingPacket = Packet.definePacket({
	name = "PingPacket",
	schema = {
		count = Types.u32,
	},
	reliable = true,
})

local packetId = 1
local testBuffer = buffer.create(4)
buffer.writeu32(testBuffer, 0, 42)

local receivedCount = 0
local conn = PingPacket:listen(function(data)
	receivedCount += data.count
end)

Packet._dispatchSingle(packetId, testBuffer, 0, nil, false)
assert(receivedCount == 42, "listener was not called on first dispatch")

conn:Disconnect()
Packet._dispatchSingle(packetId, testBuffer, 0, nil, false)
assert(receivedCount == 42, "listener was called after disconnect")

conn:Disconnect()
conn:disconnect()
Packet._dispatchSingle(packetId, testBuffer, 0, nil, false)
assert(receivedCount == 42, "idempotent disconnect failed")

local yanto: Player = { name = "yanto" } :: any
local serverReceivedPlayer = nil
local serverReceivedCount = 0

local serverConn = PingPacket:listenServer(function(player, data)
	serverReceivedPlayer = player
	serverReceivedCount = data.count
end)

Packet._dispatchSingle(packetId, testBuffer, 0, yanto, false)
assert(serverReceivedPlayer == yanto and serverReceivedCount == 42, "listenServer did not receive player or payload")

serverConn:disconnect()
serverReceivedPlayer = nil
serverReceivedCount = 0
Packet._dispatchSingle(packetId, testBuffer, 0, yanto, false)
assert(serverReceivedPlayer == nil and serverReceivedCount == 0, "server listener called after disconnect")

local executionOrder = {}
local connA: any
local connB: any

connA = PingPacket:listen(function(_)
	table.insert(executionOrder, "A")
	connA:Disconnect()
end)

connB = PingPacket:listen(function(_)
	table.insert(executionOrder, "B")
end)

Packet._dispatchSingle(packetId, testBuffer, 0, nil, false)
assert(
	#executionOrder == 2 and executionOrder[1] == "A" and executionOrder[2] == "B",
	"listener B was skipped during self-disconnect of listener A"
)

executionOrder = {}
Packet._dispatchSingle(packetId, testBuffer, 0, nil, false)
assert(#executionOrder == 1 and executionOrder[1] == "B", "listener A ran after self-disconnect")

connB:Disconnect()
executionOrder = {}
Packet._dispatchSingle(packetId, testBuffer, 0, nil, false)
assert(#executionOrder == 0, "listener B ran after disconnect")

local fs = origRequire("@lune/fs")
local luau = origRequire("@lune/luau")

local clientEnv = table.clone(env)
clientEnv.game = {
	GetService = function(_, name: string)
		if name == "RunService" then
			return {
				IsServer = function()
					return false
				end,
				IsClient = function()
					return true
				end,
			}
		end
		return env.game.GetService(nil, name)
	end,
}

local ClientChannel = luau.load(luau.compile(fs.readFile("src/Networking/Channel.luau")), { environment = clientEnv })()

local PlayerState = ClientChannel.defineChannel({
	name = "PlayerState",
	schema = {
		hp = Types.u8,
	},
	unreliable = false,
})

local mukhlisSubReceived = 0
local mukhlisConn = PlayerState:subscribe(function(_entityId, state)
	mukhlisSubReceived += state.hp
end)

local deltaSeq = 0
local function nextChannelFrame(): buffer
	deltaSeq += 1
	local b = buffer.create(12)
	buffer.writeu8(b, 0, 1)
	buffer.writeu32(b, 1, 101)
	buffer.writeu16(b, 5, deltaSeq)
	buffer.writeu32(b, 7, 0xFFFFFFFF)
	buffer.writeu8(b, 11, 100)
	return b
end

ClientChannel._applyUpdate(nextChannelFrame())
assert(mukhlisSubReceived == 100, "channel subscriber was not invoked")

mukhlisConn:Disconnect()
ClientChannel._applyUpdate(nextChannelFrame())
assert(mukhlisSubReceived == 100, "channel subscriber invoked after disconnect")

mukhlisConn:Disconnect()

local subOrder = {}
local subConnA: any
local subConnB: any

subConnA = PlayerState:subscribe(function()
	table.insert(subOrder, "A")
	subConnA:Disconnect()
end)

subConnB = PlayerState:subscribe(function()
	table.insert(subOrder, "B")
end)

ClientChannel._applyUpdate(nextChannelFrame())
assert(
	#subOrder == 2 and subOrder[1] == "A" and subOrder[2] == "B",
	"subscriber B was skipped during self-disconnect of subscriber A"
)

subOrder = {}
ClientChannel._applyUpdate(nextChannelFrame())
assert(#subOrder == 1 and subOrder[1] == "B", "subscriber A ran after self-disconnect")

subConnB:Disconnect()
subOrder = {}
ClientChannel._applyUpdate(nextChannelFrame())
assert(#subOrder == 0, "subscriber B ran after disconnect")

do
	local yantoPlayer: Player = { name = "yanto" } :: any
	local mukhlisPlayer: Player = { name = "mukhlis" } :: any
	local bambangPlayer: Player = { name = "bambang" } :: any

	type AllocRecord = {
		player: Player,
		id: number,
		size: number,
		reliable: boolean,
		buf: buffer,
		offset: number,
	}
	local allocations: { AllocRecord } = {}
	local origAllocate = Batcher.allocateForPlayer
	Batcher.allocateForPlayer = function(player: Player, id: number, size: number, reliable: boolean)
		local b, offset = origAllocate(player, id, size, reliable)
		table.insert(allocations, {
			player = player,
			id = id,
			size = size,
			reliable = reliable,
			buf = b,
			offset = offset,
		})
		return b, offset
	end

	local BroadcastReliable = Packet.definePacket({
		name = "BroadcastReliable",
		schema = {
			count = Types.u32,
		},
		reliable = true,
	})

	local BroadcastUnreliable = Packet.definePacket({
		name = "BroadcastUnreliable",
		schema = {
			count = Types.u32,
		},
		reliable = false,
	})

	currentPlayers = { yantoPlayer, mukhlisPlayer, bambangPlayer }
	allocations = {}
	BroadcastReliable:fireAllExcept(yantoPlayer, { count = 123 })

	assert(#allocations == 2, "expected exactly 2 allocations")
	assert(allocations[1].player == mukhlisPlayer, "first allocation was not mukhlis")
	assert(allocations[2].player == bambangPlayer, "second allocation was not bambang")
	assert(allocations[1].reliable == true and allocations[2].reliable == true, "reliable flag mismatch")
	assert(buffer.readu32(allocations[1].buf, allocations[1].offset) == 123, "mukhlis payload mismatch")
	assert(buffer.readu32(allocations[2].buf, allocations[2].offset) == 123, "bambang payload mismatch")

	allocations = {}
	BroadcastUnreliable:fireAllExcept(yantoPlayer, { count = 456 })
	assert(#allocations == 2, "expected exactly 2 allocations for unreliable")
	assert(allocations[1].player == mukhlisPlayer, "first unreliable allocation was not mukhlis")
	assert(allocations[2].player == bambangPlayer, "second unreliable allocation was not bambang")
	assert(allocations[1].reliable == false and allocations[2].reliable == false, "unreliable flag mismatch")
	assert(buffer.readu32(allocations[1].buf, allocations[1].offset) == 456, "mukhlis unreliable payload mismatch")
	assert(buffer.readu32(allocations[2].buf, allocations[2].offset) == 456, "bambang unreliable payload mismatch")

	currentPlayers = { mukhlisPlayer, yantoPlayer, bambangPlayer }
	allocations = {}
	BroadcastReliable:fireAllExcept(yantoPlayer, { count = 789 })
	assert(#allocations == 2, "middle exclusion allocation count mismatch")
	assert(
		allocations[1].player == mukhlisPlayer and allocations[2].player == bambangPlayer,
		"middle exclusion recipients mismatch"
	)

	currentPlayers = { mukhlisPlayer, bambangPlayer, yantoPlayer }
	allocations = {}
	BroadcastReliable:fireAllExcept(yantoPlayer, { count = 101 })
	assert(#allocations == 2, "end exclusion allocation count mismatch")
	assert(
		allocations[1].player == mukhlisPlayer and allocations[2].player == bambangPlayer,
		"end exclusion recipients mismatch"
	)

	currentPlayers = { yantoPlayer }
	allocations = {}
	BroadcastReliable:fireAllExcept(yantoPlayer, { count = 999 })
	assert(#allocations == 0, "allocation occurred when only exceptPlayer was present")

	currentPlayers = {}
	allocations = {}
	BroadcastReliable:fireAllExcept(yantoPlayer, { count = 999 })
	assert(#allocations == 0, "allocation occurred when player list was empty")

	local ok, err = pcall(function()
		local clientPacket =
			luau.load(luau.compile(fs.readFile("src/Networking/Packet.luau")), { environment = clientEnv })()
		local p = clientPacket.definePacket({
			name = "ClientTestPacket",
			schema = { count = Types.u32 },
		})
		p:fireAllExcept(yantoPlayer, { count = 1 })
	end)
	assert(not ok and string.find(tostring(err), "can only be called from the server"), "client call did not assert")

	Batcher.allocateForPlayer = origAllocate
	currentPlayers = {}
end

do
	-- fireClient guard: non-Player inputs assert, and players outside Players
	-- drop before allocation so no per-player stream is recreated
	local roblox = origRequire("@lune/roblox")

	local guardAllocations = 0
	local origAllocate = Batcher.allocateForPlayer
	Batcher.allocateForPlayer = function(player: Player, id: number, size: number, reliable: boolean)
		guardAllocations += 1
		return origAllocate(player, id, size, reliable)
	end

	local okNil, errNil = pcall(function()
		PingPacket:fireClient(nil, { count = 7 })
	end)
	assert(not okNil and string.find(tostring(errNil), "expected a Player"), "nil player did not assert")

	local nonPlayer: Player = roblox.Instance.new("Part") :: any
	local okPart, errPart = pcall(function()
		PingPacket:fireClient(nonPlayer, { count = 7 })
	end)
	assert(not okPart and string.find(tostring(errPart), "expected a Player"), "non-Player instance did not assert")

	local connected: Player = { name = "tukang" } :: any
	guardAllocations = 0
	PingPacket:fireClient(connected, { count = 7 })
	assert(guardAllocations == 1, "connected player did not allocate")

	local leaver: Player = roblox.Instance.new("Player") :: any
	guardAllocations = 0
	PingPacket:fireClient(leaver, { count = 7 })
	assert(guardAllocations == 0, "fireClient allocated a stream for a player outside Players")

	Batcher.allocateForPlayer = origAllocate
end

do
	-- grouped run dispatch (_dispatchRun), mid-run disconnect/error, decodeSafe pcall isolation, debugGc toggle
	local origWarn = env.warn
	local capturedWarns: { string } = {}
	env.warn = function(msg: any)
		table.insert(capturedWarns, tostring(msg))
	end

	local function buildGroupedFixedBatch(pktId: number, values: { number }, trailerPktId: number?, trailerVal: number?)
		local itemCount = if trailerPktId then 2 else 1
		local len = 2 + 3 + #values + (if trailerPktId then 5 else 0)
		local b = buffer.create(len)
		buffer.writeu16(b, 0, itemCount)
		buffer.writeu8(b, 2, 0)
		buffer.writeu8(b, 3, pktId)
		buffer.writeu8(b, 4, #values)
		for i = 1, #values do
			buffer.writeu8(b, 4 + i, values[i])
		end
		if trailerPktId and trailerVal ~= nil then
			local pos = 5 + #values
			buffer.writeu8(b, pos, trailerPktId)
			buffer.writeu32(b, pos + 1, trailerVal)
		end
		return b
	end

	local function buildGroupedVarBatch(pktId: number, items: { string })
		local total = 2 + 3
		for i = 1, #items do
			total += 1 + #items[i]
		end
		local b = buffer.create(total)
		buffer.writeu16(b, 0, 1)
		buffer.writeu8(b, 2, 0)
		buffer.writeu8(b, 3, pktId)
		buffer.writeu8(b, 4, #items)
		local pos = 5
		for i = 1, #items do
			local s = items[i]
			buffer.writeu8(b, pos, #s)
			buffer.writestring(b, pos + 1, s, #s)
			pos += 1 + #s
		end
		return b
	end

	local FixedRun = Packet.definePacket({ name = "FixedRun", schema = { v = Types.u8 }, reliable = true })
	local VarRun = Packet.definePacket({ name = "VarRun", schema = { s = Types.string8 }, reliable = true })
	local ThrowingType: Types.Type<number> = {
		read = function(b: buffer, cursor: number)
			local v = buffer.readu8(b, cursor)
			if v == 99 then
				error("bad-read")
			end
			return v
		end,
		write = buffer.writeu8,
		size = 1,
		getSize = function()
			return 1
		end,
		isFixed = true,
	}
	local ThrowingRun = Packet.definePacket({
		name = "ThrowingRun",
		schema = { v = ThrowingType },
		reliable = true,
	})

	local fixedRunId = 4
	local varRunId = 5
	local throwingRunId = 6
	local senderObj: Player = { name = "budi" } :: any

	local gotFixed: { number } = {}
	local cFixed = FixedRun:listen(function(d, sender)
		assert(sender == senderObj, "fixed run sender mismatch")
		table.insert(gotFixed, d.v)
	end)
	Batcher.resetDebugStats()
	Batcher.setDebugGcEnabled(false)
	Packet._dispatch(buildGroupedFixedBatch(fixedRunId, { 10, 20, 30, 40 }), senderObj)
	assert(#gotFixed == 4 and gotFixed[1] == 10 and gotFixed[4] == 40, "fixed _dispatchRun did not deliver all items")
	local sOff = Batcher.getDebugStats()
	assert(sOff.groupedDecodeBytes == 4, "fixed _dispatchRun groupedDecodeBytes mismatch")
	assert(
		sOff.sendGcSamples == 0
			and sOff.packetDecodeGcSamples == 0
			and sOff.listenerCallGcSamples == 0
			and sOff.receiveDecodeGcSamples == 0,
		"debugGc samples must stay 0 when disabled"
	)
	cFixed:Disconnect()

	-- sole listener disconnects mid-run; remaining items still advance cursor to reach trailing PingPacket
	local gotBeforeDisc = 0
	local gotTrailer = 0
	local cSole: any
	cSole = FixedRun:listen(function()
		gotBeforeDisc += 1
		cSole:Disconnect()
	end)
	local cTrailer = PingPacket:listen(function(d)
		gotTrailer += d.count
	end)
	Batcher.resetDebugStats()
	Packet._dispatch(buildGroupedFixedBatch(fixedRunId, { 1, 2, 3, 4 }, packetId, 777), senderObj)
	assert(gotBeforeDisc == 1, "sole listener ran after disconnecting mid-run")
	assert(gotTrailer == 777, "trailing packet after mid-run disconnect was lost")
	assert(Batcher.getDebugStats().groupedDecodeBytes == 4, "mid-run disconnect groupedDecodeBytes mismatch")
	cTrailer:Disconnect()

	-- error inside one run item warns with prefix and delivers remaining items
	table.clear(capturedWarns)
	local gotAfterErr: { number } = {}
	local cErr = FixedRun:listen(function(d)
		if d.v == 2 then
			error("run-boom")
		end
		table.insert(gotAfterErr, d.v)
	end)
	Packet._dispatch(buildGroupedFixedBatch(fixedRunId, { 1, 2, 3, 4 }), senderObj)
	assert(
		#gotAfterErr == 3 and gotAfterErr[1] == 1 and gotAfterErr[2] == 3 and gotAfterErr[3] == 4,
		"run listener error skipped remaining items"
	)
	assert(
		#capturedWarns == 1
			and capturedWarns[1]:find("[Satset] Packet 'FixedRun' listener error: ", 1, true) == 1
			and capturedWarns[1]:find("run-boom", 1, true) ~= nil,
		"run listener error warn mismatch"
	)
	cErr:Disconnect()

	-- variable run parity and debugGc enabled sampling
	local gotVar: { string } = {}
	local cVar = VarRun:listen(function(d, sender)
		assert(sender == senderObj, "var run sender mismatch")
		table.insert(gotVar, d.s)
	end)
	Batcher.resetDebugStats()
	Packet._dispatch(buildGroupedVarBatch(varRunId, { "aa", "bbb", "cccc", "d" }), senderObj)
	assert(
		#gotVar == 4 and gotVar[1] == "aa" and gotVar[2] == "bbb" and gotVar[3] == "cccc" and gotVar[4] == "d",
		"variable _dispatchRun mismatch"
	)
	assert(Batcher.getDebugStats().groupedDecodeBytes == 14, "variable _dispatchRun groupedDecodeBytes mismatch")

	-- custom throwing read (decodeSafe == false) stays isolated by pcall
	local gotThrow: { number } = {}
	local cThrow = ThrowingRun:listen(function(d)
		table.insert(gotThrow, d.v)
	end)
	Packet._dispatch(buildGroupedFixedBatch(throwingRunId, { 5, 99, 7, 8 }), senderObj)
	assert(
		#gotThrow == 3 and gotThrow[1] == 5 and gotThrow[2] == 7 and gotThrow[3] == 8,
		"throwing decodeSafe=false reader was not isolated"
	)
	cThrow:Disconnect()

	-- debugGc enabled records samples across send, receiveDecode, packetDecode, and listenerCall
	local pMock: Player = { name = "gcplayer" } :: any
	Batcher.resetDebugStats()
	Batcher.setDebugGcEnabled(true)
	VarRun:fireClient(pMock, { s = "hi" })
	Packet._dispatch(buildGroupedVarBatch(varRunId, { "x", "yy", "zzz", "w" }), senderObj)
	Batcher.setDebugGcEnabled(false)
	local sOn = Batcher.getDebugStats()
	assert(
		sOn.sendGcSamples > 0
			and sOn.receiveDecodeGcSamples > 0
			and sOn.packetDecodeGcSamples > 0
			and sOn.listenerCallGcSamples > 0,
		"debugGc enabled did not record all expected GC buckets"
	)
	cVar:Disconnect()

	-- unknown packetId inside fixed and variable runs does not crash
	local nextUnknownFixed, bytesUnknownFixed = Packet._dispatchRun(200, buffer.create(4), 0, 4, 1, senderObj)
	assert(nextUnknownFixed == 4 and bytesUnknownFixed == 4, "unknown fixed run advance mismatch")
	local nextUnknownVar, bytesUnknownVar = Packet._dispatchRun(201, buffer.create(8), 0, 4, nil, senderObj)
	assert(nextUnknownVar == nil and bytesUnknownVar == 0, "unknown variable run must abort with 0 bytes")

	-- hoisted dispatchDepth across mid-run Disconnect + listen, reentrancy, truncated fixed run, and NaN consumedBytes
	local swapLog: { string } = {}
	local cSwapOld: any
	local cSwapNew: any
	cSwapOld = FixedRun:listen(function(d)
		table.insert(swapLog, "old:" .. d.v)
		cSwapOld:Disconnect()
		cSwapNew = FixedRun:listen(function(d2)
			table.insert(swapLog, "new:" .. d2.v)
		end)
	end)
	Packet._dispatch(buildGroupedFixedBatch(fixedRunId, { 1, 2, 3, 4 }), senderObj)
	assert(
		#swapLog == 4
			and swapLog[1] == "old:1"
			and swapLog[2] == "new:2"
			and swapLog[3] == "new:3"
			and swapLog[4] == "new:4",
		"mid-run Disconnect + listen swap mismatch"
	)
	cSwapNew:Disconnect()

	local reentCount = 0
	local reentDone = false
	local cReent: any
	local cReentDisc: any
	cReent = FixedRun:listen(function()
		reentCount += 1
		if not reentDone then
			reentDone = true
			cReentDisc:Disconnect()
			Packet._dispatch(buildGroupedFixedBatch(fixedRunId, { 9, 8, 7, 6 }), senderObj)
		end
	end)
	cReentDisc = FixedRun:listen(function()
		reentCount += 100
	end)
	Packet._dispatch(buildGroupedFixedBatch(fixedRunId, { 1, 2, 3, 4 }), senderObj)
	assert(reentCount == 8, `reentrant _dispatchRun count mismatch: got {reentCount}`)
	cReent:Disconnect()

	local depthReads = 0
	local CountType: Types.Type<number> = {
		read = function(b: buffer, cursor: number)
			depthReads += 1
			return buffer.readu8(b, cursor)
		end,
		write = buffer.writeu8,
		size = 1,
		getSize = function()
			return 1
		end,
		isFixed = true,
	}
	local CountRun = Packet.definePacket({ name = "CountRun", schema = { v = CountType }, reliable = true })
	local countRunId = 7
	local truncFixed = buffer.create(7)
	buffer.writeu16(truncFixed, 0, 1)
	buffer.writeu8(truncFixed, 2, 0)
	buffer.writeu8(truncFixed, 3, countRunId)
	buffer.writeu8(truncFixed, 4, 4)
	buffer.writeu8(truncFixed, 5, 11)
	buffer.writeu8(truncFixed, 6, 22)
	local truncGot: { number } = {}
	local cTrunc = CountRun:listen(function(d)
		table.insert(truncGot, d.v)
	end)
	Batcher.resetDebugStats()
	Packet._dispatch(truncFixed, senderObj)
	assert(#truncGot == 2 and truncGot[1] == 11 and truncGot[2] == 22, "truncated fixed run delivery mismatch")
	assert(Batcher.getDebugStats().groupedDecodeBytes == 2, "truncated fixed run groupedDecodeBytes mismatch")
	cTrunc:Disconnect()
	local cAfter1 = CountRun:listen(function() end)
	local cAfter2 = CountRun:listen(function() end)
	cAfter1:Disconnect()
	cAfter2:Disconnect()
	depthReads = 0
	Packet._dispatch(buildGroupedFixedBatch(countRunId, { 1, 2, 3, 4 }), senderObj)
	assert(depthReads == 0, `truncated fixed run leaked dispatchDepth (decoded {depthReads} times on dead slots)`)

	local NanVarType: Types.Type<number> = {
		read = function()
			return 1
		end,
		write = buffer.writeu8,
		size = 1,
		getSize = function()
			return 0 / 0
		end,
		isFixed = false,
	}
	local NanVarRun = Packet.definePacket({
		name = "NanVarRun",
		schema = { v = NanVarType },
		reliable = true,
	})
	local nanVarId = 8
	local nanSeen = 0
	local cNan = NanVarRun:listen(function()
		nanSeen += 1
	end)
	Batcher.resetDebugStats()
	Packet._dispatch(buildGroupedFixedBatch(nanVarId, { 1, 2, 3, 4 }), senderObj)
	assert(nanSeen == 1, "NaN consumedBytes must stop variable run after first item")
	assert(Batcher.getDebugStats().groupedDecodeBytes == 0, "NaN consumedBytes must not corrupt groupedDecodeBytes")
	cNan:Disconnect()

	env.warn = origWarn
end

print("listener leak, fireAllExcept, and fireClient guard tests passed")
