-- Ion v0.2 benchmark mode (OpenLuau/Ion @ b4c7cbd, pure-Luau runtime).
-- Matched precision: Ion.vec3f16 matches Satset's Types.Vector3F16, and
-- Ion.str(255) matches Satset's Types.string8 bound.
local Ion = require(script.lib)
local IonTransport = require(script.lib.Transport)

local Entity = Ion.struct({
	id = Ion.u8,
	x = Ion.u8,
	y = Ion.u8,
	z = Ion.u8,
	orientation = Ion.u8,
	animation = Ion.u8,
})

local schema = {
	Booleans = Ion.toServer(Ion.array(Ion.bool, 1000)),
	Entities = Ion.toServer(Ion.array(Entity, 100)),
	Vectors = Ion.toServer(Ion.array(Ion.vec3f16, 100)),
	Strings = Ion.toServer(Ion.array(Ion.str(255), 100)),
	Mixed = Ion.toServer(Ion.struct({
		id = Ion.u8,
		health = Ion.u8,
		position = Ion.vec3f16,
		velocity = Ion.vec3f16,
		name = Ion.str(255),
		isRunning = Ion.bool,
		animation = Ion.u8,
		team = Ion.u8,
	})),
	SingleValue = Ion.toServer(Ion.u8),
}

local debugStats = {
	clientSendCalls = 0,
	clientRawBytes = 0,
}

local function resetDebugStats()
	debugStats.clientSendCalls = 0
	debugStats.clientRawBytes = 0
end

local function getDebugStats(): { [string]: number }
	return {
		clientSendCalls = debugStats.clientSendCalls,
		clientRawBytes = debugStats.clientRawBytes,
	}
end

local function wrapTransport(
	name: string,
	signature: string,
	timeout: number,
	receive: (Player?, unknown, boolean) -> (),
	onFrame: (() -> ())?,
	parallelOpts: any
)
	local bridge = IonTransport.open(name, signature, timeout, receive, onFrame, parallelOpts)
	local wrapped = table.clone(bridge)
	local origSend = bridge.send

	wrapped.send = function(player: Player?, data: buffer, unreliable: boolean)
		if not bridge.server and typeof(data) == "buffer" then
			debugStats.clientSendCalls += 1
			debugStats.clientRawBytes += buffer.len(data)
		end
		origSend(player, data, unreliable)
	end

	return wrapped
end

local Net: any = Ion.net("SatsetBenchIon", schema, nil, wrapTransport)

local Wrapped = {}
for name in schema do
	local channel = Net[name]
	Wrapped[name] = {
		fire = function(value: any)
			channel.send(value)
		end,
		listen = function(callback: any)
			channel.on(function(sender: any, value: any)
				callback(sender, value)
			end)
		end,
		resetDebugStats = resetDebugStats,
		getDebugStats = getDebugStats,
		wireByteSource = "measured-buffer",
	}
end

return Wrapped
