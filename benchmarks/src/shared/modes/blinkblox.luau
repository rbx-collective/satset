-- BlinkBlox v1.11.0 benchmark mode. Public limits are lifted via schema options,
-- vectors use vector<f16>, arrays are fixed length, and ReliableDelta = "Auto".
-- Wire bytes and send counts come from the measured-buffer hook in blinkblox_gen/Client.luau.
local RunService = game:GetService("RunService")
local IsServer = RunService:IsServer()

local Net = if IsServer
	then require(script.Parent.blinkblox_gen.Server)
	else require(script.Parent.blinkblox_gen.Client)

local function wrap(name: string): { [string]: any }
	local event = Net[name]
	return {
		fire = function(data)
			event.Fire(data)
		end,
		listen = function(callback)
			event.On(function(player, value)
				callback(player, value)
			end)
		end,
		resetDebugStats = Net.resetDebugStats,
		getDebugStats = Net.getDebugStats,
		wireByteSource = "measured-buffer",
	}
end

return {
	Booleans = wrap("Booleans"),
	Entities = wrap("Entities"),
	Vectors = wrap("Vectors"),
	Strings = wrap("Strings"),
	Mixed = wrap("Mixed"),
	SingleValue = wrap("SingleValue"),
}
