--!native
--!optimize 2
-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- Serializer moves schema data in and out of buffers.

local SchemaCompiler = require(script.Parent.SchemaCompiler)

local Serializer = {}

function Serializer.calculateSize(compiled: SchemaCompiler.CompiledSchema, data: { [string]: any }): number
	if compiled.fixedSize then
		return compiled.fixedSize
	end

	local sizeCalculator = compiled.sizeCalculator
	if sizeCalculator then
		return sizeCalculator(data)
	end

	local size = 0
	for _, field in compiled.fields do
		size += field.type.getSize(data[field.name])
	end
	return size
end

function Serializer.encode(compiled: SchemaCompiler.CompiledSchema, data: { [string]: any }): buffer
	local size = Serializer.calculateSize(compiled, data)
	local b = buffer.create(size)
	Serializer.encodeInto(compiled, data, b, 0)
	return b
end

function Serializer.encodeInto(
	compiled: SchemaCompiler.CompiledSchema,
	data: { [string]: any },
	b: buffer,
	offset: number
): number
	if compiled.encoder then
		compiled.encoder(b, offset, data)
		return compiled.fixedSize :: number
	end

	local dynamicEncoder = compiled.dynamicEncoder
	if dynamicEncoder then
		return dynamicEncoder(b, offset, data)
	end

	local cursor = offset
	for _, field in compiled.fields do
		local value = data[field.name]
		local fieldType = field.type
		local writeSpan = fieldType.writeSpan
		if writeSpan then
			cursor = writeSpan(b, cursor, value)
		else
			fieldType.write(b, cursor, value)
			cursor += if fieldType.isFixed then fieldType.size else fieldType.getSize(value)
		end
	end
	return cursor - offset
end

function Serializer.decodeFrom(
	compiled: SchemaCompiler.CompiledSchema,
	b: buffer,
	offset: number,
	callback: ((...any) -> ())?
): ({ [string]: any }?, number)
	if not callback then
		return Serializer.decodeToTable(compiled, b, offset)
	end

	local bufLen = buffer.len(b)

	if compiled.fixedSize then
		if offset < 0 or offset + compiled.fixedSize > bufLen then
			return nil, 0
		end

		local decoder = compiled.decoder
		if decoder then
			decoder(b, offset, callback)
			return nil, compiled.fixedSize
		end

		local values = table.create(compiled.fieldCount)
		for i, field in compiled.fields do
			values[i] = field.type.read(b, offset + field.offset)
		end
		callback(table.unpack(values))
		return nil, compiled.fixedSize
	end

	if not (offset >= 0 and offset <= bufLen) then
		return nil, 0
	end

	local cursor = offset
	local decodedValues = table.create(compiled.fieldCount)

	for i, field in compiled.fields do
		local fieldType = field.type
		if not (cursor >= 0 and cursor + fieldType.size <= bufLen) then
			return nil, 0
		end

		local readSpan = fieldType.readSpan
		if readSpan then
			local val, nextCursor = readSpan(b, cursor)
			decodedValues[i] = val
			cursor = nextCursor
		else
			local val = fieldType.read(b, cursor)
			decodedValues[i] = val
			cursor += if fieldType.isFixed then fieldType.size else fieldType.getSize(val)
		end
	end

	callback(table.unpack(decodedValues))
	return nil, cursor - offset
end

function Serializer.decodeToTable(
	compiled: SchemaCompiler.CompiledSchema,
	b: buffer,
	offset: number
): ({ [string]: any }?, number)
	local bufLen = buffer.len(b)
	local tableDecoder = compiled.tableDecoder
	if tableDecoder then
		return tableDecoder(b, offset, bufLen)
	end

	if compiled.fixedSize then
		if offset < 0 or offset + compiled.fixedSize > bufLen then
			return nil, 0
		end

		local data = {}
		for _, field in compiled.fields do
			data[field.name] = field.type.read(b, offset + field.offset)
		end
		return data, compiled.fixedSize
	end

	if not (offset >= 0 and offset <= bufLen) then
		return nil, 0
	end

	local data = {}
	local cursor = offset

	for _, field in compiled.fields do
		local fieldType = field.type
		if not (cursor >= 0 and cursor + fieldType.size <= bufLen) then
			return nil, 0
		end

		local readSpan = fieldType.readSpan
		if readSpan then
			local val, nextCursor = readSpan(b, cursor)
			data[field.name] = val
			cursor = nextCursor
		else
			local val = fieldType.read(b, cursor)
			data[field.name] = val
			cursor += if fieldType.isFixed then fieldType.size else fieldType.getSize(val)
		end
	end

	return data, cursor - offset
end

function Serializer.decode(compiled: SchemaCompiler.CompiledSchema, b: buffer): { [string]: any }?
	local data, _ = Serializer.decodeToTable(compiled, b, 0)
	return data
end

return Serializer
