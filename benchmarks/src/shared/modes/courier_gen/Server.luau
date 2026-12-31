--!strict
--!optimize 2

--[=[
	Server: the schema's events and functions as the server sends and receives them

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

type function PickCall(Union: type, Name: type)
	local Variants = if Union:is("union") then Union:components() else { Union }
	for _, Variant in Variants do
		if Variant:readproperty(types.singleton("Name")) == Name then
			return Variant
		end
	end
	if Name:is("singleton") then
		error(`no event is named {Name:value()}`)
	end
	error("Call takes an event's name in quotes")
end

export type Calls = { read Name: "Booleans", read Player: Player, Args: { Data: { boolean } }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "Entities", read Player: Player, Args: { Data: { Entity } }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "Vectors", read Player: Player, Args: { Data: { Vector3 } }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "Strings", read Player: Player, Args: { Data: { string } }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "Mixed", read Player: Player, Args: { Data: MixedStruct }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
	| { read Name: "SingleValue", read Player: Player, Args: { Data: number }, read Shared: { [unknown]: unknown }, read Reject: (self: unknown, Reason: string) -> () }
export type Call<N> = PickCall<Calls, N>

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

export type ServerHandlers = {
	Booleans: ((Sender: Player, Data: { boolean }) -> ())?,
	Entities: ((Sender: Player, Data: { Entity }) -> ())?,
	Vectors: ((Sender: Player, Data: { Vector3 }) -> ())?,
	Strings: ((Sender: Player, Data: { string }) -> ())?,
	Mixed: ((Sender: Player, Data: MixedStruct) -> ())?,
	SingleValue: ((Sender: Player, Data: number) -> ())?,
}
local SERVER_HANDLERS: ServerHandlers = {}

local HEADER = 24
local HEADER_BITS = HEADER * 8
local HEADER_CURSOR = 0
local HEADER_LIMIT = 4
local HEADER_TOP = 8
local HEADER_INSTANCES = 12
local HEADER_MARK = 16
local HEADER_END = 20
local END_SLACK = 4
local READ_PAD = 24
local EMPTY = buffer.create(0)
local READ_SCRATCH = buffer.create(1024)
local READ_SCRATCH_LEN = 1024
local KEPT_SCRATCH_FRAME = 1048576
local INLINE_COPY_MAX = 160

@native
local function Copy32(Target: buffer, TargetOffset: number, Source: buffer, SourceOffset: number): ()
	buffer.writef64(Target, TargetOffset, buffer.readf64(Source, SourceOffset))
	buffer.writef64(Target, TargetOffset + 8, buffer.readf64(Source, SourceOffset + 8))
	buffer.writef64(Target, TargetOffset + 16, buffer.readf64(Source, SourceOffset + 16))
	buffer.writef64(Target, TargetOffset + 24, buffer.readf64(Source, SourceOffset + 24))
end

local STREAM_INSTANCES: { [Stream]: { any } } = setmetatable({} :: { [Stream]: { any } }, { __mode = "k" })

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

local KEPT_STAGED_CALLS = 4096
local KEPT_STAGED_ARGS = 16384
local STAGED_FNS: { any } = {}
local STAGED_ARITIES: { number } = {}
local STAGED_ARGS: { any } = {}
local STAGED_COUNT = 0
local STAGED_ARG_COUNT = 0
local STAGED_BUSY = false

local function DropStaged(): ()
	if STAGED_COUNT == 0 then
		return
	end
	if STAGED_COUNT <= KEPT_STAGED_CALLS and STAGED_ARG_COUNT <= KEPT_STAGED_ARGS then
		-- STAGED_ARITIES holds only numbers (no GC references), so only Fns and Args need clearing.
		table.clear(STAGED_FNS)
		table.clear(STAGED_ARGS)
	else
		STAGED_FNS = {}
		STAGED_ARITIES = {}
		STAGED_ARGS = {}
	end
	STAGED_COUNT = 0
	STAGED_ARG_COUNT = 0
end

@native
local function ReplayApi(): ()
	local Fns = STAGED_FNS
	local Arities = STAGED_ARITIES
	local Args = STAGED_ARGS
	local Count = STAGED_COUNT
	local ArgCount = STAGED_ARG_COUNT
	STAGED_COUNT = 0
	STAGED_ARG_COUNT = 0
	STAGED_BUSY = true
	local At = 0
	for Index = 1, Count do
		local Arity = Arities[Index]
		local Fn = Fns[Index]
		if Arity == 4 then
			Fn(Args[At + 1], Args[At + 2], Args[At + 3], Args[At + 4])
			At += 4
		elseif Arity == 2 then
			Fn(Args[At + 1], Args[At + 2])
			At += 2
		elseif Arity == 3 then
			Fn(Args[At + 1], Args[At + 2], Args[At + 3])
			At += 3
		elseif Arity == 1 then
			At += 1
			Fn(Args[At])
		elseif Arity == 5 then
			Fn(Args[At + 1], Args[At + 2], Args[At + 3], Args[At + 4], Args[At + 5])
			At += 5
		elseif Arity == 0 then
			Fn()
		else
			Fn(table.unpack(Args, At + 1, At + Arity))
			At += Arity
		end
	end
	if Count <= KEPT_STAGED_CALLS and ArgCount <= KEPT_STAGED_ARGS then
		-- Arities holds only numbers (no GC references), so only Fns and Args need clearing.
		table.clear(Fns)
		table.clear(Args)
		STAGED_FNS = Fns
		STAGED_ARITIES = Arities
		STAGED_ARGS = Args
	else
		STAGED_FNS = {}
		STAGED_ARITIES = {}
		STAGED_ARGS = {}
	end
	STAGED_BUSY = false
end

local DELIVER1 = Courier.Deliver1
local UNHANDLED = Courier.Unhandled
local function MakeEvent(Name: string, Fields: { string }?): Courier.Event
	if Fields == nil then
		return Courier.Event(Name, function(): { [string]: unknown }
			return {}
		end, function()
		end)
	end
	local Count = #Fields
	return Courier.Event(Name, function(...: any): { [string]: unknown }
		local Args: { [string]: unknown } = {}
		local Values = table.pack(...)
		for Index = 1, Count do
			Args[Fields[Index]] = Values[Index]
		end
		return Args
	end, function(Args: { [string]: unknown })
		local Values: { unknown } = table.create(Count)
		for Index = 1, Count do
			Values[Index] = Args[Fields[Index]]
		end
		return table.unpack(Values, 1, Count)
	end)
end
local EVENTS: { [string]: Courier.Event } = {}
local RECEIVED = {
	"Booleans",
	"Entities",
	"Vectors",
	"Strings",
	"Mixed",
	"SingleValue",
}
local function Receiver(Name: string, Fields: { string }?): any
	local Handlers: any = SERVER_HANDLERS
	return {
		On = function(Handler: any): () -> ()
			Handlers[Name] = Handler
			return function()
				if Handlers[Name] == Handler then
					Handlers[Name] = nil
				end
			end
		end,
		AddMiddleware = function(Middleware: any): () -> ()
			local Record = EVENTS[Name]
			if Record == nil then
				Record = MakeEvent(Name, Fields)
				EVENTS[Name] = Record
			end
			return Record:AddMiddleware(Middleware)
		end,
	}
end

@native
local function ReadBooleans(Source: buffer, Cursor: number, ByteCursor: number, Head: number, Sender: Player): (number, number, number)
	if Cursor + 3 > ByteCursor * 8 then
		return -1, 0, 0
	end
	Cursor += 3
	Cursor = bit32.band(Cursor + 7, 0xFFFFFFF8)
	if 1000 > ByteCursor * 8 - Cursor then
		return -1, 0, 0
	end
	local T1 = table.create(1000) :: any
	local N2 = 1000 // 8
	do
		local B3 = Cursor // 8 - 1
		for P7 = 1, N2 do
			local R5 = buffer.readu8(Source, B3 + P7)
			local E6 = P7 * 8
			T1[E6 - 7] = bit32.btest(R5, 0x1)
			T1[E6 - 6] = bit32.btest(R5, 0x2)
			T1[E6 - 5] = bit32.btest(R5, 0x4)
			T1[E6 - 4] = bit32.btest(R5, 0x8)
			T1[E6 - 3] = bit32.btest(R5, 0x10)
			T1[E6 - 2] = bit32.btest(R5, 0x20)
			T1[E6 - 1] = bit32.btest(R5, 0x40)
			T1[E6] = bit32.btest(R5, 0x80)
		end
	end
	Cursor += N2 * 8
	for I8 = N2 * 8 + 1, 1000 do
		local V9: boolean
		do
			local Byte = Cursor // 8
			local Shift = bit32.band(Cursor, 7)
			local A0 = buffer.readu32(Source, Byte)
			local W0 = bit32.rshift(A0, Shift)
			V9 = bit32.btest(W0, 0x1)
		end
		Cursor += 1
		T1[I8] = V9
	end
	local Handler = SERVER_HANDLERS.Booleans
	if Handler then
		local N12 = STAGED_COUNT + 1
		STAGED_COUNT = N12
		STAGED_FNS[N12] = DELIVER1
		STAGED_ARITIES[N12] = 4
		local K13 = STAGED_ARG_COUNT
		STAGED_ARGS[K13 + 1] = EVENTS.Booleans
		STAGED_ARGS[K13 + 2] = Handler
		STAGED_ARGS[K13 + 3] = Sender
		STAGED_ARGS[K13 + 4] = T1
		STAGED_ARG_COUNT = K13 + 4
	else
		local N10 = STAGED_COUNT + 1
		STAGED_COUNT = N10
		STAGED_FNS[N10] = UNHANDLED
		STAGED_ARITIES[N10] = 1
		local K11 = STAGED_ARG_COUNT + 1
		STAGED_ARG_COUNT = K11
		STAGED_ARGS[K11] = "Booleans"
	end
	return Cursor, ByteCursor, 0
end

@native
local function ReadEntities(Source: buffer, Cursor: number, ByteCursor: number, Head: number, Sender: Player): (number, number, number)
	if Cursor + 3 > ByteCursor * 8 then
		return -1, 0, 0
	end
	Cursor += 3
	Cursor = bit32.band(Cursor + 7, 0xFFFFFFF8)
	if 100 * 48 > ByteCursor * 8 - Cursor then
		return -1, 0, 0
	end
	local T1 = table.create(100) :: any
	local B3 = Cursor // 8 - 6
	for I2 = 1, 100 do
		local Byte = B3 + I2 * 6
		local V4: number = buffer.readu8(Source, Byte + 3)
		local V5: number = buffer.readu8(Source, Byte + 2)
		local V6: number = buffer.readu8(Source, Byte + 1)
		local V7: number = buffer.readu8(Source, Byte)
		local V8: number = buffer.readu8(Source, Byte + 4)
		local V9: number = buffer.readu8(Source, Byte + 5)
		T1[I2] = { id = V4, x = V5, y = V6, z = V7, orientation = V8, animation = V9 }
	end
	Cursor += 100 * 48
	local Handler = SERVER_HANDLERS.Entities
	if Handler then
		local N18 = STAGED_COUNT + 1
		STAGED_COUNT = N18
		STAGED_FNS[N18] = DELIVER1
		STAGED_ARITIES[N18] = 4
		local K19 = STAGED_ARG_COUNT
		STAGED_ARGS[K19 + 1] = EVENTS.Entities
		STAGED_ARGS[K19 + 2] = Handler
		STAGED_ARGS[K19 + 3] = Sender
		STAGED_ARGS[K19 + 4] = T1
		STAGED_ARG_COUNT = K19 + 4
	else
		local N16 = STAGED_COUNT + 1
		STAGED_COUNT = N16
		STAGED_FNS[N16] = UNHANDLED
		STAGED_ARITIES[N16] = 1
		local K17 = STAGED_ARG_COUNT + 1
		STAGED_ARG_COUNT = K17
		STAGED_ARGS[K17] = "Entities"
	end
	return Cursor, ByteCursor, 0
end

@native
local function ReadVectors(Source: buffer, Cursor: number, ByteCursor: number, Head: number, Sender: Player): (number, number, number)
	if Cursor + 3 > ByteCursor * 8 then
		return -1, 0, 0
	end
	Cursor += 3
	if 100 * 43 > ByteCursor * 8 - Cursor then
		return -1, 0, 0
	end
	local T1 = table.create(100) :: any
	local B3 = 0
	for I2 = 1, 100 do
		local Byte = Cursor // 8
		local Shift = bit32.band(Cursor, 7)
		local A0 = buffer.readu32(Source, Byte)
		local Back = 31 - Shift
		local A1 = buffer.readu32(Source, Byte + 4)
		local W0 = bit32.bor(bit32.rshift(A0, Shift), bit32.lshift(bit32.lshift(A1, Back), 1))
		local W1 = bit32.rshift(A1, Shift)
		local V7: number = W0
		local V8: number = bit32.band(W1, 0x7FF)
		local R11: number = V7 + V8 * 4294967296
		local Q12 = math.floor(R11 * 6.103143118706134e-5)
		local Q13 = math.floor(Q12 * 6.103143118706134e-5)
		local V4: number = (R11 - Q12 * 16385) * 0.25 - 2048
		local V5: number = (Q12 - Q13 * 16385) * 0.25 - 2048
		local V6: number = Q13 * 0.25 - 2048
		B3 = math.max(B3, R11 - 4398851866624)
		Cursor += 43
		T1[I2] = Vector3.new(V4, V5, V6)
	end
	if B3 > 0 then
		return -1, 0, 0
	end
	local Handler = SERVER_HANDLERS.Vectors
	if Handler then
		local N16 = STAGED_COUNT + 1
		STAGED_COUNT = N16
		STAGED_FNS[N16] = DELIVER1
		STAGED_ARITIES[N16] = 4
		local K17 = STAGED_ARG_COUNT
		STAGED_ARGS[K17 + 1] = EVENTS.Vectors
		STAGED_ARGS[K17 + 2] = Handler
		STAGED_ARGS[K17 + 3] = Sender
		STAGED_ARGS[K17 + 4] = T1
		STAGED_ARG_COUNT = K17 + 4
	else
		local N14 = STAGED_COUNT + 1
		STAGED_COUNT = N14
		STAGED_FNS[N14] = UNHANDLED
		STAGED_ARITIES[N14] = 1
		local K15 = STAGED_ARG_COUNT + 1
		STAGED_ARG_COUNT = K15
		STAGED_ARGS[K15] = "Vectors"
	end
	return Cursor, ByteCursor, 0
end

@native
local function ReadStrings(Source: buffer, Cursor: number, ByteCursor: number, Head: number, Sender: Player): (number, number, number)
	if Cursor + 3 > ByteCursor * 8 then
		return -1, 0, 0
	end
	Cursor += 3
	if 100 * 6 > ByteCursor * 8 - Cursor then
		return -1, 0, 0
	end
	local T1 = table.create(100) :: any
	local H3 = (Cursor + 100 * 6 + 7) // 8
	for I4 = 1, 100 // 4 do
		local Byte = Cursor // 8
		local Shift = bit32.band(Cursor, 7)
		local A0 = buffer.readu32(Source, Byte)
		local W0 = bit32.rshift(A0, Shift)
		local S5 = bit32.band(W0, 0x3F)
		local S6 = bit32.extract(W0, 6, 6)
		local S7 = bit32.extract(W0, 12, 6)
		local S8 = bit32.extract(W0, 18, 6)
		Cursor += 24
		if math.max(S5, S6, S7, S8) > 32 or S5 + S6 + S7 + S8 > ByteCursor - H3 then
			return -1, 0, 0
		end
		ByteCursor -= S5
		local V9 = buffer.readstring(Source, ByteCursor, S5)
		T1[I4 * 4 - 3] = V9
		ByteCursor -= S6
		local V10 = buffer.readstring(Source, ByteCursor, S6)
		T1[I4 * 4 - 2] = V10
		ByteCursor -= S7
		local V11 = buffer.readstring(Source, ByteCursor, S7)
		T1[I4 * 4 - 1] = V11
		ByteCursor -= S8
		local V12 = buffer.readstring(Source, ByteCursor, S8)
		T1[I4 * 4] = V12
	end
	for I2 = 100 // 4 * 4 + 1, 100 do
		local V13: number
		do
			local Byte = Cursor // 8
			local Shift = bit32.band(Cursor, 7)
			local A0 = buffer.readu32(Source, Byte)
			local W0 = bit32.rshift(A0, Shift)
			V13 = bit32.band(W0, 0x3F)
			if V13 > 32 then
				return -1, 0, 0
			end
		end
		Cursor += 6
		if V13 > ByteCursor - H3 then
			return -1, 0, 0
		end
		ByteCursor -= V13
		local T14 = buffer.readstring(Source, ByteCursor, V13)
		T1[I2] = T14
	end
	local Handler = SERVER_HANDLERS.Strings
	if Handler then
		local N18 = STAGED_COUNT + 1
		STAGED_COUNT = N18
		STAGED_FNS[N18] = DELIVER1
		STAGED_ARITIES[N18] = 4
		local K19 = STAGED_ARG_COUNT
		STAGED_ARGS[K19 + 1] = EVENTS.Strings
		STAGED_ARGS[K19 + 2] = Handler
		STAGED_ARGS[K19 + 3] = Sender
		STAGED_ARGS[K19 + 4] = T1
		STAGED_ARG_COUNT = K19 + 4
	else
		local N16 = STAGED_COUNT + 1
		STAGED_COUNT = N16
		STAGED_FNS[N16] = UNHANDLED
		STAGED_ARITIES[N16] = 1
		local K17 = STAGED_ARG_COUNT + 1
		STAGED_ARG_COUNT = K17
		STAGED_ARGS[K17] = "Strings"
	end
	return Cursor, ByteCursor, 0
end

@native
local function ReadMixed(Source: buffer, Cursor: number, ByteCursor: number, Sender: Player): (number, number, number)
	if Cursor + 127 > ByteCursor * 8 then
		return -1, 0, 0
	end
	local V1: number, V2: number, V3: number, V4: number, V5: number, V6: number, V7: number, V8: number, V9: number, V10: boolean, V11: number, V12: number, V13: number, V14: number, V15: number, V16: number
	do
		local Byte = Cursor // 8
		local Shift = bit32.band(Cursor, 7)
		local A0 = buffer.readu32(Source, Byte)
		local Back = 31 - Shift
		local A1 = buffer.readu32(Source, Byte + 4)
		local A2 = buffer.readu32(Source, Byte + 8)
		local A3 = buffer.readu32(Source, Byte + 12)
		local A4 = buffer.readu8(Source, Byte + 16)
		local W0 = bit32.bor(bit32.rshift(A0, Shift), bit32.lshift(bit32.lshift(A1, Back), 1))
		local W1 = bit32.rshift(A1, Shift)
		local W2 = bit32.rshift(A2, Shift)
		local W3 = bit32.bor(bit32.rshift(A3, Shift), bit32.lshift(bit32.lshift(A4, Back), 1))
		local O4 = Shift + 4
		local O15 = Shift + 15
		V1 = bit32.extract(W0, 20, 8)
		V2 = bit32.extract(W0, 12, 8)
		V10 = bit32.btest(W0, 0x8)
		V11 = bit32.extract(W0, 4, 8)
		V12 = bit32.bor(bit32.rshift(W0, 28), bit32.lshift(bit32.band(W1, 0xF), 4))
		V13 = bit32.bor(bit32.rshift(A2, O15), bit32.lshift(A3, 32 - O15))
		V14 = bit32.extract(W3, 15, 16)
		V15 = bit32.bor(bit32.rshift(A1, O4), bit32.lshift(A2, 32 - O4))
		V16 = bit32.extract(W2, 4, 11)
		local R26: number = V13 + V14 * 4294967296
		local Q27 = math.floor(R26 * 6.103143118706134e-5)
		local Q28 = math.floor(Q27 * 6.103143118706134e-5)
		local Q29 = math.floor(Q28 * 6.103143118706134e-5)
		local R30: number = V15 + V16 * 4294967296
		local Q31 = math.floor(R30 * 6.103143118706134e-5)
		local Q32 = math.floor(Q31 * 6.103143118706134e-5)
		V3 = (R26 - Q27 * 16385) * 0.25 - 2048
		V4 = (R30 - Q31 * 16385) * 0.25 - 2048
		V5 = (Q31 - Q32 * 16385) * 0.25 - 2048
		V6 = Q32 * 0.25 - 2048
		V7 = (Q27 - Q28 * 16385) * 0.25 - 2048
		V8 = (Q28 - Q29 * 16385) * 0.25 - 2048
		V9 = Q29
		if math.max(R26 - 145162111598624, R30 - 4398851866624) > 0 then
			return -1, 0, 0
		end
	end
	Cursor += 127
	if V9 > ByteCursor - (Cursor + 7) // 8 then
		return -1, 0, 0
	end
	ByteCursor -= V9
	local T17 = buffer.readstring(Source, ByteCursor, V9)
	local Handler = SERVER_HANDLERS.Mixed
	if Handler then
		local N35 = STAGED_COUNT + 1
		STAGED_COUNT = N35
		STAGED_FNS[N35] = DELIVER1
		STAGED_ARITIES[N35] = 4
		local K36 = STAGED_ARG_COUNT
		STAGED_ARGS[K36 + 1] = EVENTS.Mixed
		STAGED_ARGS[K36 + 2] = Handler
		STAGED_ARGS[K36 + 3] = Sender
		STAGED_ARGS[K36 + 4] = { id = V1, health = V2, position = Vector3.new(V3, V4, V5), velocity = Vector3.new(V6, V7, V8), name = T17, isRunning = V10, animation = V11, team = V12 }
		STAGED_ARG_COUNT = K36 + 4
	else
		local N33 = STAGED_COUNT + 1
		STAGED_COUNT = N33
		STAGED_FNS[N33] = UNHANDLED
		STAGED_ARITIES[N33] = 1
		local K34 = STAGED_ARG_COUNT + 1
		STAGED_ARG_COUNT = K34
		STAGED_ARGS[K34] = "Mixed"
	end
	return Cursor, ByteCursor, 0
end

local RELIABLE_ON_SERVER_IDS: { number } = { 0, 3, 1, 5, 0, 4, 2, 6 }

@native
local function ReadReliableOnServer(Frame: buffer, Sender: Player, Received: { any }?): boolean
	local Length = buffer.len(Frame)
	if Length == 0 then
		return true
	end
	local Source = READ_SCRATCH
	local ScratchLen = READ_SCRATCH_LEN
	READ_SCRATCH = EMPTY
	READ_SCRATCH_LEN = 0
	if Length + READ_PAD > ScratchLen then
		ScratchLen = math.max(Length + READ_PAD, ScratchLen * 2)
		Source = buffer.create(ScratchLen)
	end
	if Length > INLINE_COPY_MAX then
		buffer.copy(Source, 0, Frame, 0, Length)
	elseif Length > 7 then
		local C1 = 0
		local C2 = Length - 32
		while C1 <= C2 do
			Copy32(Source, C1, Frame, C1)
			C1 += 32
		end
		local C3 = Length - 8
		while C1 <= C3 do
			buffer.writef64(Source, C1, buffer.readf64(Frame, C1))
			C1 += 8
		end
		if C1 < Length then
			buffer.writef64(Source, Length - 8, buffer.readf64(Frame, Length - 8))
		end
	elseif Length > 3 then
		buffer.writeu32(Source, 0, buffer.readu32(Frame, 0))
		buffer.writeu32(Source, Length - 4, buffer.readu32(Frame, Length - 4))
	elseif Length > 1 then
		buffer.writeu16(Source, 0, buffer.readu16(Frame, 0))
		buffer.writeu8(Source, Length - 1, buffer.readu8(Frame, Length - 1))
	else
		buffer.writeu8(Source, 0, buffer.readu8(Frame, 0))
	end
	buffer.writef64(Source, Length, 0)
	buffer.writef64(Source, Length + 8, 0)
	buffer.writef64(Source, Length + 16, 0)
	local Cursor = 0
	local ByteCursor = Length
	local Ids = RELIABLE_ON_SERVER_IDS
	if STAGED_BUSY then
		STAGED_FNS = {}
		STAGED_ARITIES = {}
		STAGED_ARGS = {}
		STAGED_BUSY = false
	end
	STAGED_COUNT = 0
	STAGED_ARG_COUNT = 0
	local Valid = true
	while Cursor + 2 <= ByteCursor * 8 do
		local Byte = Cursor // 8
		local Shift = bit32.band(Cursor, 7)
		local A0 = buffer.readu32(Source, Byte)
		local W0 = bit32.rshift(A0, Shift)
		local Tag: number = Ids[bit32.band(W0, 0x7) + 1]
		if Tag == 0 then
			break
		end
		if Tag <= 3 then
			if Tag == 1 then
				Cursor, ByteCursor = ReadBooleans(Source, Cursor, ByteCursor, W0, Sender)
				if Cursor < 0 then
					Valid = false
					break
				end
			elseif Tag == 2 then
				Cursor, ByteCursor = ReadEntities(Source, Cursor, ByteCursor, W0, Sender)
				if Cursor < 0 then
					Valid = false
					break
				end
			else
				Cursor, ByteCursor = ReadVectors(Source, Cursor, ByteCursor, W0, Sender)
				if Cursor < 0 then
					Valid = false
					break
				end
			end
		else
			if Tag == 4 then
				Cursor, ByteCursor = ReadStrings(Source, Cursor, ByteCursor, W0, Sender)
				if Cursor < 0 then
					Valid = false
					break
				end
			elseif Tag == 5 then
				Cursor, ByteCursor = ReadMixed(Source, Cursor, ByteCursor, Sender)
				if Cursor < 0 then
					Valid = false
					break
				end
			else
				if Cursor + 11 > ByteCursor * 8 then
					Valid = false
					break
				end
				local Handler = SERVER_HANDLERS.SingleValue
				if Handler then
					local N7 = STAGED_COUNT + 1
					STAGED_COUNT = N7
					STAGED_FNS[N7] = DELIVER1
					STAGED_ARITIES[N7] = 4
					local K8 = STAGED_ARG_COUNT
					STAGED_ARGS[K8 + 1] = EVENTS.SingleValue
					STAGED_ARGS[K8 + 2] = Handler
					STAGED_ARGS[K8 + 3] = Sender
					STAGED_ARGS[K8 + 4] = bit32.extract(W0, 3, 8)
					STAGED_ARG_COUNT = K8 + 4
				else
					local N5 = STAGED_COUNT + 1
					STAGED_COUNT = N5
					STAGED_FNS[N5] = UNHANDLED
					STAGED_ARITIES[N5] = 1
					local K6 = STAGED_ARG_COUNT + 1
					STAGED_ARG_COUNT = K6
					STAGED_ARGS[K6] = "SingleValue"
				end
				Cursor += 11
			end
		end
	end
	if Valid then
		local E9 = (Cursor + 7) // 8
		if E9 ~= ByteCursor or Cursor < ByteCursor * 8 and bit32.rshift(buffer.readu8(Source, E9 - 1), bit32.band(Cursor, 7)) ~= 0 then
			Valid = false
		end
	end
	if Length <= KEPT_SCRATCH_FRAME then
		READ_SCRATCH = Source
		READ_SCRATCH_LEN = ScratchLen
	end
	if Valid then
		if STAGED_COUNT > 0 then
			ReplayApi()
		end
		return true
	else
		if STAGED_COUNT > 0 then
			DropStaged()
		end
		return false
	end
end

local function ReadUnreliableOnServer(Frame: buffer): boolean
	return buffer.len(Frame) == 0
end

export type Api = {
	Booleans: { On: (Handler: (Sender: Player, Data: { boolean }) -> ()) -> () -> (), AddMiddleware: (Middleware: (Call: Call<"Booleans">) -> ()) -> () -> () },
	Entities: { On: (Handler: (Sender: Player, Data: { Entity }) -> ()) -> () -> (), AddMiddleware: (Middleware: (Call: Call<"Entities">) -> ()) -> () -> () },
	Vectors: { On: (Handler: (Sender: Player, Data: { Vector3 }) -> ()) -> () -> (), AddMiddleware: (Middleware: (Call: Call<"Vectors">) -> ()) -> () -> () },
	Strings: { On: (Handler: (Sender: Player, Data: { string }) -> ()) -> () -> (), AddMiddleware: (Middleware: (Call: Call<"Strings">) -> ()) -> () -> () },
	Mixed: { On: (Handler: (Sender: Player, Data: MixedStruct) -> ()) -> () -> (), AddMiddleware: (Middleware: (Call: Call<"Mixed">) -> ()) -> () -> () },
	SingleValue: { On: (Handler: (Sender: Player, Data: number) -> ()) -> () -> (), AddMiddleware: (Middleware: (Call: Call<"SingleValue">) -> ()) -> () -> () },
	AddMiddleware: (Middleware: (Call: Calls) -> ()) -> () -> (),
}

local API: Api = {} :: any
API.Booleans = Receiver("Booleans", { "Data" })
API.Entities = Receiver("Entities", { "Data" })
API.Vectors = Receiver("Vectors", { "Data" })
API.Strings = Receiver("Strings", { "Data" })
API.Mixed = Receiver("Mixed", { "Data" })
API.SingleValue = Receiver("SingleValue", { "Data" })
API.AddMiddleware = function(Middleware: (Call: Calls) -> ()): () -> ()
	local Removers: { () -> () } = {}
	for Index, Name in RECEIVED do
		Removers[Index] = (API :: any)[Name].AddMiddleware(Middleware)
	end
	return function()
		for Index = 1, #Removers do
			Removers[Index]()
		end
	end
end

Courier.BindServer({
	NewStream = NewStream,
	IsEmpty = IsEmpty,
	Finish = Finish,
	ReadReliableOnServer = ReadReliableOnServer,
	ReadUnreliableOnServer = ReadUnreliableOnServer,
	SchemaHash = 0x6C4CE538,
})

return API
