--!native
--!optimize 2
-- This file is part of the Satset networking library and is licensed under MIT License; see LICENSE.txt for details
-- Types — provides optimized serialization primitives and composite types.

local Sanitizer = require(script.Parent.Serialization.Sanitizer)

-- [ Types ]

export type CompressionProfile = "general" | "text" | "bitpacked"

export type Type<T> = {
	read: (b: buffer, cursor: number) -> T,
	write: (b: buffer, cursor: number, value: T) -> (),
	size: number,
	getSize: (value: T) -> number,
	isFixed: boolean,
	compressionProfile: CompressionProfile?,
	-- optional cursor-advancing hooks avoid a second getSize pass on variable fields
	readSpan: ((b: buffer, cursor: number) -> (T, number))?,
	writeSpan: ((b: buffer, cursor: number, value: T) -> number)?,
	-- true only on built-in bounds-checked readers proven non-throwing on valid header cursors
	_decodeSafe: boolean?,
}

local Types = {}

-- [ Private Logic ]

local function fixedSize(size: number)
	return function()
		return size
	end
end

local sanitizeFloat = Sanitizer.sanitizeFloat
-- engine 747 buffer vector ops need native Luau `vector` values, not userdata mocks (Issue #42)
-- keep calls directly on `bufferAny`; aliasing through a nested upvalue drops Luau FASTCALL
local bufferAny: any = buffer
local hasNativeVector3 = bufferAny.readvectorf32x3 ~= nil
	and bufferAny.writevectorf32x3 ~= nil
	and Vector3 ~= nil
	and type(Vector3.new(0, 0, 0)) == "vector"
-- Roblox Vector2 is still a userdata, so x2 stays off until it becomes a native vector
local hasNativeVector2 = bufferAny.readvectorf32x2 ~= nil
	and bufferAny.writevectorf32x2 ~= nil
	and Vector2 ~= nil
	and type(Vector2.new(0, 0)) == "vector"
-- vector.create lowers to a native FASTCALL when Roblox Vector3 is a Luau vector
local hasNativeVectorCtor = vector ~= nil
	and vector.create ~= nil
	and Vector3 ~= nil
	and type(Vector3.new(0, 0, 0)) == "vector"

-- [ Primitives ]

Types.u8 = {
	read = buffer.readu8,
	write = buffer.writeu8,
	size = 1,
	getSize = fixedSize(1),
	isFixed = true,
} :: Type<number>

Types.u16 = {
	read = buffer.readu16,
	write = buffer.writeu16,
	size = 2,
	getSize = fixedSize(2),
	isFixed = true,
} :: Type<number>

Types.u32 = {
	read = buffer.readu32,
	write = buffer.writeu32,
	size = 4,
	getSize = fixedSize(4),
	isFixed = true,
} :: Type<number>

Types.i8 = {
	read = buffer.readi8,
	write = buffer.writei8,
	size = 1,
	getSize = fixedSize(1),
	isFixed = true,
} :: Type<number>

Types.i16 = {
	read = buffer.readi16,
	write = buffer.writei16,
	size = 2,
	getSize = fixedSize(2),
	isFixed = true,
} :: Type<number>

Types.i32 = {
	read = buffer.readi32,
	write = buffer.writei32,
	size = 4,
	getSize = fixedSize(4),
	isFixed = true,
} :: Type<number>

Types.f32 = {
	read = function(b: buffer, cursor: number)
		return sanitizeFloat(buffer.readf32(b, cursor))
	end,
	write = function(b: buffer, cursor: number, value: number)
		buffer.writef32(b, cursor, sanitizeFloat(value))
	end,
	size = 4,
	getSize = fixedSize(4),
	isFixed = true,
} :: Type<number>

Types.f64 = {
	read = function(b: buffer, cursor: number)
		return sanitizeFloat(buffer.readf64(b, cursor))
	end,
	write = function(b: buffer, cursor: number, value: number)
		buffer.writef64(b, cursor, sanitizeFloat(value))
	end,
	size = 8,
	getSize = fixedSize(8),
	isFixed = true,
} :: Type<number>

Types.bool = {
	read = function(b: buffer, cursor: number)
		return buffer.readu8(b, cursor) ~= 0
	end,
	write = function(b: buffer, cursor: number, value: boolean)
		buffer.writeu8(b, cursor, value and 1 or 0)
	end,
	size = 1,
	getSize = fixedSize(1),
	isFixed = true,
} :: Type<boolean>

Types.u4 = {
	read = function(b: buffer, cursor: number)
		return bit32.band(buffer.readu8(b, cursor), 0xF)
	end,
	write = function(b: buffer, cursor: number, value: number)
		buffer.writeu8(b, cursor, bit32.band(value, 0xF))
	end,
	size = 1,
	getSize = fixedSize(1),
	isFixed = true,
} :: Type<number>

-- [ Variable Size Types ]

local function readString8Span(b: buffer, cursor: number): (string, number)
	local len = buffer.readu8(b, cursor)
	local nextPos = cursor + 1
	if nextPos + len > buffer.len(b) then
		return "", nextPos
	end
	return buffer.readstring(b, nextPos, len), nextPos + len
end

local function writeString8Span(b: buffer, cursor: number, value: string): number
	local len = #value
	buffer.writeu8(b, cursor, len)
	buffer.writestring(b, cursor + 1, value, len)
	return cursor + 1 + len
end

local function readString16Span(b: buffer, cursor: number): (string, number)
	local len = buffer.readu16(b, cursor)
	local nextPos = cursor + 2
	if nextPos + len > buffer.len(b) then
		return "", nextPos
	end
	return buffer.readstring(b, nextPos, len), nextPos + len
end

local function writeString16Span(b: buffer, cursor: number, value: string): number
	local len = #value
	buffer.writeu16(b, cursor, len)
	buffer.writestring(b, cursor + 2, value, len)
	return cursor + 2 + len
end

Types.string8 = {
	read = function(b: buffer, cursor: number)
		local str = readString8Span(b, cursor)
		return str
	end,
	write = function(b: buffer, cursor: number, value: string)
		writeString8Span(b, cursor, value)
	end,
	readSpan = readString8Span,
	writeSpan = writeString8Span,
	size = 1,
	getSize = function(value: string)
		return 1 + #value
	end,
	isFixed = false,
	compressionProfile = "text",
} :: Type<string>

Types.string16 = {
	read = function(b: buffer, cursor: number)
		local str = readString16Span(b, cursor)
		return str
	end,
	write = function(b: buffer, cursor: number, value: string)
		writeString16Span(b, cursor, value)
	end,
	readSpan = readString16Span,
	writeSpan = writeString16Span,
	size = 2,
	getSize = function(value: string)
		return 2 + #value
	end,
	isFixed = false,
	compressionProfile = "text",
} :: Type<string>

-- [ Roblox Native Types ]

Types.Vector3 = if hasNativeVector3
	then {
			read = function(b: buffer, cursor: number)
				local v = bufferAny.readvectorf32x3(b, cursor)
				-- self-subtraction turns NaN and +-Inf into NaN, keeping finite reads allocation-free
				if (v.X - v.X) + (v.Y - v.Y) + (v.Z - v.Z) == 0 then
					return v
				end
				return Vector3.new(sanitizeFloat(v.X), sanitizeFloat(v.Y), sanitizeFloat(v.Z))
			end,
			write = function(b: buffer, cursor: number, value: Vector3)
				if (value.X - value.X) + (value.Y - value.Y) + (value.Z - value.Z) == 0 then
					bufferAny.writevectorf32x3(b, cursor, value)
				else
					bufferAny.writevectorf32x3(
						b,
						cursor,
						Vector3.new(sanitizeFloat(value.X), sanitizeFloat(value.Y), sanitizeFloat(value.Z))
					)
				end
			end,
			size = 12,
			getSize = fixedSize(12),
			isFixed = true,
		} :: Type<Vector3>
	else {
		read = function(b: buffer, cursor: number)
			local x = buffer.readf32(b, cursor)
			local y = buffer.readf32(b, cursor + 4)
			local z = buffer.readf32(b, cursor + 8)
			return Vector3.new(
				if x == x and x ~= math.huge and x ~= -math.huge then x else 0,
				if y == y and y ~= math.huge and y ~= -math.huge then y else 0,
				if z == z and z ~= math.huge and z ~= -math.huge then z else 0
			)
		end,
		write = function(b: buffer, cursor: number, value: Vector3)
			local x, y, z = value.X, value.Y, value.Z
			buffer.writef32(b, cursor, if x == x and x ~= math.huge and x ~= -math.huge then x else 0)
			buffer.writef32(b, cursor + 4, if y == y and y ~= math.huge and y ~= -math.huge then y else 0)
			buffer.writef32(b, cursor + 8, if z == z and z ~= math.huge and z ~= -math.huge then z else 0)
		end,
		size = 12,
		getSize = fixedSize(12),
		isFixed = true,
	} :: Type<Vector3>

Types.Vector2 = if hasNativeVector2
	then {
		read = function(b: buffer, cursor: number)
			local v = bufferAny.readvectorf32x2(b, cursor)
			if (v.X - v.X) + (v.Y - v.Y) == 0 then
				return v
			end
			return Vector2.new(sanitizeFloat(v.X), sanitizeFloat(v.Y))
		end,
		write = function(b: buffer, cursor: number, value: Vector2)
			if (value.X - value.X) + (value.Y - value.Y) == 0 then
				bufferAny.writevectorf32x2(b, cursor, value)
			else
				bufferAny.writevectorf32x2(b, cursor, Vector2.new(sanitizeFloat(value.X), sanitizeFloat(value.Y)))
			end
		end,
		size = 8,
		getSize = fixedSize(8),
		isFixed = true,
	} :: Type<Vector2>
	else {
		read = function(b: buffer, cursor: number)
			return Vector2.new(sanitizeFloat(buffer.readf32(b, cursor)), sanitizeFloat(buffer.readf32(b, cursor + 4)))
		end,
		write = function(b: buffer, cursor: number, value: Vector2)
			buffer.writef32(b, cursor, sanitizeFloat(value.X))
			buffer.writef32(b, cursor + 4, sanitizeFloat(value.Y))
		end,
		size = 8,
		getSize = fixedSize(8),
		isFixed = true,
	} :: Type<Vector2>

Types.Color3 = {
	read = function(b: buffer, cursor: number)
		local r = buffer.readu8(b, cursor) / 255
		local g = buffer.readu8(b, cursor + 1) / 255
		local bl = buffer.readu8(b, cursor + 2) / 255
		return Color3.new(r, g, bl)
	end,
	write = function(b: buffer, cursor: number, value: Color3)
		buffer.writeu8(b, cursor, math.clamp(math.round(value.R * 255), 0, 255))
		buffer.writeu8(b, cursor + 1, math.clamp(math.round(value.G * 255), 0, 255))
		buffer.writeu8(b, cursor + 2, math.clamp(math.round(value.B * 255), 0, 255))
	end,
	size = 3,
	getSize = fixedSize(3),
	isFixed = true,
} :: Type<Color3>

-- [ Specialized Optimization Types ]

--[[
	Vector3Quantized: compressed 6-byte Vector3.
	
	By default, this maps a 1024-stud range into 16-bit signed integers. 
	It provides ~0.03 stud precision while saving 6 bytes per position 
	compared to standard f32.
]]
function Types.Vector3Quantized(range: number?): Type<Vector3>
	local r = range or 1024
	local SCALE = 32767 / r

	return {
		read = function(b: buffer, cursor: number)
			local x = buffer.readi16(b, cursor) / SCALE
			local y = buffer.readi16(b, cursor + 2) / SCALE
			local z = buffer.readi16(b, cursor + 4) / SCALE
			return Vector3.new(x, y, z)
		end,
		write = function(b: buffer, cursor: number, value: Vector3)
			buffer.writei16(b, cursor, math.clamp(math.round(value.X * SCALE), -32767, 32767))
			buffer.writei16(b, cursor + 2, math.clamp(math.round(value.Y * SCALE), -32767, 32767))
			buffer.writei16(b, cursor + 4, math.clamp(math.round(value.Z * SCALE), -32767, 32767))
		end,
		size = 6,
		getSize = fixedSize(6),
		isFixed = true,
	}
end

--[[
	Float16: 2-byte floating point.
	Provides lower precision than f32 but significantly saves bandwidth.
	Based on Half-Precision (IEEE 754-2008).
]]
-- shared 12-byte scratch for scalar f16 and writevectorf32x3; safe because pack helpers never yield and Actors isolate module state
local f32Scratch = buffer.create(12)

-- 64 sign-and-exponent pairs (scale f32, bias f32); exp == 31 stores 0 so NaN and +-Inf decode to 0 without a branch
local f16Lut = buffer.create(64 * 8)
for s = 0, 1 do
	local sgn = if s == 1 then -1 else 1
	local base = s * 32
	buffer.writef32(f16Lut, base * 8, sgn * (2 ^ -24))
	buffer.writef32(f16Lut, base * 8 + 4, 0)
	for e = 1, 30 do
		buffer.writef32(f16Lut, (base + e) * 8, sgn * (2 ^ (e - 25)))
		buffer.writef32(f16Lut, (base + e) * 8 + 4, 1024)
	end
	buffer.writef32(f16Lut, (base + 31) * 8, 0)
	buffer.writef32(f16Lut, (base + 31) * 8 + 4, 0)
end

local function unpackF16(raw: number): number
	local idx = bit32.rshift(raw, 10) * 8
	return (buffer.readf32(f16Lut, idx + 4) + bit32.band(raw, 0x03FF)) * buffer.readf32(f16Lut, idx)
end

local function packF16Slow(sign: number, absBits: number, value: number): number
	if absBits >= 0x477FE000 then
		-- self-subtraction turns NaN and +-Inf into NaN so non-finite inputs collapse to 0
		if value - value ~= 0 then
			return 0
		end
		return sign + 0x7BFF
	end
	if absBits == 0 then
		return sign
	end
	local sub = math.round(math.abs(value) * 16777216)
	return sign + (if sub >= 1024 then 0x0400 else sub)
end

local function packF16(value: number): number
	buffer.writef32(f32Scratch, 0, value)
	local bits = buffer.readu32(f32Scratch, 0)
	local sign = bit32.band(bit32.rshift(bits, 16), 0x8000)
	local absBits = bit32.band(bits, 0x7FFFFFFF)
	if absBits >= 0x38800000 and absBits < 0x477FE000 then
		return sign + bit32.rshift(absBits - 0x37FFF000, 13)
	end
	if absBits == 0 then
		return sign
	end
	return packF16Slow(sign, absBits, value)
end

Types.f16 = {
	read = function(b: buffer, cursor: number)
		return unpackF16(buffer.readu16(b, cursor))
	end,
	write = function(b: buffer, cursor: number, value: number)
		buffer.writeu16(b, cursor, packF16(value))
	end,
	size = 2,
	getSize = fixedSize(2),
	isFixed = true,
} :: Type<number>

--[[
	Vector3F16: 6-byte Vector3 using Float16 for each component.
]]
Types.Vector3F16 = {
	read = if hasNativeVectorCtor
		then function(b: buffer, cursor: number): Vector3
			return vector.create(
				unpackF16(buffer.readu16(b, cursor)),
				unpackF16(buffer.readu16(b, cursor + 2)),
				unpackF16(buffer.readu16(b, cursor + 4))
			) :: any
		end
		else function(b: buffer, cursor: number): Vector3
			return Vector3.new(
				unpackF16(buffer.readu16(b, cursor)),
				unpackF16(buffer.readu16(b, cursor + 2)),
				unpackF16(buffer.readu16(b, cursor + 4))
			)
		end,
	write = if hasNativeVector3
		then function(b: buffer, cursor: number, value: Vector3)
			bufferAny.writevectorf32x3(f32Scratch, 0, value)
			local bx = buffer.readu32(f32Scratch, 0)
			local by = buffer.readu32(f32Scratch, 4)
			local bz = buffer.readu32(f32Scratch, 8)
			local ax = bit32.band(bx, 0x7FFFFFFF)
			local ay = bit32.band(by, 0x7FFFFFFF)
			local az = bit32.band(bz, 0x7FFFFFFF)
			-- unsigned range shift collapses all-normal check into one bit32.bor compare
			local nx = bit32.band(ax - 0x38800000, 0xFFFFFFFF)
			local ny = bit32.band(ay - 0x38800000, 0xFFFFFFFF)
			local nz = bit32.band(az - 0x38800000, 0xFFFFFFFF)
			local hx: number
			local hy: number
			local hz: number
			if bit32.bor(nx, ny, nz) < 0x0EFFE000 then
				hx = bit32.band(bit32.rshift(bx, 16), 0x8000) + bit32.rshift(ax - 0x37FFF000, 13)
				hy = bit32.band(bit32.rshift(by, 16), 0x8000) + bit32.rshift(ay - 0x37FFF000, 13)
				hz = bit32.band(bit32.rshift(bz, 16), 0x8000) + bit32.rshift(az - 0x37FFF000, 13)
			else
				hx = if nx < 0x0EFFE000
					then bit32.band(bit32.rshift(bx, 16), 0x8000) + bit32.rshift(ax - 0x37FFF000, 13)
					elseif ax == 0 then bit32.band(bit32.rshift(bx, 16), 0x8000)
					else packF16Slow(bit32.band(bit32.rshift(bx, 16), 0x8000), ax, value.X)
				hy = if ny < 0x0EFFE000
					then bit32.band(bit32.rshift(by, 16), 0x8000) + bit32.rshift(ay - 0x37FFF000, 13)
					elseif ay == 0 then bit32.band(bit32.rshift(by, 16), 0x8000)
					else packF16Slow(bit32.band(bit32.rshift(by, 16), 0x8000), ay, value.Y)
				hz = if nz < 0x0EFFE000
					then bit32.band(bit32.rshift(bz, 16), 0x8000) + bit32.rshift(az - 0x37FFF000, 13)
					elseif az == 0 then bit32.band(bit32.rshift(bz, 16), 0x8000)
					else packF16Slow(bit32.band(bit32.rshift(bz, 16), 0x8000), az, value.Z)
			end
			buffer.writeu32(b, cursor, bit32.bor(hx, bit32.lshift(hy, 16)))
			buffer.writeu16(b, cursor + 4, hz)
		end
		else function(b: buffer, cursor: number, value: Vector3)
			buffer.writeu16(b, cursor, packF16(value.X))
			buffer.writeu16(b, cursor + 2, packF16(value.Y))
			buffer.writeu16(b, cursor + 4, packF16(value.Z))
		end,
	size = 6,
	getSize = fixedSize(6),
	isFixed = true,
} :: Type<Vector3>

--[[
	Vector2Quantized: compressed 4-byte Vector2.
	
	Same quantization approach as Vector3Quantized but for 2D coordinates.
	Provides ~0.03 stud precision at the default 1024-stud range.
]]
function Types.Vector2Quantized(range: number?): Type<Vector2>
	local r = range or 1024
	local SCALE = 32767 / r

	return {
		read = function(b: buffer, cursor: number)
			local x = buffer.readi16(b, cursor) / SCALE
			local y = buffer.readi16(b, cursor + 2) / SCALE
			return Vector2.new(x, y)
		end,
		write = function(b: buffer, cursor: number, value: Vector2)
			buffer.writei16(b, cursor, math.clamp(math.round(value.X * SCALE), -32767, 32767))
			buffer.writei16(b, cursor + 2, math.clamp(math.round(value.Y * SCALE), -32767, 32767))
		end,
		size = 4,
		getSize = fixedSize(4),
		isFixed = true,
	}
end

--[[
	CFrame: high-efficiency 18-byte CFrame.
	
	Uses "smallest-three" quaternion compression. We drop the largest 
	quaternion component and reconstruct it on the receiver side. 
	This saves 10+ bytes per CFrame with negligible precision loss.
]]
Types.CFrame = {
	read = function(b: buffer, cursor: number)
		local px = sanitizeFloat(buffer.readf32(b, cursor))
		local py = sanitizeFloat(buffer.readf32(b, cursor + 4))
		local pz = sanitizeFloat(buffer.readf32(b, cursor + 8))
		local raw_a = buffer.readi16(b, cursor + 12)
		local raw_b = buffer.readi16(b, cursor + 14)
		local raw_c = buffer.readi16(b, cursor + 16)

		local largest = bit32.band(bit32.rshift(bit32.band(raw_a, 0xFFFF), 14), 3)
		local va = bit32.band(raw_a, 0x3FFF)
		if va >= 0x2000 then
			va = va - 0x4000
		end

		local QSCALE = 0.7071067811865476 / 8191
		local a = va * QSCALE
		local b_val = raw_b / 32767 * 0.7071067811865476
		local c_val = raw_c / 32767 * 0.7071067811865476

		local d = math.sqrt(math.max(0, 1 - (a * a + b_val * b_val + c_val * c_val)))
		local qx, qy, qz, qw
		if largest == 0 then
			qw, qx, qy, qz = d, a, b_val, c_val
		elseif largest == 1 then
			qx, qw, qy, qz = d, a, b_val, c_val
		elseif largest == 2 then
			qy, qw, qx, qz = d, a, b_val, c_val
		else
			qz, qw, qx, qy = d, a, b_val, c_val
		end

		local x2, y2, z2 = qx + qx, qy + qy, qz + qz
		local xx, xy, xz = qx * x2, qx * y2, qx * z2
		local yy, yz, zz = qy * y2, qy * z2, qz * z2
		local wx, wy, wz = qw * x2, qw * y2, qw * z2

		return CFrame.new(
			px,
			py,
			pz,
			1 - (yy + zz),
			xy - wz,
			xz + wy,
			xy + wz,
			1 - (xx + zz),
			yz - wx,
			xz - wy,
			yz + wx,
			1 - (xx + yy)
		)
	end,

	write = function(b: buffer, cursor: number, value: CFrame)
		local components = { value:GetComponents() }
		buffer.writef32(b, cursor, sanitizeFloat(components[1]))
		buffer.writef32(b, cursor + 4, sanitizeFloat(components[2]))
		buffer.writef32(b, cursor + 8, sanitizeFloat(components[3]))

		local r00, r01, r02 = components[4], components[5], components[6]
		local r10, r11, r12 = components[7], components[8], components[9]
		local r20, r21, r22 = components[10], components[11], components[12]

		local trace = r00 + r11 + r22
		local qw, qx, qy, qz
		if trace > 0 then
			local s = math.sqrt(trace + 1) * 2
			qw, qx, qy, qz = 0.25 * s, (r21 - r12) / s, (r02 - r20) / s, (r10 - r01) / s
		elseif r00 > r11 and r00 > r22 then
			local s = math.sqrt(1 + r00 - r11 - r22) * 2
			qw, qx, qy, qz = (r21 - r12) / s, 0.25 * s, (r01 + r10) / s, (r02 + r20) / s
		elseif r11 > r22 then
			local s = math.sqrt(1 + r11 - r00 - r22) * 2
			qw, qx, qy, qz = (r02 - r20) / s, (r01 + r10) / s, 0.25 * s, (r12 + r21) / s
		else
			local s = math.sqrt(1 + r22 - r00 - r11) * 2
			qw, qx, qy, qz = (r10 - r01) / s, (r02 + r20) / s, (r12 + r21) / s, 0.25 * s
		end

		local mag = math.sqrt(qw * qw + qx * qx + qy * qy + qz * qz)
		qw, qx, qy, qz = qw / mag, qx / mag, qy / mag, qz / mag

		local abs_w, abs_x, abs_y, abs_z = math.abs(qw), math.abs(qx), math.abs(qy), math.abs(qz)
		local largest, max_val = 0, abs_w
		if abs_x > max_val then
			largest, max_val = 1, abs_x
		end
		if abs_y > max_val then
			largest, max_val = 2, abs_y
		end
		if abs_z > max_val then
			largest = 3
		end

		local vals = { qw, qx, qy, qz }
		if vals[largest + 1] < 0 then
			qw, qx, qy, qz = -qw, -qx, -qy, -qz
		end

		local a, b_val, c_val
		if largest == 0 then
			a, b_val, c_val = qx, qy, qz
		elseif largest == 1 then
			a, b_val, c_val = qw, qy, qz
		elseif largest == 2 then
			a, b_val, c_val = qw, qx, qz
		else
			a, b_val, c_val = qw, qx, qy
		end

		local QSCALE_INV = 8191 / 0.7071067811865476
		local enc_a = math.clamp(math.round(a * QSCALE_INV), -8191, 8191)
		local packed_a = bit32.bor(bit32.band(enc_a, 0x3FFF), bit32.lshift(largest, 14))

		buffer.writeu16(b, cursor + 12, packed_a)
		local QSCALE_B = 32767 / 0.7071067811865476
		buffer.writei16(b, cursor + 14, math.clamp(math.round(b_val * QSCALE_B), -32767, 32767))
		buffer.writei16(b, cursor + 16, math.clamp(math.round(c_val * QSCALE_B), -32767, 32767))
	end,
	size = 18,
	getSize = fixedSize(18),
	isFixed = true,
} :: Type<CFrame>

-- [ Collection Wrappers ]

function Types.optional(innerType: Type<any>): Type<any>
	return {
		read = function(b: buffer, cursor: number)
			if buffer.readu8(b, cursor) == 0 then
				return nil
			end
			return innerType.read(b, cursor + 1)
		end,
		write = function(b: buffer, cursor: number, value: any)
			if value == nil then
				buffer.writeu8(b, cursor, 0)
			else
				buffer.writeu8(b, cursor, 1)
				innerType.write(b, cursor + 1, value)
			end
		end,
		size = 1,
		getSize = function(value: any)
			return if value == nil then 1 else 1 + innerType.getSize(value)
		end,
		isFixed = false,
		compressionProfile = innerType.compressionProfile,
	}
end

local function readString8ArraySpan(b: buffer, cursor: number): ({ any }, number)
	local bufLen = buffer.len(b)
	if cursor + 2 > bufLen then
		return {}, cursor + 2
	end
	local len = buffer.readu16(b, cursor)
	local maxPossible = math.floor((bufLen - cursor - 2) / 2)
	if len > maxPossible then
		-- reject truncated counts before allocating so partial buffers never fabricate empty strings
		return {}, cursor + 2
	end
	local arr, pos = table.create(len), cursor + 2
	for i = 1, len do
		local nextPos = pos + 2
		if nextPos > bufLen then
			-- return cursor + 2 to match cursor + getSize({}) on truncation
			return {}, cursor + 2
		end
		local strLen = buffer.readu16(b, pos)
		local endPos = nextPos + strLen
		if strLen > 255 or endPos > bufLen then
			return {}, cursor + 2
		end
		arr[i] = buffer.readstring(b, nextPos, strLen)
		pos = endPos
	end
	return arr, pos
end

local function writeString8ArraySpan(b: buffer, cursor: number, value: { any }): number
	local len = #value
	buffer.writeu16(b, cursor, len)
	local pos = cursor + 2
	for i = 1, len do
		local str = value[i]
		local strLen = #str
		-- branch avoids a per-element C assert call on valid strings
		if strLen > 255 then
			error("string8 values cannot exceed 255 bytes", 2)
		end
		-- u16 element lengths give zstd cleaner match anchors on string arrays than u8
		buffer.writeu16(b, pos, strLen)
		buffer.writestring(b, pos + 2, str, strLen)
		pos += 2 + strLen
	end
	return pos
end

local function readString16ArraySpan(b: buffer, cursor: number): ({ any }, number)
	local bufLen = buffer.len(b)
	if cursor + 2 > bufLen then
		return {}, cursor + 2
	end
	local len = buffer.readu16(b, cursor)
	local maxPossible = math.floor((bufLen - cursor - 2) / 2)
	len = math.min(len, math.max(maxPossible, 0))
	local arr, pos = table.create(len), cursor + 2
	for i = 1, len do
		local nextPos = pos + 2
		if nextPos > bufLen then
			return {}, cursor + 2
		end
		local strLen = buffer.readu16(b, pos)
		local endPos = nextPos + strLen
		if endPos > bufLen then
			return {}, cursor + 2
		end
		arr[i] = buffer.readstring(b, nextPos, strLen)
		pos = endPos
	end
	return arr, pos
end

local function writeString16ArraySpan(b: buffer, cursor: number, value: { any }): number
	local len = #value
	buffer.writeu16(b, cursor, len)
	local pos = cursor + 2
	for i = 1, len do
		local str = value[i]
		local strLen = #str
		buffer.writeu16(b, pos, strLen)
		buffer.writestring(b, pos + 2, str, strLen)
		pos += 2 + strLen
	end
	return pos
end

function Types.array(elementType: Type<any>): Type<{ any }>
	-- [ Fast-Path Unrolling for Common Primitives ]
	-- Eliminates thousands of per-element function call overheads by inlining buffer operations
	if elementType == Types.Vector3 then
		if hasNativeVector3 then
			local function readVec3Span(b: buffer, cursor: number): ({ any }, number)
				local bufLen = buffer.len(b)
				local len = buffer.readu16(b, cursor)
				local maxPossible = math.floor((bufLen - cursor - 2) / 12)
				len = math.min(len, math.max(maxPossible, 0))
				local arr, pos = table.create(len), cursor + 2
				for i = 1, len do
					local v = bufferAny.readvectorf32x3(b, pos)
					if (v.X - v.X) + (v.Y - v.Y) + (v.Z - v.Z) == 0 then
						arr[i] = v
					else
						arr[i] = Vector3.new(sanitizeFloat(v.X), sanitizeFloat(v.Y), sanitizeFloat(v.Z))
					end
					pos += 12
				end
				return arr, pos
			end
			local function writeVec3Span(b: buffer, cursor: number, value: { any }): number
				local len = #value
				buffer.writeu16(b, cursor, len)
				local pos = cursor + 2
				for i = 1, len do
					local val = value[i]
					if (val.X - val.X) + (val.Y - val.Y) + (val.Z - val.Z) == 0 then
						bufferAny.writevectorf32x3(b, pos, val)
					else
						bufferAny.writevectorf32x3(
							b,
							pos,
							Vector3.new(sanitizeFloat(val.X), sanitizeFloat(val.Y), sanitizeFloat(val.Z))
						)
					end
					pos += 12
				end
				return pos
			end
			return {
				read = function(b: buffer, cursor: number)
					local arr = readVec3Span(b, cursor)
					return arr
				end,
				write = function(b: buffer, cursor: number, value: { any })
					writeVec3Span(b, cursor, value)
				end,
				readSpan = readVec3Span,
				writeSpan = writeVec3Span,
				size = 2,
				getSize = function(value: { any })
					return 2 + (#value * 12)
				end,
				isFixed = false,
				_decodeSafe = true,
			}
		end
		local function readVec3ScalarSpan(b: buffer, cursor: number): ({ any }, number)
			local bufLen = buffer.len(b)
			local len = buffer.readu16(b, cursor)
			-- Cap allocation: exploiter can't claim 65535 elements in a tiny buffer.
			local maxPossible = math.floor((bufLen - cursor - 2) / 12)
			len = math.min(len, math.max(maxPossible, 0))
			local arr, pos = table.create(len), cursor + 2
			for i = 1, len do
				local x = buffer.readf32(b, pos)
				local y = buffer.readf32(b, pos + 4)
				local z = buffer.readf32(b, pos + 8)
				arr[i] = Vector3.new(
					if x == x and x ~= math.huge and x ~= -math.huge then x else 0,
					if y == y and y ~= math.huge and y ~= -math.huge then y else 0,
					if z == z and z ~= math.huge and z ~= -math.huge then z else 0
				)
				pos += 12
			end
			return arr, pos
		end
		local function writeVec3ScalarSpan(b: buffer, cursor: number, value: { any }): number
			local len = #value
			buffer.writeu16(b, cursor, len)
			local pos = cursor + 2
			for i = 1, len do
				local val = value[i]
				local x, y, z = val.X, val.Y, val.Z
				buffer.writef32(b, pos, if x == x and x ~= math.huge and x ~= -math.huge then x else 0)
				buffer.writef32(b, pos + 4, if y == y and y ~= math.huge and y ~= -math.huge then y else 0)
				buffer.writef32(b, pos + 8, if z == z and z ~= math.huge and z ~= -math.huge then z else 0)
				pos += 12
			end
			return pos
		end
		return {
			read = function(b: buffer, cursor: number)
				local arr = readVec3ScalarSpan(b, cursor)
				return arr
			end,
			write = function(b: buffer, cursor: number, value: { any })
				writeVec3ScalarSpan(b, cursor, value)
			end,
			readSpan = readVec3ScalarSpan,
			writeSpan = writeVec3ScalarSpan,
			size = 2,
			getSize = function(value: { any })
				return 2 + (#value * 12)
			end,
			isFixed = false,
			_decodeSafe = true,
		}
	elseif elementType == Types.Vector3F16 then
		local readF16Span = if hasNativeVectorCtor
			then function(b: buffer, cursor: number): ({ any }, number)
				local bufLen = buffer.len(b)
				local len = buffer.readu16(b, cursor)
				-- cap allocation so a forged header cannot request 65535 elements from a tiny buffer
				local maxPossible = math.floor((bufLen - cursor - 2) / 6)
				len = math.min(len, math.max(maxPossible, 0))
				local arr, pos = table.create(len), cursor + 2
				for i = 1, len do
					arr[i] = vector.create(
						unpackF16(buffer.readu16(b, pos)),
						unpackF16(buffer.readu16(b, pos + 2)),
						unpackF16(buffer.readu16(b, pos + 4))
					) :: any
					pos += 6
				end
				return arr, pos
			end
			else function(b: buffer, cursor: number): ({ any }, number)
				local bufLen = buffer.len(b)
				local len = buffer.readu16(b, cursor)
				local maxPossible = math.floor((bufLen - cursor - 2) / 6)
				len = math.min(len, math.max(maxPossible, 0))
				local arr, pos = table.create(len), cursor + 2
				for i = 1, len do
					arr[i] = Vector3.new(
						unpackF16(buffer.readu16(b, pos)),
						unpackF16(buffer.readu16(b, pos + 2)),
						unpackF16(buffer.readu16(b, pos + 4))
					)
					pos += 6
				end
				return arr, pos
			end
		local writeF16Span = if hasNativeVector3
			then function(b: buffer, cursor: number, value: { any }): number
				local len = #value
				buffer.writeu16(b, cursor, len)
				local pos = cursor + 2
				for i = 1, len do
					local val = value[i]
					bufferAny.writevectorf32x3(f32Scratch, 0, val)
					local bx = buffer.readu32(f32Scratch, 0)
					local by = buffer.readu32(f32Scratch, 4)
					local bz = buffer.readu32(f32Scratch, 8)
					local ax = bit32.band(bx, 0x7FFFFFFF)
					local ay = bit32.band(by, 0x7FFFFFFF)
					local az = bit32.band(bz, 0x7FFFFFFF)
					local nx = bit32.band(ax - 0x38800000, 0xFFFFFFFF)
					local ny = bit32.band(ay - 0x38800000, 0xFFFFFFFF)
					local nz = bit32.band(az - 0x38800000, 0xFFFFFFFF)
					local hx: number
					local hy: number
					local hz: number
					if bit32.bor(nx, ny, nz) < 0x0EFFE000 then
						hx = bit32.band(bit32.rshift(bx, 16), 0x8000) + bit32.rshift(ax - 0x37FFF000, 13)
						hy = bit32.band(bit32.rshift(by, 16), 0x8000) + bit32.rshift(ay - 0x37FFF000, 13)
						hz = bit32.band(bit32.rshift(bz, 16), 0x8000) + bit32.rshift(az - 0x37FFF000, 13)
					else
						hx = if nx < 0x0EFFE000
							then bit32.band(bit32.rshift(bx, 16), 0x8000) + bit32.rshift(ax - 0x37FFF000, 13)
							elseif ax == 0 then bit32.band(bit32.rshift(bx, 16), 0x8000)
							else packF16Slow(bit32.band(bit32.rshift(bx, 16), 0x8000), ax, val.X)
						hy = if ny < 0x0EFFE000
							then bit32.band(bit32.rshift(by, 16), 0x8000) + bit32.rshift(ay - 0x37FFF000, 13)
							elseif ay == 0 then bit32.band(bit32.rshift(by, 16), 0x8000)
							else packF16Slow(bit32.band(bit32.rshift(by, 16), 0x8000), ay, val.Y)
						hz = if nz < 0x0EFFE000
							then bit32.band(bit32.rshift(bz, 16), 0x8000) + bit32.rshift(az - 0x37FFF000, 13)
							elseif az == 0 then bit32.band(bit32.rshift(bz, 16), 0x8000)
							else packF16Slow(bit32.band(bit32.rshift(bz, 16), 0x8000), az, val.Z)
					end
					buffer.writeu32(b, pos, bit32.bor(hx, bit32.lshift(hy, 16)))
					buffer.writeu16(b, pos + 4, hz)
					pos += 6
				end
				return pos
			end
			else function(b: buffer, cursor: number, value: { any }): number
				local len = #value
				buffer.writeu16(b, cursor, len)
				local pos = cursor + 2
				for i = 1, len do
					local val = value[i]
					buffer.writeu16(b, pos, packF16(val.X))
					buffer.writeu16(b, pos + 2, packF16(val.Y))
					buffer.writeu16(b, pos + 4, packF16(val.Z))
					pos += 6
				end
				return pos
			end
		return {
			read = function(b: buffer, cursor: number)
				local arr = readF16Span(b, cursor)
				return arr
			end,
			write = function(b: buffer, cursor: number, value: { any })
				writeF16Span(b, cursor, value)
			end,
			readSpan = readF16Span,
			writeSpan = writeF16Span,
			size = 2,
			getSize = function(value: { any })
				return 2 + (#value * 6)
			end,
			isFixed = false,
			_decodeSafe = true,
		}
	elseif elementType == Types.bool then
		local function readBoolSpan(b: buffer, cursor: number): ({ any }, number)
			local bufLen = buffer.len(b)
			local len = buffer.readu16(b, cursor)
			local maxPossible = (bufLen - cursor - 2) * 8
			len = math.min(len, math.max(maxPossible, 0))
			local arr, pos = table.create(len), cursor + 2
			local fullEnd = len - (len % 8)

			for i = 1, fullEnd, 8 do
				local byte = buffer.readu8(b, pos)
				arr[i] = bit32.btest(byte, 1)
				arr[i + 1] = bit32.btest(byte, 2)
				arr[i + 2] = bit32.btest(byte, 4)
				arr[i + 3] = bit32.btest(byte, 8)
				arr[i + 4] = bit32.btest(byte, 16)
				arr[i + 5] = bit32.btest(byte, 32)
				arr[i + 6] = bit32.btest(byte, 64)
				arr[i + 7] = bit32.btest(byte, 128)
				pos += 1
			end

			if fullEnd < len then
				local byte = buffer.readu8(b, pos)
				local bit = 1
				for i = fullEnd + 1, len do
					arr[i] = bit32.btest(byte, bit)
					bit += bit
				end
				pos += 1
			end

			return arr, pos
		end
		local function writeBoolSpan(b: buffer, cursor: number, value: { any }): number
			local len = #value
			buffer.writeu16(b, cursor, len)
			local pos = cursor + 2
			local fullEnd = len - (len % 8)

			for i = 1, fullEnd, 8 do
				local byte = 0
				if value[i] then
					byte += 1
				end
				if value[i + 1] then
					byte += 2
				end
				if value[i + 2] then
					byte += 4
				end
				if value[i + 3] then
					byte += 8
				end
				if value[i + 4] then
					byte += 16
				end
				if value[i + 5] then
					byte += 32
				end
				if value[i + 6] then
					byte += 64
				end
				if value[i + 7] then
					byte += 128
				end
				buffer.writeu8(b, pos, byte)
				pos += 1
			end

			if fullEnd < len then
				local byte = 0
				local bit = 1
				for i = fullEnd + 1, len do
					if value[i] then
						byte += bit
					end
					bit += bit
				end
				buffer.writeu8(b, pos, byte)
				pos += 1
			end

			return pos
		end
		return {
			read = function(b: buffer, cursor: number)
				local arr = readBoolSpan(b, cursor)
				return arr
			end,
			write = function(b: buffer, cursor: number, value: { any })
				writeBoolSpan(b, cursor, value)
			end,
			readSpan = readBoolSpan,
			writeSpan = writeBoolSpan,
			size = 2,
			getSize = function(value: { any })
				return 2 + math.floor((#value + 7) / 8)
			end,
			isFixed = false,
			compressionProfile = "bitpacked",
			_decodeSafe = true,
		}
	elseif elementType == Types.string8 then
		return {
			read = function(b: buffer, cursor: number)
				local arr = readString8ArraySpan(b, cursor)
				return arr
			end,
			write = function(b: buffer, cursor: number, value: { any })
				writeString8ArraySpan(b, cursor, value)
			end,
			readSpan = readString8ArraySpan,
			writeSpan = writeString8ArraySpan,
			size = 2,
			getSize = function(value: { any })
				local total = 2
				for i = 1, #value do
					total += 2 + #value[i]
				end
				return total
			end,
			isFixed = false,
			compressionProfile = "text",
			_decodeSafe = true,
		}
	elseif elementType == Types.string16 then
		return {
			read = function(b: buffer, cursor: number)
				local arr = readString16ArraySpan(b, cursor)
				return arr
			end,
			write = function(b: buffer, cursor: number, value: { any })
				writeString16ArraySpan(b, cursor, value)
			end,
			readSpan = readString16ArraySpan,
			writeSpan = writeString16ArraySpan,
			size = 2,
			getSize = function(value: { any })
				local total = 2
				for i = 1, #value do
					total += 2 + #value[i]
				end
				return total
			end,
			isFixed = false,
			compressionProfile = "text",
			_decodeSafe = true,
		}
	elseif elementType == Types.u8 then
		local function readU8Span(b: buffer, cursor: number): ({ any }, number)
			local bufLen = buffer.len(b)
			local len = buffer.readu16(b, cursor)
			local maxPossible = bufLen - cursor - 2
			len = math.min(len, math.max(maxPossible, 0))
			local arr, pos = table.create(len), cursor + 2
			for i = 1, len do
				arr[i] = buffer.readu8(b, pos)
				pos += 1
			end
			return arr, pos
		end
		local function writeU8Span(b: buffer, cursor: number, value: { any }): number
			local len = #value
			buffer.writeu16(b, cursor, len)
			local pos = cursor + 2
			for i = 1, len do
				buffer.writeu8(b, pos, value[i])
				pos += 1
			end
			return pos
		end
		return {
			read = function(b: buffer, cursor: number)
				local arr = readU8Span(b, cursor)
				return arr
			end,
			write = function(b: buffer, cursor: number, value: { any })
				writeU8Span(b, cursor, value)
			end,
			readSpan = readU8Span,
			writeSpan = writeU8Span,
			size = 2,
			getSize = function(value: { any })
				return 2 + #value
			end,
			isFixed = false,
			_decodeSafe = true,
		}
	elseif elementType == Types.f32 then
		local function readF32Span(b: buffer, cursor: number): ({ any }, number)
			local bufLen = buffer.len(b)
			local len = buffer.readu16(b, cursor)
			local maxPossible = math.floor((bufLen - cursor - 2) / 4)
			len = math.min(len, math.max(maxPossible, 0))
			local arr, pos = table.create(len), cursor + 2
			for i = 1, len do
				arr[i] = sanitizeFloat(buffer.readf32(b, pos))
				pos += 4
			end
			return arr, pos
		end
		local function writeF32Span(b: buffer, cursor: number, value: { any }): number
			local len = #value
			buffer.writeu16(b, cursor, len)
			local pos = cursor + 2
			for i = 1, len do
				buffer.writef32(b, pos, sanitizeFloat(value[i]))
				pos += 4
			end
			return pos
		end
		return {
			read = function(b: buffer, cursor: number)
				local arr = readF32Span(b, cursor)
				return arr
			end,
			write = function(b: buffer, cursor: number, value: { any })
				writeF32Span(b, cursor, value)
			end,
			readSpan = readF32Span,
			writeSpan = writeF32Span,
			size = 2,
			getSize = function(value: { any })
				return 2 + (#value * 4)
			end,
			isFixed = false,
			compressionProfile = elementType.compressionProfile,
			_decodeSafe = true,
		}
	end

	-- [ Standard Path: Fixed-Size Element Types ]
	-- Pre-capture step size to avoid per-element getSize() calls and conditional branches.
	if elementType.isFixed then
		local step = elementType.size
		local elemRead = elementType.read
		local elemWrite = elementType.write
		local function readFixedElemSpan(b: buffer, cursor: number): ({ any }, number)
			local bufLen = buffer.len(b)
			local len = buffer.readu16(b, cursor)
			local maxPossible = math.floor((bufLen - cursor - 2) / step)
			len = math.min(len, math.max(maxPossible, 0))
			local arr, pos = table.create(len), cursor + 2
			for i = 1, len do
				arr[i] = elemRead(b, pos)
				pos += step
			end
			return arr, pos
		end
		local function writeFixedElemSpan(b: buffer, cursor: number, value: { any }): number
			local len = #value
			buffer.writeu16(b, cursor, len)
			local pos = cursor + 2
			for i = 1, len do
				elemWrite(b, pos, value[i])
				pos += step
			end
			return pos
		end
		return {
			read = function(b: buffer, cursor: number)
				local arr = readFixedElemSpan(b, cursor)
				return arr
			end,
			write = function(b: buffer, cursor: number, value: { any })
				writeFixedElemSpan(b, cursor, value)
			end,
			readSpan = readFixedElemSpan,
			writeSpan = writeFixedElemSpan,
			size = 2,
			getSize = function(value: { any })
				return 2 + (#value * step)
			end,
			isFixed = false,
		}
	end

	-- [ Standard Path: Variable-Size Element Types ]
	return {
		read = function(b: buffer, cursor: number)
			local bufLen = buffer.len(b)
			local len = buffer.readu16(b, cursor)
			local maxPossible = bufLen - cursor - 2
			len = math.min(len, math.max(maxPossible, 0))
			local arr, pos = table.create(len), cursor + 2

			for i = 1, len do
				local val = elementType.read(b, pos)
				arr[i] = val
				pos += elementType.getSize(val)
			end
			return arr
		end,
		write = function(b: buffer, cursor: number, value: { any })
			local len = #value
			buffer.writeu16(b, cursor, len)
			local pos = cursor + 2

			for i = 1, len do
				local val = value[i]
				elementType.write(b, pos, val)
				pos += elementType.getSize(val)
			end
		end,
		size = 2,
		getSize = function(value: { any })
			local total = 2
			for i = 1, #value do
				total += elementType.getSize(value[i])
			end
			return total
		end,
		isFixed = false,
		compressionProfile = elementType.compressionProfile,
	}
end

function Types.map(keyType: Type<any>, valueType: Type<any>): Type<{ [any]: any }>
	return {
		read = function(b: buffer, cursor: number)
			local bufLen = buffer.len(b)
			local count = buffer.readu16(b, cursor)
			-- Cap iteration count: can't have more entries than remaining bytes.
			local maxPossible = bufLen - cursor - 2
			count = math.min(count, math.max(maxPossible, 0))
			local result, pos = {}, cursor + 2
			local kFixed, vFixed = keyType.isFixed, valueType.isFixed
			local kStep, vStep = keyType.size, valueType.size

			for _ = 1, count do
				local key = keyType.read(b, pos)
				pos += kFixed and kStep or keyType.getSize(key)

				local val = valueType.read(b, pos)
				pos += vFixed and vStep or valueType.getSize(val)
				result[key] = val
			end
			return result
		end,
		write = function(b: buffer, cursor: number, value: { [any]: any })
			local keys, n = {}, 0
			for k in value do
				n += 1
				keys[n] = k
			end
			table.sort(keys, function(a, b_key)
				return tostring(a) < tostring(b_key)
			end)

			buffer.writeu16(b, cursor, n)
			local pos = cursor + 2
			local kFixed, vFixed = keyType.isFixed, valueType.isFixed
			local kStep, vStep = keyType.size, valueType.size

			for i = 1, n do
				local k = keys[i]
				local v = value[k]
				keyType.write(b, pos, k)
				pos += kFixed and kStep or keyType.getSize(k)
				valueType.write(b, pos, v)
				pos += vFixed and vStep or valueType.getSize(v)
			end
		end,
		size = 2,
		getSize = function(value: { [any]: any })
			if keyType.isFixed and valueType.isFixed then
				local count = 0
				for _ in value do
					count += 1
				end
				return 2 + (count * (keyType.size + valueType.size))
			end

			local total = 2
			for k, v in value do
				total += keyType.getSize(k) + valueType.getSize(v)
			end
			return total
		end,
		isFixed = false,
		compressionProfile = if keyType.compressionProfile == valueType.compressionProfile
			then keyType.compressionProfile
			else nil,
	}
end

function Types.enum(values: { string }): Type<string>
	local toIndex, toValue = {}, {}
	for i, v in values do
		toIndex[v], toValue[i - 1] = i - 1, v
	end

	return {
		read = function(b: buffer, cursor: number)
			local idx = buffer.readu8(b, cursor)
			return toValue[idx] or values[1]
		end,
		write = function(b: buffer, cursor: number, value: string)
			buffer.writeu8(b, cursor, toIndex[value] or 0)
		end,
		size = 1,
		getSize = fixedSize(1),
		isFixed = true,
	}
end

-- ByteNet-style names, kept on purpose
Types.string = Types.string16
Types.uint8 = Types.u8
Types.int8 = Types.i8
Types.uint16 = Types.u16
Types.int16 = Types.i16
Types.uint32 = Types.u32
Types.int32 = Types.i32
Types.float32 = Types.f32
Types.float64 = Types.f64

return Types
