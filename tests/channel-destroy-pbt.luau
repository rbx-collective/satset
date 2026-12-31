-- stateful pbt for #55 and #56 (destroy tombstones, batching, MTU splitting, no-op skip, atomic pass-1 decode)
-- runs deterministic seeded ops against two isolated Channel.luau instances
-- pre-#57 scope: unreliable frames get dropped or duplicated, not replayed after destroy (#57 owns u16 ordering)

local fs = require("@lune/fs")
local process = require("@lune/process")
local roblox = require("@lune/roblox")

local rootEnv = getfenv(0) :: any
local channelPath = process.env.SATSET_CHANNEL_PATH or "src/Networking/Channel.luau"
local channelSrc = fs.readFile(channelPath)

local SEED = 0xC0FFEE56
local STEPS = 1500
local ID_POOL = 45
local FULL_RECORD_SIZE = 28 -- 9 header + 19 state (u8 + f16 + f32 + Vector3)
local INVALID_MASK_BIT = 0x10 -- bit 4 does not exist in 4-field schema

local function loadChunk(path: string, env: any, chunkName: string)
	local src = fs.readFile(path)
	local fn, err = loadstring(src, chunkName)
	assert(fn, `failed to load {path}: {err}`)
	setfenv(fn :: any, env)
	return fn()
end

local function makeSide(isServer: boolean, clockRef: { now: number })
	local flushCallbacks: { () -> () } = {}
	local env: any = setmetatable({}, { __index = rootEnv })
	env.Vector3 = roblox.Vector3
	env.os = setmetatable({
		clock = function()
			return clockRef.now
		end,
	}, { __index = rootEnv.os })
	env.warn = function() end
	env.game = {
		GetService = function(_, name: string)
			assert(name == "RunService", `unexpected service {name}`)
			return {
				IsServer = function()
					return isServer
				end,
				IsClient = function()
					return not isServer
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

	local Sanitizer = loadChunk("src/Serialization/Sanitizer.luau", env, "Sanitizer")
	local serializationDir: any = { Sanitizer = { __module = Sanitizer } }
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
	env.script = scriptTree
	env.require = function(target: any)
		if typeof(target) == "table" and target.__module then
			return target.__module
		end
		error(`unexpected require: {tostring(target)}`, 2)
	end

	local Types = loadChunk("src/Types/init.luau", env, "Types")
	typesMod.__module = Types

	scriptTree.Parent = serializationDir
	local SchemaCompiler = loadChunk("src/Serialization/SchemaCompiler.luau", env, "SchemaCompiler")
	serializationDir.SchemaCompiler = { __module = SchemaCompiler }

	scriptTree.Parent = coreDir
	local CoreConnection = loadChunk("src/Core/Connection.luau", env, "Connection")
	coreDir.Connection = { __module = CoreConnection }

	scriptTree.Parent = networkingDir
	local fn, err = loadstring(channelSrc, if isServer then "ChannelServer" else "ChannelClient")
	assert(fn, `failed to load Channel: {err}`)
	setfenv(fn :: any, env)
	local Channel = fn()
	networkingDir.Channel = { __module = Channel }

	return {
		Channel = Channel,
		Types = Types,
		flush = function()
			for _, cb in flushCallbacks do
				cb()
			end
		end,
	}
end

local function makeRng(seed: number)
	local state = seed
	return function(maxVal: number): number
		state = bit32.band(state * 1664525 + 1013904223, 0xFFFFFFFF)
		return (state % maxVal) + 1
	end
end

local clockRef = { now = 100 }
local server = makeSide(true, clockRef)
local client = makeSide(false, clockRef)

local clientReliableCb: ((any) -> ())? = nil
local clientUnreliableCb: ((any) -> ())? = nil
client.Channel.mount({
	sendChannel = function() end,
	onChannel = function(reliable: boolean, cb: (any) -> ())
		if reliable then
			clientReliableCb = cb
		else
			clientUnreliableCb = cb
		end
		return { Disconnect = function() end }
	end,
})

local reliableQueue: { buffer } = {}
local rng = makeRng(SEED)
local dropUnreliableRate = 35 -- percent
local lastFlushRelSends = 0
local lastFlushUnrelSends = 0
local lastFlushBytes = 0
local maxUnrelChunkBytes = 0

local counts = {
	creates = 0,
	sets = 0,
	sameSets = 0,
	destroys = 0,
	staleOps = 0,
	flushes = 0,
	bursts = 0,
	fuzzMalformed = 0,
	resyncs = 0,
	multiChunkFlushes = 0,
}

server.Channel.mount({
	sendChannel = function(reliable: boolean, payload: buffer)
		local len = buffer.len(payload)
		lastFlushBytes += len
		if reliable then
			lastFlushRelSends += 1
			table.insert(reliableQueue, payload)
		else
			lastFlushUnrelSends += 1
			if len > maxUnrelChunkBytes then
				maxUnrelChunkBytes = len
			end
			assert(len <= 900, `[seed={SEED}] unreliable chunk exceeded 900 B MTU: {len}`)
			if rng(100) <= dropUnreliableRate then
				return
			end
			if clientUnreliableCb then
				clientUnreliableCb(payload)
				if rng(100) <= 10 then
					clientUnreliableCb(payload)
				end
			end
		end
	end,
	onChannel = function()
		return { Disconnect = function() end }
	end,
})

local function makeSchema(typesMod: any)
	return {
		hp = typesMod.u8,
		half = typesMod.f16,
		x = typesMod.f32,
		pos = typesMod.Vector3,
	}
end

local relSrv = server.Channel.defineChannel({
	name = "PbtRel",
	schema = makeSchema(server.Types),
	unreliable = false,
	resyncInterval = 1e9,
})
local unrelSrv = server.Channel.defineChannel({
	name = "PbtUnrel",
	schema = makeSchema(server.Types),
	unreliable = true,
	resyncInterval = 1e9,
})

local relCli = client.Channel.defineChannel({
	name = "PbtRel",
	schema = makeSchema(client.Types),
	unreliable = false,
	resyncInterval = 1e9,
})
local unrelCli = client.Channel.defineChannel({
	name = "PbtUnrel",
	schema = makeSchema(client.Types),
	unreliable = true,
	resyncInterval = 1e9,
})

type ModelState = {
	hp: number,
	half: number,
	x: number,
	pos: any,
}

local cliReg = client.Channel._getRegistry()
local srvReg = server.Channel._getRegistry()
local knownRel: { [number]: boolean } = {}
local knownUnrel: { [number]: boolean } = {}
local relModel: { [number]: ModelState } = {}
local unrelModel: { [number]: ModelState } = {}
local relHandles: { [number]: any } = {}
local unrelHandles: { [number]: any } = {}
local staleHandles: { { handle: any, chId: number } } = {}
local subCallbacks = 0
local remCallbacks = 0

local stateSize = srvReg[1].compiled.fixedSize :: number
local modelScratch = buffer.create(stateSize)

local function encodeModelState(chId: number, state: ModelState, out: buffer)
	local byName = srvReg[chId].compiled.fieldsByName
	byName.hp.type.write(out, byName.hp.offset, state.hp)
	byName.half.type.write(out, byName.half.offset, state.half)
	byName.x.type.write(out, byName.x.offset, state.x)
	byName.pos.type.write(out, byName.pos.offset, state.pos)
end

local function buffersMatch(a: buffer, b: buffer, size: number): boolean
	for i = 0, size - 1 do
		if buffer.readu8(a, i) ~= buffer.readu8(b, i) then
			return false
		end
	end
	return true
end

local function copyBuffer(src: buffer, size: number): buffer
	local out = buffer.create(size)
	buffer.copy(out, 0, src, 0, size)
	return out
end

relCli:subscribe(function(id: number)
	subCallbacks += 1
	knownRel[id] = true
end)
relCli:onRemoved(function(id: number)
	remCallbacks += 1
	assert(knownRel[id], `[seed={SEED}] rel onRemoved fired for unknown or duplicate entity {id}`)
	assert(cliReg[1].clientState[id] == nil, `[seed={SEED}] rel clientState[{id}] still set during onRemoved`)
	knownRel[id] = nil
end)

unrelCli:subscribe(function(id: number)
	subCallbacks += 1
	knownUnrel[id] = true
end)
unrelCli:onRemoved(function(id: number)
	remCallbacks += 1
	assert(knownUnrel[id], `[seed={SEED}] unrel onRemoved fired for unknown or duplicate entity {id}`)
	assert(cliReg[2].clientState[id] == nil, `[seed={SEED}] unrel clientState[{id}] still set during onRemoved`)
	knownUnrel[id] = nil
end)

local function flushChecked()
	lastFlushRelSends = 0
	lastFlushUnrelSends = 0
	lastFlushBytes = 0
	server.flush()
	assert(lastFlushRelSends <= 1, `[seed={SEED}] expected <= 1 reliable send per flush, got {lastFlushRelSends}`)
	if lastFlushUnrelSends > 1 then
		counts.multiChunkFlushes += 1
	end
end

local function drainReliable()
	while #reliableQueue > 0 do
		local pkt = table.remove(reliableQueue, 1) :: buffer
		assert(clientReliableCb ~= nil, "missing reliable callback")
		clientReliableCb(pkt)
	end
end

local function snapshotClientState(chId: number): { [number]: buffer }
	local snap: { [number]: buffer } = {}
	for id, buf in cliReg[chId].clientState do
		snap[id] = copyBuffer(buf, stateSize)
	end
	return snap
end

local function randomModel(): ModelState
	local half = if rng(4) == 1 then 1.0 else (rng(200) - 100) * 0.5
	return {
		hp = rng(255),
		half = half,
		x = (rng(2000) - 1000) * 0.25,
		pos = roblox.Vector3.new(rng(100) - 50, rng(100) - 50, rng(100) - 50),
	}
end

local function writeValidPrefix(bad: buffer, chId: number, targetId: number)
	buffer.writeu8(bad, 0, chId)
	buffer.writeu32(bad, 1, targetId)
	buffer.writeu32(bad, 5, 0xFFFFFFFF)
	local payload = buffer.create(stateSize)
	encodeModelState(chId, {
		hp = 250,
		half = 12.5,
		x = 99.5,
		pos = roblox.Vector3.new(7, 8, 9),
	}, payload)
	buffer.copy(bad, 9, payload, 0, stateSize)
end

local function checkFuzzMalformed()
	counts.fuzzMalformed += 1
	local mode = rng(4)
	assert(clientReliableCb ~= nil, "missing reliable callback")
	local subsBefore = subCallbacks
	local remsBefore = remCallbacks

	if mode == 1 then
		local badLens = { 0, 4, 8, 10, 12, 64 }
		local badLen = badLens[rng(#badLens)]
		local bad = buffer.create(badLen)
		if badLen >= 9 then
			buffer.writeu8(bad, 0, rng(2))
			buffer.writeu32(bad, 1, rng(ID_POOL))
			buffer.writeu32(bad, 5, 0)
		end
		clientReliableCb(bad)
	else
		-- corrupt multi-record batch: valid 28 B keyframe + bad tail must drop atomically
		local chId = rng(2)
		local targetId = rng(ID_POOL)
		local snapBefore = snapshotClientState(chId)
		local tailLen = if mode == 2 then 5 elseif mode == 3 then 9 else 1
		local bad = buffer.create(FULL_RECORD_SIZE + tailLen)
		writeValidPrefix(bad, chId, targetId)
		if mode == 3 then
			-- exact 9-byte bad-mask record (0 payload bytes, invalid bit 0x10)
			buffer.writeu8(bad, FULL_RECORD_SIZE, chId)
			buffer.writeu32(bad, FULL_RECORD_SIZE + 1, targetId)
			buffer.writeu32(bad, FULL_RECORD_SIZE + 5, INVALID_MASK_BIT)
		end
		clientReliableCb(bad)
		local snapAfter = snapshotClientState(chId)
		for id = 1, ID_POOL do
			local a = snapBefore[id]
			local b = snapAfter[id]
			if a == nil or b == nil then
				assert(a == b, `[seed={SEED}] corrupt batch mode={mode} mutated ch {chId} presence for entity {id}`)
			else
				assert(
					buffersMatch(a, b, stateSize),
					`[seed={SEED}] corrupt batch mode={mode} mutated ch {chId} entity {id}`
				)
			end
		end
	end

	assert(subCallbacks == subsBefore, `[seed={SEED}] corrupt batch mode={mode} fired subscribe`)
	assert(remCallbacks == remsBefore, `[seed={SEED}] corrupt batch mode={mode} fired onRemoved`)
end

local function checkQuiescentInvariants()
	-- destroyed entities must be gone from clientState on both lanes
	for id = 1, ID_POOL do
		if relModel[id] == nil then
			assert(cliReg[1].clientState[id] == nil, `[seed={SEED}] rel leak: clientState[{id}] survived destroy`)
			assert(not knownRel[id], `[seed={SEED}] rel leak: knownRel[{id}] stayed true after destroy`)
		else
			local buf = cliReg[1].clientState[id]
			assert(buf ~= nil, `[seed={SEED}] rel missing live entity {id} after reliable drain`)
			encodeModelState(1, relModel[id], modelScratch)
			assert(buffersMatch(buf, modelScratch, stateSize), `[seed={SEED}] rel state mismatch for entity {id}`)
		end

		if unrelModel[id] == nil then
			assert(cliReg[2].clientState[id] == nil, `[seed={SEED}] unrel leak: clientState[{id}] survived destroy`)
			assert(not knownUnrel[id], `[seed={SEED}] unrel leak: knownUnrel[{id}] stayed true after destroy`)
		end
	end

	-- server registry matches model
	for id = 1, ID_POOL do
		assert((srvReg[1].entities[id] ~= nil) == (relModel[id] ~= nil), `[seed={SEED}] rel server mismatch {id}`)
		assert((srvReg[2].entities[id] ~= nil) == (unrelModel[id] ~= nil), `[seed={SEED}] unrel server mismatch {id}`)
	end
end

local function runBurstUnreliable()
	counts.bursts += 1
	local burstCount = 36 + rng(ID_POOL - 36) -- 36..45 entities -> >= 1,008 B keyframes > 900 B MTU
	for id = 1, burstCount do
		local m = randomModel()
		local old = unrelHandles[id]
		if old then
			table.insert(staleHandles, { handle = old, chId = 2 })
			if #staleHandles > 32 then
				table.remove(staleHandles, 1)
			end
		end
		unrelHandles[id] = unrelSrv:create(id, m)
		unrelModel[id] = m
	end
	flushChecked()
end

for step = 1, STEPS do
	local action = rng(100)
	local isUnrel = rng(2) == 2
	local id = rng(ID_POOL)
	local ch = if isUnrel then unrelSrv else relSrv
	local model = if isUnrel then unrelModel else relModel
	local handles = if isUnrel then unrelHandles else relHandles

	if action <= 24 then
		counts.creates += 1
		local m = randomModel()
		local old = handles[id]
		if old then
			table.insert(staleHandles, { handle = old, chId = if isUnrel then 2 else 1 })
			if #staleHandles > 32 then
				table.remove(staleHandles, 1)
			end
		end
		handles[id] = ch:create(id, m)
		model[id] = m
	elseif action <= 46 then
		counts.sets += 1
		local h = handles[id]
		if h and model[id] then
			local m = model[id]
			local fieldPick = rng(4)
			if fieldPick == 1 then
				local hp = rng(255)
				h:set("hp", hp)
				m.hp = hp
			elseif fieldPick == 2 then
				local half = if rng(4) == 1 then 1.0 else (rng(200) - 100) * 0.5
				h:set("half", half)
				m.half = half
			elseif fieldPick == 3 then
				local x = (rng(2000) - 1000) * 0.25
				h:set("x", x)
				m.x = x
			else
				local pos = roblox.Vector3.new(rng(100) - 50, rng(100) - 50, rng(100) - 50)
				h:set("pos", pos)
				m.pos = pos
			end
		end
	elseif action <= 60 then
		counts.destroys += 1
		local h = handles[id]
		if h then
			h:destroy()
			table.insert(staleHandles, { handle = h, chId = if isUnrel then 2 else 1 })
			if #staleHandles > 32 then
				table.remove(staleHandles, 1)
			end
			handles[id] = nil
			model[id] = nil
		end
	elseif action <= 68 then
		counts.staleOps += 1
		-- dead and overwritten handles must stay no-ops
		if #staleHandles > 0 then
			local entry = staleHandles[rng(#staleHandles)]
			if rng(2) == 1 then
				entry.handle:destroy()
			else
				entry.handle:set("hp", rng(255))
			end
		end
	elseif action <= 76 then
		counts.sameSets += 1
		-- SetSameField across all 4 field types (including f16 1.0 -> 1.0001 tie) must emit 0 bytes
		flushChecked()
		local h = handles[id]
		local m = model[id]
		if h and m then
			h:set("hp", m.hp)
			h:set("half", if m.half == 1.0 then 1.0001 else m.half)
			h:set("x", m.x)
			h:set("pos", m.pos)
			flushChecked()
			assert(lastFlushBytes == 0, `[seed={SEED}] SetSameField emitted {lastFlushBytes} bytes on clean flush`)
		end
	elseif action <= 84 then
		counts.flushes += 1
		flushChecked()
		if rng(100) <= 65 then
			drainReliable()
			checkQuiescentInvariants()
		end
	elseif action <= 89 then
		runBurstUnreliable()
	elseif action <= 96 then
		checkFuzzMalformed()
	else
		counts.resyncs += 1
		clockRef.now += 1e9 + 1
		flushChecked()
		drainReliable()
		checkQuiescentInvariants()
	end

	if step % 250 == 0 then
		flushChecked()
		drainReliable()
		checkQuiescentInvariants()
	end
end

-- final drain and full convergence check
flushChecked()
drainReliable()
checkQuiescentInvariants()

for name, count in counts do
	assert(count > 0, `[seed={SEED}] command counter {name} stayed 0`)
end
assert(
	maxUnrelChunkBytes > 700 and maxUnrelChunkBytes <= 900,
	`[seed={SEED}] expected maxUnrelChunkBytes in (700, 900], got {maxUnrelChunkBytes}`
)

print(
	`channel destroy/batch PBT passed (seed={SEED}, steps={STEPS}, maxUnrel={maxUnrelChunkBytes}B, multiChunk={counts.multiChunkFlushes}, `
		.. `creates={counts.creates}, sets={counts.sets}, sameSets={counts.sameSets}, destroys={counts.destroys}, `
		.. `staleOps={counts.staleOps}, flushes={counts.flushes}, bursts={counts.bursts}, fuzz={counts.fuzzMalformed}, resyncs={counts.resyncs})`
)
