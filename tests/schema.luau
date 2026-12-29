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

print("schema tests passed")
