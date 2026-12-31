-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details

local RunService = game:GetService("RunService")

local IS_SERVER = RunService:IsServer()
local playersService: Players? = nil

export type Group = {
	add: (self: Group, player: Player) -> (),
	remove: (self: Group, player: Player) -> (),
	has: (self: Group, player: Player) -> boolean,
	destroy: (self: Group) -> (),
}

type GroupState = {
	name: string,
	members: { [Player]: boolean },
	version: number,
}

local groupStates: { [Group]: GroupState } = {}
local groupsByName: { [string]: Group } = {}
-- keep destroyed groups identifiable so Channel rejects them instead of treating them as mock players
local knownGroups: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any

local Group = {}

local function getPlayers(): Players?
	if playersService ~= nil then
		return playersService
	end
	local ok, service = pcall(function()
		return game:GetService("Players")
	end)
	if ok and service ~= nil then
		playersService = service
		return service
	end
	return nil
end

local function getLiveState(group: Group): GroupState
	local state = groupStates[group]
	assert(state ~= nil, "[Satset] Group is destroyed or does not belong to Satset")
	return state
end

local function checkPlayer(player: Player)
	assert(typeof(player) == "Instance" and player:IsA("Player"), "[Satset] Group expected a Player")
	local players = getPlayers()
	assert(players ~= nil and player.Parent == players, "[Satset] Group members must be connected players")
end

function Group.defineGroup(name: string): Group
	assert(IS_SERVER, "[Satset] defineGroup can only be called from the server")
	assert(type(name) == "string" and string.find(name, "%S") ~= nil, "[Satset] Group name cannot be empty")
	assert(groupsByName[name] == nil, `[Satset] Group '{name}' already exists`)

	local self = {} :: Group
	local state: GroupState = {
		name = name,
		members = {},
		version = 1,
	}

	groupStates[self] = state
	groupsByName[name] = self
	knownGroups[self] = true

	function self:add(player: Player)
		checkPlayer(player)
		local live = getLiveState(self)
		if live.members[player] == nil then
			live.members[player] = true
			live.version += 1
		end
	end

	function self:remove(player: Player)
		local live = getLiveState(self)
		if live.members[player] ~= nil then
			live.members[player] = nil
			live.version += 1
		end
	end

	function self:has(player: Player): boolean
		return getLiveState(self).members[player] == true
	end

	function self:destroy()
		local current = groupStates[self]
		if not current then
			return
		end

		table.clear(current.members)
		groupsByName[current.name] = nil
		groupStates[self] = nil
	end

	return self
end

function Group._isGroup(candidate: any): boolean
	return candidate ~= nil and knownGroups[candidate] == true
end

function Group._getMembers(group: Group): { [Player]: boolean }
	return getLiveState(group).members
end

function Group._getVersion(group: Group): number?
	local state = groupStates[group]
	return if state then state.version else nil
end

function Group._removePlayer(player: Player)
	for _, group in groupsByName do
		local live = getLiveState(group)
		if live.members[player] ~= nil then
			live.members[player] = nil
			live.version += 1
		end
	end
end

return Group
