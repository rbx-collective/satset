--// Batcher reliable delta: encode-side gate decisions and byte-exact decode
--// roundtrips through the Bridge seam. No goldens live here; assertions state
--// the expected wire behavior directly.
--//
--// Scenario 1 runs a same-packet run wide enough to carry a transpose shape
--// with half of the columns frame-constant, so frame 2 must ship as
--// DELTA + SUB + TRANSPOSED and decode back identical. Scenario 2 makes every
--// field frame-moving so general payloads still transpose with SUB and decode
--// back identical. Scenario 3 mixes two packet ids in one flush: two runs
--// exist, so no uniform-width shape is legal and the delta still roundtrips.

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
local RELIABLE_SUB_FLAG = 0x1000
local RELIABLE_COUNT_MASK = 0x0FFF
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
		flags = bit32.band(head, 0xF000),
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
		sub = s.deltaSubChosen,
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

	-- Frame 2 gains a delta entry; general payloads use byte subtraction and transpose
	-- uniform-width runs whenever bytes change.
	local second = flush()
	local cap2 = captures[second]
	local expectedFlags = bit32.bor(
		RELIABLE_TRACKED_FLAG,
		bit32.bor(RELIABLE_DELTA_FLAG, bit32.bor(RELIABLE_SUB_FLAG, RELIABLE_TRANSPOSED_FLAG))
	)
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

	-- The delta batch ships transposed byte subtraction, so constant columns are zero
	-- and the moving columns hold (cur - prev) % 256 between frames 1 and 2.
	for index = 1, EVENTS do
		assert(
			buffer.readu8(cap2.bytes, 5 + (index - 1)) == 0,
			`transposed animation column should sub to zero at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + EVENTS + (index - 1)) == 0,
			`transposed id column should sub to zero at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + 2 * EVENTS + (index - 1))
				== bit32.band(frame2[index].orientation - frame1[index].orientation, 0xFF),
			`transposed orientation column mismatch at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + 3 * EVENTS + (index - 1))
				== bit32.band(frame2[index].x - frame1[index].x, 0xFF),
			`transposed x column mismatch at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + 4 * EVENTS + (index - 1)) == 0,
			`transposed y column should sub to zero at {index}`
		)
		assert(
			buffer.readu8(cap2.bytes, 5 + 5 * EVENTS + (index - 1)) == 0,
			`transposed z column should sub to zero at {index}`
		)
	end

	local after = statsSnapshot()
	assert(after.encoded - before.encoded == 1, "frame 2 did not delta encode")
	assert(after.raw - before.raw == 0, "frame 2 wrongly chose raw")
	assert(after.sub - before.sub == 1, "frame 2 did not choose sub")
	assert(after.xor - before.xor == 0, "frame 2 wrongly chose xor")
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

-- [ Scenario 2: all-moving general payloads still transpose with SUB ]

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
	local expectedFlags = bit32.bor(
		RELIABLE_TRACKED_FLAG,
		bit32.bor(RELIABLE_DELTA_FLAG, bit32.bor(RELIABLE_SUB_FLAG, RELIABLE_TRANSPOSED_FLAG))
	)
	assert(cap2.flags == expectedFlags, `frame 2 flags {string.format("%04x", cap2.flags)}`)

	local after = statsSnapshot()
	assert(after.encoded - before.encoded == 1, "frame 2 did not delta encode")
	assert(after.sub - before.sub == 1, "frame 2 did not choose sub")
	assert(after.transposed - deltaTransposedBefore == 1, "all-moving general batch did not transpose")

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
	local expectedFlags = bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, RELIABLE_SUB_FLAG))
	assert(cap2.flags == expectedFlags, `two-run frame 2 flags {string.format("%04x", cap2.flags)}`)

	local after = statsSnapshot()
	assert(after.encoded - before.encoded == 1, "frame 2 did not delta encode")
	assert(after.sub - before.sub == 1, "two-run frame 2 did not choose sub")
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

-- [ Scenario 4: odd matrix transpose and non-16-byte SUB tail ]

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
	local expectedFlags = bit32.bor(
		RELIABLE_TRACKED_FLAG,
		bit32.bor(RELIABLE_DELTA_FLAG, bit32.bor(RELIABLE_SUB_FLAG, RELIABLE_TRANSPOSED_FLAG))
	)
	assert(buffer.len(cap1.bytes) == 5 + ODD_ROWS * ODD_WIDTH, "odd shape batch size mismatch")
	assert(cap2.flags == expectedFlags, `odd shape frame 2 flags {string.format("%04x", cap2.flags)}`)

	for col = 0, ODD_WIDTH - 1 do
		for row = 0, ODD_ROWS - 1 do
			local gotByte = buffer.readu8(cap2.bytes, 5 + col * ODD_ROWS + row)
			if col >= 4 and col <= 17 then
				assert(gotByte == 0, `odd shape constant column {col} row {row} must sub to 0`)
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
			local expected = bit32.band(buffer.readu8(rawFrame2, srcOff) - buffer.readu8(cap1.bytes, srcOff), 0xFF)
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

-- [ Scenario 8: bitpacked stays XOR and structured text uses SUB|TRANSPOSED while chat stays raw ]

do
	local BoolBatch = Packet.definePacket({
		name = "BoolBatchS8",
		schema = { flags = Types.array(Types.bool) },
		reliable = true,
	})
	local BOOL_ROWS = 40
	local BOOL_LEN = 100

	local function buildBools(frame: number, flipAll: boolean): { { boolean } }
		local out = table.create(BOOL_ROWS)
		for r = 1, BOOL_ROWS do
			local arr = table.create(BOOL_LEN)
			for i = 1, BOOL_LEN do
				local base = (i + r) % 2 == 0
				if flipAll then
					arr[i] = if frame == 2 then not base else base
				else
					arr[i] = if (i + frame + r) % 29 == 0 then not base else base
				end
			end
			out[r] = arr
		end
		return out
	end

	local function decodeBoolRows(bytes: buffer, player: any, expectedPid: number): { { boolean } }
		local out: { { boolean } } = {}
		Batcher.processBatch(bytes, player, function(pid: number, b: buffer, off: number): number?
			assert(pid == expectedPid, "bool batch unexpected packet id")
			local count = buffer.readu16(b, off)
			local byteCount = math.ceil(count / 8)
			local arr = table.create(count)
			for i = 1, count do
				local byte = buffer.readu8(b, off + 2 + (i - 1) // 8)
				arr[i] = bit32.band(bit32.rshift(byte, (i - 1) % 8), 1) == 1
			end
			table.insert(out, arr)
			return 2 + byteCount
		end)
		return out
	end

	local pb = { name = "boolxor_sparse" }
	table.insert(currentPlayers, pb)
	local b1 = buildBools(1, false)
	local b2 = buildBools(2, false)
	local sBefore = statsSnapshot()
	for r = 1, BOOL_ROWS do
		BoolBatch:fireClient(pb, { flags = b1[r] })
	end
	local bc1 = captures[flush()]
	for r = 1, BOOL_ROWS do
		BoolBatch:fireClient(pb, { flags = b2[r] })
	end
	local bc2 = captures[flush()]
	local sAfter = statsSnapshot()
	assert(
		bc2.flags == bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, RELIABLE_TRANSPOSED_FLAG)),
		`bitpacked sparse flags {string.format("%04x", bc2.flags)}`
	)
	assert(sAfter.xor - sBefore.xor == 1, "bitpacked sparse did not choose xor")
	assert(sAfter.sub - sBefore.sub == 0, "bitpacked sparse wrongly chose sub")
	assert(Batcher.decodeClientReliablePayload(pb, bc1.bytes), "bool sparse f1 decode failed")
	assert(Batcher.decodeClientReliablePayload(pb, bc2.bytes), "bool sparse f2 decode failed")
	local db2 = decodeBoolRows(bc2.bytes, pb, bc1.packetId)
	assert(#db2 == BOOL_ROWS, "bool sparse row count mismatch")
	for r = 1, BOOL_ROWS do
		for i = 1, BOOL_LEN do
			assert(db2[r][i] == b2[r][i], `bool sparse mismatch r={r} i={i}`)
		end
	end

	local pbd = { name = "boolxor_dense" }
	table.insert(currentPlayers, pbd)
	local d1 = buildBools(1, true)
	local d2 = buildBools(2, true)
	local sdBefore = statsSnapshot()
	for r = 1, BOOL_ROWS do
		BoolBatch:fireClient(pbd, { flags = d1[r] })
	end
	local dc1 = captures[flush()]
	for r = 1, BOOL_ROWS do
		BoolBatch:fireClient(pbd, { flags = d2[r] })
	end
	local dc2 = captures[flush()]
	local sdAfter = statsSnapshot()
	assert(
		dc2.flags == bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG),
		`bitpacked dense flags {string.format("%04x", dc2.flags)}`
	)
	assert(sdAfter.xor - sdBefore.xor == 1, "bitpacked dense did not choose xor")
	assert(sdAfter.sub - sdBefore.sub == 0, "bitpacked dense wrongly chose sub")
	assert(sdAfter.transposed - sdBefore.transposed == 0, "bitpacked dense wrongly transposed")
	assert(Batcher.decodeClientReliablePayload(pbd, dc1.bytes), "bool dense f1 decode failed")
	assert(Batcher.decodeClientReliablePayload(pbd, dc2.bytes), "bool dense f2 decode failed")
	local dd2 = decodeBoolRows(dc2.bytes, pbd, dc1.packetId)
	for r = 1, BOOL_ROWS do
		for i = 1, BOOL_LEN do
			assert(dd2[r][i] == d2[r][i], `bool dense mismatch r={r} i={i}`)
		end
	end

	local StructText = Packet.definePacket({
		name = "StructTextS8",
		schema = { msg = Types.string8 },
		reliable = true,
	})
	local function decodeTextRows(bytes: buffer, player: any, expectedPid: number): { string }
		local out: { string } = {}
		Batcher.processBatch(bytes, player, function(pid: number, b: buffer, off: number): number?
			assert(pid == expectedPid, "struct text unexpected packet id")
			local len = buffer.readu8(b, off)
			table.insert(out, buffer.readstring(b, off + 1, len))
			return 1 + len
		end)
		return out
	end

	-- Uniform scoreboard strings ticking +1 (40 rows x 19 B = 760 B >= 512 B)
	local SCORE_ROWS = 40
	local function buildScore(frame: number): { { msg: string } }
		local out = table.create(SCORE_ROWS)
		for r = 1, SCORE_ROWS do
			out[r] = { msg = string.format("User%06d: %03d HP", 100000 + r * 37, (frame + r) % 100) }
		end
		return out
	end

	for _, dbg in { false, true } do
		local pt = { name = `struct_text_{dbg}` }
		table.insert(currentPlayers, pt)
		Batcher.setDebugGcEnabled(dbg)
		local st1 = buildScore(10)
		local st2 = buildScore(11)
		for r = 1, SCORE_ROWS do
			StructText:fireClient(pt, st1[r])
		end
		local tc1 = captures[flush()]
		local tBefore = statsSnapshot()
		for r = 1, SCORE_ROWS do
			StructText:fireClient(pt, st2[r])
		end
		local tc2 = captures[flush()]
		local tAfter = statsSnapshot()
		Batcher.setDebugGcEnabled(false)

		assert(
			tc2.flags
				== bit32.bor(
					RELIABLE_TRACKED_FLAG,
					bit32.bor(RELIABLE_DELTA_FLAG, bit32.bor(RELIABLE_SUB_FLAG, RELIABLE_TRANSPOSED_FLAG))
				),
			`structured text (dbg={dbg}) flags {string.format("%04x", tc2.flags)}`
		)
		assert(tAfter.sub - tBefore.sub == 1, `structured text (dbg={dbg}) did not choose sub`)
		assert(tAfter.transposed - tBefore.transposed == 1, `structured text (dbg={dbg}) did not transpose`)

		assert(Batcher.decodeClientReliablePayload(pt, tc1.bytes), "struct text f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(pt, tc2.bytes), "struct text f2 decode failed")
		if dbg then
			local exactZeros = 0
			for off = 2, buffer.len(tc1.bytes) - 1 do
				if buffer.readu8(tc1.bytes, off) == buffer.readu8(tc2.bytes, off) then
					exactZeros += 1
				end
			end
			assert(
				tAfter.zeroBytes - tBefore.zeroBytes == exactZeros,
				`structured text deltaZeroBytes mismatch: got {tAfter.zeroBytes - tBefore.zeroBytes} expected {exactZeros}`
			)
		end
		local dt2 = decodeTextRows(tc2.bytes, pt, tc1.packetId)
		for r = 1, SCORE_ROWS do
			assert(dt2[r] == st2[r].msg, `structured text row {r} mismatch`)
		end
	end

	-- Random English chat (32 rows x 41 B = 1312 B >= 512 B) with 0% and 75% shared prefix must stay raw
	local words = { "hello", "world", "nice", "shot", "rush", "mid", "trade", "sword", "gold", "heal", "lag", "camp" }
	local seed = 1337
	local function nextRand(): number
		seed = (seed * 1103515245 + 12345) % 2147483648
		return seed
	end
	local function buildChat(prefix: string, rows: number, totalLen: number): { { msg: string } }
		local out = table.create(rows)
		local tailLen = totalLen - #prefix
		for r = 1, rows do
			local parts = {}
			local size = 0
			while size < tailLen do
				local w = words[(nextRand() % #words) + 1]
				table.insert(parts, w)
				size += #w + 1
			end
			local tail = string.sub(table.concat(parts, " "), 1, tailLen)
			while #tail < tailLen do
				tail ..= " "
			end
			out[r] = { msg = prefix .. tail }
		end
		return out
	end

	for _, prefix in { "", string.rep("A", 30) } do
		local pc = { name = `chat_{#prefix}` }
		table.insert(currentPlayers, pc)
		local m1 = buildChat(prefix, 32, 40)
		local m2 = buildChat(prefix, 32, 40)
		for r = 1, 32 do
			StructText:fireClient(pc, m1[r])
		end
		local cc1 = captures[flush()]
		local cBefore = statsSnapshot()
		for r = 1, 32 do
			StructText:fireClient(pc, m2[r])
		end
		local cc2 = captures[flush()]
		local cAfter = statsSnapshot()
		assert(cc2.flags == RELIABLE_TRACKED_FLAG, `chat prefix={#prefix} flags {string.format("%04x", cc2.flags)}`)
		assert(cAfter.raw - cBefore.raw == 1, `chat prefix={#prefix} did not stay raw`)
		assert(cAfter.transposed - cBefore.transposed == 0, `chat prefix={#prefix} wrongly transposed`)
		assert(Batcher.decodeClientReliablePayload(pc, cc1.bytes), "chat f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(pc, cc2.bytes), "chat f2 decode failed")
		local dm2 = decodeTextRows(cc2.bytes, pc, cc1.packetId)
		for r = 1, 32 do
			assert(dm2[r] == m2[r].msg, `chat prefix={#prefix} row {r} mismatch`)
		end
	end
end

-- [ Scenario 9: v0.7.0 XOR compat, width=1 no transpose, static skip transpose, 0x0FFF split, crafted headers ]

do
	-- v0.7.0 plain XOR (0xC001) and transposed XOR (0xE001) decode byte-exact
	local pCompat = { name = "v070_compat" }
	table.insert(currentPlayers, pCompat)
	local f1 = buildEvents(1, "transpose")
	local f2 = buildEvents(2, "transpose")
	for i = 1, EVENTS do
		EntityFrame:fireClient(pCompat, f1[i])
	end
	local cRaw1 = captures[flush()]
	for i = 1, EVENTS do
		EntityFrame:fireClient(pCompat, f2[i])
	end
	local cRaw2 = captures[flush()]

	-- Synthesize clean raw frame 1 and frame 2 buffers by decoding once into separate copies
	local raw1 = buffer.create(buffer.len(cRaw1.bytes))
	buffer.copy(raw1, 0, cRaw1.bytes, 0, buffer.len(cRaw1.bytes))
	assert(Batcher.decodeClientReliablePayload(pCompat, raw1), "compat raw1 decode failed")

	local raw2 = buffer.create(buffer.len(cRaw2.bytes))
	buffer.copy(raw2, 0, cRaw2.bytes, 0, buffer.len(cRaw2.bytes))
	assert(Batcher.decodeClientReliablePayload(pCompat, raw2), "compat raw2 decode failed")

	local bLen = buffer.len(raw1)
	local legacyPlain = buffer.create(bLen)
	buffer.writeu16(legacyPlain, 0, 0xC001)
	for off = 2, bLen - 1 do
		buffer.writeu8(legacyPlain, off, bit32.bxor(buffer.readu8(raw2, off), buffer.readu8(raw1, off)))
	end

	local legacyTransposed = buffer.create(bLen)
	buffer.writeu16(legacyTransposed, 0, 0xE001)
	for off = 2, 4 do
		buffer.writeu8(legacyTransposed, off, bit32.bxor(buffer.readu8(raw2, off), buffer.readu8(raw1, off)))
	end
	for col = 0, ENTITY_FIELDS - 1 do
		for row = 0, EVENTS - 1 do
			local srcOff = 5 + row * ENTITY_FIELDS + col
			buffer.writeu8(
				legacyTransposed,
				5 + col * EVENTS + row,
				bit32.bxor(buffer.readu8(raw2, srcOff), buffer.readu8(raw1, srcOff))
			)
		end
	end

	local pLeg1 = { name = "v070_plain" }
	local seed1 = buffer.create(bLen)
	buffer.copy(seed1, 0, cRaw1.bytes, 0, bLen)
	assert(Batcher.decodeClientReliablePayload(pLeg1, seed1), "legacy plain seed failed")
	assert(Batcher.decodeClientReliablePayload(pLeg1, legacyPlain), "legacy 0xC001 decode failed")
	assertSameEvents("v0.7.0 plain XOR roundtrip", legacyPlain, f2, cRaw1.packetId)

	local pLeg2 = { name = "v070_transposed" }
	local seed2 = buffer.create(bLen)
	buffer.copy(seed2, 0, cRaw1.bytes, 0, bLen)
	assert(Batcher.decodeClientReliablePayload(pLeg2, seed2), "legacy transposed seed failed")
	assert(Batcher.decodeClientReliablePayload(pLeg2, legacyTransposed), "legacy 0xE001 decode failed")
	assertSameEvents("v0.7.0 transposed XOR roundtrip", legacyTransposed, f2, cRaw1.packetId)

	-- width == 1 (600 rows x 1 B >= 512 B) chooses SUB without TRANSPOSED
	local SingleB = Packet.definePacket({
		name = "SingleB_S9",
		schema = { v = Types.u8 },
		reliable = true,
	})
	local pw = { name = "width1_s9" }
	table.insert(currentPlayers, pw)
	for i = 1, 600 do
		SingleB:fireClient(pw, { v = i % 256 })
	end
	local w1 = captures[flush()]
	local wBefore = statsSnapshot()
	for i = 1, 600 do
		SingleB:fireClient(pw, { v = (i + 3) % 256 })
	end
	local w2 = captures[flush()]
	local wAfter = statsSnapshot()
	assert(
		w2.flags == bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, RELIABLE_SUB_FLAG)),
		`width=1 flags {string.format("%04x", w2.flags)}`
	)
	assert(wAfter.transposed - wBefore.transposed == 0, "width=1 wrongly transposed")
	assert(Batcher.decodeClientReliablePayload(pw, w1.bytes), "width=1 f1 decode failed")
	assert(Batcher.decodeClientReliablePayload(pw, w2.bytes), "width=1 f2 decode failed")
	local gotW = {}
	Batcher.processBatch(w2.bytes, pw, function(_pid: number, b: buffer, off: number): number?
		table.insert(gotW, buffer.readu8(b, off))
		return 1
	end)
	assert(#gotW == 600 and gotW[1] == 4 and gotW[600] == (603 % 256), "width=1 decoded values mismatch")

	-- Identical static EntityFrame skips transpose for both debugGcEnabled false and true
	for _, dbg in { false, true } do
		local ps = { name = `static_skip_{dbg}` }
		table.insert(currentPlayers, ps)
		Batcher.setDebugGcEnabled(dbg)
		local sf = buildEvents(1, "transpose")
		for i = 1, EVENTS do
			EntityFrame:fireClient(ps, sf[i])
		end
		local sc1 = captures[flush()]
		local ssBefore = statsSnapshot()
		for i = 1, EVENTS do
			EntityFrame:fireClient(ps, sf[i])
		end
		local sc2 = captures[flush()]
		local ssAfter = statsSnapshot()
		Batcher.setDebugGcEnabled(false)
		assert(
			sc2.flags == bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, RELIABLE_SUB_FLAG)),
			`static entity (dbg={dbg}) flags {string.format("%04x", sc2.flags)}`
		)
		assert(ssAfter.transposed - ssBefore.transposed == 0, `static entity (dbg={dbg}) wrongly transposed`)
		assert(Batcher.decodeClientReliablePayload(ps, sc1.bytes), "static f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(ps, sc2.bytes), "static f2 decode failed")
		assertSameEvents(`static roundtrip dbg={dbg}`, sc2.bytes, sf, sc1.packetId)
	end

	-- 4,096 alternating top-level items split cleanly at 0x0FFF (4,095 + 1)
	local pMax = { name = "split_0fff" }
	table.insert(currentPlayers, pMax)
	local beforeMax = #captures
	local AltA = Packet.definePacket({ name = "AltA_S9", schema = { v = Types.u8 }, reliable = true })
	local AltB = Packet.definePacket({ name = "AltB_S9", schema = { v = Types.u8 }, reliable = true })
	for i = 1, 2048 do
		AltA:fireClient(pMax, { v = i % 256 })
		AltB:fireClient(pMax, { v = (i * 2) % 256 })
	end
	flush()
	assert(#captures - beforeMax == 2, `expected 2 batches for 4096 items, got {#captures - beforeMax}`)
	local cm1, cm2 = captures[beforeMax + 1], captures[beforeMax + 2]
	assert(cm1.count == 0x0FFF, `first split batch count {cm1.count}, expected 4095`)
	assert(cm2.count == 1, `second split batch count {cm2.count}, expected 1`)
	assert(Batcher.decodeClientReliablePayload(pMax, cm1.bytes), "0x0FFF batch 1 decode failed")
	assert(Batcher.decodeClientReliablePayload(pMax, cm2.bytes), "0x0FFF batch 2 decode failed")
	local totalDecoded = 0
	for _, cap in { cm1, cm2 } do
		Batcher.processBatch(cap.bytes, pMax, function(): number?
			totalDecoded += 1
			return 1
		end)
	end
	assert(totalDecoded == 4096, `0x0FFF total decoded {totalDecoded}, expected 4096`)

	-- Crafted headers: untracked+sub, tracked+no-delta+sub, wrong-len+sub
	local pCraft = { name = "crafted_s9" }
	local untrackedSub = buffer.create(4)
	buffer.writeu16(untrackedSub, 0, bit32.bor(RELIABLE_SUB_FLAG, 1))
	buffer.writeu8(untrackedSub, 2, 1)
	buffer.writeu8(untrackedSub, 3, 42)
	assert(Batcher.decodeClientReliablePayload(pCraft, untrackedSub) == true, "untracked+sub must pass through")
	assert(buffer.readu16(untrackedSub, 0) == bit32.bor(RELIABLE_SUB_FLAG, 1), "untracked+sub must not be rewritten")

	local keyframeSub = buffer.create(4)
	buffer.writeu16(keyframeSub, 0, bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_SUB_FLAG, 1)))
	buffer.writeu8(keyframeSub, 2, 1)
	buffer.writeu8(keyframeSub, 3, 77)
	assert(Batcher.decodeClientReliablePayload(pCraft, keyframeSub) == true, "tracked+no-delta+sub must store raw")
	assert(buffer.readu16(keyframeSub, 0) == 1 and buffer.readu8(keyframeSub, 3) == 77, "keyframe+sub header/body")

	local badLenSub = buffer.create(6)
	buffer.writeu16(
		badLenSub,
		0,
		bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, bit32.bor(RELIABLE_SUB_FLAG, 1)))
	)
	assert(Batcher.decodeClientReliablePayload(pCraft, badLenSub) == false, "wrong-len+sub must fail closed")
end

-- [ Scenario 10: same-length cross-shape transitions never corrupt or desync ]

do
	local Fix12S10 = Packet.definePacket({
		name = "Fix12S10",
		schema = {
			a = Types.u32,
			b = Types.u32,
			c = Types.u32,
		},
		reliable = true,
	})
	local Fix4S10 = Packet.definePacket({
		name = "Fix4S10",
		schema = { v = Types.u32 },
		reliable = true,
	})
	local VarU8S10 = Packet.definePacket({
		name = "VarU8S10",
		schema = { data = Types.array(Types.u8) },
		reliable = true,
	})
	local BoolS10 = Packet.definePacket({
		name = "BoolS10",
		schema = { flags = Types.array(Types.bool) },
		reliable = true,
	})
	local TextS10 = Packet.definePacket({
		name = "TextS10",
		schema = { msg = Types.string8 },
		reliable = true,
	})

	local PLAIN_SUB = bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, RELIABLE_SUB_FLAG))
	local TRANS_SUB = bit32.bor(PLAIN_SUB, RELIABLE_TRANSPOSED_FLAG)
	local PLAIN_XOR = bit32.bor(RELIABLE_TRACKED_FLAG, RELIABLE_DELTA_FLAG)
	local TRANS_XOR = bit32.bor(PLAIN_XOR, RELIABLE_TRANSPOSED_FLAG)

	-- 10a: Fixed general 100x6B -> 50x12B -> 50x12B (all len = 605)
	do
		local p = { name = "s10_fix_fix" }
		table.insert(currentPlayers, p)
		for i = 1, 100 do
			EntityFrame:fireClient(p, { id = i, x = i, y = i, z = i, orientation = i, animation = i })
		end
		local c1 = captures[flush()]
		assert(buffer.len(c1.bytes) == 605, `s10a f1 len {buffer.len(c1.bytes)}`)

		local expected2 = table.create(50)
		for i = 1, 50 do
			local row = { a = i * 10 + 1, b = i * 20 + 2, c = i * 30 + 3 }
			expected2[i] = row
			Fix12S10:fireClient(p, row)
		end
		local c2 = captures[flush()]
		assert(buffer.len(c2.bytes) == 605, `s10a f2 len {buffer.len(c2.bytes)}`)
		assert(c2.flags == PLAIN_SUB, `s10a f2 flags {string.format("%04x", c2.flags)}`)

		local expected3 = table.create(50)
		for i = 1, 50 do
			local row = { a = i * 10 + 2, b = i * 20 + 2, c = i * 30 + 4 }
			expected3[i] = row
			Fix12S10:fireClient(p, row)
		end
		local c3 = captures[flush()]
		assert(c3.flags == TRANS_SUB, `s10a f3 flags {string.format("%04x", c3.flags)}`)

		assert(Batcher.decodeClientReliablePayload(p, c1.bytes), "s10a f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(p, c2.bytes), "s10a f2 decode failed")
		local pid2 = buffer.readu8(c2.bytes, 3)
		local got2: { any } = {}
		Batcher.processBatch(c2.bytes, p, function(pid: number, b: buffer, off: number): number?
			assert(pid == pid2, "s10a f2 pid")
			table.insert(
				got2,
				{ a = buffer.readu32(b, off), b = buffer.readu32(b, off + 4), c = buffer.readu32(b, off + 8) }
			)
			return 12
		end)
		assert(#got2 == 50, "s10a f2 count")
		for i = 1, 50 do
			assert(
				got2[i].a == expected2[i].a and got2[i].b == expected2[i].b and got2[i].c == expected2[i].c,
				`s10a f2 row {i} mismatch`
			)
		end
		assert(Batcher.decodeClientReliablePayload(p, c3.bytes), "s10a f3 decode failed")
		local got3: { any } = {}
		Batcher.processBatch(c3.bytes, p, function(pid: number, b: buffer, off: number): number?
			assert(pid == pid2, "s10a f3 pid")
			table.insert(
				got3,
				{ a = buffer.readu32(b, off), b = buffer.readu32(b, off + 4), c = buffer.readu32(b, off + 8) }
			)
			return 12
		end)
		assert(#got3 == 50, "s10a f3 count")
		for i = 1, 50 do
			assert(
				got3[i].a == expected3[i].a and got3[i].b == expected3[i].b and got3[i].c == expected3[i].c,
				`s10a f3 row {i} mismatch`
			)
		end
	end

	-- 10b: Long-run offset=7 (256x4B) -> short-run offset=5 (171x6B) -> (171x6B) (all len = 1031)
	do
		local p = { name = "s10_long_short" }
		table.insert(currentPlayers, p)
		for i = 1, 256 do
			Fix4S10:fireClient(p, { v = i * 9 })
		end
		local c1 = captures[flush()]
		assert(buffer.len(c1.bytes) == 1031, `s10b f1 len {buffer.len(c1.bytes)}`)

		local expected2 = table.create(171)
		for i = 1, 171 do
			local row = {
				id = i % 256,
				x = (i * 3) % 256,
				y = (i * 5) % 256,
				z = (i * 7) % 256,
				orientation = i % 256,
				animation = (i + 1) % 256,
			}
			expected2[i] = row
			EntityFrame:fireClient(p, row)
		end
		local c2 = captures[flush()]
		assert(buffer.len(c2.bytes) == 1031, `s10b f2 len {buffer.len(c2.bytes)}`)
		assert(c2.flags == PLAIN_SUB, `s10b f2 flags {string.format("%04x", c2.flags)}`)

		local expected3 = table.create(171)
		for i = 1, 171 do
			local row = {
				id = i % 256,
				x = (i * 3 + 1) % 256,
				y = (i * 5) % 256,
				z = (i * 7 + 2) % 256,
				orientation = i % 256,
				animation = (i + 2) % 256,
			}
			expected3[i] = row
			EntityFrame:fireClient(p, row)
		end
		local c3 = captures[flush()]
		assert(c3.flags == TRANS_SUB, `s10b f3 flags {string.format("%04x", c3.flags)}`)

		assert(Batcher.decodeClientReliablePayload(p, c1.bytes), "s10b f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(p, c2.bytes), "s10b f2 decode failed")
		local pid2 = buffer.readu8(c2.bytes, 3)
		assertSameEvents("s10b f2", c2.bytes, expected2, pid2)
		assert(Batcher.decodeClientReliablePayload(p, c3.bytes), "s10b f3 decode failed")
		assertSameEvents("s10b f3", c3.bytes, expected3, pid2)
	end

	-- 10c: Multi-run (605B, itemCount=2) -> single-run 100x6B (605B) -> single-run 100x6B (605B)
	do
		local p = { name = "s10_multi_single" }
		table.insert(currentPlayers, p)
		for i = 1, 98 do
			EntityFrame:fireClient(p, { id = i, x = i, y = i, z = i, orientation = i, animation = i })
		end
		VarU8S10:fireClient(p, { data = table.create(7, 0x5A) })
		local c1 = captures[flush()]
		assert(buffer.len(c1.bytes) == 605 and c1.count == 2, `s10c f1 len={buffer.len(c1.bytes)} count={c1.count}`)

		local expected2 = table.create(100)
		local expected3 = table.create(100)
		for i = 1, 100 do
			expected2[i] = { id = i, x = i + 1, y = i, z = i, orientation = i, animation = i }
			expected3[i] = { id = i, x = i + 2, y = i, z = i, orientation = i, animation = i }
			EntityFrame:fireClient(p, expected2[i])
		end
		local c2 = captures[flush()]
		assert(buffer.len(c2.bytes) == 605, `s10c f2 len {buffer.len(c2.bytes)}`)
		assert(c2.flags == PLAIN_SUB, `s10c f2 flags {string.format("%04x", c2.flags)}`)

		for i = 1, 100 do
			EntityFrame:fireClient(p, expected3[i])
		end
		local c3 = captures[flush()]
		assert(c3.flags == TRANS_SUB, `s10c f3 flags {string.format("%04x", c3.flags)}`)

		assert(Batcher.decodeClientReliablePayload(p, c1.bytes), "s10c f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(p, c2.bytes), "s10c f2 decode failed")
		local pid2 = buffer.readu8(c2.bytes, 3)
		assertSameEvents("s10c f2", c2.bytes, expected2, pid2)
		assert(Batcher.decodeClientReliablePayload(p, c3.bytes), "s10c f3 decode failed")
		assertSameEvents("s10c f3", c3.bytes, expected3, pid2)
	end

	-- 10d: Variable VarU8 20x32B -> 40x16B -> 40x16B (all len = 645)
	do
		local p = { name = "s10_var_var" }
		table.insert(currentPlayers, p)
		for i = 1, 20 do
			VarU8S10:fireClient(p, { data = table.create(30, i) })
		end
		local c1 = captures[flush()]
		assert(buffer.len(c1.bytes) == 645, `s10d f1 len {buffer.len(c1.bytes)}`)

		for i = 1, 40 do
			VarU8S10:fireClient(p, { data = table.create(14, i) })
		end
		local c2 = captures[flush()]
		assert(buffer.len(c2.bytes) == 645, `s10d f2 len {buffer.len(c2.bytes)}`)
		assert(c2.flags == PLAIN_SUB, `s10d f2 flags {string.format("%04x", c2.flags)}`)

		for i = 1, 40 do
			VarU8S10:fireClient(p, { data = table.create(14, i + 1) })
		end
		local c3 = captures[flush()]
		assert(c3.flags == TRANS_SUB, `s10d f3 flags {string.format("%04x", c3.flags)}`)

		assert(Batcher.decodeClientReliablePayload(p, c1.bytes), "s10d f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(p, c2.bytes), "s10d f2 decode failed")
		local d2Count, d2First, d2Last = 0, 0, 0
		Batcher.processBatch(c2.bytes, p, function(_pid: number, b: buffer, off: number): number?
			local len = buffer.readu16(b, off)
			assert(len == 14, `s10d f2 element len {len}`)
			d2Count += 1
			if d2Count == 1 then
				d2First = buffer.readu8(b, off + 2)
			elseif d2Count == 40 then
				d2Last = buffer.readu8(b, off + 2)
			end
			return 2 + len
		end)
		assert(d2Count == 40 and d2First == 1 and d2Last == 40, "s10d f2 decoded mismatch")

		assert(Batcher.decodeClientReliablePayload(p, c3.bytes), "s10d f3 decode failed")
		local d3Count, d3First, d3Last = 0, 0, 0
		Batcher.processBatch(c3.bytes, p, function(_pid: number, b: buffer, off: number): number?
			local len = buffer.readu16(b, off)
			assert(len == 14, `s10d f3 element len {len}`)
			d3Count += 1
			if d3Count == 1 then
				d3First = buffer.readu8(b, off + 2)
			elseif d3Count == 40 then
				d3Last = buffer.readu8(b, off + 2)
			end
			return 2 + len
		end)
		assert(d3Count == 40 and d3First == 2 and d3Last == 41, "s10d f3 decoded mismatch")
	end

	-- 10e: Bitpacked BoolS10 40x15B (100 bools) -> 60x10B (60 bools) -> 60x10B (all len = 605)
	do
		local p = { name = "s10_bool_bool" }
		table.insert(currentPlayers, p)
		for r = 1, 40 do
			local arr = table.create(100, false)
			arr[(r % 100) + 1] = true
			BoolS10:fireClient(p, { flags = arr })
		end
		local c1 = captures[flush()]
		assert(buffer.len(c1.bytes) == 605, `s10e f1 len {buffer.len(c1.bytes)}`)

		local exp2 = table.create(60)
		local exp3 = table.create(60)
		for r = 1, 60 do
			local a2 = table.create(60, false)
			local a3 = table.create(60, false)
			a2[r] = true
			a3[r] = true
			if r % 10 == 0 then
				a3[(r % 60) + 1] = true
			end
			exp2[r] = a2
			exp3[r] = a3
			BoolS10:fireClient(p, { flags = a2 })
		end
		local c2 = captures[flush()]
		assert(buffer.len(c2.bytes) == 605, `s10e f2 len {buffer.len(c2.bytes)}`)
		assert(c2.flags == PLAIN_XOR, `s10e f2 flags {string.format("%04x", c2.flags)}`)

		for r = 1, 60 do
			BoolS10:fireClient(p, { flags = exp3[r] })
		end
		local c3 = captures[flush()]
		assert(c3.flags == TRANS_XOR, `s10e f3 flags {string.format("%04x", c3.flags)}`)

		assert(Batcher.decodeClientReliablePayload(p, c1.bytes), "s10e f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(p, c2.bytes), "s10e f2 decode failed")
		assert(Batcher.decodeClientReliablePayload(p, c3.bytes), "s10e f3 decode failed")
		local count2 = 0
		Batcher.processBatch(c2.bytes, p, function(_pid: number, b: buffer, off: number): number?
			local cnt = buffer.readu16(b, off)
			assert(cnt == 60, `s10e f2 bool count {cnt}`)
			count2 += 1
			for i = 1, cnt do
				local byte = buffer.readu8(b, off + 2 + (i - 1) // 8)
				local gotBit = bit32.band(bit32.rshift(byte, (i - 1) % 8), 1) == 1
				assert(gotBit == exp2[count2][i], `s10e f2 bit mismatch row={count2} i={i}`)
			end
			return 2 + math.ceil(cnt / 8)
		end)
		assert(count2 == 60, `s10e f2 rows {count2}`)
		local count3 = 0
		Batcher.processBatch(c3.bytes, p, function(_pid: number, b: buffer, off: number): number?
			local cnt = buffer.readu16(b, off)
			assert(cnt == 60, `s10e f3 bool count {cnt}`)
			count3 += 1
			for i = 1, cnt do
				local byte = buffer.readu8(b, off + 2 + (i - 1) // 8)
				local gotBit = bit32.band(bit32.rshift(byte, (i - 1) % 8), 1) == 1
				assert(gotBit == exp3[count3][i], `s10e f3 bit mismatch row={count3} i={i}`)
			end
			return 2 + math.ceil(cnt / 8)
		end)
		assert(count3 == 60, `s10e f3 rows {count3}`)
	end

	-- 10f: Structured text 20x40B -> 40x20B -> 40x20B (all len = 805)
	do
		local p = { name = "s10_text_text" }
		table.insert(currentPlayers, p)
		for r = 1, 20 do
			TextS10:fireClient(p, { msg = string.format("Item_%02d_StaticTemplatePayload_000000001", r) })
		end
		local c1 = captures[flush()]
		assert(buffer.len(c1.bytes) == 805, `s10f f1 len {buffer.len(c1.bytes)}`)

		local exp2 = table.create(40)
		local exp3 = table.create(40)
		for r = 1, 40 do
			exp2[r] = string.format("User%06d: %03d HP!", 200000 + r * 7, 10 + r)
			exp3[r] = string.format("User%06d: %03d HP!", 200000 + r * 7, 11 + r)
			TextS10:fireClient(p, { msg = exp2[r] })
		end
		local c2 = captures[flush()]
		assert(buffer.len(c2.bytes) == 805, `s10f f2 len {buffer.len(c2.bytes)}`)
		assert(c2.flags == RELIABLE_TRACKED_FLAG, `s10f f2 flags {string.format("%04x", c2.flags)}`)

		for r = 1, 40 do
			TextS10:fireClient(p, { msg = exp3[r] })
		end
		local c3 = captures[flush()]
		assert(c3.flags == TRANS_SUB, `s10f f3 flags {string.format("%04x", c3.flags)}`)

		assert(Batcher.decodeClientReliablePayload(p, c1.bytes), "s10f f1 decode failed")
		assert(Batcher.decodeClientReliablePayload(p, c2.bytes), "s10f f2 decode failed")
		local got2: { string } = {}
		Batcher.processBatch(c2.bytes, p, function(_pid: number, b: buffer, off: number): number?
			local len = buffer.readu8(b, off)
			table.insert(got2, buffer.readstring(b, off + 1, len))
			return 1 + len
		end)
		assert(#got2 == 40, `s10f f2 rows {#got2}`)
		for r = 1, 40 do
			assert(got2[r] == exp2[r], `s10f f2 row {r} mismatch`)
		end

		assert(Batcher.decodeClientReliablePayload(p, c3.bytes), "s10f f3 decode failed")
		local got3: { string } = {}
		Batcher.processBatch(c3.bytes, p, function(_pid: number, b: buffer, off: number): number?
			local len = buffer.readu8(b, off)
			table.insert(got3, buffer.readstring(b, off + 1, len))
			return 1 + len
		end)
		assert(#got3 == 40, `s10f f3 rows {#got3}`)
		for r = 1, 40 do
			assert(got3[r] == exp3[r], `s10f f3 row {r} mismatch`)
		end
	end
end

-- Scenario 11: Fused 4x4 sub+transpose and untranspose+add/xor parity (debugGc off vs on)
do
	local TRANS_SUB = bit32.bor(
		RELIABLE_TRACKED_FLAG,
		bit32.bor(RELIABLE_DELTA_FLAG, bit32.bor(RELIABLE_SUB_FLAG, RELIABLE_TRANSPOSED_FLAG))
	)
	local TRANS_XOR = bit32.bor(RELIABLE_TRACKED_FLAG, bit32.bor(RELIABLE_DELTA_FLAG, RELIABLE_TRANSPOSED_FLAG))

	local function cloneBuffer(src: buffer): buffer
		local copy = buffer.create(buffer.len(src))
		buffer.copy(copy, 0, src, 0, buffer.len(src))
		return copy
	end

	local function makeRawSchema(len: number)
		return {
			raw = {
				read = function(b: buffer, c: number)
					return buffer.readstring(b, c, len)
				end,
				write = function(b: buffer, c: number, v: string)
					buffer.writestring(b, c, v, len)
				end,
				size = len,
				getSize = function()
					return len
				end,
				isFixed = true,
			} :: any,
		}
	end

	local function buffersEqual(a: buffer, b: buffer): boolean
		if buffer.len(a) ~= buffer.len(b) then
			return false
		end
		for i = 0, buffer.len(a) - 1 do
			if buffer.readu8(a, i) ~= buffer.readu8(b, i) then
				return false
			end
		end
		return true
	end

	-- 11a: Prime rows/cols (17x31=527 and 19x29=551) so both tail-row and tail-col loops run
	for _, shape in { { rows = 17, width = 31 }, { rows = 19, width = 29 } } do
		local pkt = Packet.definePacket({
			name = `FusedOdd_{shape.rows}x{shape.width}`,
			schema = makeRawSchema(shape.width),
			reliable = true,
		})

		local function runMode(gcOn: boolean)
			Batcher.setDebugGcEnabled(gcOn)
			Batcher.resetDebugStats()
			local p = { name = `fused_{shape.rows}_{shape.width}_{gcOn}` }
			table.insert(currentPlayers, p)
			local frames = {}
			for f = 1, 3 do
				local rows = table.create(shape.rows)
				for r = 1, shape.rows do
					local bytes = table.create(shape.width)
					for c = 1, shape.width do
						bytes[c] = string.char((r * 13 + c * 7 + f * 3) % 256)
					end
					rows[r] = table.concat(bytes)
				end
				frames[f] = rows
			end
			-- Frame 3 identical to Frame 2 to verify static all-zero clears TRANSPOSED flag
			frames[4] = frames[3]

			local caps = {}
			for f = 1, 4 do
				for r = 1, shape.rows do
					pkt:fireClient(p, { raw = frames[f][r] })
				end
				caps[f] = captures[flush()]
			end

			local decodedCaps = {}
			for f = 1, 4 do
				decodedCaps[f] = cloneBuffer(caps[f].bytes)
				assert(Batcher.decodeClientReliablePayload(p, decodedCaps[f]), `fused f{f} decode failed`)
				local seen = {}
				Batcher.processBatch(decodedCaps[f], p, function(_pid: number, b: buffer, off: number): number?
					table.insert(seen, buffer.readstring(b, off, shape.width))
					return shape.width
				end)
				assert(#seen == shape.rows, `fused f{f} count {#seen} ~= {shape.rows}`)
				for r = 1, shape.rows do
					assert(seen[r] == frames[f][r], `fused f{f} row {r} mismatch`)
				end
			end
			Batcher.setDebugGcEnabled(true)
			return caps
		end

		local onCaps = runMode(true)
		local offCaps = runMode(false)
		for f = 1, 4 do
			assert(onCaps[f].flags == offCaps[f].flags, `fused flags drift f{f}`)
			assert(buffersEqual(onCaps[f].bytes, offCaps[f].bytes), `fused wire drift f{f}`)
		end
		-- Frame 2 & 3 transpose; Frame 4 (identical) stays non-transposed
		assert(offCaps[2].flags == TRANS_SUB, "fused odd f2 must transpose")
		assert(offCaps[3].flags == TRANS_SUB, "fused odd f3 must transpose")
		assert(
			bit32.band(offCaps[4].flags, RELIABLE_TRANSPOSED_FLAG) == 0,
			"static all-zero frame must keep TRANSPOSED flag off"
		)
	end

	-- 11b: Text transpose parity (debugGcEnabled false vs true)
	local TextFused = Packet.definePacket({
		name = "FusedText",
		schema = { msg = Types.string8 },
		reliable = true,
	})
	local function runText(gcOn: boolean)
		Batcher.setDebugGcEnabled(gcOn)
		local p = { name = `fused_text_{gcOn}` }
		table.insert(currentPlayers, p)
		local caps = {}
		local expected = {}
		for f = 1, 3 do
			local rows = table.create(25)
			for r = 1, 25 do
				rows[r] = string.format("Ent%06d: hp=%03d pos=%04d!", 100000 + r * 9, 100 + f, 2000 + r + f)
				TextFused:fireClient(p, { msg = rows[r] })
			end
			expected[f] = rows
			caps[f] = captures[flush()]
		end
		for f = 1, 3 do
			local dec = cloneBuffer(caps[f].bytes)
			assert(Batcher.decodeClientReliablePayload(p, dec), `fused text f{f} decode failed`)
			local got = {}
			Batcher.processBatch(dec, p, function(_pid: number, b: buffer, off: number): number?
				local len = buffer.readu8(b, off)
				table.insert(got, buffer.readstring(b, off + 1, len))
				return 1 + len
			end)
			assert(#got == 25, `fused text f{f} count {#got}`)
			for r = 1, 25 do
				assert(got[r] == expected[f][r], `fused text f{f} row {r} mismatch`)
			end
		end
		Batcher.setDebugGcEnabled(true)
		return caps
	end
	local tOn = runText(true)
	local tOff = runText(false)
	assert(tOff[2].flags == TRANS_SUB, "fused text f2 must transpose sub")
	assert(buffersEqual(tOn[2].bytes, tOff[2].bytes), "fused text f2 wire drift")
	assert(buffersEqual(tOn[3].bytes, tOff[3].bytes), "fused text f3 wire drift")

	-- 11c: Bitpacked XOR transpose parity (untransposeXorMatrixTo on odd 21x27)
	local BitFused = Packet.definePacket({
		name = "FusedBits",
		schema = { flags = Types.array(Types.bool) },
		reliable = true,
	})
	local function runBits(gcOn: boolean)
		Batcher.setDebugGcEnabled(gcOn)
		local p = { name = `fused_bits_{gcOn}` }
		table.insert(currentPlayers, p)
		local caps = {}
		local expected = {}
		for f = 1, 3 do
			local rows = table.create(21)
			for r = 1, 21 do
				local bits = table.create(200)
				for i = 1, 200 do
					bits[i] = (i == f + r)
				end
				rows[r] = bits
				BitFused:fireClient(p, { flags = bits })
			end
			expected[f] = rows
			caps[f] = captures[flush()]
		end
		for f = 1, 3 do
			local dec = cloneBuffer(caps[f].bytes)
			assert(Batcher.decodeClientReliablePayload(p, dec), `fused bits f{f} decode failed`)
			local idx = 0
			Batcher.processBatch(dec, p, function(_pid: number, b: buffer, off: number): number?
				idx += 1
				local cnt = buffer.readu16(b, off)
				assert(cnt == 200, "fused bits cnt mismatch")
				for i = 1, 200 do
					local byte = buffer.readu8(b, off + 2 + (i - 1) // 8)
					local gotBit = bit32.btest(byte, bit32.lshift(1, (i - 1) % 8))
					assert(gotBit == expected[f][idx][i], `fused bits f{f} r{idx} i{i} mismatch`)
				end
				return 2 + 25
			end)
			assert(idx == 21, `fused bits f{f} count {idx}`)
		end
		Batcher.setDebugGcEnabled(true)
		return caps
	end
	local bOn = runBits(true)
	local bOff = runBits(false)
	assert(bOff[2].flags == TRANS_XOR, "fused bits f2 must transpose xor")
	assert(buffersEqual(bOn[2].bytes, bOff[2].bytes), "fused bits f2 wire drift")
	assert(buffersEqual(bOn[3].bytes, bOff[3].bytes), "fused bits f3 wire drift")
end

print("batcher delta tests pass")
