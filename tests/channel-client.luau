-- Channel.mount() client side: receive hooks feeding Channel._applyUpdate.
-- A fabricated frame travels the mock transport exactly as the server would
-- send it, so subscribers see the decoded state without any Roblox instance.

local origRequire = require
local env = getfenv(0) :: any

local flushCallbacks: { () -> () } = {}

env.game = {
	GetService = function(_, name: string)
		assert(name == "RunService", "client channel test only stubs RunService")
		return {
			IsServer = function()
				return false
			end,
			IsClient = function()
				return true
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
serializationDir.Parent = rootDir
coreDir.Parent = rootDir
networkingDir.Parent = rootDir

local scriptTree = { Parent = rootDir }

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

scriptTree.Parent = coreDir
local CoreConnection = origRequire("../src/Core/Connection")
coreDir.Connection = { __module = CoreConnection }

scriptTree.Parent = networkingDir
local Channel = origRequire("../src/Networking/Channel")
networkingDir.Channel = { __module = Channel }

local MockTransport = origRequire("./MockTransport")

local network = MockTransport.new()
local clientHandle = network:addClient({ name = "pevi" })
local serverSend = network:server():channelTransport().sendChannel

Channel.mount(clientHandle:channelTransport())
assert(#flushCallbacks == 0, "client mount installed server flush work")

local ClientHealth: any = Channel.defineChannel({
	name = "ClientHealth",
	schema = {
		hp = Types.u8,
	},
	unreliable = false,
})

local updates: { { entityId: number, state: { [string]: any } } } = {}
ClientHealth:subscribe(function(entityId: number, state: { [string]: any })
	table.insert(updates, { entityId = entityId, state = state })
end)

-- Server-shaped channel frame: id u8, entityId u32, mask u32, state bytes.
local function frame(entityId: number, mask: number, hp: number): buffer
	local b = buffer.create(10)
	buffer.writeu8(b, 0, 1)
	buffer.writeu32(b, 1, entityId)
	buffer.writeu32(b, 5, mask)
	buffer.writeu8(b, 9, hp)
	return b
end

serverSend(true, frame(42, 0xFFFFFFFF, 90))
assert(#updates == 1, "the keyframe did not reach the subscriber")
assert(updates[1].entityId == 42, "keyframe carried the wrong entity id")
assert(updates[1].state.hp == 90, "keyframe state mismatch")

serverSend(true, frame(42, 1, 80))
assert(#updates == 2, "the delta did not reach the subscriber")
assert(updates[2].state.hp == 80, "delta state mismatch")

-- Anything that is not a buffer stops at the mount's receive guard.
serverSend(true, 42)
serverSend(true, nil)
assert(#updates == 2, "a non-buffer payload reached the subscriber")

-- A frame for a channel this client never defined is dropped quietly.
serverSend(
	true,
	(function()
		local b = buffer.create(10)
		buffer.writeu8(b, 0, 99)
		buffer.writeu32(b, 1, 42)
		buffer.writeu32(b, 5, 0xFFFFFFFF)
		buffer.writeu8(b, 9, 10)
		return b
	end)()
)
assert(#updates == 2, "an unknown channel id reached the subscriber")

local function destroyFrame(channelId: number, entityId: number, totalLen: number?): buffer
	local b = buffer.create(totalLen or 9)
	buffer.writeu8(b, 0, channelId)
	buffer.writeu32(b, 1, entityId)
	buffer.writeu32(b, 5, 0)
	return b
end

local removedIds: { number } = {}
local clientDef = Channel._getRegistry()[1]
local subDuringRemovalConn: any = nil
local remConn1: any = nil
remConn1 = ClientHealth:onRemoved(function(entityId: number)
	assert(clientDef.clientState[entityId] == nil, "clientState was not cleared before onRemoved")
	table.insert(removedIds, entityId)
	remConn1:Disconnect()
end)

-- malformed mask == 0 frames (len ~= 9) get dropped
serverSend(true, destroyFrame(1, 42, 10))
serverSend(true, buffer.create(8))
assert(clientDef.clientState[42] ~= nil, "malformed destroy cleared live clientState")
assert(#removedIds == 0, "malformed destroy triggered onRemoved")
assert(#updates == 2, "malformed destroy triggered subscribe")

-- valid 9-byte tombstone clears clientState and notifies onRemoved once
serverSend(true, destroyFrame(1, 42))
assert(clientDef.clientState[42] == nil, "valid destroy did not free clientState")
assert(#removedIds == 1 and removedIds[1] == 42, "valid destroy did not notify onRemoved")
assert(#updates == 2, "valid destroy triggered subscribe")

-- duplicate or unknown tombstones do nothing
local duplicateRemoved = 0
local dupConn = ClientHealth:onRemoved(function()
	duplicateRemoved += 1
end)
serverSend(true, destroyFrame(1, 42))
serverSend(true, destroyFrame(1, 999))
assert(duplicateRemoved == 0, "duplicate or unknown tombstone triggered onRemoved")
dupConn:Disconnect()

-- error isolation and cross-list disconnect safety
local warnings: { string } = {}
local origWarn = env.warn
env.warn = function(msg: any)
	table.insert(warnings, tostring(msg))
end

local subHits = 0
local remHits = 0
local subConn: any = nil
local remErrConn = ClientHealth:onRemoved(function()
	if subConn then
		subConn:Disconnect()
	end
	error("boom removal")
end)
local remAfterErrConn = ClientHealth:onRemoved(function()
	remHits += 1
end)
subConn = ClientHealth:subscribe(function()
	subHits += 1
	if subDuringRemovalConn then
		subDuringRemovalConn:Disconnect()
	end
end)
local remCheckSub = ClientHealth:onRemoved(function()
	-- disconnected during subscribe dispatch
end)
subDuringRemovalConn = remCheckSub

serverSend(true, frame(55, 0xFFFFFFFF, 66))
assert(subHits == 1, "subscribe did not run before removal disconnect")
serverSend(true, destroyFrame(1, 55))
env.warn = origWarn

assert(remHits == 1, "error in first onRemoved listener blocked second listener")
assert(
	#warnings == 1 and string.find(warnings[1], "removal subscriber error", 1, true) ~= nil,
	"missing removal error warn"
)
assert(clientDef.clientState[55] == nil, "clientState[55] not freed after erroring listener")

-- subConn was disconnected inside onRemoved so next update skips it
serverSend(true, frame(56, 0xFFFFFFFF, 77))
assert(subHits == 1, "subConn disconnected during onRemoved still ran")

remErrConn:Disconnect()
remAfterErrConn:Disconnect()

print("channel client mount tests passed")
