--!native
--!optimize 2
-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- Packet — the public API for stateless, fire-and-forget networking.

local Audience = require(script.Parent.Audience)
local Batcher = require(script.Parent.Parent.Core.Batcher)
local CoreConnection = require(script.Parent.Parent.Core.Connection)
local Group = require(script.Parent.Group)
local SchemaCompiler = require(script.Parent.Parent.Serialization.SchemaCompiler)
local Serializer = require(script.Parent.Parent.Serialization.Serializer)
local Types = require(script.Parent.Parent.Types)

local protectedCall: (any, ...any) -> (boolean, ...any) = pcall :: any

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

-- [ Constants ]

local IS_SERVER = RunService:IsServer()

-- [ Types ]

type GroupObject = Group.Group

export type PacketConfig = {
	name: string,
	schema: { [string]: Types.Type<any> },
	reliable: boolean?,
}

export type Connection = CoreConnection.Connection

type PacketListener = (data: { [string]: any }, sender: Player?) -> ()

type PacketDef = {
	id: number,
	name: string,
	compiled: SchemaCompiler.CompiledSchema,
	reliable: boolean,
	listeners: { PacketListener },
	dispatchDepth: number?,
	pendingCleanup: boolean?,
	errorPrefix: string,
}

export type Packet = {
	fireServer: (self: Packet, data: { [string]: any }) -> (),
	fireClient: (self: Packet, player: Player, data: { [string]: any }) -> (),
	fireAllClients: (self: Packet, data: { [string]: any }) -> (),
	fireAllExcept: (self: Packet, exceptPlayer: Player, data: { [string]: any }) -> (),
	fireGroup: (self: Packet, group: GroupObject, data: { [string]: any }) -> (),
	listen: (self: Packet, callback: (data: { [string]: any }, sender: Player?) -> ()) -> Connection,
	listenServer: (self: Packet, callback: (player: Player, data: { [string]: any }) -> ()) -> Connection,
}

-- [ State ]

local packetRegistry: { [number]: PacketDef } = {}
local packetsByName: { [string]: PacketDef } = {}
local nextPacketId = 1

local Packet = {}

-- [ Public API ]

--[[
	Defines a new packet type with a fixed schema.
	
	Packets are stateless: you fire them and forget about them. They are 
	automatically batched into a single remote call per frame to save 
	bandwidth and CPU.
]]
function Packet.definePacket(config: PacketConfig): Packet
	local id = nextPacketId
	nextPacketId += 1

	local compiled = SchemaCompiler.compile(config.schema)

	local def: PacketDef = {
		id = id,
		name = config.name,
		compiled = compiled,
		reliable = if config.reliable ~= nil then config.reliable else true,
		listeners = {},
		errorPrefix = `[Satset] Packet '{config.name}' listener error: `,
	}

	if compiled.fixedSize then
		Batcher.registerFixedSize(id, compiled.fixedSize)
	end
	Batcher.registerCompressionProfile(id, compiled.compressionProfile)

	packetRegistry[id] = def
	packetsByName[config.name] = def

	local fixedSize = compiled.fixedSize
	local reliable = def.reliable
	local encoder = compiled.encoder
	local dynamicEncoder = compiled.dynamicEncoder
	local sizeCalculator = compiled.sizeCalculator

	local function measureSize(data: { [string]: any }): number
		if fixedSize then
			return fixedSize
		elseif sizeCalculator then
			return sizeCalculator(data)
		else
			return Serializer.calculateSize(compiled, data)
		end
	end

	local function writePayload(data: { [string]: any }, b: buffer, offset: number)
		if encoder then
			encoder(b, offset, data)
		elseif dynamicEncoder then
			dynamicEncoder(b, offset, data)
		else
			Serializer.encodeInto(compiled, data, b, offset)
		end
	end

	local self = {}

	function self:fireServer(data: { [string]: any })
		if IS_SERVER then
			error("[Satset] fireServer can only be called from the client", 2)
		end
		if not Batcher._debugGcEnabled then
			if fixedSize then
				local b, offset = Batcher.allocateForServer(id, fixedSize, reliable)
				if encoder then
					encoder(b, offset, data)
				else
					Serializer.encodeInto(compiled, data, b, offset)
				end
			else
				local size = measureSize(data)
				local b, offset = Batcher.allocateForServer(id, size, reliable)
				writePayload(data, b, offset)
			end
			return
		end
		local gcStart = Batcher.beginDebugGc()
		local size = measureSize(data)
		Batcher.recordDebugGc("send", gcStart)
		local b, offset = Batcher.allocateForServer(id, size, reliable)
		gcStart = Batcher.beginDebugGc()
		writePayload(data, b, offset)
		Batcher.recordDebugGc("send", gcStart)
	end

	function self:fireClient(player: Player, data: { [string]: any })
		if not IS_SERVER then
			error("[Satset] fireClient can only be called from the server", 2)
		end
		-- plain-table mocks in the lune suites reach fireClient; only
		-- instances get validated further
		local playerType = typeof(player)
		if playerType ~= "Instance" and playerType ~= "table" then
			error("[Satset] fireClient expected a Player", 2)
		end
		if playerType == "Instance" then
			if not player:IsA("Player") then
				error("[Satset] fireClient expected a Player", 2)
			end
			if player.Parent ~= Players then
				-- silent drop, unlike group.add: a player leaving mid-frame is
				-- a race, not a caller error
				return
			end
		end
		if not Batcher._debugGcEnabled then
			local size = measureSize(data)
			local b, offset = Batcher.allocateForPlayer(player, id, size, reliable)
			writePayload(data, b, offset)
			return
		end
		local gcStart = Batcher.beginDebugGc()
		local size = measureSize(data)
		Batcher.recordDebugGc("send", gcStart)
		local b, offset = Batcher.allocateForPlayer(player, id, size, reliable)
		gcStart = Batcher.beginDebugGc()
		writePayload(data, b, offset)
		Batcher.recordDebugGc("send", gcStart)
	end

	function self:fireAllClients(data: { [string]: any })
		if not IS_SERVER then
			error("[Satset] fireAllClients can only be called from the server", 2)
		end
		if not Batcher._debugGcEnabled then
			local size = measureSize(data)
			if reliable then
				local b, offset = Audience.broadcast(id, size)
				writePayload(data, b, offset)
			else
				local players = Players:GetPlayers()
				local firstPlayer = players[1]
				if not firstPlayer then
					return
				end

				local source, sourceOffset = Batcher.allocateForPlayer(firstPlayer, id, size, false)
				writePayload(data, source, sourceOffset)
				Audience.spreadAll(source, sourceOffset, players, id, size)
			end
			return
		end
		local gcStart = Batcher.beginDebugGc()
		local size = measureSize(data)
		Batcher.recordDebugGc("send", gcStart)

		if reliable then
			local b, offset = Audience.broadcast(id, size)
			gcStart = Batcher.beginDebugGc()
			writePayload(data, b, offset)
			Batcher.recordDebugGc("send", gcStart)
		else
			local players = Players:GetPlayers()
			local firstPlayer = players[1]
			if not firstPlayer then
				return
			end

			local source, sourceOffset = Batcher.allocateForPlayer(firstPlayer, id, size, false)
			gcStart = Batcher.beginDebugGc()
			writePayload(data, source, sourceOffset)

			Audience.spreadAll(source, sourceOffset, players, id, size)

			Batcher.recordDebugGc("send", gcStart)
		end
	end

	function self:fireAllExcept(exceptPlayer: Player, data: { [string]: any })
		if not IS_SERVER then
			error("[Satset] fireAllExcept can only be called from the server", 2)
		end

		local players = Players:GetPlayers()
		local firstPlayer, firstIndex = Audience.firstExcept(players, exceptPlayer)
		if not firstPlayer then
			return
		end

		if not Batcher._debugGcEnabled then
			local size = measureSize(data)
			local source, sourceOffset = Batcher.allocateForPlayer(firstPlayer, id, size, reliable)
			writePayload(data, source, sourceOffset)
			Audience.spreadList(source, sourceOffset, players, firstIndex + 1, exceptPlayer, id, size, reliable)
			return
		end

		local gcStart = Batcher.beginDebugGc()
		local size = measureSize(data)
		Batcher.recordDebugGc("send", gcStart)

		local source, sourceOffset = Batcher.allocateForPlayer(firstPlayer, id, size, reliable)
		gcStart = Batcher.beginDebugGc()
		writePayload(data, source, sourceOffset)

		Audience.spreadList(source, sourceOffset, players, firstIndex + 1, exceptPlayer, id, size, reliable)

		Batcher.recordDebugGc("send", gcStart)
	end

	function self:fireGroup(group: GroupObject, data: { [string]: any })
		if not IS_SERVER then
			error("[Satset] fireGroup can only be called from the server", 2)
		end

		local members = Group._getMembers(group)
		local firstPlayer = next(members)
		if not firstPlayer then
			return
		end

		if not Batcher._debugGcEnabled then
			local size = measureSize(data)
			local source, sourceOffset = Batcher.allocateForPlayer(firstPlayer, id, size, reliable)
			writePayload(data, source, sourceOffset)
			Audience.spreadSet(source, sourceOffset, members, firstPlayer, id, size, reliable)
			return
		end

		local gcStart = Batcher.beginDebugGc()
		local size = measureSize(data)
		Batcher.recordDebugGc("send", gcStart)

		local source, sourceOffset = Batcher.allocateForPlayer(firstPlayer, id, size, reliable)
		gcStart = Batcher.beginDebugGc()
		writePayload(data, source, sourceOffset)

		Audience.spreadSet(source, sourceOffset, members, firstPlayer, id, size, reliable)

		Batcher.recordDebugGc("send", gcStart)
	end

	function self:listen(callback: (data: { [string]: any }, sender: Player?) -> ()): Connection
		table.insert(def.listeners, callback)
		return CoreConnection.create(def.listeners, callback, def)
	end

	function self:listenServer(callback: (player: Player, data: { [string]: any }) -> ()): Connection
		if not IS_SERVER then
			error("[Satset] listenServer can only be called from the server", 2)
		end
		local listener = function(data, sender)
			callback(sender :: Player, data)
		end
		table.insert(def.listeners, listener)
		return CoreConnection.create(def.listeners, listener, def)
	end

	return self :: Packet
end

-- [ Internal API ]

--[[
	Decodes and dispatches a single packet to its registered listeners.
]]
function Packet._dispatchSingle(
	packetId: number,
	b: buffer,
	offset: number,
	sender: Player?,
	needsConsumed: boolean?
): number?
	local def = packetRegistry[packetId]
	if not def then
		return
	end

	if #def.listeners == 0 then
		if needsConsumed then
			if def.compiled.fixedSize then
				return def.compiled.fixedSize
			end

			if not Batcher._debugGcEnabled then
				local ok, _, consumedBytes = protectedCall(Serializer.decodeToTable, def.compiled, b, offset)
				if ok and type(consumedBytes) == "number" then
					return consumedBytes
				end
				return 0
			end

			local gcStart = Batcher.beginDebugGc()
			local ok, _, consumedBytes = protectedCall(Serializer.decodeToTable, def.compiled, b, offset)
			Batcher.recordDebugGc("packetDecode", gcStart)
			if ok and type(consumedBytes) == "number" then
				return consumedBytes
			end

			return 0
		end

		return
	end

	if not Batcher._debugGcEnabled then
		local ok, decoded, consumedBytes = protectedCall(Serializer.decodeToTable, def.compiled, b, offset)
		if not ok or not decoded then
			return if needsConsumed then 0 else nil
		end

		CoreConnection.dispatch2(def.listeners, def, def.errorPrefix, decoded :: { [string]: any }, sender)

		if needsConsumed and type(consumedBytes) == "number" then
			return consumedBytes
		end

		return nil
	end

	local gcStart = Batcher.beginDebugGc()
	local ok, decoded, consumedBytes = protectedCall(Serializer.decodeToTable, def.compiled, b, offset)
	Batcher.recordDebugGc("packetDecode", gcStart)

	if not ok or not decoded then
		return if needsConsumed then 0 else nil
	end

	local data = decoded :: { [string]: any }

	gcStart = Batcher.beginDebugGc()
	CoreConnection.dispatch2(def.listeners, def, def.errorPrefix, data, sender)
	Batcher.recordDebugGc("listenerCall", gcStart)

	if needsConsumed and type(consumedBytes) == "number" then
		return consumedBytes
	end

	return nil
end

-- caller (_dispatchRun) must hold def.dispatchDepth and run cleanup on exit
local function invokeListeners(listeners: { PacketListener }, errorPrefix: string, data: any, sender: Player?)
	local count = #listeners
	if count == 0 then
		return
	end
	if count == 1 then
		local listener = listeners[1]
		if listener then
			local ok, err = protectedCall(listener, data, sender)
			if not ok then
				warn(`{errorPrefix}{err}`)
			end
		end
		return
	end
	for i = 1, count do
		local listener = listeners[i]
		if listener then
			local ok, err = protectedCall(listener, data, sender)
			if not ok then
				warn(`{errorPrefix}{err}`)
			end
		end
	end
end

-- hoists packet registry lookup, decoder resolution, and dispatchDepth out of the grouped run loop
function Packet._dispatchRun(
	packetId: number,
	b: buffer,
	offset: number,
	runCount: number,
	fixedPayloadLen: number?,
	sender: Player?
): (number?, number)
	local bufLen = buffer.len(b)
	local def = packetRegistry[packetId]
	if not def then
		if fixedPayloadLen then
			local cursor = offset
			local decodedBytes = 0
			for _ = 1, runCount do
				if cursor + fixedPayloadLen > bufLen then
					return nil, decodedBytes
				end
				cursor += fixedPayloadLen
				decodedBytes += fixedPayloadLen
			end
			return cursor, decodedBytes
		end
		return nil, 0
	end

	local listeners = def.listeners
	if fixedPayloadLen and #listeners == 0 then
		local fullEnd = offset + runCount * fixedPayloadLen
		if fullEnd <= bufLen then
			return fullEnd, fullEnd - offset
		end
		local cursor = offset
		local decodedBytes = 0
		for _ = 1, runCount do
			if cursor + fixedPayloadLen > bufLen then
				return nil, decodedBytes
			end
			cursor += fixedPayloadLen
			decodedBytes += fixedPayloadLen
		end
		return cursor, decodedBytes
	end

	local compiled = def.compiled
	local errorPrefix = def.errorPrefix
	local tableDecoder = compiled.tableDecoder
	local decodeSafe = compiled.decodeSafe == true and tableDecoder ~= nil

	local depth = (def.dispatchDepth or 0) + 1
	def.dispatchDepth = depth

	-- every exit after incrementing dispatchDepth must route through finishRun so cleanup cannot leak
	local function finishRun(nextCursor: number?, decodedBytes: number): (number?, number)
		depth -= 1
		if depth == 0 then
			def.dispatchDepth = nil
			if def.pendingCleanup then
				for i = #listeners, 1, -1 do
					if not listeners[i] then
						table.remove(listeners, i)
					end
				end
				def.pendingCleanup = false
			end
		else
			def.dispatchDepth = depth
		end
		return nextCursor, decodedBytes
	end

	if fixedPayloadLen then
		local fullEnd = offset + runCount * fixedPayloadLen
		if fullEnd <= bufLen then
			local cursor = offset
			if decodeSafe and tableDecoder then
				for _ = 1, runCount do
					local payloadOffset = cursor
					cursor += fixedPayloadLen
					local count = #listeners
					if count == 1 then
						local listener = listeners[1]
						if listener then
							local decoded = tableDecoder(b, payloadOffset, bufLen)
							if decoded then
								local ok, err = protectedCall(listener, decoded, sender)
								if not ok then
									warn(`{errorPrefix}{err}`)
								end
							end
						end
					elseif count > 1 then
						local decoded = tableDecoder(b, payloadOffset, bufLen)
						if decoded then
							invokeListeners(listeners, errorPrefix, decoded, sender)
						end
					end
				end
			elseif tableDecoder then
				for _ = 1, runCount do
					local payloadOffset = cursor
					cursor += fixedPayloadLen
					local count = #listeners
					if count > 0 and (count > 1 or listeners[1]) then
						local ok, decoded = protectedCall(tableDecoder, b, payloadOffset, bufLen)
						if ok and decoded then
							invokeListeners(listeners, errorPrefix, decoded, sender)
						end
					end
				end
			else
				for _ = 1, runCount do
					local payloadOffset = cursor
					cursor += fixedPayloadLen
					local count = #listeners
					if count > 0 and (count > 1 or listeners[1]) then
						local ok, decoded = protectedCall(Serializer.decodeToTable, compiled, b, payloadOffset)
						if ok and decoded then
							invokeListeners(listeners, errorPrefix, decoded, sender)
						end
					end
				end
			end
			return finishRun(fullEnd, fullEnd - offset)
		end

		local cursor = offset
		local decodedBytes = 0
		for _ = 1, runCount do
			if cursor + fixedPayloadLen > bufLen then
				return finishRun(nil, decodedBytes)
			end
			local payloadOffset = cursor
			cursor += fixedPayloadLen
			decodedBytes += fixedPayloadLen
			local count = #listeners
			if count > 0 and (count > 1 or listeners[1]) then
				if decodeSafe and tableDecoder then
					local decoded = tableDecoder(b, payloadOffset, bufLen)
					if decoded then
						invokeListeners(listeners, errorPrefix, decoded, sender)
					end
				elseif tableDecoder then
					local ok, decoded = protectedCall(tableDecoder, b, payloadOffset, bufLen)
					if ok and decoded then
						invokeListeners(listeners, errorPrefix, decoded, sender)
					end
				else
					local ok, decoded = protectedCall(Serializer.decodeToTable, compiled, b, payloadOffset)
					if ok and decoded then
						invokeListeners(listeners, errorPrefix, decoded, sender)
					end
				end
			end
		end
		return finishRun(cursor, decodedBytes)
	end

	local cursor = offset
	local decodedBytes = 0
	if decodeSafe and tableDecoder then
		for _ = 1, runCount do
			if cursor >= bufLen then
				return finishRun(nil, decodedBytes)
			end
			local decoded, consumedBytes = tableDecoder(b, cursor, bufLen)
			if not decoded then
				return finishRun(nil, decodedBytes)
			end
			local count = #listeners
			if count == 1 then
				local listener = listeners[1]
				if listener then
					local ok, err = protectedCall(listener, decoded, sender)
					if not ok then
						warn(`{errorPrefix}{err}`)
					end
				end
			elseif count > 1 then
				invokeListeners(listeners, errorPrefix, decoded, sender)
			end
			if type(consumedBytes) ~= "number" or not (consumedBytes > 0 and cursor + consumedBytes <= bufLen) then
				return finishRun(nil, decodedBytes)
			end
			cursor += consumedBytes
			decodedBytes += consumedBytes
		end
	elseif tableDecoder then
		for _ = 1, runCount do
			if cursor >= bufLen then
				return finishRun(nil, decodedBytes)
			end
			local ok, decoded, consumedBytes = protectedCall(tableDecoder, b, cursor, bufLen)
			if not ok or not decoded then
				return finishRun(nil, decodedBytes)
			end
			local count = #listeners
			if count == 1 then
				local listener = listeners[1]
				if listener then
					local ok, err = protectedCall(listener, decoded, sender)
					if not ok then
						warn(`{errorPrefix}{err}`)
					end
				end
			elseif count > 1 then
				invokeListeners(listeners, errorPrefix, decoded, sender)
			end
			if type(consumedBytes) ~= "number" or not (consumedBytes > 0 and cursor + consumedBytes <= bufLen) then
				return finishRun(nil, decodedBytes)
			end
			cursor += consumedBytes
			decodedBytes += consumedBytes
		end
	else
		for _ = 1, runCount do
			if cursor >= bufLen then
				return finishRun(nil, decodedBytes)
			end
			local ok, decoded, consumedBytes = protectedCall(Serializer.decodeToTable, compiled, b, cursor)
			if not ok or not decoded then
				return finishRun(nil, decodedBytes)
			end
			local count = #listeners
			if count == 1 then
				local listener = listeners[1]
				if listener then
					local ok, err = protectedCall(listener, decoded, sender)
					if not ok then
						warn(`{errorPrefix}{err}`)
					end
				end
			elseif count > 1 then
				invokeListeners(listeners, errorPrefix, decoded, sender)
			end
			if type(consumedBytes) ~= "number" or not (consumedBytes > 0 and cursor + consumedBytes <= bufLen) then
				return finishRun(nil, decodedBytes)
			end
			cursor += consumedBytes
			decodedBytes += consumedBytes
		end
	end

	return finishRun(cursor, decodedBytes)
end

--[[
	Processes a reliable batch of packets.
]]
function Packet._dispatch(batchPayload: buffer, sender: Player?)
	Batcher.processBatch(batchPayload, sender, Packet._dispatchSingle, Packet._dispatchRun)
end

--[[
	Processes an unreliable batch, including staleness checks.
]]
function Packet._dispatchUnreliable(batchPayload: buffer, sender: Player?)
	Batcher.processUnreliableBatch(batchPayload, sender, Packet._dispatchSingle)
end

return Packet
