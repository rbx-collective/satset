local origRequire = require
local env = getfenv(0) :: any

local roblox = origRequire("@lune/roblox")
env.Vector2 = roblox.Vector2
env.Vector3 = roblox.Vector3
env.Color3 = roblox.Color3
env.CFrame = roblox.CFrame

local Sanitizer = origRequire("../src/Serialization/Sanitizer")

local serializationDir: any = {
	Sanitizer = { __module = Sanitizer },
}
local typesMod: any = {}
local rootDir: any = {
	Types = typesMod,
	Serialization = serializationDir,
}
local scriptTree = {
	Parent = serializationDir,
}
serializationDir.Parent = rootDir

env.require = function(target: any)
	if typeof(target) == "table" and target.__module then
		return target.__module
	end
	return origRequire(target)
end
env.script = scriptTree

scriptTree.Parent = rootDir
local Types = origRequire("../src/Types")
typesMod.__module = Types

scriptTree.Parent = serializationDir
local SchemaCompiler = origRequire("../src/Serialization/SchemaCompiler")
serializationDir.SchemaCompiler = { __module = SchemaCompiler }
local Serializer = origRequire("../src/Serialization/Serializer")

local function approx(a: number, b: number, epsilon: number?): boolean
	return math.abs(a - b) <= (epsilon or 0.001)
end

local function roundtrip<T>(typeDef: Types.Type<T>, value: T): T
	local b = buffer.create(typeDef.getSize(value))
	typeDef.write(b, 0, value)
	return typeDef.read(b, 0)
end

assert(roundtrip(Types.u8, 0) == 0, "u8 lower bound failed")
assert(roundtrip(Types.u8, 255) == 255, "u8 upper bound failed")
assert(roundtrip(Types.u16, 65535) == 65535, "u16 max failed")
assert(roundtrip(Types.u32, 4294967295) == 4294967295, "u32 max failed")

assert(roundtrip(Types.i8, -128) == -128, "i8 min failed")
assert(roundtrip(Types.i8, 127) == 127, "i8 max failed")
assert(roundtrip(Types.i16, -32768) == -32768, "i16 min failed")
assert(roundtrip(Types.i32, -2147483648) == -2147483648, "i32 min failed")

assert(roundtrip(Types.u4, 15) == 15, "u4 max failed")
assert(roundtrip(Types.u4, 0xAF) == 0x0F, "u4 high nibble masking failed")

assert(approx(roundtrip(Types.f16, 12.5), 12.5, 0.05), "f16 precision lost")
assert(roundtrip(Types.f16, 0 / 0) == 0, "f16 NaN must collapse to zero")
assert(approx(roundtrip(Types.f32, 123.456), 123.456), "f32 precision lost")
assert(roundtrip(Types.f32, 0 / 0) == 0, "f32 NaN must collapse to zero")
assert(roundtrip(Types.f32, math.huge) == 0, "f32 infinity must collapse to zero")
assert(approx(roundtrip(Types.f64, 987654321.123456), 987654321.123456, 0.000001), "f64 precision lost")

assert(roundtrip(Types.bool, true) == true, "bool true failed")
assert(roundtrip(Types.bool, false) == false, "bool false failed")
assert(roundtrip(Types.string8, "satset") == "satset", "string8 failed")
assert(roundtrip(Types.string16, "satset long string") == "satset long string", "string16 failed")

assert(Types.string == Types.string16, "string alias mismatch")
assert(Types.uint8 == Types.u8, "uint8 alias mismatch")
assert(Types.int16 == Types.i16, "int16 alias mismatch")
assert(Types.float32 == Types.f32, "float32 alias mismatch")

local v2 = Vector2.new(10.5, -20.25)
local outV2 = roundtrip(Types.Vector2, v2)
assert(approx(outV2.X, v2.X) and approx(outV2.Y, v2.Y), "Vector2 mismatch")

local v3 = Vector3.new(-10.5, 20.25, 30.75)
local outV3 = roundtrip(Types.Vector3, v3)
assert(approx(outV3.X, v3.X) and approx(outV3.Y, v3.Y) and approx(outV3.Z, v3.Z), "Vector3 mismatch")

local qv3 = Types.Vector3Quantized(1024)
local outQV3 = roundtrip(qv3, Vector3.new(200, -150, 50))
assert(
	approx(outQV3.X, 200, 0.1) and approx(outQV3.Y, -150, 0.1) and approx(outQV3.Z, 50, 0.1),
	"Vector3Quantized precision lost"
)

local c3 = Color3.new(0.2, 0.6, 0.8)
local outC3 = roundtrip(Types.Color3, c3)
assert(approx(outC3.R, c3.R, 0.01) and approx(outC3.G, c3.G, 0.01) and approx(outC3.B, c3.B, 0.01), "Color3 mismatch")

local cf = CFrame.new(12, 34, 56)
local outCF = roundtrip(Types.CFrame, cf)
local cx, cy, cz = outCF:GetComponents()
assert(approx(cx, 12, 0.05) and approx(cy, 34, 0.05) and approx(cz, 56, 0.05), "CFrame position mismatch")

local statusEnum = Types.enum({ "Idle", "Moving", "Dead" })
assert(roundtrip(statusEnum, "Moving") == "Moving", "enum roundtrip failed")
assert(roundtrip(statusEnum, "Unknown") == "Idle", "enum invalid fallback failed")

local optU16 = Types.optional(Types.u16)
assert(roundtrip(optU16, nil) == nil, "optional nil failed")
assert(roundtrip(optU16, 500) == 500, "optional value failed")

local boolArray = Types.array(Types.bool)
local bools = { true, false, true, true, false, true }
local outBools = roundtrip(boolArray, bools)
assert(#outBools == #bools, "bitpacked bool array count mismatch")
for i = 1, #bools do
	assert(outBools[i] == bools[i], `bitpacked bool index {i} mismatch`)
end

local strArray = Types.array(Types.string8)
local outStrs = roundtrip(strArray, { "satu", "dua", "tiga" })
assert(
	#outStrs == 3 and outStrs[1] == "satu" and outStrs[2] == "dua" and outStrs[3] == "tiga",
	"string8 array mismatch"
)

local scoreMap = Types.map(Types.string8, Types.u32)
local outMap = roundtrip(scoreMap, { yanto = 10, mukhlis = 20 })
assert(outMap.yanto == 10 and outMap.mukhlis == 20, "map roundtrip failed")

local emptySchema = SchemaCompiler.compile({})
assert(emptySchema.fixedSize == 0, "empty schema size must be 0")
local emptyDecoded = Serializer.decode(emptySchema, Serializer.encode(emptySchema, {}))
assert(emptyDecoded ~= nil, "empty schema decode failed")

local singleField = SchemaCompiler.compile({ tag = Types.u16 })
assert(singleField.fixedSize == 2, "single field schema size must be 2")
local singleDecoded = Serializer.decode(singleField, Serializer.encode(singleField, { tag = 1234 }))
assert(singleDecoded and singleDecoded.tag == 1234, "single field decode failed")

local combatSchema = SchemaCompiler.compile({
	hp = Types.u8,
	mana = Types.u16,
	shield = Types.u8,
})
assert(combatSchema.fixedSize == 4, "combat schema fixed size mismatch")
local combatBuffer = Serializer.encode(combatSchema, { hp = 100, mana = 250, shield = 50 })
local callbackHit = false
Serializer.decodeFrom(combatSchema, combatBuffer, 0, function(hp, mana, shield)
	callbackHit = true
	assert(hp == 100 and mana == 250 and shield == 50, "callback decoder value mismatch")
end)
assert(callbackHit, "callback decoder did not execute")

local fiveField = SchemaCompiler.compile({
	f1 = Types.u8,
	f2 = Types.u16,
	f3 = Types.u32,
	f4 = Types.i8,
	f5 = Types.bool,
})
assert(fiveField.fixedSize == 9, "5-field schema size mismatch")
local fiveDecoded = Serializer.decode(
	fiveField,
	Serializer.encode(fiveField, {
		f1 = 1,
		f2 = 2,
		f3 = 3,
		f4 = -4,
		f5 = true,
	})
)
assert(fiveDecoded and fiveDecoded.f1 == 1 and fiveDecoded.f4 == -4 and fiveDecoded.f5 == true, "5-field decode failed")

local dynamicSchema = SchemaCompiler.compile({
	name = Types.string8,
	tags = Types.array(Types.string8),
	active = Types.optional(Types.bool),
})
assert(dynamicSchema.fixedSize == nil, "dynamic schema must not have fixedSize")
local dynamicDecoded = Serializer.decode(
	dynamicSchema,
	Serializer.encode(dynamicSchema, {
		name = "satset",
		tags = { "networking", "roblox" },
		active = true,
	})
)
assert(dynamicDecoded and dynamicDecoded.name == "satset", "dynamic name mismatch")
assert(dynamicDecoded and #dynamicDecoded.tags == 2 and dynamicDecoded.tags[2] == "roblox", "dynamic array mismatch")
assert(dynamicDecoded and dynamicDecoded.active == true, "dynamic optional mismatch")

local Vector2Struct: Types.Type<{ [string]: any }> = (function()
	local compiled = SchemaCompiler.compile({ x = Types.u16, y = Types.u16 })
	return {
		read = function(b: buffer, cursor: number)
			local data, _ = Serializer.decodeFrom(compiled, b, cursor)
			return data :: any
		end,
		write = function(b: buffer, cursor: number, value: { [string]: any })
			Serializer.encodeInto(compiled, value, b, cursor)
		end,
		size = compiled.fixedSize or 0,
		getSize = function(value: { [string]: any })
			return Serializer.calculateSize(compiled, value)
		end,
		isFixed = compiled.fixedSize ~= nil,
		compressionProfile = compiled.compressionProfile,
	}
end)()

local structSchema = SchemaCompiler.compile({
	id = Types.u32,
	pos = Vector2Struct,
})
local structDecoded = Serializer.decode(
	structSchema,
	Serializer.encode(structSchema, {
		id = 99,
		pos = { x = 10, y = 20 },
	})
)
assert(
	structDecoded and structDecoded.id == 99 and structDecoded.pos.x == 10 and structDecoded.pos.y == 20,
	"nested struct failed"
)

local badBuffer = buffer.create(2)
local fixedFail, fixedBytes = Serializer.decodeToTable(combatSchema, badBuffer, 0)
assert(fixedFail == nil and fixedBytes == 0, "truncated fixed buffer must return nil")

local dynFail, dynBytes = Serializer.decodeToTable(dynamicSchema, badBuffer, 0)
assert(dynFail == nil and dynBytes == 0, "truncated dynamic buffer must return nil")

-- Vector3 and Vector2 wire layout and non-finite clamping (Issue #42)
do
	local layoutV3 = buffer.create(12)
	Types.Vector3.write(layoutV3, 0, Vector3.new(-10.5, 20.25, 30.75))
	assert(
		approx(buffer.readf32(layoutV3, 0), -10.5)
			and approx(buffer.readf32(layoutV3, 4), 20.25)
			and approx(buffer.readf32(layoutV3, 8), 30.75),
		"Vector3 wire layout mismatch"
	)

	local badV3 = buffer.create(12)
	Types.Vector3.write(badV3, 0, Vector3.new(0 / 0, math.huge, -math.huge))
	assert(
		buffer.readf32(badV3, 0) == 0 and buffer.readf32(badV3, 4) == 0 and buffer.readf32(badV3, 8) == 0,
		"Vector3 encode must clamp NaN and Infinity to 0"
	)

	local partialV3 = buffer.create(12)
	Types.Vector3.write(partialV3, 0, Vector3.new(1.5, 0 / 0, -3.25))
	local partialOut = Types.Vector3.read(partialV3, 0)
	assert(
		approx(partialOut.X, 1.5) and partialOut.Y == 0 and approx(partialOut.Z, -3.25),
		"Vector3 partial poison clamping failed"
	)

	local poisonV3 = buffer.create(12)
	buffer.writeu32(poisonV3, 0, 0x7FC00000)
	buffer.writeu32(poisonV3, 4, 0x7F800000)
	buffer.writeu32(poisonV3, 8, 0xFF800000)
	local poisonedOutV3 = Types.Vector3.read(poisonV3, 0)
	assert(
		poisonedOutV3.X == 0 and poisonedOutV3.Y == 0 and poisonedOutV3.Z == 0,
		"Vector3 decode must clamp poisoned floats to 0"
	)

	local layoutV2 = buffer.create(8)
	Types.Vector2.write(layoutV2, 0, Vector2.new(10.5, -20.25))
	assert(
		approx(buffer.readf32(layoutV2, 0), 10.5) and approx(buffer.readf32(layoutV2, 4), -20.25),
		"Vector2 wire layout mismatch"
	)

	local badV2 = buffer.create(8)
	Types.Vector2.write(badV2, 0, Vector2.new(0 / 0, math.huge))
	assert(
		buffer.readf32(badV2, 0) == 0 and buffer.readf32(badV2, 4) == 0,
		"Vector2 encode must clamp NaN and Infinity to 0"
	)

	local poisonV2 = buffer.create(8)
	buffer.writeu32(poisonV2, 0, 0x7FC00000)
	buffer.writeu32(poisonV2, 4, 0xFF800000)
	local poisonedOutV2 = Types.Vector2.read(poisonV2, 0)
	assert(poisonedOutV2.X == 0 and poisonedOutV2.Y == 0, "Vector2 decode must clamp poisoned floats to 0")

	local vec3Array = Types.array(Types.Vector3)
	local sampleVecs = {
		Vector3.new(1.5, -2.5, 3.5),
		Vector3.new(0 / 0, math.huge, -math.huge),
		Vector3.new(4.25, 0 / 0, -6.75),
	}
	local arrBuf = buffer.create(vec3Array.getSize(sampleVecs))
	vec3Array.write(arrBuf, 0, sampleVecs)
	assert(buffer.readu16(arrBuf, 0) == 3, "Vector3 array count header mismatch")
	assert(
		approx(buffer.readf32(arrBuf, 2), 1.5)
			and approx(buffer.readf32(arrBuf, 6), -2.5)
			and approx(buffer.readf32(arrBuf, 10), 3.5),
		"Vector3 array wire layout mismatch"
	)
	local decodedVecs = vec3Array.read(arrBuf, 0)
	assert(#decodedVecs == 3, "Vector3 array decoded length mismatch")
	assert(
		approx(decodedVecs[1].X, 1.5) and approx(decodedVecs[1].Y, -2.5) and approx(decodedVecs[1].Z, 3.5),
		"Vector3 array valid element mismatch"
	)
	assert(
		decodedVecs[2].X == 0 and decodedVecs[2].Y == 0 and decodedVecs[2].Z == 0,
		"Vector3 array encode must clamp NaN and Infinity to 0"
	)
	assert(
		approx(decodedVecs[3].X, 4.25) and decodedVecs[3].Y == 0 and approx(decodedVecs[3].Z, -6.75),
		"Vector3 array partial poison clamping failed"
	)

	local poisonArr = buffer.create(2 + 12)
	buffer.writeu16(poisonArr, 0, 1)
	buffer.writeu32(poisonArr, 2, 0x7FC00000)
	buffer.writeu32(poisonArr, 6, 0x7F800000)
	buffer.writeu32(poisonArr, 10, 0xFF800000)
	local poisonedArrOut = vec3Array.read(poisonArr, 0)
	assert(
		#poisonedArrOut == 1 and poisonedArrOut[1].X == 0 and poisonedArrOut[1].Y == 0 and poisonedArrOut[1].Z == 0,
		"Vector3 array decode must clamp poisoned floats to 0"
	)
end

do
	local function refDecodeF16(raw: number): number
		local sign = if bit32.band(raw, 0x8000) ~= 0 then -1 else 1
		local exp = bit32.rshift(bit32.band(raw, 0x7C00), 10)
		local frac = bit32.band(raw, 0x03FF)
		if exp == 0x1F then
			return 0
		elseif exp == 0 then
			return sign * (2 ^ -14) * (frac / 1024)
		else
			return sign * (2 ^ (exp - 15)) * (1 + frac / 1024)
		end
	end

	local scalarBuf = buffer.create(2)
	for raw = 0, 65535 do
		buffer.writeu16(scalarBuf, 0, raw)
		local got = Types.f16.read(scalarBuf, 0)
		local expected = refDecodeF16(raw)
		assert(got == expected, string.format("f16 decode mismatch at 0x%04X", raw))
		local exp = bit32.band(bit32.rshift(raw, 10), 0x1F)
		if exp < 31 then
			Types.f16.write(scalarBuf, 0, got)
			assert(buffer.readu16(scalarBuf, 0) == raw, string.format("f16 roundtrip mismatch at 0x%04X", raw))
		end
	end

	for _, nonFinite in { 0 / 0, math.huge, -math.huge } do
		Types.f16.write(scalarBuf, 0, nonFinite)
		assert(buffer.readu16(scalarBuf, 0) == 0, "f16 non-finite must encode to 0")
		assert(Types.f16.read(scalarBuf, 0) == 0, "f16 non-finite must read as 0")
	end

	for _, poisoned in { 0x7C00, 0xFC00, 0x7E00, 0xFFFF } do
		buffer.writeu16(scalarBuf, 0, poisoned)
		assert(Types.f16.read(scalarBuf, 0) == 0, string.format("f16 poisoned 0x%04X must read as 0", poisoned))
	end

	local function writeAndReadU16(v: number): number
		Types.f16.write(scalarBuf, 0, v)
		return buffer.readu16(scalarBuf, 0)
	end
	assert(writeAndReadU16(65504) == 0x7BFF, "f16 +65504 mismatch")
	assert(writeAndReadU16(-65504) == 0xFBFF, "f16 -65504 mismatch")
	assert(writeAndReadU16(70000) == 0x7BFF and Types.f16.read(scalarBuf, 0) == 65504, "f16 +overflow must saturate")
	assert(writeAndReadU16(1e40) == 0x7BFF and Types.f16.read(scalarBuf, 0) == 65504, "f16 +1e40 must saturate")
	assert(writeAndReadU16(-70000) == 0xFBFF and Types.f16.read(scalarBuf, 0) == -65504, "f16 -overflow must saturate")
	assert(writeAndReadU16(-1e40) == 0xFBFF and Types.f16.read(scalarBuf, 0) == -65504, "f16 -1e40 must saturate")
	assert(writeAndReadU16(2 ^ -24) == 0x0001, "f16 min subnormal mismatch")
	assert(writeAndReadU16(-(2 ^ -24)) == 0x8001, "f16 negative min subnormal mismatch")
	assert(writeAndReadU16(2 ^ -14 - 2 ^ -25) == 0x0400, "f16 max subnormal round-up mismatch")

	local vecF16Buf = buffer.create(6)
	Types.Vector3F16.write(vecF16Buf, 0, Vector3.new(-10.5, 0, 20.25))
	assert(
		buffer.readu16(vecF16Buf, 0) == writeAndReadU16(-10.5)
			and buffer.readu16(vecF16Buf, 2) == writeAndReadU16(0)
			and buffer.readu16(vecF16Buf, 4) == writeAndReadU16(20.25),
		"Vector3F16 wire layout mismatch"
	)

	Types.Vector3F16.write(vecF16Buf, 0, Vector3.new(0 / 0, math.huge, -math.huge))
	local clampedVec = Types.Vector3F16.read(vecF16Buf, 0)
	assert(
		clampedVec.X == 0 and clampedVec.Y == 0 and clampedVec.Z == 0,
		"Vector3F16 must clamp non-finite components to 0"
	)

	Types.Vector3F16.write(vecF16Buf, 0, Vector3.new(70000, -70000, 1.5))
	local satVec = Types.Vector3F16.read(vecF16Buf, 0)
	assert(
		satVec.X == 65504 and satVec.Y == -65504 and satVec.Z == 1.5,
		"Vector3F16 must saturate finite overflow to +-65504"
	)

	buffer.writeu16(vecF16Buf, 0, 0x7C00)
	buffer.writeu16(vecF16Buf, 2, 0xFC00)
	buffer.writeu16(vecF16Buf, 4, 0x7E00)
	local poisonedVec = Types.Vector3F16.read(vecF16Buf, 0)
	assert(
		poisonedVec.X == 0 and poisonedVec.Y == 0 and poisonedVec.Z == 0,
		"Vector3F16 must decode poisoned patterns as 0"
	)

	local vecF16Array = Types.array(Types.Vector3F16)
	local samples = {
		Vector3.new(-10.5, 0, 20.25),
		Vector3.new(0 / 0, math.huge, -math.huge),
		Vector3.new(70000, -70000, 2 ^ -24),
	}
	local arrBuf = buffer.create(vecF16Array.getSize(samples))
	vecF16Array.write(arrBuf, 0, samples)
	assert(buffer.readu16(arrBuf, 0) == 3, "Vector3F16 array count header mismatch")
	assert(
		buffer.readu16(arrBuf, 2) == writeAndReadU16(-10.5)
			and buffer.readu16(arrBuf, 4) == writeAndReadU16(0)
			and buffer.readu16(arrBuf, 6) == writeAndReadU16(20.25),
		"Vector3F16 array wire layout mismatch"
	)
	local arrOut = vecF16Array.read(arrBuf, 0)
	assert(#arrOut == 3, "Vector3F16 array decoded length mismatch")
	assert(arrOut[1].X == -10.5 and arrOut[1].Y == 0 and arrOut[1].Z == 20.25, "Vector3F16 array valid mismatch")
	assert(arrOut[2].X == 0 and arrOut[2].Y == 0 and arrOut[2].Z == 0, "Vector3F16 array non-finite clamp failed")
	assert(
		arrOut[3].X == 65504 and arrOut[3].Y == -65504 and arrOut[3].Z == 2 ^ -24,
		"Vector3F16 array overflow or subnormal mismatch"
	)

	local poisonArr = buffer.create(2 + 6)
	buffer.writeu16(poisonArr, 0, 1)
	buffer.writeu16(poisonArr, 2, 0x7C00)
	buffer.writeu16(poisonArr, 4, 0xFC00)
	buffer.writeu16(poisonArr, 6, 0x7E00)
	local poisonOut = vecF16Array.read(poisonArr, 0)
	assert(
		#poisonOut == 1 and poisonOut[1].X == 0 and poisonOut[1].Y == 0 and poisonOut[1].Z == 0,
		"Vector3F16 array must decode poisoned patterns as 0"
	)

	local oversized = buffer.create(2 + 12)
	buffer.writeu16(oversized, 0, 0xFFFF)
	local capped = vecF16Array.read(oversized, 0)
	assert(#capped == 2, "Vector3F16 array must cap oversized count header to available bytes")
end

do
	local layoutBools = { true, false, true, false, false, false, false, true, true }
	assert(boolArray.getSize(layoutBools) == 4, "bool array wire size mismatch")
	local layoutBuf = buffer.create(4)
	boolArray.write(layoutBuf, 0, layoutBools)
	assert(buffer.readu16(layoutBuf, 0) == 9, "bool array count header mismatch")
	assert(buffer.readu8(layoutBuf, 2) == 0x85, "bool array first byte LSB layout mismatch")
	assert(buffer.readu8(layoutBuf, 3) == 0x01, "bool array tail byte layout mismatch")
	local layoutOut = boolArray.read(layoutBuf, 0)
	assert(#layoutOut == 9, "bool array layout decoded length mismatch")
	for i = 1, #layoutBools do
		assert(layoutOut[i] == layoutBools[i], `bool array layout index {i} mismatch`)
	end

	for _, n in { 0, 1, 2, 7, 8, 9, 15, 16, 17, 63, 64, 65, 1000 } do
		local src = table.create(n)
		for i = 1, n do
			src[i] = ((i * 7 + 3) % 5) < 2
		end
		local expectedSize = 2 + math.floor((n + 7) / 8)
		assert(boolArray.getSize(src) == expectedSize, `bool array getSize mismatch for length {n}`)
		local out = roundtrip(boolArray, src)
		assert(#out == n, `bool array decoded length mismatch for length {n}`)
		for i = 1, n do
			assert(out[i] == src[i], `bool array mismatch at length {n} index {i}`)
		end
	end

	for _, n in { 16, 19 } do
		local allFalse = table.create(n, false)
		local allTrue = table.create(n, true)
		local bufFalse = buffer.create(boolArray.getSize(allFalse))
		local bufTrue = buffer.create(boolArray.getSize(allTrue))
		boolArray.write(bufFalse, 0, allFalse)
		boolArray.write(bufTrue, 0, allTrue)
		local byteCount = math.floor((n + 7) / 8)
		for off = 0, byteCount - 1 do
			assert(buffer.readu8(bufFalse, 2 + off) == 0x00, `bool array all-false byte {off} mismatch`)
			local expectedTrue = if off < n // 8 then 0xFF else 0x07
			assert(buffer.readu8(bufTrue, 2 + off) == expectedTrue, `bool array all-true byte {off} mismatch`)
		end
		local outFalse = boolArray.read(bufFalse, 0)
		local outTrue = boolArray.read(bufTrue, 0)
		assert(#outFalse == n and #outTrue == n, `bool array uniform length mismatch for length {n}`)
		for i = 1, n do
			assert(outFalse[i] == false and outTrue[i] == true, `bool array uniform element mismatch at {i}`)
		end
	end

	local offsetSrc = table.create(19)
	for i = 1, 19 do
		offsetSrc[i] = (i % 3) == 1
	end
	local offsetBuf = buffer.create(5 + boolArray.getSize(offsetSrc))
	boolArray.write(offsetBuf, 5, offsetSrc)
	local offsetOut = boolArray.read(offsetBuf, 5)
	assert(#offsetOut == 19, "bool array non-zero cursor length mismatch")
	for i = 1, 19 do
		assert(offsetOut[i] == offsetSrc[i], `bool array non-zero cursor index {i} mismatch`)
	end

	local cappedBuf = buffer.create(4)
	buffer.writeu16(cappedBuf, 0, 0xFFFF)
	local cappedOut = boolArray.read(cappedBuf, 0)
	assert(#cappedOut == 16, "bool array must cap oversized count header to available bits")

	local emptyPayloadBuf = buffer.create(2)
	buffer.writeu16(emptyPayloadBuf, 0, 0xFFFF)
	local emptyPayloadOut = boolArray.read(emptyPayloadBuf, 0)
	assert(#emptyPayloadOut == 0, "bool array must cap count header to 0 when no payload bytes remain")
end

do
	-- fixed tableDecoder arities 0, 1 (u8 and u16), 2, 3, and 4+ (all primitive opcodes + custom fixed)
	local emptyBuf = buffer.create(4)
	local eLen = Serializer.encodeInto(emptySchema, {}, emptyBuf, 2)
	assert(eLen == 0, "empty schema encodeInto must return 0")
	local eData, eConsumed = Serializer.decodeToTable(emptySchema, emptyBuf, 2)
	assert(eData ~= nil and eConsumed == 0, "empty schema non-zero offset decode failed")
	local eNeg, eNegLen = Serializer.decodeToTable(emptySchema, emptyBuf, -1)
	assert(eNeg == nil and eNegLen == 0, "empty schema negative offset must fail")
	local eOob, eOobLen = Serializer.decodeToTable(emptySchema, emptyBuf, 5)
	assert(eOob == nil and eOobLen == 0, "empty schema past-end offset must fail")

	local singleU8 = SchemaCompiler.compile({ value = Types.u8 })
	local u8Buf = buffer.create(5)
	assert(Serializer.encodeInto(singleU8, { value = 217 }, u8Buf, 3) == 1, "single u8 encodeInto length mismatch")
	local u8Decoded, u8Consumed = Serializer.decodeToTable(singleU8, u8Buf, 3)
	assert(u8Decoded and u8Decoded.value == 217 and u8Consumed == 1, "single u8 non-zero offset decode failed")
	local u8CbHit = false
	local u8CbRet, u8CbConsumed = Serializer.decodeFrom(singleU8, u8Buf, 3, function(v)
		u8CbHit = true
		assert(v == 217, "single u8 callback value mismatch")
	end)
	assert(u8CbHit and u8CbRet == nil and u8CbConsumed == 1, "single u8 callback decode failed")
	local u8NoCb, u8NoCbLen = Serializer.decodeFrom(singleU8, u8Buf, 3)
	assert(u8NoCb and u8NoCb.value == 217 and u8NoCbLen == 1, "single u8 decodeFrom without callback failed")
	local u8Neg, u8NegLen = Serializer.decodeToTable(singleU8, u8Buf, -1)
	assert(u8Neg == nil and u8NegLen == 0, "single u8 negative offset must fail")
	local u8Short, u8ShortLen = Serializer.decodeToTable(singleU8, buffer.create(0), 0)
	assert(u8Short == nil and u8ShortLen == 0, "single u8 truncated buffer must fail")

	local singleU16Buf = buffer.create(6)
	assert(Serializer.encodeInto(singleField, { tag = 43210 }, singleU16Buf, 2) == 2, "single u16 encodeInto mismatch")
	local singleU16Out, singleU16Len = Serializer.decodeToTable(singleField, singleU16Buf, 2)
	assert(singleU16Out and singleU16Out.tag == 43210 and singleU16Len == 2, "single u16 decode failed")
	local singleU16Neg, singleU16NegLen = Serializer.decodeToTable(singleField, singleU16Buf, -1)
	assert(singleU16Neg == nil and singleU16NegLen == 0, "single u16 negative offset must fail")
	local singleU16Trunc, singleU16TruncLen = Serializer.decodeToTable(singleField, buffer.create(1), 0)
	assert(singleU16Trunc == nil and singleU16TruncLen == 0, "single u16 truncated buffer must fail")

	local twoField = SchemaCompiler.compile({ a = Types.u8, b = Types.u16 })
	local twoBuf = buffer.create(8)
	assert(Serializer.encodeInto(twoField, { a = 9, b = 513 }, twoBuf, 3) == 3, "two-field encodeInto mismatch")
	local twoOut, twoLen = Serializer.decodeToTable(twoField, twoBuf, 3)
	assert(twoOut and twoOut.a == 9 and twoOut.b == 513 and twoLen == 3, "two-field decode failed")
	local twoNeg, twoNegLen = Serializer.decodeToTable(twoField, twoBuf, -1)
	assert(twoNeg == nil and twoNegLen == 0, "two-field negative offset must fail")
	local twoTrunc, twoTruncLen = Serializer.decodeToTable(twoField, twoBuf, 6)
	assert(twoTrunc == nil and twoTruncLen == 0, "two-field truncated offset must fail")

	local combatBuf = buffer.create(10)
	assert(
		Serializer.encodeInto(combatSchema, { hp = 77, mana = 512, shield = 33 }, combatBuf, 4) == 4,
		"three-field encodeInto mismatch"
	)
	local combatOut, combatLen = Serializer.decodeToTable(combatSchema, combatBuf, 4)
	assert(
		combatOut and combatOut.hp == 77 and combatOut.mana == 512 and combatOut.shield == 33 and combatLen == 4,
		"three-field decode failed"
	)
	local combatNeg, combatNegLen = Serializer.decodeToTable(combatSchema, combatBuf, -1)
	assert(combatNeg == nil and combatNegLen == 0, "three-field negative offset must fail")
	local combatCbNeg, combatCbNegLen = Serializer.decodeFrom(combatSchema, combatBuf, -1, function()
		error("callback must not run on negative offset")
	end)
	assert(combatCbNeg == nil and combatCbNegLen == 0, "three-field callback negative offset must fail")

	local allFixedSchema = SchemaCompiler.compile({
		f_u8 = Types.u8,
		f_u16 = Types.u16,
		f_u32 = Types.u32,
		f_i8 = Types.i8,
		f_i16 = Types.i16,
		f_i32 = Types.i32,
		f_bool = Types.bool,
		f_f32 = Types.f32,
		f_pos = Types.Vector3F16,
	})
	assert(allFixedSchema.fixedSize == 25, "all-fixed schema size mismatch")
	local allFixedData = {
		f_u8 = 250,
		f_u16 = 60000,
		f_u32 = 3000000000,
		f_i8 = -99,
		f_i16 = -20000,
		f_i32 = -1500000000,
		f_bool = true,
		f_f32 = 12.25,
		f_pos = Vector3.new(1.5, -2.5, 3.0),
	}
	local allFixedBuf = buffer.create(30)
	assert(
		Serializer.encodeInto(allFixedSchema, allFixedData, allFixedBuf, 3) == 25,
		"all-fixed encodeInto length mismatch"
	)
	local allFixedOut, allFixedLen = Serializer.decodeToTable(allFixedSchema, allFixedBuf, 3)
	assert(allFixedOut and allFixedLen == 25, "all-fixed decode length mismatch")
	assert(
		allFixedOut.f_u8 == 250
			and allFixedOut.f_u16 == 60000
			and allFixedOut.f_u32 == 3000000000
			and allFixedOut.f_i8 == -99
			and allFixedOut.f_i16 == -20000
			and allFixedOut.f_i32 == -1500000000
			and allFixedOut.f_bool == true
			and approx(allFixedOut.f_f32, 12.25)
			and approx(allFixedOut.f_pos.X, 1.5)
			and approx(allFixedOut.f_pos.Y, -2.5)
			and approx(allFixedOut.f_pos.Z, 3.0),
		"all-fixed roundtrip value mismatch"
	)
	local allFixedCbHit = false
	Serializer.decodeFrom(
		allFixedSchema,
		allFixedBuf,
		3,
		function(bVal, f32Val, i16Val, i32Val, i8Val, posVal, u16Val, u32Val, u8Val)
			allFixedCbHit = true
			assert(
				bVal == true
					and approx(f32Val, 12.25)
					and i16Val == -20000
					and i32Val == -1500000000
					and i8Val == -99
					and approx(posVal.Z, 3.0)
					and u16Val == 60000
					and u32Val == 3000000000
					and u8Val == 250,
				"all-fixed callback parity mismatch"
			)
		end
	)
	assert(allFixedCbHit, "all-fixed callback did not run")
	local allFixedTrunc, allFixedTruncLen = Serializer.decodeToTable(allFixedSchema, allFixedBuf, 8)
	assert(allFixedTrunc == nil and allFixedTruncLen == 0, "all-fixed truncated buffer must fail")
	local allFixedNeg, allFixedNegLen = Serializer.decodeToTable(allFixedSchema, allFixedBuf, -1)
	assert(allFixedNeg == nil and allFixedNegLen == 0, "all-fixed negative offset must fail")

	-- 1-field dynamic specializations
	local s8Schema = SchemaCompiler.compile({ s = Types.string8 })
	for _, sample in { "", "hello" } do
		local sz = Serializer.calculateSize(s8Schema, { s = sample })
		local b = buffer.create(sz + 3)
		assert(Serializer.encodeInto(s8Schema, { s = sample }, b, 3) == sz, "string8 encodeInto size mismatch")
		local out, consumed = Serializer.decodeToTable(s8Schema, b, 3)
		assert(out and out.s == sample and consumed == sz, "string8 decode mismatch")
	end
	local s8Empty, s8EmptyLen = Serializer.decodeToTable(s8Schema, buffer.create(0), 0)
	assert(s8Empty == nil and s8EmptyLen == 0, "string8 empty buffer must fail")
	local s8Neg, s8NegLen = Serializer.decodeToTable(s8Schema, buffer.create(4), -1)
	assert(s8Neg == nil and s8NegLen == 0, "string8 negative offset must fail")
	local s8TruncBuf = buffer.create(2)
	buffer.writeu8(s8TruncBuf, 0, 10)
	local s8Trunc, s8TruncLen = Serializer.decodeToTable(s8Schema, s8TruncBuf, 0)
	assert(s8Trunc and s8Trunc.s == "" and s8TruncLen == 1, "string8 truncated body mismatch")

	local s16Schema = SchemaCompiler.compile({ s = Types.string16 })
	for _, sample in { "", "satset-string16" } do
		local sz = Serializer.calculateSize(s16Schema, { s = sample })
		local b = buffer.create(sz + 2)
		assert(Serializer.encodeInto(s16Schema, { s = sample }, b, 2) == sz, "string16 encodeInto size mismatch")
		local out, consumed = Serializer.decodeToTable(s16Schema, b, 2)
		assert(out and out.s == sample and consumed == sz, "string16 decode mismatch")
	end
	local s16Short, s16ShortLen = Serializer.decodeToTable(s16Schema, buffer.create(1), 0)
	assert(s16Short == nil and s16ShortLen == 0, "string16 1-byte buffer must fail")
	local s16TruncBuf = buffer.create(4)
	buffer.writeu16(s16TruncBuf, 0, 20)
	local s16Trunc, s16TruncLen = Serializer.decodeToTable(s16Schema, s16TruncBuf, 0)
	assert(s16Trunc and s16Trunc.s == "" and s16TruncLen == 2, "string16 truncated body mismatch")

	local s8ArrSchema = SchemaCompiler.compile({ value = Types.array(Types.string8) })
	local maxStr255 = string.rep("a", 255)
	for _, arr in { {}, { "alpha", "", maxStr255 } } do
		local sz = Serializer.calculateSize(s8ArrSchema, { value = arr })
		local b = buffer.create(sz + 4)
		assert(
			Serializer.encodeInto(s8ArrSchema, { value = arr }, b, 4) == sz,
			"string8 array encodeInto size mismatch"
		)
		local out, consumed = Serializer.decodeToTable(s8ArrSchema, b, 4)
		assert(out and consumed == sz and #out.value == #arr, "string8 array decode mismatch")
		for i = 1, #arr do
			assert(out.value[i] == arr[i], `string8 array element {i} mismatch`)
		end
	end
	local s8WireSample = { "", "hi" }
	local s8WireSize = strArray.getSize(s8WireSample)
	assert(s8WireSize == 8, "string8 array getSize must use 2-byte element lengths")
	local s8WireBuf = buffer.create(s8WireSize)
	strArray.write(s8WireBuf, 0, s8WireSample)
	assert(buffer.readu16(s8WireBuf, 0) == 2, "string8 array count header must be u16")
	assert(buffer.readu16(s8WireBuf, 2) == 0, "string8 array empty element length must be u16")
	assert(buffer.readu16(s8WireBuf, 4) == 2, "string8 array element length must be u16")
	assert(buffer.readstring(s8WireBuf, 6, 2) == "hi", "string8 array element bytes must follow u16 length")
	local max255 = string.rep("z", 255)
	local max255Buf = Serializer.encode(s8ArrSchema, { value = { max255 } })
	assert(buffer.len(max255Buf) == 259, "string8 array 255-byte element encoded size mismatch")
	local max255Out, max255Consumed = Serializer.decodeToTable(s8ArrSchema, max255Buf, 0)
	assert(
		max255Out and max255Consumed == 259 and #max255Out.value == 1 and max255Out.value[1] == max255,
		"string8 array 255-byte element round-trip mismatch"
	)

	local tooLong = { string.rep("x", 256) }
	local okDirect, errDirect = pcall(function()
		local b = buffer.create(strArray.getSize(tooLong))
		strArray.write(b, 0, tooLong)
	end)
	assert(
		not okDirect and string.find(tostring(errDirect), "string8 values cannot exceed 255 bytes", 1, true) ~= nil,
		"direct string8 array write must reject 256-byte string"
	)
	local okEnc, errEnc = pcall(function()
		Serializer.encode(s8ArrSchema, { value = tooLong })
	end)
	assert(
		not okEnc and string.find(tostring(errEnc), "string8 values cannot exceed 255 bytes", 1, true) ~= nil,
		"Serializer.encode must reject 256-byte string8 array element"
	)
	local s8ArrTrunc = buffer.create(6)
	buffer.writeu16(s8ArrTrunc, 0, 2)
	buffer.writeu16(s8ArrTrunc, 2, 1)
	buffer.writeu8(s8ArrTrunc, 4, string.byte("a"))
	local s8ArrTruncOut, s8ArrTruncLen = Serializer.decodeToTable(s8ArrSchema, s8ArrTrunc, 0)
	assert(s8ArrTruncOut and #s8ArrTruncOut.value == 0 and s8ArrTruncLen == 2, "string8 array truncated header failed")
	local s8ArrEmptyTrunc = buffer.create(3)
	buffer.writeu16(s8ArrEmptyTrunc, 0, 1)
	local s8ArrEmptyOut, s8ArrEmptyLen = Serializer.decodeToTable(s8ArrSchema, s8ArrEmptyTrunc, 0)
	assert(
		s8ArrEmptyOut and #s8ArrEmptyOut.value == 0 and s8ArrEmptyLen == 2,
		"string8 array short clamp header failed"
	)
	local s8ArrOver = buffer.create(4)
	buffer.writeu16(s8ArrOver, 0, 1)
	buffer.writeu16(s8ArrOver, 2, 256)
	local s8ArrOverOut, s8ArrOverLen = Serializer.decodeToTable(s8ArrSchema, s8ArrOver, 0)
	assert(s8ArrOverOut and #s8ArrOverOut.value == 0 and s8ArrOverLen == 2, "string8 array strLen > 255 must abort")
	local s8ArrCountOver = buffer.create(6)
	buffer.writeu16(s8ArrCountOver, 0, 5)
	local s8ArrCountOut, s8ArrCountLen = Serializer.decodeToTable(s8ArrSchema, s8ArrCountOver, 0)
	assert(
		s8ArrCountOut and #s8ArrCountOut.value == 0 and s8ArrCountLen == 2,
		"string8 array truncated count must abort without fabricating elements"
	)
	local s8ArrShortHdr = buffer.create(1)
	local s8ArrShortOut, s8ArrShortLen = strArray.readSpan(s8ArrShortHdr, 0)
	assert(#s8ArrShortOut == 0 and s8ArrShortLen == 2, "string8 array 1-byte buffer must abort cleanly")

	local s16ArrSchema = SchemaCompiler.compile({ value = Types.array(Types.string16) })
	for _, arr in { {}, { "one", "", "three" } } do
		local sz = Serializer.calculateSize(s16ArrSchema, { value = arr })
		local b = buffer.create(sz + 3)
		assert(
			Serializer.encodeInto(s16ArrSchema, { value = arr }, b, 3) == sz,
			"string16 array encodeInto size mismatch"
		)
		local out, consumed = Serializer.decodeToTable(s16ArrSchema, b, 3)
		assert(out and consumed == sz and #out.value == #arr, "string16 array decode mismatch")
		for i = 1, #arr do
			assert(out.value[i] == arr[i], `string16 array element {i} mismatch`)
		end
	end
	local s16ArrTrunc = buffer.create(5)
	buffer.writeu16(s16ArrTrunc, 0, 1)
	buffer.writeu16(s16ArrTrunc, 2, 99)
	local s16ArrTruncOut, s16ArrTruncLen = Serializer.decodeToTable(s16ArrSchema, s16ArrTrunc, 0)
	assert(s16ArrTruncOut and #s16ArrTruncOut.value == 0 and s16ArrTruncLen == 2, "string16 array truncation failed")

	-- single-field dynamic without readSpan/writeSpan
	local u8ArrSchema = SchemaCompiler.compile({ value = Types.array(Types.u8) })
	local u8ArrSz = Serializer.calculateSize(u8ArrSchema, { value = { 1, 2, 3, 4 } })
	local u8ArrBuf = buffer.create(u8ArrSz)
	assert(Serializer.encodeInto(u8ArrSchema, { value = { 1, 2, 3, 4 } }, u8ArrBuf, 0) == u8ArrSz, "u8 array enc size")
	local u8ArrOut, u8ArrConsumed = Serializer.decodeToTable(u8ArrSchema, u8ArrBuf, 0)
	assert(u8ArrOut and u8ArrConsumed == u8ArrSz and #u8ArrOut.value == 4 and u8ArrOut.value[4] == 4, "u8 array dec")

	local customVarType: Types.Type<string> = {
		read = function(b: buffer, cursor: number)
			local n = buffer.readu8(b, cursor)
			return buffer.readstring(b, cursor + 1, n)
		end,
		write = function(b: buffer, cursor: number, v: string)
			buffer.writeu8(b, cursor, #v)
			buffer.writestring(b, cursor + 1, v, #v)
		end,
		size = 1,
		getSize = function(v: string)
			return 1 + #v
		end,
		isFixed = false,
	}
	local customVarSchema = SchemaCompiler.compile({ payload = customVarType })
	local cvBuf = Serializer.encode(customVarSchema, { payload = "raw" })
	local cvOut, cvLen = Serializer.decodeToTable(customVarSchema, cvBuf, 0)
	assert(cvOut and cvOut.payload == "raw" and cvLen == 4, "custom var without span hooks failed")

	-- multi-field dynamic Mixed-shaped schema and exhaustive truncation prefixes
	local mixedSchema = SchemaCompiler.compile({
		id = Types.u8,
		health = Types.u8,
		position = Types.Vector3F16,
		velocity = Types.Vector3F16,
		name = Types.string8,
		isRunning = Types.bool,
		animation = Types.u8,
		team = Types.u8,
	})
	local mixedPayload = {
		id = 7,
		health = 95,
		position = Vector3.new(10.5, -2.0, 3.25),
		velocity = Vector3.new(0.5, 0.0, -1.5),
		name = "Player_001",
		isRunning = true,
		animation = 4,
		team = 2,
	}
	local mixedSz = Serializer.calculateSize(mixedSchema, mixedPayload)
	local mixedBuf = buffer.create(mixedSz + 5)
	assert(Serializer.encodeInto(mixedSchema, mixedPayload, mixedBuf, 5) == mixedSz, "mixed encodeInto size mismatch")
	local mixedOut, mixedConsumed = Serializer.decodeToTable(mixedSchema, mixedBuf, 5)
	assert(mixedOut and mixedConsumed == mixedSz, "mixed decode size mismatch")
	assert(
		mixedOut.id == 7
			and mixedOut.health == 95
			and mixedOut.name == "Player_001"
			and mixedOut.isRunning == true
			and mixedOut.animation == 4
			and mixedOut.team == 2
			and approx(mixedOut.position.X, 10.5)
			and approx(mixedOut.velocity.Z, -1.5),
		"mixed roundtrip mismatch"
	)
	local mixedPacked = Serializer.encode(mixedSchema, mixedPayload)
	for prefixLen = 0, mixedSz - 1 do
		local prefix = buffer.create(prefixLen)
		if prefixLen > 0 then
			buffer.copy(prefix, 0, mixedPacked, 0, prefixLen)
		end
		local okPrefix, pOut, pConsumed = pcall(Serializer.decodeToTable, mixedSchema, prefix, 0)
		assert(okPrefix, `mixed truncation prefix {prefixLen} threw an error`)
		assert(pOut == nil or (pConsumed >= 0 and pConsumed <= prefixLen), `mixed prefix {prefixLen} bounds mismatch`)
	end

	-- 2-var-field size calculator branch
	local twoVarSchema = SchemaCompiler.compile({
		id = Types.u16,
		a = Types.string8,
		b = Types.string16,
	})
	local twoVarPayload = { id = 12, a = "hi", b = "world" }
	local twoVarSz = Serializer.calculateSize(twoVarSchema, twoVarPayload)
	assert(twoVarSz == 12, "two-var sizeCalculator mismatch")
	local twoVarBuf = Serializer.encode(twoVarSchema, twoVarPayload)
	local twoVarOut, twoVarLen = Serializer.decodeToTable(twoVarSchema, twoVarBuf, 0)
	assert(
		twoVarOut and twoVarLen == 12 and twoVarOut.id == 12 and twoVarOut.a == "hi" and twoVarOut.b == "world",
		"two-var roundtrip mismatch"
	)

	-- full opcode matrix + table.clone template immutability with optional nil + dynamic callback
	local fullDynSchema = SchemaCompiler.compile({
		a_u8 = Types.u8,
		b_u16 = Types.u16,
		c_u32 = Types.u32,
		d_i8 = Types.i8,
		e_i16 = Types.i16,
		f_i32 = Types.i32,
		g_bool = Types.bool,
		h_s8 = Types.string8,
		i_s16 = Types.string16,
		j_f32 = Types.f32,
		k_opt = Types.optional(Types.u16),
		l_tags = Types.array(Types.string8),
	})
	local fullNilPayload = {
		a_u8 = 11,
		b_u16 = 2222,
		c_u32 = 333333,
		d_i8 = -12,
		e_i16 = -4567,
		f_i32 = -890123,
		g_bool = false,
		h_s8 = "short",
		i_s16 = "longer",
		j_f32 = 3.5,
		k_opt = nil,
		l_tags = { "one", "two" },
	}
	local fullNilSz = Serializer.calculateSize(fullDynSchema, fullNilPayload)
	local fullNilBuf = buffer.create(fullNilSz)
	assert(Serializer.encodeInto(fullDynSchema, fullNilPayload, fullNilBuf, 0) == fullNilSz, "full dyn nil enc size")
	local fullNilOut, fullNilConsumed = Serializer.decodeToTable(fullDynSchema, fullNilBuf, 0)
	assert(fullNilOut and fullNilConsumed == fullNilSz, "full dyn nil dec size")
	assert(fullNilOut.k_opt == nil, "full dyn optional nil must decode as nil")
	for k in pairs(fullNilOut) do
		assert(k ~= "k_opt", "nil optional key must not appear in pairs iteration")
	end
	assert(
		fullNilOut.a_u8 == 11
			and fullNilOut.b_u16 == 2222
			and fullNilOut.c_u32 == 333333
			and fullNilOut.d_i8 == -12
			and fullNilOut.e_i16 == -4567
			and fullNilOut.f_i32 == -890123
			and fullNilOut.g_bool == false
			and fullNilOut.h_s8 == "short"
			and fullNilOut.i_s16 == "longer"
			and approx(fullNilOut.j_f32, 3.5)
			and #fullNilOut.l_tags == 2
			and fullNilOut.l_tags[2] == "two",
		"full dyn nil value mismatch"
	)

	local fullSetPayload = table.clone(fullNilPayload)
	fullSetPayload.k_opt = 777
	fullSetPayload.g_bool = true
	local fullSetBuf = Serializer.encode(fullDynSchema, fullSetPayload)
	local fullSetOut, fullSetConsumed = Serializer.decodeToTable(fullDynSchema, fullSetBuf, 0)
	assert(
		fullSetOut
			and fullSetConsumed == buffer.len(fullSetBuf)
			and fullSetOut.k_opt == 777
			and fullSetOut.g_bool == true,
		"full dyn optional set after nil decode failed"
	)
	local dynCbHit = false
	local dynCbRet, dynCbLen = Serializer.decodeFrom(
		fullDynSchema,
		fullSetBuf,
		0,
		function(a_u8, b_u16, c_u32, d_i8, e_i16, f_i32, g_bool, h_s8, i_s16, j_f32, k_opt, l_tags)
			dynCbHit = true
			assert(
				a_u8 == 11
					and b_u16 == 2222
					and c_u32 == 333333
					and d_i8 == -12
					and e_i16 == -4567
					and f_i32 == -890123
					and g_bool == true
					and h_s8 == "short"
					and i_s16 == "longer"
					and approx(j_f32, 3.5)
					and k_opt == 777
					and #l_tags == 2,
				"dynamic decodeFrom callback value mismatch"
			)
		end
	)
	assert(dynCbHit and dynCbRet == nil and dynCbLen == buffer.len(fullSetBuf), "dynamic decodeFrom callback failed")

	-- NaN offset and negative mid-loop cursor must fail closed like Sanitizer.checkBounds
	local s8Nan, s8NanLen = Serializer.decodeToTable(s8Schema, buffer.create(4), 0 / 0)
	assert(s8Nan == nil and s8NanLen == 0, "dynamic 1-field NaN offset must fail closed")
	local mixedNan, mixedNanLen = Serializer.decodeToTable(mixedSchema, mixedBuf, 0 / 0)
	assert(mixedNan == nil and mixedNanLen == 0, "dynamic multi-field NaN offset must fail closed")
	local mixedInf, mixedInfLen = Serializer.decodeToTable(mixedSchema, mixedBuf, math.huge)
	assert(mixedInf == nil and mixedInfLen == 0, "dynamic multi-field inf offset must fail closed")

	local negSpanType: Types.Type<string> = {
		read = function()
			return "x"
		end,
		write = function() end,
		readSpan = function()
			return "x", -1
		end,
		size = 1,
		getSize = function()
			return -1
		end,
		isFixed = false,
	}
	local negCursorSchema = SchemaCompiler.compile({ a = negSpanType, b = Types.u8 })
	local negCurOut, negCurLen = Serializer.decodeToTable(negCursorSchema, buffer.create(4), 0)
	assert(negCurOut == nil and negCurLen == 0, "negative mid-loop readSpan cursor must fail closed")
	local negCbOut, negCbLen = Serializer.decodeFrom(negCursorSchema, buffer.create(4), 0, function()
		error("callback must not run after negative mid-loop cursor")
	end)
	assert(negCbOut == nil and negCbLen == 0, "decodeFrom negative mid-loop cursor must fail closed")

	-- fallback paths with compiled hooks stripped
	local fallbackFixed = table.clone(allFixedSchema)
	fallbackFixed.encoder = nil
	fallbackFixed.decoder = nil
	fallbackFixed.tableDecoder = nil
	local fbFixedBuf = buffer.create(30)
	assert(
		Serializer.encodeInto(fallbackFixed, allFixedData, fbFixedBuf, 0) == 25,
		"fallback fixed encodeInto mismatch"
	)
	local fbFixedOut, fbFixedLen = Serializer.decodeToTable(fallbackFixed, fbFixedBuf, 0)
	assert(
		fbFixedOut
			and fbFixedLen == 25
			and fbFixedOut.f_u8 == 250
			and fbFixedOut.f_i32 == -1500000000
			and fbFixedOut.f_bool == true,
		"fallback fixed decodeToTable mismatch"
	)

	local fallbackSchema = table.clone(fullDynSchema)
	fallbackSchema.tableDecoder = nil
	fallbackSchema.dynamicEncoder = nil
	fallbackSchema.sizeCalculator = nil
	local fbSz = Serializer.calculateSize(fallbackSchema, fullSetPayload)
	assert(fbSz == buffer.len(fullSetBuf), "fallback calculateSize mismatch")
	local fbBuf = buffer.create(fbSz + 3)
	assert(Serializer.encodeInto(fallbackSchema, fullSetPayload, fbBuf, 3) == fbSz, "fallback encodeInto mismatch")
	local fbNan, fbNanLen = Serializer.decodeToTable(fallbackSchema, fbBuf, 0 / 0)
	assert(fbNan == nil and fbNanLen == 0, "fallback dynamic NaN offset must fail closed")
	local fbOut, fbLen = Serializer.decodeToTable(fallbackSchema, fbBuf, 3)
	assert(
		fbOut
			and fbLen == fbSz
			and fbOut.a_u8 == 11
			and fbOut.b_u16 == 2222
			and fbOut.c_u32 == 333333
			and fbOut.d_i8 == -12
			and fbOut.e_i16 == -4567
			and fbOut.f_i32 == -890123
			and fbOut.g_bool == true
			and fbOut.h_s8 == "short"
			and fbOut.i_s16 == "longer"
			and approx(fbOut.j_f32, 3.5)
			and fbOut.k_opt == 777
			and #fbOut.l_tags == 2
			and fbOut.l_tags[1] == "one"
			and fbOut.l_tags[2] == "two",
		"fallback decodeToTable mismatch"
	)
end

do
	-- Vector3F16 bor-range and u32 plus u16 pack matches per-component Types.f16 byte for byte
	local edgeVecs = {
		Vector3.new(1.5, -2.25, 3.75),
		Vector3.new(0.0005, 16384, 1.5),
		Vector3.new(0, -0, 2 ^ -24),
		Vector3.new(-(2 ^ -24), 65504, -65504),
		Vector3.new(70000, -70000, 0 / 0),
		Vector3.new(math.huge, -math.huge, 2 ^ -14 - 2 ^ -25),
	}
	local refBuf = buffer.create(6)
	local gotBuf = buffer.create(6)
	for idx, vec in edgeVecs do
		Types.f16.write(refBuf, 0, vec.X)
		Types.f16.write(refBuf, 2, vec.Y)
		Types.f16.write(refBuf, 4, vec.Z)
		Types.Vector3F16.write(gotBuf, 0, vec)
		for off = 0, 5 do
			assert(
				buffer.readu8(gotBuf, off) == buffer.readu8(refBuf, off),
				`Vector3F16 scalar byte mismatch at vec {idx} off {off}`
			)
		end
	end

	local v3f16Arr = Types.array(Types.Vector3F16)
	local arrBuf = buffer.create(v3f16Arr.getSize(edgeVecs))
	v3f16Arr.write(arrBuf, 0, edgeVecs)
	for idx, vec in edgeVecs do
		Types.f16.write(refBuf, 0, vec.X)
		Types.f16.write(refBuf, 2, vec.Y)
		Types.f16.write(refBuf, 4, vec.Z)
		local base = 2 + (idx - 1) * 6
		for off = 0, 5 do
			assert(
				buffer.readu8(arrBuf, base + off) == buffer.readu8(refBuf, off),
				`Vector3F16 array byte mismatch at vec {idx} off {off}`
			)
		end
	end
end

do
	-- Built-in array readSpan/writeSpan cursor accounting and _decodeSafe boundary
	local function checkSpanRoundTrip(label: string, arrType: any, value: { any }, expectedSafe: boolean)
		local compiled = SchemaCompiler.compile({ items = arrType })
		assert(compiled.decodeSafe == expectedSafe, `{label}: decodeSafe expected {expectedSafe}`)
		assert(arrType.readSpan ~= nil and arrType.writeSpan ~= nil, `{label}: missing readSpan/writeSpan`)
		local sz = arrType.getSize(value)
		local buf = buffer.create(sz + 5)
		local writtenEnd = arrType.writeSpan(buf, 3, value)
		assert(writtenEnd == 3 + sz, `{label}: writeSpan end {writtenEnd} ~= {3 + sz}`)
		local got, readEnd = arrType.readSpan(buf, 3)
		assert(readEnd == 3 + sz, `{label}: readSpan end {readEnd} ~= {3 + sz}`)
		assert(#got == #value, `{label}: length mismatch {#got} ~= {#value}`)
	end

	checkSpanRoundTrip("vec3", Types.array(Types.Vector3), { Vector3.new(1, 2, 3), Vector3.new(-4, 5, -6) }, true)
	checkSpanRoundTrip("vec3f16", Types.array(Types.Vector3F16), { Vector3.new(1, 2, 3), Vector3.new(-4, 5, -6) }, true)
	checkSpanRoundTrip("string8", Types.array(Types.string8), { "a", "hello", "" }, true)
	checkSpanRoundTrip("string16", Types.array(Types.string16), { "alpha", "beta" }, true)
	checkSpanRoundTrip("u8", Types.array(Types.u8), { 0, 1, 127, 255 }, true)
	checkSpanRoundTrip("f32", Types.array(Types.f32), { 0, 1.5, -3.25 }, true)

	local boolArr = Types.array(Types.bool)
	for _, n in { 0, 1, 7, 8, 9, 15, 16, 17, 1000 } do
		local vals = table.create(n)
		for i = 1, n do
			vals[i] = (i % 3 == 0)
		end
		checkSpanRoundTrip(`bool[{n}]`, boolArr, vals, true)
	end

	-- Truncated string16 array header must return empty array cleanly
	local str16Arr = Types.array(Types.string16)
	local tiny = buffer.create(1)
	local sOut, sEnd = str16Arr.readSpan(tiny, 0)
	assert(#sOut == 0 and sEnd == 2, `truncated string16 readSpan got len={#sOut} end={sEnd}`)

	-- Custom fixed-element array keeps decodeSafe == false while still returning exact span cursors
	local customElem = {
		read = function(b: buffer, c: number)
			return buffer.readu16(b, c)
		end,
		write = function(b: buffer, c: number, v: number)
			buffer.writeu16(b, c, v)
		end,
		size = 2,
		getSize = function()
			return 2
		end,
		isFixed = true,
	} :: any
	checkSpanRoundTrip("customFixed", Types.array(customElem), { 10, 20, 30 }, false)

	local throwingElem = {
		read = function()
			error("boom")
		end,
		write = function(b: buffer, c: number, v: number)
			buffer.writeu8(b, c, v)
		end,
		size = 1,
		getSize = function()
			return 1
		end,
		isFixed = true,
	} :: any
	local throwingCompiled = SchemaCompiler.compile({ items = Types.array(throwingElem) })
	assert(throwingCompiled.decodeSafe == false, "custom throwing element array must keep decodeSafe=false")

	-- Unrolled fixed structs for 4, 5, and 6 fields
	local s4 = SchemaCompiler.compile({ a = Types.u8, b = Types.u16, c = Types.bool, d = Types.i8 })
	local p4 = { a = 7, b = 1234, c = true, d = -9 }
	local b4 = buffer.create(s4.fixedSize :: number)
	s4.encoder(b4, 0, p4)
	local o4, l4 = s4.tableDecoder(b4, 0, buffer.len(b4))
	assert(o4 and l4 == 5 and o4.a == 7 and o4.b == 1234 and o4.c == true and o4.d == -9, "fixed4 mismatch")

	local s5 = SchemaCompiler.compile({ a = Types.u8, b = Types.u16, c = Types.bool, d = Types.i8, e = Types.u32 })
	local p5 = { a = 1, b = 500, c = false, d = -50, e = 90000 }
	local b5 = buffer.create(s5.fixedSize :: number)
	s5.encoder(b5, 0, p5)
	local o5, l5 = s5.tableDecoder(b5, 0, buffer.len(b5))
	assert(
		o5 and l5 == 9 and o5.a == 1 and o5.b == 500 and o5.c == false and o5.d == -50 and o5.e == 90000,
		"fixed5 mismatch"
	)

	local s6 = SchemaCompiler.compile({
		a = Types.u8,
		b = Types.u16,
		c = Types.bool,
		d = Types.i8,
		e = Types.u32,
		f = Types.i16,
	})
	local p6 = { a = 9, b = 2048, c = true, d = -12, e = 123456, f = -3200 }
	local b6 = buffer.create(s6.fixedSize :: number)
	s6.encoder(b6, 0, p6)
	local o6, l6 = s6.tableDecoder(b6, 0, buffer.len(b6))
	assert(
		o6
			and l6 == 11
			and o6.a == 9
			and o6.b == 2048
			and o6.c == true
			and o6.d == -12
			and o6.e == 123456
			and o6.f == -3200,
		"fixed6 mismatch"
	)
end

print("schema tests passed")
