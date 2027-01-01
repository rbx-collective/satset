--!strict
--!optimize 2

export type EntityState = {
	position: Vector3,
	health: number,
	flags: number,
}

export type EntityUpdate = {
	id: number,
	position: Vector3,
	health: number?,
	flags: number?,
	fullPosition: Vector3,
	fullHealth: number,
	fullFlags: number,
}

export type WorkloadSpec = {
	entityCount: number,
	activePerFrame: number,
}

local WORKLOAD_ORDER: { string } = { "Entities100", "Entities300", "Entities300Sparse" }

local WORKLOADS: { [string]: WorkloadSpec } = {
	Entities100 = { entityCount = 100, activePerFrame = 100 },
	Entities300 = { entityCount = 300, activePerFrame = 300 },
	Entities300Sparse = { entityCount = 300, activePerFrame = 30 },
}

local function wrapRange(value: number, minVal: number, maxVal: number): number
	local span = maxVal - minVal
	local shifted = (value - minVal) % span
	return minVal + shifted
end

-- Coordinates stay in [-400, 400] at 0.5-stud steps so Vector3F16 and
-- Lync.quant(-2048, 2048, 0.25) both preserve every move without collapsing to a no-op.
local function initialState(entityId: number): EntityState
	local x = -380 + ((entityId * 37) % 760)
	local y = -90 + ((entityId * 13) % 180)
	local z = -380 + ((entityId * 53) % 760)
	local health = 100 + ((entityId * 29) % 850)
	local flags = (entityId * 7) % 256
	return {
		position = Vector3.new(x, y, z),
		health = health,
		flags = flags,
	}
end

local function makeInitialStates(workloadName: string): { [number]: EntityState }
	local spec = WORKLOADS[workloadName]
	assert(spec ~= nil, `Unknown Channel workload: {tostring(workloadName)}`)
	local states: { [number]: EntityState } = table.create(spec.entityCount)
	for id = 1, spec.entityCount do
		states[id] = initialState(id)
	end
	return states
end

local function stepEntity(id: number, frame: number, states: { [number]: EntityState }): EntityUpdate
	local prev = states[id]
	local p = prev.position
	local dx = ((id % 3) + 1) * 0.5
	local dy = if (frame + id) % 2 == 0 then 0.5 else -0.5
	local dz = ((id % 5) - 2) * 0.5

	local nx = wrapRange(p.X + dx, -400, 400)
	local ny = wrapRange(p.Y + dy, -100, 100)
	local nz = wrapRange(p.Z + dz, -400, 400)
	local newPos = Vector3.new(nx, ny, nz)

	local newHealth: number? = nil
	local fullHealth = prev.health
	if (frame + id) % 5 == 0 then
		fullHealth = ((prev.health + 17) % 990) + 10
		if fullHealth == prev.health then
			fullHealth = ((prev.health + 18) % 990) + 10
		end
		newHealth = fullHealth
	end

	local newFlags: number? = nil
	local fullFlags = prev.flags
	if (frame + id) % 20 == 0 then
		fullFlags = bit32.bxor(prev.flags, bit32.lshift(1, ((frame // 20 + id) % 8)))
		newFlags = fullFlags
	end

	prev.position = newPos
	prev.health = fullHealth
	prev.flags = fullFlags

	return {
		id = id,
		position = newPos,
		health = newHealth,
		flags = newFlags,
		fullPosition = newPos,
		fullHealth = fullHealth,
		fullFlags = fullFlags,
	}
end

local function stepState(workloadName: string, frame: number, states: { [number]: EntityState }): { EntityUpdate }
	local spec = WORKLOADS[workloadName]
	assert(spec ~= nil, `Unknown Channel workload: {tostring(workloadName)}`)
	local updates: { EntityUpdate } = table.create(spec.activePerFrame)
	if workloadName == "Entities300Sparse" then
		local count = spec.entityCount
		local start = (frame - 1) * spec.activePerFrame
		for idx = 0, spec.activePerFrame - 1 do
			local id = ((start + idx) % count) + 1
			updates[idx + 1] = stepEntity(id, frame, states)
		end
	else
		for id = 1, spec.entityCount do
			updates[id] = stepEntity(id, frame, states)
		end
	end
	return updates
end

local function compareEntity(expected: EntityState, actual: EntityState): boolean
	local ep = expected.position
	local ap = actual.position
	if math.abs(ep.X - ap.X) > 1.0 or math.abs(ep.Y - ap.Y) > 1.0 or math.abs(ep.Z - ap.Z) > 1.0 then
		return false
	end
	if expected.health ~= actual.health then
		return false
	end
	if expected.flags ~= actual.flags then
		return false
	end
	return true
end

local function checksumEntity(id: number, state: EntityState): number
	local p = state.position
	return bit32.band(id * 31 + math.floor(p.X + p.Y + p.Z) + state.health * 7 + state.flags * 13, 0x7FFFFFFF)
end

return {
	WORKLOAD_ORDER = WORKLOAD_ORDER,
	WORKLOADS = WORKLOADS,
	initialState = initialState,
	makeInitialStates = makeInitialStates,
	stepState = stepState,
	compareEntity = compareEntity,
	checksumEntity = checksumEntity,
}
