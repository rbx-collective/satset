-- VirtualNet benchmark mode (v0.1.2, 4e7d72b).
-- Vectors use t.qvec3_i16(16) (6 B/vec3, error <= 0.03125), matching the 6-byte wire tier.
-- Opt-in transpose = true is enabled on the five multi-byte workloads; SingleValue stays u8.
-- Wire bytes and send counts come from the measured-buffer hook in lib/Runtime/Transport.luau.
local Transport = require(script.lib.Runtime.Transport)
local VNet = require(script.lib)
local t = VNet.t

local Net = VNet({
	Booleans = VNet.with(t.array("bool", 1000, 1000), { transpose = true }),
	Entities = VNet.with(
		t.array({
			id = "u8",
			x = "u8",
			y = "u8",
			z = "u8",
			orientation = "u8",
			animation = "u8",
		}, 100, 100),
		{ transpose = true }
	),
	Vectors = VNet.with(t.array(t.qvec3_i16(16), 100, 100), { transpose = true }),
	Strings = VNet.with(t.array(t.string(0, 32), 100, 100), { transpose = true }),
	Mixed = VNet.with({
		id = "u8",
		health = "u8",
		position = t.qvec3_i16(16),
		velocity = t.qvec3_i16(16),
		name = t.string(0, 32),
		isRunning = "bool",
		animation = "u8",
		team = "u8",
	}, { transpose = true }),
	SingleValue = "u8",
})

local function wrap(name: string): { [string]: any }
	local packet = Net[name]
	return {
		fire = function(value)
			packet.send(value)
		end,
		listen = function(callback)
			-- Server dispatch fires (sender, payload); the benchmark only listens on the
			-- server.
			packet.on(function(sender, payload)
				callback(sender, payload)
			end)
		end,
		resetDebugStats = Transport.resetDebugStats,
		getDebugStats = Transport.getDebugStats,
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
