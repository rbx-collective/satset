--// Batcher reliable delta: encode-side gate decisions and byte-exact decode
--// roundtrips through the Bridge seam. No goldens live here; assertions state
--// the expected wire behavior directly.
--//
--// Scenario 1 runs a same-packet run wide enough to carry a transpose shape
--// with half of the columns frame-constant, so frame 2 must ship as
--// DELTA + TRANSPOSED and decode back identical. Scenario 2 makes every field
--// frame-moving so the zero ratio collapses and the transpose gate must hold
--// off. Scenario 3 mixes two packet ids in one flush: two runs exist, so no
--// uniform-width shape is legal and the delta still roundtrips.

local origRequire = require
local env = getfenv(0) :: any

local currentPlayers: { any } = {}
local flushCallbacks: { () -> () } = {}

env.Vector2 = nil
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
					Connect = function(_, callback)
						table.insert(flushCallbacks, callback)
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

-- [ Require-tree shim, same layout as tests/wire-golden.luau ]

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
	Parent = rootDir,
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
networkingDir.Packet = { __module = Packet }

-- [ Capture: committed reliable batches leave the Bridge already delta
-- encoded and transposed, so record head flags plus a private copy for later
-- decode. ]

type Capture = {
	playerName: string,
	flags: number,
	count: number,
	packetId: number,
	runCount: number,
	bytes: buffer,
}

local captures: { Capture } = {}

local RELIABLE_DELTA_FLAG = 0x8000
local RELIABLE_TRACKED_FLAG = 0x4000
local RELIABLE_TRANSPOSED_FLAG = 0x2000
local RELIABLE_COUNT_MASK = 0x1FFF
local RELIABLE_LONG_RUN_MARKER = 0

local function recordSend(player: Player, payload: buffer)
	local head = buffer.readu16(payload, 0)
	local bytes = buffer.create(buffer.len(payload))
	buffer.copy(bytes, 0, payload, 0, buffer.len(payload))

	local packetId = 0
	local runCount = 0
	if buffer.len(payload) >= 5 and buffer.readu8(payload, 2) == 0 then
		packetId = buffer.readu8(payload, 3)
		runCount = if packetId == RELIABLE_LONG_RUN_MARKER
			then buffer.readu16(payload, 5)
			else buffer.readu8(payload, 4)
	end

	table.insert(captures, {
		playerName = if player ~= nil then player.name else "broadcast",
		flags = bit32.band(head, 0xE000),
		count = bit32.band(head, RELIABLE_COUNT_MASK),
		packetId = packetId,
		runCount = runCount,
		bytes = bytes,
	})
end

Bridge.sendToClient = function(_reliable: boolean, player: Player, payload: buffer)
	recordSend(player, payload)
end

Bridge.sendToAllClients = function(_reliable: boolean, payload: buffer)
	recordSend(nil :: any, payload)
end

Batcher.init()

-- [ Fixtures ]

local EntityFrame = Packet.definePacket({
	name = "EntityFrame",
	schema = {
		id = Types.u8,
		x = Types.u8,
		y = Types.u8,
		z = Types.u8,
		orientation = Types.u8,
		animation = Types.u8,
	},
	reliable = true,
})

local Ping16 = Packet.definePacket({
	name = "Ping16",
	schema = {
		n = Types.u16,
	},
	reliable = true,
})

local EVENTS = 200
local ENTITY_FIELDS = 6

-- kind "transpose" keeps id, y, z and animation identical between frames so
-- four of the six transposed columns collapse to zeros; "moving" makes every
-- field depend on the frame so almost no byte cancels.
local function buildEvents(frame: number, kind: string): { any }
	local out = table.create(EVENTS)
	for index = 1, EVENTS do
		if kind == "transpose" then
			out[index] = {
				id = (index - 1) % 250 + 1,
				x = (frame * 7 + index * 3) % 255 + 1,
				y = 97,
				z = (index * 5) % 250 + 1,
				orientation = (frame * 3 + index) % 255 + 1,
				animation = (index * 11) % 250 + 1,
			}
		else
			assert(kind == "moving", `unknown kind {kind}`)
			out[index] = {
				id = (frame * 7 + index * 13) % 255 + 1,
				x = (frame * 9 + index * 29) % 255 + 1,
				y = (frame * 11 + index * 3) % 255 + 1,
				z = (frame * 5 + index * 17) % 255 + 1,
				orientation = (frame * 3 + index * 23) % 255 + 1,
				animation = (frame * 13 + index * 7) % 255 + 1,
			}
		end
	end
	return out
end

local function flush(): number
	local captured = #captures
	for _, callback in flushCallbacks do
		callback()
	end
	assert(#captures > captured, "flush produced no reliable commit")
	return captured + 1
end

-- SchemaCompiler emits fields alphabetically: animation, id, orientation,
-- x, y, z. Map dispatched payload bytes back onto named fields in that order.
local function fieldValues(from: buffer, offset: number): { any }
	return {
		id = buffer.readu8(from, offset + 1),
		x = buffer.readu8(from, offset + 3),
		y = buffer.readu8(from, offset + 4),
		z = buffer.readu8(from, offset + 5),
		orientation = buffer.readu8(from, offset + 2),
		animation = buffer.readu8(from, offset),
	}
end

local function assertSameEvents(name: string, bytes: buffer, expected: { any }, expectedPacketId: number)
	local received: { any } = {}
	Batcher.processBatch(bytes, nil, function(packetId: number, b: buffer, offset: number): number?
		assert(packetId == expectedPacketId, `unexpected packet id {packetId} in {name}`)
		table.insert(received, fieldValues(b, offset))
		return nil
	end)

	assert(#received == #expected, `{name}: decoded {#received} events, expected {#expected}`)
	for index = 1, #expected do
		local a, b = received[index], expected[index]
		assert(a.id == b.id and a.x == b.x and a.y == b.y and a.z == b.z, `{name}: event {index} fields drifted`)
		assert(a.orientation == b.orientation and a.animation == b.animation, `{name}: event {index} fields drifted`)
	end
end

Batcher.resetDebugStats()

local function statsSnapshot()
	local s = Batcher.getDebugStats()
	return {
		encoded = s.deltaEncoded,
		raw = s.deltaRawChosen,
		xor = s.deltaXorChosen,
		skipped = s.deltaSkipped,
		transposed = s.deltaTransposed,
		transposedBytes = s.deltaTransposedBytes,
		zeroBytes = s.deltaZeroBytes,
	}
end

-- [ Scenario 1: transpose fires and the wire stays reversible ]

do
	local p1 = { name = "dwaraka" }
	table.insert(currentPlayers, p1)

	local before = statsSnapshot()

	local frame1 = buildEvents(1, "transpose")
	EntityFrame:fireClient(p1, frame1[1])
	for index = 2, EVENTS do
		EntityFrame:fireClient(p1, frame1[index])
	end

	-- Frame 1 has no delta history: the batch ships raw under TRACKED, with a
	-- single grouped run of the fixed-size packet.
	local first = flush()
	local cap1 = captures[first]
	assert(cap1.playerName == "dwaraka", "capture lost the player")
	assert(cap1.flags == RELIABLE_TRACKED_FLAG, `frame 1 flags {string.format("%04x", cap1.flags)}`)
	assert(cap1.count == 1, `frame 1 item count {cap1.count}`)
	assert(cap1.runCount == EVENTS, `frame 1 run count {cap1.runCount}`)

	local frame2 = buildEvents(2, "transpose")
	EntityFrame:fireClient(p1, frame2[1])
	for index = 2, EVENTS do
		EntityFrame:fireClient(p1, frame2[index])
	end

	-- Frame 2 gains a delta entry; the four frame-constant columns put zero
	-- bytes well above the 25% transpose floor, so TRANSPOSED must ride along.
	local second = flush()
	local cap2 = captures[second]
	local expectedFlags = bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG, RELIABLE_TRANSPOSED_FLAG)
	assert(cap2.flags == expectedFlags, `frame 2 flags {string.format("%04x", cap2.flags)}`)
	assert(cap2.count == 1, `frame 2 item count {cap2.count}`)

	-- SchemaCompiler emits fields alphabetically: animation, id, orientation,
	-- x, y, z. Verify that row layout against the raw frame 1 capture.
	local columns = { "animation", "id", "orientation", "x", "y", "z" }
	for index = 1, EVENTS do
		local offset = 5 + (index - 1) * ENTITY_FIELDS
		local event = frame1[index]
		for field = 1, ENTITY_FIELDS do
			local byte = buffer.readu8(cap1.bytes, offset + field - 1)
			assert(byte == event[columns[field]], `frame 1 layout: byte {offset + field - 1} is not {columns[field]}`)
		end
	end

	-- The delta batch ships the transposed xor, so constant columns are zero
	-- and the moving columns hold the per-byte xor between frames 1 and 2.
	for index = 1, EVENTS do
		assert(
			buffer.readu8(cap2.bytes, 5 + (index - 1)) == 0,
			`transposed animation column should xor to zero at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + EVENTS + (index - 1)) == 0,
			`transposed id column should xor to zero at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + 2 * EVENTS + (index - 1))
				== bit32.bxor(frame2[index].orientation, frame1[index].orientation),
			`transposed orientation column mismatch at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + 3 * EVENTS + (index - 1)) == bit32.bxor(frame2[index].x, frame1[index].x),
			`transposed x column mismatch at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + 4 * EVENTS + (index - 1)) == 0,
			`transposed y column should xor to zero at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + 5 * EVENTS + (index - 1)) == 0,
			`transposed z column should xor to zero at {index}`
		)
	end

	local after = statsSnapshot()
	assert(after.encoded - before.encoded == 1, "frame 2 did not delta encode")
	assert(after.raw - before.raw == 0, "frame 2 wrongly chose raw")
	assert(after.xor - before.xor == 1, "frame 2 did not choose xor")
	assert(after.transposed - before.transposed == 1, "frame 2 did not transpose")
	assert(
		after.transposedBytes - before.transposedBytes == EVENTS * ENTITY_FIELDS,
		"transposed byte count should cover the whole matrix"
	)

	-- Decode both batches back to identical event values.
	assert(Batcher.decodeClientReliablePayload(p1, cap1.bytes) == true, "frame 1 decode rejected")
	assertSameEvents("frame 1 roundtrip", cap1.bytes, frame1, cap1.packetId)
	assert(Batcher.decodeClientReliablePayload(p1, cap2.bytes) == true, "frame 2 decode rejected")
	assertSameEvents("frame 2 roundtrip", cap2.bytes, frame2, cap1.packetId)
end

-- [ Scenario 2: scarce zeros hold the transpose gate closed ]

do
	local p2 = { name = "ashoka" }
	table.insert(currentPlayers, p2)

	local before = statsSnapshot()
	local deltaTransposedBefore = before.transposed

	local frame1 = buildEvents(1, "moving")
	EntityFrame:fireClient(p2, frame1[1])
	for index = 2, EVENTS do
		EntityFrame:fireClient(p2, frame1[index])
	end
	local first = flush()

	local frame2 = buildEvents(2, "moving")
	EntityFrame:fireClient(p2, frame2[1])
	for index = 2, EVENTS do
		EntityFrame:fireClient(p2, frame2[index])
	end
	local second = flush()

	local cap1, cap2 = captures[first], captures[second]
	assert(cap1.flags == RELIABLE_TRACKED_FLAG, `frame 1 flags {string.format("%04x", cap1.flags)}`)
	assert(cap1.count == 1 and cap1.runCount == EVENTS, "frame 1 run shape drifted")
	local expectedFlags = bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG)
	assert(cap2.flags == expectedFlags, `frame 2 flags {string.format("%04x", cap2.flags)}`)

	local after = statsSnapshot()
	assert(after.encoded - before.encoded == 1, "frame 2 did not delta encode")
	assert(after.transposed == deltaTransposedBefore, "transpose fired with nearly no zeros")

	assert(Batcher.decodeClientReliablePayload(p2, cap1.bytes) == true, "frame 1 decode rejected")
	assertSameEvents("moving frame 1 roundtrip", cap1.bytes, frame1, cap1.packetId)
	assert(Batcher.decodeClientReliablePayload(p2, cap2.bytes) == true, "frame 2 decode rejected")
	assertSameEvents("moving frame 2 roundtrip", cap2.bytes, frame2, cap1.packetId)
end

-- [ Scenario 3: two runs in one flush carry no transpose shape and still delta ]

do
	local p3 = { name = "umberto" }
	table.insert(currentPlayers, p3)

	local before = statsSnapshot()
	local deltaTransposedBefore = before.transposed

	local frame1Entities = buildEvents(1, "transpose")
	local frame1Pings = table.create(EVENTS)
	for index = 1, EVENTS do
		frame1Pings[index] = { n = (index * 9 + 1) % 65535 + 1 }
	end
	for index = 1, EVENTS do
		EntityFrame:fireClient(p3, frame1Entities[index])
	end
	for index = 1, EVENTS do
		Ping16:fireClient(p3, frame1Pings[index])
	end
	local first = flush()

	local frame2Entities = buildEvents(2, "transpose")
	local frame2Pings = table.create(EVENTS)
	for index = 1, EVENTS do
		frame2Pings[index] = { n = (index * 9 + 2) % 65535 + 1 }
	end
	for index = 1, EVENTS do
		EntityFrame:fireClient(p3, frame2Entities[index])
	end
	for index = 1, EVENTS do
		Ping16:fireClient(p3, frame2Pings[index])
	end
	local second = flush()

	local cap1, cap2 = captures[first], captures[second]
	assert(cap1.count == 2, `two-run frame 1 item count {cap1.count}`)
	assert(cap1.runCount == EVENTS, `first run count {cap1.runCount}`)
	assert(cap2.count == 2, `two-run frame 2 item count {cap2.count}`)
	local expectedFlags = bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG)
	assert(cap2.flags == expectedFlags, `two-run frame 2 flags {string.format("%04x", cap2.flags)}`)

	local after = statsSnapshot()
	assert(after.encoded - before.encoded == 1, "frame 2 did not delta encode")
	assert(after.transposed == deltaTransposedBefore, "transpose fired on a two-run batch")

	-- Both frame 2 runs decode back: entities through the delta path, pings
	-- against their own stored history in the same batch execution.
	assert(Batcher.decodeClientReliablePayload(p3, cap1.bytes) == true, "two-run frame 1 decode rejected")
	assert(Batcher.decodeClientReliablePayload(p3, cap2.bytes) == true, "two-run frame 2 decode rejected")

	local receivedEntities: { any } = {}
	local receivedPings: { any } = {}
	local entitiesId = cap1.packetId
	Batcher.processBatch(cap2.bytes, p3, function(packetId: number, b: buffer, offset: number): number?
		if packetId == entitiesId then
			table.insert(receivedEntities, fieldValues(b, offset))
		else
			assert(packetId ~= entitiesId, "both runs arrived under the same packet id")
			table.insert(receivedPings, { n = buffer.readu16(b, offset) })
		end
		return nil
	end)
	assert(#receivedEntities == EVENTS, `entities decoded {#receivedEntities}`)
	assert(#receivedPings == EVENTS, `pings decoded {#receivedPings}`)
	for index = 1, EVENTS do
		local a, b = receivedEntities[index], frame2Entities[index]
		assert(a.id == b.id and a.x == b.x and a.y == b.y and a.z == b.z, `two-run entity {index} drifted`)
		assert(a.orientation == b.orientation and a.animation == b.animation, `two-run entity {index} drifted`)
		local p, q = receivedPings[index], frame2Pings[index]
		assert(p.n == q.n, `two-run ping {index} drifted`)
	end
end

-- [ Scenario 4: odd matrix transpose and non-16-byte XOR tail ]

do
	local OddRow = Packet.definePacket({
		name = "OddRow",
		schema = {
			a1 = Types.u32,
			a2 = Types.u32,
			a3 = Types.u32,
			a4 = Types.u32,
			b1 = Types.u16,
			c1 = Types.u8,
		},
		reliable = true,
	})
	local ODD_ROWS = 29
	local ODD_WIDTH = 19

	local function buildOddEvents(frame: number): { any }
		local out = table.create(ODD_ROWS)
		for i = 1, ODD_ROWS do
			out[i] = {
				a1 = i * 1000 + frame * 17,
				a2 = i * 2000 + 7,
				a3 = i * 3000 + 13,
				a4 = i * 4000 + 29,
				b1 = (i * 31) % 65535,
				c1 = (i * 11 + frame * 5) % 256,
			}
		end
		return out
	end

	local function decodeOddFields(from: buffer, offset: number): { any }
		return {
			a1 = buffer.readu32(from, offset),
			a2 = buffer.readu32(from, offset + 4),
			a3 = buffer.readu32(from, offset + 8),
			a4 = buffer.readu32(from, offset + 12),
			b1 = buffer.readu16(from, offset + 16),
			c1 = buffer.readu8(from, offset + 18),
		}
	end

	local p4 = { name = "oddshape" }
	table.insert(currentPlayers, p4)

	local f1 = buildOddEvents(1)
	for i = 1, ODD_ROWS do
		OddRow:fireClient(p4, f1[i])
	end
	local first = flush()

	local f2 = buildOddEvents(2)
	for i = 1, ODD_ROWS do
		OddRow:fireClient(p4, f2[i])
	end
	local second = flush()

	local cap1, cap2 = captures[first], captures[second]
	local expectedFlags = bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG, RELIABLE_TRANSPOSED_FLAG)
	assert(buffer.len(cap1.bytes) == 5 + ODD_ROWS * ODD_WIDTH, "odd shape batch size mismatch")
	assert(cap2.flags == expectedFlags, `odd shape frame 2 flags {string.format("%04x", cap2.flags)}`)

	for col = 0, ODD_WIDTH - 1 do
		for row = 0, ODD_ROWS - 1 do
			local gotByte = buffer.readu8(cap2.bytes, 5 + col * ODD_ROWS + row)
			if col >= 4 and col <= 17 then
				assert(gotByte == 0, `odd shape constant column {col} row {row} must xor to 0`)
			end
		end
	end

	local rawFrame2 = buffer.create(buffer.len(cap1.bytes))
	buffer.copy(rawFrame2, 0, cap1.bytes, 0, buffer.len(cap1.bytes))
	for i = 1, ODD_ROWS do
		local off = 5 + (i - 1) * ODD_WIDTH
		buffer.writeu32(rawFrame2, off, f2[i].a1)
		buffer.writeu32(rawFrame2, off + 4, f2[i].a2)
		buffer.writeu32(rawFrame2, off + 8, f2[i].a3)
		buffer.writeu32(rawFrame2, off + 12, f2[i].a4)
		buffer.writeu16(rawFrame2, off + 16, f2[i].b1)
		buffer.writeu8(rawFrame2, off + 18, f2[i].c1)
	end
	for col = 0, ODD_WIDTH - 1 do
		for row = 0, ODD_ROWS - 1 do
			local srcOff = 5 + row * ODD_WIDTH + col
			local expected = bit32.bxor(buffer.readu8(rawFrame2, srcOff), buffer.readu8(cap1.bytes, srcOff))
			local got = buffer.readu8(cap2.bytes, 5 + col * ODD_ROWS + row)
			assert(got == expected, `odd shape transposed byte mismatch col={col} row={row}`)
		end
	end

	assert(Batcher.decodeClientReliablePayload(p4, cap1.bytes) == true, "odd shape frame 1 decode rejected")
	assert(Batcher.decodeClientReliablePayload(p4, cap2.bytes) == true, "odd shape frame 2 decode rejected")
	local gotRows: { any } = {}
	Batcher.processBatch(cap2.bytes, p4, function(packetId: number, b: buffer, offset: number): number?
		assert(packetId == cap1.packetId, "odd shape unexpected packet id")
		table.insert(gotRows, decodeOddFields(b, offset))
		return nil
	end)
	assert(#gotRows == ODD_ROWS, `odd shape decoded {#gotRows} rows, expected {ODD_ROWS}`)
	for i = 1, ODD_ROWS do
		local a, b = gotRows[i], f2[i]
		assert(
			a.a1 == b.a1 and a.a2 == b.a2 and a.a3 == b.a3 and a.a4 == b.a4 and a.b1 == b.b1 and a.c1 == b.c1,
			`odd shape row {i} mismatch`
		)
	end
end

-- [ Scenario 5: text profile early exit and debug zero accounting ]

do
	local TextBatch = Packet.definePacket({
		name = "TextBatch",
		schema = {
			msg = Types.string8,
		},
		reliable = true,
	})
	local TEXT_COUNT = 20

	local function buildMessages(tag: string, changedIdx: number?, changedByte: string?): { { msg: string } }
		local out = table.create(TEXT_COUNT)
		for i = 1, TEXT_COUNT do
			local text = string.format("%s_%02d_abcdefghijklmn", tag, i)
			if changedIdx == i and changedByte then
				text = changedByte .. string.sub(text, 2)
			end
			out[i] = { msg = text }
		end
		return out
	end

	local function decodeMessages(bytes: buffer, player: any, expectedPacketId: number): { string }
		local out: { string } = {}
		Batcher.processBatch(bytes, player, function(packetId: number, b: buffer, offset: number): number?
			assert(packetId == expectedPacketId, "text batch unexpected packet id")
			local len = buffer.readu8(b, offset)
			table.insert(out, buffer.readstring(b, offset + 1, len))
			return 1 + len
		end)
		return out
	end

	local p5 = { name = "textearly" }
	table.insert(currentPlayers, p5)
	Batcher.setDebugGcEnabled(false)

	local m1 = buildMessages("aa")
	for i = 1, TEXT_COUNT do
		TextBatch:fireClient(p5, m1[i])
	end
	local c1 = captures[flush()]

	local beforeRaw = statsSnapshot().raw
	local m2 = buildMessages("bb")
	for i = 1, TEXT_COUNT do
		TextBatch:fireClient(p5, m2[i])
	end
	local c2 = captures[flush()]
	assert(c2.flags == RELIABLE_TRACKED_FLAG, "text <97.5% zeros must choose raw")
	assert(statsSnapshot().raw - beforeRaw == 1, "text raw counter did not increment")

	local beforeXor = statsSnapshot().xor
	for i = 1, TEXT_COUNT do
		TextBatch:fireClient(p5, m2[i])
	end
	local c3 = captures[flush()]
	assert(c3.flags == bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG), "identical text must delta encode")
	assert(statsSnapshot().xor - beforeXor == 1, "identical text did not increment xor counter")

	local m4 = buildMessages("bb", 1, "Z")
	for i = 1, TEXT_COUNT do
		TextBatch:fireClient(p5, m4[i])
	end
	local c4 = captures[flush()]
	assert(
		c4.flags == bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG),
		"1-byte text change (>=97.5% zeros) must delta encode"
	)

	Batcher.setDebugGcEnabled(true)
	local zeroBefore = statsSnapshot().zeroBytes
	local m5 = buildMessages("cc")
	for i = 1, TEXT_COUNT do
		TextBatch:fireClient(p5, m5[i])
	end
	local c5 = captures[flush()]
	Batcher.setDebugGcEnabled(false)
	assert(c5.flags == RELIABLE_TRACKED_FLAG, "debug text <97.5% zeros must choose raw")

	assert(Batcher.decodeClientReliablePayload(p5, c1.bytes) == true, "text frame 1 decode rejected")
	assert(Batcher.decodeClientReliablePayload(p5, c2.bytes) == true, "text frame 2 decode rejected")
	assert(Batcher.decodeClientReliablePayload(p5, c3.bytes) == true, "text frame 3 decode rejected")
	assert(Batcher.decodeClientReliablePayload(p5, c4.bytes) == true, "text frame 4 decode rejected")
	local exactZeros = 0
	for off = 2, buffer.len(c5.bytes) - 1 do
		if bit32.bxor(buffer.readu8(c5.bytes, off), buffer.readu8(c4.bytes, off)) == 0 then
			exactZeros += 1
		end
	end
	assert(
		statsSnapshot().zeroBytes - zeroBefore == exactZeros,
		`debug zero count mismatch: got {statsSnapshot().zeroBytes - zeroBefore} expected {exactZeros}`
	)
	assert(Batcher.decodeClientReliablePayload(p5, c5.bytes) == true, "text frame 5 decode rejected")

	local dec2 = decodeMessages(c2.bytes, p5, c1.packetId)
	local dec3 = decodeMessages(c3.bytes, p5, c1.packetId)
	local dec4 = decodeMessages(c4.bytes, p5, c1.packetId)
	local dec5 = decodeMessages(c5.bytes, p5, c1.packetId)
	for i = 1, TEXT_COUNT do
		assert(dec2[i] == m2[i].msg, `text frame 2 index {i} mismatch`)
		assert(dec3[i] == m2[i].msg, `text frame 3 index {i} mismatch`)
		assert(dec4[i] == m4[i].msg, `text frame 4 index {i} mismatch`)
		assert(dec5[i] == m5[i].msg, `text frame 5 index {i} mismatch`)
	end
end

-- Scenario 6 exercises single-run fast compaction across fixed/var widths,
-- counts 1..256, uniform vs non-uniform transpose, threshold splits, and mixed ids
do
	local EmptyPkt = Packet.definePacket({ name = "EmptyRun", schema = {}, reliable = true })
	local Fix1 = Packet.definePacket({ name = "Fix1Run", schema = { v = Types.u8 }, reliable = true })
	local Fix2 = Packet.definePacket({ name = "Fix2Run", schema = { v = Types.u16 }, reliable = true })
	local Fix4 = Packet.definePacket({ name = "Fix4Run", schema = { v = Types.u32 }, reliable = true })
	local Fix6 = Packet.definePacket({
		name = "Fix6Run",
		schema = { a = Types.u16, b = Types.u32 },
		reliable = true,
	})
	local VarRun = Packet.definePacket({ name = "VarCompRun", schema = { s = Types.string8 }, reliable = true })

	local p6 = { name = "singlecomp" }
	table.insert(currentPlayers, p6)
	Batcher.setDebugGcEnabled(false)

	local function decodeFixedIds(bytes: buffer, player: any, width: number): { number }
		local vals: { number } = {}
		Batcher.processBatch(bytes, player, function(_pid: number, b: buffer, offset: number): number?
			if width == 1 then
				table.insert(vals, buffer.readu8(b, offset))
			elseif width == 2 then
				table.insert(vals, buffer.readu16(b, offset))
			elseif width == 4 then
				table.insert(vals, buffer.readu32(b, offset))
			elseif width == 6 then
				table.insert(vals, buffer.readu16(b, offset) + buffer.readu32(b, offset + 2))
			else
				table.insert(vals, 0)
			end
			return width
		end)
		return vals
	end

	local function decodeStrings(bytes: buffer, player: any): { string }
		local vals: { string } = {}
		Batcher.processBatch(bytes, player, function(_pid: number, b: buffer, offset: number): number?
			local len = buffer.readu8(b, offset)
			table.insert(vals, buffer.readstring(b, offset + 1, len))
			return 1 + len
		end)
		return vals
	end

	local counts = { 1, 2, 3, 4, 15, 16, 255, 256 }
	for _, n in counts do
		local pLocal = { name = `p6_{n}` }
		table.insert(currentPlayers, pLocal)

		for _ = 1, n do
			EmptyPkt:fireClient(pLocal, {})
		end
		local c0 = captures[flush()]
		assert(Batcher.decodeClientReliablePayload(pLocal, c0.bytes), `empty count {n} decode failed`)
		local d0 = decodeFixedIds(c0.bytes, pLocal, 0)
		assert(#d0 == n, `empty count {n} length mismatch`)

		for i = 1, n do
			Fix1:fireClient(pLocal, { v = i % 256 })
		end
		local c1 = captures[flush()]
		assert(Batcher.decodeClientReliablePayload(pLocal, c1.bytes), `fix1 count {n} decode failed`)
		local d1 = decodeFixedIds(c1.bytes, pLocal, 1)
		assert(#d1 == n and d1[1] == 1 and d1[n] == n % 256, `fix1 count {n} mismatch`)

		for i = 1, n do
			Fix2:fireClient(pLocal, { v = i * 3 })
		end
		local c2 = captures[flush()]
		assert(Batcher.decodeClientReliablePayload(pLocal, c2.bytes), `fix2 count {n} decode failed`)
		local d2 = decodeFixedIds(c2.bytes, pLocal, 2)
		assert(#d2 == n and d2[1] == 3 and d2[n] == n * 3, `fix2 count {n} mismatch`)

		for i = 1, n do
			Fix4:fireClient(pLocal, { v = i * 1000 })
		end
		local c4 = captures[flush()]
		assert(Batcher.decodeClientReliablePayload(pLocal, c4.bytes), `fix4 count {n} decode failed`)
		local d4 = decodeFixedIds(c4.bytes, pLocal, 4)
		assert(#d4 == n and d4[1] == 1000 and d4[n] == n * 1000, `fix4 count {n} mismatch`)

		for i = 1, n do
			Fix6:fireClient(pLocal, { a = i, b = i * 10 })
		end
		local c6 = captures[flush()]
		assert(Batcher.decodeClientReliablePayload(pLocal, c6.bytes), `fix6 count {n} decode failed`)
		local d6 = decodeFixedIds(c6.bytes, pLocal, 6)
		assert(#d6 == n and d6[1] == 11 and d6[n] == n * 11, `fix6 count {n} mismatch`)

		for i = 1, n do
			VarRun:fireClient(pLocal, { s = if i % 2 == 0 then "ab" else "cdef" })
		end
		local cv = captures[flush()]
		assert(Batcher.decodeClientReliablePayload(pLocal, cv.bytes), `var count {n} decode failed`)
		local dv = decodeStrings(cv.bytes, pLocal)
		assert(#dv == n and dv[1] == "cdef" and dv[n] == (if n % 2 == 0 then "ab" else "cdef"), `var {n} mismatch`)
	end

	-- variable uniform (>= 16 rows, general profile) transposes; non-uniform does not
	local VarGen = Packet.definePacket({
		name = "VarGenRun",
		schema = { data = Types.array(Types.u8) },
		reliable = true,
	})
	local function makeBytes(fill: number, len: number): { number }
		return table.create(len, fill)
	end
	local pUni = { name = "varuni" }
	local pNonUni = { name = "varnonuni" }
	table.insert(currentPlayers, pUni)
	table.insert(currentPlayers, pNonUni)
	local baseUni = statsSnapshot().transposed
	for _ = 1, 20 do
		VarGen:fireClient(pUni, { data = makeBytes(65, 32) })
	end
	local u1 = captures[flush()]
	for i = 1, 20 do
		VarGen:fireClient(pUni, { data = makeBytes(if i <= 10 then 65 else 66, 32) })
	end
	local u2 = captures[flush()]
	assert(statsSnapshot().transposed - baseUni == 1, "uniform 20-row variable run must transpose")
	assert(Batcher.decodeClientReliablePayload(pUni, u1.bytes), "uniform frame 1 decode failed")
	assert(Batcher.decodeClientReliablePayload(pUni, u2.bytes), "uniform frame 2 decode failed")
	local u2First = 0
	local u2Last = 0
	local u2Count = 0
	Batcher.processBatch(u2.bytes, pUni, function(_pid: number, b: buffer, offset: number): number?
		local n = buffer.readu16(b, offset)
		u2Count += 1
		if u2Count == 1 then
			u2First = buffer.readu8(b, offset + 2)
		elseif u2Count == 20 then
			u2Last = buffer.readu8(b, offset + 2)
		end
		return 2 + n
	end)
	assert(u2Count == 20 and u2First == 65 and u2Last == 66, "uniform decoded values mismatch")

	local baseNon = statsSnapshot().transposed
	for i = 1, 20 do
		VarGen:fireClient(pNonUni, { data = makeBytes(65, if i == 20 then 30 else 32) })
	end
	local nu1 = captures[flush()]
	for i = 1, 20 do
		VarGen:fireClient(pNonUni, { data = makeBytes(if i <= 10 then 65 else 66, if i == 20 then 30 else 32) })
	end
	local nu2 = captures[flush()]
	assert(statsSnapshot().transposed - baseNon == 0, "non-uniform variable run must not transpose")
	assert(Batcher.decodeClientReliablePayload(pNonUni, nu1.bytes), "non-uniform frame 1 decode failed")
	assert(Batcher.decodeClientReliablePayload(pNonUni, nu2.bytes), "non-uniform frame 2 decode failed")

	-- threshold split resets singleRunPacketId and uniformSize across commits inside one frame
	local pSplit = { name = "splitreset" }
	table.insert(currentPlayers, pSplit)
	local capBefore = #captures
	Batcher.configure({ reliableThreshold = 14 })
	for i = 1, 6 do
		Fix1:fireClient(pSplit, { v = i })
	end
	for i = 1, 4 do
		Fix2:fireClient(pSplit, { v = i * 10 })
	end
	flush()
	Batcher.configure({ reliableThreshold = 0 })
	assert(#captures - capBefore >= 2, "reliableThreshold did not split frame into multiple commits")
	local gotFix1: { number } = {}
	local gotFix2: { number } = {}
	for ci = capBefore + 1, #captures do
		local cap = captures[ci]
		assert(Batcher.decodeClientReliablePayload(pSplit, cap.bytes), `split commit {ci} decode failed`)
		Batcher.processBatch(cap.bytes, pSplit, function(pid: number, b: buffer, offset: number): number?
			if pid == 6 then
				table.insert(gotFix1, buffer.readu8(b, offset))
			elseif pid == 7 then
				table.insert(gotFix2, buffer.readu16(b, offset))
			end
			return nil
		end)
	end
	assert(#gotFix1 == 6 and gotFix1[1] == 1 and gotFix1[6] == 6, `split Fix1 values mismatch: got {#gotFix1}`)
	assert(#gotFix2 == 4 and gotFix2[1] == 10 and gotFix2[4] == 40, `split Fix2 values mismatch: got {#gotFix2}`)

	-- mixed ids in one flush skip transpose and preserve decode parity
	local pMix = { name = "mixeds6" }
	table.insert(currentPlayers, pMix)
	local baseMix = statsSnapshot().transposed
	for i = 1, 16 do
		Fix4:fireClient(pMix, { v = i })
	end
	Fix1:fireClient(pMix, { v = 77 })
	local mCap1 = captures[flush()]
	for i = 1, 16 do
		Fix4:fireClient(pMix, { v = if i <= 8 then i else i + 50 })
	end
	Fix1:fireClient(pMix, { v = 88 })
	local mCap2 = captures[flush()]
	assert(statsSnapshot().transposed - baseMix == 0, "mixed-id flush must not transpose")
	assert(Batcher.decodeClientReliablePayload(pMix, mCap1.bytes), "mixed frame 1 decode failed")
	assert(Batcher.decodeClientReliablePayload(pMix, mCap2.bytes), "mixed frame 2 decode failed")
	local mixCount = 0
	Batcher.processBatch(mCap2.bytes, pMix, function()
		mixCount += 1
		return nil
	end)
	assert(mixCount == 17, `mixed frame 2 count mismatch: got {mixCount}`)
end

-- Scenario 7 verifies client-side Batcher.allocateForServer fast-path and fallback paths
do
	local fs = origRequire("@lune/fs")
	local luau = origRequire("@lune/luau")
	local batcherChunk = luau.compile(fs.readFile("src/Core/Batcher.luau"))

	local function makeClientBatcher()
		local flushCbs: { () -> () } = {}
		local sent: { buffer } = {}
		local bridgeMock = {
			sendToServer = function(_reliable: boolean, payload: buffer)
				local copy = buffer.create(buffer.len(payload))
				buffer.copy(copy, 0, payload, 0, buffer.len(payload))
				table.insert(sent, copy)
			end,
			sendToClient = function() end,
			sendToAllClients = function() end,
		}
		local cEnv = table.clone(env)
		cEnv.game = {
			GetService = function(_, name: string)
				if name == "RunService" then
					return {
						IsServer = function()
							return false
						end,
						IsClient = function()
							return true
						end,
						PostSimulation = {
							Connect = function(_, cb)
								table.insert(flushCbs, cb)
								return { Disconnect = function() end }
							end,
						},
					}
				end
				return env.game.GetService(nil, name)
			end,
		}
		cEnv.script = { Parent = { Bridge = { __module = bridgeMock } } }
		cEnv.require = function(target: any)
			if typeof(target) == "table" and target.__module then
				return target.__module
			end
			return origRequire(target)
		end
		local cBatcher = luau.load(batcherChunk, { environment = cEnv })()
		cBatcher.init()
		return cBatcher, sent, function()
			for _, cb in flushCbs do
				cb()
			end
		end
	end

	local FIX_ID = 51
	local VAR_ID = 52
	local FIX_LEN = 2
	Batcher.registerFixedSize(FIX_ID, FIX_LEN)

	-- Fixed single-run fast-path layout and grouped commit
	do
		local cb, sent, flushC = makeClientBatcher()
		cb.registerFixedSize(FIX_ID, FIX_LEN)
		local p = { name = "s7_fix" }
		table.insert(currentPlayers, p)
		local b0, off0 = cb.allocateForServer(FIX_ID, FIX_LEN, true)
		assert(off0 == 3 and buffer.readu8(b0, 2) == FIX_ID, "fixed allocateForServer header mismatch")
		buffer.writeu16(b0, off0, 1001)
		for i = 2, 16 do
			local b, off = cb.allocateForServer(FIX_ID, FIX_LEN, true)
			buffer.writeu16(b, off, 1000 + i)
		end
		flushC()
		assert(#sent == 1, "fixed run must flush as one batch")
		assert(cb.getDebugStats().groupedRuns == 1 and cb.getDebugStats().groupedPackets == 16, "fixed run not grouped")
		assert(Batcher.decodeClientReliablePayload(p, sent[1]), "fixed run decode rejected")
		local got: { number } = {}
		Batcher.processBatch(sent[1], p, function(pid: number, b: buffer, off: number): number?
			if pid == FIX_ID then
				table.insert(got, buffer.readu16(b, off))
				return FIX_LEN
			end
			return nil
		end)
		assert(#got == 16 and got[1] == 1001 and got[16] == 1016, "fixed run values mismatch")
	end

	-- Uniform variable run transposes; non-uniform variable run resets uniformSize
	do
		local cbUni, sentUni, flushUni = makeClientBatcher()
		local pUni = { name = "s7_varuni" }
		table.insert(currentPlayers, pUni)
		local ROW_LEN = 32
		for i = 1, 20 do
			local b, off = cbUni.allocateForServer(VAR_ID, ROW_LEN, true)
			assert(buffer.readu8(b, off - 3) == VAR_ID and buffer.readu16(b, off - 2) == ROW_LEN, "var header mismatch")
			buffer.fill(b, off, 65, ROW_LEN)
			buffer.writeu8(b, off, i)
		end
		flushUni()
		for i = 1, 20 do
			local b, off = cbUni.allocateForServer(VAR_ID, ROW_LEN, true)
			buffer.fill(b, off, if i <= 10 then 65 else 66, ROW_LEN)
			buffer.writeu8(b, off, i)
		end
		flushUni()
		assert(cbUni.getDebugStats().deltaTransposed == 1, "uniform variable run must transpose")
		assert(Batcher.decodeClientReliablePayload(pUni, sentUni[1]), "var uniform f1 decode rejected")
		assert(Batcher.decodeClientReliablePayload(pUni, sentUni[2]), "var uniform f2 decode rejected")
		local firstFill, lastFill, count = 0, 0, 0
		Batcher.processBatch(sentUni[2], pUni, function(pid: number, b: buffer, off: number): number?
			assert(pid == VAR_ID, "var uniform unexpected packet id")
			count += 1
			if count == 1 then
				firstFill = buffer.readu8(b, off + 1)
			elseif count == 20 then
				lastFill = buffer.readu8(b, off + 1)
			end
			return ROW_LEN
		end)
		assert(count == 20 and firstFill == 65 and lastFill == 66, "var uniform decoded values mismatch")

		local cbNon, sentNon, flushNon = makeClientBatcher()
		local pNon = { name = "s7_varnon" }
		table.insert(currentPlayers, pNon)
		for i = 1, 20 do
			local sz = if i == 20 then 30 else 32
			local b, off = cbNon.allocateForServer(VAR_ID, sz, true)
			buffer.fill(b, off, 65, sz)
		end
		flushNon()
		for i = 1, 20 do
			local sz = if i == 20 then 30 else 32
			local b, off = cbNon.allocateForServer(VAR_ID, sz, true)
			buffer.fill(b, off, if i <= 10 then 65 else 66, sz)
		end
		flushNon()
		assert(cbNon.getDebugStats().deltaTransposed == 0, "mixed variable sizes must reset uniformSize")
		assert(Batcher.decodeClientReliablePayload(pNon, sentNon[1]), "var non-uniform f1 decode rejected")
		assert(Batcher.decodeClientReliablePayload(pNon, sentNon[2]), "var non-uniform f2 decode rejected")
	end

	-- Mixed packet IDs reset singleRunPacketId and emit ungrouped entries
	do
		local cb, sent, flushC = makeClientBatcher()
		cb.registerFixedSize(FIX_ID, FIX_LEN)
		local p = { name = "s7_mixed" }
		table.insert(currentPlayers, p)
		for i = 1, 4 do
			local bf, offf = cb.allocateForServer(FIX_ID, FIX_LEN, true)
			buffer.writeu16(bf, offf, i * 10)
			local bv, offv = cb.allocateForServer(VAR_ID, 3, true)
			buffer.writeu8(bv, offv, i)
			buffer.writeu16(bv, offv + 1, i * 100)
		end
		flushC()
		assert(cb.getDebugStats().groupedRuns == 0, "mixed ids must not group into one run")
		assert(Batcher.decodeClientReliablePayload(p, sent[1]), "mixed ids decode rejected")
		local fixGot, varGot = 0, 0
		Batcher.processBatch(sent[1], p, function(pid: number, _b: buffer, _off: number): number?
			if pid == FIX_ID then
				fixGot += 1
				return FIX_LEN
			elseif pid == VAR_ID then
				varGot += 1
				return 3
			end
			return nil
		end)
		assert(fixGot == 4 and varGot == 4, `mixed ids count mismatch: fix={fixGot} var={varGot}`)
	end

	-- Split threshold delegates to allocateInStream and splits across batches
	do
		local cb, sent, flushC = makeClientBatcher()
		cb.registerFixedSize(FIX_ID, FIX_LEN)
		cb.configure({ reliableThreshold = 14 })
		local p = { name = "s7_split" }
		table.insert(currentPlayers, p)
		for i = 1, 10 do
			local b, off = cb.allocateForServer(FIX_ID, FIX_LEN, true)
			buffer.writeu16(b, off, i)
		end
		flushC()
		assert(#sent >= 2, "allocateForServer threshold overflow must split")
		local got: { number } = {}
		for _, batch in sent do
			assert(Batcher.decodeClientReliablePayload(p, batch), "split batch decode rejected")
			Batcher.processBatch(batch, p, function(pid: number, b: buffer, off: number): number?
				if pid == FIX_ID then
					table.insert(got, buffer.readu16(b, off))
					return FIX_LEN
				end
				return nil
			end)
		end
		assert(#got == 10 and got[1] == 1 and got[10] == 10, `split values mismatch: got {#got}`)
	end

	-- Capacity overflow (>64 KB) delegates to allocateInStream and grows the stream
	do
		local cb, sent, flushC = makeClientBatcher()
		local p = { name = "s7_grow" }
		table.insert(currentPlayers, p)
		local BIG = 40000
		local b1, off1 = cb.allocateForServer(VAR_ID, BIG, true)
		buffer.fill(b1, off1, 0x33, BIG)
		buffer.writeu8(b1, off1, 0xA1)
		local b2, off2 = cb.allocateForServer(VAR_ID, BIG, true)
		buffer.fill(b2, off2, 0x44, BIG)
		buffer.writeu8(b2, off2, 0xB2)
		flushC()
		assert(cb.getDebugStats().streamGrowths >= 1, "capacity overflow must grow stream")
		assert(#sent == 1 and Batcher.decodeClientReliablePayload(p, sent[1]), "grown batch decode rejected")
		local heads: { number } = {}
		Batcher.processBatch(sent[1], p, function(pid: number, b: buffer, off: number): number?
			assert(pid == VAR_ID, "grown batch unexpected packet id")
			table.insert(heads, buffer.readu8(b, off))
			return BIG
		end)
		assert(#heads == 2 and heads[1] == 0xA1 and heads[2] == 0xB2, "grown batch values mismatch")
	end
end

print("batcher delta tests pass")
