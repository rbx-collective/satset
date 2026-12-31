--!native
--!optimize 2
-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- Channel state sync with compact columnar sections, dirty bitmask tracking, and reliable byte-sub deltas.

local RunService = game:GetService("RunService")

local CoreConnection = require(script.Parent.Parent.Core.Connection)
local Group = require(script.Parent.Group)
local SchemaCompiler = require(script.Parent.Parent.Serialization.SchemaCompiler)
local Types = require(script.Parent.Parent.Types)

local IS_SERVER = RunService:IsServer()
local playersService: Players? = nil

local FULL_MASK: number = 0xFFFFFFFF
local DESTROY_MASK: number = 0
local LEGACY_HEADER_SIZE = 11 -- channelId u8, entityId u32, seq u16, mask u32

local SECTION_TAG = 0xFF
local SECTION_HEADER_SIZE = 9 -- tag u8, channelId u8, flags u8, batchSeq u32, count u16
local MAX_SECTION_COUNT = 0xFFFF
local KIND_DESTROY = 0
local KIND_KEYFRAME = 1
local KIND_DELTA = 2
local KIND_MASK = 0x03
local FLAG_SUB_DELTA = 0x04
local FLAG_TRANSPOSED = 0x08
local FLAG_RESERVED_MASK = 0xF0
local TRANSPOSE_MIN_ROWS = 8

local UNRELIABLE_MTU = 900
local INITIAL_STAGING_SIZE = 1024
local MAX_CLIENT_TOMBSTONE_SEQ = 512
local MISSING_TARGETED_WARN = "[Satset] Channel visibility scoping requires channelTransport.sendChannelToClient()"

local POPCOUNT: { number } = table.create(256, 0)
for i = 0, 255 do
	local c = 0
	local v = i
	while v ~= 0 do
		c += bit32.band(v, 1)
		v = bit32.rshift(v, 1)
	end
	POPCOUNT[i + 1] = c
end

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
	prevSentBuffer: buffer?,
	dirtyMask: number,
	inDirtyList: boolean,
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
	tableDecoder: ((b: buffer, offset: number, bufLen: number) -> ({ [string]: any }?, number))?,
	validFieldMask: number,
	maskBytes: number,
	fieldCount: number,
	fieldBits: { number },
	fieldOffsets: { number },
	fieldSizes: { number },
	unreliable: boolean,
	resyncInterval: number,
	defaultGroup: Group.Group?,
	entities: { [number]: EntityData },
	dirtyList: { EntityData },
	pendingDestroys: { [number]: boolean },
	pendingDestroyCount: number,
	pendingScopedDestroys: { [number]: { [any]: boolean } },
	pendingScopedDestroyCount: number,
	scopedCount: number,
	seq: number,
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

type EntityHandle = {
	_def: ChannelDef,
	_data: EntityData,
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
local playerReliableStaging: { [any]: Staging } = {}
local playerUnreliableStaging: { [any]: Staging } = {}
local dirtyReliablePlayers: { any } = {}
local dirtyReliableSet: { [any]: boolean } = {}
local dirtyUnreliablePlayers: { any } = {}
local dirtyUnreliableSet: { [any]: boolean } = {}
local hydratedPlayers: { [any]: boolean } = {}
local knownPlayers: { [any]: boolean } = {}

local destroyIdsScratch: { number } = {}
local relKeyframesScratch: { EntityData } = {}
local unrelKeyframesScratch: { EntityData } = {}
local deltasScratch: { EntityData } = {}
local reliableSyncScratch: { EntityData } = {}
local partialEntsScratch: { EntityData } = {}
local fieldCountsScratch: { number } = {}
local syncEntitiesScratch: { EntityData } = {}

local pendingUnrelBroadcasts: { buffer } = {}
local pendingUnrelTargetedPlayers: { any } = {}
local pendingUnrelTargetedPayloads: { buffer } = {}
local pendingGlobalRelSyncDefs: { ChannelDef } = {}
local pendingGlobalRelSyncEnts: { EntityData } = {}
local pendingScopedRelSyncDefs: { ChannelDef } = {}
local pendingScopedRelSyncEnts: { EntityData } = {}
local pendingGlobalDestroyDefs: { ChannelDef } = {}
local pendingGlobalDestroyIds: { number } = {}
local globalToScopedScratch: { EntityData } = {}
local pendingGlobalToScopedDefs: { ChannelDef } = {}
local pendingGlobalToScopedEnts: { EntityData } = {}

local scopedDestroyMap: { [any]: { number } } = {}
local scopedRelKfMap: { [any]: { EntityData } } = {}
local scopedUnrelKfMap: { [any]: { EntityData } } = {}
local scopedRelDeltaMap: { [any]: { EntityData } } = {}
local scopedUnrelDeltaMap: { [any]: { EntityData } } = {}
local scopedDirtyPlayers: { any } = {}
local scopedDirtyPlayerSet: { [any]: boolean } = {}
local leavingScratch: { any } = {}
local enteringScratch: { any } = {}
local stayingScratch: { any } = {}
local dirtyPlayersScratch: { any } = {}

-- Guarded by applyingDepth so re-entrant _applyUpdate calls allocate isolated scratch.
local applyingDepth = 0
local validateRowMaskCap = 64
local validateRowMask = buffer.create(validateRowMaskCap)
local decodeIdsScratch: { number } = {}
local decodeAcceptScratch: { boolean } = {}
local decodeBufsScratch: { buffer? } = {}
local decodeFieldOffsScratch: { number } = {}
local decodeBitmapOffsScratch: { number } = {}
local decodeColCountsScratch: { number } = {}

local flushing = false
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

local function maskByteWidth(fieldCount: number): number
	if fieldCount <= 8 then
		return 1
	elseif fieldCount <= 16 then
		return 2
	end
	return 4
end

local function writeMask(b: buffer, offset: number, mask: number, maskBytes: number)
	if maskBytes == 1 then
		buffer.writeu8(b, offset, mask)
	elseif maskBytes == 2 then
		buffer.writeu16(b, offset, mask)
	else
		buffer.writeu32(b, offset, mask)
	end
end

local function readMask(b: buffer, offset: number, maskBytes: number): number
	if maskBytes == 1 then
		return buffer.readu8(b, offset)
	elseif maskBytes == 2 then
		return buffer.readu16(b, offset)
	end
	return buffer.readu32(b, offset)
end

local function varintSize(v: number): number
	if v < 0x80 then
		return 1
	elseif v < 0x4000 then
		return 2
	elseif v < 0x200000 then
		return 3
	elseif v < 0x10000000 then
		return 4
	end
	return 5
end

local function writeVarint(b: buffer, offset: number, v: number): number
	while v >= 0x80 do
		buffer.writeu8(b, offset, bit32.bor(bit32.band(v, 0x7F), 0x80))
		offset += 1
		v = bit32.rshift(v, 7)
	end
	buffer.writeu8(b, offset, v)
	return offset + 1
end

local function readVarintChecked(b: buffer, offset: number, bufLen: number): (number?, number)
	local result = 0
	local shift = 0
	while true do
		if offset >= bufLen then
			return nil, offset
		end
		local byte = buffer.readu8(b, offset)
		offset += 1
		if shift == 28 then
			-- Byte 5 holds only the top 4 bits of a u32; 0 is overlong and > 0x0F overflows u32.
			if byte == 0 or byte > 0x0F then
				return nil, offset
			end
			return bit32.bor(result, bit32.lshift(byte, 28)), offset
		end
		result = bit32.bor(result, bit32.lshift(bit32.band(byte, 0x7F), shift))
		if byte < 0x80 then
			if shift > 0 and byte == 0 then
				return nil, offset
			end
			return result, offset
		end
		shift += 7
	end
end

local function nextChannelSeq(def: ChannelDef): number
	local seq = bit32.band(def.seq + 1, 0xFFFFFFFF)
	def.seq = seq
	return seq
end

local function isNewerSeq16(seq: number, lastSeq: number): boolean
	local diff = bit32.band(seq - lastSeq, 0xFFFF)
	return diff > 0 and diff < 0x8000
end

local function isNewerSeq32(seq: number, lastSeq: number): boolean
	local diff = bit32.band(seq - lastSeq, 0xFFFFFFFF)
	return diff > 0 and diff < 0x80000000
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

local function ensureValidateRowMask(byteLen: number)
	if byteLen <= validateRowMaskCap then
		return
	end
	local cap = validateRowMaskCap
	while cap < byteLen do
		cap *= 2
	end
	validateRowMaskCap = cap
	validateRowMask = buffer.create(cap)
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

local function compareEntityById(a: EntityData, b: EntityData): boolean
	return a.id < b.id
end

local function sortEntitiesById(list: { EntityData }, count: number)
	if count <= 1 then
		return
	end
	local prev = list[1].id
	for i = 2, count do
		local id = list[i].id
		if id < prev then
			table.sort(list, compareEntityById)
			return
		end
		prev = id
	end
end

local function sortIdsAsc(list: { number }, count: number)
	if count <= 1 then
		return
	end
	local prev = list[1]
	for i = 2, count do
		local id = list[i]
		if id < prev then
			table.sort(list)
			return
		end
		prev = id
	end
end

local function markDirtyEntity(def: ChannelDef, entityData: EntityData)
	if not entityData.inDirtyList then
		entityData.inDirtyList = true
		table.insert(def.dirtyList, entityData)
	end
end

local function syncPrevSent(def: ChannelDef, entityData: EntityData)
	if def.unreliable then
		return
	end
	local stateSize = def.compiled.fixedSize :: number
	local prevBuf = entityData.prevSentBuffer
	local dst: buffer
	if prevBuf == nil then
		dst = buffer.create(stateSize)
		entityData.prevSentBuffer = dst
	else
		dst = prevBuf
	end
	buffer.copy(dst, 0, entityData.stateBuffer, 0, stateSize)
end

-- [ Shared Entity Metatable ]

local EntityMethods = {}
local EntityMT = { __index = EntityMethods }

function EntityMethods:set(fieldName: string, value: any)
	local handle = self :: EntityHandle
	local entityData = handle._data
	if not entityData.alive then
		return
	end

	local def = handle._def
	local fieldDef = def.compiled.fieldsByName[fieldName]
	if not fieldDef then
		return
	end

	local stateBuffer = entityData.stateBuffer
	local fieldBit = bit32.lshift(1, fieldDef.index)
	local offset = fieldDef.offset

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
		unchanged = buffer.readu32(stateBuffer, offset) == p0 and buffer.readu16(stateBuffer, offset + 4) == p1
	elseif fieldSize == 8 then
		local p0 = buffer.readu32(stateBuffer, offset)
		local p1 = buffer.readu32(stateBuffer, offset + 4)
		fieldDef.type.write(stateBuffer, offset, value)
		unchanged = buffer.readu32(stateBuffer, offset) == p0 and buffer.readu32(stateBuffer, offset + 4) == p1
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
	markDirtyEntity(def, entityData)
end

function EntityMethods:get(fieldName: string): any
	local handle = self :: EntityHandle
	local fieldDef = handle._def.compiled.fieldsByName[fieldName]
	if not fieldDef then
		return nil
	end
	return fieldDef.type.read(handle._data.stateBuffer, fieldDef.offset)
end

function EntityMethods:getAll(): { [string]: any }
	local handle = self :: EntityHandle
	local stateBuffer = handle._data.stateBuffer
	local result = {}
	for _, field in handle._def.compiled.fields do
		result[field.name] = field.type.read(stateBuffer, field.offset)
	end
	return result
end

function EntityMethods:setAudience(newTarget: AudienceTarget?)
	local handle = self :: EntityHandle
	local entityData = handle._data
	if not entityData.alive then
		return
	end

	local def = handle._def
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
		markDirtyEntity(def, entityData)
	end
end

function EntityMethods:destroy()
	local handle = self :: EntityHandle
	local entityData = handle._data
	if not entityData.alive then
		return
	end

	local def = handle._def
	local entityId = entityData.id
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
		end
		entityData.audienceGroup = nil
		entityData.audiencePlayer = nil
		entityData.prevSentBuffer = nil
	end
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

	-- Channel id 0xFF is reserved as SECTION_TAG to separate section frames from legacy 11-byte records.
	assert(nextChannelId < SECTION_TAG, "[Satset] Channel limit (254) exceeded.")

	local defaultGroup: Group.Group? = nil
	if IS_SERVER and config.group ~= nil then
		Group._getMembers(config.group)
		defaultGroup = config.group
	end

	local id = nextChannelId
	nextChannelId += 1

	local fieldCount = compiled.fieldCount
	local fieldBits: { number } = table.create(fieldCount, 0)
	local fieldOffsets: { number } = table.create(fieldCount, 0)
	local fieldSizes: { number } = table.create(fieldCount, 0)
	local validFieldMask = 0
	for i, field in compiled.fields do
		local bit = bit32.lshift(1, field.index)
		fieldBits[i] = bit
		fieldOffsets[i] = field.offset
		fieldSizes[i] = field.type.size
		validFieldMask = bit32.bor(validFieldMask, bit)
	end

	local def: ChannelDef = {
		id = id,
		name = config.name,
		compiled = compiled,
		tableDecoder = compiled.tableDecoder,
		validFieldMask = validFieldMask,
		maskBytes = maskByteWidth(fieldCount),
		fieldCount = fieldCount,
		fieldBits = fieldBits,
		fieldOffsets = fieldOffsets,
		fieldSizes = fieldSizes,
		unreliable = if config.unreliable ~= nil then config.unreliable else true,
		resyncInterval = config.resyncInterval or 5,
		defaultGroup = defaultGroup,
		entities = {},
		dirtyList = {},
		pendingDestroys = {},
		pendingDestroyCount = 0,
		pendingScopedDestroys = {},
		pendingScopedDestroyCount = 0,
		scopedCount = 0,
		seq = 0,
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
			assert(
				type(entityId) == "number" and entityId >= 0 and entityId <= 0xFFFFFFFF and entityId % 1 == 0,
				"[Satset] Channel entityId must be an integer in [0, 4294967295]"
			)
			local audienceKind, audienceGroup, audiencePlayer = resolveTarget(def, target)

			-- Encode initialData before mutating counters or previous entity so bad inputs fail atomically.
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
				prevSentBuffer = nil,
				dirtyMask = FULL_MASK, -- first flush must be a keyframe
				inDirtyList = false,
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
				previous.prevSentBuffer = nil
			end
			if def.pendingDestroys[entityId] then
				def.pendingDestroys[entityId] = nil
				def.pendingDestroyCount -= 1
			end
			if def.pendingScopedDestroys[entityId] ~= nil then
				def.pendingScopedDestroys[entityId] = nil
				def.pendingScopedDestroyCount -= 1
			end
			if audienceKind ~= "global" then
				def.scopedCount += 1
			end
			def.entities[entityId] = entityData
			markDirtyEntity(def, entityData)

			return setmetatable({ _def = def, _data = entityData }, EntityMT) :: any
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

-- [ Columnar Section Writers ]

local function writeSectionHeader(
	b: buffer,
	cursor: number,
	channelId: number,
	flags: number,
	seq: number,
	count: number
): number
	buffer.writeu8(b, cursor, SECTION_TAG)
	buffer.writeu8(b, cursor + 1, channelId)
	buffer.writeu8(b, cursor + 2, flags)
	buffer.writeu32(b, cursor + 3, seq)
	buffer.writeu16(b, cursor + 7, count)
	return cursor + SECTION_HEADER_SIZE
end

local function measureRawIds(ids: { number }, startIdx: number, endIdx: number): number
	local idBytes = varintSize(ids[startIdx])
	local prev = ids[startIdx]
	for i = startIdx + 1, endIdx do
		local id = ids[i]
		idBytes += varintSize(id - prev)
		prev = id
	end
	return idBytes
end

local function writeRawIds(b: buffer, o: number, ids: { number }, startIdx: number, endIdx: number): number
	local prev = ids[startIdx]
	o = writeVarint(b, o, prev)
	for i = startIdx + 1, endIdx do
		local id = ids[i]
		o = writeVarint(b, o, id - prev)
		prev = id
	end
	return o
end

local function measureEntityIds(entities: { EntityData }, startIdx: number, endIdx: number): number
	local prev = entities[startIdx].id
	local idBytes = varintSize(prev)
	for i = startIdx + 1, endIdx do
		local id = entities[i].id
		idBytes += varintSize(id - prev)
		prev = id
	end
	return idBytes
end

local function writeEntityIds(b: buffer, o: number, entities: { EntityData }, startIdx: number, endIdx: number): number
	local prev = entities[startIdx].id
	o = writeVarint(b, o, prev)
	for i = startIdx + 1, endIdx do
		local id = entities[i].id
		o = writeVarint(b, o, id - prev)
		prev = id
	end
	return o
end

local function writeDestroySlice(
	staging: Staging,
	channelId: number,
	seq: number,
	ids: { number },
	startIdx: number,
	endIdx: number
)
	local count = endIdx - startIdx + 1
	local idBytes = measureRawIds(ids, startIdx, endIdx)
	local cursor = staging.cursor
	ensureCapacity(staging, cursor + SECTION_HEADER_SIZE + idBytes)
	local b = staging.buf
	local o = writeSectionHeader(b, cursor, channelId, KIND_DESTROY, seq, count)
	staging.cursor = writeRawIds(b, o, ids, startIdx, endIdx)
end

local function writeDestroySection(
	staging: Staging,
	channelId: number,
	seq: number,
	ids: { number },
	startIdx: number,
	endIdx: number
)
	local idx = startIdx
	while idx <= endIdx do
		local chunkEnd = idx + MAX_SECTION_COUNT - 1
		if chunkEnd > endIdx then
			chunkEnd = endIdx
		end
		writeDestroySlice(staging, channelId, seq, ids, idx, chunkEnd)
		idx = chunkEnd + 1
	end
end

local function writeKeyframeBytes(
	b: buffer,
	o: number,
	entities: { EntityData },
	startIdx: number,
	count: number,
	stateSize: number,
	usePrevSent: boolean,
	useTranspose: boolean
): number
	if useTranspose then
		for byteIdx = 0, stateSize - 1 do
			local plane = o + byteIdx * count
			for r = 0, count - 1 do
				local ent = entities[startIdx + r]
				local src = if usePrevSent and ent.prevSentBuffer ~= nil then ent.prevSentBuffer else ent.stateBuffer
				buffer.writeu8(b, plane + r, buffer.readu8(src, byteIdx))
			end
		end
		return o + count * stateSize
	end
	for r = 0, count - 1 do
		local ent = entities[startIdx + r]
		local src = if usePrevSent and ent.prevSentBuffer ~= nil then ent.prevSentBuffer else ent.stateBuffer
		buffer.copy(b, o, src, 0, stateSize)
		o += stateSize
	end
	return o
end

local function writeColumnBytes(
	b: buffer,
	o: number,
	entities: { EntityData },
	startIdx: number,
	colCount: number,
	fOff: number,
	fSize: number,
	subDelta: boolean,
	useTranspose: boolean
): number
	if useTranspose then
		if fSize == 6 then
			local p0, p1, p2, p3, p4, p5 =
				o, o + colCount, o + colCount * 2, o + colCount * 3, o + colCount * 4, o + colCount * 5
			if subDelta then
				for r = 0, colCount - 1 do
					local ent = entities[startIdx + r]
					local sb = ent.stateBuffer
					local pb = ent.prevSentBuffer :: buffer
					buffer.writeu8(b, p0 + r, bit32.band(buffer.readu8(sb, fOff) - buffer.readu8(pb, fOff), 0xFF))
					buffer.writeu8(
						b,
						p1 + r,
						bit32.band(buffer.readu8(sb, fOff + 1) - buffer.readu8(pb, fOff + 1), 0xFF)
					)
					buffer.writeu8(
						b,
						p2 + r,
						bit32.band(buffer.readu8(sb, fOff + 2) - buffer.readu8(pb, fOff + 2), 0xFF)
					)
					buffer.writeu8(
						b,
						p3 + r,
						bit32.band(buffer.readu8(sb, fOff + 3) - buffer.readu8(pb, fOff + 3), 0xFF)
					)
					buffer.writeu8(
						b,
						p4 + r,
						bit32.band(buffer.readu8(sb, fOff + 4) - buffer.readu8(pb, fOff + 4), 0xFF)
					)
					buffer.writeu8(
						b,
						p5 + r,
						bit32.band(buffer.readu8(sb, fOff + 5) - buffer.readu8(pb, fOff + 5), 0xFF)
					)
				end
			else
				for r = 0, colCount - 1 do
					local src = entities[startIdx + r].stateBuffer
					buffer.writeu8(b, p0 + r, buffer.readu8(src, fOff))
					buffer.writeu8(b, p1 + r, buffer.readu8(src, fOff + 1))
					buffer.writeu8(b, p2 + r, buffer.readu8(src, fOff + 2))
					buffer.writeu8(b, p3 + r, buffer.readu8(src, fOff + 3))
					buffer.writeu8(b, p4 + r, buffer.readu8(src, fOff + 4))
					buffer.writeu8(b, p5 + r, buffer.readu8(src, fOff + 5))
				end
			end
			return o + colCount * 6
		elseif fSize == 2 then
			local p0, p1 = o, o + colCount
			if subDelta then
				for r = 0, colCount - 1 do
					local ent = entities[startIdx + r]
					local sb = ent.stateBuffer
					local pb = ent.prevSentBuffer :: buffer
					buffer.writeu8(b, p0 + r, bit32.band(buffer.readu8(sb, fOff) - buffer.readu8(pb, fOff), 0xFF))
					buffer.writeu8(
						b,
						p1 + r,
						bit32.band(buffer.readu8(sb, fOff + 1) - buffer.readu8(pb, fOff + 1), 0xFF)
					)
				end
			else
				for r = 0, colCount - 1 do
					local src = entities[startIdx + r].stateBuffer
					buffer.writeu8(b, p0 + r, buffer.readu8(src, fOff))
					buffer.writeu8(b, p1 + r, buffer.readu8(src, fOff + 1))
				end
			end
			return o + colCount * 2
		elseif fSize == 4 then
			local p0, p1, p2, p3 = o, o + colCount, o + colCount * 2, o + colCount * 3
			if subDelta then
				for r = 0, colCount - 1 do
					local ent = entities[startIdx + r]
					local sb = ent.stateBuffer
					local pb = ent.prevSentBuffer :: buffer
					buffer.writeu8(b, p0 + r, bit32.band(buffer.readu8(sb, fOff) - buffer.readu8(pb, fOff), 0xFF))
					buffer.writeu8(
						b,
						p1 + r,
						bit32.band(buffer.readu8(sb, fOff + 1) - buffer.readu8(pb, fOff + 1), 0xFF)
					)
					buffer.writeu8(
						b,
						p2 + r,
						bit32.band(buffer.readu8(sb, fOff + 2) - buffer.readu8(pb, fOff + 2), 0xFF)
					)
					buffer.writeu8(
						b,
						p3 + r,
						bit32.band(buffer.readu8(sb, fOff + 3) - buffer.readu8(pb, fOff + 3), 0xFF)
					)
				end
			else
				for r = 0, colCount - 1 do
					local src = entities[startIdx + r].stateBuffer
					buffer.writeu8(b, p0 + r, buffer.readu8(src, fOff))
					buffer.writeu8(b, p1 + r, buffer.readu8(src, fOff + 1))
					buffer.writeu8(b, p2 + r, buffer.readu8(src, fOff + 2))
					buffer.writeu8(b, p3 + r, buffer.readu8(src, fOff + 3))
				end
			end
			return o + colCount * 4
		else
			if subDelta then
				for byteIdx = 0, fSize - 1 do
					local plane = o + byteIdx * colCount
					local srcOff = fOff + byteIdx
					for r = 0, colCount - 1 do
						local ent = entities[startIdx + r]
						buffer.writeu8(
							b,
							plane + r,
							bit32.band(
								buffer.readu8(ent.stateBuffer, srcOff)
									- buffer.readu8(ent.prevSentBuffer :: buffer, srcOff),
								0xFF
							)
						)
					end
				end
			else
				for byteIdx = 0, fSize - 1 do
					local plane = o + byteIdx * colCount
					local srcOff = fOff + byteIdx
					for r = 0, colCount - 1 do
						buffer.writeu8(b, plane + r, buffer.readu8(entities[startIdx + r].stateBuffer, srcOff))
					end
				end
			end
			return o + colCount * fSize
		end
	end

	if subDelta then
		if fSize == 1 then
			for r = 0, colCount - 1 do
				local ent = entities[startIdx + r]
				buffer.writeu8(
					b,
					o,
					bit32.band(
						buffer.readu8(ent.stateBuffer, fOff) - buffer.readu8(ent.prevSentBuffer :: buffer, fOff),
						0xFF
					)
				)
				o += 1
			end
			return o
		end
		for r = 0, colCount - 1 do
			local ent = entities[startIdx + r]
			local sb = ent.stateBuffer
			local pb = ent.prevSentBuffer :: buffer
			for byteIdx = 0, fSize - 1 do
				buffer.writeu8(
					b,
					o + byteIdx,
					bit32.band(buffer.readu8(sb, fOff + byteIdx) - buffer.readu8(pb, fOff + byteIdx), 0xFF)
				)
			end
			o += fSize
		end
		return o
	end

	if fSize == 1 then
		for r = 0, colCount - 1 do
			buffer.writeu8(b, o, buffer.readu8(entities[startIdx + r].stateBuffer, fOff))
			o += 1
		end
		return o
	end
	for r = 0, colCount - 1 do
		buffer.copy(b, o, entities[startIdx + r].stateBuffer, fOff, fSize)
		o += fSize
	end
	return o
end

local function writeKeyframeSlice(
	staging: Staging,
	def: ChannelDef,
	seq: number,
	entities: { EntityData },
	startIdx: number,
	endIdx: number,
	usePrevSent: boolean,
	transpose: boolean
)
	local count = endIdx - startIdx + 1
	local stateSize = def.compiled.fixedSize :: number
	local useTranspose = transpose and stateSize > 1 and count >= TRANSPOSE_MIN_ROWS
	local flags = if useTranspose then bit32.bor(KIND_KEYFRAME, FLAG_TRANSPOSED) else KIND_KEYFRAME

	local idBytes = measureEntityIds(entities, startIdx, endIdx)
	local cursor = staging.cursor
	ensureCapacity(staging, cursor + SECTION_HEADER_SIZE + idBytes + count * stateSize)
	local b = staging.buf
	local o = writeSectionHeader(b, cursor, def.id, flags, seq, count)
	o = writeEntityIds(b, o, entities, startIdx, endIdx)
	staging.cursor = writeKeyframeBytes(b, o, entities, startIdx, count, stateSize, usePrevSent, useTranspose)
end

local function writeKeyframeSection(
	staging: Staging,
	def: ChannelDef,
	seq: number,
	entities: { EntityData },
	startIdx: number,
	endIdx: number,
	usePrevSent: boolean,
	transpose: boolean
)
	local idx = startIdx
	while idx <= endIdx do
		local chunkEnd = idx + MAX_SECTION_COUNT - 1
		if chunkEnd > endIdx then
			chunkEnd = endIdx
		end
		writeKeyframeSlice(staging, def, seq, entities, idx, chunkEnd, usePrevSent, transpose)
		idx = chunkEnd + 1
	end
end

local function writeDeltaSlice(
	staging: Staging,
	def: ChannelDef,
	seq: number,
	entities: { EntityData },
	startIdx: number,
	endIdx: number,
	subDelta: boolean,
	transpose: boolean
)
	local count = endIdx - startIdx + 1
	local validMask = def.validFieldMask
	local fieldCount = def.fieldCount
	local fieldBits = def.fieldBits
	local fieldOffsets = def.fieldOffsets
	local fieldSizes = def.fieldSizes
	local maskBytes = def.maskBytes
	local bitmapBytes = (count + 7) // 8
	local allowTranspose = transpose and count >= TRANSPOSE_MIN_ROWS

	local presentMask = 0
	local coveredMask = validMask
	local idBytes = measureEntityIds(entities, startIdx, endIdx)
	for i = startIdx, endIdx do
		local m = bit32.band(entities[i].dirtyMask, validMask)
		presentMask = bit32.bor(presentMask, m)
		coveredMask = bit32.band(coveredMask, m)
	end

	-- Upper bound reserves full column bytes plus one bitmap per partial field; exact cursor wins on exit.
	local maxSize = SECTION_HEADER_SIZE + idBytes + maskBytes * 2
	for fi = 1, fieldCount do
		local bit = fieldBits[fi]
		if bit32.band(presentMask, bit) ~= 0 then
			maxSize += count * fieldSizes[fi]
			if bit32.band(coveredMask, bit) == 0 then
				maxSize += bitmapBytes
			end
		end
	end

	local headerStart = staging.cursor
	ensureCapacity(staging, headerStart + maxSize)
	local b = staging.buf
	local flags = if subDelta then bit32.bor(KIND_DELTA, FLAG_SUB_DELTA) else KIND_DELTA
	local didTranspose = false

	local o = writeSectionHeader(b, headerStart, def.id, flags, seq, count)
	o = writeEntityIds(b, o, entities, startIdx, endIdx)
	writeMask(b, o, presentMask, maskBytes)
	o += maskBytes
	writeMask(b, o, coveredMask, maskBytes)
	o += maskBytes

	for fi = 1, fieldCount do
		local bit = fieldBits[fi]
		if bit32.band(presentMask, bit) == 0 then
			continue
		end
		local fOff = fieldOffsets[fi]
		local fSize = fieldSizes[fi]
		if bit32.band(coveredMask, bit) ~= 0 then
			local colTrans = allowTranspose and fSize > 1
			if colTrans then
				didTranspose = true
			end
			o = writeColumnBytes(b, o, entities, startIdx, count, fOff, fSize, subDelta, colTrans)
		else
			local bmStart = o
			local colCount = 0
			local byteVal = 0
			local bitPos = 1
			local byteIdx = 0
			for idx = startIdx, endIdx do
				local ent = entities[idx]
				if bit32.band(ent.dirtyMask, bit) ~= 0 then
					byteVal += bitPos
					colCount += 1
					partialEntsScratch[colCount] = ent
				end
				bitPos *= 2
				if bitPos == 256 then
					buffer.writeu8(b, bmStart + byteIdx, byteVal)
					byteIdx += 1
					byteVal = 0
					bitPos = 1
				end
			end
			if bitPos ~= 1 then
				buffer.writeu8(b, bmStart + byteIdx, byteVal)
			end
			o = bmStart + bitmapBytes
			local colTrans = allowTranspose and fSize > 1 and colCount >= TRANSPOSE_MIN_ROWS
			if colTrans then
				didTranspose = true
			end
			o = writeColumnBytes(b, o, partialEntsScratch, 1, colCount, fOff, fSize, subDelta, colTrans)
		end
	end

	if didTranspose then
		buffer.writeu8(b, headerStart + 2, bit32.bor(flags, FLAG_TRANSPOSED))
	end
	staging.cursor = o
end

local function writeDeltaSection(
	staging: Staging,
	def: ChannelDef,
	seq: number,
	entities: { EntityData },
	startIdx: number,
	endIdx: number,
	subDelta: boolean,
	transpose: boolean
)
	local idx = startIdx
	while idx <= endIdx do
		local chunkEnd = idx + MAX_SECTION_COUNT - 1
		if chunkEnd > endIdx then
			chunkEnd = endIdx
		end
		writeDeltaSlice(staging, def, seq, entities, idx, chunkEnd, subDelta, transpose)
		idx = chunkEnd + 1
	end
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
	-- Clear scratch so disconnected Player refs cannot linger until the next dirty flush.
	table.clear(dirtyPlayersScratch)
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

local function queueUnreliableStaging(staging: Staging, targetPlayer: any?)
	local size = staging.cursor
	if size == 0 then
		return
	end
	local out = buffer.create(size)
	buffer.copy(out, 0, staging.buf, 0, size)
	staging.cursor = 0
	if targetPlayer == nil then
		table.insert(pendingUnrelBroadcasts, out)
	else
		local idx = #pendingUnrelTargetedPlayers + 1
		pendingUnrelTargetedPlayers[idx] = targetPlayer
		pendingUnrelTargetedPayloads[idx] = out
	end
end

-- MTU-sliced unreliable keyframes; always queues at least 1 entity per slice.
local function emitUnreliableKeyframes(
	staging: Staging,
	targetPlayer: any?,
	def: ChannelDef,
	seq: number,
	entities: { EntityData },
	count: number
)
	local stateSize = def.compiled.fixedSize :: number
	local startIdx = 1
	while startIdx <= count do
		local budget = UNRELIABLE_MTU - staging.cursor
		local minFirst = SECTION_HEADER_SIZE + varintSize(entities[startIdx].id) + stateSize
		if staging.cursor > 0 and minFirst > budget then
			queueUnreliableStaging(staging, targetPlayer)
			budget = UNRELIABLE_MTU
		end
		local size = SECTION_HEADER_SIZE + varintSize(entities[startIdx].id) + stateSize
		local endIdx = startIdx
		local prevId = entities[startIdx].id
		while endIdx < count do
			local nextId = entities[endIdx + 1].id
			local add = varintSize(nextId - prevId) + stateSize
			if size + add > budget then
				break
			end
			size += add
			prevId = nextId
			endIdx += 1
		end
		writeKeyframeSlice(staging, def, seq, entities, startIdx, endIdx, false, true)
		startIdx = endIdx + 1
	end
end

-- Exact MTU-sliced unreliable deltas; always queues at least 1 entity per slice.
local function emitUnreliableDeltas(
	staging: Staging,
	targetPlayer: any?,
	def: ChannelDef,
	seq: number,
	entities: { EntityData },
	count: number
)
	local fieldCount = def.fieldCount
	local fieldBits = def.fieldBits
	local fieldSizes = def.fieldSizes
	local maskBytes = def.maskBytes
	local validMask = def.validFieldMask
	local startIdx = 1
	while startIdx <= count do
		local firstId = entities[startIdx].id
		local firstMask = bit32.band(entities[startIdx].dirtyMask, validMask)
		local firstData = 0
		for fi = 1, fieldCount do
			if bit32.band(firstMask, fieldBits[fi]) ~= 0 then
				firstData += fieldSizes[fi]
			end
		end
		local minFirst = SECTION_HEADER_SIZE + maskBytes * 2 + varintSize(firstId) + firstData
		if staging.cursor > 0 and staging.cursor + minFirst > UNRELIABLE_MTU then
			queueUnreliableStaging(staging, targetPlayer)
		end
		local budget = UNRELIABLE_MTU - staging.cursor
		local idBytes = varintSize(firstId)
		local prevId = firstId
		for fi = 1, fieldCount do
			fieldCountsScratch[fi] = if bit32.band(firstMask, fieldBits[fi]) ~= 0 then 1 else 0
		end
		local endIdx = startIdx
		local sliceLen = 1
		while endIdx < count do
			local nextEnt = entities[endIdx + 1]
			local nextId = nextEnt.id
			local nextMask = bit32.band(nextEnt.dirtyMask, validMask)
			local nextIdBytes = idBytes + varintSize(nextId - prevId)
			local nextLen = sliceLen + 1
			local bmBytes = (nextLen + 7) // 8
			local candSize = SECTION_HEADER_SIZE + maskBytes * 2 + nextIdBytes
			for fi = 1, fieldCount do
				local fc = fieldCountsScratch[fi]
				if bit32.band(nextMask, fieldBits[fi]) ~= 0 then
					fc += 1
				end
				if fc > 0 then
					candSize += fc * fieldSizes[fi]
					if fc < nextLen then
						candSize += bmBytes
					end
				end
			end
			if candSize > budget then
				break
			end
			idBytes = nextIdBytes
			prevId = nextId
			sliceLen = nextLen
			for fi = 1, fieldCount do
				if bit32.band(nextMask, fieldBits[fi]) ~= 0 then
					fieldCountsScratch[fi] += 1
				end
			end
			endIdx += 1
		end
		writeDeltaSlice(staging, def, seq, entities, startIdx, endIdx, false, true)
		startIdx = endIdx + 1
	end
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

local function pushScopedPlayer(player: any)
	if not scopedDirtyPlayerSet[player] then
		scopedDirtyPlayerSet[player] = true
		table.insert(scopedDirtyPlayers, player)
	end
end

local function pushScopedDestroy(player: any, entityId: number)
	pushScopedPlayer(player)
	local list = scopedDestroyMap[player]
	if list == nil then
		list = {}
		scopedDestroyMap[player] = list
	end
	table.insert(list, entityId)
end

local function pushScopedEntity(map: { [any]: { EntityData } }, player: any, entityData: EntityData)
	pushScopedPlayer(player)
	local list = map[player]
	if list == nil then
		list = {}
		map[player] = list
	end
	table.insert(list, entityData)
end

local function clearScopedBuckets()
	for i = 1, #scopedDirtyPlayers do
		local p = scopedDirtyPlayers[i]
		scopedDirtyPlayerSet[p] = nil
		scopedDestroyMap[p] = nil
		scopedRelKfMap[p] = nil
		scopedUnrelKfMap[p] = nil
		scopedRelDeltaMap[p] = nil
		scopedUnrelDeltaMap[p] = nil
	end
	table.clear(scopedDirtyPlayers)
end

-- [ Atomic Pass-1 Validation & Pass-2 Decode ]

local function validateSection(b: buffer, offset: number, bufLen: number): (number?, ChannelDef?)
	if offset + SECTION_HEADER_SIZE > bufLen then
		return nil, nil
	end
	local channelId = buffer.readu8(b, offset + 1)
	local flags = buffer.readu8(b, offset + 2)
	local count = buffer.readu16(b, offset + 7)
	local def = channelRegistry[channelId]
	if not def or count == 0 then
		return nil, nil
	end
	if bit32.band(flags, FLAG_RESERVED_MASK) ~= 0 then
		return nil, nil
	end
	local kind = bit32.band(flags, KIND_MASK)
	if kind > KIND_DELTA then
		return nil, nil
	end
	if (kind ~= KIND_DELTA or def.unreliable) and bit32.band(flags, FLAG_SUB_DELTA) ~= 0 then
		return nil, nil
	end
	if kind == KIND_DESTROY and bit32.band(flags, FLAG_TRANSPOSED) ~= 0 then
		return nil, nil
	end

	local o = offset + SECTION_HEADER_SIZE
	local firstId, nextO = readVarintChecked(b, o, bufLen)
	if firstId == nil then
		return nil, nil
	end
	o = nextO
	local prevId = firstId
	for _ = 2, count do
		local delta
		delta, nextO = readVarintChecked(b, o, bufLen)
		if delta == nil or delta == 0 then
			return nil, nil
		end
		local nextId = prevId + delta
		if nextId > 0xFFFFFFFF then
			return nil, nil
		end
		prevId = nextId
		o = nextO
	end

	if kind == KIND_DESTROY then
		return o, def
	elseif kind == KIND_KEYFRAME then
		local dataBytes = count * (def.compiled.fixedSize :: number)
		if o + dataBytes > bufLen then
			return nil, nil
		end
		return o + dataBytes, def
	end

	-- KIND_DELTA validation: masks, canonical bitmaps, non-empty columns, non-empty rows, exact byte bounds.
	local maskBytes = def.maskBytes
	if o + maskBytes * 2 > bufLen then
		return nil, nil
	end
	local presentMask = readMask(b, o, maskBytes)
	o += maskBytes
	local coveredMask = readMask(b, o, maskBytes)
	o += maskBytes
	if presentMask == 0 or bit32.band(presentMask, def.validFieldMask) ~= presentMask then
		return nil, nil
	end
	if bit32.band(coveredMask, presentMask) ~= coveredMask then
		return nil, nil
	end

	local needRowCheck = coveredMask == 0
	local bitmapBytes = (count + 7) // 8
	local tailBits = count % 8
	local lastMask = if tailBits == 0 then 0xFF else (bit32.lshift(1, tailBits) - 1)
	if needRowCheck then
		ensureValidateRowMask(bitmapBytes)
		buffer.fill(validateRowMask, 0, 0, bitmapBytes)
	end

	local fieldBits = def.fieldBits
	local fieldSizes = def.fieldSizes
	for fi = 1, def.fieldCount do
		local bit = fieldBits[fi]
		if bit32.band(presentMask, bit) == 0 then
			continue
		end
		local colCount = count
		if bit32.band(coveredMask, bit) == 0 then
			if o + bitmapBytes > bufLen then
				return nil, nil
			end
			if tailBits ~= 0 and buffer.readu8(b, o + bitmapBytes - 1) > lastMask then
				return nil, nil
			end
			colCount = 0
			for bi = 0, bitmapBytes - 1 do
				local bm = buffer.readu8(b, o + bi)
				colCount += POPCOUNT[bm + 1]
				if needRowCheck then
					buffer.writeu8(validateRowMask, bi, bit32.bor(buffer.readu8(validateRowMask, bi), bm))
				end
			end
			if colCount == 0 or colCount == count then
				return nil, nil
			end
			o += bitmapBytes
		end
		local colBytes = colCount * fieldSizes[fi]
		if o + colBytes > bufLen then
			return nil, nil
		end
		o += colBytes
	end

	if needRowCheck then
		for bi = 0, bitmapBytes - 2 do
			if buffer.readu8(validateRowMask, bi) ~= 0xFF then
				return nil, nil
			end
		end
		if buffer.readu8(validateRowMask, bitmapBytes - 1) ~= lastMask then
			return nil, nil
		end
	end

	return o, def
end

local function applyColumnDense(
	b: buffer,
	srcBase: number,
	count: number,
	bufs: { buffer? },
	fOff: number,
	fSize: number,
	subDelta: boolean,
	useTranspose: boolean
)
	if useTranspose and fSize > 1 and count >= TRANSPOSE_MIN_ROWS then
		if fSize == 6 then
			local p0, p1, p2, p3, p4, p5 =
				srcBase,
				srcBase + count,
				srcBase + count * 2,
				srcBase + count * 3,
				srcBase + count * 4,
				srcBase + count * 5
			if subDelta then
				for r = 1, count do
					local dst = bufs[r] :: buffer
					local k = r - 1
					buffer.writeu8(dst, fOff, bit32.band(buffer.readu8(dst, fOff) + buffer.readu8(b, p0 + k), 0xFF))
					buffer.writeu8(
						dst,
						fOff + 1,
						bit32.band(buffer.readu8(dst, fOff + 1) + buffer.readu8(b, p1 + k), 0xFF)
					)
					buffer.writeu8(
						dst,
						fOff + 2,
						bit32.band(buffer.readu8(dst, fOff + 2) + buffer.readu8(b, p2 + k), 0xFF)
					)
					buffer.writeu8(
						dst,
						fOff + 3,
						bit32.band(buffer.readu8(dst, fOff + 3) + buffer.readu8(b, p3 + k), 0xFF)
					)
					buffer.writeu8(
						dst,
						fOff + 4,
						bit32.band(buffer.readu8(dst, fOff + 4) + buffer.readu8(b, p4 + k), 0xFF)
					)
					buffer.writeu8(
						dst,
						fOff + 5,
						bit32.band(buffer.readu8(dst, fOff + 5) + buffer.readu8(b, p5 + k), 0xFF)
					)
				end
			else
				for r = 1, count do
					local dst = bufs[r] :: buffer
					local k = r - 1
					buffer.writeu8(dst, fOff, buffer.readu8(b, p0 + k))
					buffer.writeu8(dst, fOff + 1, buffer.readu8(b, p1 + k))
					buffer.writeu8(dst, fOff + 2, buffer.readu8(b, p2 + k))
					buffer.writeu8(dst, fOff + 3, buffer.readu8(b, p3 + k))
					buffer.writeu8(dst, fOff + 4, buffer.readu8(b, p4 + k))
					buffer.writeu8(dst, fOff + 5, buffer.readu8(b, p5 + k))
				end
			end
		elseif fSize == 2 then
			local p0, p1 = srcBase, srcBase + count
			if subDelta then
				for r = 1, count do
					local dst = bufs[r] :: buffer
					local k = r - 1
					buffer.writeu8(dst, fOff, bit32.band(buffer.readu8(dst, fOff) + buffer.readu8(b, p0 + k), 0xFF))
					buffer.writeu8(
						dst,
						fOff + 1,
						bit32.band(buffer.readu8(dst, fOff + 1) + buffer.readu8(b, p1 + k), 0xFF)
					)
				end
			else
				for r = 1, count do
					local dst = bufs[r] :: buffer
					local k = r - 1
					buffer.writeu8(dst, fOff, buffer.readu8(b, p0 + k))
					buffer.writeu8(dst, fOff + 1, buffer.readu8(b, p1 + k))
				end
			end
		elseif fSize == 4 then
			local p0, p1, p2, p3 = srcBase, srcBase + count, srcBase + count * 2, srcBase + count * 3
			if subDelta then
				for r = 1, count do
					local dst = bufs[r] :: buffer
					local k = r - 1
					buffer.writeu8(dst, fOff, bit32.band(buffer.readu8(dst, fOff) + buffer.readu8(b, p0 + k), 0xFF))
					buffer.writeu8(
						dst,
						fOff + 1,
						bit32.band(buffer.readu8(dst, fOff + 1) + buffer.readu8(b, p1 + k), 0xFF)
					)
					buffer.writeu8(
						dst,
						fOff + 2,
						bit32.band(buffer.readu8(dst, fOff + 2) + buffer.readu8(b, p2 + k), 0xFF)
					)
					buffer.writeu8(
						dst,
						fOff + 3,
						bit32.band(buffer.readu8(dst, fOff + 3) + buffer.readu8(b, p3 + k), 0xFF)
					)
				end
			else
				for r = 1, count do
					local dst = bufs[r] :: buffer
					local k = r - 1
					buffer.writeu8(dst, fOff, buffer.readu8(b, p0 + k))
					buffer.writeu8(dst, fOff + 1, buffer.readu8(b, p1 + k))
					buffer.writeu8(dst, fOff + 2, buffer.readu8(b, p2 + k))
					buffer.writeu8(dst, fOff + 3, buffer.readu8(b, p3 + k))
				end
			end
		else
			if subDelta then
				for byteIdx = 0, fSize - 1 do
					local plane = srcBase + byteIdx * count
					local dstOff = fOff + byteIdx
					for r = 1, count do
						local dst = bufs[r] :: buffer
						buffer.writeu8(
							dst,
							dstOff,
							bit32.band(buffer.readu8(dst, dstOff) + buffer.readu8(b, plane + r - 1), 0xFF)
						)
					end
				end
			else
				for byteIdx = 0, fSize - 1 do
					local plane = srcBase + byteIdx * count
					local dstOff = fOff + byteIdx
					for r = 1, count do
						buffer.writeu8(bufs[r] :: buffer, dstOff, buffer.readu8(b, plane + r - 1))
					end
				end
			end
		end
		return
	end

	if subDelta then
		if fSize == 1 then
			for r = 1, count do
				local dst = bufs[r] :: buffer
				buffer.writeu8(
					dst,
					fOff,
					bit32.band(buffer.readu8(dst, fOff) + buffer.readu8(b, srcBase + r - 1), 0xFF)
				)
			end
		else
			for r = 1, count do
				local dst = bufs[r] :: buffer
				local rowSrc = srcBase + (r - 1) * fSize
				for byteIdx = 0, fSize - 1 do
					buffer.writeu8(
						dst,
						fOff + byteIdx,
						bit32.band(buffer.readu8(dst, fOff + byteIdx) + buffer.readu8(b, rowSrc + byteIdx), 0xFF)
					)
				end
			end
		end
		return
	end

	if fSize == 1 then
		for r = 1, count do
			buffer.writeu8(bufs[r] :: buffer, fOff, buffer.readu8(b, srcBase + r - 1))
		end
	else
		for r = 1, count do
			buffer.copy(bufs[r] :: buffer, fOff, b, srcBase + (r - 1) * fSize, fSize)
		end
	end
end

local function applyColumnSparse(
	b: buffer,
	srcBase: number,
	bmStart: number,
	count: number,
	colCount: number,
	accepts: { boolean },
	bufs: { buffer? },
	fOff: number,
	fSize: number,
	subDelta: boolean,
	useTranspose: boolean
)
	local colTrans = useTranspose and fSize > 1 and colCount >= TRANSPOSE_MIN_ROWS
	local colRow = 0
	local bmByte = 0
	local bitMask = 1
	for r = 1, count do
		local present = true
		if bmStart >= 0 then
			if bitMask == 1 then
				bmByte = buffer.readu8(b, bmStart + ((r - 1) // 8))
			end
			present = bit32.band(bmByte, bitMask) ~= 0
			bitMask = if bitMask == 128 then 1 else bitMask * 2
		end
		if not present then
			continue
		end
		colRow += 1
		if not accepts[r] then
			continue
		end
		local dst = bufs[r] :: buffer
		if colTrans then
			local r0 = colRow - 1
			if subDelta then
				for byteIdx = 0, fSize - 1 do
					buffer.writeu8(
						dst,
						fOff + byteIdx,
						bit32.band(
							buffer.readu8(dst, fOff + byteIdx) + buffer.readu8(b, srcBase + byteIdx * colCount + r0),
							0xFF
						)
					)
				end
			else
				for byteIdx = 0, fSize - 1 do
					buffer.writeu8(dst, fOff + byteIdx, buffer.readu8(b, srcBase + byteIdx * colCount + r0))
				end
			end
		else
			local rowSrc = srcBase + (colRow - 1) * fSize
			if subDelta then
				for byteIdx = 0, fSize - 1 do
					buffer.writeu8(
						dst,
						fOff + byteIdx,
						bit32.band(buffer.readu8(dst, fOff + byteIdx) + buffer.readu8(b, rowSrc + byteIdx), 0xFF)
					)
				end
			elseif fSize == 1 then
				buffer.writeu8(dst, fOff, buffer.readu8(b, rowSrc))
			else
				buffer.copy(dst, fOff, b, rowSrc, fSize)
			end
		end
	end
end

local function decodeUnsafeState(def: ChannelDef, clientBuf: buffer, stateSize: number): { [string]: any }
	local tableDecoder = def.tableDecoder
	if tableDecoder ~= nil then
		local decoded = tableDecoder(clientBuf, 0, stateSize)
		if decoded ~= nil then
			return decoded
		end
	end
	local state = {}
	for _, field in def.compiled.fields do
		state[field.name] = field.type.read(clientBuf, field.offset)
	end
	return state
end

local function decodeEntityState(def: ChannelDef, clientBuf: buffer, stateSize: number): { [string]: any }?
	if def.compiled.decodeSafe then
		return decodeUnsafeState(def, clientBuf, stateSize)
	end
	local ok, result = pcall(decodeUnsafeState, def, clientBuf, stateSize)
	if not ok then
		warn(def.errorPrefix .. tostring(result))
		return nil
	end
	return result
end

local function applySection(b: buffer, offset: number): number
	local channelId = buffer.readu8(b, offset + 1)
	local flags = buffer.readu8(b, offset + 2)
	local batchSeq = buffer.readu32(b, offset + 3)
	local count = buffer.readu16(b, offset + 7)
	local def = channelRegistry[channelId] :: ChannelDef
	local kind = bit32.band(flags, KIND_MASK)
	local subDelta = bit32.band(flags, FLAG_SUB_DELTA) ~= 0
	local useTranspose = bit32.band(flags, FLAG_TRANSPOSED) ~= 0
	local o = offset + SECTION_HEADER_SIZE

	local ids: { number }
	local accepts: { boolean }
	local bufs: { buffer? }
	local fBaseOffs: { number }
	local bmOffs: { number }
	local colCounts: { number }
	if applyingDepth == 1 then
		ids = decodeIdsScratch
		accepts = decodeAcceptScratch
		bufs = decodeBufsScratch
		fBaseOffs = decodeFieldOffsScratch
		bmOffs = decodeBitmapOffsScratch
		colCounts = decodeColCountsScratch
	else
		ids = table.create(count, 0)
		accepts = table.create(count, false)
		bufs = table.create(count) :: { buffer? }
		fBaseOffs = table.create(def.fieldCount, 0)
		bmOffs = table.create(def.fieldCount, 0)
		colCounts = table.create(def.fieldCount, 0)
	end

	local prevId = 0
	for r = 1, count do
		local delta = 0
		local shift = 0
		while true do
			local byte = buffer.readu8(b, o)
			o += 1
			delta = bit32.bor(delta, bit32.lshift(bit32.band(byte, 0x7F), shift))
			if byte < 0x80 then
				break
			end
			shift += 7
		end
		prevId = if r == 1 then delta else prevId + delta
		ids[r] = prevId
	end

	if kind == KIND_DESTROY then
		local clientSeq = def.clientSeq
		local clientState = def.clientState
		local remSubs = def.removalSubscribers
		for r = 1, count do
			local entityId = ids[r]
			local lastSeq = clientSeq[entityId]
			if lastSeq ~= nil and not isNewerSeq32(batchSeq, lastSeq) then
				continue
			end
			if def.unreliable then
				clientSeq[entityId] = batchSeq
				recordClientTombstoneSeq(def, entityId)
			else
				clientSeq[entityId] = nil
				def.clientTombSlot[entityId] = nil
			end
			if clientState[entityId] ~= nil then
				clientState[entityId] = nil
				if #remSubs > 0 then
					CoreConnection.dispatch(remSubs, def.removalDispatchState, def.removalErrorPrefix, entityId)
				end
			end
		end
		return o
	end

	local stateSize = def.compiled.fixedSize :: number
	local clientSeq = def.clientSeq
	local clientState = def.clientState
	local subs = def.subscribers

	if kind == KIND_KEYFRAME then
		local dataStart = o
		local kfTranspose = useTranspose and stateSize > 1 and count >= TRANSPOSE_MIN_ROWS
		for r = 1, count do
			local entityId = ids[r]
			local lastSeq = clientSeq[entityId]
			if lastSeq ~= nil and not isNewerSeq32(batchSeq, lastSeq) then
				continue
			end
			local clientBuf = clientState[entityId]
			if not clientBuf then
				clientBuf = buffer.create(stateSize)
				clientState[entityId] = clientBuf
			end
			if kfTranspose then
				local r0 = r - 1
				for byteIdx = 0, stateSize - 1 do
					buffer.writeu8(clientBuf, byteIdx, buffer.readu8(b, dataStart + byteIdx * count + r0))
				end
			else
				buffer.copy(clientBuf, 0, b, dataStart + (r - 1) * stateSize, stateSize)
			end
			clientSeq[entityId] = batchSeq
			def.clientTombSlot[entityId] = nil
			if #subs > 0 then
				local state = decodeEntityState(def, clientBuf, stateSize)
				if state ~= nil then
					CoreConnection.dispatch2(subs, def, def.errorPrefix, entityId, state)
				end
			end
		end
		return dataStart + count * stateSize
	end

	local maskBytes = def.maskBytes
	local presentMask = readMask(b, o, maskBytes)
	o += maskBytes
	local coveredMask = readMask(b, o, maskBytes)
	o += maskBytes

	local fieldCount = def.fieldCount
	local fieldBits = def.fieldBits
	local fieldOffsets = def.fieldOffsets
	local fieldSizes = def.fieldSizes
	local bitmapBytes = (count + 7) // 8

	for fi = 1, fieldCount do
		local bit = fieldBits[fi]
		if bit32.band(presentMask, bit) == 0 then
			fBaseOffs[fi] = -1
			bmOffs[fi] = -1
			colCounts[fi] = 0
			continue
		end
		if bit32.band(coveredMask, bit) ~= 0 then
			bmOffs[fi] = -1
			colCounts[fi] = count
			fBaseOffs[fi] = o
			o += count * fieldSizes[fi]
		else
			local bmStart = o
			bmOffs[fi] = bmStart
			local cc = 0
			for bi = 0, bitmapBytes - 1 do
				cc += POPCOUNT[buffer.readu8(b, bmStart + bi) + 1]
			end
			colCounts[fi] = cc
			o += bitmapBytes
			fBaseOffs[fi] = o
			o += cc * fieldSizes[fi]
		end
	end
	local sectionEnd = o

	local acceptedCount = 0
	for r = 1, count do
		local entityId = ids[r]
		local clientBuf = clientState[entityId]
		local lastSeq = clientSeq[entityId]
		local ok = clientBuf ~= nil and (lastSeq == nil or isNewerSeq32(batchSeq, lastSeq))
		accepts[r] = ok
		bufs[r] = if ok then clientBuf else nil
		if ok then
			acceptedCount += 1
		end
	end
	if acceptedCount == 0 then
		return sectionEnd
	end

	local allAccepted = acceptedCount == count
	for fi = 1, fieldCount do
		local srcBase = fBaseOffs[fi]
		if srcBase < 0 then
			continue
		end
		local fOff = fieldOffsets[fi]
		local fSize = fieldSizes[fi]
		local bmStart = bmOffs[fi]
		if bmStart < 0 and allAccepted then
			applyColumnDense(b, srcBase, count, bufs, fOff, fSize, subDelta, useTranspose)
		else
			applyColumnSparse(
				b,
				srcBase,
				bmStart,
				count,
				colCounts[fi],
				accepts,
				bufs,
				fOff,
				fSize,
				subDelta,
				useTranspose
			)
		end
	end

	-- Commit clientSeq for all accepted rows before dispatching subscribers so re-entrant updates cannot double-apply or regress seq.
	for r = 1, count do
		if accepts[r] then
			clientSeq[ids[r]] = batchSeq
		end
	end

	if #subs > 0 then
		for r = 1, count do
			if accepts[r] then
				local entityId = ids[r]
				local targetBuf = bufs[r]
				if clientState[entityId] == targetBuf and targetBuf ~= nil then
					local state = decodeEntityState(def, targetBuf, stateSize)
					if state ~= nil then
						CoreConnection.dispatch2(subs, def, def.errorPrefix, entityId, state)
					end
				end
			end
		end
	end

	return sectionEnd
end

local function applyLegacyRecord(b: buffer, offset: number): number
	local channelId = buffer.readu8(b, offset)
	local entityId = buffer.readu32(b, offset + 1)
	local seq = buffer.readu16(b, offset + 5)
	local mask = buffer.readu32(b, offset + 7)
	offset += LEGACY_HEADER_SIZE

	local def = channelRegistry[channelId] :: ChannelDef
	local lastSeq = def.clientSeq[entityId]
	-- Drop legacy u16 records once a u32 section seq exceeds 16 bits so seq cannot regress.
	local legacyAllowed = lastSeq == nil or (lastSeq <= 0xFFFF and isNewerSeq16(seq, lastSeq))

	if mask == DESTROY_MASK then
		if not legacyAllowed then
			return offset
		end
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
		return offset
	end

	local stateSize = def.compiled.fixedSize :: number
	if mask == FULL_MASK then
		if not legacyAllowed then
			return offset + stateSize
		end
		local clientBuf = def.clientState[entityId]
		if not clientBuf then
			clientBuf = buffer.create(stateSize)
			def.clientState[entityId] = clientBuf
		end
		buffer.copy(clientBuf, 0, b, offset, stateSize)
		def.clientSeq[entityId] = seq
		def.clientTombSlot[entityId] = nil
		if #def.subscribers > 0 then
			local state = decodeEntityState(def, clientBuf, stateSize)
			if state ~= nil then
				CoreConnection.dispatch2(def.subscribers, def, def.errorPrefix, entityId, state)
			end
		end
		return offset + stateSize
	end

	local clientBuf = def.clientState[entityId]
	if not clientBuf or not legacyAllowed then
		local fieldBits = def.fieldBits
		for i = 1, def.fieldCount do
			if bit32.band(mask, fieldBits[i]) ~= 0 then
				offset += def.fieldSizes[i]
			end
		end
		return offset
	end
	local fieldBits = def.fieldBits
	for i = 1, def.fieldCount do
		if bit32.band(mask, fieldBits[i]) ~= 0 then
			local fieldSize = def.fieldSizes[i]
			buffer.copy(clientBuf, def.fieldOffsets[i], b, offset, fieldSize)
			offset += fieldSize
		end
	end
	def.clientSeq[entityId] = seq
	if #def.subscribers > 0 then
		local state = decodeEntityState(def, clientBuf, stateSize)
		if state ~= nil then
			CoreConnection.dispatch2(def.subscribers, def, def.errorPrefix, entityId, state)
		end
	end
	return offset
end

local function applyValidatedBatch(b: buffer, bufLen: number)
	local offset = 0
	while offset < bufLen do
		if buffer.readu8(b, offset) == SECTION_TAG then
			offset = applySection(b, offset)
		else
			offset = applyLegacyRecord(b, offset)
		end
	end
end

function Channel._applyUpdate(b: buffer)
	local bufLen = buffer.len(b)
	if bufLen == 0 then
		return
	end

	-- Pass 1 validates every section and legacy record before touching clientState or firing callbacks.
	local offset = 0
	while offset < bufLen do
		local first = buffer.readu8(b, offset)
		if first == SECTION_TAG then
			local nextOffset = validateSection(b, offset, bufLen)
			if nextOffset == nil then
				return
			end
			offset = nextOffset
		else
			if offset + LEGACY_HEADER_SIZE > bufLen then
				return
			end
			local mask = buffer.readu32(b, offset + 7)
			local def = channelRegistry[first]
			if not def then
				return
			end
			if mask == DESTROY_MASK then
				offset += LEGACY_HEADER_SIZE
			elseif mask == FULL_MASK then
				local stateSize = def.compiled.fixedSize :: number
				if offset + LEGACY_HEADER_SIZE + stateSize > bufLen then
					return
				end
				offset += LEGACY_HEADER_SIZE + stateSize
			else
				if bit32.band(mask, def.validFieldMask) ~= mask then
					return
				end
				local fieldBits = def.fieldBits
				local payloadSize = 0
				for i = 1, def.fieldCount do
					if bit32.band(mask, fieldBits[i]) ~= 0 then
						payloadSize += def.fieldSizes[i]
					end
				end
				if offset + LEGACY_HEADER_SIZE + payloadSize > bufLen then
					return
				end
				offset += LEGACY_HEADER_SIZE + payloadSize
			end
		end
	end

	applyingDepth += 1
	local ok, err = pcall(applyValidatedBatch, b, bufLen)
	applyingDepth -= 1
	if applyingDepth == 0 then
		table.clear(decodeBufsScratch)
	end
	if not ok then
		error(err, 0)
	end
end

-- [ Server Flush ]

local function reconcileScopedEntity(entityData: EntityData, isUnreliable: boolean, isResyncFrame: boolean)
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
	local destroyedGlobal = false

	if entityData.globalSynced then
		local known = collectKnownConnectedPlayers()
		if #known > 0 then
			local targetViewers: { [any]: boolean } = viewers or {}
			for i = 1, #known do
				local p = known[i]
				if isInDesired(kind, groupMembers, audiencePlayer, p) then
					targetViewers[p] = true
				else
					pushScopedDestroy(p, entityData.id)
					targetViewers[p] = nil
				end
			end
			viewers = targetViewers
			entityData.globalSynced = false
		else
			table.insert(destroyIdsScratch, entityData.id)
			table.insert(globalToScopedScratch, entityData)
			destroyedGlobal = true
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
	local emittedReliable = false

	for i = 1, #leavingScratch do
		local p = leavingScratch[i]
		pushScopedDestroy(p, entityData.id)
		viewerSet[p] = nil
	end

	for i = 1, #enteringScratch do
		local p = enteringScratch[i]
		pushScopedEntity(scopedRelKfMap, p, entityData)
		viewerSet[p] = true
		emittedReliable = true
	end

	if shouldUpdateStaying then
		if isResyncFrame or mask == FULL_MASK or (not isUnreliable and entityData.prevSentBuffer == nil) then
			local useUnreliable = isUnreliable and not entityData.forceReliableKeyframe
			local targetMap = if useUnreliable then scopedUnrelKfMap else scopedRelKfMap
			for i = 1, #stayingScratch do
				pushScopedEntity(targetMap, stayingScratch[i], entityData)
			end
			if not useUnreliable then
				emittedReliable = true
			end
		else
			local targetMap = if isUnreliable then scopedUnrelDeltaMap else scopedRelDeltaMap
			for i = 1, #stayingScratch do
				pushScopedEntity(targetMap, stayingScratch[i], entityData)
			end
			if not isUnreliable then
				emittedReliable = true
			end
		end
	end

	if not isUnreliable and (emittedReliable or destroyedGlobal) then
		table.insert(reliableSyncScratch, entityData)
	end

	entityData.viewers = viewerSet
	entityData.needsReconcile = false
	entityData.synced = next(viewerSet) ~= nil
	if groupVersion ~= nil then
		entityData.lastGroupVersion = groupVersion
	end
	table.clear(leavingScratch)
	table.clear(enteringScratch)
	table.clear(stayingScratch)
end

local function flushGlobalEntity(entityData: EntityData, isUnreliable: boolean, isResyncFrame: boolean)
	local mask = entityData.dirtyMask
	if mask == 0 and not isResyncFrame then
		return
	end
	if isResyncFrame or mask == FULL_MASK or (not isUnreliable and entityData.prevSentBuffer == nil) then
		local useUnreliable = isUnreliable and not entityData.forceReliableKeyframe
		if useUnreliable then
			table.insert(unrelKeyframesScratch, entityData)
		else
			table.insert(relKeyframesScratch, entityData)
		end
		entityData.synced = true
		entityData.globalSynced = true
		entityData.forceReliableKeyframe = false
		entityData.viewers = nil
		entityData.needsReconcile = false
	else
		table.insert(deltasScratch, entityData)
	end
end

local function clearPendingDirtyList(def: ChannelDef)
	local dirty = def.dirtyList
	for i = 1, #dirty do
		dirty[i].inDirtyList = false
	end
	table.clear(dirty)
end

local function clearPendingFlushState()
	reliableStaging.cursor = 0
	unreliableStaging.cursor = 0
	table.clear(destroyIdsScratch)
	table.clear(relKeyframesScratch)
	table.clear(unrelKeyframesScratch)
	table.clear(deltasScratch)
	table.clear(reliableSyncScratch)
	table.clear(partialEntsScratch)
	table.clear(leavingScratch)
	table.clear(enteringScratch)
	table.clear(stayingScratch)
	table.clear(pendingUnrelBroadcasts)
	table.clear(pendingUnrelTargetedPlayers)
	table.clear(pendingUnrelTargetedPayloads)
	table.clear(pendingGlobalRelSyncDefs)
	table.clear(pendingGlobalRelSyncEnts)
	table.clear(pendingScopedRelSyncDefs)
	table.clear(pendingScopedRelSyncEnts)
	table.clear(pendingGlobalDestroyDefs)
	table.clear(pendingGlobalDestroyIds)
	table.clear(globalToScopedScratch)
	table.clear(pendingGlobalToScopedDefs)
	table.clear(pendingGlobalToScopedEnts)
	clearScopedBuckets()
end

local function commitRelSyncList(defs: { ChannelDef }, ents: { EntityData })
	for i = 1, #defs do
		local def = defs[i]
		if not def.unreliable then
			syncPrevSent(def, ents[i])
		end
	end
end

local function restoreGlobalRelState()
	for i = 1, #pendingGlobalRelSyncDefs do
		local def = pendingGlobalRelSyncDefs[i]
		local ent = pendingGlobalRelSyncEnts[i]
		if ent.alive and ent.audienceKind == "global" then
			ent.dirtyMask = FULL_MASK
			if def.unreliable then
				ent.forceReliableKeyframe = true
			end
			markDirtyEntity(def, ent)
		end
	end
	for i = 1, #pendingGlobalDestroyDefs do
		local def = pendingGlobalDestroyDefs[i]
		local id = pendingGlobalDestroyIds[i]
		if def.entities[id] == nil and not def.pendingDestroys[id] then
			def.pendingDestroys[id] = true
			def.pendingDestroyCount += 1
		end
	end
	for i = 1, #pendingGlobalToScopedDefs do
		local def = pendingGlobalToScopedDefs[i]
		local ent = pendingGlobalToScopedEnts[i]
		if ent.alive then
			ent.globalSynced = true
			ent.viewers = nil
			ent.needsReconcile = true
			ent.dirtyMask = FULL_MASK
			if def.unreliable then
				ent.forceReliableKeyframe = true
			end
			markDirtyEntity(def, ent)
		end
	end
end

local function drainTargetedAndCleanup(
	hasTargetedSend: boolean,
	emitReliableToClient: (player: any, payload: buffer) -> (),
	emitUnreliableToClient: (player: any, payload: buffer) -> ()
)
	if hasTargetedSend then
		if #dirtyReliablePlayers > 0 then
			flushDirtyPlayers(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, emitReliableToClient)
		end
		commitRelSyncList(pendingScopedRelSyncDefs, pendingScopedRelSyncEnts)
		for i = 1, #pendingUnrelTargetedPlayers do
			safeEmitTargeted(emitUnreliableToClient, pendingUnrelTargetedPlayers[i], pendingUnrelTargetedPayloads[i])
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
	clearPendingFlushState()
	flushing = false
end

local function emitGlobalDestroysAndEntities(def: ChannelDef, isUnreliable: boolean, seq: number): number
	local dCount = #destroyIdsScratch
	local rkfCount = #relKeyframesScratch
	local ukfCount = #unrelKeyframesScratch
	local delCount = #deltasScratch
	if dCount == 0 and rkfCount == 0 and ukfCount == 0 and delCount == 0 then
		return seq
	end
	if seq == -1 then
		seq = nextChannelSeq(def)
	end

	if dCount > 0 then
		sortIdsAsc(destroyIdsScratch, dCount)
		writeDestroySection(reliableStaging, def.id, seq, destroyIdsScratch, 1, dCount)
		for i = 1, dCount do
			local idx = #pendingGlobalDestroyDefs + 1
			pendingGlobalDestroyDefs[idx] = def
			pendingGlobalDestroyIds[idx] = destroyIdsScratch[i]
		end
	end
	if rkfCount > 0 then
		sortEntitiesById(relKeyframesScratch, rkfCount)
		writeKeyframeSection(
			reliableStaging,
			def,
			seq,
			relKeyframesScratch,
			1,
			rkfCount,
			false,
			rkfCount >= TRANSPOSE_MIN_ROWS
		)
		for i = 1, rkfCount do
			local idx = #pendingGlobalRelSyncDefs + 1
			pendingGlobalRelSyncDefs[idx] = def
			pendingGlobalRelSyncEnts[idx] = relKeyframesScratch[i]
		end
	end
	if ukfCount > 0 then
		sortEntitiesById(unrelKeyframesScratch, ukfCount)
		emitUnreliableKeyframes(unreliableStaging, nil, def, seq, unrelKeyframesScratch, ukfCount)
	end
	if delCount > 0 then
		sortEntitiesById(deltasScratch, delCount)
		if isUnreliable then
			emitUnreliableDeltas(unreliableStaging, nil, def, seq, deltasScratch, delCount)
		else
			writeDeltaSection(
				reliableStaging,
				def,
				seq,
				deltasScratch,
				1,
				delCount,
				true,
				delCount >= TRANSPOSE_MIN_ROWS
			)
			for i = 1, delCount do
				local idx = #pendingGlobalRelSyncDefs + 1
				pendingGlobalRelSyncDefs[idx] = def
				pendingGlobalRelSyncEnts[idx] = deltasScratch[i]
			end
		end
	end
	return seq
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
	clearPendingFlushState()
	local now = os.clock()

	for _, def in channelRegistry do
		table.clear(destroyIdsScratch)
		table.clear(relKeyframesScratch)
		table.clear(unrelKeyframesScratch)
		table.clear(deltasScratch)
		table.clear(reliableSyncScratch)
		table.clear(globalToScopedScratch)
		clearScopedBuckets()
		local seq = -1

		if def.pendingDestroyCount > 0 then
			for entityId in def.pendingDestroys do
				table.insert(destroyIdsScratch, entityId)
			end
			table.clear(def.pendingDestroys)
			def.pendingDestroyCount = 0
		end

		if def.pendingScopedDestroyCount > 0 then
			if not hasTargetedSend then
				if not mountedState.warnedMissingTargeted then
					mountedState.warnedMissingTargeted = true
					warn(MISSING_TARGETED_WARN)
				end
			else
				for entityId, viewers in def.pendingScopedDestroys do
					for player in viewers do
						if isConnectedPlayer(player) then
							pushScopedDestroy(player, entityId)
						end
					end
				end
				table.clear(def.pendingScopedDestroys)
				def.pendingScopedDestroyCount = 0
			end
		end

		local isUnreliable = def.unreliable == true
		local isResyncFrame = (now - def.lastResync) >= def.resyncInterval

		if def.scopedCount == 0 and not isResyncFrame then
			local dirty = def.dirtyList
			local dirtyCount = #dirty
			for i = 1, dirtyCount do
				local entityData = dirty[i]
				entityData.inDirtyList = false
				if not entityData.alive then
					continue
				end
				flushGlobalEntity(entityData, isUnreliable, false)
			end
			table.clear(dirty)
		elseif def.scopedCount == 0 then
			clearPendingDirtyList(def)
			for _, entityData in def.entities do
				if entityData.alive then
					flushGlobalEntity(entityData, isUnreliable, true)
				end
			end
		else
			clearPendingDirtyList(def)
			for _, entityData in def.entities do
				if not entityData.alive then
					continue
				end
				if entityData.audienceKind == "global" then
					flushGlobalEntity(entityData, isUnreliable, isResyncFrame)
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
				reconcileScopedEntity(entityData, isUnreliable, isResyncFrame)
			end
		end

		seq = emitGlobalDestroysAndEntities(def, isUnreliable, seq)
		for i = 1, #globalToScopedScratch do
			local idx = #pendingGlobalToScopedDefs + 1
			pendingGlobalToScopedDefs[idx] = def
			pendingGlobalToScopedEnts[idx] = globalToScopedScratch[i]
		end
		table.clear(globalToScopedScratch)

		if #scopedDirtyPlayers > 0 then
			-- Allocate a fresh seq after any global destroy so targeted keyframes on #known==0 carry a higher batchSeq.
			if seq == -1 or #destroyIdsScratch > 0 then
				seq = nextChannelSeq(def)
			end
			for i = 1, #scopedDirtyPlayers do
				local player = scopedDirtyPlayers[i]
				local dList = scopedDestroyMap[player]
				local rkfList = scopedRelKfMap[player]
				local ukfList = scopedUnrelKfMap[player]
				local rdList = scopedRelDeltaMap[player]
				local udList = scopedUnrelDeltaMap[player]
				if dList ~= nil and #dList > 0 then
					local ps = getPlayerStaging(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, player)
					sortIdsAsc(dList, #dList)
					writeDestroySection(ps, def.id, seq, dList, 1, #dList)
				end
				if rkfList ~= nil and #rkfList > 0 then
					local ps = getPlayerStaging(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, player)
					sortEntitiesById(rkfList, #rkfList)
					writeKeyframeSection(ps, def, seq, rkfList, 1, #rkfList, false, #rkfList >= TRANSPOSE_MIN_ROWS)
				end
				if rdList ~= nil and #rdList > 0 then
					local ps = getPlayerStaging(playerReliableStaging, dirtyReliablePlayers, dirtyReliableSet, player)
					sortEntitiesById(rdList, #rdList)
					writeDeltaSection(ps, def, seq, rdList, 1, #rdList, true, #rdList >= TRANSPOSE_MIN_ROWS)
				end
				if ukfList ~= nil and #ukfList > 0 then
					local ps =
						getPlayerStaging(playerUnreliableStaging, dirtyUnreliablePlayers, dirtyUnreliableSet, player)
					sortEntitiesById(ukfList, #ukfList)
					emitUnreliableKeyframes(ps, player, def, seq, ukfList, #ukfList)
				end
				if udList ~= nil and #udList > 0 then
					local ps =
						getPlayerStaging(playerUnreliableStaging, dirtyUnreliablePlayers, dirtyUnreliableSet, player)
					sortEntitiesById(udList, #udList)
					emitUnreliableDeltas(ps, player, def, seq, udList, #udList)
				end
			end
			clearScopedBuckets()
		end

		for i = 1, #reliableSyncScratch do
			local idx = #pendingScopedRelSyncDefs + 1
			pendingScopedRelSyncDefs[idx] = def
			pendingScopedRelSyncEnts[idx] = reliableSyncScratch[i]
		end
		for i = 1, #relKeyframesScratch do
			relKeyframesScratch[i].dirtyMask = 0
		end
		for i = 1, #unrelKeyframesScratch do
			unrelKeyframesScratch[i].dirtyMask = 0
		end
		for i = 1, #deltasScratch do
			deltasScratch[i].dirtyMask = 0
		end
		if hasTargetedSend and def.scopedCount > 0 then
			for _, entityData in def.entities do
				if entityData.alive and entityData.audienceKind ~= "global" then
					entityData.dirtyMask = 0
					entityData.forceReliableKeyframe = false
				end
			end
		end

		if isResyncFrame and (hasTargetedSend or def.scopedCount == 0) then
			def.lastResync = now
		end
	end

	-- Phase 2 emits broadcast reliable, broadcast unreliable, then targeted reliable, then targeted unreliable.
	if reliableStaging.cursor > 0 then
		local size = reliableStaging.cursor
		local out = buffer.create(size)
		buffer.copy(out, 0, reliableStaging.buf, 0, size)
		reliableStaging.cursor = 0
		local ok, err = pcall(emitReliable, out)
		if not ok then
			restoreGlobalRelState()
			drainTargetedAndCleanup(hasTargetedSend, emitReliableToClient, emitUnreliableToClient)
			error(err, 0)
		end
	end
	commitRelSyncList(pendingGlobalRelSyncDefs, pendingGlobalRelSyncEnts)

	for i = 1, #pendingUnrelBroadcasts do
		local ok, err = pcall(emitUnreliable, pendingUnrelBroadcasts[i])
		if not ok then
			drainTargetedAndCleanup(hasTargetedSend, emitReliableToClient, emitUnreliableToClient)
			error(err, 0)
		end
	end
	if unreliableStaging.cursor > 0 then
		local size = unreliableStaging.cursor
		local out = buffer.create(size)
		buffer.copy(out, 0, unreliableStaging.buf, 0, size)
		unreliableStaging.cursor = 0
		local ok, err = pcall(emitUnreliable, out)
		if not ok then
			drainTargetedAndCleanup(hasTargetedSend, emitReliableToClient, emitUnreliableToClient)
			error(err, 0)
		end
	end

	drainTargetedAndCleanup(hasTargetedSend, emitReliableToClient, emitUnreliableToClient)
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
	-- Broadcast lanes only; scoped delivery requires Channel.mount() with sendChannelToClient.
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

	-- Send one snapshot buffer per channel so an unknown channel id cannot drop valid ones in pass 1.
	for _, def in channelRegistry do
		table.clear(syncEntitiesScratch)
		local globalOnly = def.scopedCount == 0
		for _, entityData in def.entities do
			if globalOnly then
				if entityData.alive and entityData.globalSynced then
					table.insert(syncEntitiesScratch, entityData)
				end
			elseif isVisibleForHydration(entityData, player) then
				table.insert(syncEntitiesScratch, entityData)
			end
		end
		local count = #syncEntitiesScratch
		if count > 0 then
			sortEntitiesById(syncEntitiesScratch, count)
			snapshotStaging.cursor = 0
			-- Snapshot prevSentBuffer when present so pending reliable deltas stay consistent for late joiners.
			writeKeyframeSection(
				snapshotStaging,
				def,
				def.seq,
				syncEntitiesScratch,
				1,
				count,
				true,
				count >= TRANSPOSE_MIN_ROWS
			)
			local size = snapshotStaging.cursor
			local out = buffer.create(size)
			buffer.copy(out, 0, snapshotStaging.buf, 0, size)
			snapshotStaging.cursor = 0
			sendToClient(true, player, out)
		end
	end
	table.clear(syncEntitiesScratch)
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
