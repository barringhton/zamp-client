-- GTA San Andreas 1.0 US memory layout. zombie_andreas.exe is that image, so
-- these are the game's own pools, entities and functions.

local ffi = require 'ffi'
local bit = require 'bit'

local M = {}

local u8p = ffi.typeof('uint8_t*')
local i8p = ffi.typeof('int8_t*')
local u16p = ffi.typeof('uint16_t*')
local i16p = ffi.typeof('int16_t*')
local u32p = ffi.typeof('uint32_t*')
local i32p = ffi.typeof('int32_t*')
local f32p = ffi.typeof('float*')

function M.u8(a) return ffi.cast(u8p, a)[0] end
function M.i8(a) return ffi.cast(i8p, a)[0] end
function M.u16(a) return ffi.cast(u16p, a)[0] end
function M.i16(a) return ffi.cast(i16p, a)[0] end
function M.u32(a) return tonumber(ffi.cast(u32p, a)[0]) end
function M.i32(a) return ffi.cast(i32p, a)[0] end
function M.f32(a) return ffi.cast(f32p, a)[0] end
function M.w8(a, v) ffi.cast(u8p, a)[0] = v end
function M.w16(a, v) ffi.cast(u16p, a)[0] = v end
function M.w32(a, v) if v < 0 then v = v + 4294967296 end ffi.cast(u32p, a)[0] = v end
function M.wi32(a, v) ffi.cast(i32p, a)[0] = v end
function M.wf32(a, v) ffi.cast(f32p, a)[0] = v end
function M.fp(a) return ffi.cast(f32p, a) end

-- CVehicle::m_pCustomCarPlate points to a RenderWare texture named
-- with the generated plate text. Read only the fixed eight-character field.
function M.carPlate(p)
	local texture = M.u32(p + 0x588)
	if texture < 0x10000 or texture > 0xffffffe0 then return '' end
	local plate = ffi.string(ffi.cast('const char*', texture + 16), 8):match('^[^%z]*')
	return plate:match('^[%w_ %-]+$') or ''
end

-- Pools: CPool { T* objects; u8* flags; i32 size; i32 firstFree; }
M.PED_POOL, M.VEH_POOL, M.OBJ_POOL = 0xB74490, 0xB74494, 0xB7449C
M.PED_SIZE, M.VEH_SIZE, M.OBJ_SIZE = 0x7C4, 0xA18, 0x19C
M.PICKUPS, M.PICKUP_N, M.PICKUP_SIZE = 0x9788C0, 620, 0x20
M.PLAYER_PED = 0xB6F5F0

function M.pool(addr)
	local pool = M.u32(addr)
	if pool < 0x10000 then return nil end
	local objects, flags, size = M.u32(pool), M.u32(pool + 4), M.i32(pool + 8)
	if objects == 0 or flags == 0 or size < 1 or size > 200000 then return nil end
	return objects, flags, size
end

-- each calls fn(index, flag, ptr) for every used slot.
function M.each(addr, stride, fn)
	local objects, flags, size = M.pool(addr)
	if not objects then return end
	local fl = ffi.cast(u8p, flags)
	for i = 0, size - 1 do
		local f = fl[i]
		if f < 128 then fn(i, f, objects + i * stride) end
	end
end

function M.slotLive(addr, index, flag)
	local objects, flags, size = M.pool(addr)
	if not objects or index < 0 or index >= size then return false end
	return M.u8(flags + index) == flag
end

function M.playerPed() return M.u32(M.PLAYER_PED) end

function M.fromHandle(addr, stride, h)
	if type(h) ~= 'number' or h < 0 then return nil end
	local objects, flags, size = M.pool(addr)
	local i = math.floor(h / 256)
	if not objects or i >= size or M.u8(flags + i) ~= h % 256 then return nil end
	return objects + i * stride
end

-- Script handle of a pool object: index << 8 | slot flag.
function M.handleOf(addr, stride, ptr)
	local objects, flags, size = M.pool(addr)
	if not objects or ptr < objects then return nil end
	local i = (ptr - objects) / stride
	if i ~= math.floor(i) or i >= size then return nil end
	return i * 256 + M.u8(flags + i)
end

-- CEntity / CPhysical
M.E_MATRIX, M.E_CLUMP, M.E_MODEL, M.E_AREA = 0x14, 0x18, 0x22, 0x2F
M.E_FLAGS = 0x1C
M.PH_FLAGS, M.PH_MOVE, M.PH_TURN = 0x40, 0x44, 0x50
M.PH_ATTACHED = 0xFC
M.PH_LIGHT = 0x12C

function M.model(e) return M.u16(e + M.E_MODEL) end

-- 81.9e uses DFF ids 0..19999. The remaining stream entries are TXD,
-- COL, IPL etc. A gap inside a map's ped range is normal. Like 07DE in
-- RANDOM_MODEL_CAMP_RESPAWN, check the installed game before requesting it.
function M.available(id)
	if not id or id < 0 or id >= 20000 then return false end
	local ok, yes = pcall(isModelAvailable or isModelInCdimage, id)
	return ok and (yes == true or yes == 1)
end

function M.matrix(e)
	local m = M.u32(e + M.E_MATRIX)
	if m == 0 then return nil end
	return ffi.cast(f32p, m)
end

-- right = m[0..2], forward = m[4..6], up = m[8..10], pos = m[12..14]
function M.pos(e)
	local m = M.matrix(e)
	if m then return m[12], m[13], m[14] end
	local p = ffi.cast(f32p, e + 4)
	return p[0], p[1], p[2]
end

function M.heading(e)
	local m = M.matrix(e)
	if not m then return M.f32(e + 0x10) end
	return math.atan2(-m[4], m[5])
end

function M.setPos(e, x, y, z)
	local m = M.matrix(e)
	if m then
		m[12], m[13], m[14] = x, y, z
	else
		local p = ffi.cast(f32p, e + 4)
		p[0], p[1], p[2] = x, y, z
	end
end

-- Upright orientation from a heading in radians.
function M.setHeadingMatrix(e, h)
	local m = M.matrix(e)
	if not m then return end
	local s, c = math.sin(h), math.cos(h)
	m[0], m[1], m[2] = c, s, 0
	m[4], m[5], m[6] = -s, c, 0
	m[8], m[9], m[10] = 0, 0, 1
end

function M.setBasis(e, rx, ry, rz, fx, fy, fz)
	local m = M.matrix(e)
	if not m then return end
	local ux, uy, uz = ry * fz - rz * fy, rz * fx - rx * fz, rx * fy - ry * fx
	m[0], m[1], m[2] = rx, ry, rz
	m[4], m[5], m[6] = fx, fy, fz
	m[8], m[9], m[10] = ux, uy, uz
end

local function norm3(x, y, z)
	local l = math.sqrt(x * x + y * y + z * z)
	if l < 1e-6 or l ~= l then return nil end
	return x / l, y / l, z / l, l
end

-- Interpolate and orthonormalize a right/forward basis between samples a and b.
-- Falls back to b when vectors are nearly opposite (length < 0.05) so the
-- resulting rotation matrix never becomes degenerate, inverted, or NaN.
function M.setInterpBasis(e, a, b, k)
	local rx, ry, rz, rl = norm3(a.rx + (b.rx - a.rx) * k, a.ry + (b.ry - a.ry) * k, a.rz + (b.rz - a.rz) * k)
	local fx, fy, fz
	if not rx or rl < 0.05 then
		rx, ry, rz = norm3(b.rx, b.ry, b.rz)
		if not rx then rx, ry, rz = 1, 0, 0 end
		fx, fy, fz = b.fx, b.fy, b.fz
	else
		fx, fy, fz = a.fx + (b.fx - a.fx) * k, a.fy + (b.fy - a.fy) * k, a.fz + (b.fz - a.fz) * k
	end
	local d = fx * rx + fy * ry + fz * rz
	local nx, ny, nz, fl = norm3(fx - rx * d, fy - ry * d, fz - rz * d)
	if not nx or fl < 0.05 then
		rx, ry, rz = norm3(b.rx, b.ry, b.rz)
		if not rx then rx, ry, rz = 1, 0, 0 end
		local bd = b.fx * rx + b.fy * ry + b.fz * rz
		nx, ny, nz = norm3(b.fx - rx * bd, b.fy - ry * bd, b.fz - rz * bd)
		if not nx then
			if math.abs(rx) < 0.9 then
				nx, ny, nz = norm3(0, -rz, ry)
			else
				nx, ny, nz = norm3(-rz, 0, rx)
			end
			if not nx then nx, ny, nz = 0, 1, 0 end
		end
	end
	M.setBasis(e, rx, ry, rz, nx, ny, nz)
end

-- Extrapolate a vehicle's right/forward basis forward by `f` GTA frames using
-- its angular velocity (tx, ty, tz in rad/frame) and orthonormalize.
function M.setExtrapBasis(e, b, f)
	local wx, wy, wz = b.tx * f, b.ty * f, b.tz * f
	if wx * wx + wy * wy + wz * wz < 1e-8 then
		M.setInterpBasis(e, b, b, 1)
		return
	end
	if wx > 0.5 then wx = 0.5 elseif wx < -0.5 then wx = -0.5 end
	if wy > 0.5 then wy = 0.5 elseif wy < -0.5 then wy = -0.5 end
	if wz > 0.5 then wz = 0.5 elseif wz < -0.5 then wz = -0.5 end
	local rx, ry, rz = norm3(
		b.rx + wy * b.rz - wz * b.ry,
		b.ry + wz * b.rx - wx * b.rz,
		b.rz + wx * b.ry - wy * b.rx
	)
	if not rx then
		M.setInterpBasis(e, b, b, 1)
		return
	end
	local fx = b.fx + wy * b.fz - wz * b.fy
	local fy = b.fy + wz * b.fx - wx * b.fz
	local fz = b.fz + wx * b.fy - wy * b.fx
	local d = fx * rx + fy * ry + fz * rz
	local nx, ny, nz = norm3(fx - rx * d, fy - ry * d, fz - rz * d)
	if not nx then
		M.setInterpBasis(e, b, b, 1)
		return
	end
	M.setBasis(e, rx, ry, rz, nx, ny, nz)
end

M.MENU_ACTIVE = 0xBA67A4

function M.vel(e)
	local v = ffi.cast(f32p, e + M.PH_MOVE)
	return v[0], v[1], v[2]
end

function M.setVel(e, x, y, z)
	local v = ffi.cast(f32p, e + M.PH_MOVE)
	v[0], v[1], v[2] = x, y, z
end

function M.setTurn(e, x, y, z)
	local v = ffi.cast(f32p, e + M.PH_TURN)
	v[0], v[1], v[2] = x, y, z
end

-- CPhysical flag bits at +0x40
M.PF_DONT_APPLY_SPEED = 0x2000
M.PF_ATTACHED = 0x2000000
function M.physFlag(e, mask, on)
	-- int32_t: bit.* results are signed, and a negative one stored into
	-- uint32_t comes out as 0.
	local p = ffi.cast(i32p, e + M.PH_FLAGS)
	if on then p[0] = bit.bor(p[0], mask) else p[0] = bit.band(p[0], bit.bnot(mask)) end
end

-- CPed
M.P_FLAGS = 0x46C
M.P_INTEL = 0x47C
M.P_CREATED = 0x484
M.P_MOTION = 0x4D4
M.P_STATE, M.P_MOVE = 0x530, 0x534
M.P_HEALTH, M.P_MAXHP, M.P_ARMOUR = 0x540, 0x544, 0x548
M.P_ROT, M.P_AIMROT = 0x558, 0x55C
M.P_VEHICLE = 0x58C
M.P_TYPE = 0x598
M.P_WEAPONS, M.WEAPON_SIZE = 0x5A0, 0x1C
M.P_SLOT = 0x718
M.P_FIRE = 0x730
M.P_WEAPON_MODEL = 0x740
M.P_HIT_PART, M.P_HIT_WEAPON, M.P_HIT_BY = 0x75C, 0x760, 0x764

function M.pedInCar(ped)
	if bit.band(M.u32(ped + M.P_FLAGS), 0x100) == 0 then return 0 end
	return M.u32(ped + M.P_VEHICLE)
end

function M.weaponInSlot(ped, slot)
	local base = ped + M.P_WEAPONS + slot * M.WEAPON_SIZE
	return M.i32(base), M.i32(base + 0x0C), M.i32(base + 4), M.u32(base + 0x10)
end

function M.activeWeapon(ped)
	local slot = M.u8(ped + M.P_SLOT)
	if slot > 12 then return 0, 0, 0, 0 end
	local w, ammo, state, nextShot = M.weaponInSlot(ped, slot)
	if w < 0 or w > 255 then w = 0 end
	return w, ammo, state, nextShot
end

-- CVehicle
M.V_COLOR = 0x434
M.V_UPGRADES = 0x438
M.V_FLAGS = 0x428
M.V_DRIVER, M.V_PASSENGERS = 0x460, 0x464
M.V_MAX_PASSENGERS = 0x488
M.V_FIRE = 0x4F0
M.V_LOCK = 0x4F8
M.V_STEER = 0x494
M.V_GAS = 0x49C
M.V_BRAKE = 0x4A0
M.V_HEALTH = 0x4C0
M.V_TRAILER = 0x4C8
M.V_CLASS = 0x590
M.V_HORN = 0x514
M.V_WHEEL_AUTO = 0x5A5
M.V_DOORS = 0x5A9
M.V_LIGHTS = 0x5B0
M.V_PANELS = 0x5B4
M.V_WHEEL_BIKE = 0x65C
M.V_TURRET_H, M.V_TURRET_V = 0x948, 0x94C
M.V_FIRE_TIME = 0x954

function M.seatOf(car, ped)
	if M.u32(car + M.V_DRIVER) == ped then return 0 end
	for s = 0, 7 do
		if M.u32(car + M.V_PASSENGERS + s * 4) == ped then return s + 1 end
	end
	return 255
end

-- CTheScripts::ScriptSpace. The limit adjuster moves it to the heap; the
-- `mov edi, ScriptSpace` at 0x468D5D is patched to the new place. SCM
-- global operands are byte offsets into it.
function M.scmBase()
	if M.u8(0x468D5D) == 0xBF then
		local b = M.u32(0x468D5E)
		if b > 0x400000 then return b end
	end
	return 0xA49960
end

-- INF_SIDE is switched by INF_WVS before either team starts. The
-- adjacent GAMEMODE_WAR flag and empty weapon slots say nothing about it.
function M.versus(base)
	return base~=0 and M.i32(base+0xc028)==1
end

function M.infected(base)
	return M.versus(base) and M.i32(base+0xc474)==1
end

-- Natives
M.generateDamageEvent = ffi.cast('void (__cdecl*)(uintptr_t, uintptr_t, int, int, int, int)', 0x73A530)
M.blendAnimation = ffi.cast('uintptr_t (__cdecl*)(uintptr_t, int, int, float)', 0x4D4610)
M.setAnimTime = ffi.cast('void (__thiscall*)(uintptr_t, float)', 0x4CEA80)
M.addWeaponModel = ffi.cast('void (__thiscall*)(uintptr_t, int)', 0x5E5ED0)
local updateRwMatrix = ffi.cast('void (__thiscall*)(uintptr_t)', 0x446F90)
local updateRwFrame = ffi.cast('void (__thiscall*)(uintptr_t)', 0x532B00)
local updateRpHAnim = ffi.cast('void (__thiscall*)(uintptr_t)', 0x532B20)
M.getTaskJetPack = ffi.cast('uintptr_t (__thiscall*)(uintptr_t)', 0x601110)

function M.hasJetpack(ped)
	local intel = M.u32(ped + M.P_INTEL)
	return intel ~= 0 and M.getTaskJetPack(intel) ~= 0
end

function M.syncRW(e)
	local rw = M.u32(e + M.E_CLUMP)
	if rw < 0x10000 then return end
	updateRwMatrix(e)
	updateRwFrame(e)
	-- A gate or a loose object often has a single RpAtomic. Only a
	-- character clump has the skin hierarchy used for the copied pose.
	if M.u8(rw) == 2 and bit.band(M.u8(e + 0x36), 7) == 3 then
		updateRpHAnim(e)
	end
end
-- CTheScripts::StartNewScript(ip) -> CRunningScript*; locals at +0x3C,
-- name at +8, next at +0. Active list head at 0xA8B42C.
M.startScript = ffi.cast('uintptr_t (__cdecl*)(uintptr_t)', 0x464C20)
M.ACTIVE_SCRIPTS = 0xA8B42C
M.CLUMP_OFFSET = 0xB5F878
M.ANIM_GROUPS = 0xB4EA34

-- Primary tasks: CTaskManager at intelligence +4, five slots. CTask vtable
-- slot 2 GetSubTask, slot 4 GetTaskType; KILL_PED_ON_FOOT (1000) and
-- DESTROY_CAR (1003) keep their ped or car at +0x10. Returns whether any
-- primary task runs and that target.
local taskFn = ffi.typeof('uintptr_t (__thiscall*)(uintptr_t)')
local function vcall(obj, slot)
	return tonumber(ffi.cast(taskFn, ffi.cast(u32p, M.u32(obj))[slot])(obj))
end
function M.killTask(ped)
	local intel = M.u32(ped + M.P_INTEL)
	if intel == 0 then return false, 0 end
	local any = false
	for slot = 0, 4 do
		local t, depth = M.u32(intel + 4 + slot * 4), 0
		any = any or t ~= 0
		while t ~= 0 and depth < 6 do
			local tt = vcall(t, 4)
			if tt == 1000 or tt == 1003 then return true, M.u32(t + 0x10) end
			t, depth = vcall(t, 2), depth + 1
		end
	end
	return any, 0
end

-- An on-foot copy only ever has the default task (slot 4). Event responses
-- (slots 1, 2) and script tasks (slot 3) come from the game or the SCM:
-- hands up, cower, flee.
function M.foreignTask(ped)
	local intel = M.u32(ped + M.P_INTEL)
	if intel == 0 then return false end
	for slot = 1, 3 do
		if M.u32(intel + 4 + slot * 4) ~= 0 then return true end
	end
	return false
end

function M.hasAnims(e)
	local clump = M.u32(e + M.E_CLUMP)
	if clump == 0 then return true end
	local data = M.u32(clump + M.i32(M.CLUMP_OFFSET))
	return data == 0 or M.u32(data) ~= 0
end

-- Animation associations on a clump, strongest first.
-- CAnimBlendAssociation: link +4, group i16 +0x0E, blend +0x18, time +0x20,
-- speed +0x24, id i16 +0x2C, flags u16 +0x2E.
M.getAnimBlock  = ffi.cast('uintptr_t (__cdecl*)(const char*)', 0x4D3940)
M.getAnimByHash = ffi.cast('uintptr_t (__cdecl*)(uint32_t, uintptr_t)', 0x4D39F0)
M.blendHier     = ffi.cast('uintptr_t (__cdecl*)(uintptr_t, uintptr_t, int, float)', 0x4D4410)
M.keyHash       = ffi.cast('uint32_t (__cdecl*)(const char*)', 0x53CF30)

function M.anims(e, out)
	out = out or {}
	for k = #out, 1, -1 do out[k] = nil end
	local clump = M.u32(e + M.E_CLUMP)
	if clump == 0 then return out end
	local off = M.i32(M.CLUMP_OFFSET)
	local data = M.u32(clump + off)
	if data == 0 then return out end
	local link = M.u32(data)
	local guard = 0
	while link ~= 0 and guard < 32 do
		local a = link - 4
		local hier = M.u32(a + 0x14)
		out[#out + 1] = {
			ptr = a, group = M.i16(a + 0x0E), id = M.i16(a + 0x2C),
			hash = (hier >= 0x10000) and M.u32(hier) or 0,
			blend = M.f32(a + 0x18), delta = M.f32(a + 0x1C), time = M.f32(a + 0x20), speed = M.f32(a + 0x24),
			flags = M.u16(a + 0x2E),
		}
		link = M.u32(link)
		guard = guard + 1
	end
	return out
end

return M
