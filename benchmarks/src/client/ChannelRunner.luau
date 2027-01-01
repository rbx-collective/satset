local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local StarterGui = game:GetService("StarterGui")
local Stats = game:GetService("Stats")

local BenchmarkConfig = require(ReplicatedStorage.Shared.BenchmarkConfig)
local ChannelAdapters = require(ReplicatedStorage.Shared.channel.ChannelAdapters)
local CW = require(ReplicatedStorage.Shared.channel.ChannelWorkloads)

local HISTORY_TOOLS = {
	satset_reliable = true,
	satset_unreliable = true,
	roblox_attributes = true,
}

local function percentile(samples: { number }, pct: number): number
	if #samples == 0 then
		return 0
	end
	local idx = math.clamp(math.ceil(#samples * pct / 100), 1, #samples)
	return samples[idx]
end

local function run()
	for _, item in Enum.CoreGuiType:GetEnumItems() do
		pcall(function()
			StarterGui:SetCoreGuiEnabled(item, false)
		end)
	end

	local control = ReplicatedStorage.Shared.ChannelControl
	local sync = ReplicatedStorage.Shared.ChannelSync
	local validateAll = BenchmarkConfig.channelValidateAll == true

	local activeTool = ""
	local activeWorkload = ""
	local active = false
	local recv = 0
	local bad = 0
	local torn = 0
	local clientStates = {}
	local expectedSeq = {}
	local entityHistory = {}
	local entityCursor = {}
	local entityCount = 0
	local activePerFrame = 0
	local warmupFrames = 0
	local measureFrames = 0
	local recvKbpsSamples = {}
	local fpsSamples = {}
	local secDt = 0
	local secFrames = 0
	local gcPosKb = 0
	local lastGc = gcinfo()
	local sampleConn: RBXScriptConnection? = nil
	local finalAuthStates = nil

	local client = ChannelAdapters.createClient(function(tool: string, id: number, state: any)
		clientStates[id] = state
		if not active or tool ~= activeTool then
			return
		end
		recv += 1
		if validateAll then
			if HISTORY_TOOLS[activeTool] then
				-- Satset resyncs, unreliable drops, and C++ Attribute coalescing can skip or add frames.
				local hist = entityHistory[id]
				local cur = entityCursor[id] or 1
				local matched = nil
				if hist ~= nil then
					for idx = cur, #hist do
						if CW.compareEntity(hist[idx], state) then
							matched = idx
							break
						end
					end
				end
				if matched ~= nil then
					entityCursor[id] = matched
				elseif activeTool == "roblox_attributes" and hist ~= nil then
					-- Attributes replicate per key, not atomically; distinguish torn snapshots from bad values.
					local posOk, hpOk, flOk = false, false, false
					for idx = cur, #hist do
						local h = hist[idx]
						local ep, ap = h.position, state.position
						if math.abs(ep.X - ap.X) <= 1.0 and math.abs(ep.Y - ap.Y) <= 1.0 and math.abs(ep.Z - ap.Z) <= 1.0 then
							posOk = true
						end
						if h.health == state.health then
							hpOk = true
						end
						if h.flags == state.flags then
							flOk = true
						end
					end
					if posOk and hpOk and flOk then
						torn += 1
					else
						bad += 1
					end
				else
					bad += 1
				end
			else
				local frameIdx = ((recv - 1) // activePerFrame) + 1
				local expFrame = expectedSeq[frameIdx]
				local exp = if expFrame then expFrame[id] else nil
				if exp == nil or not CW.compareEntity(exp, state) then
					bad += 1
				end
			end
		end
	end)

	control.OnClientEvent:Connect(function(action: string, workload: string?, tool: string?, warmup: number?, frames: number?)
		if action == "prepare" then
			active = false
			activeWorkload = workload :: string
			activeTool = tool :: string
			warmupFrames = warmup or 10
			measureFrames = frames or 600
			client.clearClientState(activeTool)
			table.clear(clientStates)
			table.clear(recvKbpsSamples)
			table.clear(fpsSamples)
			recv = 0
			bad = 0
			torn = 0
			gcPosKb = 0
			secDt = 0
			secFrames = 0

			local spec = CW.WORKLOADS[activeWorkload]
			entityCount = spec.entityCount
			activePerFrame = spec.activePerFrame
			local auth = CW.makeInitialStates(activeWorkload)
			table.clear(expectedSeq)
			table.clear(entityHistory)
			table.clear(entityCursor)
			expectedSeq = table.create(measureFrames)
			entityHistory = table.create(entityCount)
			entityCursor = table.create(entityCount)
			local useHistory = HISTORY_TOOLS[activeTool] == true
			for f = 1, warmupFrames + measureFrames do
				local ups = CW.stepState(activeWorkload, f, auth)
				if validateAll then
					if useHistory then
						if f == warmupFrames then
							for id = 1, entityCount do
								local st = auth[id]
								entityHistory[id] = { { position = st.position, health = st.health, flags = st.flags } }
								entityCursor[id] = 1
							end
						elseif f > warmupFrames then
							for i = 1, #ups do
								local u = ups[i]
								table.insert(entityHistory[u.id], { position = u.fullPosition, health = u.fullHealth, flags = u.fullFlags })
							end
						end
					elseif f > warmupFrames then
						local map = table.create(#ups)
						for i = 1, #ups do
							local u = ups[i]
							map[u.id] = { position = u.fullPosition, health = u.fullHealth, flags = u.fullFlags }
						end
						expectedSeq[f - warmupFrames] = map
					end
				end
			end
			finalAuthStates = auth
		elseif action == "activate" then
			recv = 0
			bad = 0
			torn = 0
			gcPosKb = 0
			lastGc = gcinfo()
			active = true
			if sampleConn then
				sampleConn:Disconnect()
			end
			sampleConn = RunService.Heartbeat:Connect(function(dt)
				local curGc = gcinfo()
				local d = curGc - lastGc
				if d > 0 then
					gcPosKb += d
				end
				lastGc = curGc
				secDt += dt
				secFrames += 1
				if secDt >= 1 then
					table.insert(recvKbpsSamples, Stats.DataReceiveKbps)
					table.insert(fpsSamples, secFrames / secDt)
					secDt = 0
					secFrames = 0
				end
			end)
		elseif action == "finish" then
			active = false
			if sampleConn then
				sampleConn:Disconnect()
				sampleConn = nil
			end
			local finalBad = 0
			if finalAuthStates ~= nil then
				for id = 1, entityCount do
					local got = clientStates[id]
					if got == nil or not CW.compareEntity(finalAuthStates[id], got) then
						finalBad += 1
					end
				end
			end
			table.sort(recvKbpsSamples)
			table.sort(fpsSamples)
			local updatesTotal = math.max(1, measureFrames * activePerFrame)
			sync:InvokeServer("report", {
				recv = recv,
				bad = bad,
				torn = torn,
				finalBad = finalBad,
				recvKbpsP50 = percentile(recvKbpsSamples, 50),
				minFps = percentile(fpsSamples, 0),
				gcPosBUpdate = (gcPosKb * 1024) / updatesTotal,
			})
		end
	end)

	task.wait(1)
	sync:InvokeServer("ready")
end

return {
	run = run,
}
