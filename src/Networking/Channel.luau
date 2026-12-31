--!native
--!optimize 2
-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- Channel state sync with dirty bitmask tracking.

local RunService = game:GetService("RunService")

local CoreConnection = require(script.Parent.Parent.Core.Connection)
local Group = require(script.Parent.Group)
local SchemaCompiler = require(script.Parent.Parent.Serialization.SchemaCompiler)
local Types = require(script.Parent.Parent.Types)

local IS_SERVER = RunService:IsServer()
local playersService: Players? = nil
local FULL_MASK: number = 0xFFFFFFFF
local DESTROY_MASK: number = 0
local HEADER_SIZE = 11 -- channelId u8, entityId u32, seq u16, mask u32
local UNRELIABLE_MTU = 900
local INITIAL_STAGING_SIZE = 1024
local MAX_SERVER_TOMBSTONE_SEQ = 1024
local MAX_CLIENT_TOMBSTONE_SEQ = 512
local MISSING_TARGETED_WARN = "[Satset] Channel visibility scoping requires channelTransport.sendChannelToClient()"

export type AudienceTarget = Group.Group | Player
type AudienceKind = "global" | "group" | "player" | "none"

export type ChannelConfig = {
	name: string,
	schema: { [string]: Types.Type<any> },
	unreliable: boolean?, -- default true
	resyncInterval: number?, -- keyframe cadence, seconds
	group: Group.Group?,
}

export type Entity = {
	set: (self: Entity, fieldName: string, value: any) -> (),
	get: (self: Entity, fieldName: string) -> any,
	getAll: (self: Entity) -> { [string]: any },
	setAudience: (self: Entity, target: AudienceTarget?) -> (),
	destroy: (self: Entity) -> (),
}

export type Connection = CoreConnection.Connection

type TransportConnection = {
	Disconnect: (self: TransportConnection) -> (),
}

-- Channel consumes a small adapter instead of the full transport surface, so
-- a host or a test can mount it over any send/receive pair.
export type ChannelTransport = {
	sendChannel: (reliable: boolean, payload: buffer) -> (),
	onChannel: (reliable: boolean, callback: (payload: buffer) -> ()) -> TransportConnection,
	sendChannelToClient: ((reliable: boolean, player: Player, payload: buffer) -> ())?,
	sendChannelReady: (() -> ())?,
	onChannelReady: ((callback: (player: Player) -> ()) -> TransportConnection)?,
}

type ChannelSubscriber = (entityId: number, state: { [string]: any }) -> ()
type ChannelRemovalSubscriber = (entityId: number) -> ()

export type Channel = {
	-- create only lives on server; subscribe and onRemoved only live on client
	create: ((
		self: Channel,
		entityId: number,
		initialData: { [string]: any }?,
		target: AudienceTarget?
	) -> Entity)?,
	subscribe: ((self: Channel, callback: ChannelSubscriber) -> Connection)?,
	onRemoved: ((self: Channel, callback: ChannelRemovalSubscriber) -> Connection)?,
}

type EntityData = {
	id: number,
	stateBuffer: buffer,
	dirtyMask: number,
	alive: boolean,
	synced: boolean,
	globalSynced: boolean,
	forceReliableKeyframe: boolean,
	viewers: { [any]: boolean }?,
	audienceKind: AudienceKind,
	audienceGroup: Group.Group?,
	audiencePlayer: any?,
	lastGroupVersion: number,
	needsReconcile: boolean,
}

type ChannelDef = {
	id: number,
	name: string,
	compiled: SchemaCompiler.CompiledSchema,
	validFieldMask: number,
	fieldBits: { number },
	unreliable: boolean,
	resyncInterval: number,
	defaultGroup: Group.Group?,
	entities: { [number]: EntityData },
	pendingDestroys: { [number]: boolean },
	pendingDestroyCount: number,
	pendingScopedDestroys: { [number]: { [any]: boolean } },
	pendingScopedDestroyCount: number,
	scopedCount: number,
	entitySeq: { [number]: number },
	serverTombRing: { number },
	serverTombSlot: { [number]: number },
	serverTombHead: number,
	lastResync: number,
	subscribers: { ChannelSubscriber },
	dispatchDepth: number?,
	pendingCleanup: boolean?,
	removalSubscribers: { ChannelRemovalSubscriber },
	removalDispatchState: CoreConnection.DispatchState,
	clientState: { [number]: buffer },
	clientSeq: { [number]: number },
	clientTombRing: { number },
	clientTombSlot: { [number]: number },
	clientTombHead: number,
	errorPrefix: string,
	removalErrorPrefix: string,
}

type Staging = {
	buf: buffer,
	cursor: number,
	cap: number,
}

-- hold connection handles for the library's lifetime so they cannot be GC'd while mounted
type MountedState = {
	send: ((reliable: boolean, payload: buffer) -> ())?,
	sendToClient: ((reliable: boolean, player: Player, payload: buffer) -> ())?,
	sendReady: (() -> ())?,
	flush: any?,
	reliableReceive: any?,
	unreliableReceive: any?,
	readyReceive: any?,
	readySent: boolean?,
	readyScheduled: boolean?,
	warnedMissingTargeted: boolean?,
}

local channelRegistry: { [number]: ChannelDef } = {}
local channelsByName: { [string]: ChannelDef } = {}
local nextChannelId = 1
local channelCount = 0
local fieldScratchCap = 64
local fieldScratch = buffer.create(fieldScratchCap)
local reliableStaging: Staging = { buf = buffer.create(INITIAL_STAGING_SIZE), cursor = 0, cap = INITIAL_STAGING_SIZE }
local unreliableStaging: Staging = { buf = buffer.create(INITIAL_STAGING_SIZE), cursor = 0, cap = INITIAL_STAGING_SIZE }
local snapshotStaging: Staging = { buf = buffer.create(INITIAL_STAGING_SIZE), cursor = 0, cap = INITIAL_STAGING_SIZE }
local scopedDeltaScratch: Staging =
	{ buf = buffer.create(INITIAL_STAGING_SIZE), cursor = 0, cap = INITIAL_STAGING_SIZE }
local playerReliableStaging: { [any]: Staging } = {}
local playerUnreliableStaging: { [any]: Staging } = {}
local dirtyReliablePlayers: { any } = {}
local dirtyReliableSet: { [any]: boolean } = {}
local dirtyUnreliablePlayers: { any } = {}
local dirtyUnreliableSet: { [any]: boolean } = {}
local hydratedPlayers: { [any]: boolean } = {}
local knownPlayers: { [any]: boolean } = {}
local leavingScratch: { any } = {}
local enteringScratch: { any } = {}
local stayingScratch: { any } = {}
local dirtyPlayersScratch: { any } = {}
local flushing = false
local activeHasTargetedSend = false
local activeEmitReliableToClient: ((player: any, payload: buffer) -> ())? = nil
local activeEmitUnreliableToClient: ((player: any, payload: buffer) -> ())? = nil
local mountedState: MountedState = {}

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

local function isConnectedPlayer(player: any): boolean
	local t = typeof(player)
	if t == "Instance" then
		if not player:IsA("Player") then
			return false
		end
		local players = getPlayers()
		return players ~= nil and player.Parent == players
	end
	if t == "table" then
		return typeof(game) ~= "Instance"
	end
	return false
end

local function resolveTarget(def: ChannelDef, target: any): (AudienceKind, Group.Group?, any)
	if target == nil then
		if def.defaultGroup ~= nil then
			Group._getMembers(def.defaultGroup)
			return "group", def.defaultGroup, nil
		end
		return "global", nil, nil
	end
	if Group._isGroup(target) then
		Group._getMembers(target)
		return "group", target :: Group.Group, nil
	end
	if typeof(target) == "Instance" then
		if not target:IsA("Player") then
			error("[Satset] Channel audience expected a Group or Player", 3)
		end
		if isConnectedPlayer(target) then
			return "player", nil, target
		end
		-- silent empty scope on mid-frame player leave race, matching Packet:fireClient
		return "none", nil, nil
	end
	if typeof(target) == "table" and typeof(game) ~= "Instance" and (target :: any)[1] == nil then
		return "player", nil, target
	end
	error("[Satset] Channel audience expected a Group or Player", 3)
end

local function nextSeq(def: ChannelDef, entityId: number): number
	local seq = bit32.band((def.entitySeq[entityId] or 0) + 1, 0xFFFF)
	def.entitySeq[entityId] = seq
	return seq
end

local function isNewerSeq(seq: number, lastSeq: number): boolean
	local diff = bit32.band(seq - lastSeq, 0xFFFF)
	return diff > 0 and diff < 0x8000
end

local function recordServerTombstoneSeq(def: ChannelDef, entityId: number)
	local head = (def.serverTombHead % MAX_SERVER_TOMBSTONE_SEQ) + 1
	def.serverTombHead = head
	local evictId = def.serverTombRing[head]
	if
		evictId ~= nil
		and evictId ~= entityId
		and def.serverTombSlot[evictId] == head
		and def.entities[evictId] == nil
		and not def.pendingDestroys[evictId]
		and def.pendingScopedDestroys[evictId] == nil
	then
		def.entitySeq[evictId] = nil
		def.serverTombSlot[evictId] = nil
	end
	def.serverTombRing[head] = entityId
	def.serverTombSlot[entityId] = head
end

local function recordClientTombstoneSeq(def: ChannelDef, entityId: number)
	local head = (def.clientTombHead % MAX_CLIENT_TOMBSTONE_SEQ) + 1
	def.clientTombHead = head
	local evictId = def.clientTombRing[head]
	if
		evictId ~= nil
		and evictId ~= entityId
		and def.clientTombSlot[evictId] == head
		and def.clientState[evictId] == nil
	then
		def.clientSeq[evictId] = nil
		def.clientTombSlot[evictId] = nil
	end
	def.clientTombRing[head] = entityId
	def.clientTombSlot[entityId] = head
end

local function ensureScratch(size: number)
	if size <= fieldScratchCap then
		return
	end
	local cap = fieldScratchCap
	while cap < size do
		cap *= 2
	end
	fieldScratchCap = cap
	fieldScratch = buffer.create(cap)
end

-- compare encoded bytes for larger custom fields so f16/NaN bit patterns stay exact
local function bytesEqual(a: buffer, aOffset: number, b: buffer, bOffset: number, size: number): boolean
	local i = 0
	while i + 4 <= size do
		if buffer.readu32(a, aOffset + i) ~= buffer.readu32(b, bOffset + i) then
			return false
		end
		i += 4
	end
	while i < size do
		if buffer.readu8(a, aOffset + i) ~= buffer.readu8(b, bOffset + i) then
			return false
		end
		i += 1
	end
	return true
end

local function ensureCapacity(staging: Staging, needed: number)
	local cap = staging.cap
	if needed <= cap then
		return
	end
	while cap < needed do
		cap *= 2
	end
	local newBuf = buffer.create(cap)
	if staging.cursor > 0 then
		buffer.copy(newBuf, 0, staging.buf, 0, staging.cursor)
	end
	staging.buf = newBuf
	staging.cap = cap
end

local Channel = {}

-- defer client-ready so synchronous defineChannel() calls after Satset.start() register first
local function scheduleReady()
	if IS_SERVER then
		return
	end
	if mountedState.sendReady == nil or mountedState.readySent or mountedState.readyScheduled or channelCount == 0 then
		return
	end
	if task and task.defer then
		mountedState.readyScheduled = true
		task.defer(Channel.requestSync)
	end
end

function Channel.defineChannel(config: ChannelConfig): Channel
	local compiled = SchemaCompiler.compile(config.schema)

	-- Channel updates patch bytes by offset, so fields must have fixed sizes.
	assert(compiled.fixedSize ~= nil, "[Satset] Channel '" .. config.name .. "' requires a fixed-size schema.")

	-- Dirty tracking uses one bit per field.
	assert(compiled.fieldCount <= 32, "[Satset] Channel '" .. config.name .. "' exceeds the 32-field limit.")

	local defaultGroup: Group.Group? = nil
	if IS_SERVER and config.group ~= nil then
		Group._getMembers(config.group)
		defaultGroup = config.group
	end

	local id = nextChannelId
	nextChannelId += 1

	local fieldBits: { number } = table.create(compiled.fieldCount)
	local validFieldMask = 0
	for i, field in compiled.fields do
		local bit = bit32.lshift(1, field.index)
		fieldBits[i] = bit
		validFieldMask = bit32.bor(validFieldMask, bit)
	end

	local def: ChannelDef = {
		id = id,
		name = config.name,
		compiled = compiled,
		validFieldMask = validFieldMask,
		fieldBits = fieldBits,
		unreliable = if config.unreliable ~= nil then config.unreliable else true,
		resyncInterval = config.resyncInterval or 5,
		defaultGroup = defaultGroup,
		entities = {},
		pendingDestroys = {},
		pendingDestroyCount = 0,
		pendingScopedDestroys = {},
		pendingScopedDestroyCount = 0,
		scopedCount = 0,
		entitySeq = {},
		serverTombRing = {},
		serverTombSlot = {},
		serverTombHead = 0,
		lastResync = 0,
		subscribers = {},
		removalSubscribers = {},
		removalDispatchState = {},
		clientState = {},
		clientSeq = {},
		clientTombRing = {},
		clientTombSlot = {},
		clientTombHead = 0,
		errorPrefix = `[Satset] Channel '{config.name}' subscriber error: `,
		removalErrorPrefix = `[Satset] Channel '{config.name}' removal subscriber error: `,
	}

	channelRegistry[id] = def
	channelsByName[config.name] = def
	channelCount += 1

	if not IS_SERVER and Channel._isMounted() then
		scheduleReady()
	end

	local self = {}

	if IS_SERVER then
		function self:create(entityId: number, initialData: { [string]: any }?, target: AudienceTarget?): Entity
			local audienceKind, audienceGroup, audiencePlayer = resolveTarget(def, target)

			-- encode initialData before mutating counters or previous entity so bad inputs fail atomically
			local stateSize = compiled.fixedSize :: number
			local stateBuffer = buffer.create(stateSize)
			if initialData then
				for fieldName, value in initialData do
					local fieldDef = compiled.fieldsByName[fieldName]
					if fieldDef then
						fieldDef.type.write(stateBuffer, fieldDef.offset, value)
					end
				end
			end

			local previous = def.entities[entityId]
			local inheritedGlobal = (def.pendingDestroys[entityId] == true)
				or (previous ~= nil and previous.globalSynced == true)
			local prevViewers = if previous then previous.viewers else nil
			local pendingViewers = def.pendingScopedDestroys[entityId]
			local inheritedViewers: { [any]: boolean }? = nil
			if prevViewers ~= nil and pendingViewers ~= nil then
				inheritedViewers = table.clone(prevViewers)
				for player in pendingViewers do
					(inheritedViewers :: { [any]: boolean })[player] = true
				end
			elseif prevViewers ~= nil then
				inheritedViewers = prevViewers
			elseif pendingViewers ~= nil then
				inheritedViewers = pendingViewers
			end

			local hadPriorSynced = inheritedGlobal or (inheritedViewers ~= nil and next(inheritedViewers) ~= nil)
			local entityData: EntityData = {
				id = entityId,
				stateBuffer = stateBuffer,
				dirtyMask = FULL_MASK, -- first flush must be a keyframe
				alive = true,
				synced = hadPriorSynced,
				globalSynced = inheritedGlobal,
				forceReliableKeyframe = hadPriorSynced,
				viewers = inheritedViewers,
				audienceKind = audienceKind,
				audienceGroup = audienceGroup,
				audiencePlayer = audiencePlayer,
				lastGroupVersion = 0,
				needsReconcile = (audienceKind ~= "global") or (inheritedViewers ~= nil),
			}

			if previous then
				if previous.audienceKind ~= "global" then
					def.scopedCount -= 1
				end
				previous.alive = false
			end
			if def.pendingDestroys[entityId] then
				def.pendingDestroys[entityId] = nil
				def.pendingDestroyCount -= 1
			end
			if def.pendingScopedDestroys[entityId] ~= nil then
				def.pendingScopedDestroys[entityId] = nil
				def.pendingScopedDestroyCount -= 1
			end
			def.serverTombSlot[entityId] = nil
			if audienceKind ~= "global" then
				def.scopedCount += 1
			end
			def.entities[entityId] = entityData

			local entity = {}

			function entity:set(fieldName: string, value: any)
				if not entityData.alive then
					return
				end

				local fieldDef = compiled.fieldsByName[fieldName]
				if not fieldDef then
					return
				end

				local fieldBit = bit32.lshift(1, fieldDef.index)
				local offset = fieldDef.offset

				-- already dirty (including FULL_MASK before first flush), so skip byte compare
				if bit32.band(entityData.dirtyMask, fieldBit) ~= 0 then
					fieldDef.type.write(stateBuffer, offset, value)
					return
				end

				local fieldSize = fieldDef.type.size
				local unchanged = false
				if fieldSize == 1 then
					local p0 = buffer.readu8(stateBuffer, offset)
					fieldDef.type.write(stateBuffer, offset, value)
					unchanged = buffer.readu8(stateBuffer, offset) == p0
				elseif fieldSize == 2 then
					local p0 = buffer.readu16(stateBuffer, offset)
					fieldDef.type.write(stateBuffer, offset, value)
					unchanged = buffer.readu16(stateBuffer, offset) == p0
				elseif fieldSize == 4 then
					local p0 = buffer.readu32(stateBuffer, offset)
					fieldDef.type.write(stateBuffer, offset, value)
					unchanged = buffer.readu32(stateBuffer, offset) == p0
				elseif fieldSize == 6 then
					local p0 = buffer.readu32(stateBuffer, offset)
					local p1 = buffer.readu16(stateBuffer, offset + 4)
					fieldDef.type.write(stateBuffer, offset, value)
					unchanged = buffer.readu32(stateBuffer, offset) == p0
						and buffer.readu16(stateBuffer, offset + 4) == p1
				elseif fieldSize == 8 then
					local p0 = buffer.readu32(stateBuffer, offset)
					local p1 = buffer.readu32(stateBuffer, offset + 4)
					fieldDef.type.write(stateBuffer, offset, value)
					unchanged = buffer.readu32(stateBuffer, offset) == p0
						and buffer.readu32(stateBuffer, offset + 4) == p1
				elseif fieldSize == 12 then
					local p0 = buffer.readu32(stateBuffer, offset)
					local p1 = buffer.readu32(stateBuffer, offset + 4)
					local p2 = buffer.readu32(stateBuffer, offset + 8)
					fieldDef.type.write(stateBuffer, offset, value)
					unchanged = buffer.readu32(stateBuffer, offset) == p0
						and buffer.readu32(stateBuffer, offset + 4) == p1
						and buffer.readu32(stateBuffer, offset + 8) == p2
				else
					ensureScratch(fieldSize)
					fieldDef.type.write(fieldScratch, 0, value)
					unchanged = bytesEqual(stateBuffer, offset, fieldScratch, 0, fieldSize)
					if not unchanged then
						buffer.copy(stateBuffer, offset, fieldScratch, 0, fieldSize)
					end
				end

				if unchanged then
					return
				end
				entityData.dirtyMask = bit32.bor(entityData.dirtyMask, fieldBit)
			end

			function entity:get(fieldName: string): any
				local fieldDef = compiled.fieldsByName[fieldName]
				if not fieldDef then
					return nil
				end
				return fieldDef.type.read(stateBuffer, fieldDef.offset)
			end

			function entity:getAll(): { [string]: any }
				local result = {}
				for _, field in compiled.fields do
					result[field.name] = field.type.read(stateBuffer, field.offset)
				end
				return result
			end

			function entity:setAudience(newTarget: AudienceTarget?)
				if not entityData.alive then
					return
				end

				local nextKind, nextGroup, nextPlayer = resolveTarget(def, newTarget)
				if
					nextKind == entityData.audienceKind
					and nextGroup == entityData.audienceGroup
					and nextPlayer == entityData.audiencePlayer
				then
					return
				end

				local wasScoped = entityData.audienceKind ~= "global"
				local isScoped = nextKind ~= "global"
				if wasScoped and not isScoped then
					def.scopedCount -= 1
				elseif not wasScoped and isScoped then
					def.scopedCount += 1
				end
				entityData.audienceKind = nextKind
				entityData.audienceGroup = nextGroup
				entityData.audiencePlayer = nextPlayer
				entityData.lastGroupVersion = 0
				entityData.needsReconcile = true
				if nextKind == "global" then
					entityData.dirtyMask = FULL_MASK
				end
			end

			function entity:destroy()
				if not entityData.alive then
					return
				end

				entityData.alive = false
				if def.entities[entityId] == entityData then
					def.entities[entityId] = nil
					if entityData.audienceKind ~= "global" then
						def.scopedCount -= 1
					end
					if entityData.globalSynced then
						if not def.pendingDestroys[entityId] then
							def.pendingDestroys[entityId] = true
							def.pendingDestroyCount += 1
						end
					elseif entityData.viewers ~= nil and next(entityData.viewers) ~= nil then
						if def.pendingScopedDestroys[entityId] == nil then
							def.pendingScopedDestroyCount += 1
						end
						def.pendingScopedDestroys[entityId] = entityData.viewers
					elseif def.entitySeq[entityId] ~= nil then
						recordServerTombstoneSeq(def, entityId)
					end
					entityData.audienceGroup = nil
					entityData.audiencePlayer = nil
				end
			end

			return entity :: any
		end
	else
		function self:subscribe(callback: (entityId: number, state: { [string]: any }) -> ()): Connection
			table.insert(def.subscribers, callback)
			return CoreConnection.create(def.subscribers, callback, def)
		end

		function self:onRemoved(callback: ChannelRemovalSubscriber): Connection
			table.insert(def.removalSubscribers, callback)
			return CoreConnection.create(def.removalSubscribers, callback, def.removalDispatchState)
		end
	end

	return self :: Channel
end

local function writeDestroy(def: ChannelDef, entityId: number)
	local seq = nextSeq(def, entityId)
	recordServerTombstoneSeq(def, entityId)
	local cursor = reliableStaging.cursor
	ensureCapacity(reliableStaging, cursor + HEADER_SIZE)
	local b = reliableStaging.buf
	buffer.writeu8(b, cursor, def.id)
	buffer.writeu32(b, cursor + 1, entityId)
	buffer.writeu16(b, cursor + 5, seq)
	buffer.writeu32(b, cursor + 7, DESTROY_MASK)
	reliableStaging.cursor = cursor + HEADER_SIZE
end

local function writeDestroyTo(staging: Staging, channelId: number, entityId: number, seq: number)
	local cursor = staging.cursor
	ensureCapacity(staging, cursor + HEADER_SIZE)
	local b = staging.buf
	buffer.writeu8(b, cursor, channelId)
	buffer.writeu32(b, cursor + 1, entityId)
	buffer.writeu16(b, cursor + 5, seq)
	buffer.writeu32(b, cursor + 7, DESTROY_MASK)
	staging.cursor = cursor + HEADER_SIZE
end

local function getPlayerStaging(
	map: { [any]: Staging },
	dirtyList: { any },
	dirtySet: { [any]: boolean },
	player: any
): Staging
	local staging = map[player]
	if not staging then
		staging = { buf = buffer.create(INITIAL_STAGING_SIZE), cursor = 0, cap = INITIAL_STAGING_SIZE }
		map[player] = staging
	end
	if not dirtySet[player] then
		dirtySet[player] = true
		table.insert(dirtyList, player)
	end
	return staging
end

local function safeEmitTargeted(emit: (player: any, payload: buffer) -> (), player: any, payload: buffer)
	local ok, err = pcall(emit, player, payload)
	if not ok then
		warn(`[Satset] Channel targeted send failed: {tostring(err)}`)
	end
end

local function flushDirtyPlayers(
	map: { [any]: Staging },
	dirtyList: { any },
	dirtySet: { [any]: boolean },
	emit: (player: any, payload: buffer) -> ()
)
	local count = #dirtyList
	if count == 0 then
		return
	end
	table.clear(dirtyPlayersScratch)
	for i = 1, count do
		local player = dirtyList[i]
		dirtyPlayersScratch[i] = player
		dirtySet[player] = nil
	end
	table.clear(dirtyList)
	for i = 1, count do
		local player = dirtyPlayersScratch[i]
		local staging = map[player]
		if staging and staging.cursor > 0 then
			local size = staging.cursor
			local out = buffer.create(size)
			buffer.copy(out, 0, staging.buf, 0, size)
			staging.cursor = 0
			safeEmitTargeted(emit, player, out)
		end
	end
	-- clear scratch so disconnected Player refs cannot linger until the next dirty flush
	table.clear(dirtyPlayersScratch)
end

local function flushStaging(staging: Staging, emit: (payload: buffer) -> ())
	local size = staging.cursor
	if size == 0 then
		return
	end
	local out = buffer.create(size)
	buffer.copy(out, 0, staging.buf, 0, size)
	-- clear cursor before calling emit so re-entrant flushes cannot double-send
	staging.cursor = 0
	local ok, err = pcall(emit, out)
	if not ok then
		reliableStaging.cursor = 0
		unreliableStaging.cursor = 0
		if activeHasTargetedSend then
			local relEmit = activeEmitReliableToClient
			local unrelEmit = activeEmitUnreliableToClient
			if #dirtyReliablePlayers > 0 and relEmit ~= nil then
				flushDirtyPlayers(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, relEmit)
			end
			if #dirtyUnreliablePlayers > 0 and unrelEmit ~= nil then
				flushDirtyPlayers(playerUnreliableStaging, dirtyUnreliablePlayers, dirtyUnreliableSet, unrelEmit)
			end
		end
		activeHasTargetedSend = false
		activeEmitReliableToClient = nil
		activeEmitUnreliableToClient = nil
		flushing = false
		error(err, 0)
	end
end

local function preparePlayerStagingForRecord(
	player: any,
	isUnreliable: boolean,
	recordSize: number,
	emitUnreliableToClient: (player: any, payload: buffer) -> ()
): Staging
	local map = if isUnreliable then playerUnreliableStaging else playerReliableStaging
	local dirtyList = if isUnreliable then dirtyUnreliablePlayers else dirtyReliablePlayers
	local dirtySet = if isUnreliable then dirtyUnreliableSet else dirtyReliableSet
	local staging = getPlayerStaging(map, dirtyList, dirtySet, player)
	if isUnreliable and staging.cursor > 0 and staging.cursor + recordSize > UNRELIABLE_MTU then
		local size = staging.cursor
		local out = buffer.create(size)
		buffer.copy(out, 0, staging.buf, 0, size)
		staging.cursor = 0
		safeEmitTargeted(emitUnreliableToClient, player, out)
	end
	ensureCapacity(staging, staging.cursor + recordSize)
	return staging
end

local function appendRawRecordToPlayer(
	player: any,
	isUnreliable: boolean,
	src: buffer,
	srcSize: number,
	emitUnreliableToClient: (player: any, payload: buffer) -> ()
)
	local staging = preparePlayerStagingForRecord(player, isUnreliable, srcSize, emitUnreliableToClient)
	local cursor = staging.cursor
	buffer.copy(staging.buf, cursor, src, 0, srcSize)
	staging.cursor = cursor + srcSize
end

local function appendKeyframeToPlayer(
	player: any,
	isUnreliable: boolean,
	def: ChannelDef,
	entityData: EntityData,
	seq: number,
	emitUnreliableToClient: (player: any, payload: buffer) -> ()
)
	local stateSize = def.compiled.fixedSize :: number
	local recordSize = HEADER_SIZE + stateSize
	local staging = preparePlayerStagingForRecord(player, isUnreliable, recordSize, emitUnreliableToClient)
	local cursor = staging.cursor
	local b = staging.buf
	buffer.writeu8(b, cursor, def.id)
	buffer.writeu32(b, cursor + 1, entityData.id)
	buffer.writeu16(b, cursor + 5, seq)
	buffer.writeu32(b, cursor + 7, FULL_MASK)
	buffer.copy(b, cursor + HEADER_SIZE, entityData.stateBuffer, 0, stateSize)
	staging.cursor = cursor + recordSize
end

local function collectKnownConnectedPlayers(): { any }
	local list = {}
	local seen: { [any]: boolean } = {}
	local players = getPlayers()
	if players ~= nil then
		for _, p in players:GetPlayers() do
			if isConnectedPlayer(p) and not seen[p] then
				seen[p] = true
				table.insert(list, p)
			end
		end
	end
	for p in hydratedPlayers do
		if isConnectedPlayer(p) and not seen[p] then
			seen[p] = true
			table.insert(list, p)
		end
	end
	for p in knownPlayers do
		if isConnectedPlayer(p) and not seen[p] then
			seen[p] = true
			table.insert(list, p)
		end
	end
	return list
end

local function isInDesired(
	kind: AudienceKind,
	groupMembers: { [Player]: boolean }?,
	audiencePlayer: any?,
	player: any
): boolean
	if kind == "group" then
		return groupMembers ~= nil and groupMembers[player] == true
	elseif kind == "player" then
		return player == audiencePlayer
	end
	return false
end

local function writeKeyframe(
	staging: Staging,
	isUnreliable: boolean,
	def: ChannelDef,
	entityData: EntityData,
	seq: number,
	emitUnreliable: (payload: buffer) -> ()
)
	local stateSize = def.compiled.fixedSize :: number
	local recordSize = HEADER_SIZE + stateSize
	if isUnreliable and staging.cursor > 0 and staging.cursor + recordSize > UNRELIABLE_MTU then
		flushStaging(staging, emitUnreliable)
	end

	local cursor = staging.cursor
	ensureCapacity(staging, cursor + recordSize)
	local b = staging.buf
	buffer.writeu8(b, cursor, def.id)
	buffer.writeu32(b, cursor + 1, entityData.id)
	buffer.writeu16(b, cursor + 5, seq)
	buffer.writeu32(b, cursor + 7, FULL_MASK)
	buffer.copy(b, cursor + HEADER_SIZE, entityData.stateBuffer, 0, stateSize)
	staging.cursor = cursor + recordSize
end

local function writeDelta(
	staging: Staging,
	isUnreliable: boolean,
	def: ChannelDef,
	entityData: EntityData,
	seq: number,
	mask: number,
	emitUnreliable: (payload: buffer) -> ()
)
	local fields = def.compiled.fields
	local fieldBits = def.fieldBits
	local stateSize = def.compiled.fixedSize :: number
	local maxRecordSize = HEADER_SIZE + stateSize

	if isUnreliable and staging.cursor > 0 and staging.cursor + maxRecordSize > UNRELIABLE_MTU then
		local payloadSize = 0
		if mask == def.validFieldMask then
			payloadSize = stateSize
		else
			for i, field in fields do
				if bit32.band(mask, fieldBits[i]) ~= 0 then
					payloadSize += field.type.size
				end
			end
		end
		if staging.cursor + HEADER_SIZE + payloadSize > UNRELIABLE_MTU then
			flushStaging(staging, emitUnreliable)
		end
	end

	local cursor = staging.cursor
	ensureCapacity(staging, cursor + maxRecordSize)
	local b = staging.buf
	buffer.writeu8(b, cursor, def.id)
	buffer.writeu32(b, cursor + 1, entityData.id)
	buffer.writeu16(b, cursor + 5, seq)
	buffer.writeu32(b, cursor + 7, mask)

	if mask == def.validFieldMask then
		buffer.copy(b, cursor + HEADER_SIZE, entityData.stateBuffer, 0, stateSize)
		staging.cursor = cursor + maxRecordSize
		return
	end

	local writeOffset = cursor + HEADER_SIZE
	for i, field in fields do
		if bit32.band(mask, fieldBits[i]) ~= 0 then
			local fieldSize = field.type.size
			buffer.copy(b, writeOffset, entityData.stateBuffer, field.offset, fieldSize)
			writeOffset += fieldSize
		end
	end

	staging.cursor = writeOffset
end

function Channel._applyUpdate(b: buffer)
	local bufLen = buffer.len(b)
	if bufLen == 0 then
		return
	end

	-- pass 1 validates every record before touching clientState or firing any callback
	local offset = 0
	while offset < bufLen do
		if offset + HEADER_SIZE > bufLen then
			return
		end

		local channelId = buffer.readu8(b, offset)
		local mask = buffer.readu32(b, offset + 7)

		local def = channelRegistry[channelId]
		if not def then
			return
		end

		if mask == DESTROY_MASK then
			offset += HEADER_SIZE
		elseif mask == FULL_MASK then
			local stateSize = def.compiled.fixedSize :: number
			if offset + HEADER_SIZE + stateSize > bufLen then
				return
			end
			offset += HEADER_SIZE + stateSize
		else
			if bit32.band(mask, def.validFieldMask) ~= mask then
				return
			end

			local fieldBits = def.fieldBits
			local payloadSize = 0
			for i, field in def.compiled.fields do
				if bit32.band(mask, fieldBits[i]) ~= 0 then
					payloadSize += field.type.size
				end
			end

			if offset + HEADER_SIZE + payloadSize > bufLen then
				return
			end
			offset += HEADER_SIZE + payloadSize
		end
	end

	-- pass 2 applies the validated batch
	offset = 0
	while offset < bufLen do
		local channelId = buffer.readu8(b, offset)
		local entityId = buffer.readu32(b, offset + 1)
		local seq = buffer.readu16(b, offset + 5)
		local mask = buffer.readu32(b, offset + 7)
		offset += HEADER_SIZE

		local def = channelRegistry[channelId] :: ChannelDef
		local lastSeq = def.clientSeq[entityId]

		if mask == DESTROY_MASK then
			if lastSeq ~= nil and not isNewerSeq(seq, lastSeq) then
				continue
			end
			-- unreliable channels keep bounded tombstone seqs so late packets cannot resurrect dead entities
			if def.unreliable then
				def.clientSeq[entityId] = seq
				recordClientTombstoneSeq(def, entityId)
			else
				def.clientSeq[entityId] = nil
				def.clientTombSlot[entityId] = nil
			end
			if def.clientState[entityId] ~= nil then
				def.clientState[entityId] = nil
				if #def.removalSubscribers > 0 then
					CoreConnection.dispatch(
						def.removalSubscribers,
						def.removalDispatchState,
						def.removalErrorPrefix,
						entityId
					)
				end
			end
			continue
		end

		local stateSize = def.compiled.fixedSize :: number
		if mask == FULL_MASK then
			if lastSeq ~= nil and not isNewerSeq(seq, lastSeq) then
				offset += stateSize
				continue
			end
			local clientBuf = def.clientState[entityId]
			if not clientBuf then
				clientBuf = buffer.create(stateSize)
				def.clientState[entityId] = clientBuf
			end
			buffer.copy(clientBuf, 0, b, offset, stateSize)
			offset += stateSize
			def.clientSeq[entityId] = seq
			def.clientTombSlot[entityId] = nil
			if #def.subscribers > 0 then
				local state = {}
				for _, field in def.compiled.fields do
					state[field.name] = field.type.read(clientBuf, field.offset)
				end
				CoreConnection.dispatch(def.subscribers, def, def.errorPrefix, entityId, state)
			end
		else
			local clientBuf = def.clientState[entityId]
			-- ignore deltas without an initial keyframe and stale/duplicate seqs per-record
			if not clientBuf or (lastSeq ~= nil and not isNewerSeq(seq, lastSeq)) then
				local fieldBits = def.fieldBits
				for i, field in def.compiled.fields do
					if bit32.band(mask, fieldBits[i]) ~= 0 then
						offset += field.type.size
					end
				end
				continue
			end
			local fieldBits = def.fieldBits
			for i, field in def.compiled.fields do
				if bit32.band(mask, fieldBits[i]) ~= 0 then
					local fieldSize = field.type.size
					buffer.copy(clientBuf, field.offset, b, offset, fieldSize)
					offset += fieldSize
				end
			end
			def.clientSeq[entityId] = seq
			if #def.subscribers > 0 then
				local state = {}
				for _, field in def.compiled.fields do
					state[field.name] = field.type.read(clientBuf, field.offset)
				end
				CoreConnection.dispatch(def.subscribers, def, def.errorPrefix, entityId, state)
			end
		end
	end
end

local function flushPendingScopedDestroys(def: ChannelDef, hasTargetedSend: boolean)
	if not hasTargetedSend then
		if not mountedState.warnedMissingTargeted then
			mountedState.warnedMissingTargeted = true
			warn(MISSING_TARGETED_WARN)
		end
		return
	end
	for entityId, viewers in def.pendingScopedDestroys do
		local seq: number? = nil
		for player in viewers do
			if isConnectedPlayer(player) then
				if seq == nil then
					seq = nextSeq(def, entityId)
					recordServerTombstoneSeq(def, entityId)
				end
				local staging = getPlayerStaging(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, player)
				writeDestroyTo(staging, def.id, entityId, seq :: number)
			end
		end
		if seq == nil and def.entitySeq[entityId] ~= nil then
			recordServerTombstoneSeq(def, entityId)
		end
	end
	table.clear(def.pendingScopedDestroys)
	def.pendingScopedDestroyCount = 0
end

local function reconcileScopedEntity(
	def: ChannelDef,
	entityData: EntityData,
	isUnreliable: boolean,
	isResyncFrame: boolean,
	emitUnreliable: (payload: buffer) -> (),
	emitUnreliableToClient: (player: any, payload: buffer) -> ()
)
	local kind = entityData.audienceKind
	local groupMembers: { [Player]: boolean }? = nil
	local groupVersion: number? = nil
	local audiencePlayer = entityData.audiencePlayer

	if kind == "group" then
		local grp = entityData.audienceGroup
		groupVersion = if grp then Group._getVersion(grp) else nil
		if groupVersion == nil then
			kind = "none"
			entityData.audienceKind = "none"
			entityData.audienceGroup = nil
			entityData.needsReconcile = true
		else
			groupMembers = Group._getMembers(grp :: Group.Group)
		end
	elseif kind == "player" then
		if audiencePlayer == nil or not isConnectedPlayer(audiencePlayer) then
			kind = "none"
			audiencePlayer = nil
			entityData.audienceKind = "none"
			entityData.audiencePlayer = nil
			entityData.needsReconcile = true
		end
	end

	local mask = entityData.dirtyMask

	local viewers = entityData.viewers
	local transitionSeq: number? = nil

	if entityData.globalSynced then
		local known = collectKnownConnectedPlayers()
		if #known > 0 then
			local targetViewers: { [any]: boolean } = viewers or {}
			for i = 1, #known do
				local p = known[i]
				if isInDesired(kind, groupMembers, audiencePlayer, p) then
					targetViewers[p] = true
				else
					if transitionSeq == nil then
						transitionSeq = nextSeq(def, entityData.id)
					end
					local pStaging = getPlayerStaging(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, p)
					writeDestroyTo(pStaging, def.id, entityData.id, transitionSeq :: number)
					targetViewers[p] = nil
				end
			end
			viewers = targetViewers
			entityData.globalSynced = false
		else
			-- entity stays alive here, so skip recordServerTombstoneSeq
			local bcastSeq = nextSeq(def, entityData.id)
			writeDestroyTo(reliableStaging, def.id, entityData.id, bcastSeq)
			entityData.globalSynced = false
			viewers = {}
		end
	end

	if viewers == nil then
		viewers = {}
	end
	local viewerSet = viewers :: { [any]: boolean }

	table.clear(leavingScratch)
	for p in viewerSet do
		if not isConnectedPlayer(p) then
			viewerSet[p] = nil
		elseif not isInDesired(kind, groupMembers, audiencePlayer, p) then
			table.insert(leavingScratch, p)
		end
	end

	table.clear(enteringScratch)
	table.clear(stayingScratch)
	if kind == "group" and groupMembers ~= nil then
		for p in groupMembers do
			if isConnectedPlayer(p) then
				if viewerSet[p] then
					table.insert(stayingScratch, p)
				else
					table.insert(enteringScratch, p)
				end
			end
		end
	elseif kind == "player" and audiencePlayer ~= nil then
		if viewerSet[audiencePlayer] then
			table.insert(stayingScratch, audiencePlayer)
		else
			table.insert(enteringScratch, audiencePlayer)
		end
	end

	local shouldUpdateStaying = #stayingScratch > 0 and (isResyncFrame or mask ~= 0)
	if #leavingScratch > 0 or #enteringScratch > 0 or shouldUpdateStaying then
		local seq = transitionSeq or nextSeq(def, entityData.id)

		for i = 1, #leavingScratch do
			local p = leavingScratch[i]
			local pStaging = getPlayerStaging(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, p)
			writeDestroyTo(pStaging, def.id, entityData.id, seq)
			viewerSet[p] = nil
		end

		for i = 1, #enteringScratch do
			local p = enteringScratch[i]
			appendKeyframeToPlayer(p, false, def, entityData, seq, emitUnreliableToClient)
			viewerSet[p] = true
		end

		if shouldUpdateStaying then
			if isResyncFrame or mask == FULL_MASK then
				local useUnreliable = isUnreliable and not entityData.forceReliableKeyframe
				for i = 1, #stayingScratch do
					appendKeyframeToPlayer(
						stayingScratch[i],
						useUnreliable,
						def,
						entityData,
						seq,
						emitUnreliableToClient
					)
				end
			else
				scopedDeltaScratch.cursor = 0
				writeDelta(scopedDeltaScratch, false, def, entityData, seq, mask, emitUnreliable)
				local deltaSize = scopedDeltaScratch.cursor
				local deltaBuf = scopedDeltaScratch.buf
				for i = 1, #stayingScratch do
					appendRawRecordToPlayer(
						stayingScratch[i],
						isUnreliable,
						deltaBuf,
						deltaSize,
						emitUnreliableToClient
					)
				end
			end
		end
	end

	entityData.viewers = viewerSet
	entityData.dirtyMask = 0
	entityData.forceReliableKeyframe = false
	entityData.needsReconcile = false
	entityData.synced = next(viewerSet) ~= nil
	if groupVersion ~= nil then
		entityData.lastGroupVersion = groupVersion
	end
	table.clear(leavingScratch)
	table.clear(enteringScratch)
	table.clear(stayingScratch)
end

local function flushGlobalEntity(
	def: ChannelDef,
	entityData: EntityData,
	staging: Staging,
	isUnreliable: boolean,
	isResyncFrame: boolean,
	emitUnreliable: (payload: buffer) -> ()
)
	local mask = entityData.dirtyMask
	if mask == 0 and not isResyncFrame then
		return
	end
	if isResyncFrame or mask == FULL_MASK then
		local useUnreliable = isUnreliable and not entityData.forceReliableKeyframe
		local keyframeStaging = if useUnreliable then unreliableStaging else reliableStaging
		local seq = nextSeq(def, entityData.id)
		writeKeyframe(keyframeStaging, useUnreliable, def, entityData, seq, emitUnreliable)
		entityData.dirtyMask = 0
		entityData.synced = true
		entityData.globalSynced = true
		entityData.forceReliableKeyframe = false
		entityData.viewers = nil
		entityData.needsReconcile = false
	else
		local seq = nextSeq(def, entityData.id)
		writeDelta(staging, isUnreliable, def, entityData, seq, mask, emitUnreliable)
		entityData.dirtyMask = 0
	end
end

local function flushLanes(
	emitReliable: (payload: buffer) -> (),
	emitUnreliable: (payload: buffer) -> (),
	emitReliableToClient: (player: any, payload: buffer) -> (),
	emitUnreliableToClient: (player: any, payload: buffer) -> (),
	hasTargetedSend: boolean
)
	if not IS_SERVER or channelCount == 0 or flushing then
		return
	end
	flushing = true
	activeHasTargetedSend = hasTargetedSend
	if hasTargetedSend then
		activeEmitReliableToClient = emitReliableToClient
		activeEmitUnreliableToClient = emitUnreliableToClient
	else
		activeEmitReliableToClient = nil
		activeEmitUnreliableToClient = nil
	end
	reliableStaging.cursor = 0
	unreliableStaging.cursor = 0
	local now = os.clock()

	for _, def in channelRegistry do
		-- tombstones always ride the reliable lane so destroyed client buffers dont linger
		if def.pendingDestroyCount > 0 then
			for entityId in def.pendingDestroys do
				writeDestroy(def, entityId)
			end
			table.clear(def.pendingDestroys)
			def.pendingDestroyCount = 0
		end

		if def.pendingScopedDestroyCount > 0 then
			flushPendingScopedDestroys(def, hasTargetedSend)
		end

		local isUnreliable = def.unreliable == true
		local staging = if isUnreliable then unreliableStaging else reliableStaging
		local isResyncFrame = (now - def.lastResync) >= def.resyncInterval

		if def.scopedCount == 0 then
			-- global-only fast-path avoids audience checks and scoped state work
			for _, entityData in def.entities do
				if not entityData.alive then
					continue
				end
				local mask = entityData.dirtyMask
				if mask == 0 and not isResyncFrame then
					continue
				end
				if isResyncFrame or mask == FULL_MASK then
					local useUnreliable = isUnreliable and not entityData.forceReliableKeyframe
					local keyframeStaging = if useUnreliable then unreliableStaging else reliableStaging
					local seq = nextSeq(def, entityData.id)
					writeKeyframe(keyframeStaging, useUnreliable, def, entityData, seq, emitUnreliable)
					entityData.dirtyMask = 0
					entityData.synced = true
					entityData.globalSynced = true
					entityData.forceReliableKeyframe = false
					entityData.viewers = nil
					entityData.needsReconcile = false
				else
					local seq = nextSeq(def, entityData.id)
					writeDelta(staging, isUnreliable, def, entityData, seq, mask, emitUnreliable)
					entityData.dirtyMask = 0
				end
			end
		else
			for _, entityData in def.entities do
				if not entityData.alive then
					continue
				end
				if entityData.audienceKind == "global" then
					flushGlobalEntity(def, entityData, staging, isUnreliable, isResyncFrame, emitUnreliable)
					continue
				end
				if not hasTargetedSend then
					if not mountedState.warnedMissingTargeted then
						mountedState.warnedMissingTargeted = true
						warn(MISSING_TARGETED_WARN)
					end
					continue
				end
				if
					not entityData.globalSynced
					and not entityData.needsReconcile
					and entityData.dirtyMask == 0
					and not isResyncFrame
				then
					local kind = entityData.audienceKind
					if kind == "group" then
						local grp = entityData.audienceGroup
						local v = if grp then Group._getVersion(grp) else nil
						if v ~= nil and v == entityData.lastGroupVersion then
							continue
						end
					elseif kind == "player" then
						local audiencePlayer = entityData.audiencePlayer
						if audiencePlayer ~= nil and isConnectedPlayer(audiencePlayer) then
							continue
						end
					elseif kind == "none" then
						continue
					end
				end
				reconcileScopedEntity(
					def,
					entityData,
					isUnreliable,
					isResyncFrame,
					emitUnreliable,
					emitUnreliableToClient
				)
			end
		end

		if isResyncFrame then
			def.lastResync = now
		end
	end

	if reliableStaging.cursor > 0 then
		flushStaging(reliableStaging, emitReliable)
	end
	if unreliableStaging.cursor > 0 then
		flushStaging(unreliableStaging, emitUnreliable)
	end
	if hasTargetedSend then
		if #dirtyReliablePlayers > 0 then
			flushDirtyPlayers(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, emitReliableToClient)
		end
		if #dirtyUnreliablePlayers > 0 then
			flushDirtyPlayers(
				playerUnreliableStaging,
				dirtyUnreliablePlayers,
				dirtyUnreliableSet,
				emitUnreliableToClient
			)
		end
	end
	activeHasTargetedSend = false
	activeEmitReliableToClient = nil
	activeEmitUnreliableToClient = nil
	flushing = false
end

local function noopTargeted(_player: any, _payload: buffer) end

function Channel._flush(): { buffer }
	if not IS_SERVER or channelCount == 0 then
		return {}
	end

	local results: { buffer } = {}
	local function collect(payload: buffer)
		table.insert(results, payload)
	end
	-- broadcast lanes only; scoped delivery requires Channel.mount() with sendChannelToClient
	flushLanes(collect, collect, noopTargeted, noopTargeted, false)
	return results
end

-- [ Hydration ]

local function isVisibleForHydration(entityData: EntityData, player: any): boolean
	if not entityData.alive then
		return false
	end
	local kind = entityData.audienceKind
	if kind == "global" then
		return entityData.globalSynced
	end
	if not entityData.globalSynced and (entityData.viewers == nil or entityData.viewers[player] ~= true) then
		return false
	end
	if kind == "group" then
		local grp = entityData.audienceGroup
		if grp == nil or Group._getVersion(grp) == nil then
			return false
		end
		return Group._getMembers(grp)[player] == true
	elseif kind == "player" then
		return entityData.audiencePlayer == player
	end
	return false
end

function Channel.syncPlayer(player: any)
	if not IS_SERVER or channelCount == 0 or not isConnectedPlayer(player) then
		return
	end
	local sendToClient = mountedState.sendToClient
	if not sendToClient then
		return
	end
	knownPlayers[player] = true

	-- send one snapshot buffer per channel so an unloaded channel cannot drop defined ones in pass 1
	for _, def in channelRegistry do
		snapshotStaging.cursor = 0
		local stateSize = def.compiled.fixedSize :: number
		local recordSize = HEADER_SIZE + stateSize
		local globalOnly = def.scopedCount == 0
		for _, entityData in def.entities do
			if globalOnly then
				if not entityData.alive or not entityData.globalSynced then
					continue
				end
			elseif not isVisibleForHydration(entityData, player) then
				continue
			end
			local cursor = snapshotStaging.cursor
			ensureCapacity(snapshotStaging, cursor + recordSize)
			local b = snapshotStaging.buf
			local seq = def.entitySeq[entityData.id] or 1
			buffer.writeu8(b, cursor, def.id)
			buffer.writeu32(b, cursor + 1, entityData.id)
			buffer.writeu16(b, cursor + 5, seq)
			buffer.writeu32(b, cursor + 7, FULL_MASK)
			buffer.copy(b, cursor + HEADER_SIZE, entityData.stateBuffer, 0, stateSize)
			snapshotStaging.cursor = cursor + recordSize
		end

		local size = snapshotStaging.cursor
		if size > 0 then
			local out = buffer.create(size)
			buffer.copy(out, 0, snapshotStaging.buf, 0, size)
			snapshotStaging.cursor = 0
			sendToClient(true, player, out)
		end
	end
end

function Channel.removePlayer(player: any)
	if not IS_SERVER then
		return
	end
	hydratedPlayers[player] = nil
	knownPlayers[player] = nil
	playerReliableStaging[player] = nil
	playerUnreliableStaging[player] = nil
	dirtyReliableSet[player] = nil
	dirtyUnreliableSet[player] = nil

	for _, def in channelRegistry do
		if def.pendingScopedDestroyCount > 0 then
			for entityId, viewers in def.pendingScopedDestroys do
				viewers[player] = nil
				if next(viewers) == nil then
					def.pendingScopedDestroys[entityId] = nil
					def.pendingScopedDestroyCount -= 1
					if def.entitySeq[entityId] ~= nil then
						recordServerTombstoneSeq(def, entityId)
					end
				end
			end
		end
		for _, entityData in def.entities do
			if entityData.viewers ~= nil then
				entityData.viewers[player] = nil
				if next(entityData.viewers) == nil and not entityData.globalSynced then
					entityData.synced = false
				end
			end
			if entityData.audienceKind == "player" and entityData.audiencePlayer == player then
				entityData.audienceKind = "none"
				entityData.audiencePlayer = nil
				entityData.needsReconcile = entityData.viewers ~= nil and next(entityData.viewers) ~= nil
			end
		end
	end
end

function Channel.requestSync()
	if IS_SERVER or mountedState.readySent then
		return
	end
	local sendReady = mountedState.sendReady
	if not sendReady then
		return
	end
	mountedState.readySent = true
	sendReady()
end

-- [ Mounting ]

local function emitReliableMounted(payload: buffer)
	local send = mountedState.send
	if send then
		send(true, payload)
	end
end

local function emitUnreliableMounted(payload: buffer)
	local send = mountedState.send
	if send then
		send(false, payload)
	end
end

local function emitReliableToClientMounted(player: any, payload: buffer)
	local sendToClient = mountedState.sendToClient
	if sendToClient then
		sendToClient(true, player, payload)
	end
end

local function emitUnreliableToClientMounted(player: any, payload: buffer)
	local sendToClient = mountedState.sendToClient
	if sendToClient then
		sendToClient(false, player, payload)
	end
end

--[[
	Flushes mounted channels and hands each batched lane payload to the mounted adapter.

	Runs after the batcher's PostSimulation flush because Channel.mount()
	connects after Batcher.init().
]]
local function flushMountedChannels()
	if channelCount == 0 or not mountedState.send then
		return
	end
	flushLanes(
		emitReliableMounted,
		emitUnreliableMounted,
		emitReliableToClientMounted,
		emitUnreliableToClientMounted,
		mountedState.sendToClient ~= nil
	)
end

function Channel._isMounted(): boolean
	return mountedState.send ~= nil or mountedState.reliableReceive ~= nil or mountedState.unreliableReceive ~= nil
end

--[[ Mounts channel syncing onto a transport adapter, once. Server side
	installs the flush step and optional client-ready handler; client side
	subscribes to both channel remotes and drops payloads that are not buffers
	before they reach the decoder. ]]
function Channel.mount(transport: ChannelTransport)
	assert(type(transport) == "table", "[Satset] Channel.mount() needs a transport")
	assert(type(transport.sendChannel) == "function", "[Satset] Channel.mount() transport is missing sendChannel()")
	assert(type(transport.onChannel) == "function", "[Satset] Channel.mount() transport is missing onChannel()")
	if transport.sendChannelToClient ~= nil then
		assert(
			type(transport.sendChannelToClient) == "function",
			"[Satset] Channel.mount() transport.sendChannelToClient must be a function"
		)
	end
	if transport.sendChannelReady ~= nil then
		assert(
			type(transport.sendChannelReady) == "function",
			"[Satset] Channel.mount() transport.sendChannelReady must be a function"
		)
	end
	if transport.onChannelReady ~= nil then
		assert(
			type(transport.onChannelReady) == "function",
			"[Satset] Channel.mount() transport.onChannelReady must be a function"
		)
	end
	if Channel._isMounted() then
		return
	end

	if IS_SERVER then
		mountedState.send = transport.sendChannel
		mountedState.sendToClient = transport.sendChannelToClient
		mountedState.warnedMissingTargeted = false
		mountedState.flush = RunService.PostSimulation:Connect(flushMountedChannels)
		if transport.onChannelReady then
			mountedState.readyReceive = transport.onChannelReady(function(player: any)
				if not isConnectedPlayer(player) or hydratedPlayers[player] then
					return
				end
				hydratedPlayers[player] = true
				Channel.syncPlayer(player)
			end)
		end
	else
		local function receiveUpdate(payload: any)
			if typeof(payload) == "buffer" then
				Channel._applyUpdate(payload)
			end
		end

		mountedState.sendReady = transport.sendChannelReady
		mountedState.reliableReceive = transport.onChannel(true, receiveUpdate)
		mountedState.unreliableReceive = transport.onChannel(false, receiveUpdate)
		scheduleReady()
	end
end

function Channel._getRegistry(): { [number]: ChannelDef }
	return channelRegistry
end

return Channel
