-- Stateful PBT for #58: Channel Group and per-player visibility scoping.
-- Runs 1,500+ deterministic ops across 1 server and 3 clients with 2 recreatable
-- groups, global/group/player/none scopes, unreliable delayed replays, same-frame
-- churn, Group:destroy, PlayerRemoving, and late syncPlayer hydration.

local fs = require("@lune/fs")
local process = require("@lune/process")
local roblox = require("@lune/roblox")

roblox.implementMethod("Players", "GetPlayers", function(self)
	return self:GetChildren()
end)

local rootEnv = getfenv(0) :: any
local channelPath = process.env.SATSET_CHANNEL_PATH or "src/Networking/Channel.luau"
local groupPath = process.env.SATSET_GROUP_PATH or "src/Networking/Group.luau"
local channelSrc = fs.readFile(channelPath)
local groupSrc = fs.readFile(groupPath)

local SEED = 0x58BADC0DE
local STEPS = 1600
local ID_POOL = 18
local MAX_REPLAY_RING = 30

local function loadSrc(src: string, env: any, chunkName: string)
	local fn, err = loadstring(src, chunkName)
	assert(fn, `failed to load {chunkName}: {err}`)
	setfenv(fn :: any, env)
	return fn()
end

local function loadChunk(path: string, env: any, chunkName: string)
	return loadSrc(fs.readFile(path), env, chunkName)
end

local function makeSide(isServer: boolean, playersService: any, clockRef: { now: number })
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
			if name == "RunService" then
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
			elseif name == "Players" then
				return playersService
			end
			error(`unexpected service {name}`)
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
	local Group = loadSrc(groupSrc, env, if isServer then "GroupServer" else "GroupClient")
	networkingDir.Group = { __module = Group }

	local Channel = loadSrc(channelSrc, env, if isServer then "ChannelServer" else "ChannelClient")
	networkingDir.Channel = { __module = Channel }

	return {
		Channel = Channel,
		Group = Group,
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

local rng = makeRng(SEED)
local playersService = roblox.Instance.new("Players")
local clockRef = { now = 10 }
local server = makeSide(true, playersService, clockRef)

local clientNames = { "alice", "bob", "charlie" }
type ClientRec = {
	name: string,
	player: any,
	side: any,
	connected: boolean,
	hydrated: boolean,
	state: { [number]: { [number]: { hp: number, pos: number } } }, -- [chIdx][id]
	replayRing: { buffer },
}
local clients: { ClientRec } = {}

local function makeClientRec(idx: number): ClientRec
	local p = roblox.Instance.new("Player")
	p.Name = clientNames[idx]
	p.Parent = playersService
	local side = makeSide(false, playersService, clockRef)
	local rec: ClientRec = {
		name = clientNames[idx],
		player = p,
		side = side,
		connected = true,
		hydrated = true,
		state = { {}, {} },
		replayRing = {},
	}
	return rec
end

for i = 1, 3 do
	clients[i] = makeClientRec(i)
end

local function cloneBuf(b: buffer): buffer
	local n = buffer.len(b)
	local out = buffer.create(n)
	buffer.copy(out, 0, b, 0, n)
	return out
end

local function pushReplay(rec: ClientRec, b: buffer)
	table.insert(rec.replayRing, cloneBuf(b))
	if #rec.replayRing > MAX_REPLAY_RING then
		table.remove(rec.replayRing, 1)
	end
end

local function deliver(rec: ClientRec, reliable: boolean, payload: buffer)
	if not rec.connected or not rec.hydrated then
		return
	end
	if not reliable then
		pushReplay(rec, payload)
	end
	rec.side.Channel._applyUpdate(payload)
end

local serverReadyCb: ((player: any) -> ())? = nil
server.Channel.mount({
	sendChannel = function(reliable, payload)
		for i = 1, 3 do
			deliver(clients[i], reliable, payload)
		end
	end,
	onChannel = function()
		return { Disconnect = function() end }
	end,
	sendChannelToClient = function(reliable, player, payload)
		for i = 1, 3 do
			if clients[i].player == player then
				deliver(clients[i], reliable, payload)
				return
			end
		end
	end,
	onChannelReady = function(cb)
		serverReadyCb = cb
		return { Disconnect = function() end }
	end,
})

local schema = {
	hp = server.Types.u8,
	pos = server.Types.u16,
}
local sChs = {
	server.Channel.defineChannel({
		name = "VisRel",
		schema = schema,
		unreliable = false,
		resyncInterval = math.huge,
	}),
	server.Channel.defineChannel({
		name = "VisUnrel",
		schema = schema,
		unreliable = true,
		resyncInterval = math.huge,
	}),
}

local function attachClientChannels(rec: ClientRec)
	for chIdx = 1, 2 do
		local cCh = rec.side.Channel.defineChannel({
			name = if chIdx == 1 then "VisRel" else "VisUnrel",
			schema = schema,
			unreliable = chIdx == 2,
			resyncInterval = math.huge,
		})
		rec.state[chIdx] = {}
		cCh:subscribe(function(id, st)
			rec.state[chIdx][id] = { hp = st.hp, pos = st.pos }
		end)
		cCh:onRemoved(function(id)
			rec.state[chIdx][id] = nil
		end)
	end
end

for i = 1, 3 do
	attachClientChannels(clients[i])
	if serverReadyCb then
		serverReadyCb(clients[i].player)
	end
end

type GroupRec = {
	name: string,
	group: any?,
	alive: boolean,
	members: { [number]: boolean },
}
local groups: { GroupRec } = {
	{ name = "Alpha", group = server.Group.defineGroup("Alpha"), alive = true, members = {} },
	{ name = "Beta", group = server.Group.defineGroup("Beta"), alive = true, members = {} },
}

type OracleEntity = {
	handle: any,
	hp: number,
	pos: number,
	targetKind: "global" | "group" | "player" | "none",
	targetGroupIdx: number?,
	targetClientIdx: number?,
}
local oracle: { [number]: { [number]: OracleEntity } } = { {}, {} }

local stats = {
	creates = 0,
	sets = 0,
	destroys = 0,
	retargets = 0,
	groupAdds = 0,
	groupRemoves = 0,
	groupDestroys = 0,
	groupRebuilds = 0,
	replays = 0,
	leaves = 0,
	rejoins = 0,
	flushes = 0,
}

local function pickLiveTarget(): (any, "global" | "group" | "player", number?, number?)
	local roll = rng(4)
	if roll == 1 then
		return nil, "global", nil, nil
	elseif roll == 2 then
		local gIdx = rng(2)
		if groups[gIdx].alive then
			return groups[gIdx].group, "group", gIdx, nil
		end
		return nil, "global", nil, nil
	else
		local cIdx = rng(3)
		if clients[cIdx].connected then
			return clients[cIdx].player, "player", nil, cIdx
		end
		return nil, "global", nil, nil
	end
end

local function isVisibleInOracle(ent: OracleEntity, cIdx: number): boolean
	if not clients[cIdx].connected then
		return false
	end
	if ent.targetKind == "global" then
		return true
	elseif ent.targetKind == "group" then
		local gIdx = ent.targetGroupIdx :: number
		local g = groups[gIdx]
		return g.alive and g.members[cIdx] == true
	elseif ent.targetKind == "player" then
		return ent.targetClientIdx == cIdx
	end
	return false
end

local function assertConvergence(step: number)
	for chIdx = 1, 2 do
		for cIdx = 1, 3 do
			local rec = clients[cIdx]
			if not rec.connected or not rec.hydrated then
				continue
			end
			for id = 1, ID_POOL do
				local ent = oracle[chIdx][id]
				local got = rec.state[chIdx][id]
				if ent ~= nil and isVisibleInOracle(ent, cIdx) then
					assert(
						got ~= nil and got.hp == ent.hp and got.pos == ent.pos,
						`step {step} ch={chIdx} client={rec.name} id={id} mismatch: expected ({ent.hp},{ent.pos}) got {if got
							then `({got.hp},{got.pos})`
							else "nil"}`
					)
				else
					if got ~= nil then
						error(
							`step {step} ch={chIdx} client={rec.name} id={id} leaked state: expected nil got ({got.hp},{got.pos})`
						)
					end
				end
			end
		end
	end
end

for step = 1, STEPS do
	local op = rng(100)
	if op <= 18 then
		local chIdx = rng(2)
		local id = rng(ID_POOL)
		local hp = rng(255)
		local pos = rng(60000)
		local target, kind, gIdx, cIdx = pickLiveTarget()
		local handle = sChs[chIdx]:create(id, { hp = hp, pos = pos }, target)
		oracle[chIdx][id] = {
			handle = handle,
			hp = hp,
			pos = pos,
			targetKind = kind,
			targetGroupIdx = gIdx,
			targetClientIdx = cIdx,
		}
		stats.creates += 1
	elseif op <= 36 then
		local chIdx = rng(2)
		local id = rng(ID_POOL)
		local ent = oracle[chIdx][id]
		if ent then
			local hp = rng(255)
			local pos = rng(60000)
			ent.hp = hp
			ent.pos = pos
			ent.handle:set("hp", hp)
			ent.handle:set("pos", pos)
			stats.sets += 1
		end
	elseif op <= 48 then
		local chIdx = rng(2)
		local id = rng(ID_POOL)
		local ent = oracle[chIdx][id]
		if ent then
			ent.handle:destroy()
			oracle[chIdx][id] = nil
			stats.destroys += 1
		end
	elseif op <= 60 then
		local chIdx = rng(2)
		local id = rng(ID_POOL)
		local ent = oracle[chIdx][id]
		if ent then
			local target, kind, gIdx, cIdx = pickLiveTarget()
			ent.handle:setAudience(target)
			ent.targetKind = kind
			ent.targetGroupIdx = gIdx
			ent.targetClientIdx = cIdx
			stats.retargets += 1
		end
	elseif op <= 70 then
		local gIdx = rng(2)
		local g = groups[gIdx]
		if g.alive then
			local cIdx = rng(3)
			if clients[cIdx].connected then
				g.group:add(clients[cIdx].player)
				g.members[cIdx] = true
				stats.groupAdds += 1
			end
		end
	elseif op <= 78 then
		local gIdx = rng(2)
		local g = groups[gIdx]
		if g.alive then
			local cIdx = rng(3)
			g.group:remove(clients[cIdx].player)
			g.members[cIdx] = nil
			stats.groupRemoves += 1
		end
	elseif op <= 81 then
		local gIdx = rng(2)
		local g = groups[gIdx]
		if g.alive then
			g.group:destroy()
			g.group = nil
			g.alive = false
			table.clear(g.members)
			for chIdx = 1, 2 do
				for _, ent in oracle[chIdx] do
					if ent.targetKind == "group" and ent.targetGroupIdx == gIdx then
						ent.targetKind = "none"
						ent.targetGroupIdx = nil
					end
				end
			end
			stats.groupDestroys += 1
		else
			g.group = server.Group.defineGroup(g.name)
			g.alive = true
			stats.groupRebuilds += 1
		end
	elseif op <= 86 then
		local cIdx = rng(3)
		local rec = clients[cIdx]
		if rec.connected and rec.hydrated and #rec.replayRing > 0 then
			local pick = rec.replayRing[rng(#rec.replayRing)]
			rec.side.Channel._applyUpdate(cloneBuf(pick))
			stats.replays += 1
		end
	elseif op <= 89 then
		-- disconnect or rejoin one client
		local cIdx = rng(3)
		local rec = clients[cIdx]
		if rec.connected then
			rec.connected = false
			rec.hydrated = false
			(rec.player :: any).Parent = nil
			server.Group._removePlayer(rec.player)
			server.Channel.removePlayer(rec.player)
			for gIdx = 1, 2 do
				groups[gIdx].members[cIdx] = nil
			end
			for chIdx = 1, 2 do
				for _, ent in oracle[chIdx] do
					if ent.targetKind == "player" and ent.targetClientIdx == cIdx then
						ent.targetClientIdx = nil
					end
				end
			end
			stats.leaves += 1
		else
			local fresh = makeClientRec(cIdx)
			fresh.hydrated = false
			clients[cIdx] = fresh
			attachClientChannels(fresh)
			stats.rejoins += 1
		end
	else
		server.flush()
		stats.flushes += 1
		for cIdx = 1, 3 do
			local rec = clients[cIdx]
			if rec.connected and not rec.hydrated then
				rec.hydrated = true
				if serverReadyCb then
					serverReadyCb(rec.player)
				end
			end
		end
		assertConvergence(step)
	end
end

-- final flush + hydrate everyone connected + assert full oracle equivalence
server.flush()
for cIdx = 1, 3 do
	local rec = clients[cIdx]
	if rec.connected and not rec.hydrated then
		rec.hydrated = true
		if serverReadyCb then
			serverReadyCb(rec.player)
		end
	end
end
assertConvergence(STEPS + 1)

print(
	`channel visibility PBT passed (seed={SEED}, steps={STEPS}, creates={stats.creates}, sets={stats.sets}, destroys={stats.destroys}, retargets={stats.retargets}, gAdd={stats.groupAdds}, gRem={stats.groupRemoves}, gDest={stats.groupDestroys}, gReb={stats.groupRebuilds}, replays={stats.replays}, leaves={stats.leaves}, rejoins={stats.rejoins}, flushes={stats.flushes})`
)
