--!strict
--!optimize 2

--[=[
	Client: the schema's events and functions as a client sends and receives them

	Made by the Courier compiler from a schema: change the schema and compile again rather than
	editing this file

	A stream is a buffer that holds a header of six 32-bit words, then the bits of the messages
	written so far, and the bytes of their strings and buffers, which grow down from its end. The
	words, by name:
		HEADER_CURSOR     the bit where the next message starts; HEADER_BITS in an empty stream
		HEADER_LIMIT      the bit a message may not reach: 4 bytes before the end while the stream has
		                  no string bytes, otherwise Top * 8 - GAP
		HEADER_TOP        the byte where the string bytes begin, which the writers hold as Top
		HEADER_INSTANCES  how many Instances the stream's list holds
		HEADER_MARK       0, or 1 + the bit, counted from the header's end, where the padding of the
		                  first padded list or aligned float starts, which the writers hold as Mark
		HEADER_END        the stream's length in bytes, which costs less to read than buffer.len
	Appending a stream to another moves the Lead bits before its Mark to the other's cursor, and
	copies the Rest, the bits after that padding, whole from the next byte boundary
--]=]

local Courier = require("./Courier")

export type Future<T...> = Courier.Future<T...>

export type Stream = buffer

export type Entity = {
	id: number,
	x: number,
	y: number,
	z: number,
	orientation: number,
	animation: number,
}

export type MixedStruct = {
	id: number,
	health: number,
	position: Vector3,
	velocity: Vector3,
	name: string,
	isRunning: boolean,
	animation: number,
	team: number,
}

export type ClientHandlers = {
}

local HEADER = 24
local HEADER_BITS = HEADER * 8
local HEADER_CURSOR = 0
local HEADER_LIMIT = 4
local HEADER_TOP = 8
local HEADER_INSTANCES = 12
local HEADER_MARK = 16
local HEADER_END = 20
local END_SLACK = 4
local GAP = 42
local SENDER = 4
local INLINE_COPY_MAX = 160

@native
local function Copy32(Target: buffer, TargetOffset: number, Source: buffer, SourceOffset: number): ()
	buffer.writef64(Target, TargetOffset, buffer.readf64(Source, SourceOffset))
	buffer.writef64(Target, TargetOffset + 8, buffer.readf64(Source, SourceOffset + 8))
	buffer.writef64(Target, TargetOffset + 16, buffer.readf64(Source, SourceOffset + 16))
	buffer.writef64(Target, TargetOffset + 24, buffer.readf64(Source, SourceOffset + 24))
end

local STREAM_INSTANCES: { [Stream]: { any } } = setmetatable({} :: { [Stream]: { any } }, { __mode = "k" })
local OnFull: ((Stream: Stream) -> ())? = nil

local function NewStream(Capacity: number): Stream
	local End = HEADER + math.max(Capacity, 16) + END_SLACK
	local Stream = buffer.create(End)
	buffer.writeu32(Stream, HEADER_CURSOR, HEADER_BITS)
	buffer.writeu32(Stream, HEADER_LIMIT, (End - END_SLACK) * 8)
	buffer.writeu32(Stream, HEADER_TOP, End)
	buffer.writeu32(Stream, HEADER_INSTANCES, 0)
	buffer.writeu32(Stream, HEADER_MARK, 0)
	buffer.writeu32(Stream, HEADER_END, End)
	return Stream
end

local function SetOnFull(Handler: (Stream: Stream) -> ())
	OnFull = Handler
end

@native
local function IsEmpty(Stream: Stream): boolean
	return buffer.readu32(Stream, HEADER_CURSOR) == HEADER_BITS
		and buffer.readu32(Stream, HEADER_TOP) == buffer.readu32(Stream, HEADER_END)
end

@native
local function Finish(Stream: Stream, Spare: buffer?): (buffer, { any }?)
	local Bits = buffer.readu32(Stream, HEADER_CURSOR) - HEADER_BITS
	local Top = buffer.readu32(Stream, HEADER_TOP)
	local End = buffer.readu32(Stream, HEADER_END)
	local Tail = End - Top
	local BitBytes = bit32.rshift(Bits + 7, 3)
	local Size = BitBytes + Tail
	local Frame = if Spare and buffer.len(Spare) == Size then Spare else buffer.create(Size)
	if BitBytes > INLINE_COPY_MAX then
		buffer.copy(Frame, 0, Stream, HEADER, BitBytes)
	elseif BitBytes >= 8 then
		local Offset = 0
		local End32 = BitBytes - 32
		while Offset <= End32 do
			Copy32(Frame, Offset, Stream, HEADER + Offset)
			Offset += 32
		end
		local End8 = BitBytes - 8
		while Offset <= End8 do
			buffer.writef64(Frame, Offset, buffer.readf64(Stream, HEADER + Offset))
			Offset += 8
		end
		if Offset < BitBytes then
			buffer.writef64(Frame, BitBytes - 8, buffer.readf64(Stream, HEADER + BitBytes - 8))
		end
	elseif BitBytes >= 4 then
		buffer.writeu32(Frame, 0, buffer.readu32(Stream, HEADER))
		buffer.writeu32(Frame, BitBytes - 4, buffer.readu32(Stream, HEADER + BitBytes - 4))
	elseif BitBytes >= 2 then
		buffer.writeu16(Frame, 0, buffer.readu16(Stream, HEADER))
		buffer.writeu8(Frame, BitBytes - 1, buffer.readu8(Stream, HEADER + BitBytes - 1))
	elseif BitBytes == 1 then
		buffer.writeu8(Frame, 0, buffer.readu8(Stream, HEADER))
	end
	local Last = bit32.rshift(Bits, 3)
	if Last < BitBytes then
		buffer.writeu8(Frame, Last, bit32.band(buffer.readu8(Frame, Last), bit32.rshift(255, 8 - bit32.band(Bits, 7))))
	end
	if Tail > 0 then
		if Tail > INLINE_COPY_MAX then
			buffer.copy(Frame, BitBytes, Stream, Top, Tail)
		elseif Tail >= 8 then
			local Offset = 0
			local End32 = Tail - 32
			while Offset <= End32 do
				Copy32(Frame, BitBytes + Offset, Stream, Top + Offset)
				Offset += 32
			end
			local End8 = Tail - 8
			while Offset <= End8 do
				buffer.writef64(Frame, BitBytes + Offset, buffer.readf64(Stream, Top + Offset))
				Offset += 8
			end
			if Offset < Tail then
				buffer.writef64(Frame, BitBytes + Tail - 8, buffer.readf64(Stream, Top + Tail - 8))
			end
		elseif Tail >= 4 then
			buffer.writeu32(Frame, BitBytes, buffer.readu32(Stream, Top))
			buffer.writeu32(Frame, BitBytes + Tail - 4, buffer.readu32(Stream, Top + Tail - 4))
		elseif Tail >= 2 then
			buffer.writeu16(Frame, BitBytes, buffer.readu16(Stream, Top))
			buffer.writeu8(Frame, BitBytes + Tail - 1, buffer.readu8(Stream, Top + Tail - 1))
		else
			buffer.writeu8(Frame, BitBytes, buffer.readu8(Stream, Top))
		end
	end
	buffer.writeu32(Stream, HEADER_CURSOR, HEADER_BITS)
	buffer.writeu32(Stream, HEADER_LIMIT, (End - END_SLACK) * 8)
	buffer.writeu32(Stream, HEADER_TOP, End)
	buffer.writeu32(Stream, HEADER_MARK, 0)
	local Count = buffer.readu32(Stream, HEADER_INSTANCES)
	if Count == 0 then
		return Frame, nil
	end
	buffer.writeu32(Stream, HEADER_INSTANCES, 0)
	local Instances = STREAM_INSTANCES[Stream]
	STREAM_INSTANCES[Stream] = nil
	for Index = #Instances, Count + 1, -1 do
		Instances[Index] = nil
	end
	return Frame, Instances
end

local function Fits(Stream: Stream, Lead: number, Rest: number, Aligned: boolean, Bytes: number): boolean
	local Cursor = buffer.readu32(Stream, HEADER_CURSOR)
	local Ends = (if Aligned then bit32.band(Cursor + Lead + 7, 0xFFFFFFF8) else Cursor + Lead) + Rest
	if Bytes > 0 then
		return Ends <= (buffer.readu32(Stream, HEADER_TOP) - Bytes) * 8 - GAP
	end
	return Ends <= buffer.readu32(Stream, HEADER_LIMIT)
end

local function StreamCapacity(Stream: Stream): number
	return buffer.len(Stream) - HEADER - END_SLACK
end

local function StreamFullMessage(Stream: Stream): string
	return `Courier: a stream of {StreamCapacity(Stream)} bytes is full and no full handler is set, so the message is dropped; call SetOnFull or make the stream larger`
end

local function CannotFitMessage(Stream: Stream, Message: string): string
	return `Courier: {Message} cannot fit a stream of {StreamCapacity(Stream)} bytes even when empty, so it is dropped`
end

local function Full(Stream: Stream, Lead: number, Rest: number, Aligned: boolean, Bytes: number)
	if not IsEmpty(Stream) then
		local Handler = OnFull
		if Handler == nil then
			error(StreamFullMessage(Stream), SENDER)
		end
		Handler(Stream)
		if Fits(Stream, Lead, Rest, Aligned, Bytes) then
			return
		end
	end
	error(CannotFitMessage(Stream, `a message of {Lead + Rest} bits and {Bytes} bytes`), SENDER)
end

local function Overflow(Stream: Stream, Writer: (Stream, ...any) -> (), ...: any)
	if debug.info(3, "f") == Overflow then
		error(CannotFitMessage(Stream, "a message"), SENDER + 2)
	end
	if IsEmpty(Stream) then
		error(CannotFitMessage(Stream, "a message"), SENDER)
	end
	local Handler = OnFull
	if Handler == nil then
		error(StreamFullMessage(Stream), SENDER)
	end
	Handler(Stream)
	Writer(Stream, ...)
end

local CLIENT_STREAMS = Courier.ClientStreams

local function ReadReliableOnClient(Frame: buffer): boolean
	return buffer.len(Frame) == 0
end

local function ReadUnreliableOnClient(Frame: buffer): boolean
	return buffer.len(Frame) == 0
end

export type Api = {
	Booleans: { Fire: (Data: { boolean }) -> () },
	Entities: { Fire: (Data: { Entity }) -> () },
	Vectors: { Fire: (Data: { Vector3 }) -> () },
	Strings: { Fire: (Data: { string }) -> () },
	Mixed: { Fire: (Data: MixedStruct) -> () },
	SingleValue: { Fire: (Data: number) -> () },
}

local API: Api = {} :: any
API.Booleans = (function()
	@native
	local function WriteBooleans(Stream: Stream, Data: { boolean }): ()
		if #Data ~= 1000 then
			error("Courier: Booleans.Data must have exactly 1000 items", 3)
		end
		local Cursor = buffer.readu32(Stream, HEADER_CURSOR)
		local Limit = buffer.readu32(Stream, HEADER_LIMIT)
		if Cursor + 3 > Limit then
			return Overflow(Stream, WriteBooleans, Data)
		end
		do
			local P = bit32.lshift(1, bit32.band(Cursor, 7))
			local Byte = Cursor // 8
			local M0 = 2 * P
			buffer.writeu32(Stream, Byte, M0 + bit32.band(buffer.readu8(Stream, Byte), P - 1))
		end
		Cursor += 3
		local Mark = Cursor - (HEADER_BITS - 1)
		Cursor = bit32.band(Cursor + 7, 0xFFFFFFF8)
		if Cursor + 1000 > Limit then
			return Overflow(Stream, WriteBooleans, Data)
		end
		do
			local B3 = Cursor // 8 - 1
			for P4 = 1, 1000 // 8 do
				local E9 = P4 * 8
				local F10 = Data[E9 - 7]
				local F11 = Data[E9 - 6]
				local F12 = Data[E9 - 5]
				local F13 = Data[E9 - 4]
				local F14 = Data[E9 - 3]
				local F15 = Data[E9 - 2]
				local F16 = Data[E9 - 1]
				local F17 = Data[E9]
				local V5: number = 0
				if F10 then
					V5 += 0x1
				end
				if F11 then
					V5 += 0x2
				end
				if F12 then
					V5 += 0x4
				end
				if F13 then
					V5 += 0x8
				end
				if F14 then
					V5 += 0x10
				end
				if F15 then
					V5 += 0x20
				end
				if F16 then
					V5 += 0x40
				end
				if F17 then
					V5 += 0x80
				end
				buffer.writeu8(Stream, B3 + P4, V5)
			end
			local Q7 = 0
			local G8 = 1
			for I6 = 1000 // 8 * 8 + 1, 1000 do
				Q7 += if Data[I6] then G8 else 0
				G8 += G8
			end
			buffer.writeu8(Stream, B3 + 1000 // 8 + 1, Q7)
		end
		Cursor += 1000
		buffer.writeu32(Stream, HEADER_CURSOR, Cursor)
		if buffer.readu32(Stream, HEADER_MARK) == 0 then
			buffer.writeu32(Stream, HEADER_MARK, Mark)
		end
	end
	return {
		Fire = function(Data: { boolean })
			WriteBooleans(CLIENT_STREAMS[1], Data)
		end,
	}
end)()
API.Entities = (function()
	@native
	local function WriteEntities(Stream: Stream, Data: { Entity }): ()
		if #Data ~= 100 then
			error("Courier: Entities.Data must have exactly 100 items", 3)
		end
		local Cursor = buffer.readu32(Stream, HEADER_CURSOR)
		local Limit = buffer.readu32(Stream, HEADER_LIMIT)
		if Cursor + 3 > Limit then
			return Overflow(Stream, WriteEntities, Data)
		end
		do
			local P = bit32.lshift(1, bit32.band(Cursor, 7))
			local Byte = Cursor // 8
			local M0 = 6 * P
			buffer.writeu32(Stream, Byte, M0 + bit32.band(buffer.readu8(Stream, Byte), P - 1))
		end
		Cursor += 3
		local Mark = Cursor - (HEADER_BITS - 1)
		Cursor = bit32.band(Cursor + 7, 0xFFFFFFF8)
		if Cursor + 100 * 48 > Limit then
			return Overflow(Stream, WriteEntities, Data)
		end
		do
			local B3 = Cursor // 8
			for I1 = 1, 100 do
				local X2 = Data[I1]
				buffer.writeu16(Stream, B3 + 4, X2.orientation + X2.animation * 256)
				buffer.writeu16(Stream, B3 + 2, X2.x + X2.id * 256)
				buffer.writeu16(Stream, B3, X2.z + X2.y * 256)
				B3 += 6
			end
		end
		Cursor += 100 * 48
		buffer.writeu32(Stream, HEADER_CURSOR, Cursor)
		if buffer.readu32(Stream, HEADER_MARK) == 0 then
			buffer.writeu32(Stream, HEADER_MARK, Mark)
		end
	end
	return {
		Fire = function(Data: { Entity })
			WriteEntities(CLIENT_STREAMS[1], Data)
		end,
	}
end)()
API.Vectors = (function()
	@native
	local function WriteVectors(Stream: Stream, Data: { Vector3 }): ()
		if #Data ~= 100 then
			error("Courier: Vectors.Data must have exactly 100 items", 3)
		end
		local Cursor = buffer.readu32(Stream, HEADER_CURSOR)
		local Limit = buffer.readu32(Stream, HEADER_LIMIT)
		if Cursor + 3 > Limit then
			return Overflow(Stream, WriteVectors, Data)
		end
		do
			local P = bit32.lshift(1, bit32.band(Cursor, 7))
			local Byte = Cursor // 8
			local M0 = P
			buffer.writeu32(Stream, Byte, M0 + bit32.band(buffer.readu8(Stream, Byte), P - 1))
		end
		Cursor += 3
		if Cursor + 100 * 43 > Limit then
			return Overflow(Stream, WriteVectors, Data)
		end
		for I1 = 1, 100 do
			local X2 = Data[I1]
			local V3: number = math.floor(math.min(math.max(0, X2.X * 4 + 8192.5), 16384))
			local V4: number = math.floor(math.min(math.max(0, X2.Y * 4 + 8192.5), 16384))
			local V5: number = math.floor(math.min(math.max(0, X2.Z * 4 + 8192.5), 16384))
			local R8: number = V3 + V4 * 16385 + V5 * 268468225
			local V7: number = math.floor(R8 * 2.3283064365386963e-10)
			local V6: number = R8 - V7 * 4294967296
			do
				local P = bit32.lshift(1, bit32.band(Cursor, 7))
				local Byte = Cursor // 8
				local M0 = V6 * P
				buffer.writeu32(Stream, Byte, M0 + bit32.band(buffer.readu8(Stream, Byte), P - 1))
				local M1 = V7 * P
				buffer.writeu32(Stream, Byte + 4, M1 + math.floor(M0 * 2.3283064365386963e-10))
			end
			Cursor += 43
		end
		buffer.writeu32(Stream, HEADER_CURSOR, Cursor)
	end
	return {
		Fire = function(Data: { Vector3 })
			WriteVectors(CLIENT_STREAMS[1], Data)
		end,
	}
end)()
API.Strings = (function()
	@native
	local function WriteStrings(Stream: Stream, Data: { string }): ()
		if #Data ~= 100 then
			error("Courier: Strings.Data must have exactly 100 items", 3)
		end
		local Cursor = buffer.readu32(Stream, HEADER_CURSOR)
		local Top = buffer.readu32(Stream, HEADER_TOP)
		local Limit = buffer.readu32(Stream, HEADER_LIMIT)
		if Cursor + 3 > Limit then
			return Overflow(Stream, WriteStrings, Data)
		end
		do
			local P = bit32.lshift(1, bit32.band(Cursor, 7))
			local Byte = Cursor // 8
			local M0 = 5 * P
			buffer.writeu32(Stream, Byte, M0 + bit32.band(buffer.readu8(Stream, Byte), P - 1))
		end
		Cursor += 3
		local H3 = Cursor + 100 * 6
		if H3 > Limit then
			return Overflow(Stream, WriteStrings, Data)
		end
		local F8 = (H3 + GAP + 7) // 8
		local T12 = Top
		do
			local B4 = Cursor // 8
			local F5 = bit32.band(Cursor, 7)
			local G6 = bit32.lshift(1, F5)
			local Q7 = bit32.band(buffer.readu8(Stream, B4), G6 - 1)
			for P13 = 1, 100 // 3 do
				local X14 = Data[P13 * 3 - 2]
				local C16 = string.len(X14)
				if C16 > 32 then
					error("Courier: Strings.Data[] has more bytes than its schema maximum of 32", 3)
				end
				local V17: number = C16
				local X18 = Data[P13 * 3 - 1]
				local C20 = string.len(X18)
				if C20 > 32 then
					error("Courier: Strings.Data[] has more bytes than its schema maximum of 32", 3)
				end
				local V21: number = C20
				local X22 = Data[P13 * 3]
				local C24 = string.len(X22)
				if C24 > 32 then
					error("Courier: Strings.Data[] has more bytes than its schema maximum of 32", 3)
				end
				local V25: number = C24
				local E26 = Top
				Top -= C16 + C20 + C24
				if Top < F8 then
					return Overflow(Stream, WriteStrings, Data)
				end
				E26 -= C16
				buffer.writestring(Stream, E26, X14, C16)
				E26 -= C20
				buffer.writestring(Stream, E26, X18, C20)
				buffer.writestring(Stream, Top, X22, C24)
				Q7 += (V17 + V21 * 64 + V25 * 4096) * G6
				G6 *= 262144
				F5 += 18
				if 32 <= F5 then
					buffer.writeu32(Stream, B4, Q7)
					B4 += 4
					Q7 = math.floor(Q7 * 2.3283064365386963e-10)
					G6 *= 2.3283064365386963e-10
					F5 -= 32
				end
			end
			for I1 = 100 // 3 * 3 + 1, 100 do
				local X2 = Data[I1]
				local C10 = string.len(X2)
				if C10 > 32 then
					error("Courier: Strings.Data[] has more bytes than its schema maximum of 32", 3)
				end
				local V11: number = C10
				Top -= C10
				if Top < F8 then
					return Overflow(Stream, WriteStrings, Data)
				end
				buffer.writestring(Stream, Top, X2, C10)
				Q7 += V11 * G6
				G6 *= 64
				F5 += 6
				if 32 <= F5 then
					buffer.writeu32(Stream, B4, Q7)
					B4 += 4
					Q7 = math.floor(Q7 * 2.3283064365386963e-10)
					G6 *= 2.3283064365386963e-10
					F5 -= 32
				end
			end
			buffer.writeu32(Stream, B4, Q7)
		end
		if Top < T12 then
			Limit = Top * 8 - GAP
		end
		Cursor = H3
		buffer.writeu32(Stream, HEADER_CURSOR, Cursor)
		buffer.writeu32(Stream, HEADER_TOP, Top)
		buffer.writeu32(Stream, HEADER_LIMIT, Limit)
	end
	return {
		Fire = function(Data: { string })
			WriteStrings(CLIENT_STREAMS[1], Data)
		end,
	}
end)()
API.Mixed = (function()
	@native
	local function WriteMixed(Stream: Stream, Data: MixedStruct): ()
		local R20 = Data.isRunning
		local R21 = Data.name
		local R22 = Data.position
		local R23 = Data.velocity
		local V10: number = if R20 then 0x8 else 0
		local C17 = string.len(R21)
		if C17 > 32 then
			error("Courier: Mixed.Data.name has more bytes than its schema maximum of 32", 3)
		end
		local Cursor = buffer.readu32(Stream, HEADER_CURSOR)
		local Top = buffer.readu32(Stream, HEADER_TOP)
		local Limit = buffer.readu32(Stream, HEADER_LIMIT)
		if Cursor + 127 > Limit then
			return Overflow(Stream, WriteMixed, Data)
		end
		local V1: number = bit32.band(Data.id, 0xFF)
		local V2: number = bit32.band(Data.health, 0xFF)
		local V3: number = math.floor(math.min(math.max(0, R22.X * 4 + 8192.5), 16384))
		local V4: number = math.floor(math.min(math.max(0, R22.Y * 4 + 8192.5), 16384))
		local V5: number = math.floor(math.min(math.max(0, R22.Z * 4 + 8192.5), 16384))
		local V6: number = math.floor(math.min(math.max(0, R23.X * 4 + 8192.5), 16384))
		local V7: number = math.floor(math.min(math.max(0, R23.Y * 4 + 8192.5), 16384))
		local V8: number = math.floor(math.min(math.max(0, R23.Z * 4 + 8192.5), 16384))
		local V11: number = bit32.band(Data.animation, 0xFF)
		local V12: number = bit32.band(Data.team, 0xFF)
		local R18: number = V3 + V7 * 16385 + V8 * 268468225 + C17 * 4398851866625
		local V14: number = math.floor(R18 * 2.3283064365386963e-10)
		local V13: number = R18 - V14 * 4294967296
		local R19: number = V4 + V5 * 16385 + V6 * 268468225
		local V16: number = math.floor(R19 * 2.3283064365386963e-10)
		local V15: number = R19 - V16 * 4294967296
		do
			local P = bit32.lshift(1, bit32.band(Cursor, 7))
			local Byte = Cursor // 8
			local M0 = (3 + V1 * 1048576 + V2 * 4096 + V10 + V11 * 16 + bit32.lshift(V12, 28)) * P
			buffer.writeu32(Stream, Byte, M0 + bit32.band(buffer.readu8(Stream, Byte), P - 1))
			local M1 = (bit32.rshift(V12, 4) + bit32.lshift(V15, 4)) * P
			buffer.writeu32(Stream, Byte + 4, M1 + math.floor(M0 * 2.3283064365386963e-10))
			M0 = (bit32.lshift(V13, 15) + bit32.rshift(V15, 28) + V16 * 16) * P
			buffer.writeu32(Stream, Byte + 8, M0 + math.floor(M1 * 2.3283064365386963e-10))
			M1 = (bit32.rshift(V13, 17) + V14 * 32768) * P
			buffer.writeu32(Stream, Byte + 12, M1 + math.floor(M0 * 2.3283064365386963e-10))
			buffer.writeu8(Stream, Byte + 16, math.floor(M1 * 2.3283064365386963e-10))
		end
		Cursor += 127
		if C17 > 0 then
			Top -= C17
			Limit = Top * 8 - GAP
		end
		if Cursor > Limit then
			return Overflow(Stream, WriteMixed, Data)
		end
		buffer.writestring(Stream, Top, R21, C17)
		buffer.writeu32(Stream, HEADER_CURSOR, Cursor)
		buffer.writeu32(Stream, HEADER_TOP, Top)
		buffer.writeu32(Stream, HEADER_LIMIT, Limit)
	end
	return {
		Fire = function(Data: MixedStruct)
			WriteMixed(CLIENT_STREAMS[1], Data)
		end,
	}
end)()
API.SingleValue = (function()
	@native
	local function WriteSingleValue(Stream: Stream, Data: number): ()
		local Cursor = buffer.readu32(Stream, HEADER_CURSOR)
		if Cursor + 11 > buffer.readu32(Stream, HEADER_LIMIT) then
			Full(Stream, 11, 0, false, 0)
			Cursor = buffer.readu32(Stream, HEADER_CURSOR)
		end
		local V1: number = bit32.band(Data, 0xFF)
		do
			local P = bit32.lshift(1, bit32.band(Cursor, 7))
			local Byte = Cursor // 8
			local M0 = (7 + V1 * 8) * P
			buffer.writeu32(Stream, Byte, M0 + bit32.band(buffer.readu8(Stream, Byte), P - 1))
		end
		Cursor += 11
		buffer.writeu32(Stream, HEADER_CURSOR, Cursor)
	end
	return {
		Fire = function(Data: number)
			WriteSingleValue(CLIENT_STREAMS[1], Data)
		end,
	}
end)()

Courier.BindClient({
	NewStream = NewStream,
	IsEmpty = IsEmpty,
	Finish = Finish,
	SetOnFull = SetOnFull,
	ReadReliableOnClient = ReadReliableOnClient,
	ReadUnreliableOnClient = ReadUnreliableOnClient,
	SchemaHash = 0x6C4CE538,
})

return API
