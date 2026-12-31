-- Channel.mount() server side: flush step routing over an injected adapter.
-- The Flush should go through exactly one send per dirty frame, stay keyed to
-- the channel's reliability flag, and leave nothing behind when unmounted.

local origRequire = require
local env = getfenv(0) :: any

local flushCallbacks: { () -> () } = {}

env.game = {
	GetService = function(_, name: string)
		assert(name == "RunService", "server channel test only stubs RunService")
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
local serverHandle = network:server()

-- Unmounted: a dirty entity is buffered, and no transport receives anything.
local Health: any = Channel.defineChannel({
	name = "ServerHealth",
	schema = {
		hp = Types.u8,
	},
	unreliable = false,
	resyncInterval = math.huge,
})
local healthEntity = Health:create(7, { hp = 90 })

local function runFlushStep()
	for _, callback in flushCallbacks do
		callback()
	end
end

runFlushStep()
assert(network:getStats().broadcastSends == 0, "bytes left the server before mount")

-- The adapter under test records on the way through and forwards to the mock
-- transport.
local sends: { { reliable: any, payload: buffer } } = {}
local rawAdapter = serverHandle:channelTransport()
local adapter = {
	sendChannel = function(reliable, payload)
		table.insert(sends, { reliable = reliable, payload = payload })
		rawAdapter.sendChannel(reliable, payload)
	end,
	onChannel = rawAdapter.onChannel,
}

Channel.mount(adapter :: any)
Channel.mount(adapter :: any) -- second mount is a no-op

runFlushStep() -- keyframe: the first state is always a full resend
assert(#sends == 1, `flush sent {#sends} payloads, expected 1 keyframe`)

local keyframe = sends[1]
assert(keyframe.reliable == true, "an unreliable=false channel left through the unreliable route")
assert(buffer.len(keyframe.payload) == 10, "keyframe length changed")
assert(buffer.readu8(keyframe.payload, 0) == 1, "channel id mismatch")
assert(buffer.readu32(keyframe.payload, 1) == 7, "entity id mismatch")
assert(buffer.readu32(keyframe.payload, 5) == 0xFFFFFFFF, "keyframe mask is not full")
assert(buffer.readu8(keyframe.payload, 9) == 90, "keyframe state mismatch")

-- One more flush with no changes sends nothing at all.
runFlushStep()
assert(#sends == 1, "a clean frame produced bytes")

-- A dirty field is a delta frame: header plus just the changed field.
healthEntity:set("hp", 80)
runFlushStep()
assert(#sends == 2, "delta frame is missing")
local delta = sends[2]
assert(delta.reliable == true, "delta left through the wrong route")
assert(buffer.len(delta.payload) == 10, "delta frame length changed")
assert(buffer.readu8(delta.payload, 0) == 1, "delta channel id mismatch")
assert(buffer.readu32(delta.payload, 1) == 7, "delta entity id mismatch")
assert(buffer.readu32(delta.payload, 5) == 1, "delta mask did not flag only the changed field")
assert(buffer.readu8(delta.payload, 9) == 80, "delta state mismatch")

-- An unreliable channel rides the unreliable route.
local Speed: any = Channel.defineChannel({
	name = "ServerSpeed",
	schema = {
		speed = Types.u8,
	},
	unreliable = true,
	resyncInterval = 0, -- every flush is a resync frame
})
Speed:create(100, { speed = 25 })
runFlushStep()
assert(#sends == 3, "the second channel is missing from the flush")
local speedFrame = sends[3]
assert(speedFrame.reliable == false, "an unreliable channel left through the reliable route")
assert(buffer.readu8(speedFrame.payload, 0) == 2, "second channel id mismatch")
assert(buffer.readu32(speedFrame.payload, 1) == 100, "second entity id mismatch")
assert(buffer.readu32(speedFrame.payload, 5) == 0xFFFFFFFF, "speed keyframe mask is not full")
assert(buffer.readu8(speedFrame.payload, 9) == 25, "speed keyframe state mismatch")

assert(network:getStats().broadcastSends == 3, "the mock transport missed the sends")

local function sendsFor(startIdx: number, channelId: number): { { reliable: any, payload: buffer } }
	local out = {}
	for i = startIdx, #sends do
		if buffer.readu8(sends[i].payload, 0) == channelId then
			table.insert(out, sends[i])
		end
	end
	return out
end

-- synced reliable destroy emits 9-byte tombstone (mask == 0)
local start = #sends + 1
healthEntity:destroy()
healthEntity:destroy() -- second destroy is a no-op
healthEntity:set("hp", 11) -- set on dead handle does nothing
runFlushStep()
local relDestroys = sendsFor(start, 1)
assert(#relDestroys == 1, `expected 1 send for Health after reliable destroy, got {#relDestroys}`)
local relDestroy = relDestroys[1]
assert(relDestroy.reliable == true, "reliable destroy took the wrong route")
assert(buffer.len(relDestroy.payload) == 9, "destroy tombstone length must be 9 bytes")
assert(buffer.readu32(relDestroy.payload, 1) == 7, "destroy entity id mismatch")
assert(buffer.readu32(relDestroy.payload, 5) == 0, "destroy mask must be 0")

-- clean frame after destroy emits nothing for Health
start = #sends + 1
runFlushStep()
assert(#sendsFor(start, 1) == 0, "clean frame after destroy emitted bytes")

-- unreliable channel destroy still takes the reliable lane
local UnrelCh: any = Channel.defineChannel({
	name = "ServerUnrelDestroy",
	schema = {
		val = Types.u8,
	},
	unreliable = true,
	resyncInterval = math.huge,
})
start = #sends + 1
local unrelEntity = UnrelCh:create(200, { val = 55 })
runFlushStep()
local unrelKeyframes = sendsFor(start, 3)
assert(#unrelKeyframes == 1 and unrelKeyframes[1].reliable == false, "unreliable keyframe did not use unreliable lane")
start = #sends + 1
unrelEntity:destroy()
runFlushStep()
local unrelDestroys = sendsFor(start, 3)
assert(#unrelDestroys == 1, `expected 1 send after unreliable destroy, got {#unrelDestroys}`)
assert(unrelDestroys[1].reliable == true, "unreliable channel destroy tombstone did not force reliable lane")
assert(buffer.len(unrelDestroys[1].payload) == 9, "unreliable destroy tombstone length must be 9 bytes")
assert(buffer.readu32(unrelDestroys[1].payload, 1) == 200, "unreliable destroy entity id mismatch")
assert(buffer.readu32(unrelDestroys[1].payload, 5) == 0, "unreliable destroy mask must be 0")

-- create then destroy before first flush sends nothing
start = #sends + 1
local unsynced = Health:create(301, { hp = 12 })
unsynced:destroy()
runFlushStep()
assert(#sendsFor(start, 1) == 0, "unsynced create+destroy emitted bytes")

-- same-frame destroy + recreate drops tombstone and sends fresh keyframe
start = #sends + 1
local reused = Health:create(302, { hp = 10 })
runFlushStep()
local r1 = sendsFor(start, 1)
assert(#r1 == 1 and buffer.readu32(r1[1].payload, 5) == 0xFFFFFFFF, "expected initial keyframe for 302")
start = #sends + 1
reused:destroy()
local reused2 = Health:create(302, { hp = 42 })
runFlushStep()
local r2 = sendsFor(start, 1)
assert(#r2 == 1, "recreate in same frame did not emit keyframe")
assert(buffer.readu32(r2[1].payload, 1) == 302, "recreate entity id mismatch")
assert(buffer.readu32(r2[1].payload, 5) == 0xFFFFFFFF, "recreate did not emit full keyframe")
assert(buffer.readu8(r2[1].payload, 9) == 42, "recreate payload mismatch")

-- destroy -> recreate -> destroy before flush still flushes tombstone
start = #sends + 1
reused2:destroy()
local reused3 = Health:create(302, { hp = 77 })
reused3:destroy()
runFlushStep()
local r3 = sendsFor(start, 1)
assert(#r3 == 1, "destroy-recreate-destroy before flush dropped tombstone")
assert(buffer.readu32(r3[1].payload, 1) == 302, "tombstone entity id mismatch")
assert(buffer.readu32(r3[1].payload, 5) == 0, "destroy-recreate-destroy did not emit tombstone")

-- overwriting same id makes old handle dead; killing new handle still flushes tombstone
start = #sends + 1
local oldHandle = Health:create(303, { hp = 5 })
runFlushStep()
assert(#sendsFor(start, 1) == 1, "expected keyframe for 303")
start = #sends + 1
local newHandle = Health:create(303, { hp = 88 })
oldHandle:destroy()
runFlushStep()
local r4 = sendsFor(start, 1)
assert(#r4 == 1, "oldHandle destroy killed overwritten entity")
assert(buffer.readu32(r4[1].payload, 1) == 303, "overwrite entity id mismatch")
assert(buffer.readu32(r4[1].payload, 5) == 0xFFFFFFFF, "overwrite did not send keyframe")
assert(buffer.readu8(r4[1].payload, 9) == 88, "overwrite payload mismatch")
start = #sends + 1
newHandle:destroy()
runFlushStep()
local r5 = sendsFor(start, 1)
assert(#r5 == 1, "newHandle destroy did not emit tombstone")
assert(
	buffer.readu32(r5[1].payload, 1) == 303 and buffer.readu32(r5[1].payload, 5) == 0,
	"newHandle tombstone mismatch"
)

print("channel server mount tests passed")
