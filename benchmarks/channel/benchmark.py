#!/usr/bin/env python3
"""Run headless Luau server-to-client Channel state sync benchmarks."""

import argparse
import base64
import json
import math
import os
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Literal

try:
    import zstandard
except ImportError:
    zstandard = None

REPO_ROOT = Path(__file__).resolve().parents[2]
CHANNEL_DIR = REPO_ROOT / "benchmarks/src/shared/channel"
VENDOR_DIR = CHANNEL_DIR / "vendor"
LYNC_LIB = REPO_ROOT / "benchmarks/src/shared/modes/lync/lib"

WORKLOADS = ["Entities100", "Entities300", "Entities300Sparse"]
HEADLESS_TOOLS = ["satset_reliable", "satset_unreliable", "lync_set", "replecs_jecs", "charm_sync", "raw_delta"]
BUFFER_TOOLS = {"satset_reliable", "satset_unreliable", "lync_set", "replecs_jecs"}


def split_header_and_body(src: str):
    lines = src.splitlines(keepends=True)
    header = []
    idx = 0
    while idx < len(lines):
        s = lines[idx].strip()
        if s.startswith("--!"):
            header.append(lines[idx])
            idx += 1
        elif s == "" or s.startswith("--"):
            break
        else:
            break
    return "".join(header), "".join(lines[idx:])


def detect_cpu() -> str:
    sys_name = platform.system()
    if sys_name == "Darwin":
        try:
            out = subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip()
            if out:
                return out
        except Exception:
            pass
    elif sys_name == "Linux":
        cpuinfo = Path("/proc/cpuinfo")
        if cpuinfo.exists():
            for line in cpuinfo.read_text(encoding="utf-8", errors="ignore").splitlines():
                if line.lower().startswith("model name") and ":" in line:
                    return line.split(":", 1)[1].strip()
    return platform.processor() or platform.machine() or "unknown"


def detect_satset_version() -> str:
    wally = REPO_ROOT / "wally.toml"
    if wally.exists():
        m = re.search(r'^version\s*=\s*"([^"]+)"', wally.read_text(encoding="utf-8"), re.M)
        if m:
            return m.group(1)
    return "0.0.0"


def detect_git_sha() -> str:
    try:
        sha = subprocess.check_output(["git", "-C", str(REPO_ROOT), "rev-parse", "--short", "HEAD"], text=True).strip()
        dirty = subprocess.check_output(["git", "-C", str(REPO_ROOT), "status", "--porcelain"], text=True).strip()
        return f"{sha}-dirty" if dirty else sha
    except Exception:
        return "unknown"


def resolve_luau(explicit: str | None) -> str:
    for cand in (explicit, os.environ.get("LUAU_BIN"), shutil.which("luau")):
        if cand and Path(cand).exists():
            return str(cand)
    raise FileNotFoundError("luau binary not found. Pass --luau, set LUAU_BIN, or add luau to PATH.")


def write_shared_shim(assembled: Path):
    shim = r"""--!optimize 2
local M = {}

M.Vector3 = {
	new = vector.create,
	zero = vector.zero,
}

M.Vector2 = {
	new = function(x: number, y: number)
		return { X = x, Y = y, x = x, y = y }
	end,
	zero = { X = 0, Y = 0, x = 0, y = 0 },
}

M.Color3 = {
	new = function(r: number, g: number, b: number)
		return { R = r, G = g, B = b, r = r, g = g, b = b }
	end,
	fromRGB = function(r: number, g: number, b: number)
		return { R = r / 255, G = g / 255, B = b / 255 }
	end,
}

local function makeCFrame(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
	local c = { x or 0, y or 0, z or 0, r00 or 1, r01 or 0, r02 or 0, r10 or 0, r11 or 1, r12 or 0, r20 or 0, r21 or 0, r22 or 1 }
	return {
		GetComponents = function()
			return table.unpack(c)
		end,
		Position = vector.create(c[1], c[2], c[3]),
	}
end

M.CFrame = {
	new = makeCFrame,
	identity = makeCFrame(0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1),
}

M.Enum = setmetatable({}, {
	__index = function(_, enumName)
		return setmetatable({}, {
			__index = function(_, itemName)
				return { Name = itemName, Value = 0, EnumType = enumName }
			end,
		})
	end,
})

M.debug = {
	info = debug.info,
	traceback = debug.traceback,
	profilebegin = function() end,
	profileend = function() end,
}

local deferredQueue = {}
M.task = {
	spawn = function(fn, ...)
		local t = type(fn)
		if t == "function" then
			return fn(...)
		elseif t == "thread" then
			local ok, err = coroutine.resume(fn, ...)
			if not ok then
				error(err, 0)
			end
			return fn
		end
		return fn
	end,
	defer = function(fn, ...)
		table.insert(deferredQueue, { fn, ... })
	end,
	delay = function(_t, fn, ...)
		table.insert(deferredQueue, { fn, ... })
	end,
	cancel = function() end,
	wait = function()
		error("task.wait is unavailable in standalone synchronous luau harness", 2)
	end,
	synchronize = function() end,
	desynchronize = function() end,
}

function M.drainDeferred()
	local n = #deferredQueue
	if n == 0 then
		return
	end
	for i = 1, n do
		local item = deferredQueue[i]
		M.task.spawn(item[1], table.unpack(item, 2))
	end
	table.clear(deferredQueue)
end

local function makeSignal()
	local listeners = {}
	return {
		_listeners = listeners,
		Connect = function(_, callback)
			local entry = { cb = callback, connected = true }
			table.insert(listeners, entry)
			return {
				Connected = true,
				Disconnect = function(self)
					entry.connected = false
					self.Connected = false
				end,
			}
		end,
		Once = function(self, callback)
			local conn
			conn = self:Connect(function(...)
				conn:Disconnect()
				callback(...)
			end)
			return conn
		end,
		Wait = function()
			error("Signal:Wait is unavailable in standalone synchronous luau harness", 2)
		end,
		_fire = function(_, ...)
			for i = 1, #listeners do
				local entry = listeners[i]
				if entry.connected then
					entry.cb(...)
				end
			end
		end,
	}
end

local wireQueue = {}
local captureList = nil
local rawWireBytes = 0
local commitCount = 0

function M.resetWire()
	table.clear(wireQueue)
	rawWireBytes = 0
	commitCount = 0
	if captureList then
		table.clear(captureList)
	end
end

function M.setCapture(list)
	captureList = list
end

function M.getWireStats()
	return rawWireBytes, commitCount
end

local function recordArg(arg)
	if typeof(arg) == "buffer" then
		local sz = buffer.len(arg)
		rawWireBytes += sz
		if captureList then
			local copy = buffer.create(sz)
			buffer.copy(copy, 0, arg, 0, sz)
			table.insert(captureList, copy)
		end
	end
end

local function makeInstance(className: string, name: string?)
	local children = {}
	local attributes = {}
	local inst: any = {
		Name = name or className,
		ClassName = className,
		Parent = nil,
		OnServerEvent = makeSignal(),
		OnClientEvent = makeSignal(),
		OnServerInvoke = nil,
		OnClientInvoke = nil,
		ChildAdded = makeSignal(),
		ChildRemoved = makeSignal(),
		IsA = function(self, cls: string)
			if cls == "Instance" then
				return true
			end
			if cls == "BaseRemoteEvent" then
				return self.ClassName == "RemoteEvent" or self.ClassName == "UnreliableRemoteEvent"
			end
			return self.ClassName == cls
		end,
		FindFirstChild = function(_, childName: string)
			return children[childName]
		end,
		WaitForChild = function(_, childName: string)
			local c = children[childName]
			if not c then
				error("WaitForChild missing in sync harness: " .. tostring(childName), 2)
			end
			return c
		end,
		GetChildren = function()
			local list = {}
			for _, v in children do
				table.insert(list, v)
			end
			return list
		end,
		GetAttribute = function(_, k)
			return attributes[k]
		end,
		SetAttribute = function(_, k, v)
			attributes[k] = v
		end,
		Destroy = function(self)
			if self.Parent and self.Parent._removeChild then
				self.Parent._removeChild(self)
			end
			self.Parent = nil
		end,
		_addChild = function(child)
			children[child.Name] = child
		end,
		_removeChild = function(child)
			children[child.Name] = nil
		end,
		-- C-to-S does not count toward server-to-client state-sync wire stats.
		FireServer = function(self, ...)
			table.insert(wireQueue, { self, "server", { ... } })
		end,
		FireClient = function(self, player, ...)
			commitCount += 1
			local n = select("#", ...)
			for i = 1, n do
				recordArg(select(i, ...))
			end
			table.insert(wireQueue, { self, "client", player, { ... } })
		end,
		FireAllClients = function(self, ...)
			commitCount += 1
			local n = select("#", ...)
			for i = 1, n do
				recordArg(select(i, ...))
			end
			table.insert(wireQueue, { self, "all", { ... } })
		end,
		InvokeServer = function(self, ...)
			if self.OnServerInvoke then
				return self.OnServerInvoke(M.mockPlayer, ...)
			end
			return nil
		end,
	}

	local mt = {
		__index = function(_, k)
			return children[k]
		end,
		__newindex = function(t, k, v)
			if k == "Parent" then
				local old = rawget(t, "_parent")
				if old and old._removeChild then
					old._removeChild(t)
				end
				rawset(t, "_parent", v)
				if v and v._addChild then
					v._addChild(t)
				end
				return
			end
			if k == "Name" then
				local parent = rawget(t, "_parent")
				local oldName = rawget(t, "_name")
				if parent and oldName and parent._children then
					parent._children[oldName] = nil
				end
				rawset(t, "_name", v)
				rawset(t, "Name", v)
				if parent and parent._addChild then
					parent._addChild(t)
				end
				return
			end
			rawset(t, k, v)
		end,
	}
	rawset(inst, "_children", children)
	rawset(inst, "_name", name or className)
	rawset(inst, "_parent", nil)
	return setmetatable(inst, mt)
end

M.mockPlayer = {
	Name = "BenchPlayer",
	UserId = 1,
	ClassName = "Player",
	IsA = function(_, cls) return cls == "Player" or cls == "Instance" end,
	IsDescendantOf = function(self, ancestor) return self.Parent == ancestor end,
}
M.playersList = { M.mockPlayer }
M.replicatedStorage = makeInstance("ReplicatedStorage", "ReplicatedStorage")

local guidCounter = 0
local clockFn = os.clock
function M.makeEnv(isServer: boolean)
	local heartbeat = makeSignal()
	local postSim = makeSignal()
	local stepped = makeSignal()

	local runService = {
		IsServer = function() return isServer end,
		IsClient = function() return not isServer end,
		IsRunning = function() return true end,
		IsStudio = function() return true end,
		Heartbeat = heartbeat,
		PostSimulation = postSim,
		Stepped = stepped,
		RenderStepped = makeSignal(),
	}

	local players = {
		LocalPlayer = if not isServer then M.mockPlayer else nil,
		MaxPlayers = 10,
		GetPlayers = function() return M.playersList end,
		PlayerAdded = makeSignal(),
		PlayerRemoving = makeSignal(),
	}
	M.mockPlayer.Parent = players

	local httpService = {
		GenerateGUID = function()
			guidCounter += 1
			return string.format("00000000-0000-4000-8000-%012d", guidCounter)
		end,
	}

	local workspace = {
		GetServerTimeNow = function()
			return clockFn()
		end,
	}

	local game = {
		GetService = function(_, svc: string)
			if svc == "RunService" then return runService end
			if svc == "Players" then return players end
			if svc == "ReplicatedStorage" then return M.replicatedStorage end
			if svc == "HttpService" then return httpService end
			error("Unsupported mock service: " .. svc, 2)
		end,
	}

	local Instance = {
		new = function(cls: string, parent: any?)
			local o = makeInstance(cls, cls)
			if parent then
				o.Parent = parent
			end
			return o
		end,
	}

	return {
		game = game,
		Instance = Instance,
		workspace = workspace,
		Vector3 = M.Vector3,
		Vector2 = M.Vector2,
		Color3 = M.Color3,
		CFrame = M.CFrame,
		Enum = M.Enum,
		task = M.task,
		debug = M.debug,
		_G = {},
		heartbeat = heartbeat,
		postSim = postSim,
		stepped = stepped,
	}
end

function M.deliverWire()
	local idx = 1
	while idx <= #wireQueue do
		local pkt = wireQueue[idx]
		idx += 1
		local remote, dir = pkt[1], pkt[2]
		if dir == "server" then
			remote.OnServerEvent:_fire(M.mockPlayer, table.unpack(pkt[3]))
		elseif dir == "client" then
			remote.OnClientEvent:_fire(table.unpack(pkt[4]))
		elseif dir == "all" then
			remote.OnClientEvent:_fire(table.unpack(pkt[3]))
		end
	end
	table.clear(wireQueue)
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function M.toBase64(b: buffer): string
	local len = buffer.len(b)
	local out = table.create(math.ceil(len / 3) * 4)
	local idx, i = 1, 0
	while i < len do
		local b1 = buffer.readu8(b, i)
		local b2 = if i + 1 < len then buffer.readu8(b, i + 1) else 0
		local b3 = if i + 2 < len then buffer.readu8(b, i + 2) else 0
		local n = bit32.bor(bit32.lshift(b1, 16), bit32.lshift(b2, 8), b3)
		out[idx] = string.sub(B64, bit32.band(bit32.rshift(n, 18), 63) + 1, bit32.band(bit32.rshift(n, 18), 63) + 1)
		out[idx + 1] = string.sub(B64, bit32.band(bit32.rshift(n, 12), 63) + 1, bit32.band(bit32.rshift(n, 12), 63) + 1)
		out[idx + 2] = if i + 1 < len then string.sub(B64, bit32.band(bit32.rshift(n, 6), 63) + 1, bit32.band(bit32.rshift(n, 6), 63) + 1) else "="
		out[idx + 3] = if i + 2 < len then string.sub(B64, bit32.band(n, 63) + 1, bit32.band(n, 63) + 1) else "="
		idx += 4
		i += 3
	end
	return table.concat(out)
end

return M
"""
    (assembled / "_shim.luau").write_text(shim, encoding="utf-8")
    (assembled / "_env_server.luau").write_text('return require("./_shim").makeEnv(true)\n', encoding="utf-8")
    (assembled / "_env_client.luau").write_text('return require("./_shim").makeEnv(false)\n', encoding="utf-8")
    cw = (CHANNEL_DIR / "ChannelWorkloads.luau").read_text(encoding="utf-8")
    hdr, body = split_header_and_body(cw)
    (assembled / "ChannelWorkloads.luau").write_text(
        hdr + 'local Vector3 = require("./_shim").Vector3\n' + body,
        encoding="utf-8",
    )


def inject_env(text: str, env_path: str, shim_path: str, extra_repls: dict[str, str] | None = None) -> str:
    hdr, body = split_header_and_body(text)
    if extra_repls:
        for old, new in extra_repls.items():
            body = body.replace(old, new)
    needs_env = any(k in body for k in ["game:GetService", "game ~=", "Instance.new", "task.", "_G", "workspace:"])
    needs_types = any(re.search(rf"\b{t}\b", body) for t in ["Vector3", "Vector2", "Color3", "CFrame", "Enum"])
    needs_debug = "debug.profilebegin" in body or "debug.profileend" in body
    needs_warn = bool(re.search(r"\bwarn\s*\(", body))
    inject = []
    if needs_env:
        inject.append(f'local __env = require("{env_path}")')
        if "game:GetService" in body or "game ~=" in body:
            inject.append("local game = __env.game")
        if "Instance.new" in body:
            inject.append("local Instance = __env.Instance")
        if "task." in body:
            inject.append("local task = __env.task")
        if "workspace:" in body:
            inject.append("local workspace = __env.workspace")
        if "_G" in body:
            inject.append("local _G = __env._G")
    if needs_types or needs_debug:
        inject.append(f'local __sh = require("{shim_path}")')
        for t in ["Vector3", "Vector2", "Color3", "CFrame", "Enum"]:
            if re.search(rf"\b{t}\b", body):
                inject.append(f"local {t} = __sh.{t}")
        if needs_debug:
            inject.append("local debug = __sh.debug")
    if needs_warn:
        inject.append("local warn = print")
    return hdr + ("\n".join(inject) + "\n" if inject else "") + body


def copy_satset(assembled: Path):
    repls = {
        "require(script.Core.Batcher)": 'require("@self/Core/Batcher")',
        "require(script.Core.Bridge)": 'require("@self/Core/Bridge")',
        "require(script.Networking.Channel)": 'require("@self/Networking/Channel")',
        "require(script.Networking.Group)": 'require("@self/Networking/Group")',
        "require(script.Core.Guard)": 'require("@self/Core/Guard")',
        "require(script.Networking.Packet)": 'require("@self/Networking/Packet")',
        "require(script.Serialization.SchemaCompiler)": 'require("@self/Serialization/SchemaCompiler")',
        "require(script.Serialization.Serializer)": 'require("@self/Serialization/Serializer")',
        "require(script.Core.Transport)": 'require("@self/Core/Transport")',
        "require(script.Types)": 'require("@self/Types")',
        "require(script.Parent.Serialization.Sanitizer)": 'require("./Serialization/Sanitizer")',
        "require(script.Parent.Transport)": 'require("./Transport")',
        "require(script.Parent.Bridge)": 'require("./Bridge")',
        "require(script.Parent.Parent.Core.Batcher)": 'require("../Core/Batcher")',
        "require(script.Parent.Parent.Core.Connection)": 'require("../Core/Connection")',
        "require(script.Parent.Parent.Serialization.SchemaCompiler)": 'require("../Serialization/SchemaCompiler")',
        "require(script.Parent.Parent.Serialization.Serializer)": 'require("../Serialization/Serializer")',
        "require(script.Parent.Parent.Types)": 'require("../Types")',
        "require(script.Parent.Audience)": 'require("./Audience")',
        "require(script.Parent.Group)": 'require("./Group")',
        "require(script.Parent.Sanitizer)": 'require("./Sanitizer")',
        "require(script.Parent.SchemaCompiler)": 'require("./SchemaCompiler")',
    }
    for side in ("server", "client"):
        dst = assembled / f"satset_{side}"
        for p in (REPO_ROOT / "src").rglob("*.luau"):
            rel = p.relative_to(REPO_ROOT / "src")
            depth = len(rel.parts) - (1 if rel.name == "init.luau" else 0)
            pref = "./" if depth == 0 else "../" * depth
            out = dst / rel
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(inject_env(p.read_text(encoding="utf-8"), f"{pref}_env_{side}", f"{pref}_shim", repls), encoding="utf-8")


def copy_lync(assembled: Path):
    for side in ("server", "client"):
        dst = assembled / f"lync_{side}"
        for p in LYNC_LIB.rglob("*.luau"):
            rel = p.relative_to(LYNC_LIB)
            depth = len(rel.parts) - (1 if rel.name == "init.luau" else 0)
            pref = "./" if depth == 0 else "../" * depth
            txt = p.read_text(encoding="utf-8")
            # Luau CLI reports native vectors as "vector" instead of Roblox's "Vector3".
            extra = {'vec3 = "Vector3"': 'vec3 = "vector"'} if rel.as_posix() == "shape/Folds.luau" else None
            out = dst / rel
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(inject_env(txt, f"{pref}_env_{side}", f"{pref}_shim", extra), encoding="utf-8")


def copy_charm(assembled: Path):
    for side in ("server", "client"):
        c_dst = assembled / f"charm_{side}"
        for p in (VENDOR_DIR / "charm").rglob("*.luau"):
            rel = p.relative_to(VENDOR_DIR / "charm")
            depth = len(rel.parts) - (1 if rel.name == "init.luau" else 0)
            pref = "./" if depth == 0 else "../" * depth
            out = c_dst / rel
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(inject_env(p.read_text(encoding="utf-8"), f"{pref}_env_{side}", f"{pref}_shim"), encoding="utf-8")

        cs_dst = assembled / f"charm_sync_{side}"
        for p in (VENDOR_DIR / "charm_sync").rglob("*.luau"):
            rel = p.relative_to(VENDOR_DIR / "charm_sync")
            depth = len(rel.parts) - (1 if rel.name == "init.luau" else 0)
            pref = "./" if depth == 0 else "../" * depth
            out = cs_dst / rel
            out.parent.mkdir(parents=True, exist_ok=True)
            if rel.as_posix() == "Charm.luau":
                out.write_text(f'return require("../charm_{side}")\n', encoding="utf-8")
            else:
                out.write_text(inject_env(p.read_text(encoding="utf-8"), f"{pref}_env_{side}", f"{pref}_shim"), encoding="utf-8")


def copy_replecs(assembled: Path):
    for side in ("server", "client"):
        root = assembled / f"replecs_root_{side}"
        root.mkdir(parents=True, exist_ok=True)
        jecs_src = (VENDOR_DIR / "jecs.luau").read_text(encoding="utf-8")
        (root / "jecs.luau").write_text(inject_env(jecs_src, f"../_env_{side}", "../_shim"), encoding="utf-8")
        r_dst = root / "replecs"
        for p in (VENDOR_DIR / "replecs").rglob("*.luau"):
            rel = p.relative_to(VENDOR_DIR / "replecs")
            depth = len(rel.parts) - (1 if rel.name == "init.luau" else 0)
            pref = "../" * (depth + 1)
            out = r_dst / rel
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(inject_env(p.read_text(encoding="utf-8"), f"{pref}_env_{side}", f"{pref}_shim"), encoding="utf-8")


def assemble_all(assembled: Path):
    write_shared_shim(assembled)
    copy_satset(assembled)
    copy_lync(assembled)
    copy_charm(assembled)
    copy_replecs(assembled)

    adapters = r"""--!optimize 2
local shim = require("./_shim")
local CW = require("./ChannelWorkloads")
local M = {}

function M.setup(tool: string, workload: string, verifyAll: boolean?)
	local envS = require("./_env_server")
	local envC = require("./_env_client")
	local spec = CW.WORKLOADS[workload]
	local entityCount = spec.entityCount

	local clientStates = table.create(entityCount)
	local recv = 0
	local bad = 0
	local chk = 0
	local active = false
	local frameExpected = nil

	local function recordUpdate(id: number, state)
		if not active then
			clientStates[id] = state
			return
		end
		clientStates[id] = state
		recv += 1
		chk = (chk + CW.checksumEntity(id, state)) % 2147483647
		if verifyAll and frameExpected ~= nil then
			local exp = frameExpected[id]
			if exp == nil or not CW.compareEntity(exp, state) then
				bad += 1
			end
		end
	end

	local function finish(mutateFn, flushFn)
		return {
			activate = function()
				recv = 0
				bad = 0
				chk = 0
				active = true
			end,
			setFrameExpected = function(exp)
				frameExpected = exp
			end,
			mutate = mutateFn,
			flush = function()
				flushFn()
				shim.drainDeferred()
			end,
			deliver = shim.deliverWire,
			getRecv = function() return recv end,
			getBad = function() return bad end,
			getChk = function() return chk end,
			getClientState = function(id) return clientStates[id] end,
		}
	end

	if tool == "satset_reliable" or tool == "satset_unreliable" then
		local isUnreliable = (tool == "satset_unreliable")
		local SS = require("./satset_server")
		local SC = require("./satset_client")
		SS.start({ batching = { reliableThreshold = 0, maxPacketsPerFrame = 0 }, guard = { studioBypass = true } })
		SC.start({ batching = { reliableThreshold = 0, maxPacketsPerFrame = 0 } })
		local function defChan(S)
			local T = S.Types
			return S.defineChannel({
				name = "StateBench",
				schema = {
					position = T.Vector3F16,
					health = T.u16,
					flags = T.u8,
				},
				unreliable = isUnreliable,
				resyncInterval = 5,
			})
		end
		local sChan = defChan(SS)
		local cChan = defChan(SC)
		cChan:subscribe(function(id, state)
			recordUpdate(id, state)
		end)
		shim.drainDeferred()
		shim.deliverWire()

		local handles = table.create(entityCount)
		for id = 1, entityCount do
			handles[id] = sChan:create(id, CW.initialState(id))
		end
		envS.postSim:_fire(1/60)
		shim.deliverWire()

		return finish(function(updates)
			for i = 1, #updates do
				local u = updates[i]
				local h = handles[u.id]
				h:set("position", u.position)
				if u.health ~= nil then
					h:set("health", u.health)
				end
				if u.flags ~= nil then
					h:set("flags", u.flags)
				end
			end
		end, function()
			envS.postSim:_fire(1/60)
		end)

	elseif tool == "lync_set" then
		local LS = require("./lync_server")
		local LC = require("./lync_client")
		local function defNet(L)
			return L.define("satset_state", {
				Entities = L.replicate(L.struct({
					position = L.vec3(L.quant(-2048, 2048, 0.25)),
					health = L.int(0, 65535),
					flags = L.int(0, 255),
				})),
			})
		end
		local sNet = defNet(LS)
		local cNet = defNet(LC)
		LS.start()
		LC.start()
		shim.deliverWire()
		shim.deliverWire()

		cNet.Entities:onAdded(function(id, rec)
			recordUpdate(id, rec)
		end)
		cNet.Entities:onChanged(function(id, rec)
			recordUpdate(id, rec)
		end)

		local sSet = sNet.Entities
		for id = 1, entityCount do
			sSet:add(id, CW.initialState(id))
		end
		LS.flush(1048576)
		shim.deliverWire()

		-- Lync Sync.update copies values immediately and does not retain the fields table.
		local patchP = { position = vector.zero }
		local patchPH = { position = vector.zero, health = 0 }
		local patchPF = { position = vector.zero, flags = 0 }
		local patchPHF = { position = vector.zero, health = 0, flags = 0 }
		return finish(function(updates)
			for i = 1, #updates do
				local u = updates[i]
				if u.health ~= nil and u.flags ~= nil then
					patchPHF.position = u.position
					patchPHF.health = u.health
					patchPHF.flags = u.flags
					sSet:update(u.id, patchPHF)
				elseif u.health ~= nil then
					patchPH.position = u.position
					patchPH.health = u.health
					sSet:update(u.id, patchPH)
				elseif u.flags ~= nil then
					patchPF.position = u.position
					patchPF.flags = u.flags
					sSet:update(u.id, patchPF)
				else
					patchP.position = u.position
					sSet:update(u.id, patchP)
				end
			end
		end, function()
			LS.flush(1048576)
		end)

	elseif tool == "replecs_jecs" then
		local jecsS = require("./replecs_root_server/jecs")
		local replecsS = require("./replecs_root_server/replecs")
		local jecsC = require("./replecs_root_client/jecs")
		local replecsC = require("./replecs_root_client/replecs")

		-- Matches Satset.Types.Vector3F16 (6 bytes/vec3; NaN/Inf map to 0, overflow clamps to 0x7BFF).
		local f32Scratch = buffer.create(4)
		local f16Lut = buffer.create(64 * 8)
		for s = 0, 1 do
			local sgn = if s == 1 then -1 else 1
			local base = s * 32
			buffer.writef32(f16Lut, base * 8, sgn * (2 ^ -24))
			buffer.writef32(f16Lut, base * 8 + 4, 0)
			for e = 1, 30 do
				buffer.writef32(f16Lut, (base + e) * 8, sgn * (2 ^ (e - 25)))
				buffer.writef32(f16Lut, (base + e) * 8 + 4, 1024)
			end
			buffer.writef32(f16Lut, (base + 31) * 8, 0)
			buffer.writef32(f16Lut, (base + 31) * 8 + 4, 0)
		end
		local function packF16(v: number): number
			buffer.writef32(f32Scratch, 0, v)
			local bits = buffer.readu32(f32Scratch, 0)
			local sign = bit32.band(bit32.rshift(bits, 16), 0x8000)
			local absBits = bit32.band(bits, 0x7FFFFFFF)
			if absBits >= 0x38800000 and absBits < 0x477FE000 then
				return sign + bit32.rshift(absBits - 0x37FFF000, 13)
			end
			if absBits == 0 then
				return sign
			end
			if absBits >= 0x477FE000 then
				if v - v ~= 0 then
					return 0
				end
				return sign + 0x7BFF
			end
			local sub = math.round(math.abs(v) * 16777216)
			return sign + (if sub >= 1024 then 0x0400 else sub)
		end
		local function unpackF16(raw: number): number
			local idx = bit32.rshift(raw, 10) * 8
			return (buffer.readf32(f16Lut, idx + 4) + bit32.band(raw, 0x03FF)) * buffer.readf32(f16Lut, idx)
		end

		-- Replecs copies returned buffers immediately (cursor.luau:49), so scratch buffers avoid per-write allocations.
		local vecBuf = buffer.create(6)
		local u16Buf = buffer.create(2)
		local u8Buf = buffer.create(1)
		local vecSerdes = {
			bytespan = 6,
			includes_variants = false,
			serialize = function(v: Vector3)
				buffer.writeu16(vecBuf, 0, packF16(v.X))
				buffer.writeu16(vecBuf, 2, packF16(v.Y))
				buffer.writeu16(vecBuf, 4, packF16(v.Z))
				return vecBuf
			end,
			deserialize = function(b: buffer)
				return vector.create(
					unpackF16(buffer.readu16(b, 0)),
					unpackF16(buffer.readu16(b, 2)),
					unpackF16(buffer.readu16(b, 4))
				)
			end,
		}
		local u16Serdes = {
			bytespan = 2,
			includes_variants = false,
			serialize = function(v: number)
				buffer.writeu16(u16Buf, 0, v)
				return u16Buf
			end,
			deserialize = function(b: buffer)
				return buffer.readu16(b, 0)
			end,
		}
		local u8Serdes = {
			bytespan = 1,
			includes_variants = false,
			serialize = function(v: number)
				buffer.writeu8(u8Buf, 0, v)
				return u8Buf
			end,
			deserialize = function(b: buffer)
				return buffer.readu8(b, 0)
			end,
		}

		local function makeWorld(jecs, replecs)
			local w = jecs.world()
			local Position = w:component()
			local Health = w:component()
			local Flags = w:component()
			local BenchId = w:component()
			w:set(Position, jecs.Name, "Position")
			w:set(Health, jecs.Name, "Health")
			w:set(Flags, jecs.Name, "Flags")
			w:set(BenchId, jecs.Name, "BenchId")
			w:add(Position, replecs.shared)
			w:add(Health, replecs.shared)
			w:add(Flags, replecs.shared)
			w:add(BenchId, replecs.shared)
			w:set(Position, replecs.serdes, vecSerdes)
			w:set(Health, replecs.serdes, u16Serdes)
			w:set(Flags, replecs.serdes, u8Serdes)
			w:set(BenchId, replecs.serdes, u16Serdes)
			return w, { Position = Position, Health = Health, Flags = Flags, BenchId = BenchId }
		end

		local sWorld, sComp = makeWorld(jecsS, replecsS)
		local cWorld, cComp = makeWorld(jecsC, replecsC)
		local sRep = replecsS.create_server(sWorld)
		local cRep = replecsC.create_client(cWorld)
		sRep:init(sWorld)
		cRep:init(cWorld)

		local remote = envS.Instance.new("RemoteEvent")
		remote.Name = "ReplecsBench"
		remote.Parent = shim.replicatedStorage

		local replecsStates = table.create(entityCount)
		local touched = {}
		local touchedSet = {}
		local function emitTouched()
			for i = 1, #touched do
				local ent = touched[i]
				touchedSet[ent] = nil
				local id = cWorld:get(ent, cComp.BenchId)
				if id ~= nil then
					local pos = cWorld:get(ent, cComp.Position)
					local hp = cWorld:get(ent, cComp.Health)
					local fl = cWorld:get(ent, cComp.Flags)
					local st = replecsStates[id]
					if st == nil then
						st = { position = pos, health = hp, flags = fl }
						replecsStates[id] = st
					else
						st.position = pos
						st.health = hp
						st.flags = fl
					end
					recordUpdate(id, st)
				end
			end
			table.clear(touched)
		end
		local function markTouched(ent)
			if not touchedSet[ent] then
				touchedSet[ent] = true
				table.insert(touched, ent)
			end
		end
		cWorld:added(cComp.Position, function(ent)
			markTouched(ent)
		end)
		cWorld:changed(cComp.Position, function(ent)
			markTouched(ent)
		end)

		remote.OnClientEvent:Connect(function(buf, variants)
			cRep:apply_updates(buf, variants)
			emitTouched()
		end)

		local entities = table.create(entityCount)
		for id = 1, entityCount do
			local st = CW.initialState(id)
			local ent = sWorld:entity()
			sWorld:set(ent, sComp.BenchId, id)
			sWorld:set(ent, sComp.Position, st.position)
			sWorld:set(ent, sComp.Health, st.health)
			sWorld:set(ent, sComp.Flags, st.flags)
			sRep:set_networked(ent)
			sRep:set_once(ent, sComp.BenchId)
			sRep:set_reliable(ent, sComp.Position)
			sRep:set_reliable(ent, sComp.Health)
			sRep:set_reliable(ent, sComp.Flags)
			entities[id] = ent
		end

		sRep:mark_player_ready(shim.mockPlayer)
		for _ in sRep:collect_updates() do
		end
		local fullBuf, fullVariants = sRep:get_full(shim.mockPlayer)
		cRep:apply_full(fullBuf, fullVariants)
		emitTouched()

		return finish(function(updates)
			for i = 1, #updates do
				local u = updates[i]
				local ent = entities[u.id]
				sWorld:set(ent, sComp.Position, u.position)
				if u.health ~= nil then
					sWorld:set(ent, sComp.Health, u.health)
				end
				if u.flags ~= nil then
					sWorld:set(ent, sComp.Flags, u.flags)
				end
			end
		end, function()
			for player, buf, variants in sRep:collect_updates() do
				if variants ~= nil then
					remote:FireClient(player, buf, variants)
				else
					remote:FireClient(player, buf)
				end
			end
		end)

	elseif tool == "charm_sync" then
		local CharmS = require("./charm_server")
		local CharmSyncS = require("./charm_sync_server")
		local CharmC = require("./charm_client")
		local CharmSyncC = require("./charm_sync_client")

		CharmSyncS.config.interval = -1
		CharmSyncS.config.preserveHistory = false
		CharmSyncS.config.fixArrays = false
		CharmSyncS.config.validatePatches = false
		CharmSyncC.config.interval = -1
		CharmSyncC.config.preserveHistory = false
		CharmSyncC.config.fixArrays = false
		CharmSyncC.config.validatePatches = false

		local idKeys = table.create(entityCount)
		local keyToId = {}
		local curMap = {}
		for id = 1, entityCount do
			local k = tostring(id)
			idKeys[id] = k
			keyToId[k] = id
			curMap[k] = CW.initialState(id)
		end

		local serverAtom = CharmS.atom(curMap)
		local clientAtom = CharmC.atom({})

		local remote = envS.Instance.new("RemoteEvent")
		remote.Name = "CharmSyncBench"
		remote.Parent = shim.replicatedStorage

		CharmSyncS.server.connect(function(player, payloads)
			remote:FireClient(player, payloads)
		end)
		CharmSyncS.server.addSignalsToClient(shim.mockPlayer, { entities = serverAtom })
		CharmSyncC.client.addSignals({ entities = clientAtom })

		remote.OnClientEvent:Connect(function(payloads)
			CharmSyncC.client.patch(payloads)
			local current = clientAtom()
			for i = 1, #payloads do
				local payload = payloads[i]
				local entPatch = payload.data and payload.data.entities
				if entPatch ~= nil then
					for k in entPatch do
						local id = keyToId[k]
						local st = current[k]
						if id ~= nil and st ~= nil then
							recordUpdate(id, st)
						end
					end
				end
			end
		end)

		CharmSyncS.server.flush()
		shim.deliverWire()

		return finish(function(updates)
			local nextMap = table.clone(curMap)
			for i = 1, #updates do
				local u = updates[i]
				nextMap[idKeys[u.id]] = {
					position = u.fullPosition,
					health = u.fullHealth,
					flags = u.fullFlags,
				}
			end
			curMap = nextMap
			serverAtom(nextMap)
		end, function()
			CharmSyncS.server.flush()
		end)

	elseif tool == "raw_delta" then
		local remote = envS.Instance.new("RemoteEvent")
		remote.Name = "RawDeltaBench"
		remote.Parent = shim.replicatedStorage

		for id = 1, entityCount do
			clientStates[id] = CW.initialState(id)
		end

		remote.OnClientEvent:Connect(function(patch)
			for i = 1, #patch do
				local delta = patch[i]
				local id = delta.id
				local st = clientStates[id]
				if st == nil then
					st = { position = delta.position, health = delta.health, flags = delta.flags }
				else
					if delta.position ~= nil then st.position = delta.position end
					if delta.health ~= nil then st.health = delta.health end
					if delta.flags ~= nil then st.flags = delta.flags end
				end
				recordUpdate(id, st)
			end
		end)

		local rawBatch = table.create(spec.activePerFrame)
		for i = 1, spec.activePerFrame do
			rawBatch[i] = { id = 0, position = vector.zero }
		end
		local pending = nil
		return finish(function(updates)
			for i = 1, #updates do
				local u = updates[i]
				local entry = rawBatch[i]
				entry.id = u.id
				entry.position = u.position
				entry.health = u.health
				entry.flags = u.flags
			end
			pending = rawBatch
		end, function()
			if pending ~= nil then
				remote:FireAllClients(pending)
				pending = nil
			end
		end)
	else
		error("Unsupported channel benchmark adapter: " .. tool, 2)
	end
end

return M
"""
    (assembled / "_adapters.luau").write_text(adapters, encoding="utf-8")


def write_runner(
    assembled: Path, tool: str, workload: str, warmup: int, frames: int, mode: Literal["timing", "verify", "wire", "gc"]
) -> Path:
    sp = assembled / "_run_channel.luau"
    capture = "true" if mode == "wire" else "false"
    verify_all = "true" if mode == "verify" else "false"
    measure_gc = "true" if mode == "gc" else "false"
    sp.write_text(f"""--!optimize 2
local shim = require("./_shim")
local CW = require("./ChannelWorkloads")
local adapters = require("./_adapters")

local WORKLOAD, WARMUP, FRAMES = "{workload}", {warmup}, {frames}
local VERIFY_ALL = {verify_all}
local MEASURE_GC = {measure_gc}
local TOTAL = WARMUP + FRAMES
local spec = CW.WORKLOADS[WORKLOAD]

local authStates = CW.makeInitialStates(WORKLOAD)
local frameUpdates = table.create(TOTAL)
local frameExpected = if VERIFY_ALL then table.create(TOTAL) else nil
for f = 1, TOTAL do
	local ups = CW.stepState(WORKLOAD, f, authStates)
	frameUpdates[f] = ups
	if VERIFY_ALL then
		local expMap = table.create(#ups)
		for i = 1, #ups do
			local u = ups[i]
			expMap[u.id] = {{ position = u.fullPosition, health = u.fullHealth, flags = u.fullFlags }}
		end
		frameExpected[f] = expMap
	end
end

local capList = if {capture} then {{}} else nil
shim.setCapture(capList)
local a = adapters.setup("{tool}", WORKLOAD, VERIFY_ALL)
a.activate()
collectgarbage("collect")

local mutMs = table.create(FRAMES)
local flMs = table.create(FRAMES)
local decMs = table.create(FRAMES)
local frameMs = table.create(FRAMES)
local gcPosKb = 0
local gcNetKb = 0
local totalStart = 0

for f = 1, TOTAL do
	if f == WARMUP + 1 then
		shim.resetWire()
		totalStart = os.clock()
	end
	local ups = frameUpdates[f]
	if VERIFY_ALL then
		a.setFrameExpected(frameExpected[f])
	end

	local gc0 = if MEASURE_GC and f > WARMUP then collectgarbage("count") else 0
	local t0 = os.clock()
	a.mutate(ups)
	local t1 = os.clock()
	a.flush()
	local t2 = os.clock()
	a.deliver()
	local t3 = os.clock()
	if f > WARMUP then
		local idx = f - WARMUP
		mutMs[idx] = (t1 - t0) * 1000
		flMs[idx] = (t2 - t1) * 1000
		decMs[idx] = (t3 - t2) * 1000
		frameMs[idx] = (t3 - t0) * 1000
		if MEASURE_GC then
			local delta = collectgarbage("count") - gc0
			gcNetKb += delta
			if delta > 0 then
				gcPosKb += delta
			end
		end
	end
end
local totalMs = (os.clock() - totalStart) * 1000

local finalBad = 0
if VERIFY_ALL then
	for id = 1, spec.entityCount do
		local got = a.getClientState(id)
		if got == nil or not CW.compareEntity(authStates[id], got) then
			finalBad += 1
		end
	end
end

local recv = a.getRecv()
local exp = TOTAL * spec.activePerFrame
local bad = a.getBad()
local rawBytes, commits = shim.getWireStats()
print(string.format("RES|{tool}|{workload}|recv=%d|exp=%d|bad=%d|finalBad=%d|chk=%d|totalMs=%.3f|rawBytes=%d|commits=%d|gcPosKb=%.3f|gcNetKb=%.3f",
	recv, exp, bad, finalBad, a.getChk(), totalMs, rawBytes, commits, gcPosKb, gcNetKb))
if {capture} then
	for i = 1, #capList do
		print("PKT|" .. shim.toBase64(capList[i]))
	end
elseif not MEASURE_GC then
	print("MUT|" .. table.concat(mutMs, ","))
	print("FL|" .. table.concat(flMs, ","))
	print("DEC|" .. table.concat(decMs, ","))
	print("MS|" .. table.concat(frameMs, ","))
end
""", encoding="utf-8")
    return sp


def pct(vals, p):
    s = sorted(vals)
    k = (len(s) - 1) * p / 100
    f, c = math.floor(k), math.ceil(k)
    return s[int(k)] if f == c else s[f] + (s[c] - s[f]) * (k - f)


def make_zstd_compressor(level: int = 1):
    if zstandard is not None:
        cctx = zstandard.ZstdCompressor(level=level)
        return lambda raw: len(cctx.compress(raw))
    zbin = shutil.which("zstd")
    if zbin:
        return lambda raw: len(subprocess.check_output([zbin, f"-{level}", "-q", "-c"], input=raw))
    raise RuntimeError("Neither Python 'zstandard' nor 'zstd' CLI is available.")


def parse_res(stdout: str) -> dict[str, str]:
    res_line = next((ln for ln in stdout.splitlines() if ln.startswith("RES|")), "")
    if not res_line:
        raise RuntimeError(f"missing RES line in output:\n{stdout[:500]}")
    return dict(kv.split("=", 1) for kv in res_line.split("|")[3:])


def run_verify(assembled: Path, luau_bin: str, luau_flags: list[str]) -> None:
    print(f"=== VERIFY HEADLESS CHANNEL STATE SYNC (flags: {' '.join(luau_flags)}) ===")
    failures = 0
    for wl in WORKLOADS:
        for tool in HEADLESS_TOOLS:
            sp = write_runner(assembled, tool, wl, 0, 5, "verify")
            proc = subprocess.run([luau_bin, *luau_flags, str(sp)], capture_output=True, text=True, cwd=str(assembled), timeout=30)
            if proc.returncode != 0:
                err = (proc.stderr.strip().splitlines() or ["unknown error"])[0]
                print(f"  FAIL {wl:18s} {tool:18s} exit={proc.returncode} err={err}")
                failures += 1
                continue
            parts = parse_res(proc.stdout)
            ok = (
                int(parts["recv"]) == int(parts["exp"])
                and int(parts["bad"]) == 0
                and int(parts["finalBad"]) == 0
                and (tool not in BUFFER_TOOLS or int(parts["rawBytes"]) > 0)
            )
            if ok:
                print(f"  PASS {wl:18s} {tool:18s} recv={parts['recv']}/{parts['exp']} bad=0 finalBad=0 rawBytes={parts['rawBytes']} commits={parts['commits']}")
            else:
                print(f"  FAIL {wl:18s} {tool:18s} {parts}")
                failures += 1
    total = len(WORKLOADS) * len(HEADLESS_TOOLS)
    if failures:
        sys.exit(f"Channel round-trip verify failed ({failures}/{total} failed).")
    print(f"VERIFY OK: {total}/{total} checks passed.")


def run_benchmarks(assembled: Path, luau_bin: str, luau_flags: list[str], passes: int, frames: int, out_dir: Path) -> None:
    zstd1_len = make_zstd_compressor(1)
    zstd3_len = make_zstd_compressor(3)
    active_counts = {"Entities100": 100, "Entities300": 300, "Entities300Sparse": 30}
    entity_counts = {"Entities100": 100, "Entities300": 300, "Entities300Sparse": 300}
    warmup = 10
    results = {}

    print(f"=== HEADLESS CHANNEL CPU BENCHMARK ({' '.join(luau_flags)}, {passes} passes x {frames} frames, warmup={warmup}) ===")
    for wl in WORKLOADS:
        active_per_frame = active_counts[wl]
        updates_total = frames * active_per_frame
        data = {t: {"ms": [], "mut": [], "fl": [], "dec": []} for t in HEADLESS_TOOLS}
        for p in range(passes):
            order = HEADLESS_TOOLS if p % 2 == 0 else list(reversed(HEADLESS_TOOLS))
            for t in order:
                sp = write_runner(assembled, t, wl, warmup, frames, "timing")
                proc = subprocess.run([luau_bin, *luau_flags, str(sp)], capture_output=True, text=True, cwd=str(assembled), timeout=90)
                if proc.returncode != 0:
                    raise RuntimeError(f"{wl}/{t} timing failed: {proc.stderr.strip()}")
                parts = parse_res(proc.stdout)
                if int(parts["recv"]) != int(parts["exp"]):
                    raise RuntimeError(f"{wl}/{t} integrity failed: recv={parts['recv']} exp={parts['exp']}")
                for ln in proc.stdout.splitlines():
                    if ln.startswith("MUT|"):
                        data[t]["mut"].extend(float(x) for x in ln[4:].split(","))
                    elif ln.startswith("FL|"):
                        data[t]["fl"].extend(float(x) for x in ln[3:].split(","))
                    elif ln.startswith("DEC|"):
                        data[t]["dec"].extend(float(x) for x in ln[4:].split(","))
                    elif ln.startswith("MS|"):
                        data[t]["ms"].extend(float(x) for x in ln[3:].split(","))

        wire_info = {}
        gc_info = {}
        for t in HEADLESS_TOOLS:
            sp_w = write_runner(assembled, t, wl, warmup, frames, "wire")
            proc_w = subprocess.run([luau_bin, *luau_flags, str(sp_w)], capture_output=True, text=True, cwd=str(assembled), timeout=90)
            if proc_w.returncode != 0:
                raise RuntimeError(f"{wl}/{t} wire failed: {proc_w.stderr.strip()}")
            pw = parse_res(proc_w.stdout)
            commits = int(pw["commits"])
            if t in BUFFER_TOOLS:
                pkts = [base64.b64decode(ln[4:]) for ln in proc_w.stdout.splitlines() if ln.startswith("PKT|")]
                raw_tot = sum(len(pkt) for pkt in pkts)
                z1_tot = sum(zstd1_len(pkt) for pkt in pkts)
                z3_tot = sum(zstd3_len(pkt) for pkt in pkts)
                wire_info[t] = {
                    "commits": commits,
                    "calls_per_frame": round(commits / frames, 3),
                    "bytes_per_call": round(raw_tot / commits, 1) if commits else 0.0,
                    "raw_b_update": round(raw_tot / updates_total, 3),
                    "zstd1_b_update": round(z1_tot / updates_total, 3),
                    "zstd3_b_update": round(z3_tot / updates_total, 3),
                    "est_kbs_zstd1": round((z1_tot / frames) * 60 / 1024, 2),
                    "est_kbs_zstd3": round((z3_tot / frames) * 60 / 1024, 2),
                }
            else:
                wire_info[t] = {
                    "commits": commits,
                    "calls_per_frame": round(commits / frames, 3),
                    "bytes_per_call": None,
                    "raw_b_update": None,
                    "zstd1_b_update": None,
                    "zstd3_b_update": None,
                    "est_kbs_zstd1": None,
                    "est_kbs_zstd3": None,
                }

            sp_g = write_runner(assembled, t, wl, warmup, frames, "gc")
            proc_g = subprocess.run([luau_bin, *luau_flags, str(sp_g)], capture_output=True, text=True, cwd=str(assembled), timeout=90)
            if proc_g.returncode != 0:
                raise RuntimeError(f"{wl}/{t} gc failed: {proc_g.stderr.strip()}")
            pg = parse_res(proc_g.stdout)
            gc_info[t] = {
                "gc_pos_b_update": round(float(pg["gcPosKb"]) * 1024 / updates_total, 1),
                "gc_net_b_update": round(float(pg["gcNetKb"]) * 1024 / updates_total, 1),
            }

        results[wl] = {}
        print(f"\n  [{wl}] (entities={entity_counts[wl]}, active/frame={active_per_frame})")
        for t in HEADLESS_TOOLS:
            ms = data[t]["ms"]
            wi = wire_info[t]
            gi = gc_info[t]
            row = {
                "p50_ms": round(pct(ms, 50), 3),
                "p95_ms": round(pct(ms, 95), 3),
                "iqr_ms": round(pct(ms, 75) - pct(ms, 25), 3),
                "mutate_ms_p50": round(pct(data[t]["mut"], 50), 3),
                "flush_ms_p50": round(pct(data[t]["fl"], 50), 3),
                "decode_ms_p50": round(pct(data[t]["dec"], 50), 3),
                **gi,
                **wi,
            }
            results[wl][t] = row
            wire_str = (
                f"raw={row['raw_b_update']:5.2f} z1={row['zstd1_b_update']:5.2f} z3={row['zstd3_b_update']:5.2f}B/u "
                f"calls/f={row['calls_per_frame']:.2f} B/call={row['bytes_per_call']:.0f} kbs3={row['est_kbs_zstd3']:.2f}"
                if row["raw_b_update"] is not None
                else f"lua-table calls/f={row['calls_per_frame']:.2f}"
            )
            print(
                f"    {t:18s} p50={row['p50_ms']:6.3f} p95={row['p95_ms']:6.3f} iqr={row['iqr_ms']:5.3f} "
                f"(mut={row['mutate_ms_p50']:.3f} fl={row['flush_ms_p50']:.3f} dec={row['decode_ms_p50']:.3f}) "
                f"gc+={row['gc_pos_b_update']:6.1f}B/u {wire_str}"
            )

    out_dir.mkdir(parents=True, exist_ok=True)
    payload = {
        "meta": {
            "luau_version": os.environ.get("LUAU_VERSION", "0.751"),
            "flags": " ".join(luau_flags),
            "os": f"{platform.system()} {platform.machine()}",
            "cpu": detect_cpu(),
            "passes": passes,
            "frames_per_pass": frames,
            "warmup_frames": warmup,
            "satset_version": detect_satset_version(),
            "git_sha": detect_git_sha(),
            "pins": {
                "satset": detect_satset_version(),
                "lync": "v4.0.3 4cd65a8 (budget lifted via Lync.flush(1048576), reused patch tables)",
                "replecs": "v0.4.0-rc.5 8ff0a47 (6B f16 Vector3 serdes, reused scratch buffers and client state tables)",
                "jecs": "v1.0.15 c1c8e69",
                "charm": "v0.11.1 af4eb52",
                "charm_sync": "v0.4.1 af4eb52 (interval=-1, preserveHistory=false, fixArrays=false, validatePatches=false)",
                "raw_delta": "hand-written dense Lua array patch (reused batch table)",
            },
            "note": "Server-to-client Channel state sync benchmark. Timings split mutate, flush, and decode; GC uses a separate isolated pass (collectgarbage('count')). Wire sizes use zstd -1 and -3 for buffer-backed codecs; Lua table codecs report calls/frame only. est_kbs_zstd3 uses compressed bytes/frame * 60 / 1024 (KB/s) to match Roblox Stats.DataSendKbps.",
        },
        "results": results,
    }
    json_path = out_dir / "channel-cpu-benchmark.json"
    json_path.write_text(json.dumps(payload, indent=4) + "\n", encoding="utf-8")
    print(f"\nSAVED JSON: {json_path} ({json_path.stat().st_size:,} bytes)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--verify", action="store_true")
    ap.add_argument("--passes", type=int, default=5)
    ap.add_argument("--frames", type=int, default=60)
    ap.add_argument("--flag", type=str, default="--codegen -O2")
    ap.add_argument("--luau", type=str, default=None)
    ap.add_argument("--out-dir", type=Path, default=Path("/tmp/satset-channel-bench"))
    args = ap.parse_args()

    luau_bin = resolve_luau(args.luau)
    luau_flags = shlex.split(args.flag)
    with tempfile.TemporaryDirectory(prefix="satset-ch-") as tmp:
        assembled = Path(tmp)
        assemble_all(assembled)
        if args.verify:
            run_verify(assembled, luau_bin, luau_flags)
            return
        run_benchmarks(assembled, luau_bin, luau_flags, args.passes, args.frames, args.out_dir)


if __name__ == "__main__":
    main()
