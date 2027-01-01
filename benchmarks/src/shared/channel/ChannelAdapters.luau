local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local BenchmarkConfig = require(ReplicatedStorage.Shared.BenchmarkConfig)
local CW = require(script.Parent.ChannelWorkloads)
local IS_SERVER = RunService:IsServer()

local TOOL_ORDER: { string } = {
	"satset_reliable",
	"satset_unreliable",
	"lync_set",
	"replecs_jecs",
	"virtualnet",
	"replica",
	"charm_sync",
	"roblox_attributes",
	"raw_delta",
}

local BUFFER_TOOLS: { [string]: boolean } = {
	satset_reliable = true,
	satset_unreliable = true,
	lync_set = true,
	replecs_jecs = true,
	virtualnet = true,
}

-- Matches Satset.Types.Vector3F16 (6 bytes/vec3).
local f32Scratch = buffer.create(4)
local f16Lut = buffer.create(64 * 8)
for s = 0, 1 do
	local sgn = if s == 1 then -1 else 1
	local base = s * 32
	buffer.writef32(f16Lut, base * 8, sgn * (2 ^ -24))
	buffer.writef32(f16Lut, base * 8 + 4, 0)
	for e = 1, 30 do
		buffer.writef32(f16Lut, (base + e) * 8, sgn * (2 ^ (e - 25)))
		buffer.writef32(f16Lut, (base + e) * 8 + 4, 1024)
	end
	buffer.writef32(f16Lut, (base + 31) * 8, 0)
	buffer.writef32(f16Lut, (base + 31) * 8 + 4, 0)
end

local function packF16(v: number): number
	buffer.writef32(f32Scratch, 0, v)
	local bits = buffer.readu32(f32Scratch, 0)
	local sign = bit32.band(bit32.rshift(bits, 16), 0x8000)
	local absBits = bit32.band(bits, 0x7FFFFFFF)
	if absBits >= 0x38800000 and absBits < 0x477FE000 then
		return sign + bit32.rshift(absBits - 0x37FFF000, 13)
	end
	if absBits == 0 then
		return sign
	end
	if absBits >= 0x477FE000 then
		if v - v ~= 0 then
			return 0
		end
		return sign + 0x7BFF
	end
	local sub = math.round(math.abs(v) * 16777216)
	return sign + (if sub >= 1024 then 0x0400 else sub)
end

local function unpackF16(raw: number): number
	local idx = bit32.rshift(raw, 10) * 8
	return (buffer.readf32(f16Lut, idx + 4) + bit32.band(raw, 0x03FF)) * buffer.readf32(f16Lut, idx)
end

local function ensureFolder(name: string): Folder
	if IS_SERVER then
		local existing = ReplicatedStorage.Shared:FindFirstChild(name)
		if existing then
			return existing :: Folder
		end
		local folder = Instance.new("Folder")
		folder.Name = name
		folder.Parent = ReplicatedStorage.Shared
		return folder
	end
	local folder = ReplicatedStorage.Shared:WaitForChild(name, 60)
	assert(folder ~= nil, `Timed out waiting for folder: {name}`)
	return folder :: Folder
end

local function ensureRemote(folder: Folder, name: string): RemoteEvent
	if IS_SERVER then
		local existing = folder:FindFirstChild(name)
		if existing then
			return existing :: RemoteEvent
		end
		local remote = Instance.new("RemoteEvent")
		remote.Name = name
		remote.Parent = folder
		return remote
	end
	local remote = folder:WaitForChild(name, 60)
	assert(remote ~= nil, `Timed out waiting for remote: {name}`)
	return remote :: RemoteEvent
end

local function buildShared()
	local remotes = ensureFolder("ChannelRemotes")
	local attrFolder = ensureFolder("BenchAttributes")
	local replecsRemote = ensureRemote(remotes, "ReplecsReliable")
	local charmRemote = ensureRemote(remotes, "CharmSync")
	local rawRemote = ensureRemote(remotes, "RawDelta")

	-- Counting wrapper avoids editing src/.
	local Satset = require(ReplicatedStorage.references.Satset)
	local Bridge = require(ReplicatedStorage.references.Satset.Core.Bridge)
	Bridge.init()
	local satStats = { serverSendCalls = 0, serverRawBytes = 0 }
	local rawChan = Bridge.channelTransport()
	local wrappedChan = {
		sendChannel = function(reliable: boolean, payload: buffer)
			satStats.serverSendCalls += 1
			satStats.serverRawBytes += buffer.len(payload)
			rawChan.sendChannel(reliable, payload)
		end,
		onChannel = rawChan.onChannel,
		sendChannelToClient = function(reliable: boolean, player: Player, payload: buffer)
			satStats.serverSendCalls += 1
			satStats.serverRawBytes += buffer.len(payload)
			rawChan.sendChannelToClient(reliable, player, payload)
		end,
		sendChannelReady = rawChan.sendChannelReady,
		onChannelReady = rawChan.onChannelReady,
	}
	Satset.start({
		batching = BenchmarkConfig.batching,
		channelTransport = wrappedChan,
	})
	local T = Satset.Types
	local satRel = Satset.defineChannel({
		name = "StateBenchRel",
		schema = { position = T.Vector3F16, health = T.u16, flags = T.u8 },
		unreliable = false,
		resyncInterval = 5,
	})
	local satUnrel = Satset.defineChannel({
		name = "StateBenchUnrel",
		schema = { position = T.Vector3F16, health = T.u16, flags = T.u8 },
		unreliable = true,
		resyncInterval = 5,
	})

	local Lync = require(ReplicatedStorage.Shared.modes.lync.lib)
	local LyncTransport = require(ReplicatedStorage.Shared.modes.lync.lib.channel.Transport)
	local lyncNet = Lync.define("satset_state", {
		Entities = Lync.replicate(Lync.struct({
			position = Lync.vec3(Lync.quant(-2048, 2048, 0.25)),
			health = Lync.int(0, 65535),
			flags = Lync.int(0, 255),
		})),
	})
	Lync.start()

	local jecs = require(script.Parent.vendor.jecs)
	local replecs = require(script.Parent.vendor.replecs)
	-- Replecs copies returned buffers immediately (cursor.luau:49), so scratch buffers avoid per-write allocations.
	local vecBuf = buffer.create(6)
	local u16Buf = buffer.create(2)
	local u8Buf = buffer.create(1)
	local vecSerdes = {
		bytespan = 6,
		includes_variants = false,
		serialize = function(v: Vector3)
			buffer.writeu16(vecBuf, 0, packF16(v.X))
			buffer.writeu16(vecBuf, 2, packF16(v.Y))
			buffer.writeu16(vecBuf, 4, packF16(v.Z))
			return vecBuf
		end,
		deserialize = function(b: buffer)
			return Vector3.new(
				unpackF16(buffer.readu16(b, 0)),
				unpackF16(buffer.readu16(b, 2)),
				unpackF16(buffer.readu16(b, 4))
			)
		end,
	}
	local u16Serdes = {
		bytespan = 2,
		includes_variants = false,
		serialize = function(v: number)
			buffer.writeu16(u16Buf, 0, v)
			return u16Buf
		end,
		deserialize = function(b: buffer)
			return buffer.readu16(b, 0)
		end,
	}
	local u8Serdes = {
		bytespan = 1,
		includes_variants = false,
		serialize = function(v: number)
			buffer.writeu8(u8Buf, 0, v)
			return u8Buf
		end,
		deserialize = function(b: buffer)
			return buffer.readu8(b, 0)
		end,
	}
	local world = jecs.world()
	local rComp = {
		Position = world:component(),
		Health = world:component(),
		Flags = world:component(),
		BenchId = world:component(),
	}
	world:set(rComp.Position, jecs.Name, "Position")
	world:set(rComp.Health, jecs.Name, "Health")
	world:set(rComp.Flags, jecs.Name, "Flags")
	world:set(rComp.BenchId, jecs.Name, "BenchId")
	world:add(rComp.Position, replecs.shared)
	world:add(rComp.Health, replecs.shared)
	world:add(rComp.Flags, replecs.shared)
	world:add(rComp.BenchId, replecs.shared)
	world:set(rComp.Position, replecs.serdes, vecSerdes)
	world:set(rComp.Health, replecs.serdes, u16Serdes)
	world:set(rComp.Flags, replecs.serdes, u8Serdes)
	world:set(rComp.BenchId, replecs.serdes, u16Serdes)

	local Charm = require(script.Parent.vendor.charm)
	local CharmSync = require(script.Parent.vendor.charm_sync)
	CharmSync.config.interval = -1
	CharmSync.config.preserveHistory = false
	CharmSync.config.fixArrays = false
	CharmSync.config.validatePatches = false

	local VNet = require(ReplicatedStorage.Shared.modes.virtualnet.lib)
	local VNetTransport = require(ReplicatedStorage.Shared.modes.virtualnet.lib.Runtime.Transport)
	VNet.configure({ validate = false, stats = false, earlyQueue = false })
	local vnetRep = VNet.replicator({
		name = "BenchStateVNet",
		entityId = "u16",
		validate = false,
		state = {
			position = VNet.t.qvec3_i16(16),
			health = "u16",
			flags = "u8",
		},
		reliable = true,
	})

	return {
		attrFolder = attrFolder,
		replecsRemote = replecsRemote,
		charmRemote = charmRemote,
		rawRemote = rawRemote,
		satStats = satStats,
		satRel = satRel,
		satUnrel = satUnrel,
		Lync = Lync,
		LyncTransport = LyncTransport,
		lyncNet = lyncNet,
		world = world,
		replecs = replecs,
		rComp = rComp,
		Charm = Charm,
		CharmSync = CharmSync,
		VNet = VNet,
		VNetTransport = VNetTransport,
		vnetRep = vnetRep,
	}
end

local function createServer()
	local s = buildShared()
	local sRep = s.replecs.create_server(s.world)
	sRep:init(s.world)
	local ReplicaServer = require(script.Parent.vendor.replica.ReplicaServer)
	local benchToken = ReplicaServer.Token("BenchState")
	local writeLibModule = script.Parent.ReplicaWriteLib

	local charmStats = { serverSendCalls = 0 }
	s.CharmSync.server.connect(function(target, payloads)
		charmStats.serverSendCalls += 1
		s.charmRemote:FireClient(target, payloads)
	end)

	local function makeAdapter(tool: string, player: Player)
		local satHandles = {}
		local rEntities = {}
		local rStats = { serverSendCalls = 0, serverRawBytes = 0 }
		local charmAtom = nil
		local charmCurMap = {}
		local charmKeys = {}
		local activeReplica = nil
		local replicaPending = nil
		local vnetTracked = {}
		local attrInstances = {}
		local rawPending = nil
		local rawStats = { serverSendCalls = 0 }
		local replicaStats = { serverSendCalls = 0 }

		if tool == "satset_reliable" or tool == "satset_unreliable" then
			local ch = if tool == "satset_reliable" then s.satRel else s.satUnrel
			return {
				setup = function(workload: string)
					local spec = CW.WORKLOADS[workload]
					table.clear(satHandles)
					for id = 1, spec.entityCount do
						satHandles[id] = ch:create(id, CW.initialState(id))
					end
					RunService.PostSimulation:Wait()
					RunService.PostSimulation:Wait()
				end,
				mutate = function(updates)
					for i = 1, #updates do
						local u = updates[i]
						local h = satHandles[u.id]
						h:set("position", u.position)
						if u.health ~= nil then
							h:set("health", u.health)
						end
						if u.flags ~= nil then
							h:set("flags", u.flags)
						end
					end
				end,
				flush = function()
					-- Satset flushes on PostSimulation right after Stepped.
				end,
				resetStats = function()
					s.satStats.serverSendCalls = 0
					s.satStats.serverRawBytes = 0
				end,
				getStats = function()
					return s.satStats.serverSendCalls, s.satStats.serverRawBytes
				end,
				teardown = function()
					for _, h in satHandles do
						h:destroy()
					end
					table.clear(satHandles)
					RunService.PostSimulation:Wait()
					RunService.PostSimulation:Wait()
				end,
			}
		elseif tool == "lync_set" then
			local sSet = s.lyncNet.Entities
			-- Lync Sync.update copies values immediately and does not retain the fields table.
			local patchP = { position = Vector3.zero }
			local patchPH = { position = Vector3.zero, health = 0 }
			local patchPF = { position = Vector3.zero, flags = 0 }
			local patchPHF = { position = Vector3.zero, health = 0, flags = 0 }
			return {
				setup = function(workload: string)
					local spec = CW.WORKLOADS[workload]
					for id = 1, spec.entityCount do
						sSet:add(id, CW.initialState(id))
					end
					-- Lifted flush cap so Lync sends the full frame batch instead of throttling.
					s.Lync.flush(1048576)
				end,
				mutate = function(updates)
					for i = 1, #updates do
						local u = updates[i]
						if u.health ~= nil and u.flags ~= nil then
							patchPHF.position = u.position
							patchPHF.health = u.health
							patchPHF.flags = u.flags
							sSet:update(u.id, patchPHF)
						elseif u.health ~= nil then
							patchPH.position = u.position
							patchPH.health = u.health
							sSet:update(u.id, patchPH)
						elseif u.flags ~= nil then
							patchPF.position = u.position
							patchPF.flags = u.flags
							sSet:update(u.id, patchPF)
						else
							patchP.position = u.position
							sSet:update(u.id, patchP)
						end
					end
				end,
				flush = function()
					s.Lync.flush(1048576)
				end,
				resetStats = function()
					s.LyncTransport.resetDebugStats()
				end,
				getStats = function()
					local st = s.LyncTransport.getDebugStats()
					return st.serverSendCalls or 0, st.serverRawBytes or 0
				end,
				teardown = function()
					sSet:clear()
					s.Lync.flush(1048576)
				end,
			}
		elseif tool == "replecs_jecs" then
			return {
				setup = function(workload: string)
					local spec = CW.WORKLOADS[workload]
					table.clear(rEntities)
					for id = 1, spec.entityCount do
						local st = CW.initialState(id)
						local ent = s.world:entity()
						s.world:set(ent, s.rComp.BenchId, id)
						s.world:set(ent, s.rComp.Position, st.position)
						s.world:set(ent, s.rComp.Health, st.health)
						s.world:set(ent, s.rComp.Flags, st.flags)
						sRep:set_networked(ent)
						sRep:set_once(ent, s.rComp.BenchId)
						sRep:set_reliable(ent, s.rComp.Position)
						sRep:set_reliable(ent, s.rComp.Health)
						sRep:set_reliable(ent, s.rComp.Flags)
						rEntities[id] = ent
					end
					-- Drain collect_updates() after mark_player_ready() so Replecs activates the client before get_full().
					sRep:mark_player_ready(player)
					for _ in sRep:collect_updates() do
					end
					local fullBuf, fullVariants = sRep:get_full(player)
					s.replecsRemote:FireClient(player, "full", fullBuf, fullVariants)
				end,
				mutate = function(updates)
					for i = 1, #updates do
						local u = updates[i]
						local ent = rEntities[u.id]
						s.world:set(ent, s.rComp.Position, u.position)
						if u.health ~= nil then
							s.world:set(ent, s.rComp.Health, u.health)
						end
						if u.flags ~= nil then
							s.world:set(ent, s.rComp.Flags, u.flags)
						end
					end
				end,
				flush = function()
					for target, buf, variants in sRep:collect_updates() do
						rStats.serverSendCalls += 1
						rStats.serverRawBytes += buffer.len(buf)
						if variants ~= nil then
							s.replecsRemote:FireClient(target, "delta", buf, variants)
						else
							s.replecsRemote:FireClient(target, "delta", buf)
						end
					end
				end,
				resetStats = function()
					rStats.serverSendCalls = 0
					rStats.serverRawBytes = 0
				end,
				getStats = function()
					return rStats.serverSendCalls, rStats.serverRawBytes
				end,
				teardown = function()
					for _, ent in rEntities do
						s.world:delete(ent)
					end
					table.clear(rEntities)
					for target, buf, variants in sRep:collect_updates() do
						if variants ~= nil then
							s.replecsRemote:FireClient(target, "delta", buf, variants)
						else
							s.replecsRemote:FireClient(target, "delta", buf)
						end
					end
				end,
			}
		elseif tool == "charm_sync" then
			return {
				setup = function(workload: string)
					local spec = CW.WORKLOADS[workload]
					charmKeys = table.create(spec.entityCount)
					charmCurMap = {}
					for id = 1, spec.entityCount do
						local k = tostring(id)
						charmKeys[id] = k
						charmCurMap[k] = CW.initialState(id)
					end
					charmAtom = s.Charm.atom(charmCurMap)
					s.CharmSync.server.addSignalsToClient(player, { entities = charmAtom })
					s.CharmSync.server.flush()
				end,
				mutate = function(updates)
					local nextMap = table.clone(charmCurMap)
					for i = 1, #updates do
						local u = updates[i]
						nextMap[charmKeys[u.id]] = {
							position = u.fullPosition,
							health = u.fullHealth,
							flags = u.fullFlags,
						}
					end
					charmCurMap = nextMap
					charmAtom(nextMap)
				end,
				flush = function()
					s.CharmSync.server.flush()
				end,
				resetStats = function()
					charmStats.serverSendCalls = 0
				end,
				getStats = function()
					return charmStats.serverSendCalls, nil
				end,
				teardown = function()
					s.CharmSync.server.removeClient(player)
					charmAtom = nil
					charmCurMap = {}
				end,
			}
		elseif tool == "replica" then
			local replicaBatch = {}
			return {
				setup = function(workload: string)
					while not ReplicaServer.ReadyPlayers[player] do
						RunService.Heartbeat:Wait()
					end
					local spec = CW.WORKLOADS[workload]
					local initEntities = table.create(spec.entityCount)
					for id = 1, spec.entityCount do
						initEntities[id] = CW.initialState(id)
					end
					replicaBatch = table.create(spec.activePerFrame)
					for i = 1, spec.activePerFrame do
						replicaBatch[i] = { i = 0, p = Vector3.zero }
					end
					activeReplica = ReplicaServer.New({
						Token = benchToken,
						Data = { entities = initEntities },
						WriteLib = writeLibModule,
					})
					activeReplica:Subscribe(player)
				end,
				mutate = function(updates)
					-- Replica:Write runs ApplyBatch and FireClient synchronously before returning.
					for i = 1, #updates do
						local u = updates[i]
						local entry = replicaBatch[i]
						entry.i = u.id
						entry.p = u.position
						entry.h = u.health
						entry.f = u.flags
					end
					replicaPending = replicaBatch
				end,
				flush = function()
					if replicaPending ~= nil and activeReplica ~= nil then
						replicaStats.serverSendCalls += 1
						activeReplica:Write("ApplyBatch", replicaPending)
						replicaPending = nil
					end
				end,
				resetStats = function()
					replicaStats.serverSendCalls = 0
				end,
				getStats = function()
					return replicaStats.serverSendCalls, nil
				end,
				teardown = function()
					if activeReplica ~= nil then
						activeReplica:Destroy()
						activeReplica = nil
					end
					table.clear(replicaBatch)
					replicaPending = nil
				end,
			}
		elseif tool == "virtualnet" then
			return {
				setup = function(workload: string)
					local spec = CW.WORKLOADS[workload]
					table.clear(vnetTracked)
					for id = 1, spec.entityCount do
						vnetTracked[id] = s.vnetRep:Track(id, CW.initialState(id))
					end
					s.vnetRep:Flush()
					s.VNet.flush()
				end,
				mutate = function(updates)
					for i = 1, #updates do
						local u = updates[i]
						s.vnetRep:Set(u.id, "position", u.position)
						if u.health ~= nil then
							s.vnetRep:Set(u.id, "health", u.health)
						end
						if u.flags ~= nil then
							s.vnetRep:Set(u.id, "flags", u.flags)
						end
					end
				end,
				flush = function()
					s.vnetRep:Flush()
					s.VNet.flush()
				end,
				resetStats = function()
					s.VNetTransport.resetDebugStats()
				end,
				getStats = function()
					local st = s.VNetTransport.getDebugStats()
					return st.serverSendCalls or 0, st.serverRawBytes or 0
				end,
				teardown = function()
					for id in vnetTracked do
						s.vnetRep:Untrack(id)
					end
					table.clear(vnetTracked)
					s.VNet.flush()
				end,
			}
		elseif tool == "roblox_attributes" then
			return {
				setup = function(workload: string)
					local spec = CW.WORKLOADS[workload]
					table.clear(attrInstances)
					for id = 1, spec.entityCount do
						local st = CW.initialState(id)
						local inst = Instance.new("Configuration")
						inst.Name = tostring(id)
						inst:SetAttribute("Health", st.health)
						inst:SetAttribute("Flags", st.flags)
						inst:SetAttribute("Position", st.position)
						inst.Parent = s.attrFolder
						attrInstances[id] = inst
					end
					RunService.PostSimulation:Wait()
					RunService.PostSimulation:Wait()
				end,
				mutate = function(updates)
					for i = 1, #updates do
						local u = updates[i]
						local inst = attrInstances[u.id]
						if u.health ~= nil then
							inst:SetAttribute("Health", u.health)
						end
						if u.flags ~= nil then
							inst:SetAttribute("Flags", u.flags)
						end
						inst:SetAttribute("Position", u.position)
					end
				end,
				flush = function() end,
				resetStats = function() end,
				getStats = function()
					return 0, nil
				end,
				teardown = function()
					s.attrFolder:ClearAllChildren()
					table.clear(attrInstances)
					RunService.PostSimulation:Wait()
					RunService.PostSimulation:Wait()
				end,
			}
		elseif tool == "raw_delta" then
			local rawBatch = {}
			return {
				setup = function(workload: string)
					local spec = CW.WORKLOADS[workload]
					local initSnapshot = table.create(spec.entityCount)
					for id = 1, spec.entityCount do
						local st = CW.initialState(id)
						initSnapshot[id] = { id = id, position = st.position, health = st.health, flags = st.flags }
					end
					rawBatch = table.create(spec.activePerFrame)
					for i = 1, spec.activePerFrame do
						rawBatch[i] = { id = 0, position = Vector3.zero }
					end
					rawPending = nil
					s.rawRemote:FireAllClients(initSnapshot)
				end,
				mutate = function(updates)
					for i = 1, #updates do
						local u = updates[i]
						local entry = rawBatch[i]
						entry.id = u.id
						entry.position = u.position
						entry.health = u.health
						entry.flags = u.flags
					end
					rawPending = rawBatch
				end,
				flush = function()
					if rawPending ~= nil then
						rawStats.serverSendCalls += 1
						s.rawRemote:FireAllClients(rawPending)
						rawPending = nil
					end
				end,
				resetStats = function()
					rawStats.serverSendCalls = 0
				end,
				getStats = function()
					return rawStats.serverSendCalls, nil
				end,
				teardown = function()
					table.clear(rawBatch)
					rawPending = nil
				end,
			}
		end
		error(`Unknown channel tool: {tool}`)
	end

	return {
		makeAdapter = makeAdapter,
	}
end

local function createClient(onEntity: (tool: string, id: number, state: any) -> ())
	local s = buildShared()
	local cRep = s.replecs.create_client(s.world)
	cRep:init(s.world)
	local ReplicaClient = require(script.Parent.vendor.replica.ReplicaClient)

	s.satRel:subscribe(function(id, state)
		onEntity("satset_reliable", id, state)
	end)
	s.satUnrel:subscribe(function(id, state)
		onEntity("satset_unreliable", id, state)
	end)

	s.lyncNet.Entities:onAdded(function(id, rec)
		onEntity("lync_set", id, rec)
	end)
	s.lyncNet.Entities:onChanged(function(id, rec)
		onEntity("lync_set", id, rec)
	end)

	local replecsStates = {}
	local touched = {}
	local touchedSet = {}
	local function markTouched(ent)
		if not touchedSet[ent] then
			touchedSet[ent] = true
			table.insert(touched, ent)
		end
	end
	s.world:added(s.rComp.Position, markTouched)
	s.world:changed(s.rComp.Position, markTouched)
	s.replecsRemote.OnClientEvent:Connect(function(kind, buf, variants)
		if kind == "full" then
			cRep:apply_full(buf, variants)
		else
			cRep:apply_updates(buf, variants)
		end
		for i = 1, #touched do
			local ent = touched[i]
			touchedSet[ent] = nil
			local id = s.world:get(ent, s.rComp.BenchId)
			if id ~= nil then
				local pos = s.world:get(ent, s.rComp.Position)
				local hp = s.world:get(ent, s.rComp.Health)
				local fl = s.world:get(ent, s.rComp.Flags)
				local st = replecsStates[id]
				if st == nil then
					st = { position = pos, health = hp, flags = fl }
					replecsStates[id] = st
				else
					st.position = pos
					st.health = hp
					st.flags = fl
				end
				onEntity("replecs_jecs", id, st)
			end
		end
		table.clear(touched)
	end)

	local charmClientAtom = s.Charm.atom({})
	s.CharmSync.client.addSignals({ entities = charmClientAtom })
	s.charmRemote.OnClientEvent:Connect(function(payloads)
		s.CharmSync.client.patch(payloads)
		local current = charmClientAtom()
		for i = 1, #payloads do
			local entPatch = payloads[i].data and payloads[i].data.entities
			if entPatch ~= nil then
				for k in entPatch do
					local id = tonumber(k)
					local st = current[k]
					if id ~= nil and st ~= nil then
						onEntity("charm_sync", id, st)
					end
				end
			end
		end
	end)

	ReplicaClient.OnNew("BenchState", function(replica)
		for id, st in replica.Data.entities do
			onEntity("replica", id, st)
		end
		replica:OnWrite("ApplyBatch", function(batch)
			local entities = replica.Data.entities
			for i = 1, #batch do
				local id = batch[i].i
				local st = entities[id]
				if st ~= nil then
					onEntity("replica", id, st)
				end
			end
		end)
	end)
	ReplicaClient.RequestData()

	local vnetStates = {}
	s.vnetRep.packet.onDelta(function(entityId, changes)
		local st = vnetStates[entityId]
		if st == nil then
			st = { position = changes.position, health = changes.health, flags = changes.flags }
			vnetStates[entityId] = st
		else
			if changes.position ~= nil then
				st.position = changes.position
			end
			if changes.health ~= nil then
				st.health = changes.health
			end
			if changes.flags ~= nil then
				st.flags = changes.flags
			end
		end
		onEntity("virtualnet", entityId, st)
	end)

	-- Coalesce per-attribute signals via task.defer so each entity reports once per frame after all fields apply.
	local dirtyAttr: { [number]: Instance } = {}
	local attrStates = {}
	local attrFlushQueued = false
	local function reportAttr(id: number, inst: Instance)
		local pos = inst:GetAttribute("Position")
		local hp = inst:GetAttribute("Health")
		local fl = inst:GetAttribute("Flags")
		if pos ~= nil and hp ~= nil and fl ~= nil then
			local st = attrStates[id]
			if st == nil then
				st = { position = pos :: Vector3, health = hp :: number, flags = fl :: number }
				attrStates[id] = st
			else
				st.position = pos :: Vector3
				st.health = hp :: number
				st.flags = fl :: number
			end
			onEntity("roblox_attributes", id, st)
		end
	end
	local function flushAttributes()
		attrFlushQueued = false
		for id, inst in dirtyAttr do
			dirtyAttr[id] = nil
			reportAttr(id, inst)
		end
	end
	local function bindAttr(inst: Instance)
		local id = tonumber(inst.Name)
		if id == nil then
			return
		end
		reportAttr(id, inst)
		inst.AttributeChanged:Connect(function()
			dirtyAttr[id] = inst
			if not attrFlushQueued then
				attrFlushQueued = true
				task.defer(flushAttributes)
			end
		end)
	end
	for _, child in s.attrFolder:GetChildren() do
		bindAttr(child)
	end
	s.attrFolder.ChildAdded:Connect(bindAttr)

	local rawStates = {}
	s.rawRemote.OnClientEvent:Connect(function(patch)
		for i = 1, #patch do
			local delta = patch[i]
			local id = delta.id
			local st = rawStates[id]
			if st == nil then
				st = { position = delta.position, health = delta.health, flags = delta.flags }
				rawStates[id] = st
			else
				if delta.position ~= nil then
					st.position = delta.position
				end
				if delta.health ~= nil then
					st.health = delta.health
				end
				if delta.flags ~= nil then
					st.flags = delta.flags
				end
			end
			onEntity("raw_delta", id, st)
		end
	end)

	return {
		clearClientState = function(tool: string)
			if tool == "replecs_jecs" then
				table.clear(replecsStates)
			elseif tool == "virtualnet" then
				table.clear(vnetStates)
			elseif tool == "roblox_attributes" then
				table.clear(dirtyAttr)
				table.clear(attrStates)
				attrFlushQueued = false
			elseif tool == "raw_delta" then
				table.clear(rawStates)
			end
		end,
	}
end

return {
	TOOL_ORDER = TOOL_ORDER,
	BUFFER_TOOLS = BUFFER_TOOLS,
	createServer = createServer,
	createClient = createClient,
}
