--!native
--!optimize 2
-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- SchemaCompiler — transforms a schema dictionary into a deterministic ordered structure.

local Types = require(script.Parent.Parent.Types)

-- [ Types ]

export type FieldDef = {
	name: string,
	type: Types.Type<any>,
	offset: number, -- Byte offset in the state buffer (only for fixed-size schemas)
	index: number, -- 0-based field index used for bitmask operations
}

export type CompiledSchema = {
	fields: { FieldDef },
	fixedSize: number?, -- nil if any field is variable-sized
	fieldCount: number,
	fieldsByName: { [string]: FieldDef }, -- O(1) lookup for runtime access
	compressionProfile: Types.CompressionProfile,
	encoder: ((b: buffer, offset: number, data: { [string]: any }) -> ())?, -- compiled fast-path encoder
	decoder: ((b: buffer, offset: number, callback: (...any) -> ()) -> ())?, -- zero-allocation callback decoder
	tableDecoder: ((b: buffer, offset: number, bufLen: number) -> ({ [string]: any }?, number))?,
	dynamicEncoder: ((b: buffer, offset: number, data: { [string]: any }) -> number)?,
	sizeCalculator: ((data: { [string]: any }) -> number)?,
	decodeSafe: boolean?, -- true only when every field uses a built-in bounds-checked non-throwing type
}

-- ordered by frequency in mixed schemas so hot branches run first under native codegen
local OP_U8 = 1
local OP_BOOL = 2
local OP_STRING8 = 3
local OP_CUSTOM_FIXED = 4
local OP_CUSTOM_VAR = 5
local OP_U16 = 6
local OP_U32 = 7
local OP_I8 = 8
local OP_I16 = 9
local OP_I32 = 10
local OP_STRING16 = 11

local SchemaCompiler = {}

-- [ Private ]

-- arrays (except built-ins marked _decodeSafe), maps, optionals, structs, and custom types stay false so Packet keeps pcall around them
local function isDecodeSafeType(typeInfo: Types.Type<any>): boolean
	return typeInfo._decodeSafe == true
		or typeInfo == Types.u8
		or typeInfo == Types.u16
		or typeInfo == Types.u32
		or typeInfo == Types.i8
		or typeInfo == Types.i16
		or typeInfo == Types.i32
		or typeInfo == Types.bool
		or typeInfo == Types.u4
		or typeInfo == Types.f16
		or typeInfo == Types.f32
		or typeInfo == Types.f64
		or typeInfo == Types.string8
		or typeInfo == Types.string16
		or typeInfo == Types.Vector3F16
		or typeInfo == Types.Vector3
end

local function classifyOp(typeInfo: Types.Type<any>): number
	if typeInfo == Types.u8 then
		return OP_U8
	elseif typeInfo == Types.bool then
		return OP_BOOL
	elseif typeInfo == Types.string8 then
		return OP_STRING8
	elseif typeInfo == Types.u16 then
		return OP_U16
	elseif typeInfo == Types.u32 then
		return OP_U32
	elseif typeInfo == Types.i8 then
		return OP_I8
	elseif typeInfo == Types.i16 then
		return OP_I16
	elseif typeInfo == Types.i32 then
		return OP_I32
	elseif typeInfo == Types.string16 then
		return OP_STRING16
	elseif typeInfo.isFixed then
		return OP_CUSTOM_FIXED
	else
		return OP_CUSTOM_VAR
	end
end

-- non-nil placeholder keeps every field key allocated in the cloned hash part
-- never mutate the returned template after compile
local function buildTemplate(fields: { FieldDef }): { [string]: any }
	local template: { [string]: any } = {}
	for _, field in fields do
		template[field.name] = false
	end
	return template
end

--[[
	Generates a specialized encoder closure for fixed-size schemas.
	
	We use direct builtin calls to ensure the Luau compiler can apply its default 
	Global Import and FASTCALL optimizations. This avoids the overhead of 
	manual localization which can sometimes hinder these built-in VM paths.
]]
local function buildFixedEncoder(fields: { FieldDef }): (b: buffer, offset: number, data: { [string]: any }) -> ()
	local count = #fields

	if count == 0 then
		return function() end
	elseif count == 1 then
		local f1 = fields[1]
		local name1, write1 = f1.name, f1.type.write
		-- SingleValue hot path uses direct buffer.writeu8 so codegen emits FASTCALL3
		if f1.type == Types.u8 then
			return function(b: buffer, offset: number, data: { [string]: any })
				buffer.writeu8(b, offset, data[name1])
			end
		end
		return function(b: buffer, offset: number, data: { [string]: any })
			write1(b, offset, data[name1])
		end
	elseif count == 2 then
		local f1, f2 = fields[1], fields[2]
		local name1, write1 = f1.name, f1.type.write
		local name2, write2, off2 = f2.name, f2.type.write, f2.offset
		return function(b: buffer, offset: number, data: { [string]: any })
			write1(b, offset, data[name1])
			write2(b, offset + off2, data[name2])
		end
	elseif count == 3 then
		local f1, f2, f3 = fields[1], fields[2], fields[3]
		local name1, write1 = f1.name, f1.type.write
		local name2, write2, off2 = f2.name, f2.type.write, f2.offset
		local name3, write3, off3 = f3.name, f3.type.write, f3.offset
		return function(b: buffer, offset: number, data: { [string]: any })
			write1(b, offset, data[name1])
			write2(b, offset + off2, data[name2])
			write3(b, offset + off3, data[name3])
		end
	elseif count == 4 then
		local f1, f2, f3, f4 = fields[1], fields[2], fields[3], fields[4]
		local name1, write1 = f1.name, f1.type.write
		local name2, write2, off2 = f2.name, f2.type.write, f2.offset
		local name3, write3, off3 = f3.name, f3.type.write, f3.offset
		local name4, write4, off4 = f4.name, f4.type.write, f4.offset
		return function(b: buffer, offset: number, data: { [string]: any })
			write1(b, offset, data[name1])
			write2(b, offset + off2, data[name2])
			write3(b, offset + off3, data[name3])
			write4(b, offset + off4, data[name4])
		end
	elseif count == 5 then
		local f1, f2, f3, f4, f5 = fields[1], fields[2], fields[3], fields[4], fields[5]
		local name1, write1 = f1.name, f1.type.write
		local name2, write2, off2 = f2.name, f2.type.write, f2.offset
		local name3, write3, off3 = f3.name, f3.type.write, f3.offset
		local name4, write4, off4 = f4.name, f4.type.write, f4.offset
		local name5, write5, off5 = f5.name, f5.type.write, f5.offset
		return function(b: buffer, offset: number, data: { [string]: any })
			write1(b, offset, data[name1])
			write2(b, offset + off2, data[name2])
			write3(b, offset + off3, data[name3])
			write4(b, offset + off4, data[name4])
			write5(b, offset + off5, data[name5])
		end
	elseif count == 6 then
		local f1, f2, f3, f4, f5, f6 = fields[1], fields[2], fields[3], fields[4], fields[5], fields[6]
		local name1, write1 = f1.name, f1.type.write
		local name2, write2, off2 = f2.name, f2.type.write, f2.offset
		local name3, write3, off3 = f3.name, f3.type.write, f3.offset
		local name4, write4, off4 = f4.name, f4.type.write, f4.offset
		local name5, write5, off5 = f5.name, f5.type.write, f5.offset
		local name6, write6, off6 = f6.name, f6.type.write, f6.offset
		return function(b: buffer, offset: number, data: { [string]: any })
			write1(b, offset, data[name1])
			write2(b, offset + off2, data[name2])
			write3(b, offset + off3, data[name3])
			write4(b, offset + off4, data[name4])
			write5(b, offset + off5, data[name5])
			write6(b, offset + off6, data[name6])
		end
	end

	local names = table.create(count)
	local ops = table.create(count)
	local writes = table.create(count)
	local offsets = table.create(count)
	for i, field in fields do
		names[i] = field.name
		ops[i] = classifyOp(field.type)
		writes[i] = field.type.write
		offsets[i] = field.offset
	end

	return function(b: buffer, offset: number, data: { [string]: any })
		for i = 1, count do
			local op = ops[i]
			local pos = offset + offsets[i]
			local val = data[names[i]]
			if op == OP_U8 then
				buffer.writeu8(b, pos, val)
			elseif op == OP_BOOL then
				buffer.writeu8(b, pos, val and 1 or 0)
			elseif op == OP_U16 then
				buffer.writeu16(b, pos, val)
			elseif op == OP_U32 then
				buffer.writeu32(b, pos, val)
			elseif op == OP_I8 then
				buffer.writei8(b, pos, val)
			elseif op == OP_I16 then
				buffer.writei16(b, pos, val)
			elseif op == OP_I32 then
				buffer.writei32(b, pos, val)
			else
				writes[i](b, pos, val)
			end
		end
	end
end

local function buildFixedTableDecoder(
	fields: { FieldDef },
	totalFixed: number
): (b: buffer, offset: number, bufLen: number) -> ({ [string]: any }?, number)
	local count = #fields

	if count == 0 then
		return function(_: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
			if not (offset >= 0 and offset <= bufLen) then
				return nil, 0
			end
			return {}, 0
		end
	elseif count == 1 then
		local f1 = fields[1]
		local name1, read1 = f1.name, f1.type.read
		-- SingleValue hot path uses direct buffer.readu8 so codegen emits FASTCALL2
		if f1.type == Types.u8 then
			return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
				if not (offset >= 0 and offset + 1 <= bufLen) then
					return nil, 0
				end
				return { [name1] = buffer.readu8(b, offset) }, 1
			end
		end
		return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
			if not (offset >= 0 and offset + totalFixed <= bufLen) then
				return nil, 0
			end
			return { [name1] = read1(b, offset) }, totalFixed
		end
	elseif count == 2 then
		local f1, f2 = fields[1], fields[2]
		local name1, read1 = f1.name, f1.type.read
		local name2, read2, off2 = f2.name, f2.type.read, f2.offset
		return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
			if not (offset >= 0 and offset + totalFixed <= bufLen) then
				return nil, 0
			end
			return { [name1] = read1(b, offset), [name2] = read2(b, offset + off2) }, totalFixed
		end
	elseif count == 3 then
		local f1, f2, f3 = fields[1], fields[2], fields[3]
		local name1, read1 = f1.name, f1.type.read
		local name2, read2, off2 = f2.name, f2.type.read, f2.offset
		local name3, read3, off3 = f3.name, f3.type.read, f3.offset
		return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
			if not (offset >= 0 and offset + totalFixed <= bufLen) then
				return nil, 0
			end
			return {
				[name1] = read1(b, offset),
				[name2] = read2(b, offset + off2),
				[name3] = read3(b, offset + off3),
			},
				totalFixed
		end
	elseif count == 4 then
		local f1, f2, f3, f4 = fields[1], fields[2], fields[3], fields[4]
		local name1, read1 = f1.name, f1.type.read
		local name2, read2, off2 = f2.name, f2.type.read, f2.offset
		local name3, read3, off3 = f3.name, f3.type.read, f3.offset
		local name4, read4, off4 = f4.name, f4.type.read, f4.offset
		return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
			if not (offset >= 0 and offset + totalFixed <= bufLen) then
				return nil, 0
			end
			return {
				[name1] = read1(b, offset),
				[name2] = read2(b, offset + off2),
				[name3] = read3(b, offset + off3),
				[name4] = read4(b, offset + off4),
			},
				totalFixed
		end
	elseif count == 5 then
		local f1, f2, f3, f4, f5 = fields[1], fields[2], fields[3], fields[4], fields[5]
		local name1, read1 = f1.name, f1.type.read
		local name2, read2, off2 = f2.name, f2.type.read, f2.offset
		local name3, read3, off3 = f3.name, f3.type.read, f3.offset
		local name4, read4, off4 = f4.name, f4.type.read, f4.offset
		local name5, read5, off5 = f5.name, f5.type.read, f5.offset
		return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
			if not (offset >= 0 and offset + totalFixed <= bufLen) then
				return nil, 0
			end
			return {
				[name1] = read1(b, offset),
				[name2] = read2(b, offset + off2),
				[name3] = read3(b, offset + off3),
				[name4] = read4(b, offset + off4),
				[name5] = read5(b, offset + off5),
			},
				totalFixed
		end
	elseif count == 6 then
		local f1, f2, f3, f4, f5, f6 = fields[1], fields[2], fields[3], fields[4], fields[5], fields[6]
		local name1, read1 = f1.name, f1.type.read
		local name2, read2, off2 = f2.name, f2.type.read, f2.offset
		local name3, read3, off3 = f3.name, f3.type.read, f3.offset
		local name4, read4, off4 = f4.name, f4.type.read, f4.offset
		local name5, read5, off5 = f5.name, f5.type.read, f5.offset
		local name6, read6, off6 = f6.name, f6.type.read, f6.offset
		return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
			if not (offset >= 0 and offset + totalFixed <= bufLen) then
				return nil, 0
			end
			return {
				[name1] = read1(b, offset),
				[name2] = read2(b, offset + off2),
				[name3] = read3(b, offset + off3),
				[name4] = read4(b, offset + off4),
				[name5] = read5(b, offset + off5),
				[name6] = read6(b, offset + off6),
			},
				totalFixed
		end
	end

	local template = buildTemplate(fields)
	local names = table.create(count)
	local ops = table.create(count)
	local reads = table.create(count)
	local offsets = table.create(count)
	for i, field in fields do
		names[i] = field.name
		ops[i] = classifyOp(field.type)
		reads[i] = field.type.read
		offsets[i] = field.offset
	end

	return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
		if not (offset >= 0 and offset + totalFixed <= bufLen) then
			return nil, 0
		end
		local data = table.clone(template)
		for i = 1, count do
			local op = ops[i]
			local pos = offset + offsets[i]
			if op == OP_U8 then
				data[names[i]] = buffer.readu8(b, pos)
			elseif op == OP_BOOL then
				data[names[i]] = buffer.readu8(b, pos) ~= 0
			elseif op == OP_U16 then
				data[names[i]] = buffer.readu16(b, pos)
			elseif op == OP_U32 then
				data[names[i]] = buffer.readu32(b, pos)
			elseif op == OP_I8 then
				data[names[i]] = buffer.readi8(b, pos)
			elseif op == OP_I16 then
				data[names[i]] = buffer.readi16(b, pos)
			elseif op == OP_I32 then
				data[names[i]] = buffer.readi32(b, pos)
			else
				data[names[i]] = reads[i](b, pos)
			end
		end
		return data, totalFixed
	end
end

local function buildDynamicSizeCalculator(fields: { FieldDef }): (data: { [string]: any }) -> number
	local fixedBaseSize = 0
	local varFields: { FieldDef } = {}

	for _, field in fields do
		if field.type.isFixed then
			fixedBaseSize += field.type.size
		else
			table.insert(varFields, field)
		end
	end

	local varCount = #varFields
	if varCount == 1 then
		local vf = varFields[1]
		local vname, vt, vgetSize = vf.name, vf.type, vf.type.getSize
		if vt == Types.string8 then
			local base = fixedBaseSize + 1
			return function(data: { [string]: any }): number
				return base + #data[vname]
			end
		elseif vt == Types.string16 then
			local base = fixedBaseSize + 2
			return function(data: { [string]: any }): number
				return base + #data[vname]
			end
		elseif fixedBaseSize == 0 then
			return function(data: { [string]: any }): number
				return vgetSize(data[vname])
			end
		else
			return function(data: { [string]: any }): number
				return fixedBaseSize + vgetSize(data[vname])
			end
		end
	elseif varCount == 2 then
		local vf1, vf2 = varFields[1], varFields[2]
		local name1, getSize1 = vf1.name, vf1.type.getSize
		local name2, getSize2 = vf2.name, vf2.type.getSize
		return function(data: { [string]: any }): number
			return fixedBaseSize + getSize1(data[name1]) + getSize2(data[name2])
		end
	end

	local varNames = table.create(varCount)
	local varGetSizes = table.create(varCount)
	for i, vf in varFields do
		varNames[i] = vf.name
		varGetSizes[i] = vf.type.getSize
	end

	return function(data: { [string]: any }): number
		local size = fixedBaseSize
		for i = 1, varCount do
			size += varGetSizes[i](data[varNames[i]])
		end
		return size
	end
end

local function buildDynamicEncoder(fields: { FieldDef }): (b: buffer, offset: number, data: { [string]: any }) -> number
	local count = #fields
	if count == 1 then
		local f1 = fields[1]
		local name1, t1 = f1.name, f1.type
		if t1 == Types.string8 then
			return function(b: buffer, offset: number, data: { [string]: any }): number
				local value = data[name1]
				local len = #value
				buffer.writeu8(b, offset, len)
				buffer.writestring(b, offset + 1, value, len)
				return 1 + len
			end
		elseif t1 == Types.string16 then
			return function(b: buffer, offset: number, data: { [string]: any }): number
				local value = data[name1]
				local len = #value
				buffer.writeu16(b, offset, len)
				buffer.writestring(b, offset + 2, value, len)
				return 2 + len
			end
		end
		local writeSpan1 = t1.writeSpan
		if writeSpan1 ~= nil then
			return function(b: buffer, offset: number, data: { [string]: any }): number
				return writeSpan1(b, offset, data[name1]) - offset
			end
		end
		local write1, getSize1 = t1.write, t1.getSize
		return function(b: buffer, offset: number, data: { [string]: any }): number
			local value = data[name1]
			write1(b, offset, value)
			return getSize1(value)
		end
	end

	local names = table.create(count)
	local ops = table.create(count)
	local writes = table.create(count)
	local writeSpans = table.create(count)
	local fixedSizes = table.create(count)
	local getSizes = table.create(count)
	for i, field in fields do
		names[i] = field.name
		ops[i] = classifyOp(field.type)
		writes[i] = field.type.write
		writeSpans[i] = field.type.writeSpan
		fixedSizes[i] = if field.type.isFixed then field.type.size else 0
		getSizes[i] = field.type.getSize
	end

	return function(b: buffer, offset: number, data: { [string]: any }): number
		local cursor = offset
		for i = 1, count do
			local op = ops[i]
			local val = data[names[i]]
			if op == OP_U8 then
				buffer.writeu8(b, cursor, val)
				cursor += 1
			elseif op == OP_BOOL then
				buffer.writeu8(b, cursor, val and 1 or 0)
				cursor += 1
			elseif op == OP_STRING8 then
				local len = #val
				buffer.writeu8(b, cursor, len)
				buffer.writestring(b, cursor + 1, val, len)
				cursor += 1 + len
			elseif op == OP_CUSTOM_FIXED then
				writes[i](b, cursor, val)
				cursor += fixedSizes[i]
			elseif op == OP_CUSTOM_VAR then
				local ws = writeSpans[i]
				if ws then
					cursor = ws(b, cursor, val)
				else
					writes[i](b, cursor, val)
					cursor += getSizes[i](val)
				end
			elseif op == OP_U16 then
				buffer.writeu16(b, cursor, val)
				cursor += 2
			elseif op == OP_U32 then
				buffer.writeu32(b, cursor, val)
				cursor += 4
			elseif op == OP_I8 then
				buffer.writei8(b, cursor, val)
				cursor += 1
			elseif op == OP_I16 then
				buffer.writei16(b, cursor, val)
				cursor += 2
			elseif op == OP_I32 then
				buffer.writei32(b, cursor, val)
				cursor += 4
			elseif op == OP_STRING16 then
				local len = #val
				buffer.writeu16(b, cursor, len)
				buffer.writestring(b, cursor + 2, val, len)
				cursor += 2 + len
			end
		end
		return cursor - offset
	end
end

local function buildDynamicTableDecoder(
	fields: { FieldDef }
): (b: buffer, offset: number, bufLen: number) -> ({ [string]: any }?, number)
	local count = #fields
	if count == 1 then
		local f1 = fields[1]
		local name1, t1 = f1.name, f1.type
		if t1 == Types.string8 then
			return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
				if not (offset >= 0 and offset + 1 <= bufLen) then
					return nil, 0
				end
				local len = buffer.readu8(b, offset)
				local endPos = offset + 1 + len
				if endPos > bufLen then
					return { [name1] = "" }, 1
				end
				return { [name1] = buffer.readstring(b, offset + 1, len) }, 1 + len
			end
		elseif t1 == Types.string16 then
			return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
				if not (offset >= 0 and offset + 2 <= bufLen) then
					return nil, 0
				end
				local len = buffer.readu16(b, offset)
				local endPos = offset + 2 + len
				if endPos > bufLen then
					return { [name1] = "" }, 2
				end
				return { [name1] = buffer.readstring(b, offset + 2, len) }, 2 + len
			end
		end
		local minSize1 = t1.size
		local readSpan1 = t1.readSpan
		if readSpan1 ~= nil then
			return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
				if not (offset >= 0 and offset + minSize1 <= bufLen) then
					return nil, 0
				end
				local val, nextCursor = readSpan1(b, offset)
				return { [name1] = val }, nextCursor - offset
			end
		end
		local read1, getSize1 = t1.read, t1.getSize
		return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
			if not (offset >= 0 and offset + minSize1 <= bufLen) then
				return nil, 0
			end
			local val = read1(b, offset)
			return { [name1] = val }, getSize1(val)
		end
	end

	local template = buildTemplate(fields)
	local names = table.create(count)
	local ops = table.create(count)
	local reads = table.create(count)
	local readSpans = table.create(count)
	local fixedSizes = table.create(count)
	local minSizes = table.create(count)
	local getSizes = table.create(count)
	for i, field in fields do
		names[i] = field.name
		ops[i] = classifyOp(field.type)
		reads[i] = field.type.read
		readSpans[i] = field.type.readSpan
		fixedSizes[i] = if field.type.isFixed then field.type.size else 0
		minSizes[i] = field.type.size
		getSizes[i] = field.type.getSize
	end

	-- check bounds per field with negated >=/<= so NaN and negative mid-loop cursors fail closed like Sanitizer.checkBounds
	return function(b: buffer, offset: number, bufLen: number): ({ [string]: any }?, number)
		if not (offset >= 0 and offset <= bufLen) then
			return nil, 0
		end
		local data = table.clone(template)
		local cursor = offset
		for i = 1, count do
			local op = ops[i]
			if op == OP_U8 then
				if not (cursor >= 0 and cursor + 1 <= bufLen) then
					return nil, 0
				end
				data[names[i]] = buffer.readu8(b, cursor)
				cursor += 1
			elseif op == OP_BOOL then
				if not (cursor >= 0 and cursor + 1 <= bufLen) then
					return nil, 0
				end
				data[names[i]] = buffer.readu8(b, cursor) ~= 0
				cursor += 1
			elseif op == OP_STRING8 then
				if not (cursor >= 0 and cursor + 1 <= bufLen) then
					return nil, 0
				end
				local len = buffer.readu8(b, cursor)
				local endPos = cursor + 1 + len
				if endPos > bufLen then
					data[names[i]] = ""
					cursor += 1
				else
					data[names[i]] = buffer.readstring(b, cursor + 1, len)
					cursor = endPos
				end
			elseif op == OP_CUSTOM_FIXED then
				local fixed = fixedSizes[i]
				if not (cursor >= 0 and cursor + fixed <= bufLen) then
					return nil, 0
				end
				data[names[i]] = reads[i](b, cursor)
				cursor += fixed
			elseif op == OP_CUSTOM_VAR then
				if not (cursor >= 0 and cursor + minSizes[i] <= bufLen) then
					return nil, 0
				end
				local rs = readSpans[i]
				if rs then
					local val, nextCursor = rs(b, cursor)
					data[names[i]] = val
					cursor = nextCursor
				else
					local val = reads[i](b, cursor)
					data[names[i]] = val
					cursor += getSizes[i](val)
				end
			elseif op == OP_U16 then
				if not (cursor >= 0 and cursor + 2 <= bufLen) then
					return nil, 0
				end
				data[names[i]] = buffer.readu16(b, cursor)
				cursor += 2
			elseif op == OP_U32 then
				if not (cursor >= 0 and cursor + 4 <= bufLen) then
					return nil, 0
				end
				data[names[i]] = buffer.readu32(b, cursor)
				cursor += 4
			elseif op == OP_I8 then
				if not (cursor >= 0 and cursor + 1 <= bufLen) then
					return nil, 0
				end
				data[names[i]] = buffer.readi8(b, cursor)
				cursor += 1
			elseif op == OP_I16 then
				if not (cursor >= 0 and cursor + 2 <= bufLen) then
					return nil, 0
				end
				data[names[i]] = buffer.readi16(b, cursor)
				cursor += 2
			elseif op == OP_I32 then
				if not (cursor >= 0 and cursor + 4 <= bufLen) then
					return nil, 0
				end
				data[names[i]] = buffer.readi32(b, cursor)
				cursor += 4
			elseif op == OP_STRING16 then
				if not (cursor >= 0 and cursor + 2 <= bufLen) then
					return nil, 0
				end
				local len = buffer.readu16(b, cursor)
				local endPos = cursor + 2 + len
				if endPos > bufLen then
					data[names[i]] = ""
					cursor += 2
				else
					data[names[i]] = buffer.readstring(b, cursor + 2, len)
					cursor = endPos
				end
			end
		end
		return data, cursor - offset
	end
end

--[[
	Generates a specialized zero-allocation decoder.
	
	Instead of returning a table (allocation), this passes raw values 
	directly to the provided callback.
]]
local function buildFixedDecoder(fields: { FieldDef }): (b: buffer, offset: number, callback: (...any) -> ()) -> ()
	local count = #fields

	if count == 0 then
		return function(_: buffer, _: number, callback: (...any) -> ())
			callback()
		end
	elseif count == 1 then
		local f1 = fields[1]
		local read1, off1 = f1.type.read, f1.offset
		return function(b: buffer, offset: number, callback: (...any) -> ())
			callback(read1(b, offset + off1))
		end
	elseif count == 2 then
		local f1, f2 = fields[1], fields[2]
		local read1, off1 = f1.type.read, f1.offset
		local read2, off2 = f2.type.read, f2.offset
		return function(b: buffer, offset: number, callback: (...any) -> ())
			callback(read1(b, offset + off1), read2(b, offset + off2))
		end
	elseif count == 3 then
		local f1, f2, f3 = fields[1], fields[2], fields[3]
		local read1, off1 = f1.type.read, f1.offset
		local read2, off2 = f2.type.read, f2.offset
		local read3, off3 = f3.type.read, f3.offset
		return function(b: buffer, offset: number, callback: (...any) -> ())
			callback(read1(b, offset + off1), read2(b, offset + off2), read3(b, offset + off3))
		end
	end

	local reads = table.create(count)
	local offsets = table.create(count)
	for i, field in fields do
		reads[i] = field.type.read
		offsets[i] = field.offset
	end

	return function(b: buffer, offset: number, callback: (...any) -> ())
		-- For 4+ fields, we use a loop to avoid accessing nil values.
		local values = table.create(count)
		for i = 1, count do
			values[i] = reads[i](b, offset + offsets[i])
		end
		callback(table.unpack(values))
	end
end

-- [ Public API ]

function SchemaCompiler.compile(schema: { [string]: Types.Type<any> }): CompiledSchema
	local fields: { FieldDef } = {}
	local isFixedSize = true
	local decodeSafe = true
	local totalFixed = 0
	local compressionProfile: Types.CompressionProfile? = nil

	for name, typeInfo in schema do
		table.insert(fields, {
			name = name,
			type = typeInfo,
			offset = 0,
			index = 0,
		})
	end

	table.sort(fields, function(a, b)
		return a.name < b.name
	end)

	local fieldsByName: { [string]: FieldDef } = {}
	local currentOffset = 0

	for i, field in fields do
		field.index = i - 1

		if not isDecodeSafeType(field.type) then
			decodeSafe = false
		end

		local fieldProfile: Types.CompressionProfile = "general"
		if field.type.compressionProfile ~= nil then
			fieldProfile = field.type.compressionProfile :: Types.CompressionProfile
		end

		if compressionProfile == nil then
			compressionProfile = fieldProfile
		elseif compressionProfile ~= fieldProfile then
			compressionProfile = "general" :: Types.CompressionProfile
		end

		if not field.type.isFixed then
			isFixedSize = false
		else
			field.offset = currentOffset
			currentOffset += field.type.size
			totalFixed += field.type.size
		end

		fieldsByName[field.name] = field
	end

	local encoder: ((b: buffer, offset: number, data: { [string]: any }) -> ())? = nil
	local decoder: ((b: buffer, offset: number, callback: (...any) -> ()) -> ())? = nil
	local tableDecoder: ((b: buffer, offset: number, bufLen: number) -> ({ [string]: any }?, number))? = nil
	local dynamicEncoder: ((b: buffer, offset: number, data: { [string]: any }) -> number)? = nil
	local sizeCalculator: ((data: { [string]: any }) -> number)? = nil

	if isFixedSize then
		encoder = buildFixedEncoder(fields)
		decoder = buildFixedDecoder(fields)
		tableDecoder = buildFixedTableDecoder(fields, totalFixed)
	else
		tableDecoder = buildDynamicTableDecoder(fields)
		dynamicEncoder = buildDynamicEncoder(fields)
		sizeCalculator = buildDynamicSizeCalculator(fields)
	end

	return {
		fields = fields,
		fixedSize = if isFixedSize then totalFixed else nil,
		fieldCount = #fields,
		fieldsByName = fieldsByName,
		compressionProfile = compressionProfile or ("general" :: Types.CompressionProfile),
		encoder = encoder,
		decoder = decoder,
		tableDecoder = tableDecoder,
		dynamicEncoder = dynamicEncoder,
		sizeCalculator = sizeCalculator,
		decodeSafe = decodeSafe,
	}
end

return SchemaCompiler
