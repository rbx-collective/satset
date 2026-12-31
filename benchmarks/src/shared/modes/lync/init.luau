-- Lync benchmark mode (v4.0.3 API).
-- Vectors use Lync.vec3(Lync.quant(-2048, 2048, 0.25)) matching the 6-byte quantized tier.
-- Wire bytes and send counts come from the measured-buffer hook in lib/channel/Transport.luau.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Benches = require(ReplicatedStorage.Shared.benches)
local IsServer = RunService:IsServer()

local Lync = require(script.lib)
local Transport = require(script.lib.channel.Transport)

-- One namespace holds every bench packet. Arrays are declared fixed-size, so no count
-- prefix rides on the wire and the payloads land back to back inside one run.
local Net = Lync.define("satset", {
	Booleans = Lync.packet(Lync.array(Lync.bool(), 1000, 1000)),
	Entities = Lync.packet(Lync.array(
		Lync.struct({
			id = Lync.int(0, 255),
			x = Lync.int(0, 255),
			y = Lync.int(0, 255),
			z = Lync.int(0, 255),
			orientation = Lync.int(0, 255),
			animation = Lync.int(0, 255),
		}),
		100,
		100
	)),
	Vectors = Lync.packet(Lync.array(Lync.vec3(Lync.quant(-2048, 2048, 0.25)), 100, 100)),
	Strings = Lync.packet(Lync.array(Lync.str(8, 32), 100, 100)),
	Mixed = Lync.packet(Lync.struct({
		id = Lync.int(0, 255),
		health = Lync.int(0, 255),
		position = Lync.vec3(Lync.quant(-2048, 2048, 0.25)),
		velocity = Lync.vec3(Lync.quant(-2048, 2048, 0.25)),
		name = Lync.str(0, 32),
		isRunning = Lync.bool(),
		animation = Lync.int(0, 255),
		team = Lync.int(0, 255),
	})),
	SingleValue = Lync.packet(Lync.int(0, 255)),
})

local events = {}
for name in Benches do
	local packet = Net[name]
	events[name] = {
		fire = function(data)
			packet:fireServer(data)
		end,
		listen = function(callback)
			if IsServer then
				-- onServer delivers (value, player); the runner contract wants (player, value).
				packet:onServer(function(payload, player)
					callback(player, payload)
				end)
			else
				packet:onClient(callback)
			end
		end,
		resetDebugStats = Transport.resetDebugStats,
		getDebugStats = Transport.getDebugStats,
		wireByteSource = "measured-buffer",
	}
end

-- Lync never touches RunService itself: pickups flush on a heartbeat the host owns.
RunService.Heartbeat:Connect(function()
	Lync.flush()
end)

Lync.start()

return events
