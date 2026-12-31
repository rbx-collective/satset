-- Relay benchmark mode. Relay caps arrays at 64 elements, so the four array cases stay
-- skipped in the config and Mixed and SingleValue run as reliable composites.
local RunService = game:GetService("RunService")
local IsServer = RunService:IsServer()

local ClientSession = require(script.lib.ClientSession)
local Relay = require(script.lib)
local s = Relay.schema

local definition, definitionError = Relay.define({
	name = "SatsetBench",
	version = 1,
	events = {
		Mixed = s.clientToServer(
			1,
			s.ordered(
				(
					s.field(
						"Mixed",
						s.struct(
							s.field("id", s.u8()),
							s.field("health", s.u8()),
							s.field("position", s.quantizedVector3(-2048, 2048, 0.25)),
							s.field("velocity", s.quantizedVector3(-2048, 2048, 0.25)),
							s.field("name", s.string(32)),
							s.field("isRunning", s.boolean()),
							s.field("animation", s.u8()),
							s.field("team", s.u8())
						)
					)
				)
			)
		),
		SingleValue = s.clientToServer(2, s.ordered((s.field("SingleValue", s.u8())))),
	},
})
local Definition = assert(definition, definitionError and definitionError.message)

local Session: any
local SessionEvents: { [string]: any }

if IsServer then
	local created, createdError = Relay.createServer(Definition, {
		-- Largest values Relay's API accepts (ServerSession validRate caps 4096/2048
		-- per player, 32768/16384 aggregate). At a smaller refill the bucket, not
		-- Relay's codec, decides how much arrives; the runner records what the bucket
		-- admits and the loss column carries what it refused.
		inboundRate = {
			perPlayer = { capacity = 4096, refillPerSecond = 2048 },
			aggregate = { capacity = 32768, refillPerSecond = 16384 },
		},
	})
	Session = assert(created, createdError and createdError.message)
	SessionEvents = Session.events
	local started, startError = Session:Start()
	assert(started, startError and startError.message)
else
	local created, createdError = Relay.createClient(Definition, { startupTimeoutSeconds = 10 })
	Session = assert(created, createdError and createdError.message)
	SessionEvents = Session.events
	local started, startError = Session:Start()
	assert(started, startError and startError.message)
end

local function resetDebugStats(): ()
	ClientSession.resetDebugStats()
end

local function getDebugStats(): { [string]: number }
	return ClientSession.getDebugStats()
end

-- The rate counters are session totals across both relay cells, which is how the report
-- cites them. Relay exposes no counter reset, and the vendor module carries no patch
-- to add one.
local function getServerDiagnostics(): { [string]: number }
	if not IsServer then
		return {}
	end

	local ok, diagnostics = pcall(function()
		return Session:GetDiagnostics()
	end)
	if not ok or type(diagnostics) ~= "table" or type(diagnostics.counters) ~= "table" then
		return {}
	end

	local counters = diagnostics.counters
	return {
		serverDispatched = counters.dispatched or 0,
		serverPerPlayerRateRefusals = counters.perPlayerRate or 0,
		serverAggregateRateRefusals = counters.aggregateRate or 0,
		serverBusyRefusals = counters.busy or 0,
	}
end

local function wrap(name: string): { [string]: any }
	return {
		fire = function(value)
			local sent, sendFail = SessionEvents[name]:Send(value)
			assert(sent, sendFail and sendFail.message)
		end,
		listen = function(callback)
			-- Server handlers receive (Player, payload). A connect returns its own
			-- result/error pair like every other Relay call.
			local connected, connectError = SessionEvents[name]:Connect(function(player, value)
				callback(player, value)
			end)
			assert(connected, connectError and connectError.message)
		end,
		-- exposed here for benchmark runner
		resetDebugStats = resetDebugStats,
		getDebugStats = getDebugStats,
		wireByteSource = "measured-buffer",
	}
end

return {
	Mixed = wrap("Mixed"),
	SingleValue = wrap("SingleValue"),
	-- exposed here for benchmark runner: relay's own refusal counters on the server side
	getServerDiagnostics = getServerDiagnostics,
}
