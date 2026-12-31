-- Stateful PBT for Batcher reliable delta encoding/decoding.
-- Covers general (SUB + transposed SUB), bitpacked (XOR + transposed XOR),
-- text (raw chat, XOR near-identical, transposed SUB structured), multi-run,
-- size transitions, debugGcEnabled toggles, and player disconnect/rejoin.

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

local RELIABLE_DELTA_FLAG = 0x8000
local RELIABLE_TRACKED_FLAG = 0x4000
local RELIABLE_TRANSPOSED_FLAG = 0x2000
local RELIABLE_SUB_FLAG = 0x1000
local RELIABLE_COUNT_MASK = 0x0FFF

local capturesByPlayer: { [any]: { buffer } } = {}

Bridge.sendToClient = function(_reliable: boolean, player: any, payload: buffer)
	local copy = buffer.create(buffer.len(payload))
	buffer.copy(copy, 0, payload, 0, buffer.len(payload))
	local list = capturesByPlayer[player]
	if not list then
		list = {}
		capturesByPlayer[player] = list
	end
	table.insert(list, copy)
end

Bridge.sendToAllClients = function() end

Batcher.init()

-- Deterministic LCG PRNG
local rngState = 0x5EED1234
local function nextU32(): number
	rngState = (rngState * 1664525 + 1013904223) % 4294967296
	return rngState
end

local function randRange(lo: number, hi: number): number
	return lo + (nextU32() % (hi - lo + 1))
end

local function cloneBuf(b: buffer): buffer
	local out = buffer.create(buffer.len(b))
	buffer.copy(out, 0, b, 0, buffer.len(b))
	return out
end

local function countEqualBytes(a: buffer, b: buffer): number
	local len = buffer.len(a)
	local z = 0
	for i = 2, len - 1 do
		if buffer.readu8(a, i) == buffer.readu8(b, i) then
			z += 1
		end
	end
	return z
end

-- Packets covering all three compression profiles and odd/even widths
local Fix1 = Packet.definePacket({ name = "PbtFix1", schema = { v = Types.u8 }, reliable = true })
local Ent6 = Packet.definePacket({
	name = "PbtEnt6",
	schema = {
		a = Types.u8,
		b = Types.u8,
		c = Types.u8,
		d = Types.u8,
		e = Types.u8,
		f = Types.u8,
	},
	reliable = true,
})
local Odd19 = Packet.definePacket({
	name = "PbtOdd19",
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
local VarU8 = Packet.definePacket({
	name = "PbtVarU8",
	schema = { data = Types.array(Types.u8) },
	reliable = true,
})
local Bool100 = Packet.definePacket({
	name = "PbtBool100",
	schema = { flags = Types.array(Types.bool) },
	reliable = true,
})
local TextStr = Packet.definePacket({
	name = "PbtTextStr",
	schema = { msg = Types.string8 },
	reliable = true,
})
local Fix12 = Packet.definePacket({
	name = "PbtFix12",
	schema = { a = Types.u32, b = Types.u32, c = Types.u32 },
	reliable = true,
})

local CHAT_WORDS = { "gg", "mid", "rush", "heal", "boss", "gold", "loot", "ping", "help", "hold", "push", "wait" }

local function makeRandomChat(rows: number, msgLen: number): { string }
	local out = table.create(rows)
	for r = 1, rows do
		local parts = {}
		local n = 0
		while n < msgLen do
			local w = CHAT_WORDS[randRange(1, #CHAT_WORDS)]
			table.insert(parts, w)
			n += #w + 1
		end
		local s = string.sub(table.concat(parts, " "), 1, msgLen)
		while #s < msgLen do
			s ..= "x"
		end
		out[r] = s
	end
	return out
end

local function makeStructuredText(rows: number, tick: number): { string }
	local out = table.create(rows)
	for r = 1, rows do
		out[r] = string.format("Player%05d: %03d HP", 10000 + r * 13, (tick + r) % 100)
	end
	return out
end

local function decodeRawEvents(raw: buffer): { { pid: number, bytes: string } }
	local items: { { pid: number, bytes: string } } = {}
	local hdr = buffer.readu16(raw, 0)
	assert(bit32.band(hdr, 0xF000) == 0, `decoded header still has flags {string.format("%04x", hdr)}`)
	Batcher.processBatch(raw, nil, function(pid: number, b: buffer, off: number): number?
		if pid == 1 then
			table.insert(items, { pid = pid, bytes = buffer.readstring(b, off, 1) })
			return 1
		elseif pid == 2 then
			table.insert(items, { pid = pid, bytes = buffer.readstring(b, off, 6) })
			return 6
		elseif pid == 3 then
			table.insert(items, { pid = pid, bytes = buffer.readstring(b, off, 19) })
			return 19
		elseif pid == 4 then
			local len = buffer.readu16(b, off)
			table.insert(items, { pid = pid, bytes = buffer.readstring(b, off, 2 + len) })
			return 2 + len
		elseif pid == 5 then
			local count = buffer.readu16(b, off)
			local nbytes = math.ceil(count / 8)
			table.insert(items, { pid = pid, bytes = buffer.readstring(b, off, 2 + nbytes) })
			return 2 + nbytes
		elseif pid == 6 then
			local len = buffer.readu8(b, off)
			table.insert(items, { pid = pid, bytes = buffer.readstring(b, off, 1 + len) })
			return 1 + len
		elseif pid == 7 then
			table.insert(items, { pid = pid, bytes = buffer.readstring(b, off, 12) })
			return 12
		end
		error(`unexpected pid {pid}`)
	end)
	return items
end

local function flushAll()
	for _, cb in flushCallbacks do
		cb()
	end
end

local players = {
	{ name = "pbt_a" },
	{ name = "pbt_b" },
	{ name = "pbt_c" },
}
for _, p in players do
	table.insert(currentPlayers, p)
end

type PeerState = {
	prevRaw: buffer?,
	lastMode: number?,
	lastRows: number?,
	lastEnt: { { [string]: number } }?,
	lastFix12: { { [string]: number } }?,
	lastOdd: { { [string]: number } }?,
	lastVar: { { number } }?,
	lastBool: { { boolean } }?,
	lastText: { string }?,
}

local peerStates: { [any]: PeerState } = {}
for _, p in players do
	peerStates[p] = {
		prevRaw = nil,
		lastMode = nil,
		lastRows = nil,
		lastEnt = nil,
		lastFix12 = nil,
		lastOdd = nil,
		lastVar = nil,
		lastBool = nil,
		lastText = nil,
	}
end

local FRAMES = 600
local totalDeltaFrames = 0
local totalSubFrames = 0
local totalXorFrames = 0
local totalRawChatFrames = 0
local totalTransposedSubFrames = 0
local sameLenShapeCollisions = 0

local function shapeSignature(b: buffer): string
	local count = bit32.band(buffer.readu16(b, 0), RELIABLE_COUNT_MASK)
	if count ~= 1 or buffer.len(b) < 5 or buffer.readu8(b, 2) ~= 0 then
		return `multi:{count}`
	end
	local pid = buffer.readu8(b, 3)
	if pid == 0 and buffer.len(b) >= 7 then
		return `long:{buffer.readu16(b, 5)}`
	end
	return `short:{buffer.readu8(b, 4)}`
end

Batcher.resetDebugStats()

for frame = 1, FRAMES do
	local p = players[randRange(1, #players)]
	local st = peerStates[p]

	if frame % 65 == 0 then
		Batcher.removePlayer(p)
		st.prevRaw = nil
		capturesByPlayer[p] = nil
	end

	local useDebug = (frame % 2) == 0
	Batcher.setDebugGcEnabled(useDebug)

	local keepShape = st.lastMode ~= nil and randRange(1, 10) <= 5
	local mode = if keepShape then st.lastMode :: number else randRange(1, 10)
	local reuseRows = keepShape and st.lastRows ~= nil
	local expectedPid = 0
	local expectedCount = 0
	local isBitpacked = false
	local isRandomChat = false
	local isMultiRun = false

	-- Build payloads and record expected raw bytes for exact verification
	local expectedPayloads: { string } = {}
	local function pushByte(v: number): string
		return string.char(bit32.band(v, 0xFF))
	end

	local usedRows = 0
	if mode == 1 then
		-- Fix1 width=1 (rows 1..40)
		local rows = if reuseRows then st.lastRows :: number else randRange(1, 40)
		usedRows = rows
		expectedPid = 1
		expectedCount = rows
		for r = 1, rows do
			local v = (frame * 3 + r) % 256
			Fix1:fireClient(p, { v = v })
			table.insert(expectedPayloads, pushByte(v))
		end
	elseif mode == 2 or mode == 3 then
		-- Ent6 100x6B = 605B (transposes AND collides with Fix12, Bool100, and multi-run 605B)
		local rows = 100
		usedRows = rows
		local op = randRange(1, 3)
		expectedPid = 2
		expectedCount = rows
		local list = table.create(rows)
		for r = 1, rows do
			local prev = st.lastEnt and st.lastEnt[r]
			local e
			if op == 1 and prev then
				e = prev
			elseif op == 2 and prev then
				e = {
					a = prev.a,
					b = (prev.b + 1) % 256,
					c = (prev.c + 2) % 256,
					d = prev.d,
					e = (prev.e + 255) % 256,
					f = (prev.f + 3) % 256,
				}
			else
				e = {
					a = randRange(0, 255),
					b = randRange(0, 255),
					c = randRange(0, 255),
					d = randRange(0, 255),
					e = randRange(0, 255),
					f = randRange(0, 255),
				}
			end
			list[r] = e
			Ent6:fireClient(p, e)
			-- Alphabetical schema order: a, b, c, d, e, f
			table.insert(expectedPayloads, string.char(e.a, e.b, e.c, e.d, e.e, e.f))
		end
		st.lastEnt = list
	elseif mode == 4 then
		-- Odd19 (19B odd width, rows 16..35)
		local rows = if reuseRows then st.lastRows :: number else randRange(16, 35)
		usedRows = rows
		expectedPid = 3
		expectedCount = rows
		local op = randRange(1, 3)
		local list = table.create(rows)
		for r = 1, rows do
			local prev = st.lastOdd and st.lastOdd[r]
			local row
			if op == 1 and prev then
				row = prev
			elseif op == 2 and prev then
				row = {
					a1 = (prev.a1 + 17) % 4294967296,
					a2 = prev.a2,
					a3 = (prev.a3 + 1) % 4294967296,
					a4 = prev.a4,
					b1 = (prev.b1 + 5) % 65536,
					c1 = (prev.c1 + 1) % 256,
				}
			else
				row = {
					a1 = nextU32(),
					a2 = nextU32(),
					a3 = nextU32(),
					a4 = nextU32(),
					b1 = randRange(0, 65535),
					c1 = randRange(0, 255),
				}
			end
			list[r] = row
			Odd19:fireClient(p, row)
			local tmp = buffer.create(19)
			buffer.writeu32(tmp, 0, row.a1)
			buffer.writeu32(tmp, 4, row.a2)
			buffer.writeu32(tmp, 8, row.a3)
			buffer.writeu32(tmp, 12, row.a4)
			buffer.writeu16(tmp, 16, row.b1)
			buffer.writeu8(tmp, 18, row.c1)
			table.insert(expectedPayloads, buffer.readstring(tmp, 0, 19))
		end
		st.lastOdd = list
	elseif mode == 5 then
		-- VarU8 (uniform length)
		local rows = 20
		usedRows = rows
		local elen = 32
		expectedPid = 4
		expectedCount = rows
		local list = table.create(rows)
		local op = randRange(1, 2)
		for r = 1, rows do
			local arr = table.create(elen)
			local prev = st.lastVar and st.lastVar[r]
			for i = 1, elen do
				if op == 1 and prev and #prev == elen then
					arr[i] = (prev[i] + (i % 3)) % 256
				else
					arr[i] = randRange(0, 255)
				end
			end
			list[r] = arr
			VarU8:fireClient(p, { data = arr })
			local tmp = buffer.create(2 + elen)
			buffer.writeu16(tmp, 0, elen)
			for i = 1, elen do
				buffer.writeu8(tmp, 1 + i, arr[i])
			end
			table.insert(expectedPayloads, buffer.readstring(tmp, 0, 2 + elen))
		end
		st.lastVar = list
	elseif mode == 6 then
		-- Bool100 40x15B = 605B (bitpacked profile: MUST stay XOR, never SUB; collides with 605B shapes)
		isBitpacked = true
		local rows = 40
		usedRows = rows
		local op = randRange(1, 3)
		expectedPid = 5
		expectedCount = rows
		local list = table.create(rows)
		for r = 1, rows do
			local prev = st.lastBool and st.lastBool[r]
			local arr = table.create(100)
			for i = 1, 100 do
				if op == 1 and prev then
					arr[i] = prev[i]
				elseif op == 2 and prev then
					arr[i] = if (i + frame + r) % 31 == 0 then not prev[i] else prev[i]
				else
					arr[i] = (nextU32() % 2) == 0
				end
			end
			list[r] = arr
			Bool100:fireClient(p, { flags = arr })
			local tmp = buffer.create(15)
			buffer.writeu16(tmp, 0, 100)
			for i = 1, 100 do
				if arr[i] then
					local bi = 2 + (i - 1) // 8
					buffer.writeu8(tmp, bi, bit32.bor(buffer.readu8(tmp, bi), bit32.lshift(1, (i - 1) % 8)))
				end
			end
			table.insert(expectedPayloads, buffer.readstring(tmp, 0, 15))
		end
		st.lastBool = list
	elseif mode == 7 then
		-- Fix12 50x12B = 605B (collides with Ent6 100x6B, Bool100 40x15B, and multi-run 605B)
		local rows = 50
		usedRows = rows
		expectedPid = 7
		expectedCount = rows
		local op = randRange(1, 2)
		local list = table.create(rows)
		for r = 1, rows do
			local prev = st.lastFix12 and st.lastFix12[r]
			local row
			if op == 1 and prev then
				row = {
					a = (prev.a + 1) % 4294967296,
					b = prev.b,
					c = (prev.c + 3) % 4294967296,
				}
			else
				row = { a = nextU32(), b = nextU32(), c = nextU32() }
			end
			list[r] = row
			Fix12:fireClient(p, row)
			local tmp = buffer.create(12)
			buffer.writeu32(tmp, 0, row.a)
			buffer.writeu32(tmp, 4, row.b)
			buffer.writeu32(tmp, 8, row.c)
			table.insert(expectedPayloads, buffer.readstring(tmp, 0, 12))
		end
		st.lastFix12 = list
	elseif mode == 8 then
		-- Structured ticking text (always 40 rows x 19 chars = 800 B >= 512 B)
		local rows = 40
		usedRows = rows
		expectedPid = 6
		expectedCount = rows
		local list = makeStructuredText(rows, frame)
		for r = 1, rows do
			TextStr:fireClient(p, { msg = list[r] })
			table.insert(expectedPayloads, string.char(#list[r]) .. list[r])
		end
		st.lastText = list
	elseif mode == 9 then
		-- Random English chat (32 rows x 40 chars) or 1-char edit / identical text
		local rows = 32
		usedRows = rows
		expectedPid = 6
		expectedCount = rows
		local op = randRange(1, 3)
		local list
		if op == 1 and st.lastText and #st.lastText == rows and #st.lastText[1] == 40 then
			list = st.lastText
		elseif op == 2 and st.lastText and #st.lastText == rows and #st.lastText[1] == 40 then
			list = table.clone(st.lastText)
			list[1] = (if string.sub(list[1], 1, 1) == "Z" then "Y" else "Z") .. string.sub(list[1], 2)
		else
			list = makeRandomChat(rows, 40)
			isRandomChat = true
		end
		for r = 1, rows do
			TextStr:fireClient(p, { msg = list[r] })
			table.insert(expectedPayloads, string.char(#list[r]) .. list[r])
		end
		st.lastText = list
	else
		-- Multi-run 605B (98xEnt6 + 1xVarU8(len=7)) collides with single-run 605B shapes
		isMultiRun = true
		usedRows = 99
		expectedCount = 99
		for r = 1, 98 do
			local e = {
				a = (frame + r) % 256,
				b = (frame * 2 + r) % 256,
				c = r % 256,
				d = (frame * 3 + r) % 256,
				e = (r * 5) % 256,
				f = (frame + r * 7) % 256,
			}
			Ent6:fireClient(p, e)
			table.insert(expectedPayloads, string.char(e.a, e.b, e.c, e.d, e.e, e.f))
		end
		local tail = table.create(7, frame % 256)
		VarU8:fireClient(p, { data = tail })
		local tmp = buffer.create(9)
		buffer.writeu16(tmp, 0, 7)
		for i = 1, 7 do
			buffer.writeu8(tmp, 1 + i, tail[i])
		end
		table.insert(expectedPayloads, buffer.readstring(tmp, 0, 9))
	end
	st.lastMode = mode
	st.lastRows = usedRows

	local before = Batcher.getDebugStats()
	local prevCapCount = if capturesByPlayer[p] then #capturesByPlayer[p] else 0
	flushAll()
	local after = Batcher.getDebugStats()
	Batcher.setDebugGcEnabled(false)

	local pCaps = capturesByPlayer[p]
	assert(pCaps and #pCaps == prevCapCount + 1, `frame {frame}: expected 1 batch`)
	local wire = pCaps[#pCaps]
	local hdr = buffer.readu16(wire, 0)
	local flags = bit32.band(hdr, 0xF000)
	local itemCount = bit32.band(hdr, RELIABLE_COUNT_MASK)
	assert(itemCount >= 1, `frame {frame}: empty header count`)

	local isTracked = bit32.band(flags, RELIABLE_TRACKED_FLAG) ~= 0
	local isDelta = bit32.band(flags, RELIABLE_DELTA_FLAG) ~= 0
	local isSub = bit32.band(flags, RELIABLE_SUB_FLAG) ~= 0
	local isTransposed = bit32.band(flags, RELIABLE_TRANSPOSED_FLAG) ~= 0

	assert(isTracked, `frame {frame}: direct reliable batch must be tracked`)
	if isBitpacked then
		assert(not isSub, `frame {frame}: bitpacked batch wrongly set RELIABLE_SUB_FLAG`)
	end
	if isMultiRun then
		assert(not isTransposed, `frame {frame}: multi-run batch wrongly transposed`)
	end

	local sameSize = st.prevRaw ~= nil and buffer.len(st.prevRaw) == buffer.len(wire)
	if isDelta then
		totalDeltaFrames += 1
		if isSub then
			totalSubFrames += 1
			if isTransposed then
				totalTransposedSubFrames += 1
			end
		else
			totalXorFrames += 1
		end
	end

	assert(
		after.deltaEncoded == after.deltaXorChosen + after.deltaSubChosen,
		`frame {frame}: deltaEncoded != xor + sub`
	)

	-- Decode wire bytes and verify exact payload equality for every event
	local decoded = cloneBuf(wire)
	assert(Batcher.decodeClientReliablePayload(p, decoded) == true, `frame {frame}: decode rejected`)

	if isRandomChat and sameSize then
		local exactZeros = countEqualBytes(decoded, st.prevRaw :: buffer)
		if exactZeros < math.floor((buffer.len(decoded) - 2) * 0.975) then
			assert(flags == RELIABLE_TRACKED_FLAG, `frame {frame}: random chat flags {string.format("%04x", flags)}`)
			totalRawChatFrames += 1
		end
	end

	local shapeMismatch = sameSize and shapeSignature(decoded) ~= shapeSignature(st.prevRaw :: buffer)
	if shapeMismatch then
		sameLenShapeCollisions += 1
		assert(not isTransposed, `frame {frame}: same-length cross-shape transition must not transpose`)
	end

	if useDebug and sameSize then
		local exactZeros = countEqualBytes(decoded, st.prevRaw :: buffer)
		local recordedZeros = after.deltaZeroBytes - before.deltaZeroBytes
		assert(
			recordedZeros == exactZeros,
			`frame {frame}: deltaZeroBytes mismatch got={recordedZeros} expected={exactZeros} flags={string.format(
				"%04x",
				flags
			)}`
		)
	end

	local items = decodeRawEvents(decoded)
	assert(#items == expectedCount, `frame {frame}: decoded {#items} items, expected {expectedCount}`)
	for idx = 1, expectedCount do
		if not isMultiRun then
			assert(items[idx].pid == expectedPid, `frame {frame}: item {idx} pid mismatch`)
		end
		assert(items[idx].bytes == expectedPayloads[idx], `frame {frame}: item {idx} bytes drifted (mode={mode})`)
	end

	st.prevRaw = decoded
end

assert(totalDeltaFrames >= 100, `expected >= 100 delta frames, got {totalDeltaFrames}`)
assert(totalSubFrames >= 25, `expected >= 25 sub frames, got {totalSubFrames}`)
assert(totalTransposedSubFrames >= 20, `expected >= 20 transposed sub frames, got {totalTransposedSubFrames}`)
assert(totalXorFrames >= 10, `expected >= 10 xor frames, got {totalXorFrames}`)
assert(totalRawChatFrames >= 5, `expected >= 5 raw random-chat frames, got {totalRawChatFrames}`)
assert(sameLenShapeCollisions >= 5, `expected >= 5 same-length shape collisions, got {sameLenShapeCollisions}`)

print(
	`batcher delta PBT pass ({FRAMES} frames, delta={totalDeltaFrames}, sub={totalSubFrames}, transSub={totalTransposedSubFrames}, xor={totalXorFrames}, rawChat={totalRawChatFrames}, shapeCollisions={sameLenShapeCollisions})`
)
