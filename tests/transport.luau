local MockTransport = require("./MockTransport")
local Transport = require("../src/Core/Transport")

local invalidOk, invalidError = pcall(Transport.assertValid, {})
assert(
	not invalidOk and string.find(tostring(invalidError), "sendToServer", 1, true) ~= nil,
	"transport validation accepted an incomplete transport"
)

local function payload(value: number): buffer
	local b = buffer.create(1)
	buffer.writeu8(b, 0, value)
	return b
end

local function valueOf(b: buffer): number
	return buffer.readu8(b, 0)
end

local network = MockTransport.new()
local server = Transport.assertValid(network:server())
local alice = { name = "alice" }
local bob = { name = "bob" }
local aliceTransport = Transport.assertValid(network:addClient(alice))
local bobTransport = Transport.assertValid(network:addClient(bob))

local serverReliable = {}
local serverUnreliable = {}
server:onServer(true, function(player, b)
	table.insert(serverReliable, { player, valueOf(b) })
end)
server:onServer(false, function(player, b)
	table.insert(serverUnreliable, { player, valueOf(b) })
end)

aliceTransport:sendToServer(true, payload(11))
bobTransport:sendToServer(false, payload(22))

assert(serverReliable[1][1] == alice and serverReliable[1][2] == 11, "reliable client-to-server routing failed")
assert(serverUnreliable[1][1] == bob and serverUnreliable[1][2] == 22, "unreliable client-to-server routing failed")

local aliceReceived = {}
local bobReceived = {}
local aliceUnreliable = {}
local bobUnreliable = {}
aliceTransport:onClient(true, function(b)
	table.insert(aliceReceived, valueOf(b))
end)
local bobConnection = bobTransport:onClient(true, function(b)
	table.insert(bobReceived, valueOf(b))
end)
aliceTransport:onClient(false, function(b)
	table.insert(aliceUnreliable, valueOf(b))
end)
bobTransport:onClient(false, function(b)
	table.insert(bobUnreliable, valueOf(b))
end)

server:sendToClient(true, alice, payload(33))
server:sendToAllClients(true, payload(44))
server:sendToClient(false, bob, payload(45))
server:sendToAllClients(false, payload(99))

assert(aliceReceived[1] == 33 and aliceReceived[2] == 44, "targeted send or broadcast missed alice")
assert(#bobReceived == 1 and bobReceived[1] == 44, "broadcast missed bob")
assert(
	#bobUnreliable == 2 and bobUnreliable[1] == 45 and bobUnreliable[2] == 99,
	"unreliable send or broadcast missed bob"
)
assert(#aliceUnreliable == 1 and aliceUnreliable[1] == 99, "unreliable broadcast missed alice")

bobConnection:Disconnect()
server:sendToClient(true, bob, payload(55))
assert(#bobReceived == 1, "disconnected listener still received data")

network:removeClient(bob)
local ok = pcall(function()
	server:sendToClient(true, bob, payload(66))
end)
assert(not ok, "removed mock player still received a targeted send")

local removedClientOk = pcall(function()
	bobTransport:sendToServer(true, payload(77))
end)
assert(not removedClientOk, "removed mock player still sent data")

local stats = network:getStats()
assert(stats.clientToServerSends == 2, "client-to-server send count mismatch")
assert(stats.targetedSends == 3, "targeted send count mismatch")
assert(stats.broadcastSends == 2, "broadcast send count mismatch")
assert(stats.bytesSent == 9, "delivered byte count mismatch")

-- Runtime-agnostic boot modes, hybrid remote isolation, atomic start, and pre-init guards
do
	local fs = require("@lune/fs")
	local luau = require("@lune/luau")

	local okChEmpty, errChEmpty = pcall(Transport.assertValidChannel, {})
	assert(
		not okChEmpty and string.find(tostring(errChEmpty), "sendChannel", 1, true) ~= nil,
		"channel transport validation accepted missing sendChannel"
	)
	local okChOn, errChOn = pcall(Transport.assertValidChannel, { sendChannel = function() end })
	assert(
		not okChOn and string.find(tostring(errChOn), "onChannel", 1, true) ~= nil,
		"channel transport validation accepted missing onChannel"
	)
	local validCh = { sendChannel = function() end, onChannel = function() end }
	assert(Transport.assertValidChannel(validCh) == validCh, "valid channel transport rejected")
	local okOpt1, errOpt1 = pcall(Transport.assertValidChannel, {
		sendChannel = function() end,
		onChannel = function() end,
		sendChannelToClient = 123,
	})
	assert(
		not okOpt1 and string.find(tostring(errOpt1), "sendChannelToClient", 1, true) ~= nil,
		"channel transport validation accepted non-function sendChannelToClient"
	)
	local okOpt2, errOpt2 = pcall(Transport.assertValidChannel, {
		sendChannel = function() end,
		onChannel = function() end,
		sendChannelReady = "bad",
	})
	assert(
		not okOpt2 and string.find(tostring(errOpt2), "sendChannelReady", 1, true) ~= nil,
		"channel transport validation accepted non-function sendChannelReady"
	)
	local okOpt3, errOpt3 = pcall(Transport.assertValidChannel, {
		sendChannel = function() end,
		onChannel = function() end,
		onChannelReady = true,
	})
	assert(
		not okOpt3 and string.find(tostring(errOpt3), "onChannelReady", 1, true) ~= nil,
		"channel transport validation accepted non-function onChannelReady"
	)

	local modulePaths = {
		{ key = "Sanitizer", path = "src/Serialization/Sanitizer.luau" },
		{ key = "Types", path = "src/Types/init.luau" },
		{ key = "SchemaCompiler", path = "src/Serialization/SchemaCompiler.luau" },
		{ key = "Serializer", path = "src/Serialization/Serializer.luau" },
		{ key = "Transport", path = "src/Core/Transport.luau" },
		{ key = "Bridge", path = "src/Core/Bridge.luau" },
		{ key = "Batcher", path = "src/Core/Batcher.luau" },
		{ key = "Connection", path = "src/Core/Connection.luau" },
		{ key = "Guard", path = "src/Core/Guard.luau" },
		{ key = "Group", path = "src/Networking/Group.luau" },
		{ key = "Audience", path = "src/Networking/Audience.luau" },
		{ key = "Channel", path = "src/Networking/Channel.luau" },
		{ key = "Packet", path = "src/Networking/Packet.luau" },
		{ key = "Init", path = "src/init.luau" },
	}
	local chunks: { [string]: any } = {}
	for _, entry in modulePaths do
		chunks[entry.key] = luau.compile(fs.readFile(entry.path))
	end

	local function makeSignal()
		local cbs: { (...any) -> () } = {}
		return {
			Connect = function(_, cb)
				table.insert(cbs, cb)
				return { Disconnect = function() end }
			end,
			fire = function(_, ...)
				for _, cb in cbs do
					cb(...)
				end
			end,
		}
	end

	local function makeMockRS()
		local children: { [string]: any } = {}
		local mockRemotePlayer = { name = "remote-player" }
		local function makeNode(className: string, name: string?)
			local nodeChildren: { [string]: any } = {}
			local onServerEvent = makeSignal()
			local onClientEvent = makeSignal()
			local node: any = {
				Name = name or className,
				ClassName = className,
				OnServerEvent = onServerEvent,
				OnClientEvent = onClientEvent,
				IsA = function(self, cls: string)
					return self.ClassName == cls
				end,
				FindFirstChild = function(_, childName: string)
					return nodeChildren[childName]
				end,
				WaitForChild = function(_, childName: string)
					return nodeChildren[childName]
				end,
				FireServer = function(_, payload)
					onServerEvent:fire(mockRemotePlayer, payload)
				end,
				FireClient = function(_, _player, payload)
					onClientEvent:fire(payload)
				end,
				FireAllClients = function(_, payload)
					onClientEvent:fire(payload)
				end,
			}
			return setmetatable(node, {
				__newindex = function(t, k, v)
					if k == "Parent" then
						if v then
							v._children[rawget(t, "Name")] = t
						end
						rawset(t, "_parent", v)
						return
					end
					rawset(t, k, v)
				end,
				__index = { _children = nodeChildren },
			})
		end
		local rs = {
			_children = children,
			FindFirstChild = function(_, childName: string)
				return children[childName]
			end,
			WaitForChild = function(_, childName: string)
				return children[childName]
			end,
		}
		local instanceApi = {
			new = function(className: string)
				return makeNode(className)
			end,
		}
		return rs, instanceApi
	end

	local function loadSatset(isServer: boolean, players: { any }, rs: any, instanceApi: any, forbidRS: boolean)
		local postSim = makeSignal()
		local playerRemoving = makeSignal()
		local deferred: { () -> () } = {}
		local rsHits = 0
		local instHits = 0
		local env = table.clone(getfenv(0) :: any)
		env.print = function() end
		env.warn = function() end
		env.task = {
			defer = function(fn: () -> ())
				table.insert(deferred, fn)
			end,
		}
		env.Instance = {
			new = function(cls: string)
				instHits += 1
				if forbidRS then
					error("Instance.new called in runtime-agnostic mode")
				end
				return instanceApi.new(cls)
			end,
		}
		env.game = {
			GetService = function(_, serviceName: string)
				if serviceName == "RunService" then
					return {
						IsServer = function()
							return isServer
						end,
						IsClient = function()
							return not isServer
						end,
						IsStudio = function()
							return true
						end,
						PostSimulation = postSim,
					}
				elseif serviceName == "Players" then
					return {
						GetPlayers = function()
							return players
						end,
						PlayerRemoving = playerRemoving,
					}
				elseif serviceName == "ReplicatedStorage" then
					rsHits += 1
					if forbidRS then
						error("ReplicatedStorage accessed in runtime-agnostic mode")
					end
					return rs
				end
				error(`unexpected service {serviceName}`)
			end,
		}

		local serializationDir: any = {}
		local typesNode: any = {}
		local coreDir: any = {}
		local networkingDir: any = {}
		local rootDir: any = {
			Types = typesNode,
			Serialization = serializationDir,
			Core = coreDir,
			Networking = networkingDir,
		}
		serializationDir.Parent = rootDir
		coreDir.Parent = rootDir
		networkingDir.Parent = rootDir

		local scriptNode = { Parent = rootDir }
		env.script = scriptNode
		env.require = function(target: any)
			if typeof(target) == "table" and target.__module then
				return target.__module
			end
			error(`unexpected require {tostring(target)}`)
		end

		local function loadMod(key: string, parent: any, selfTable: any?)
			scriptNode.Parent = parent
			if selfTable then
				for k, v in selfTable do
					scriptNode[k] = v
				end
			else
				for k in table.clone(scriptNode) do
					if k ~= "Parent" then
						scriptNode[k] = nil
					end
				end
			end
			return luau.load(chunks[key], { environment = env })()
		end

		local sanitizerMod = loadMod("Sanitizer", serializationDir)
		serializationDir.Sanitizer = { __module = sanitizerMod }
		local typesMod = loadMod("Types", rootDir)
		typesNode.__module = typesMod
		local schemaMod = loadMod("SchemaCompiler", serializationDir)
		serializationDir.SchemaCompiler = { __module = schemaMod }
		local serializerMod = loadMod("Serializer", serializationDir)
		serializationDir.Serializer = { __module = serializerMod }
		local transportMod = loadMod("Transport", coreDir)
		coreDir.Transport = { __module = transportMod }
		local bridgeMod = loadMod("Bridge", coreDir)
		coreDir.Bridge = { __module = bridgeMod }
		local batcherMod = loadMod("Batcher", coreDir)
		coreDir.Batcher = { __module = batcherMod }
		local connectionMod = loadMod("Connection", coreDir)
		coreDir.Connection = { __module = connectionMod }
		local guardMod = loadMod("Guard", coreDir)
		coreDir.Guard = { __module = guardMod }
		local groupMod = loadMod("Group", networkingDir)
		networkingDir.Group = { __module = groupMod }
		local audienceMod = loadMod("Audience", networkingDir)
		networkingDir.Audience = { __module = audienceMod }
		local channelMod = loadMod("Channel", networkingDir)
		networkingDir.Channel = { __module = channelMod }
		local packetMod = loadMod("Packet", networkingDir)
		networkingDir.Packet = { __module = packetMod }
		local satsetMod = loadMod("Init", rootDir, {
			Types = typesNode,
			Serialization = serializationDir,
			Core = coreDir,
			Networking = networkingDir,
		})

		return {
			Satset = satsetMod,
			Bridge = bridgeMod,
			Channel = channelMod,
			flush = function()
				postSim:fire()
			end,
			drainDeferred = function()
				while #deferred > 0 do
					local fn = table.remove(deferred, 1) :: () -> ()
					fn()
				end
			end,
			firePlayerRemoving = function(player: any)
				playerRemoving:fire(player)
			end,
			getRsHits = function()
				return rsHits
			end,
			getInstHits = function()
				return instHits
			end,
		}
	end

	-- Pre-init Bridge channel guard
	do
		local srv = loadSatset(true, {}, nil, nil, true)
		local okSend, errSend = pcall(srv.Bridge.sendChannel, true, buffer.create(1))
		assert(
			not okSend and string.find(tostring(errSend), "Bridge.init() must run", 1, true) ~= nil,
			"Bridge.sendChannel did not guard uninitialized call"
		)
		local okOn, errOn = pcall(srv.Bridge.onChannel, true, function() end)
		assert(
			not okOn and string.find(tostring(errOn), "Bridge.init() must run", 1, true) ~= nil,
			"Bridge.onChannel did not guard uninitialized call"
		)
	end

	-- Full runtime-agnostic mode with throwing ReplicatedStorage and Instance.new
	do
		local net = MockTransport.new()
		local pAlice: any = { name = "alice" }
		local pBob: any = { name = "bob" }
		local players = { pAlice, pBob }
		local srv = loadSatset(true, players, nil, nil, true)
		local cliA = loadSatset(false, players, nil, nil, true)
		local cliB = loadSatset(false, players, nil, nil, true)
		local srvT = net:server()
		local cliAT = net:addClient(pAlice)
		local cliBT = net:addClient(pBob)

		srv.Satset.start({ transport = srvT, channelTransport = srvT:channelTransport() })
		cliA.Satset.start({ transport = cliAT, channelTransport = cliAT:channelTransport() })
		cliB.Satset.start({ transport = cliBT, channelTransport = cliBT:channelTransport() })

		local function mkDefs(S: any)
			return {
				rel = S.definePacket({ name = "R", schema = { v = S.Types.u8 }, reliable = true }),
				unrel = S.definePacket({ name = "U", schema = { v = S.Types.u8 }, reliable = false }),
				chRel = S.defineChannel({
					name = "CR",
					schema = { hp = S.Types.u8 },
					unreliable = false,
					resyncInterval = math.huge,
				}),
				chUnrel = S.defineChannel({
					name = "CU",
					schema = { sp = S.Types.u8 },
					unreliable = true,
					resyncInterval = math.huge,
				}),
			}
		end

		local sDefs = mkDefs(srv.Satset)
		local aDefs = mkDefs(cliA.Satset)
		local bDefs = mkDefs(cliB.Satset)

		local srvGot = { rel = {}, unrel = {} }
		sDefs.rel:listenServer(function(_, d)
			table.insert(srvGot.rel, d.v)
		end)
		sDefs.unrel:listenServer(function(_, d)
			table.insert(srvGot.unrel, d.v)
		end)

		local aGot = { rel = {}, unrel = {}, chRel = {}, chUnrel = {} }
		local bGot = { rel = {}, unrel = {}, chRel = {}, chUnrel = {} }
		aDefs.rel:listen(function(d)
			table.insert(aGot.rel, d.v)
		end)
		bDefs.rel:listen(function(d)
			table.insert(bGot.rel, d.v)
		end)
		aDefs.unrel:listen(function(d)
			table.insert(aGot.unrel, d.v)
		end)
		bDefs.unrel:listen(function(d)
			table.insert(bGot.unrel, d.v)
		end)
		aDefs.chRel:subscribe(function(_, st)
			table.insert(aGot.chRel, st.hp)
		end)
		bDefs.chRel:subscribe(function(_, st)
			table.insert(bGot.chRel, st.hp)
		end)
		aDefs.chUnrel:subscribe(function(_, st)
			table.insert(aGot.chUnrel, st.sp)
		end)
		bDefs.chUnrel:subscribe(function(_, st)
			table.insert(bGot.chUnrel, st.sp)
		end)

		aDefs.rel:fireServer({ v = 10 })
		aDefs.unrel:fireServer({ v = 20 })
		cliA.flush()
		assert(srvGot.rel[1] == 10 and srvGot.unrel[1] == 20, "full-injected fireServer roundtrip failed")

		sDefs.rel:fireClient(pAlice, { v = 30 })
		sDefs.rel:fireAllClients({ v = 40 })
		sDefs.rel:fireAllExcept(pAlice, { v = 50 })
		sDefs.unrel:fireClient(pAlice, { v = 60 })
		local eRel = sDefs.chRel:create(1, { hp = 95 })
		local eUnrel = sDefs.chUnrel:create(2, { sp = 7 })
		srv.flush()
		eRel:set("hp", 82)
		eUnrel:set("sp", 9)
		srv.flush()

		assert(#aGot.rel == 2 and aGot.rel[1] == 30 and aGot.rel[2] == 40, "full-injected alice reliable mismatch")
		assert(#bGot.rel == 2 and bGot.rel[1] == 50 and bGot.rel[2] == 40, "full-injected bob reliable mismatch")
		assert(aGot.unrel[1] == 60 and #bGot.unrel == 0, "full-injected unreliable mismatch")
		assert(aGot.chRel[1] == 95 and aGot.chRel[2] == 82, "full-injected reliable channel mismatch")
		assert(bGot.chUnrel[1] == 7 and bGot.chUnrel[2] == 9, "full-injected unreliable channel mismatch")

		-- late joiner hydrates through injected channelTransport without touching ReplicatedStorage
		local pLate: any = { name = "late" }
		table.insert(players, pLate)
		local cliLate = loadSatset(false, players, nil, nil, true)
		local cliLateT = net:addClient(pLate)
		cliLate.Satset.start({ transport = cliLateT, channelTransport = cliLateT:channelTransport() })
		local lDefs = mkDefs(cliLate.Satset)
		local lateGot = { chRel = {}, chUnrel = {} }
		lDefs.chRel:subscribe(function(_, st)
			table.insert(lateGot.chRel, st.hp)
		end)
		lDefs.chUnrel:subscribe(function(_, st)
			table.insert(lateGot.chUnrel, st.sp)
		end)
		cliLate.Channel.requestSync()
		cliLate.Channel.requestSync() -- duplicate ready is ignored
		assert(
			#lateGot.chRel == 1 and lateGot.chRel[1] == 82,
			"full-injected late joiner missed reliable channel snapshot"
		)
		assert(
			#lateGot.chUnrel == 1 and lateGot.chUnrel[1] == 9,
			"full-injected late joiner missed unreliable channel snapshot"
		)
		assert(
			srv.getRsHits() == 0
				and srv.getInstHits() == 0
				and cliA.getRsHits() == 0
				and cliA.getInstHits() == 0
				and cliB.getRsHits() == 0
				and cliB.getInstHits() == 0
				and cliLate.getRsHits() == 0
				and cliLate.getInstHits() == 0,
			"runtime-agnostic mode touched ReplicatedStorage or Instance.new"
		)
	end

	-- Atomic start failure leaves Satset uninitialized so a valid retry succeeds
	do
		local net = MockTransport.new()
		local srv = loadSatset(true, {}, nil, nil, true)
		local cli = loadSatset(false, {}, nil, nil, true)
		local srvT = net:server()
		local p: any = { name = "retry" }
		local cliT = net:addClient(p)

		assert(not pcall(srv.Satset.start, { transport = {} }), "invalid packet transport must fail Satset.start")
		assert(
			not pcall(srv.Satset.start, { transport = srvT, channelTransport = {} }),
			"invalid channelTransport must fail Satset.start"
		)

		srv.Satset.start({ transport = srvT, channelTransport = srvT:channelTransport() })
		cli.Satset.start({ transport = cliT, channelTransport = cliT:channelTransport() })
		local sPkt =
			srv.Satset.definePacket({ name = "RetryPkt", schema = { x = srv.Satset.Types.u8 }, reliable = true })
		local cPkt =
			cli.Satset.definePacket({ name = "RetryPkt", schema = { x = cli.Satset.Types.u8 }, reliable = true })
		local sCh = srv.Satset.defineChannel({
			name = "RetryCh",
			schema = { y = srv.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local cCh = cli.Satset.defineChannel({
			name = "RetryCh",
			schema = { y = cli.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local gotP, gotC = 0, 0
		sPkt:listenServer(function(_, d)
			gotP = d.x
		end)
		cCh:subscribe(function(_, st)
			gotC = st.y
		end)
		cPkt:fireServer({ x = 77 })
		cli.flush()
		sCh:create(1, { y = 88 })
		srv.flush()
		assert(gotP == 77 and gotC == 88, "valid retry after failed Satset.start did not work")
	end

	-- Pre-mounted Channel.mount plus injected packet transport keeps first mount and skips ReplicatedStorage
	do
		local net = MockTransport.new()
		local p: any = { name = "pre" }
		local srv = loadSatset(true, { p }, nil, nil, true)
		local cli = loadSatset(false, { p }, nil, nil, true)
		local srvT = net:server()
		local cliT = net:addClient(p)

		local customSends = 0
		local srvCh = srvT:channelTransport()
		srv.Channel.mount({
			sendChannel = function(reliable, payload)
				customSends += 1
				srvCh.sendChannel(reliable, payload)
			end,
			onChannel = srvCh.onChannel,
		})
		cli.Channel.mount(cliT:channelTransport())

		srv.Satset.start({ transport = srvT })
		cli.Satset.start({ transport = cliT })

		local sCh = srv.Satset.defineChannel({
			name = "PreCh",
			schema = { hp = srv.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local cCh = cli.Satset.defineChannel({
			name = "PreCh",
			schema = { hp = cli.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local gotHp = 0
		cCh:subscribe(function(_, st)
			gotHp = st.hp
		end)
		sCh:create(5, { hp = 61 })
		srv.flush()
		assert(customSends == 1 and gotHp == 61, "pre-mounted channel adapter was overwritten or skipped")
		assert(
			srv.getRsHits() == 0 and srv.getInstHits() == 0 and cli.getRsHits() == 0 and cli.getInstHits() == 0,
			"pre-mounted injected mode touched ReplicatedStorage or Instance.new"
		)
	end

	-- Hybrid mode creates only channel remotes and keeps packets on injected transport
	do
		local net = MockTransport.new()
		local p: any = { name = "hybrid" }
		local rs, inst = makeMockRS()
		local srv = loadSatset(true, { p }, rs, inst, false)
		local cli = loadSatset(false, { p }, rs, inst, false)
		local srvT = net:server()
		local cliT = net:addClient(p)

		srv.Satset.start({ transport = srvT })
		cli.Satset.start({ transport = cliT })

		local folder = rs._children.__SatsetBridge
		assert(folder ~= nil, "hybrid mode did not create __SatsetBridge")
		assert(folder._children.__SatsetChannelReliable ~= nil, "hybrid mode missing __SatsetChannelReliable")
		assert(folder._children.__SatsetChannelUnreliable ~= nil, "hybrid mode missing __SatsetChannelUnreliable")
		assert(folder._children.__SatsetReliable == nil, "hybrid mode must not create __SatsetReliable")
		assert(folder._children.__SatsetUnreliable == nil, "hybrid mode must not create __SatsetUnreliable")

		local sPkt = srv.Satset.definePacket({ name = "HPkt", schema = { v = srv.Satset.Types.u8 }, reliable = true })
		local cPkt = cli.Satset.definePacket({ name = "HPkt", schema = { v = cli.Satset.Types.u8 }, reliable = true })
		local sCh = srv.Satset.defineChannel({
			name = "HCh",
			schema = { hp = srv.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local cCh = cli.Satset.defineChannel({
			name = "HCh",
			schema = { hp = cli.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local gotPkt, gotCh = 0, 0
		sPkt:listenServer(function(_, d)
			gotPkt = d.v
		end)
		cCh:subscribe(function(_, st)
			gotCh = st.hp
		end)
		cPkt:fireServer({ v = 33 })
		cli.flush()
		sCh:create(9, { hp = 44 })
		srv.flush()
		assert(gotPkt == 33 and gotCh == 44, "hybrid mode packet or channel delivery failed")
	end

	-- Default Roblox mode creates all four remotes and delivers packets and channels
	do
		local rs, inst = makeMockRS()
		local srv = loadSatset(true, {}, rs, inst, false)
		local cli = loadSatset(false, {}, rs, inst, false)
		srv.Satset.start()
		cli.Satset.start()

		local folder = rs._children.__SatsetBridge
		assert(folder ~= nil, "default mode did not create __SatsetBridge")
		assert(folder._children.__SatsetReliable ~= nil, "default mode missing __SatsetReliable")
		assert(folder._children.__SatsetUnreliable ~= nil, "default mode missing __SatsetUnreliable")
		assert(folder._children.__SatsetChannelReliable ~= nil, "default mode missing __SatsetChannelReliable")
		assert(folder._children.__SatsetChannelUnreliable ~= nil, "default mode missing __SatsetChannelUnreliable")

		local sPkt = srv.Satset.definePacket({ name = "DPkt", schema = { v = srv.Satset.Types.u8 }, reliable = true })
		local cPkt = cli.Satset.definePacket({ name = "DPkt", schema = { v = cli.Satset.Types.u8 }, reliable = true })
		local sCh = srv.Satset.defineChannel({
			name = "DCh",
			schema = { hp = srv.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local cCh = cli.Satset.defineChannel({
			name = "DCh",
			schema = { hp = cli.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local gotPkt, gotCh = 0, 0
		sPkt:listenServer(function(_, d)
			gotPkt = d.v
		end)
		cCh:subscribe(function(_, st)
			gotCh = st.hp
		end)
		cPkt:fireServer({ v = 55 })
		cli.flush()
		sCh:create(3, { hp = 66 })
		srv.flush()
		assert(gotPkt == 55 and gotCh == 66, "default Roblox mode packet or channel delivery failed")

		-- End-to-end Bridge auto-ready (task.defer), FireClient hydration, anti-spam, and PlayerRemoving cleanup
		local lateCli = loadSatset(false, {}, rs, inst, false)
		lateCli.Satset.start()
		local lateCh = lateCli.Satset.defineChannel({
			name = "DCh",
			schema = { hp = lateCli.Satset.Types.u8 },
			unreliable = false,
			resyncInterval = math.huge,
		})
		local lateGot = 0
		lateCh:subscribe(function(_, st)
			lateGot = st.hp
		end)
		local snapSends = 0
		local chRel = folder._children.__SatsetChannelReliable
		local origFireClient = chRel.FireClient
		chRel.FireClient = function(self, player, payload)
			snapSends += 1
			return origFireClient(self, player, payload)
		end
		lateCli.drainDeferred()
		assert(snapSends == 1 and lateGot == 66, "Bridge auto-ready did not hydrate late client")
		chRel:FireServer() -- duplicate ready must be ignored
		assert(snapSends == 1, "Bridge onChannelReady did not ignore duplicate ready")
		srv.firePlayerRemoving({ name = "remote-player" })
		-- confirm removePlayer cleared hydratedPlayers for the exact player object used by FireServer
		local remotePlayer = { name = "remote-player-2" }
		local origFireServer = chRel.FireServer
		chRel.FireServer = function(self)
			self.OnServerEvent:fire(remotePlayer)
		end
		chRel:FireServer()
		assert(snapSends == 2, "second player did not hydrate over Bridge")
		chRel:FireServer()
		assert(snapSends == 2, "second player duplicate ready was not ignored")
		srv.firePlayerRemoving(remotePlayer)
		chRel:FireServer()
		assert(snapSends == 3, "PlayerRemoving did not call Channel.removePlayer")
		chRel.FireServer = origFireServer
		chRel.FireClient = origFireClient
	end
end

print("transport tests passed")
