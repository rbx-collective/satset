-- Jolt benchmark mode (v4.4.1 API).
-- Wire bytes and send counts come from the measured-buffer hook in lib/Bridge.luau.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Benches = require(ReplicatedStorage.Shared.benches)
local IsServer = RunService:IsServer()

local Bridge = require(script.lib.Bridge)
local Jolt = require(script.lib)

local CurrentEvents = {}

for name in Benches do
	CurrentEvents[name] = if IsServer then Jolt.Server(`SatsetBench{name}`) else Jolt.Client(`SatsetBench{name}`)
end

local fireChannel = function(name: string): (any) -> ()
	local channel = CurrentEvents[name]
	return function(data)
		channel:Fire(data)
	end
end

local events = {}
for name in CurrentEvents do
	local fire = fireChannel(name)
	events[name] = {
		fire = fire,
		listen = function(callback)
			local channel = CurrentEvents[name]
			if IsServer then
				channel:Connect(function(player, ...)
					callback(player, ...)
				end)
			else
				channel:Connect(function(...)
					callback(...)
				end)
			end
		end,
		resetDebugStats = Bridge.resetDebugStats,
		getDebugStats = Bridge.getDebugStats,
		wireByteSource = "measured-buffer",
	}
end

return events
