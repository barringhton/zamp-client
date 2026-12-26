-- ZAMP wire format, little-endian, same layout as the Go server (server/proto.go).

local ffi = require 'ffi'

local M = {}

M.EV_FLIGHT, M.EV_IMPACT, M.EV_GROUND_FIRE = 18, 19, 20
M.SEAT = 41
M.POPULATION = 42
M.TAKEN_PICKUPS = 43
M.AIR = 44
M.MAGIC, M.VERSION, M.PROTO, M.REL = 0x415A, 2, 4, 0x80
M.HDR, M.MTU = 12, 1200
M.EV_RESCUE_JOIN = 21
M.EV_FENCE = 22
M.PROFILE, M.PARTY, M.MEET, M.EV_BOARDING, M.EV_EVAC_FAILED = 38, 39, 40, 16, 17

M.ACK, M.HELLO, M.WELCOME, M.BYE, M.SYNC = 0, 1, 2, 3, 4
M.CHAT, M.JOIN, M.LEAVE, M.NEW, M.DEL = 5, 6, 7, 8, 9
M.BIND, M.PING, M.PONG, M.OWNER, M.SPAWN = 10, 11, 12, 13, 14
M.CLAIM, M.TIME, M.TAKE, M.HIT, M.EVENT = 15, 18, 19, 20, 21
-- Codes 24 and 25 remain reserved for compatibility with older builds.
M.KICK, M.MODE = 26, 27
M.STATE, M.STATEDEF, M.TWIN = 28, 29, 30
M.GROUP, M.STATUS, M.CAMP = 31, 32, 33
M.INV, M.GIVE, M.MATCH, M.AFK = 34, 35, 36, 37

M.PED, M.VEH, M.PICKUP, M.OBJECT = 1, 2, 3, 4
M.FIRST_WORLD_ID = 1024

M.EV_DEATH, M.EV_EXPLOSION, M.EV_SHOT, M.EV_PICKUP, M.EV_CARFLAGS, M.EV_ESCAPED = 1, 2, 3, 4, 5, 6
M.EV_CARLOCK, M.EV_THROW, M.EV_EVAC, M.EV_CARWHEELS, M.EV_CARFUEL, M.EV_SOUND3D, M.EV_FIRE, M.EV_CARACT, M.EV_GATE = 7, 8, 9, 10, 11, 12, 13, 14, 15

local u8p = ffi.typeof('uint8_t*')
local u16p = ffi.typeof('uint16_t*')
local i16p = ffi.typeof('int16_t*')
local u32p = ffi.typeof('uint32_t*')
local i32p = ffi.typeof('int32_t*')
local f32p = ffi.typeof('float*')

-- Writer over a growable FFI buffer.
local W = {}
W.__index = W

function M.writer(cap)
	cap = cap or 1400
	return setmetatable({buf = ffi.new('uint8_t[?]', cap), cap = cap, n = 0}, W)
end

function W:reset()
	self.n = 0
	return self
end

function W:room(k)
	if self.n + k <= self.cap then return end
	local cap = self.cap * 2
	while cap < self.n + k do cap = cap * 2 end
	local nb = ffi.new('uint8_t[?]', cap)
	ffi.copy(nb, self.buf, self.n)
	self.buf, self.cap = nb, cap
end

function W:u8(v)
	self:room(1)
	self.buf[self.n] = v
	self.n = self.n + 1
	return self
end

function W:u16(v)
	self:room(2)
	ffi.cast(u16p, self.buf + self.n)[0] = v
	self.n = self.n + 2
	return self
end

function W:i16(v)
	if v > 32767 then v = 32767 elseif v < -32767 then v = -32767 end
	self:room(2)
	ffi.cast(i16p, self.buf + self.n)[0] = v
	self.n = self.n + 2
	return self
end

-- bit.* results are signed; a negative number stored into uint32_t is 0.
function W:u32(v)
	self:room(4)
	if v < 0 then v = v + 4294967296 end
	ffi.cast(u32p, self.buf + self.n)[0] = v
	self.n = self.n + 4
	return self
end

function W:f32(v)
	self:room(4)
	ffi.cast(f32p, self.buf + self.n)[0] = v
	self.n = self.n + 4
	return self
end

function W:bytes(s)
	self:room(#s)
	ffi.copy(self.buf + self.n, s, #s)
	self.n = self.n + #s
	return self
end

function W:str(s, max)
	s = s or ''
	if #s > (max or 255) then s = s:sub(1, max or 255) end
	return self:u8(#s):bytes(s)
end

function W:str16(s)
	s = s or ''
	if #s > 60000 then s = s:sub(1, 60000) end
	return self:u16(#s):bytes(s)
end

function W:blob(s)
	if #s > 255 then s = s:sub(1, 255) end
	return self:u8(#s):bytes(s)
end

function W:string()
	return ffi.string(self.buf, self.n)
end

-- Reader over a Lua string.
local R = {}
R.__index = R

function M.reader(s, at)
	local n = #s
	local buf = ffi.new('uint8_t[?]', n + 8)
	ffi.copy(buf, s, n)
	return setmetatable({s = s, buf = buf, i = at or 0, n = n, bad = false}, R)
end

function R:has(k)
	if self.i + k > self.n then
		self.bad = true
		return false
	end
	return true
end

function R:left() return self.n - self.i end

function R:u8()
	if not self:has(1) then return 0 end
	local v = self.buf[self.i]
	self.i = self.i + 1
	return v
end

function R:u16()
	if not self:has(2) then return 0 end
	local v = ffi.cast(u16p, self.buf + self.i)[0]
	self.i = self.i + 2
	return v
end

function R:i16()
	if not self:has(2) then return 0 end
	local v = ffi.cast(i16p, self.buf + self.i)[0]
	self.i = self.i + 2
	return v
end

function R:u32()
	if not self:has(4) then return 0 end
	local v = ffi.cast(u32p, self.buf + self.i)[0]
	self.i = self.i + 4
	return tonumber(v)
end

function R:i32()
	if not self:has(4) then return 0 end
	local v = ffi.cast(i32p, self.buf + self.i)[0]
	self.i = self.i + 4
	return tonumber(v)
end

function R:f32()
	if not self:has(4) then return 0 end
	local v = ffi.cast(f32p, self.buf + self.i)[0]
	self.i = self.i + 4
	if v ~= v or v == math.huge or v == -math.huge then
		self.bad = true
		return 0
	end
	return v
end

function R:bytes(k)
	if not self:has(k) then return '' end
	local s = self.s:sub(self.i + 1, self.i + k)
	self.i = self.i + k
	return s
end

function R:str() return self:bytes(self:u8()) end
function R:str16() return self:bytes(self:u16()) end
function R:blob() return self:bytes(self:u8()) end

return M
