-- Channel visibility scoping tests (#58): Group and per-player replication,
-- membership transitions, Group:destroy, PlayerRemoving, late-join filtering,
-- single-send batching, MTU splits, and fail-closed broadcast-only mounts.

local fs = require("@lune/fs")
local process = require("@lune/process")
local roblox = require("@lune/roblox")

roblox.implementMethod("Players", "GetPlayers", function(self)
	return self:GetChildren()
end)

local rootEnv = getfenv(0) :: any
local channelSrc = fs.readFile(process.env.SATSET_CHANNEL_PATH or "src/Networking/Channel.luau")
local groupSrc = fs.readFile(process.env.SATSET_GROUP_PATH or "src/Networking/Group.luau")

local function loadSrc(src: string, env: any, chunkName: string)
	local fn, err = loadstring(src, chunkName)
	assert(fn, `failed to load {chunkName}: {err}`)
	setfenv(fn :: any, env)
	return fn()
end

local function loadChunk(path: string, env: any, chunkName: string)
	return loadSrc(fs.readFile(path), env, chunkName)
end

local function makePlayersService()
	return roblox.Instance.new("Players")
end

local function makePlayer(playersService: any, name: string): Player
	local p = roblox.Instance.new("Player")
	p.Name = name
	p.Parent = playersService
	return p :: any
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
	local warns: { string } = {}
	env.warn = function(msg: any)
		table.insert(warns, tostring(msg))
	end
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
	local Group = loadSrc(groupSrc, env, "Group")
	networkingDir.Group = { __module = Group }

	local Channel = loadSrc(channelSrc, env, "Channel")
	networkingDir.Channel = { __module = Channel }

	return {
		Channel = Channel,
		Group = Group,
		Types = Types,
		warns = warns,
		flush = function()
			for _, cb in flushCallbacks do
				cb()
			end
		end,
	}
end

local MockTransport = require("./MockTransport")

local function createRig()
	local playersService = makePlayersService()
	local clockRef = { now = 100 }
	local network = MockTransport.new()
	local server = makeSide(true, playersService, clockRef)

	local broadcasts: { { reliable: boolean, payload: buffer } } = {}
	local targeted: { { reliable: boolean, player: any, payload: buffer } } = {}
	local rawServer = network:server():channelTransport()
	server.Channel.mount({
		sendChannel = function(reliable, payload)
			table.insert(broadcasts, { reliable = reliable, payload = payload })
			rawServer.sendChannel(reliable, payload)
		end,
		onChannel = rawServer.onChannel,
		sendChannelToClient = function(reliable, player, payload)
			table.insert(targeted, { reliable = reliable, player = player, payload = payload })
			rawServer.sendChannelToClient(reliable, player, payload)
		end,
		onChannelReady = rawServer.onChannelReady,
	})

	local function addClient(name: string)
		local player = makePlayer(playersService, name)
		local side = makeSide(false, playersService, clockRef)
		local handle = network:addClient(player)
		side.Channel.mount(handle:channelTransport())
		return {
			name = name,
			player = player,
			side = side,
			handle = handle,
			disconnect = function()
				(player :: any).Parent = nil
				network:removeClient(player)
				server.Group._removePlayer(player)
				server.Channel.removePlayer(player)
			end,
		}
	end

	return {
		playersService = playersService,
		clockRef = clockRef,
		network = network,
		server = server,
		broadcasts = broadcasts,
		targeted = targeted,
		addClient = addClient,
	}
end

local function trackChannel(side: any, name: string, schema: any, unreliable: boolean?)
	local ch = side.Channel.defineChannel({
		name = name,
		schema = schema,
		unreliable = unreliable,
		resyncInterval = math.huge,
	})
	local state: { [number]: { [string]: any } } = {}
	local removed: { number } = {}
	ch:subscribe(function(entityId, st)
		state[entityId] = st
	end)
	ch:onRemoved(function(entityId)
		state[entityId] = nil
		table.insert(removed, entityId)
	end)
	return {
		ch = ch,
		state = state,
		removed = removed,
	}
end

local function clearLogs(rig: any)
	table.clear(rig.broadcasts)
	table.clear(rig.targeted)
end

-- 1. Single-player scoping, isolation, updates, and destroy
do
	local rig = createRig()
	local alice = rig.addClient("alice")
	local bob = rig.addClient("bob")
	local schema = { hp = rig.server.Types.u8, shield = rig.server.Types.u8 }
	local sCh = rig.server.Channel.defineChannel({
		name = "Private",
		schema = schema,
		unreliable = true,
		resyncInterval = math.huge,
	})
	local aCh = trackChannel(alice.side, "Private", schema, true)
	local bCh = trackChannel(bob.side, "Private", schema, true)

	local ent = sCh:create(10, { hp = 90, shield = 40 }, alice.player)
	rig.server.flush()
	assert(#rig.broadcasts == 0, "player-scoped create broadcast to all")
	assert(
		#rig.targeted == 1 and rig.targeted[1].reliable == true and rig.targeted[1].player == alice.player,
		"player-scoped create did not target only alice reliably"
	)
	assert(
		aCh.state[10] ~= nil and aCh.state[10].hp == 90 and aCh.state[10].shield == 40,
		"alice did not receive player-scoped entity state"
	)
	assert(bCh.state[10] == nil, "bob saw alice private entity")

	clearLogs(rig)
	ent:set("hp", 75)
	rig.server.flush()
	assert(
		#rig.broadcasts == 0 and #rig.targeted == 1 and rig.targeted[1].reliable == false,
		"player-scoped delta did not use targeted unreliable send"
	)
	assert(aCh.state[10].hp == 75 and bCh.state[10] == nil, "player-scoped delta mismatch or leak")

	-- invalid targets fail atomically without overwriting live entity
	assert(not pcall(sCh.create, sCh, 10, { hp = 1, shield = 1 }, 123), "create accepted number target")
	assert(
		not pcall(sCh.create, sCh, 10, { hp = 1, shield = 1 }, roblox.Instance.new("Part")),
		"create accepted non-Player Instance target"
	)
	assert(
		not pcall(sCh.create, sCh, 10, { hp = 1, shield = 1 }, { alice.player, bob.player }),
		"create accepted array target"
	)
	assert(not pcall(ent.setAudience, ent, "bad"), "setAudience accepted string target")
	assert(
		not pcall(ent.setAudience, ent, roblox.Instance.new("Part")),
		"setAudience accepted non-Player Instance target"
	)
	assert(ent:get("hp") == 75, "failed create mutated existing entity")

	-- destroy sends reliable tombstone only to alice
	clearLogs(rig)
	ent:destroy()
	rig.server.flush()
	assert(
		#rig.broadcasts == 0 and #rig.targeted == 1 and rig.targeted[1].reliable == true,
		"player-scoped destroy did not send targeted reliable tombstone"
	)
	assert(
		rig.targeted[1].player == alice.player and aCh.state[10] == nil and #aCh.removed == 1,
		"alice did not remove destroyed private entity"
	)
	assert(#bCh.removed == 0, "bob received removal for alice private entity")
end

-- 2. Group-scoped channel default, add/update/remove/re-enter, idle skip, single-send batching, and destroy
do
	local rig = createRig()
	local alice = rig.addClient("alice")
	local bob = rig.addClient("bob")
	local charlie = rig.addClient("charlie")
	local red = rig.server.Group.defineGroup("Red")
	red:add(alice.player)

	local schema = { hp = rig.server.Types.u8, mana = rig.server.Types.u8 }
	local sCh = rig.server.Channel.defineChannel({
		name = "TeamState",
		schema = schema,
		unreliable = false,
		resyncInterval = math.huge,
		group = red,
	})
	local aCh = trackChannel(alice.side, "TeamState", schema, false)
	local bCh = trackChannel(bob.side, "TeamState", schema, false)
	local cCh = trackChannel(charlie.side, "TeamState", schema, false)

	-- create inherits default group
	local e1 = sCh:create(1, { hp = 100, mana = 50 })
	sCh:create(2, { hp = 80, mana = 30 })
	rig.server.flush()
	assert(#rig.broadcasts == 0, "group channel broadcast instead of targeted send")
	assert(#rig.targeted == 1 and rig.targeted[1].player == alice.player, "two entities did not batch into 1 send")
	assert(aCh.state[1].hp == 100 and aCh.state[2].hp == 80, "alice missed initial group entities")
	assert(bCh.state[1] == nil and cCh.state[1] == nil, "non-member saw initial group entity")

	-- idle frame sends zero bytes
	clearLogs(rig)
	rig.server.flush()
	assert(#rig.broadcasts == 0 and #rig.targeted == 0, "idle group entity emitted bytes")

	-- bob enters while alice updates: bob gets reliable keyframes, alice gets deltas in 1 send each
	clearLogs(rig)
	red:add(bob.player)
	e1:set("hp", 95)
	rig.server.flush()
	assert(#rig.broadcasts == 0 and #rig.targeted == 2, "expected 1 send for alice and 1 for bob")
	assert(aCh.state[1].hp == 95 and aCh.state[2].hp == 80, "alice state mismatch after bob joined")
	assert(bCh.state[1].hp == 95 and bCh.state[2].hp == 80, "bob did not receive group keyframes on join")
	assert(cCh.state[1] == nil, "charlie saw group entity without membership")

	-- alice leaves, bob stays, charlie enters in the same frame
	clearLogs(rig)
	red:remove(alice.player)
	red:add(charlie.player)
	e1:set("hp", 60)
	rig.server.flush()
	assert(#rig.targeted == 3, "expected 1 targeted send each for alice, bob, and charlie")
	assert(aCh.state[1] == nil and aCh.state[2] == nil, "alice still holds group entities after leave")
	assert(bCh.state[1].hp == 60 and cCh.state[1].hp == 60, "bob or charlie missed hp=60 update")

	-- re-enter alice gets fresh reliable keyframe with advancing seq
	clearLogs(rig)
	red:add(alice.player)
	rig.server.flush()
	assert(aCh.state[1] ~= nil and aCh.state[1].hp == 60, "re-entering alice did not get keyframe")
	assert(
		#rig.targeted == 1
			and rig.targeted[1].reliable == true
			and rig.targeted[1].player == alice.player
			and buffer.readu8(rig.targeted[1].payload, 0) == 0xFF
			and buffer.readu32(rig.targeted[1].payload, 3) > 3,
		"re-entering alice did not receive reliable advancing seq keyframe"
	)

	-- destroying the group sends tombstones to all live viewers and drops defaultGroup / explicit destroyed group calls
	clearLogs(rig)
	red:destroy()
	assert(not pcall(sCh.create, sCh, 3, { hp = 1, mana = 1 }), "create accepted destroyed defaultGroup")
	assert(not pcall(sCh.create, sCh, 3, { hp = 1, mana = 1 }, red), "create accepted explicit destroyed group")
	assert(not pcall(e1.setAudience, e1, nil), "setAudience(nil) accepted destroyed defaultGroup")
	assert(not pcall(e1.setAudience, e1, red), "setAudience accepted explicit destroyed group")
	assert(not pcall(rig.server.Channel.defineChannel, {
		name = "BadGroup",
		schema = schema,
		group = red,
	}), "defineChannel accepted destroyed group")
	rig.server.flush()
	assert(aCh.state[1] == nil and bCh.state[1] == nil and cCh.state[1] == nil, "Group:destroy leaked entities")
	assert(aCh.state[2] == nil and bCh.state[2] == nil and cCh.state[2] == nil, "Group:destroy leaked entity 2")

	-- idle after group destroy emits nothing
	clearLogs(rig)
	rig.server.flush()
	assert(#rig.targeted == 0 and #rig.broadcasts == 0, "idle frame after group destroy emitted bytes")

	-- moving entity to a fresh live group with the same name works cleanly
	local red2 = rig.server.Group.defineGroup("Red")
	red2:add(bob.player)
	e1:setAudience(red2)
	e1:set("hp", 44)
	rig.server.flush()
	assert(bCh.state[1] ~= nil and bCh.state[1].hp == 44, "bob missed entity moved to rebuilt group")
	assert(aCh.state[1] == nil and cCh.state[1] == nil, "non-member saw entity in rebuilt group")

	-- explicit destroy after group moved sends tombstone only to bob
	clearLogs(rig)
	e1:destroy()
	rig.server.flush()
	assert(
		#rig.targeted == 1 and rig.targeted[1].player == bob.player and bCh.state[1] == nil,
		"destroy after retarget did not tombstone only bob"
	)
end

-- 3. Global <-> scoped transitions, same-frame churn, and late-joiner visibility isolation
do
	local rig = createRig()
	local alice = rig.addClient("alice")
	local bob = rig.addClient("bob")
	local g = rig.server.Group.defineGroup("ScopeG")
	g:add(alice.player)

	local schema = { hp = rig.server.Types.u8 }
	local sCh = rig.server.Channel.defineChannel({
		name = "Transitions",
		schema = schema,
		unreliable = true,
		resyncInterval = math.huge,
	})
	local aCh = trackChannel(alice.side, "Transitions", schema, true)
	local bCh = trackChannel(bob.side, "Transitions", schema, true)

	-- global -> scoped: bob gets tombstone, alice keeps entity (and gets dirty update)
	local ent = sCh:create(50, { hp = 10 })
	rig.server.flush()
	assert(aCh.state[50].hp == 10 and bCh.state[50].hp == 10, "initial global entity missing")

	clearLogs(rig)
	ent:setAudience(g)
	ent:set("hp", 20)
	rig.server.flush()
	assert(#rig.broadcasts == 0, "global->scoped unexpectedly broadcast")
	assert(aCh.state[50] ~= nil and aCh.state[50].hp == 20, "staying member lost entity on global->scoped")
	assert(bCh.state[50] == nil, "non-member kept entity on global->scoped")

	-- scoped -> global: broadcasts full keyframe so bob sees entity again
	clearLogs(rig)
	ent:setAudience(nil)
	rig.server.flush()
	assert(#rig.broadcasts == 1 and rig.broadcasts[1].reliable == false, "scoped->global did not broadcast keyframe")
	assert(aCh.state[50].hp == 20 and bCh.state[50].hp == 20, "client missing entity after scoped->global")

	-- scoped -> global -> destroy before flush still sends tombstone to old scoped viewers
	local ent2 = sCh:create(51, { hp = 33 }, alice.player)
	rig.server.flush()
	assert(aCh.state[51].hp == 33 and bCh.state[51] == nil, "entity 51 initial visibility mismatch")
	clearLogs(rig)
	ent2:setAudience(nil)
	ent2:destroy()
	rig.server.flush()
	assert(
		#rig.broadcasts == 0 and #rig.targeted == 1 and rig.targeted[1].player == alice.player,
		"scoped->global->destroy did not target old viewer"
	)
	assert(aCh.state[51] == nil, "alice retained entity 51 after scoped->global->destroy")

	-- destroy scoped -> same-frame recreate scoped to bob sends tombstone to alice and keyframe to bob
	local ent3 = sCh:create(52, { hp = 11 }, alice.player)
	rig.server.flush()
	assert(aCh.state[52].hp == 11 and bCh.state[52] == nil, "entity 52 initial visibility mismatch")
	clearLogs(rig)
	ent3:destroy()
	sCh:create(52, { hp = 99 }, bob.player)
	rig.server.flush()
	assert(aCh.state[52] == nil, "alice kept entity after same-frame recreate to bob")
	assert(bCh.state[52] ~= nil and bCh.state[52].hp == 99, "bob missed recreated entity 52")

	-- global -> scoped -> global before flush keeps global state cleanly
	clearLogs(rig)
	ent:setAudience(g)
	ent:setAudience(nil)
	rig.server.flush()
	assert(
		#rig.broadcasts == 1 and aCh.state[50].hp == 20 and bCh.state[50].hp == 20,
		"global->scoped->global did not broadcast clean state"
	)

	-- late joiner only receives global + entities scoped to it (never private or non-member group entities)
	local charlie = rig.addClient("charlie")
	local cCh = trackChannel(charlie.side, "Transitions", schema, true)
	sCh:create(53, { hp = 7 }, alice.player)
	sCh:create(54, { hp = 8 }, g)
	rig.server.flush()
	clearLogs(rig)
	rig.server.Channel.syncPlayer(charlie.player)
	assert(cCh.state[50] ~= nil and cCh.state[50].hp == 20, "late joiner missed global entity 50")
	assert(cCh.state[52] == nil, "late joiner saw bob private entity 52")
	assert(cCh.state[53] == nil, "late joiner saw alice private entity 53")
	assert(cCh.state[54] == nil, "late joiner saw non-member group entity 54")

	-- add charlie to group and create a new player entity for charlie; re-hydrate sees them once synced
	g:add(charlie.player)
	sCh:create(55, { hp = 41 }, charlie.player)
	rig.server.flush()
	assert(cCh.state[54] ~= nil and cCh.state[54].hp == 8, "charlie missed group entity 54 after join")
	assert(cCh.state[55] ~= nil and cCh.state[55].hp == 41, "charlie missed private entity 55")

	-- unsynced entity scoped to charlie must not leak in syncPlayer before its first flush
	sCh:create(56, { hp = 77 }, charlie.player)
	local dave = rig.addClient("dave")
	local dCh = trackChannel(dave.side, "Transitions", schema, true)
	g:add(dave.player)
	sCh:create(57, { hp = 88 }, g)
	rig.server.Channel.syncPlayer(dave.player)
	assert(dCh.state[50] ~= nil, "dave missed synced global entity 50")
	assert(dCh.state[54] == nil, "dave got entity 54 in syncPlayer before flush reconciled viewers")
	assert(dCh.state[56] == nil and dCh.state[57] == nil, "dave received unsynced entities in syncPlayer")
	rig.server.flush()
	assert(dCh.state[54] ~= nil and dCh.state[54].hp == 8, "dave missed group entity 54 on flush")
	assert(dCh.state[57] ~= nil and dCh.state[57].hp == 88, "dave missed entity 57 on flush")
	assert(cCh.state[56] ~= nil and cCh.state[56].hp == 77, "charlie missed entity 56 on flush")
end

-- 4. Unreliable MTU chunking per player for scoped fanout
do
	local rig = createRig()
	local alice = rig.addClient("alice")
	local bob = rig.addClient("bob")
	local g = rig.server.Group.defineGroup("MtuG")
	g:add(alice.player)
	g:add(bob.player)

	local schema = { hp = rig.server.Types.u8, x = rig.server.Types.f32 }
	local sCh = rig.server.Channel.defineChannel({
		name = "ScopedMtu",
		schema = schema,
		unreliable = true,
		resyncInterval = math.huge,
		group = g,
	})
	local aCh = trackChannel(alice.side, "ScopedMtu", schema, true)
	local bCh = trackChannel(bob.side, "ScopedMtu", schema, true)

	-- 200 entities x 4B f32 deltas (~1,011B compact) force 2 unreliable chunks <= 900B per player
	local ents = {}
	for i = 1, 200 do
		ents[i] = sCh:create(i, { hp = i % 256, x = i * 1.0 })
	end
	rig.server.flush() -- entering keyframes ride reliable lane
	assert(#rig.targeted == 2, "expected 1 reliable keyframe batch per entering player")
	for _, s in rig.targeted do
		assert(s.reliable == true, "entering keyframes did not ride reliable lane")
	end
	for i = 1, 200 do
		assert(aCh.state[i].hp == i % 256 and bCh.state[i].hp == i % 256, `initial scoped MTU entity {i} mismatch`)
	end

	clearLogs(rig)
	for i = 1, 200 do
		ents[i]:set("x", i * 2.0)
	end
	rig.server.flush()
	local aliceChunks = 0
	local bobChunks = 0
	for _, s in rig.targeted do
		assert(s.reliable == false, "unreliable scoped delta used reliable lane")
		assert(buffer.len(s.payload) <= 900, `scoped unreliable chunk exceeded 900B: {buffer.len(s.payload)}`)
		if s.player == alice.player then
			aliceChunks += 1
		elseif s.player == bob.player then
			bobChunks += 1
		end
	end
	assert(aliceChunks == 2 and bobChunks == 2, `expected 2 chunks per player, got {aliceChunks}/{bobChunks}`)
	for i = 1, 200 do
		assert(aCh.state[i].x == i * 2.0 and bCh.state[i].x == i * 2.0, `scoped MTU delta entity {i} mismatch`)
	end
end

-- 5. PlayerRemoving mid-frame and disconnected player target race
do
	local rig = createRig()
	local alice = rig.addClient("alice")
	local bob = rig.addClient("bob")
	local g = rig.server.Group.defineGroup("LeaveG")
	g:add(alice.player)
	g:add(bob.player)
	local schema = { hp = rig.server.Types.u8 }
	local sCh = rig.server.Channel.defineChannel({
		name = "LeaveCh",
		schema = schema,
		unreliable = true,
		resyncInterval = math.huge,
	})
	local aCh = trackChannel(alice.side, "LeaveCh", schema, true)
	local ent = sCh:create(77, { hp = 50 }, g)
	rig.server.flush()
	assert(aCh.state[77].hp == 50, "alice missed entity 77")

	-- bob disconnects before destroy/flush; no errors or sends to bob
	clearLogs(rig)
	bob.disconnect()
	ent:set("hp", 60)
	rig.server.flush()
	assert(#rig.targeted == 1 and rig.targeted[1].player == alice.player, "disconnected bob received update")

	-- reverse removal order (Channel.removePlayer before Group._removePlayer)
	clearLogs(rig)
	local charlie = rig.addClient("charlie")
	g:add(charlie.player)
	rig.server.flush()
	rig.server.Channel.removePlayer(charlie.player);
	(charlie.player :: any).Parent = nil
	rig.network:removeClient(charlie.player)
	rig.server.Group._removePlayer(charlie.player)
	clearLogs(rig)
	ent:set("hp", 70)
	rig.server.flush()
	assert(#rig.targeted == 1 and rig.targeted[1].player == alice.player, "reverse-removed charlie received update")

	-- disconnected Instance passed to create fails closed (no error, no broadcast)
	clearLogs(rig)
	local ghost = roblox.Instance.new("Player")
	local ghostEnt = sCh:create(78, { hp = 99 }, ghost :: any)
	rig.server.flush()
	assert(#rig.broadcasts == 0 and #rig.targeted == 0 and ghostEnt ~= nil, "ghost target leaked sends")

	-- player-scoped entity whose target leaves transitions cleanly to none and emits nothing on destroy
	local priv = sCh:create(79, { hp = 12 }, alice.player)
	rig.server.flush()
	clearLogs(rig)
	alice.disconnect()
	priv:destroy()
	rig.server.flush()
	assert(#rig.broadcasts == 0 and #rig.targeted == 0, "destroy after target leave emitted bytes")
end

-- 6. Broadcast-only mount (missing sendChannelToClient) warns once and never leaks scoped entities to broadcast
do
	local playersService = makePlayersService()
	local clockRef = { now = 100 }
	local server = makeSide(true, playersService, clockRef)
	local alice = makePlayer(playersService, "alice")
	local broadcasts = 0
	server.Channel.mount({
		sendChannel = function(_reliable, _payload)
			broadcasts += 1
		end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	local sCh = server.Channel.defineChannel({
		name = "NoTargetCh",
		schema = { hp = server.Types.u8 },
		unreliable = false,
		resyncInterval = math.huge,
	})
	local ent = sCh:create(1, { hp = 50 }, alice)
	server.flush()
	ent:set("hp", 55)
	server.flush()
	ent:destroy()
	server.flush()
	assert(broadcasts == 0, "scoped entity leaked onto broadcast sendChannel")
	assert(#server.warns == 1, `expected 1 warning for missing sendChannelToClient, got {#server.warns}`)
end

-- 7. Pure global channel with anonymous broadcast (Players:GetPlayers() empty) still transitions global->scoped
do
	local playersService = makePlayersService()
	local clockRef = { now = 100 }
	local server = makeSide(true, playersService, clockRef)
	local client = makeSide(false, playersService, clockRef)
	local broadcasts: { { reliable: boolean, payload: buffer } } = {}
	local targeted: { { reliable: boolean, player: any, payload: buffer } } = {}
	server.Channel.mount({
		sendChannel = function(reliable, payload)
			table.insert(broadcasts, { reliable = reliable, payload = payload })
			client.Channel._applyUpdate(payload)
		end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function(reliable, player, payload)
			table.insert(targeted, { reliable = reliable, player = player, payload = payload })
		end,
	})
	local sCh = server.Channel.defineChannel({
		name = "AnonCh",
		schema = { hp = server.Types.u8 },
		unreliable = false,
		resyncInterval = math.huge,
	})
	local cCh = trackChannel(client, "AnonCh", { hp = server.Types.u8 }, false)
	local ent = sCh:create(1, { hp = 25 })
	server.flush()
	assert(cCh.state[1].hp == 25, "anonymous broadcast client missed entity 1")

	table.clear(broadcasts)
	table.clear(targeted)
	local anonGroup = server.Group.defineGroup("EmptyG")
	ent:setAudience(anonGroup)
	server.flush()
	assert(#broadcasts == 1 and broadcasts[1].reliable == true, "anonymous global->scoped did not broadcast tombstone")
	assert(cCh.state[1] == nil, "anonymous client kept entity after global->scoped")
end

-- 8. Group version counter stays unchanged on duplicate add / absent remove
do
	local playersService = makePlayersService()
	local clockRef = { now = 100 }
	local server = makeSide(true, playersService, clockRef)
	local alice = makePlayer(playersService, "alice")
	local g = server.Group.defineGroup("VerG")
	local v0 = server.Group._getVersion(g)
	assert(v0 == 1, "initial group version was not 1")
	g:remove(alice)
	assert(server.Group._getVersion(g) == 1, "removing absent player bumped version")
	g:add(alice)
	assert(server.Group._getVersion(g) == 2, "adding new player did not bump version")
	g:add(alice)
	assert(server.Group._getVersion(g) == 2, "duplicate add bumped version")
	g:remove(alice)
	assert(server.Group._getVersion(g) == 3, "removing present player did not bump version")
	g:destroy()
	assert(server.Group._getVersion(g) == nil, "destroyed group returned version")
end

-- 9. Channel-wide u32 seq stays monotonic across same-frame pendingScopedDestroys churn
do
	local rig = createRig()
	local alice = rig.addClient("alice")
	local sCh = rig.server.Channel.defineChannel({
		name = "ScopedTombWrap",
		schema = { hp = rig.server.Types.u8 },
		unreliable = true,
		resyncInterval = math.huge,
	})
	trackChannel(alice.side, "ScopedTombWrap", { hp = rig.server.Types.u8 }, true)

	local e5000 = sCh:create(5000, { hp = 1 }, alice.player)
	rig.server.flush()
	e5000:destroy()
	rig.server.flush()
	e5000 = sCh:create(5000, { hp = 2 }, alice.player)
	rig.server.flush()

	local fillers = {}
	for id = 10000, 11022 do
		fillers[id] = sCh:create(id, { hp = 1 }, alice.player)
	end
	rig.server.flush()
	for id = 10000, 11022 do
		fillers[id]:destroy()
	end
	rig.server.flush()

	local wraps = {}
	for id = 1, 16 do
		wraps[id] = sCh:create(id, { hp = 1 }, alice.player)
	end
	rig.server.flush()
	local prevSeq = rig.server.Channel._getRegistry()[1].seq

	clearLogs(rig)
	e5000:destroy()
	for id = 1, 16 do
		wraps[id]:destroy()
	end
	rig.server.flush()

	local seenSeq: { [number]: number } = {}
	for _, s in rig.targeted do
		local payload = s.payload
		local offset = 0
		while offset < buffer.len(payload) do
			assert(buffer.readu8(payload, offset) == 0xFF, "expected section tag")
			local flags = buffer.readu8(payload, offset + 2)
			local seq = buffer.readu32(payload, offset + 3)
			local count = buffer.readu16(payload, offset + 7)
			offset += 9
			local prevId = 0
			for r = 1, count do
				local d = 0
				local sh = 0
				while true do
					local by = buffer.readu8(payload, offset)
					offset += 1
					d = bit32.bor(d, bit32.lshift(bit32.band(by, 0x7F), sh))
					if by < 0x80 then
						break
					end
					sh += 7
				end
				prevId = if r == 1 then d else prevId + d
				if bit32.band(flags, 0x03) == 0 then
					seenSeq[prevId] = seq
				end
			end
		end
	end
	local expSeq = rig.server.Channel._getRegistry()[1].seq
	assert(expSeq > prevSeq, `channel seq did not advance: {expSeq} <= {prevSeq}`)
	assert(seenSeq[5000] == expSeq, `pendingScopedDestroys wrap seq mismatch for 5000: got {tostring(seenSeq[5000])}`)
	for id = 1, 16 do
		assert(seenSeq[id] == expSeq, `wrap tombstone seq mismatch for id={id}: got {tostring(seenSeq[id])}`)
	end
end

-- 10. Reviewer regression suite (#58): Blocker #1, Majors #2-#6, Ripples #1-#2, Minor #7
do
	-- Blocker #1: scoped -> setAudience(nil) -> syncPlayer(charlie) -> destroy() before flush must not leak
	local rig = createRig()
	local alice = rig.addClient("alice")
	local charlie = rig.addClient("charlie")
	local schema = { hp = rig.server.Types.u8 }
	local sCh = rig.server.Channel.defineChannel({
		name = "RevBlocker1",
		schema = schema,
		unreliable = true,
		resyncInterval = math.huge,
	})
	local aCh = trackChannel(alice.side, "RevBlocker1", schema, true)
	local cCh = trackChannel(charlie.side, "RevBlocker1", schema, true)
	local ent = sCh:create(1, { hp = 77 }, alice.player)
	rig.server.flush()
	assert(aCh.state[1].hp == 77, "alice missed initial scoped entity")
	ent:setAudience(nil)
	rig.server.Channel.syncPlayer(charlie.player)
	ent:destroy()
	rig.server.flush()
	assert(aCh.state[1] == nil, "alice retained destroyed entity")
	assert(cCh.state[1] == nil, "charlie leaked entity via syncPlayer during pre-flush scoped->global")

	-- Major #2: Group._removePlayer while still connected bumps version and tombstones viewer on clean flush
	local g = rig.server.Group.defineGroup("RevMaj2")
	g:add(alice.player)
	local vBefore = rig.server.Group._getVersion(g)
	local e2 = sCh:create(2, { hp = 10 }, g)
	rig.server.flush()
	assert(aCh.state[2].hp == 10, "alice missed group entity 2")
	rig.server.Group._removePlayer(alice.player)
	assert(rig.server.Group._getVersion(g) > vBefore, "Group._removePlayer did not bump version")
	rig.server.flush()
	assert(aCh.state[2] == nil, "Group._removePlayer left entity on still-connected alice")

	-- Major #3: same-frame destroy -> create sends recreated FULL_MASK reliably on unreliable channels
	local bob = rig.addClient("bob")
	local bCh = trackChannel(bob.side, "RevBlocker1", schema, true)
	local eGlob = sCh:create(3, { hp = 10 })
	rig.server.flush()
	clearLogs(rig)
	eGlob:destroy()
	local e3 = sCh:create(3, { hp = 99 }, bob.player)
	rig.server.flush()
	local sawBobRel = false
	for _, s in rig.targeted do
		if s.player == bob.player and s.reliable == true then
			sawBobRel = true
		end
	end
	assert(sawBobRel and bCh.state[3].hp == 99, "global->destroy->create(bob) did not send reliable keyframe")

	local eScop = sCh:create(4, { hp = 10 }, alice.player)
	rig.server.flush()
	clearLogs(rig)
	eScop:destroy()
	local e4 = sCh:create(4, { hp = 55 }, alice.player)
	rig.server.flush()
	local sawAliceRel = false
	for _, s in rig.targeted do
		if s.player == alice.player and s.reliable == true then
			sawAliceRel = true
		end
	end
	assert(sawAliceRel and aCh.state[4].hp == 55, "scoped->destroy->create(alice) did not send reliable keyframe")

	-- Ripples #2: Channel._flush() ignores scoped entities without advancing dirty state
	local eScopedOnly = sCh:create(5, { hp = 42 }, alice.player)
	local bcastFlush = rig.server.Channel._flush()
	assert(#bcastFlush == 0, "Channel._flush() emitted unlabeled scoped payload")
	clearLogs(rig)
	rig.server.flush()
	assert(aCh.state[5] ~= nil and aCh.state[5].hp == 42, "Channel._flush() swallowed scoped entity before mount flush")
	e2:destroy()
	e3:destroy()
	e4:destroy()
	eScopedOnly:destroy()
	rig.server.flush()

	-- Major #4: server sequence state stays O(1) (single u32 def.seq) and entities/pendingScopedDestroys clear on disconnect + destroy
	local eList = {}
	for i = 100, 1299 do
		eList[i] = sCh:create(i, { hp = 1 }, bob.player)
	end
	rig.server.flush()
	bob.disconnect()
	for i = 100, 1299 do
		eList[i]:destroy()
	end
	rig.server.flush()
	local chDef4 = rig.server.Channel._getRegistry()[1]
	assert(
		type(chDef4.seq) == "number" and chDef4.pendingScopedDestroyCount == 0 and next(chDef4.entities) == nil,
		"server state leaked after viewer disconnect + destroy"
	)

	-- Major #5: throwing emit for one player does not strand sibling players
	local pSvc = makePlayersService()
	local cRef = { now = 100 }
	local srv5 = makeSide(true, pSvc, cRef)
	local pA = makePlayer(pSvc, "pA")
	local pB = makePlayer(pSvc, "pB")
	local gotB = 0
	srv5.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function(_rel, player, _payload)
			if player == pA then
				error("simulated pA transport error")
			end
			gotB += 1
		end,
	})
	local g5 = srv5.Group.defineGroup("G5")
	g5:add(pA)
	g5:add(pB)
	local ch5 =
		srv5.Channel.defineChannel({ name = "Ch5", schema = { hp = srv5.Types.u8 }, resyncInterval = math.huge })
	ch5:create(1, { hp = 50 }, g5)
	srv5.flush()
	assert(gotB == 1, `throwing emit for pA stranded pB: gotB={gotB}`)

	-- Major #6: re-entrant flush inside emitUnreliableToClient does not duplicate or corrupt records across MTU splits
	local pSvc6 = makePlayersService()
	local cRef6 = { now = 100 }
	local srv6 = makeSide(true, pSvc6, cRef6)
	local p6 = makePlayer(pSvc6, "p6")
	local reentered = false
	local unrelChunks6 = 0
	local seenSeq6: { number } = {}
	srv6.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function(rel, _player, payload)
			if not rel then
				unrelChunks6 += 1
				if not reentered then
					reentered = true
					srv6.flush()
				end
			end
			local o = 0
			while o < buffer.len(payload) do
				assert(buffer.readu8(payload, o) == 0xFF, "expected section tag")
				local flags = buffer.readu8(payload, o + 2)
				local seq = buffer.readu32(payload, o + 3)
				local count = buffer.readu16(payload, o + 7)
				o += 9
				local prevId = 0
				for r = 1, count do
					local d = 0
					local sh = 0
					while true do
						local by = buffer.readu8(payload, o)
						o += 1
						d = bit32.bor(d, bit32.lshift(bit32.band(by, 0x7F), sh))
						if by < 0x80 then
							break
						end
						sh += 7
					end
					prevId = if r == 1 then d else prevId + d
					if prevId == 1 then
						table.insert(seenSeq6, seq)
					end
				end
				local kind = bit32.band(flags, 0x03)
				if kind == 1 then
					o += count * 13
				elseif kind == 2 then
					local presentMask = buffer.readu8(payload, o)
					o += 2
					if bit32.band(presentMask, 1) ~= 0 then
						o += count
					end
					if bit32.band(presentMask, 2) ~= 0 then
						o += count * 12
					end
				end
			end
		end,
	})
	local g6 = srv6.Group.defineGroup("G6")
	g6:add(p6)
	local ch6 = srv6.Channel.defineChannel({
		name = "Ch6",
		schema = { hp = srv6.Types.u8, pad = srv6.Types.Vector3 },
		unreliable = true,
		resyncInterval = math.huge,
	})
	local e6 = {}
	for i = 1, 80 do
		e6[i] = ch6:create(i, { hp = 1, pad = roblox.Vector3.zero }, g6)
	end
	srv6.flush()
	table.clear(seenSeq6)
	unrelChunks6 = 0
	for i = 1, 80 do
		e6[i]:set("hp", 2)
		e6[i]:set("pad", roblox.Vector3.new(i, 0, 0))
	end
	srv6.flush()
	assert(
		reentered and unrelChunks6 >= 2,
		`expected MTU split + re-entry, reentered={reentered} chunks={unrelChunks6}`
	)
	assert(#seenSeq6 == 1 and seenSeq6[1] == 2, `re-entrant flush duplicated/corrupted seq: {#seenSeq6}`)

	-- Ripples #1: rejected onChannelReady(Player{Parent=Folder}) must not poison hydratedPlayers
	local pSvcR = makePlayersService()
	local cRefR = { now = 100 }
	local srvR = makeSide(true, pSvcR, cRefR)
	local readyCbR: any = nil
	local snapsR = 0
	srvR.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function()
			snapsR += 1
		end,
		onChannelReady = function(cb)
			readyCbR = cb
			return { Disconnect = function() end }
		end,
	})
	local chR =
		srvR.Channel.defineChannel({ name = "ChR", schema = { hp = srvR.Types.u8 }, resyncInterval = math.huge })
	chR:create(1, { hp = 10 })
	srvR.flush()
	local folder = roblox.Instance.new("Folder")
	local pR = roblox.Instance.new("Player")
	pR.Parent = folder
	readyCbR(pR)
	assert(snapsR == 0, "onChannelReady accepted Player outside Players")
	pR.Parent = pSvcR
	readyCbR(pR)
	assert(snapsR == 1, "rejected Player poisoned hydratedPlayers after reparenting to Players")

	-- Minor #7: direct Channel.syncPlayer registers mock player for global->scoped tombstone
	local pSvc7 = makePlayersService()
	local cRef7 = { now = 100 }
	local srv7 = makeSide(true, pSvc7, cRef7)
	local tombToBob = 0
	local mockBob = { name = "mockBob" }
	srv7.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function(_rel, player, payload)
			if
				player == mockBob
				and buffer.len(payload) == 10
				and buffer.readu8(payload, 0) == 0xFF
				and bit32.band(buffer.readu8(payload, 2), 0x03) == 0
			then
				tombToBob += 1
			end
		end,
	})
	local ch7 =
		srv7.Channel.defineChannel({ name = "Ch7", schema = { hp = srv7.Types.u8 }, resyncInterval = math.huge })
	local e7 = ch7:create(1, { hp = 5 })
	srv7.flush()
	srv7.Channel.syncPlayer(mockBob)
	e7:setAudience({ name = "mockAlice" })
	srv7.flush()
	assert(tombToBob == 1, "direct syncPlayer did not register mock player for global->scoped tombstone")

	-- Blocker #1 dual-path: verify scoped->setAudience(nil)->syncPlayer->destroy with sibling scoped entity (scopedCount==1)
	local rigSib = createRig()
	local aliceSib = rigSib.addClient("alice")
	local charlieSib = rigSib.addClient("charlie")
	local sChSib = rigSib.server.Channel.defineChannel({
		name = "RevBlocker1Sibling",
		schema = schema,
		unreliable = true,
		resyncInterval = math.huge,
	})
	local aChSib = trackChannel(aliceSib.side, "RevBlocker1Sibling", schema, true)
	local cChSib = trackChannel(charlieSib.side, "RevBlocker1Sibling", schema, true)
	local entSib = sChSib:create(1, { hp = 77 }, aliceSib.player)
	local _keeper = sChSib:create(99, { hp = 12 }, aliceSib.player)
	rigSib.server.flush()
	assert(aChSib.state[1].hp == 77 and aChSib.state[99].hp == 12, "alice missed initial sibling entities")
	local defSib = rigSib.server.Channel._getRegistry()[1]
	assert(defSib.scopedCount == 2, `expected scopedCount=2, got {defSib.scopedCount}`)
	entSib:setAudience(nil)
	assert(defSib.scopedCount == 1, `expected scopedCount=1 with sibling, got {defSib.scopedCount}`)
	rigSib.server.Channel.syncPlayer(charlieSib.player)
	entSib:destroy()
	assert(defSib.scopedCount == 1, `destroying global entity changed scopedCount: {defSib.scopedCount}`)
	rigSib.server.flush()
	assert(aChSib.state[1] == nil, "alice retained destroyed sibling-channel entity")
	assert(cChSib.state[1] == nil, "charlie leaked entity via isVisibleForHydration during pre-flush scoped->global")
	assert(aChSib.state[99].hp == 12 and cChSib.state[99] == nil, "keeper scoped entity affected")

	-- scopedCount transition round-trip: global -> group -> global -> delta -> player -> replace(global) -> destroy
	local rigRt = createRig()
	local aliceRt = rigRt.addClient("alice")
	local bobRt = rigRt.addClient("bob")
	local schemaRt = { hp = rigRt.server.Types.u8, shield = rigRt.server.Types.u8 }
	local sChRt = rigRt.server.Channel.defineChannel({
		name = "ScopedCountRoundTrip",
		schema = schemaRt,
		unreliable = false,
		resyncInterval = math.huge,
	})
	local aChRt = trackChannel(aliceRt.side, "ScopedCountRoundTrip", schemaRt, false)
	local bChRt = trackChannel(bobRt.side, "ScopedCountRoundTrip", schemaRt, false)
	local grpRt = rigRt.server.Group.defineGroup("RtGroup")
	grpRt:add(aliceRt.player)
	local defRt = rigRt.server.Channel._getRegistry()[1]
	assert(defRt.scopedCount == 0, "fresh channel scopedCount must be 0")

	local eRt = sChRt:create(1, { hp = 10, shield = 5 })
	assert(defRt.scopedCount == 0, "global create bumped scopedCount")
	rigRt.server.flush()
	assert(aChRt.state[1].hp == 10 and bChRt.state[1].hp == 10, "global create missing on clients")

	eRt:setAudience(grpRt)
	assert(defRt.scopedCount == 1, "global->group did not increment scopedCount")
	rigRt.server.flush()
	assert(aChRt.state[1].hp == 10 and bChRt.state[1] == nil, "group transition mismatch")

	eRt:setAudience(nil)
	assert(defRt.scopedCount == 0, "group->global did not decrement scopedCount")
	rigRt.server.flush()
	assert(aChRt.state[1].hp == 10 and bChRt.state[1].hp == 10, "group->global restore mismatch")

	-- partial delta on global-only fast-path keeps state and counts clean
	eRt:set("hp", 25)
	rigRt.server.flush()
	assert(aChRt.state[1].hp == 25 and aChRt.state[1].shield == 5, "global fast-path delta mismatch on alice")
	assert(bChRt.state[1].hp == 25 and bChRt.state[1].shield == 5, "global fast-path delta mismatch on bob")

	eRt:setAudience(aliceRt.player)
	assert(defRt.scopedCount == 1, "global->player did not increment scopedCount")
	rigRt.server.flush()
	assert(aChRt.state[1].hp == 25 and bChRt.state[1] == nil, "player transition mismatch")

	-- replacing a scoped entity with a global create decrements scopedCount cleanly
	local eRt2 = sChRt:create(1, { hp = 88, shield = 7 })
	assert(defRt.scopedCount == 0, "scoped->global create replacement left stale scopedCount")
	rigRt.server.flush()
	assert(aChRt.state[1].hp == 88 and bChRt.state[1].hp == 88, "replacement global create mismatch")

	eRt2:destroy()
	assert(defRt.pendingDestroyCount == 1 and defRt.scopedCount == 0, "destroy pendingDestroyCount mismatch")
	rigRt.server.flush()
	assert(
		defRt.pendingDestroyCount == 0 and defRt.pendingScopedDestroyCount == 0 and defRt.scopedCount == 0,
		"post-flush counts not zero"
	)
	assert(aChRt.state[1] == nil and bChRt.state[1] == nil, "destroyed replacement entity leaked")

	-- throwing broadcast sendChannel resets flushing so subsequent flush succeeds
	local pSvcThrow = makePlayersService()
	local cRefThrow = { now = 100 }
	local srvThrow = makeSide(true, pSvcThrow, cRefThrow)
	local failOnce = true
	local bcastOk = 0
	srvThrow.Channel.mount({
		sendChannel = function(_rel, _payload)
			if failOnce then
				failOnce = false
				error("simulated broadcast throw")
			end
			bcastOk += 1
		end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	local chThrow = srvThrow.Channel.defineChannel({
		name = "ChThrow",
		schema = { hp = srvThrow.Types.u8 },
		resyncInterval = math.huge,
	})
	local eThrow = chThrow:create(1, { hp = 42 })
	local okFirst = pcall(srvThrow.flush)
	assert(not okFirst, "expected first broadcast flush to propagate error")
	eThrow:set("hp", 43)
	srvThrow.flush()
	assert(bcastOk == 1, `flushing stayed wedged after broadcast throw: bcastOk={bcastOk}`)

	-- Blocker #1 (recheck): invalid initialData in create() must be atomic across all 3 failure modes
	local rigAtom = createRig()
	local aliceAtom = rigAtom.addClient("alice")
	local bobAtom = rigAtom.addClient("bob")
	local sChAtom = rigAtom.server.Channel.defineChannel({
		name = "CreateAtomic",
		schema = { hp = rigAtom.server.Types.u8 },
		unreliable = false,
		resyncInterval = math.huge,
	})
	local aChAtom = trackChannel(aliceAtom.side, "CreateAtomic", { hp = rigAtom.server.Types.u8 }, false)
	local bChAtom = trackChannel(bobAtom.side, "CreateAtomic", { hp = rigAtom.server.Types.u8 }, false)
	local defAtom = rigAtom.server.Channel._getRegistry()[1]

	-- trace 3: brand-new scoped create with bad initialData leaves scopedCount == 0
	assert(not pcall(sChAtom.create, sChAtom, 5, { hp = "bad" }, aliceAtom.player), "bad initialData succeeded")
	assert(defAtom.scopedCount == 0, `bad new scoped create leaked scopedCount={defAtom.scopedCount}`)

	-- trace 1: replacing live scoped entity with bad initialData keeps previous alive and scopedCount == 1
	local eAtom1 = sChAtom:create(1, { hp = 10 }, aliceAtom.player)
	assert(defAtom.scopedCount == 1, "scoped create did not set scopedCount=1")
	assert(not pcall(sChAtom.create, sChAtom, 1, { hp = "bad" }), "bad replace succeeded")
	assert(defAtom.scopedCount == 1, `bad replace drifted scopedCount={defAtom.scopedCount}`)
	assert(eAtom1:get("hp") == 10, "bad replace mutated previous entity")
	eAtom1:set("hp", 15)
	rigAtom.server.flush()
	assert(aChAtom.state[1].hp == 15 and bChAtom.state[1] == nil, "previous entity died after failed replace")
	sChAtom:create(1, { hp = 20 })
	assert(defAtom.scopedCount == 0, `valid global replace drifted scopedCount={defAtom.scopedCount}`)
	sChAtom:create(2, { hp = 99 }, aliceAtom.player)
	assert(defAtom.scopedCount == 1, `new scoped entity drifted scopedCount={defAtom.scopedCount}`)
	rigAtom.server.flush()
	assert(aChAtom.state[2].hp == 99 and bChAtom.state[2] == nil, "private entity leaked to bob after failed replace")

	-- trace 2: failed create replacing pending global destroy keeps tombstone queued
	local eGlobAtom = sChAtom:create(3, { hp = 50 })
	rigAtom.server.flush()
	assert(aChAtom.state[3].hp == 50 and bChAtom.state[3].hp == 50, "global entity 3 missing")
	eGlobAtom:destroy()
	assert(defAtom.pendingDestroyCount == 1, "destroy did not bump pendingDestroyCount")
	assert(not pcall(sChAtom.create, sChAtom, 3, { hp = "bad" }), "bad create over pending destroy succeeded")
	assert(defAtom.pendingDestroyCount == 1, "bad create cleared pendingDestroyCount")
	rigAtom.server.flush()
	assert(aChAtom.state[3] == nil and bChAtom.state[3] == nil, "pending tombstone lost after failed create")

	-- Major #2: broadcast throw drains queued targeted sends in reliable-before-unreliable order
	-- and subsequent Channel._flush() never discards scoped packets into noopTargeted
	local pSvcM2 = makePlayersService()
	local cRefM2 = { now = 100 }
	local srvM2 = makeSide(true, pSvcM2, cRefM2)
	local cliM2 = makeSide(false, pSvcM2, cRefM2)
	local aliceM2 = makePlayer(pSvcM2, "aliceM2")
	local throwBcast = true
	srvM2.Channel.mount({
		sendChannel = function(_rel, _payload)
			if throwBcast then
				throwBcast = false
				error("simulated frame1 broadcast throw")
			end
		end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function(_rel, player, payload)
			if player == aliceM2 then
				cliM2.Channel._applyUpdate(payload)
			end
		end,
	})
	cliM2.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	local schemaM2 = { hp = srvM2.Types.u8, pad = srvM2.Types.Vector3 }
	local chM2 = srvM2.Channel.defineChannel({
		name = "Maj2Order",
		schema = schemaM2,
		unreliable = true,
		resyncInterval = math.huge,
	})
	local aChM2 = trackChannel(cliM2, "Maj2Order", schemaM2, true)
	local zeroVec = roblox.Vector3.zero
	local stayingM2 = {}
	for i = 100, 170 do
		stayingM2[i] = chM2:create(i, { hp = 1, pad = zeroVec }, aliceM2)
	end
	local gM2 = chM2:create(999, { hp = 1, pad = zeroVec })
	throwBcast = false
	srvM2.flush()
	-- frame 1: new scoped s1 (reliable keyframe) + global dirty (unreliable throw)
	throwBcast = true
	local s1M2 = chM2:create(1, { hp = 10, pad = zeroVec }, aliceM2)
	gM2:set("hp", 2)
	local okM2 = pcall(srvM2.flush)
	assert(not okM2, "expected frame 1 broadcast throw")
	assert(aChM2.state[1] ~= nil and aChM2.state[1].hp == 10, "reliable scoped keyframe not drained on broadcast throw")
	-- calling Channel._flush() must not eat anything targeted
	srvM2.Channel._flush()
	-- frame 2: s1 delta + 71 staying Vector3 deltas trigger >900B unreliable MTU split
	local unrelM2Chunks = 0
	s1M2:set("hp", 20)
	for i = 100, 170 do
		stayingM2[i]:set("hp", 2)
		stayingM2[i]:set("pad", roblox.Vector3.new(i, 1, 2))
	end
	local pSvcM2b = makePlayersService()
	local cRefM2b = { now = 100 }
	local srvM2b = makeSide(true, pSvcM2b, cRefM2b)
	local cliM2b = makeSide(false, pSvcM2b, cRefM2b)
	local aliceM2b = makePlayer(pSvcM2b, "aliceM2b")
	local orderLog: { boolean } = {}
	local throwM2b = false
	srvM2b.Channel.mount({
		sendChannel = function(_rel, _payload)
			if throwM2b then
				throwM2b = false
				error("simulated frame1 broadcast throw")
			end
		end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function(rel, player, payload)
			if player == aliceM2b then
				table.insert(orderLog, rel)
				if not rel then
					unrelM2Chunks += 1
				end
				cliM2b.Channel._applyUpdate(payload)
			end
		end,
	})
	cliM2b.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	local chM2b = srvM2b.Channel.defineChannel({
		name = "Maj2OrderB",
		schema = schemaM2,
		unreliable = true,
		resyncInterval = math.huge,
	})
	local aChM2b = trackChannel(cliM2b, "Maj2OrderB", schemaM2, true)
	local stayingM2b = {}
	for i = 100, 170 do
		stayingM2b[i] = chM2b:create(i, { hp = 1, pad = zeroVec }, aliceM2b)
	end
	local gM2b = chM2b:create(999, { hp = 1, pad = zeroVec })
	srvM2b.flush()
	table.clear(orderLog)
	unrelM2Chunks = 0
	throwM2b = true
	local s1M2b = chM2b:create(1, { hp = 10, pad = zeroVec }, aliceM2b)
	for i = 100, 170 do
		stayingM2b[i]:set("pad", roblox.Vector3.new(i, 1, 2))
	end
	gM2b:set("hp", 2)
	local okM2b = pcall(srvM2b.flush)
	assert(not okM2b, "expected frame 1 broadcast throw with scoped MTU split")
	assert(unrelM2Chunks >= 2, `expected >= 2 unreliable scoped chunks, got {unrelM2Chunks}`)
	assert(orderLog[1] == true, "reliable scoped keyframe must arrive strictly before unreliable MTU chunks")
	assert(aChM2b.state[1] ~= nil and aChM2b.state[1].hp == 10, "scoped keyframe missing after broadcast throw")
	s1M2b:set("hp", 20)
	srvM2b.flush()
	assert(aChM2b.state[1].hp == 20, "aliceM2b desynced after scoped MTU split")
	srvM2.flush()
	assert(aChM2.state[1] ~= nil and aChM2.state[1].hp == 20, "alice permanently desynced after broadcast throw")

	-- Major #3: Channel._flush() preserves pendingScopedDestroys for the next mounted targeted flush
	local rigM3 = createRig()
	local aliceM3 = rigM3.addClient("alice")
	local sChM3 = rigM3.server.Channel.defineChannel({
		name = "Maj3PendingDestroy",
		schema = { hp = rigM3.server.Types.u8 },
		unreliable = false,
		resyncInterval = math.huge,
	})
	local aChM3 = trackChannel(aliceM3.side, "Maj3PendingDestroy", { hp = rigM3.server.Types.u8 }, false)
	local eM3 = sChM3:create(1, { hp = 42 }, aliceM3.player)
	rigM3.server.flush()
	assert(aChM3.state[1] ~= nil and aChM3.state[1].hp == 42, "alice missed scoped entity 1")
	eM3:destroy()
	local defM3 = rigM3.server.Channel._getRegistry()[1]
	assert(defM3.pendingScopedDestroyCount == 1, "scoped destroy did not set pendingScopedDestroyCount=1")
	rigM3.server.Channel._flush()
	assert(defM3.pendingScopedDestroyCount == 1, "Channel._flush() cleared pendingScopedDestroyCount")
	rigM3.server.flush()
	assert(defM3.pendingScopedDestroyCount == 0, "mounted flush did not clear pendingScopedDestroyCount")
	assert(aChM3.state[1] == nil, "alice permanently retained destroyed scoped entity after Channel._flush()")

	-- Blocker 1 regression: Channel._flush() must not wipe dirtyMask, forceReliableKeyframe, or lastResync on scoped entities
	local rigB1 = createRig()
	local aliceB1 = rigB1.addClient("alice")
	local relSchemaB1 = { hp = rigB1.server.Types.u8, shield = rigB1.server.Types.u8 }
	local sRelB1 = rigB1.server.Channel.defineChannel({
		name = "Blocker1Rel",
		schema = relSchemaB1,
		unreliable = false,
		resyncInterval = math.huge,
	})
	local aRelB1 = trackChannel(aliceB1.side, "Blocker1Rel", relSchemaB1, false)
	local eB1 = sRelB1:create(1, { hp = 100, shield = 50 }, aliceB1.player)
	rigB1.server.flush()
	eB1:set("hp", 80)
	rigB1.server.Channel._flush()
	rigB1.server.flush()
	assert(aRelB1.state[1].hp == 80, `Channel._flush() wiped scoped dirtyMask: hp={aRelB1.state[1].hp}`)
	eB1:set("shield", 60)
	rigB1.server.flush()
	eB1:set("hp", 85)
	rigB1.server.flush()
	assert(aRelB1.state[1].hp == 85, `scoped prevSentBuffer diverged after Channel._flush(): hp={aRelB1.state[1].hp}`)

	local sUnrelB1 = rigB1.server.Channel.defineChannel({
		name = "Blocker1Unrel",
		schema = { hp = rigB1.server.Types.u8 },
		unreliable = true,
		resyncInterval = 5,
	})
	local aUnrelB1 = trackChannel(aliceB1.side, "Blocker1Unrel", { hp = rigB1.server.Types.u8 }, true)
	local eUB1 = sUnrelB1:create(1, { hp = 10 }, aliceB1.player)
	rigB1.server.flush()
	eUB1:destroy()
	local eUB1b = sUnrelB1:create(1, { hp = 77 }, aliceB1.player)
	assert(eUB1b ~= nil, "failed to recreate scoped unreliable entity")
	rigB1.clockRef.now += 10
	local lastResyncBefore = rigB1.server.Channel._getRegistry()[2].lastResync
	rigB1.server.Channel._flush()
	assert(
		rigB1.server.Channel._getRegistry()[2].lastResync == lastResyncBefore,
		"Channel._flush() consumed resync interval for scoped channel"
	)
	rigB1.server.flush()
	assert(
		aUnrelB1.state[1] ~= nil and aUnrelB1.state[1].hp == 77,
		"Channel._flush() wiped forceReliableKeyframe on recreated scoped entity"
	)

	-- Blocker 2 regression: broadcast unreliable throw leaves reliable channel exact and dirtyList unstranded
	local pSvcB2 = makePlayersService()
	local cRefB2 = { now = 100 }
	local srvB2 = makeSide(true, pSvcB2, cRefB2)
	local cliB2 = makeSide(false, pSvcB2, cRefB2)
	local throwUnrelOnce = false
	local throwRelOnce = false
	srvB2.Channel.mount({
		sendChannel = function(rel, payload)
			if rel and throwRelOnce then
				throwRelOnce = false
				error("simulated rel throw")
			end
			if not rel and throwUnrelOnce then
				throwUnrelOnce = false
				error("simulated unrel chunk1 throw")
			end
			cliB2.Channel._applyUpdate(payload)
		end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	cliB2.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	local relB2 = srvB2.Channel.defineChannel({
		name = "B2Rel",
		schema = { hp = srvB2.Types.u8 },
		unreliable = false,
		resyncInterval = math.huge,
	})
	local unrelB2 = srvB2.Channel.defineChannel({
		name = "B2Unrel",
		schema = { hp = srvB2.Types.u8, pad = srvB2.Types.Vector3 },
		unreliable = true,
		resyncInterval = math.huge,
	})
	local cRelB2 = trackChannel(cliB2, "B2Rel", { hp = srvB2.Types.u8 }, false)
	local cUnrelB2 = trackChannel(cliB2, "B2Unrel", { hp = srvB2.Types.u8, pad = srvB2.Types.Vector3 }, true)
	local r1B2 = relB2:create(1, { hp = 100 })
	local rDeadB2 = relB2:create(2, { hp = 50 })
	local uEntsB2 = {}
	for i = 1, 120 do
		uEntsB2[i] = unrelB2:create(i, { hp = 1, pad = roblox.Vector3.zero })
	end
	srvB2.flush()
	r1B2:set("hp", 80)
	for i = 1, 120 do
		uEntsB2[i]:set("hp", 2)
		uEntsB2[i]:set("pad", roblox.Vector3.new(i, 2, 3))
	end
	throwUnrelOnce = true
	assert(not pcall(srvB2.flush), "expected unreliable throw")
	r1B2:set("hp", 85)
	uEntsB2[1]:set("hp", 99)
	srvB2.flush()
	assert(cRelB2.state[1].hp == 85, `reliable channel corrupted on unreliable throw: got {cRelB2.state[1].hp}`)
	assert(cUnrelB2.state[1].hp == 99, `dirtyList stranded on unreliable throw: got {cUnrelB2.state[1].hp}`)

	-- Broadcast emitReliable throw recovers entity with full keyframe and restores pending destroy tombstone
	r1B2:set("hp", 40)
	rDeadB2:destroy()
	throwRelOnce = true
	assert(not pcall(srvB2.flush), "expected reliable throw")
	r1B2:set("hp", 41)
	srvB2.flush()
	assert(
		cRelB2.state[1].hp == 41,
		`reliable channel failed to recover after emitReliable throw: got {cRelB2.state[1].hp}`
	)
	assert(cRelB2.state[2] == nil, "global destroy tombstone lost after emitReliable throw")

	-- Blocker 5 regression: global->scoped transition when #known == 0 uses higher seq for targeted keyframe
	local pSvcB5 = makePlayersService()
	local cRefB5 = { now = 100 }
	local srvB5 = makeSide(true, pSvcB5, cRefB5)
	local cliB5 = makeSide(false, pSvcB5, cRefB5)
	local mockAliceB5 = { name = "mockAliceB5" }
	srvB5.Channel.mount({
		sendChannel = function(_rel, payload)
			cliB5.Channel._applyUpdate(payload)
		end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function(_rel, player, payload)
			if player == mockAliceB5 then
				cliB5.Channel._applyUpdate(payload)
			end
		end,
	})
	cliB5.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	local chB5 = srvB5.Channel.defineChannel({
		name = "B5GlobalToScoped",
		schema = { hp = srvB5.Types.u8 },
		unreliable = true,
		resyncInterval = math.huge,
	})
	local cChB5 = trackChannel(cliB5, "B5GlobalToScoped", { hp = srvB5.Types.u8 }, true)
	local eB5 = chB5:create(1, { hp = 50 })
	srvB5.flush()
	assert(cChB5.state[1] ~= nil and cChB5.state[1].hp == 50, "initial global keyframe missing")
	eB5:setAudience(mockAliceB5)
	srvB5.flush()
	assert(cChB5.state[1] ~= nil and cChB5.state[1].hp == 50, "global->scoped keyframe dropped by equal tombstone seq")
	eB5:set("hp", 75)
	srvB5.flush()
	assert(cChB5.state[1] ~= nil and cChB5.state[1].hp == 75, "subsequent scoped delta dropped after global->scoped")

	-- Rollback regression (13f3047e MAJOR 1): emitReliable throw during #known==0 global->scoped retries broadcast destroy next flush.
	local pSvcRb = makePlayersService()
	local cRefRb = { now = 100 }
	local srvRb = makeSide(true, pSvcRb, cRefRb)
	local cliAliceRb = makeSide(false, pSvcRb, cRefRb)
	local cliBobRb = makeSide(false, pSvcRb, cRefRb)
	local mockAliceRb = { name = "mockAliceRb" }
	local throwRelRb = false
	srvRb.Channel.mount({
		sendChannel = function(rel, payload)
			if rel and throwRelRb then
				throwRelRb = false
				error("simulated global->scoped rel throw")
			end
			cliAliceRb.Channel._applyUpdate(payload)
			cliBobRb.Channel._applyUpdate(payload)
		end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
		sendChannelToClient = function(_rel, player, payload)
			if player == mockAliceRb then
				cliAliceRb.Channel._applyUpdate(payload)
			end
		end,
	})
	cliAliceRb.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	cliBobRb.Channel.mount({
		sendChannel = function() end,
		onChannel = function()
			return { Disconnect = function() end }
		end,
	})
	local chRb = srvRb.Channel.defineChannel({
		name = "RbGlobalToScoped",
		schema = { hp = srvRb.Types.u8 },
		unreliable = true,
		resyncInterval = math.huge,
	})
	local aChRb = trackChannel(cliAliceRb, "RbGlobalToScoped", { hp = srvRb.Types.u8 }, true)
	local bChRb = trackChannel(cliBobRb, "RbGlobalToScoped", { hp = srvRb.Types.u8 }, true)
	local eRb = chRb:create(1, { hp = 50 })
	srvRb.flush()
	assert(aChRb.state[1].hp == 50 and bChRb.state[1].hp == 50, "initial global state missing on alice/bob")
	eRb:setAudience(mockAliceRb)
	throwRelRb = true
	assert(not pcall(srvRb.flush), "expected global->scoped emitReliable throw")
	srvRb.flush()
	assert(bChRb.state[1] == nil, "bob retained global entity after emitReliable throw rollback")
	assert(aChRb.state[1] ~= nil and aChRb.state[1].hp == 50, "alice lost scoped entity after rollback retry")
	eRb:set("hp", 75)
	srvRb.flush()
	assert(aChRb.state[1].hp == 75 and bChRb.state[1] == nil, "scoped update diverged after rollback retry")
	eRb:destroy()
	srvRb.flush()
	assert(aChRb.state[1] == nil and bChRb.state[1] == nil, "destroy leaked after rollback retry")
end

print("channel visibility tests passed")
