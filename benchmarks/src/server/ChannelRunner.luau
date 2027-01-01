local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Stats = game:GetService("Stats")

local BenchmarkConfig = require(ReplicatedStorage.Shared.BenchmarkConfig)
local ChannelAdapters = require(ReplicatedStorage.Shared.channel.ChannelAdapters)
local CW = require(ReplicatedStorage.Shared.channel.ChannelWorkloads)

local MAXIMUM_FRAMERATE = 60

local function percentile(samples: { number }, pct: number): number
	if #samples == 0 then
		return 0
	end
	local idx = math.clamp(math.ceil(#samples * pct / 100), 1, #samples)
	return samples[idx]
end

local function measureBaseline(duration: number): number
	local started = os.clock()
	local samples = {}
	while os.clock() - started < duration do
		table.insert(samples, Stats.DataSendKbps)
		RunService.Heartbeat:Wait()
	end
	table.sort(samples)
	return percentile(samples, 50)
end

local function waitForDrain(baselineKbps: number): number
	local started = os.clock()
	local stableStarted: number? = nil
	local threshold = baselineKbps + math.max(1, baselineKbps * 0.25)
	while true do
		local now = os.clock()
		if Stats.DataSendKbps <= threshold then
			stableStarted = stableStarted or now
			if now - stableStarted >= 2.0 then
				break
			end
		else
			stableStarted = nil
		end
		if now - started >= 30 then
			warn(`[Channel Bench] Drain timed out at {Stats.DataSendKbps} Kbps (threshold {threshold})`)
			break
		end
		RunService.Heartbeat:Wait()
	end
	return os.clock() - started
end

local function run()
	local control = ReplicatedStorage.Shared.ChannelControl
	local sync = ReplicatedStorage.Shared.ChannelSync
	local clientReady = false
	local targetPlayer: Player? = nil
	local clientReport = nil

	sync.OnServerInvoke = function(player: Player, action: string, payload: any)
		if action == "ready" then
			clientReady = true
			targetPlayer = player
			return true
		elseif action == "report" then
			clientReport = payload
			return true
		end
		return nil
	end

	local server = ChannelAdapters.createServer()

	print("[Channel Bench] Waiting for client...")
	while not clientReady or targetPlayer == nil do
		RunService.Heartbeat:Wait()
	end
	local player = targetPlayer :: Player

	print("[Channel Bench] Measuring 5s idle DataSendKbps baseline...")
	local baselineKbps = measureBaseline(5)
	print(`[Channel Bench] Baseline DataSendKbps: {baselineKbps}`)

	local warmup = BenchmarkConfig.channelWarmupFrames or 10
	local frames = BenchmarkConfig.channelTargetFrames or 600
	local results = {}

	for _, workload in CW.WORKLOAD_ORDER do
		if not BenchmarkConfig.selectedChannelWorkloads[workload] then
			continue
		end
		results[workload] = {}
		local spec = CW.WORKLOADS[workload]
		local totalSteps = warmup + frames

		-- Precompute frames once per workload to keep stepping off the timed path.
		local authStates = CW.makeInitialStates(workload)
		local frameUpdates = table.create(totalSteps)
		for f = 1, totalSteps do
			frameUpdates[f] = CW.stepState(workload, f, authStates)
		end
		-- Let GC settle after precomputing frameUpdates before the first tool runs.
		task.wait(1.0)

		for _, tool in ChannelAdapters.TOOL_ORDER do
			if not BenchmarkConfig.selectedChannelTools[tool] then
				continue
			end
			warn(`[Channel Bench] Running {workload} / {tool}`)
			local adapter = server.makeAdapter(tool, player)
			clientReport = nil
			control:FireClient(player, "prepare", workload, tool, warmup, frames)
			task.wait(0.2)

			adapter.setup(workload)
			task.wait(0.5)
			waitForDrain(baselineKbps)

			-- Warm up before activating validation so reliable and unreliable lanes stay aligned.
			local warmStep = 0
			local warmDone = false
			local warmConn = RunService.Stepped:Connect(function()
				if warmStep >= warmup then
					warmDone = true
					return
				end
				warmStep += 1
				adapter.mutate(frameUpdates[warmStep])
				adapter.flush()
			end)
			while not warmDone do
				RunService.Heartbeat:Wait()
			end
			warmConn:Disconnect()
			RunService.PostSimulation:Wait()
			task.wait(0.25)

			adapter.resetStats()
			control:FireClient(player, "activate")
			task.wait(0.1)

			local sendSamples = {}
			local normSendSamples = {}
			local fpsSamples = {}
			local secDt = 0
			local secFrames = 0
			local step = warmup
			local cyclePosGcKb = 0
			local pendingGcStart: number? = nil
			local finished = false

			local conn = RunService.Stepped:Connect(function(_t, dt)
				if pendingGcStart ~= nil then
					local d = gcinfo() - pendingGcStart
					if d > 0 then
						cyclePosGcKb += d
					end
					pendingGcStart = nil
				end
				if step >= totalSteps then
					finished = true
					return
				end
				step += 1
				secDt += dt
				secFrames += 1
				if secDt >= 1 then
					local actual = Stats.DataSendKbps
					local fps = secFrames / secDt
					table.insert(sendSamples, actual)
					table.insert(normSendSamples, actual * (MAXIMUM_FRAMERATE / math.max(1, fps)))
					table.insert(fpsSamples, fps)
					secDt = 0
					secFrames = 0
				end
				local ups = frameUpdates[step]
				pendingGcStart = gcinfo()
				adapter.mutate(ups)
				adapter.flush()
			end)

			local started = os.clock()
			while not finished do
				RunService.Heartbeat:Wait()
			end
			conn:Disconnect()
			RunService.PostSimulation:Wait()
			local duration = os.clock() - started
			local calls, rawBytes = adapter.getStats()
			task.wait(0.5)
			control:FireClient(player, "finish")
			local deadline = os.clock() + 15
			while clientReport == nil and os.clock() < deadline do
				RunService.Heartbeat:Wait()
			end
			local drainSec = waitForDrain(baselineKbps)
			adapter.teardown()
			waitForDrain(baselineKbps)

			table.sort(sendSamples)
			table.sort(normSendSamples)
			table.sort(fpsSamples)

			local updatesTotal = frames * spec.activePerFrame
			local rep = clientReport or {}
			local bad = rep.bad or 0
			local torn = rep.torn or 0
			local finalBad = rep.finalBad or 0
			local recv = rep.recv or 0
			local exp = frames * spec.activePerFrame

			results[workload][tool] = {
				send_kbps_p50 = percentile(normSendSamples, 50),
				send_kbps_raw_p50 = percentile(sendSamples, 50),
				recv_kbps_p50 = rep.recvKbpsP50 or 0,
				min_fps = percentile(fpsSamples, 0),
				client_min_fps = rep.minFps or 0,
				duration_s = duration,
				drain_s = drainSec,
				calls_per_frame = calls / frames,
				wire_b_update = if rawBytes ~= nil then rawBytes / updatesTotal else nil,
				raw_bytes = rawBytes,
				server_gc_pos_b_update = (cyclePosGcKb * 1024) / updatesTotal,
				client_gc_pos_b_update = rep.gcPosBUpdate or 0,
				recv = recv,
				expected = exp,
				validation_bad = bad,
				torn_reads = torn,
				final_bad = finalBad,
			}

			print(
				`[Channel Bench] {workload}/{tool}: send={percentile(normSendSamples, 50)} Kbps rx={rep.recvKbpsP50 or 0} recv={recv}/{exp} bad={bad} torn={torn} finalBad={finalBad}`
			)
			if bad > 0 or finalBad > 0 then
				error(`[Channel Bench] Validation failed on {workload}/{tool}: bad={bad} finalBad={finalBad}`)
			end
			if tool == "satset_reliable" then
				if recv < exp then
					error(`[Channel Bench] Reliable delivery shortfall on {workload}/{tool}: recv={recv} exp={exp}`)
				end
			elseif tool == "satset_unreliable" or tool == "roblox_attributes" then
				if recv <= 0 then
					error(`[Channel Bench] Empty delivery on {workload}/{tool}: recv={recv} exp={exp}`)
				end
			elseif recv ~= exp then
				error(`[Channel Bench] Reliable delivery mismatch on {workload}/{tool}: recv={recv} exp={exp}`)
			end
		end
	end

	local payload = {
		meta = {
			satset_version = require(ReplicatedStorage.references.Satset).Version,
			frames = frames,
			warmup = warmup,
			baseline_kbps = baselineKbps,
			runs = 1,
		},
		results = results,
	}
	local output = Instance.new("StringValue")
	output.Name = "Result"
	output.Value = HttpService:JSONEncode(payload)
	output.Parent = game
	print("Generated channel benchmark results")
end

return {
	run = run,
}
