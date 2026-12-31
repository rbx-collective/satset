-- QuickNet benchmark mode (v0.4.0-beta).
-- Public rate limit is raised via SetRateLimit(1_000_000, 1) and Config.DebugMode = false.
-- Wire bytes and send counts come from the measured-buffer hook in lib/QuickNet/init.luau.
local QuickNet = require(script.lib.QuickNet)
local Data = QuickNet.Data
local BENCHMARK_RATE_LIMIT = 1_000_000

local function wrap(_name, event)
	-- Public rate-limit knob; 1,000,000 sits far above bench demand, so QuickNet
	-- measures its codec, not its limiter, and no library bytes change.
	event:SetRateLimit(BENCHMARK_RATE_LIMIT, 1)

	return {
		fire = function(data)
			event:FireServer(data)
		end,
		listen = function(callback)
			event.OnServerEvent:Connect(callback)
		end,
		resetDebugStats = QuickNet.resetDebugStats,
		getDebugStats = QuickNet.getDebugStats,
		wireByteSource = "measured-buffer",
	}
end

return {
	Booleans = wrap("Booleans", QuickNet:register("QuickNetBenchBooleans", { Data.Boolean })),
	Entities = wrap(
		"Entities",
		QuickNet:register("QuickNetBenchEntities", {
			{
				id = Data.NumberU8,
				x = Data.NumberU8,
				y = Data.NumberU8,
				z = Data.NumberU8,
				orientation = Data.NumberU8,
				animation = Data.NumberU8,
			},
		})
	),
	Vectors = wrap("Vectors", QuickNet:register("QuickNetBenchVectors", { Data.Vector3F16 })),
	Strings = wrap("Strings", QuickNet:register("QuickNetBenchStrings", { Data.String })),
	Mixed = wrap(
		"Mixed",
		QuickNet:register("QuickNetBenchMixed", {
			id = Data.NumberU8,
			health = Data.NumberU8,
			position = Data.Vector3F16,
			velocity = Data.Vector3F16,
			name = Data.String,
			isRunning = Data.Boolean,
			animation = Data.NumberU8,
			team = Data.NumberU8,
		})
	),
	SingleValue = wrap("SingleValue", QuickNet:register("QuickNetBenchSingleValue", Data.NumberU8)),
}
