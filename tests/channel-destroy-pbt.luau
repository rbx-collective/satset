-- stateful pbt for #55 (channel entity:destroy tombstones)
-- runs deterministic seeded ops against two isolated Channel.luau instances
-- pre-#57 scope: unreliable frames get dropped or duplicated, not replayed after destroy (#57 owns u16 ordering)

local fs = require("@lune/fs")
local process = require("@lune/process")

local rootEnv = getfenv(0) :: any
local channelPath = process.env.SATSET_CHANNEL_PATH or "src/Networking/Channel.luau"
local channelSrc = fs.readFile(channelPath)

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
local rng = makeRng(0xC0FFEE55)
local dropUnreliableRate = 35 -- percent

server.Channel.mount({
	sendChannel = function(reliable: boolean, payload: buffer)
		if reliable then
			table.insert(reliableQueue, payload)
		else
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

local relSrv = server.Channel.defineChannel({
	name = "PbtRel",
	schema = { hp = server.Types.u8 },
	unreliable = false,
	resyncInterval = 1e9,
})
local unrelSrv = server.Channel.defineChannel({
	name = "PbtUnrel",
	schema = { hp = server.Types.u8 },
	unreliable = true,
	resyncInterval = 1e9,
})

local relCli = client.Channel.defineChannel({
	name = "PbtRel",
	schema = { hp = client.Types.u8 },
	unreliable = false,
	resyncInterval = 1e9,
})
local unrelCli = client.Channel.defineChannel({
	name = "PbtUnrel",
	schema = { hp = client.Types.u8 },
	unreliable = true,
	resyncInterval = 1e9,
})

local cliReg = client.Channel._getRegistry()
local srvReg = server.Channel._getRegistry()
local knownRel: { [number]: boolean } = {}
local knownUnrel: { [number]: boolean } = {}
local relModel: { [number]: number } = {}
local unrelModel: { [number]: number } = {}
local relHandles: { [number]: any } = {}
local unrelHandles: { [number]: any } = {}
local staleHandles: { { handle: any, chId: number } } = {}

relCli:subscribe(function(id: number)
	knownRel[id] = true
end)
relCli:onRemoved(function(id: number)
	assert(knownRel[id], `rel onRemoved fired for unknown or duplicate entity {id}`)
	assert(cliReg[1].clientState[id] == nil, `rel clientState[{id}] still set during onRemoved`)
	knownRel[id] = nil
end)

unrelCli:subscribe(function(id: number)
	knownUnrel[id] = true
end)
unrelCli:onRemoved(function(id: number)
	assert(knownUnrel[id], `unrel onRemoved fired for unknown or duplicate entity {id}`)
	assert(cliReg[2].clientState[id] == nil, `unrel clientState[{id}] still set during onRemoved`)
	knownUnrel[id] = nil
end)

local function drainReliable()
	while #reliableQueue > 0 do
		local pkt = table.remove(reliableQueue, 1) :: buffer
		assert(clientReliableCb ~= nil, "missing reliable callback")
		clientReliableCb(pkt)
	end
end

local function checkFuzzMalformed()
	local badLens = { 0, 4, 8, 10, 12, 64 }
	local badLen = badLens[rng(#badLens)]
	local bad = buffer.create(badLen)
	if badLen >= 9 then
		buffer.writeu8(bad, 0, rng(2))
		buffer.writeu32(bad, 1, rng(12))
		buffer.writeu32(bad, 5, 0)
	end
	assert(clientReliableCb ~= nil, "missing reliable callback")
	clientReliableCb(bad)
end

local function checkQuiescentInvariants()
	-- destroyed entities must be gone from clientState on both lanes
	for id = 1, 12 do
		if relModel[id] == nil then
			assert(cliReg[1].clientState[id] == nil, `rel leak: clientState[{id}] survived destroy`)
			assert(not knownRel[id], `rel leak: knownRel[{id}] stayed true after destroy`)
		else
			local buf = cliReg[1].clientState[id]
			assert(buf ~= nil, `rel missing live entity {id} after reliable drain`)
			assert(buffer.readu8(buf, 0) == relModel[id], `rel hp mismatch for entity {id}`)
		end

		if unrelModel[id] == nil then
			assert(cliReg[2].clientState[id] == nil, `unrel leak: clientState[{id}] survived destroy`)
			assert(not knownUnrel[id], `unrel leak: knownUnrel[{id}] stayed true after destroy`)
		end
	end

	-- server registry matches model
	for id = 1, 12 do
		assert((srvReg[1].entities[id] ~= nil) == (relModel[id] ~= nil), `rel server mismatch {id}`)
		assert((srvReg[2].entities[id] ~= nil) == (unrelModel[id] ~= nil), `unrel server mismatch {id}`)
	end
end

local STEPS = 1000
for step = 1, STEPS do
	local action = rng(100)
	local isUnrel = rng(2) == 2
	local id = rng(12)
	local ch = if isUnrel then unrelSrv else relSrv
	local model = if isUnrel then unrelModel else relModel
	local handles = if isUnrel then unrelHandles else relHandles

	if action <= 28 then
		local hp = rng(255)
		local old = handles[id]
		if old then
			table.insert(staleHandles, { handle = old, chId = if isUnrel then 2 else 1 })
			if #staleHandles > 24 then
				table.remove(staleHandles, 1)
			end
		end
		handles[id] = ch:create(id, { hp = hp })
		model[id] = hp
	elseif action <= 52 then
		local h = handles[id]
		if h then
			local hp = rng(255)
			h:set("hp", hp)
			model[id] = hp
		end
	elseif action <= 70 then
		local h = handles[id]
		if h then
			h:destroy()
			table.insert(staleHandles, { handle = h, chId = if isUnrel then 2 else 1 })
			if #staleHandles > 24 then
				table.remove(staleHandles, 1)
			end
			handles[id] = nil
			model[id] = nil
		end
	elseif action <= 78 then
		-- dead and overwritten handles must stay no-ops
		if #staleHandles > 0 then
			local entry = staleHandles[rng(#staleHandles)]
			if rng(2) == 1 then
				entry.handle:destroy()
			else
				entry.handle:set("hp", rng(255))
			end
		end
	elseif action <= 92 then
		server.flush()
		if rng(100) <= 65 then
			drainReliable()
			checkQuiescentInvariants()
		end
	elseif action <= 97 then
		checkFuzzMalformed()
	else
		-- force keyframe resync and check full convergence
		clockRef.now += 1e9 + 1
		server.flush()
		drainReliable()
		checkQuiescentInvariants()
	end

	-- periodic drain checkpoint before final convergence check
	if step % 200 == 0 then
		server.flush()
		drainReliable()
		checkQuiescentInvariants()
	end
end

-- final drain and full convergence check
server.flush()
drainReliable()
checkQuiescentInvariants()

print(`channel destroy PBT passed ({STEPS} steps, 0 leaks, 0 invariant violations)`)
