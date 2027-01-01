#!/usr/bin/env python3
"""Run headless Luau CPU and Zstd-1 wire benchmarks for Satset and compatible peers."""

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

try:
    import zstandard
except ImportError:
    zstandard = None

REPO_ROOT = Path(__file__).resolve().parents[2]
MODES_DIR = REPO_ROOT / "benchmarks/src/shared/modes"

BENCHES = ["SingleValue", "Mixed", "Booleans", "Entities", "Vectors", "Strings"]
HEADLESS_TOOLS = ["satset", "blinkblox", "netray_compile", "ion", "blink", "courier"]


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
        return subprocess.check_output(["git", "-C", str(REPO_ROOT), "rev-parse", "--short", "HEAD"], text=True).strip()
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

M.CFrame = {
	new = function(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
		local c = { x or 0, y or 0, z or 0, r00 or 1, r01 or 0, r02 or 0, r10 or 0, r11 or 1, r12 or 0, r20 or 0, r21 or 0, r22 or 1 }
		return {
			GetComponents = function()
				return table.unpack(c)
			end,
			Position = vector.create(c[1], c[2], c[3]),
		}
	end,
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

local deferredQueue = {}
M.task = {
	spawn = function(fn, ...)
		if type(fn) == "function" then
			return fn(...)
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
		item[1](table.unpack(item, 2))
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
		FireServer = function(self, ...)
			commitCount += 1
			local n = select("#", ...)
			for i = 1, n do
				recordArg(select(i, ...))
			end
			table.insert(wireQueue, { self, "server", { ... } })
		end,
		FireClient = function(self, player, ...)
			table.insert(wireQueue, { self, "client", player, { ... } })
		end,
		FireAllClients = function(self, ...)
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
M.sharedScript = makeInstance("Folder", "CourierScript")

local guidCounter = 0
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
		Vector3 = M.Vector3,
		Vector2 = M.Vector2,
		Color3 = M.Color3,
		CFrame = M.CFrame,
		Enum = M.Enum,
		task = M.task,
		_G = {},
		heartbeat = heartbeat,
		postSim = postSim,
		stepped = stepped,
	}
end

function M.deliverWire()
	for i = 1, #wireQueue do
		local pkt = wireQueue[i]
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

function M.compareValues(a: any, b: any): boolean
	if a == b then return true end
	local ta, tb = typeof(a), typeof(b)
	if ta == "vector" and tb == "vector" then
		-- 1-ULP IEEE f16 bound at |x| in [1024, 2048] accommodates truncating writers (Blink/BlinkBlox).
		local dx, dy, dz = math.abs(a.X - b.X), math.abs(a.Y - b.Y), math.abs(a.Z - b.Z)
		return dx <= 1.0 and dy <= 1.0 and dz <= 1.0
	end
	if ta == "table" and tb == "table" then
		local keys = {}
		for k, v in a do
			if b[k] == nil or not M.compareValues(v, b[k]) then return false end
			keys[k] = true
		end
		for k in b do
			if not keys[k] then return false end
		end
		return true
	end
	if ta == "number" and tb == "number" then
		return math.abs(a - b) < 0.5
	end
	return false
end

function M.checksum(bench: string, v: any): number
	if bench == "SingleValue" then return v end
	if bench == "Booleans" then return #v + (if v[1] then 1 else 0) + (if v[#v] then 2 else 0) end
	if bench == "Entities" then return #v + v[1].x + v[#v].animation end
	if bench == "Vectors" then return #v + math.floor(v[1].X + v[#v].Z) end
	if bench == "Strings" then return #v + #v[1] + string.byte(v[#v], -1) end
	if bench == "Mixed" then return v.health + v.animation + #v.name + (if v.isRunning then 1 else 0) end
	return 0
end

return M
"""
    (assembled / "_shim.luau").write_text(shim, encoding="utf-8")
    (assembled / "_env_server.luau").write_text('return require("./_shim").makeEnv(true)\n', encoding="utf-8")
    (assembled / "_env_client.luau").write_text('return require("./_shim").makeEnv(false)\n', encoding="utf-8")

    bdir = assembled / "benches"
    bdir.mkdir(parents=True, exist_ok=True)
    for name in BENCHES:
        txt = (REPO_ROOT / f"benchmarks/src/shared/benches/{name}.luau").read_text(encoding="utf-8")
        if "Vector3" in txt:
            txt = 'local Vector3 = require("../_shim").Vector3\n' + txt
        (bdir / f"{name}.luau").write_text(txt, encoding="utf-8")
    pv = (REPO_ROOT / "benchmarks/src/shared/PayloadVariants.luau").read_text(encoding="utf-8")
    (assembled / "PayloadVariants.luau").write_text('local Vector3 = require("./_shim").Vector3\n' + pv, encoding="utf-8")
    loader = ["local Benches = {}"]
    for name in BENCHES:
        loader.append("math.randomseed(0)")
        loader.append(f'Benches["{name}"] = require("./benches/{name}")')
    loader.append("return Benches")
    (assembled / "_benches_loader.luau").write_text("\n".join(loader) + "\n", encoding="utf-8")


def inject_env(text: str, env_path: str, shim_path: str, extra_repls: dict[str, str] | None = None) -> str:
    hdr, body = split_header_and_body(text)
    if extra_repls:
        for old, new in extra_repls.items():
            body = body.replace(old, new)
    needs_env = any(k in body for k in ["game:GetService", "Instance.new", "task.", "_G", "script:"])
    needs_types = any(re.search(rf"\b{t}\b", body) for t in ["Vector3", "Vector2", "Color3", "CFrame", "Enum"])
    needs_warn = bool(re.search(r"\bwarn\s*\(", body))
    inject = []
    if needs_env:
        inject.append(f'local __env = require("{env_path}")')
        if "game:GetService" in body:
            inject.append("local game = __env.game")
        if "Instance.new" in body:
            inject.append("local Instance = __env.Instance")
        if "task." in body:
            inject.append("local task = __env.task")
        if "_G" in body:
            inject.append("local _G = __env._G")
        if "script:" in body:
            inject.append(f'local script = require("{shim_path}").sharedScript')
    if needs_types:
        inject.append(f'local __sh = require("{shim_path}")')
        for t in ["Vector3", "Vector2", "Color3", "CFrame", "Enum"]:
            if re.search(rf"\b{t}\b", body):
                inject.append(f"local {t} = __sh.{t}")
    if needs_warn:
        inject.append("local warn = print")
    return hdr + ("\n".join(inject) + "\n" if inject else "") + body


def copy_satset_and_ion(assembled: Path):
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

    ion_dst = assembled / "ion"
    ion_dst.mkdir(parents=True, exist_ok=True)
    for p in (MODES_DIR / "ion/lib").glob("*.luau"):
        shutil.copy2(p, ion_dst / p.name)


def copy_generated_rival(assembled: Path, name: str, folder: str, files: list[tuple[str, str]], extra_repls: dict[str, str] | None = None):
    for side in ("server", "client"):
        dst = assembled / f"{name}_{side}"
        dst.mkdir(parents=True, exist_ok=True)
        for src_rel, dst_rel in files:
            p = MODES_DIR / folder / src_rel
            out = dst / dst_rel
            out.parent.mkdir(parents=True, exist_ok=True)
            depth = len(Path(dst_rel).parts) - (1 if Path(dst_rel).name == "init.luau" else 0)
            pref = "../" * depth
            out.write_text(inject_env(p.read_text(encoding="utf-8"), f"{pref}_env_{side}", f"{pref}_shim", extra_repls), encoding="utf-8")


def assemble_all(assembled: Path):
    write_shared_shim(assembled)
    copy_satset_and_ion(assembled)
    copy_generated_rival(assembled, "blink", "blink_gen", [("server.luau", "server.luau"), ("client.luau", "client.luau")])
    copy_generated_rival(assembled, "blinkblox", "blinkblox_gen", [("Server.luau", "Server.luau"), ("Client.luau", "Client.luau"), ("Types.luau", "Types.luau")])
    copy_generated_rival(
        assembled,
        "netray_compile",
        "netray_compile_gen",
        [("Server.luau", "Server.luau"), ("Client.luau", "Client.luau"), ("Types.luau", "Types.luau")],
        {"require(script.Parent.Types)": 'require("./Types")'},
    )
    courier_files = [
        (p.relative_to(MODES_DIR / "courier_gen").as_posix(), p.relative_to(MODES_DIR / "courier_gen").as_posix())
        for p in (MODES_DIR / "courier_gen").rglob("*.luau")
    ]
    copy_generated_rival(assembled, "courier", "courier_gen", courier_files)

    adapters = r"""--!optimize 2
local shim = require("./_shim")
local M = {}

local function makeEntityType()
	return {
		read = function(b, c)
			return { id = buffer.readu8(b, c), x = buffer.readu8(b, c+1), y = buffer.readu8(b, c+2), z = buffer.readu8(b, c+3), orientation = buffer.readu8(b, c+4), animation = buffer.readu8(b, c+5) }
		end,
		write = function(b, c, v)
			buffer.writeu8(b, c, v.id); buffer.writeu8(b, c+1, v.x); buffer.writeu8(b, c+2, v.y); buffer.writeu8(b, c+3, v.z); buffer.writeu8(b, c+4, v.orientation); buffer.writeu8(b, c+5, v.animation)
		end,
		size = 6, getSize = function() return 6 end, isFixed = true,
	}
end

local function makeHandlers(bench, needsWrapper, verifyAll)
	local st = { recv = 0, chk = 0, samples = {}, targets = {}, expected = nil, bad = 0 }
	local function onVal(v)
		local val = if needsWrapper then v.value else v
		st.recv += 1
		st.chk = (st.chk + shim.checksum(bench, val)) % 2147483647
		if verifyAll and st.expected ~= nil then
			local exp = st.expected[st.recv]
			if exp == nil or not shim.compareValues(exp, val) then
				st.bad += 1
			end
		elseif st.targets[st.recv] then
			st.samples[st.recv] = val
		end
	end
	return st, onVal
end

local function finish(st, sendFn, flushFn)
	return {
		send = sendFn,
		flush = function()
			flushFn()
			shim.drainDeferred()
		end,
		deliver = shim.deliverWire,
		setTargets = function(t) st.targets = t end,
		setExpected = function(e) st.expected = e end,
		getBad = function() return st.bad end,
		getSamples = function() return st.samples end,
		getRecv = function() return st.recv end,
		getChk = function() return st.chk end,
	}
end

function M.setup(tool: string, bench: string, verifyAll: boolean?)
	local envS = require("./_env_server")
	local envC = require("./_env_client")

	if tool == "satset" then
		local SS = require("./satset_server")
		local SC = require("./satset_client")
		SS.start({ batching = { reliableThreshold = 0, maxPacketsPerFrame = 0 }, guard = { studioBypass = true } })
		SC.start({ batching = { reliableThreshold = 0, maxPacketsPerFrame = 0 } })
		local function defs(S)
			local T = S.Types
			return {
				Booleans = S.definePacket({ name = "B", schema = { value = T.array(T.bool) }, reliable = true }),
				Entities = S.definePacket({ name = "E", schema = { value = T.array(makeEntityType()) }, reliable = true }),
				Vectors = S.definePacket({ name = "V", schema = { value = T.array(T.Vector3F16) }, reliable = true }),
				Strings = S.definePacket({ name = "S", schema = { value = T.array(T.string8) }, reliable = true }),
				Mixed = S.definePacket({ name = "M", schema = { id = T.u8, health = T.u8, position = T.Vector3F16, velocity = T.Vector3F16, name = T.string8, isRunning = T.bool, animation = T.u8, team = T.u8 }, reliable = true }),
				SingleValue = S.definePacket({ name = "U", schema = { value = T.u8 }, reliable = true }),
			}
		end
		local sp = defs(SS)[bench]
		local cp = defs(SC)[bench]
		local needsWrap = bench ~= "Mixed"
		local st, onVal = makeHandlers(bench, needsWrap, verifyAll)
		sp:listen(function(decoded) onVal(decoded) end)
		local wrap = { value = nil }
		return finish(st, function(v)
			if needsWrap then wrap.value = v; cp:fireServer(wrap) else cp:fireServer(v) end
		end, function() envC.postSim:_fire(1/60) end)

	elseif tool == "ion" then
		local Ion = require("./ion")
		local Entity = Ion.struct({ id = Ion.u8, x = Ion.u8, y = Ion.u8, z = Ion.u8, orientation = Ion.u8, animation = Ion.u8 })
		local schema = {
			Booleans = Ion.toServer(Ion.array(Ion.bool, 1000)),
			Entities = Ion.toServer(Ion.array(Entity, 100)),
			Vectors = Ion.toServer(Ion.array(Ion.vec3f16, 100)),
			Strings = Ion.toServer(Ion.array(Ion.str(255), 100)),
			Mixed = Ion.toServer(Ion.struct({ id = Ion.u8, health = Ion.u8, position = Ion.vec3f16, velocity = Ion.vec3f16, name = Ion.str(255), isRunning = Ion.bool, animation = Ion.u8, team = Ion.u8 })),
			SingleValue = Ion.toServer(Ion.u8),
		}
		local srvRecv, cliFlush
		local function mkTr(isServer)
			return function(_name, _sig, _timeout, recv, onFrame)
				if isServer then srvRecv = recv else cliFlush = onFrame end
				local r = shim.replicatedStorage:FindFirstChild("IonRel")
				if not r then
					r = envS.Instance.new("RemoteEvent")
					r.Name = "IonRel"
					r.Parent = shim.replicatedStorage
				end
				if isServer then
					r.OnServerEvent:Connect(function(p, buf)
						srvRecv(p, buf, false)
					end)
				end
				return {
					server = isServer,
					activePeers = if isServer then { [shim.mockPlayer] = true } else nil,
					players = function() return shim.playersList end,
					isPlayer = function(p) return p == shim.mockPlayer end,
					send = function(_p, data, _lossy)
						if not isServer then r:FireServer(data) end
					end,
					dispatch = shim.task.spawn,
					onLeave = function() end,
					close = function() end,
				}
			end
		end
		local sNet = Ion.net("BenchIon", schema, nil, mkTr(true))
		local cNet = Ion.net("BenchIon", schema, nil, mkTr(false))
		local st, onVal = makeHandlers(bench, false, verifyAll)
		sNet[bench].on(function(_p, v) onVal(v) end)
		return finish(st, cNet[bench].send, function() if cliFlush then cliFlush() else cNet.flush() end end)

	elseif tool == "blink" then
		local srv = require("./blink_server/server")
		local cli = require("./blink_client/client")
		local st, onVal = makeHandlers(bench, false, verifyAll)
		srv[bench].On(function(_p, v) onVal(v) end)
		return finish(st, cli[bench].Fire, function()
			envC.heartbeat:_fire(1/60)
			if cli.StepReplication then cli.StepReplication() end
		end)

	elseif tool == "blinkblox" then
		local srv = require("./blinkblox_server/Server")
		local cli = require("./blinkblox_client/Client")
		local st, onVal = makeHandlers(bench, false, verifyAll)
		srv[bench].On(function(_p, v) onVal(v) end)
		return finish(st, cli[bench].Fire, function()
			envC.heartbeat:_fire(1/60)
		end)

	elseif tool == "netray_compile" then
		local srv = require("./netray_compile_server/Server")
		local cli = require("./netray_compile_client/Client")
		local st, onVal = makeHandlers(bench, false, verifyAll)
		srv[bench].On(function(_p, v) onVal(v) end)
		return finish(st, cli[bench].Fire, function()
			envC.heartbeat:_fire(1/60)
		end)

	elseif tool == "courier" then
		local SC = require("./courier_server/Courier")
		SC.Config.MaxFrameBytes = 1048576
		local SImpl = require("./courier_server/Server")
		local CC = require("./courier_client/Courier")
		CC.Config.MaxFrameBytes = 1048576
		local CImpl = require("./courier_client/Client")
		local st, onVal = makeHandlers(bench, false, verifyAll)
		SImpl[bench].On(function(_p, v) onVal(v) end)
		return finish(st, CImpl[bench].Fire, function()
			envC.heartbeat:_fire(1/60)
			envC.postSim:_fire(1/60)
		end)
	else
		error("Unsupported headless adapter: " .. tool, 2)
	end
end

return M
"""
    (assembled / "_adapters.luau").write_text(adapters, encoding="utf-8")


def write_runner(assembled: Path, tool: str, bench: str, warmup: int, frames: int, events: int, capture: bool, variant: str = "moving", verify_all: bool = False) -> Path:
    sp = assembled / "_run_rival.luau"
    cap = "true" if capture else "false"
    vall = "true" if verify_all else "false"
    sp.write_text(f"""--!optimize 2
local shim = require("./_shim")
local Benches = require("./_benches_loader")
local PV = require("./PayloadVariants")
local adapters = require("./_adapters")

local BENCH, WARMUP, FRAMES, EVENTS, VARIANT = "{bench}", {warmup}, {frames}, {events}, "{variant}"
local VERIFY_ALL = {vall}
local TOTAL = WARMUP + FRAMES
local base = Benches[BENCH]
local payloads = table.create(TOTAL)
local expected = if VERIFY_ALL then table.create(TOTAL * EVENTS) else nil
for f = 1, TOTAL do
	local row = table.create(EVENTS)
	for s = 1, EVENTS do
		local p = PV.make(BENCH, base, f, VARIANT, s)
		row[s] = p
		if expected then expected[(f - 1) * EVENTS + s] = p end
	end
	payloads[f] = row
end

local capList = if {cap} then {{}} else nil
shim.setCapture(capList)
local a = adapters.setup("{tool}", BENCH, VERIFY_ALL)
if VERIFY_ALL then
	a.setExpected(expected)
else
	a.setTargets({{ [1] = true, [TOTAL * EVENTS] = true }})
end
collectgarbage("collect")

local fireMs = table.create(FRAMES)
local flushMs = table.create(FRAMES)
local decodeMs = table.create(FRAMES)
local frameMs = table.create(FRAMES)
local totalStart = 0
for f = 1, TOTAL do
	if f == WARMUP + 1 then
		shim.resetWire()
		totalStart = os.clock()
	end
	local row = payloads[f]
	local t0 = os.clock()
	for s = 1, EVENTS do a.send(row[s]) end
	local t1 = os.clock()
	a.flush()
	local t2 = os.clock()
	shim.deliverWire()
	local t3 = os.clock()
	if f > WARMUP then
		local idx = f - WARMUP
		fireMs[idx] = (t1 - t0) * 1000
		flushMs[idx] = (t2 - t1) * 1000
		decodeMs[idx] = (t3 - t2) * 1000
		frameMs[idx] = (t3 - t0) * 1000
	end
end
local totalMs = (os.clock() - totalStart) * 1000
local recv = a.getRecv()
local exp = TOTAL * EVENTS
local bad = a.getBad()
local eq = false
if recv == exp then
	if VERIFY_ALL then
		eq = (bad == 0)
	else
		local smp = a.getSamples()
		eq = shim.compareValues(payloads[1][1], smp[1]) and shim.compareValues(payloads[TOTAL][EVENTS], smp[exp])
	end
end
local rawBytes, commits = shim.getWireStats()
print(string.format("RES|{tool}|{bench}|recv=%d|exp=%d|bad=%d|eq=%s|chk=%d|totalMs=%.3f|rawBytes=%d|commits=%d",
	recv, exp, bad, tostring(eq), a.getChk(), totalMs, rawBytes, commits))
if not {cap} then
	print("FIRE|" .. table.concat(fireMs, ","))
	print("FLUSH|" .. table.concat(flushMs, ","))
	print("DEC|" .. table.concat(decodeMs, ","))
	print("MS|" .. table.concat(frameMs, ","))
else
	for i = 1, #capList do
		print("PKT|" .. shim.toBase64(capList[i]))
	end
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


def run_verify(assembled: Path, luau_bin: str, luau_flags: list[str], variant: str = "moving") -> None:
    print(f"=== VERIFY HEADLESS ROUND-TRIP ALL PAYLOADS (variant={variant}, flags: {' '.join(luau_flags)}) ===")
    failures = 0
    for bench in BENCHES:
        for tool in HEADLESS_TOOLS:
            sp = write_runner(assembled, tool, bench, 1, 2, 10, False, variant=variant, verify_all=True)
            proc = subprocess.run([luau_bin, *luau_flags, str(sp)], capture_output=True, text=True, cwd=str(assembled), timeout=30)
            if proc.returncode != 0:
                err = (proc.stderr.strip().splitlines() or ["unknown error"])[0]
                print(f"  FAIL {bench:11s} {tool:15s} exit={proc.returncode} err={err}")
                failures += 1
                continue
            res_line = next((ln for ln in proc.stdout.splitlines() if ln.startswith("RES|")), "")
            if not res_line:
                print(f"  FAIL {bench:11s} {tool:15s} missing RES line")
                failures += 1
                continue
            parts = dict(kv.split("=", 1) for kv in res_line.split("|")[3:])
            ok = (
                int(parts["recv"]) == int(parts["exp"])
                and int(parts["bad"]) == 0
                and parts["eq"] == "true"
                and int(parts["rawBytes"]) > 0
            )
            if ok:
                print(f"  PASS {bench:11s} {tool:15s} recv={parts['recv']}/{parts['exp']} bad=0 rawBytes={parts['rawBytes']} commits={parts['commits']}")
            else:
                print(f"  FAIL {bench:11s} {tool:15s} {res_line}")
                failures += 1
    if failures:
        sys.exit(f"Round-trip verify failed ({failures} checks).")
    print(f"VERIFY OK: {len(BENCHES) * len(HEADLESS_TOOLS)}/{len(BENCHES) * len(HEADLESS_TOOLS)} checks passed.")


def run_benchmarks(assembled: Path, luau_bin: str, luau_flags: list[str], passes: int, frames: int, events: int, out_dir: Path, no_render: bool, variant: str = "moving") -> None:
    zstd1_len = make_zstd_compressor(1)
    zstd3_len = make_zstd_compressor(3)
    results = {}
    print(f"=== HEADLESS CPU BENCHMARK (variant={variant}, {' '.join(luau_flags)}, {passes} passes x {frames} frames x {events} events) ===")
    for bench in BENCHES:
        data = {t: {"ms": [], "fire": [], "flush": [], "dec": [], "eq": True, "ok": True} for t in HEADLESS_TOOLS}
        for p in range(passes):
            order = HEADLESS_TOOLS if p % 2 == 0 else list(reversed(HEADLESS_TOOLS))
            for t in order:
                sp = write_runner(assembled, t, bench, 5, frames, events, False, variant=variant)
                proc = subprocess.run([luau_bin, *luau_flags, str(sp)], capture_output=True, text=True, cwd=str(assembled), timeout=90)
                if proc.returncode != 0:
                    raise RuntimeError(f"{bench}/{t} failed: {proc.stderr.strip()}")
                for ln in proc.stdout.splitlines():
                    if ln.startswith("RES|"):
                        parts = dict(kv.split("=", 1) for kv in ln.split("|")[3:])
                        if int(parts["recv"]) != int(parts["exp"]) or parts["eq"] != "true":
                            raise RuntimeError(f"{bench}/{t} integrity failed: {ln}")
                    elif ln.startswith("FIRE|"):
                        data[t]["fire"].extend(float(x) for x in ln[5:].split(","))
                    elif ln.startswith("FLUSH|"):
                        data[t]["flush"].extend(float(x) for x in ln[6:].split(","))
                    elif ln.startswith("DEC|"):
                        data[t]["dec"].extend(float(x) for x in ln[4:].split(","))
                    elif ln.startswith("MS|"):
                        data[t]["ms"].extend(float(x) for x in ln[3:].split(","))

        zstd_info = {}
        for t in HEADLESS_TOOLS:
            sp = write_runner(assembled, t, bench, 10, frames, events, True, variant=variant)
            proc = subprocess.run([luau_bin, *luau_flags, str(sp)], capture_output=True, text=True, cwd=str(assembled), timeout=90)
            if proc.returncode != 0:
                raise RuntimeError(f"{bench}/{t} wire capture failed: {proc.stderr.strip()}")
            pkts = [base64.b64decode(ln[4:]) for ln in proc.stdout.splitlines() if ln.startswith("PKT|")]
            raw_tot = sum(len(pkt) for pkt in pkts)
            z1_tot = sum(zstd1_len(pkt) for pkt in pkts)
            z3_tot = sum(zstd3_len(pkt) for pkt in pkts)
            commits = len(pkts)
            zstd_info[t] = {
                "commits": commits,
                "calls_per_frame": round(commits / frames, 3),
                "bytes_per_call": round(raw_tot / commits, 1) if commits else 0.0,
                "raw_b_pkt": round(raw_tot / (frames * events), 3),
                "zstd_b_pkt": round(z1_tot / (frames * events), 3),
                "zstd3_b_pkt": round(z3_tot / (frames * events), 3),
                "est_kbps": round((z1_tot / frames) * 60 / 1024, 2),
                "est_kbs_zstd3": round((z3_tot / frames) * 60 / 1024, 2),
            }

        results[bench] = {}
        print(f"\n  [{bench}]")
        for t in HEADLESS_TOOLS:
            ms = data[t]["ms"]
            zi = zstd_info[t]
            row = {
                "p50_ms": round(pct(ms, 50), 3),
                "p95_ms": round(pct(ms, 95), 3),
                "iqr_ms": round(pct(ms, 75) - pct(ms, 25), 3),
                "fire_ms_p50": round(pct(data[t]["fire"], 50), 3),
                "flush_ms_p50": round(pct(data[t]["flush"], 50), 3),
                "decode_ms_p50": round(pct(data[t]["dec"], 50), 3),
                "raw_b_pkt": zi["raw_b_pkt"],
                "zstd_b_pkt": zi["zstd_b_pkt"],
                "zstd3_b_pkt": zi["zstd3_b_pkt"],
                "est_kbps": zi["est_kbps"],
                "est_kbs_zstd3": zi["est_kbs_zstd3"],
                "commits": zi["commits"],
                "calls_per_frame": zi["calls_per_frame"],
                "bytes_per_call": zi["bytes_per_call"],
            }
            results[bench][t] = row
            print(
                f"    {t:15s} tot={row['p50_ms']:6.3f}ms (fire={row['fire_ms_p50']:.3f} flush={row['flush_ms_p50']:.3f} dec={row['decode_ms_p50']:.3f}) "
                f"raw={row['raw_b_pkt']:6.2f} z1={row['zstd_b_pkt']:6.2f} z3={row['zstd3_b_pkt']:6.2f}B/ev kbs3={row['est_kbs_zstd3']:7.2f}"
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
            "events_per_frame": events,
            "payload_variant": variant,
            "satset_version": detect_satset_version(),
            "git_sha": detect_git_sha(),
            "ion_rev": "b4c7cbd",
            "pins": {
                "satset": detect_satset_version(),
                "blinkblox": "v1.11.0 2d6e77e",
                "netray_compile": "v0.2.1 667f068",
                "ion": "v0.2 b4c7cbd",
                "blink": "v0.18.9 86b04ef",
                "courier": "v0.3.2 9d266f0",
            },
            "schema_mode": {
                "satset": "runtime",
                "blinkblox": "aot-compiled (ReliableDelta=Auto)",
                "netray_compile": "aot-compiled (Compression=Repeat)",
                "ion": "runtime",
                "blink": "aot-compiled",
                "courier": "aot-compiled (quantized vec3 0.25)",
            },
            "note": "6 of 14 Studio libraries run in headless Luau without Roblox runtime APIs. Timings split fire, flush, and decode with zstd -1 and zstd -3 wire sizes (est_kbps and est_kbs_zstd3 use compressed bytes/frame * 60 / 1024 to match Roblox Stats.DataSendKbps KB/s).",
        },
        "results": results,
    }
    json_path = out_dir / "cpu-benchmark.json"
    json_path.write_text(json.dumps(payload, indent=4) + "\n", encoding="utf-8")
    print(f"\nSAVED JSON: {json_path} ({json_path.stat().st_size:,} bytes)")

    if not no_render:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import render as cpu_render

        cpu_render.render_cpu_chart(json_path, out_dir / "cpu-benchmarks.png")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--verify", action="store_true", help="Verify decode round-trip across all payloads for all headless libraries and workloads")
    ap.add_argument("--variant", choices=["moving", "static"], default="moving")
    ap.add_argument("--passes", type=int, default=3)
    ap.add_argument("--frames", type=int, default=30)
    ap.add_argument("--events", type=int, default=200)
    ap.add_argument("--flag", type=str, default="--codegen -O2")
    ap.add_argument("--luau", type=str, default=None)
    ap.add_argument("--out-dir", type=Path, default=Path("/tmp/satset-cpu-bench"))
    ap.add_argument("--no-render", action="store_true")
    args = ap.parse_args()

    luau_bin = resolve_luau(args.luau)
    luau_flags = shlex.split(args.flag)
    with tempfile.TemporaryDirectory(prefix="satset-cpu-") as tmp:
        assembled = Path(tmp)
        assemble_all(assembled)
        if args.verify:
            run_verify(assembled, luau_bin, luau_flags, args.variant)
            return
        run_benchmarks(assembled, luau_bin, luau_flags, args.passes, args.frames, args.events, args.out_dir, args.no_render, args.variant)


if __name__ == "__main__":
    main()
