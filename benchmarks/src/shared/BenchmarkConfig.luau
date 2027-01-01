-- Satset benchmark control. This is not a public Satset mode.
-- Use "packet" for the Packet matrix, "channel" for the S->C Channel state sync matrix.
local benchmarkSuite = "packet"
local activeMode = "default"
-- Two-client correctness check for Satset Groups. This skips the benchmark matrix
local groupSmokeTest = false
-- Use "static" for best-case compression, "moving" for game-like state
local payloadVariant = "moving"
local eventsPerFrame = 200
local targetFrames = 600
local stringsContentCheck = false
local validateAllPayloads = false
local satsetDebugGc = false
local selectedBenches = {
	Booleans = true,
	Entities = true,
	Mixed = true,
	SingleValue = true,
	Strings = true,
	Vectors = true,
}
local selectedTools = {
	blink = true,
	blinkblox = true,
	courier = true,
	ion = true,
	jolt = true,
	lync = true,
	netray_compile = true,
	quicknet = true,
	relay = true,
	roblox = true,
	satset = true,
	virtualnet = true,
	warp = true,
	zap = true,
}

local skippedCases = {
	relay = {
		Booleans = "Relay arrays cap at 64 elements, payload holds 1000",
		Entities = "Relay arrays cap at 64 elements, payload holds 100",
		Strings = "Relay arrays cap at 64 elements, payload holds 100",
		Vectors = "Relay arrays cap at 64 elements, payload holds 100",
	},
}

-- Relay runs its inflow token bucket at the largest option values the API accepts:
-- 2,048 refill a second per player against the 12,000 a second the bench sends. The
-- shortfall is the tool's own guard, so the listed cells are expected shortfalls that
-- the runner marks partial. Any other cell with a shortfall still errors.
local partialCases = {
	relay = {
		Mixed = "Relay refill admits 2,048 events a second per player at the API ceiling, bench demand is 12,000 a second",
		SingleValue = "Relay refill admits 2,048 events a second per player at the API ceiling, bench demand is 12,000 a second",
	},
}

local batching = {
	reliableThreshold = 0,
	maxPacketsPerFrame = 0,
}

local channelTargetFrames = 600
local channelWarmupFrames = 10
local channelValidateAll = true
local selectedChannelWorkloads = {
	Entities100 = true,
	Entities300 = true,
	Entities300Sparse = true,
}
local selectedChannelTools = {
	satset_reliable = true,
	satset_unreliable = true,
	lync_set = true,
	replecs_jecs = true,
	virtualnet = true,
	replica = true,
	charm_sync = true,
	roblox_attributes = true,
	raw_delta = true,
}

return {
	benchmarkSuite = benchmarkSuite,
	activeMode = activeMode,
	groupSmokeTest = groupSmokeTest,
	payloadVariant = payloadVariant,
	eventsPerFrame = eventsPerFrame,
	targetFrames = targetFrames,
	stringsContentCheck = stringsContentCheck,
	validateAllPayloads = validateAllPayloads,
	satsetDebugGc = satsetDebugGc,
	selectedBenches = selectedBenches,
	selectedTools = selectedTools,
	skippedCases = skippedCases,
	partialCases = partialCases,
	batching = batching,
	expectsSingleReliableCommit = true,
	channelTargetFrames = channelTargetFrames,
	channelWarmupFrames = channelWarmupFrames,
	channelValidateAll = channelValidateAll,
	selectedChannelWorkloads = selectedChannelWorkloads,
	selectedChannelTools = selectedChannelTools,
}
