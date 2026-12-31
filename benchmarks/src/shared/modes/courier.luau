-- Courier v0.3.2 benchmark mode. MaxFrameBytes is lifted to 1 MiB before binding.
-- Wire bytes and send counts come from the measured-buffer hook in courier_gen/Courier/init.luau.
local RunService = game:GetService("RunService")
local IsServer = RunService:IsServer()

local Courier = require(script.Parent.courier_gen.Courier)
Courier.Config.MaxFrameBytes = 1048576

local Net = if IsServer
	then require(script.Parent.courier_gen.Server)
	else require(script.Parent.courier_gen.Client)

local function wrap(name: string): { [string]: any }
	local event = Net[name]
	return {
		fire = function(data)
			if not IsServer then
				event.Fire(data)
			end
		end,
		listen = function(callback)
			if not IsServer then
				return
			end
			event.On(function(sender, value)
				callback(sender, value)
			end)
		end,
		resetDebugStats = Courier.resetDebugStats,
		getDebugStats = Courier.getDebugStats,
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
