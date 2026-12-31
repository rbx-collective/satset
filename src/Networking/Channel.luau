--!native
--!optimize 2
-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- Channel state sync with dirty bitmask tracking.

local RunService = game:GetService("RunService")

local CoreConnection = require(script.Parent.Parent.Core.Connection)
local SchemaCompiler = require(script.Parent.Parent.Serialization.SchemaCompiler)
local Types = require(script.Parent.Parent.Types)

local IS_SERVER = RunService:IsServer()
local FULL_MASK: number = 0xFFFFFFFF
local DESTROY_MASK: number = 0
local HEADER_SIZE = 9
local UNRELIABLE_MTU = 900
local INITIAL_STAGING_SIZE = 1024

export type ChannelConfig = {
	name: string,
	schema: { [string]: Types.Type<any> },
	unreliable: boolean?, -- default true
	resyncInterval: number?, -- keyframe cadence, seconds
}

export type Entity = {
	set: (self: Entity, fieldName: string, value: any) -> (),
	get: (self: Entity, fieldName: string) -> any,
	getAll: (self: Entity) -> { [string]: any },
	destroy: (self: Entity) -> (),
}

export type Connection = CoreConnection.Connection

-- Channel consumes a small adapter instead of the full transport surface, so
-- a host or a test can mount it over any send/receive pair.
export type ChannelTransport = {
	sendChannel: (reliable: boolean, payload: buffer) -> (),
	onChannel: (reliable: boolean, callback: (payload: buffer) -> ()) -> any,
}

type ChannelSubscriber = (entityId: number, state: { [string]: any }) -> ()
type ChannelRemovalSubscriber = (entityId: number) -> ()

export type Channel = {
	-- create only lives on server; subscribe and onRemoved only live on client
	create: ((self: Channel, entityId: number, initialData: { [string]: any }?) -> Entity)?,
	subscribe: ((self: Channel, callback: ChannelSubscriber) -> Connection)?,
	onRemoved: ((self: Channel, callback: ChannelRemovalSubscriber) -> Connection)?,
}

type EntityData = {
	id: number,
	stateBuffer: buffer,
	dirtyMask: number,
	alive: boolean,
	synced: boolean,
}

type ChannelDef = {
	id: number,
	name: string,
	compiled: SchemaCompiler.CompiledSchema,
	validFieldMask: number,
	fieldBits: { number },
	unreliable: boolean,
	resyncInterval: number,
	entities: { [number]: EntityData },
	pendingDestroys: { [number]: boolean },
	lastResync: number,
	subscribers: { ChannelSubscriber },
	dispatchDepth: number?,
	pendingCleanup: boolean?,
	removalSubscribers: { ChannelRemovalSubscriber },
	removalDispatchState: CoreConnection.DispatchState,
	clientState: { [number]: buffer },
	errorPrefix: string,
	removalErrorPrefix: string,
}

type Staging = {
	buf: buffer,
	cursor: number,
	cap: number,
}

local channelRegistry: { [number]: ChannelDef } = {}
local channelsByName: { [string]: ChannelDef } = {}
local nextChannelId = 1
local channelCount = 0
local fieldScratchCap = 64
local fieldScratch = buffer.create(fieldScratchCap)
local reliableStaging: Staging = { buf = buffer.create(INITIAL_STAGING_SIZE), cursor = 0, cap = INITIAL_STAGING_SIZE }
local unreliableStaging: Staging = { buf = buffer.create(INITIAL_STAGING_SIZE), cursor = 0, cap = INITIAL_STAGING_SIZE }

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

local function flushStaging(staging: Staging, emit: (payload: buffer) -> ())
	local size = staging.cursor
	if size == 0 then
		return
	end
	local out = buffer.create(size)
	buffer.copy(out, 0, staging.buf, 0, size)
	-- clear cursor before calling emit so re-entrant flushes cannot double-send
	staging.cursor = 0
	emit(out)
end

local Channel = {}

function Channel.defineChannel(config: ChannelConfig): Channel
	local compiled = SchemaCompiler.compile(config.schema)

	-- Channel updates patch bytes by offset, so fields must have fixed sizes.
	assert(compiled.fixedSize ~= nil, "[Satset] Channel '" .. config.name .. "' requires a fixed-size schema.")

	-- Dirty tracking uses one bit per field.
	assert(compiled.fieldCount <= 32, "[Satset] Channel '" .. config.name .. "' exceeds the 32-field limit.")

	local id = nextChannelId
	nextChannelId += 1

	local fieldBits = table.create(compiled.fieldCount)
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
		entities = {},
		pendingDestroys = {},
		lastResync = 0,
		subscribers = {},
		removalSubscribers = {},
		removalDispatchState = {},
		clientState = {},
		errorPrefix = `[Satset] Channel '{config.name}' subscriber error: `,
		removalErrorPrefix = `[Satset] Channel '{config.name}' removal subscriber error: `,
	}

	channelRegistry[id] = def
	channelsByName[config.name] = def
	channelCount += 1

	local self = {}

	if IS_SERVER then
		function self:create(entityId: number, initialData: { [string]: any }?): Entity
			local previous = def.entities[entityId]
			local hadSynced = def.pendingDestroys[entityId] == true
			if previous then
				if previous.synced then
					hadSynced = true
				end
				previous.alive = false
			end
			def.pendingDestroys[entityId] = nil

			local stateSize = compiled.fixedSize :: number
			local stateBuffer = buffer.create(stateSize)

			local entityData: EntityData = {
				id = entityId,
				stateBuffer = stateBuffer,
				dirtyMask = FULL_MASK, -- first flush must be a keyframe
				alive = true,
				synced = hadSynced,
			}

			if initialData then
				for fieldName, value in initialData do
					local fieldDef = compiled.fieldsByName[fieldName]
					if fieldDef then
						fieldDef.type.write(stateBuffer, fieldDef.offset, value)
					end
				end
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

			function entity:destroy()
				if not entityData.alive then
					return
				end

				entityData.alive = false
				if def.entities[entityId] == entityData then
					def.entities[entityId] = nil
					if entityData.synced then
						def.pendingDestroys[entityId] = true
					end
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
	local cursor = reliableStaging.cursor
	ensureCapacity(reliableStaging, cursor + HEADER_SIZE)
	local b = reliableStaging.buf
	buffer.writeu8(b, cursor, def.id)
	buffer.writeu32(b, cursor + 1, entityId)
	buffer.writeu32(b, cursor + 5, DESTROY_MASK)
	reliableStaging.cursor = cursor + HEADER_SIZE
end

local function writeKeyframe(
	staging: Staging,
	isUnreliable: boolean,
	def: ChannelDef,
	entityData: EntityData,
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
	buffer.writeu32(b, cursor + 5, FULL_MASK)
	buffer.copy(b, cursor + HEADER_SIZE, entityData.stateBuffer, 0, stateSize)
	staging.cursor = cursor + recordSize
end

local function writeDelta(
	staging: Staging,
	isUnreliable: boolean,
	def: ChannelDef,
	entityData: EntityData,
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
	buffer.writeu32(b, cursor + 5, mask)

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
		local mask = buffer.readu32(b, offset + 5)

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
		local mask = buffer.readu32(b, offset + 5)
		offset += HEADER_SIZE

		local def = channelRegistry[channelId] :: ChannelDef

		if mask == DESTROY_MASK then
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
		local clientBuf = def.clientState[entityId]
		if not clientBuf then
			clientBuf = buffer.create(stateSize)
			def.clientState[entityId] = clientBuf
		end

		if mask == FULL_MASK then
			buffer.copy(clientBuf, 0, b, offset, stateSize)
			offset += stateSize
		else
			local fieldBits = def.fieldBits
			for i, field in def.compiled.fields do
				if bit32.band(mask, fieldBits[i]) ~= 0 then
					local fieldSize = field.type.size
					buffer.copy(clientBuf, field.offset, b, offset, fieldSize)
					offset += fieldSize
				end
			end
		end

		if #def.subscribers > 0 then
			local state = {}
			for _, field in def.compiled.fields do
				state[field.name] = field.type.read(clientBuf, field.offset)
			end
			CoreConnection.dispatch(def.subscribers, def, def.errorPrefix, entityId, state)
		end
	end
end

local function flushLanes(emitReliable: (payload: buffer) -> (), emitUnreliable: (payload: buffer) -> ())
	if not IS_SERVER or channelCount == 0 then
		return
	end

	reliableStaging.cursor = 0
	unreliableStaging.cursor = 0
	local now = os.clock()

	for _, def in channelRegistry do
		-- tombstones always ride the reliable lane so destroyed client buffers dont linger
		for entityId in def.pendingDestroys do
			writeDestroy(def, entityId)
		end
		table.clear(def.pendingDestroys)

		local isUnreliable = def.unreliable == true
		local staging = if isUnreliable then unreliableStaging else reliableStaging
		local isResyncFrame = (now - def.lastResync) >= def.resyncInterval

		for _, entityData in def.entities do
			if not entityData.alive then
				continue
			end

			local mask = entityData.dirtyMask
			if isResyncFrame or mask == FULL_MASK then
				writeKeyframe(staging, isUnreliable, def, entityData, emitUnreliable)
				entityData.dirtyMask = 0
				entityData.synced = true
			elseif mask ~= 0 then
				writeDelta(staging, isUnreliable, def, entityData, mask, emitUnreliable)
				entityData.dirtyMask = 0
				entityData.synced = true
			end
		end

		if isResyncFrame then
			def.lastResync = now
		end
	end

	flushStaging(reliableStaging, emitReliable)
	flushStaging(unreliableStaging, emitUnreliable)
end

function Channel._flush(): { buffer }
	if not IS_SERVER or channelCount == 0 then
		return {}
	end

	local results: { buffer } = {}
	local function collect(payload: buffer)
		table.insert(results, payload)
	end
	flushLanes(collect, collect)
	return results
end

-- [ Mounting ]

-- One record for the mounted hooks; the read inside Channel.mount() is the
-- idempotency check, and the fields hold the transport handles for the
-- library's lifetime so they cannot be collected while still connected.
type MountedState = {
	send: ((reliable: boolean, payload: buffer) -> ())?,
	flush: any?,
	reliableReceive: any?,
	unreliableReceive: any?,
}

local mountedState: MountedState = {}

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

--[[
	Flushes mounted channels and hands each batched lane payload to the mounted adapter.

	Runs after the batcher's PostSimulation flush because Channel.mount()
	connects after Batcher.init().
]]
local function flushMountedChannels()
	if not mountedState.send then
		return
	end
	flushLanes(emitReliableMounted, emitUnreliableMounted)
end

function Channel._isMounted(): boolean
	return mountedState.send ~= nil or mountedState.reliableReceive ~= nil or mountedState.unreliableReceive ~= nil
end

--[[ Mounts channel syncing onto a transport adapter, once. Server side
	installs the flush step; client side subscribes to both channel remotes
	and drops payloads that are not buffers before they reach the decoder. ]]
function Channel.mount(transport: ChannelTransport)
	assert(type(transport) == "table", "[Satset] Channel.mount() needs a transport")
	assert(type(transport.sendChannel) == "function", "[Satset] Channel.mount() transport is missing sendChannel()")
	assert(type(transport.onChannel) == "function", "[Satset] Channel.mount() transport is missing onChannel()")
	if Channel._isMounted() then
		return
	end

	if IS_SERVER then
		mountedState.send = transport.sendChannel
		mountedState.flush = RunService.PostSimulation:Connect(flushMountedChannels)
	else
		local function receiveUpdate(payload: any)
			if typeof(payload) == "buffer" then
				Channel._applyUpdate(payload)
			end
		end

		mountedState.reliableReceive = transport.onChannel(true, receiveUpdate)
		mountedState.unreliableReceive = transport.onChannel(false, receiveUpdate)
	end
end

function Channel._getRegistry(): { [number]: ChannelDef }
	return channelRegistry
end

return Channel
