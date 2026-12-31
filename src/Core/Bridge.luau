-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- Bridge owns Satset's RemoteEvent pair.
-- The dedicated channel remotes live here too; Channel.mount() consumes the
-- adapter returned by Bridge.channelTransport().

local Transport = require(script.Parent.Transport)

-- re-export Transport.ChannelTransport so Bridge callers need one import
export type ChannelTransport = Transport.ChannelTransport

local RunService = game:GetService("RunService")

local IS_SERVER = RunService:IsServer()

local FOLDER_NAME = "__SatsetBridge"
local RELIABLE_NAME = "__SatsetReliable"
local UNRELIABLE_NAME = "__SatsetUnreliable"
local CHANNEL_RELIABLE_NAME = "__SatsetChannelReliable"
local CHANNEL_UNRELIABLE_NAME = "__SatsetChannelUnreliable"
local REMOTE_WAIT_TIMEOUT = 10

local bridgeFolder: Folder? = nil
local reliableRemote: RemoteEvent? = nil
local unreliableRemote: UnreliableRemoteEvent? = nil
local channelReliableRemote: RemoteEvent? = nil
local channelUnreliableRemote: UnreliableRemoteEvent? = nil
local activeTransport: Transport.Transport? = nil
local initialized = false

local Bridge = {}

local function getReplicatedStorage(): ReplicatedStorage
	return game:GetService("ReplicatedStorage")
end

local function checkClass(child: Instance, name: string, className: string)
	if not child:IsA(className) then
		error(`[Satset] {name} exists but is not a {className}`, 3)
	end
end

local function getServerFolder(): Folder
	if bridgeFolder then
		return bridgeFolder
	end

	local replicatedStorage = getReplicatedStorage()
	local existing = replicatedStorage:FindFirstChild(FOLDER_NAME)
	if existing then
		checkClass(existing, FOLDER_NAME, "Folder")
		bridgeFolder = existing :: Folder
		return bridgeFolder :: Folder
	end

	local folder = Instance.new("Folder")
	folder.Name = FOLDER_NAME
	folder.Parent = replicatedStorage
	bridgeFolder = folder
	return folder
end

local function getServerRemote(parent: Folder, name: string, className: string): Instance
	local existing = parent:FindFirstChild(name)
	if existing then
		checkClass(existing, name, className)
		return existing
	end

	local remote = Instance.new(className)
	remote.Name = name
	remote.Parent = parent
	return remote
end

local function waitForBridgeChild(parent: Instance, name: string, className: string): Instance
	local child = parent:WaitForChild(name, REMOTE_WAIT_TIMEOUT)
	if not child then
		error(`[Satset] Timed out waiting for {name}`, 3)
	end

	checkClass(child, name, className)
	return child
end

local function getClientFolder(): Folder
	if bridgeFolder then
		return bridgeFolder
	end

	local folder = waitForBridgeChild(getReplicatedStorage(), FOLDER_NAME, "Folder") :: Folder
	bridgeFolder = folder
	return folder
end

local function ensurePacketRemotes()
	if reliableRemote and unreliableRemote then
		return
	end

	if IS_SERVER then
		local folder = getServerFolder()
		reliableRemote = getServerRemote(folder, RELIABLE_NAME, "RemoteEvent") :: RemoteEvent
		unreliableRemote = getServerRemote(folder, UNRELIABLE_NAME, "UnreliableRemoteEvent") :: UnreliableRemoteEvent
	else
		local folder = getClientFolder()
		reliableRemote = waitForBridgeChild(folder, RELIABLE_NAME, "RemoteEvent") :: RemoteEvent
		unreliableRemote = waitForBridgeChild(folder, UNRELIABLE_NAME, "UnreliableRemoteEvent") :: UnreliableRemoteEvent
	end
end

local function ensureChannelRemotes()
	if channelReliableRemote and channelUnreliableRemote then
		return
	end

	if IS_SERVER then
		local folder = getServerFolder()
		channelReliableRemote = getServerRemote(folder, CHANNEL_RELIABLE_NAME, "RemoteEvent") :: RemoteEvent
		channelUnreliableRemote =
			getServerRemote(folder, CHANNEL_UNRELIABLE_NAME, "UnreliableRemoteEvent") :: UnreliableRemoteEvent
	else
		local folder = getClientFolder()
		channelReliableRemote = waitForBridgeChild(folder, CHANNEL_RELIABLE_NAME, "RemoteEvent") :: RemoteEvent
		channelUnreliableRemote =
			waitForBridgeChild(folder, CHANNEL_UNRELIABLE_NAME, "UnreliableRemoteEvent") :: UnreliableRemoteEvent
	end
end

local function getRemote(reliable: boolean): RemoteEvent | UnreliableRemoteEvent
	if reliable then
		return reliableRemote :: RemoteEvent
	end

	return unreliableRemote :: UnreliableRemoteEvent
end

local function createRobloxTransport(): Transport.Transport
	return {
		sendToServer = function(_, reliable, payload)
			getRemote(reliable):FireServer(payload)
		end,
		sendToClient = function(_, reliable, player, payload)
			getRemote(reliable):FireClient(player, payload)
		end,
		sendToAllClients = function(_, reliable, payload)
			getRemote(reliable):FireAllClients(payload)
		end,
		onServer = function(_, reliable, callback)
			return getRemote(reliable).OnServerEvent:Connect(callback)
		end,
		onClient = function(_, reliable, callback)
			return getRemote(reliable).OnClientEvent:Connect(callback)
		end,
	}
end

function Bridge.init(injectedTransport: Transport.Transport?)
	if initialized then
		return
	end

	-- validate injected transport before flipping initialized and skip ReplicatedStorage entirely
	if injectedTransport ~= nil then
		activeTransport = Transport.assertValid(injectedTransport)
		initialized = true
		return
	end

	ensurePacketRemotes()
	ensureChannelRemotes()
	activeTransport = createRobloxTransport()
	initialized = true
end

local function getTransport(): Transport.Transport
	local transport = activeTransport
	if not transport then
		error("[Satset] Bridge.init() must run before using the transport", 3)
	end

	return transport
end

function Bridge.sendToServer(reliable: boolean, payload: buffer)
	getTransport():sendToServer(reliable, payload)
end

function Bridge.sendToClient(reliable: boolean, player: Player, payload: buffer)
	getTransport():sendToClient(reliable, player, payload)
end

function Bridge.sendToAllClients(reliable: boolean, payload: buffer)
	getTransport():sendToAllClients(reliable, payload)
end

function Bridge.onServer(reliable: boolean, callback: (player: Player, payload: any) -> ()): Transport.Connection
	return getTransport():onServer(reliable, callback)
end

function Bridge.onClient(reliable: boolean, callback: (payload: any) -> ()): Transport.Connection
	return getTransport():onClient(reliable, callback)
end

-- [ Dedicated channel remotes ]

local function getChannelRemote(reliable: boolean): RemoteEvent | UnreliableRemoteEvent
	if not initialized then
		error("[Satset] Bridge.init() must run before using the transport", 3)
	end

	ensureChannelRemotes()

	if reliable then
		return channelReliableRemote :: RemoteEvent
	end

	return channelUnreliableRemote :: UnreliableRemoteEvent
end

--[[
	Sends one channel payload to every connected client. Server only; the
	adapter in Channel.mount decides when this runs.
]]
function Bridge.sendChannel(reliable: boolean, payload: buffer)
	local remote = getChannelRemote(reliable) :: RemoteEvent
	remote:FireAllClients(payload)
end

--[[
	Sends one channel payload to a single client. Used for late-join snapshots.
]]
function Bridge.sendChannelToClient(reliable: boolean, player: Player, payload: buffer)
	local remote = getChannelRemote(reliable) :: RemoteEvent
	remote:FireClient(player, payload)
end

--[[
	Tells the server this client mounted its channel listeners and defined its
	startup channels, reusing __SatsetChannelReliable so no extra remote is needed.
]]
function Bridge.sendChannelReady()
	local remote = getChannelRemote(true) :: RemoteEvent
	remote:FireServer()
end

--[[
	Listens for client-ready signals on __SatsetChannelReliable and ignores any
	extra arguments a client sends.
]]
function Bridge.onChannelReady(callback: (player: Player) -> ()): Transport.Connection
	local remote = getChannelRemote(true) :: RemoteEvent
	return remote.OnServerEvent:Connect(function(player)
		callback(player)
	end)
end

--[[
	Connects one of the dedicated channel remotes on the client and delivers
	buffers only, which keeps the decoder away from malformed payloads.
]]
function Bridge.onChannel(reliable: boolean, callback: (payload: buffer) -> ()): Transport.Connection
	local remote = getChannelRemote(reliable)
	return remote.OnClientEvent:Connect(function(payload)
		if typeof(payload) == "buffer" then
			callback(payload)
		end
	end)
end

--[[
	Channel adapter over the dedicated channel remotes; Channel.mount
	consumes this record.
]]
function Bridge.channelTransport(): ChannelTransport
	-- create or await channel remotes up front in hybrid mode so clients never time out
	if initialized then
		ensureChannelRemotes()
	end
	return {
		sendChannel = Bridge.sendChannel,
		onChannel = Bridge.onChannel,
		sendChannelToClient = Bridge.sendChannelToClient,
		sendChannelReady = Bridge.sendChannelReady,
		onChannelReady = Bridge.onChannelReady,
	}
end

return Bridge
