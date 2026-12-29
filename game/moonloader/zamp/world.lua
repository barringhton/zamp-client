-- Shared world. Every entity has one owner: the game where it really lives.
-- The owner streams its state; everyone else shows a copy that replays it
-- from a short interpolation buffer. Whatever a player does to a copy is
-- sent to the owner and happens there for real.

local ffi = require 'ffi'
local bit = require 'bit'
local P = require 'zamp.proto'
local motion = require 'zamp.motion'
local rides = require 'zamp.rides'
local effects = require 'zamp.effects'
local gates = require 'zamp.gates'
local versus = require 'zamp.versus'
local mem = require 'zamp.mem'
local weapons = require 'zamp.weapons'
local aggro = require 'zamp.aggro'
local camp = require 'zamp.camp'
local rules = require 'zamp.rules'
local seats = require 'zamp.seat'
local group = require 'zamp.group'
local log = require('zamp.ui').log

local W = {onSeat=rides.message, driverKey=rides.press, passenger=rides.passenger}

local KIND = 16777216
local BASE_HP = 10000      -- copies stay at this health; drops are hits
local TWO_PI = math.pi * 2
-- Zombie Andreas keeps per-car flags in this byte (0A8C/0A8D at car+16;
-- bit 1: trunk searched). The car has a matrix, so the engine leaves it alone.
local ZA_CAR_FLAGS = 0x10

local net, clock
local myId = 0
local offset = 0           -- server clock minus local clock, ms
local pingMs = 0
local ents = {}            -- netId -> rec
local mine = {}            -- local key -> rec, entities this game owns
local byPtr = {}           -- entity pointer -> rec
local copyPtr = {}         -- pointers of copies, never scanned as ours
local players = {}         -- player id -> {nick, color}
local stats = {sent = 0, recv = 0, copies = 0, mine = 0}
local zh = {CURR_AREA=0xB72914, gates={0xC2B8,0xD718}, wave={0xC9FC,0xCA0C}, stop=0,
	special={0xc27c,0xc274,0xc280,0xc278}} -- Tank, Hunter, Charger, Witch
local pvp = {hostile = {}, taskAt = {}, dmg = {}, MS = 60000, HOLD = 50872, CRAZY = 50876}
local proj = {
	state = require 'zamp.state',
	INFO = 0xC891A8, OBJ = 0xC89110, N = 32, SIZE = 0x24,
	add = ffi.cast('bool (__cdecl*)(uintptr_t, int, float, float, float, float, float*, uintptr_t)', 0x737C80),
	sound = ffi.cast('void (__thiscall*)(uintptr_t, int, int, uintptr_t)', 0x506F40),
	bone = ffi.cast('void (__thiscall*)(uintptr_t, float*, int, bool)', 0x5E4280),
	addImpact = ffi.cast('void (__thiscall*)(uintptr_t, float*, float*, int, int, float)', 0x49F3D0),
	-- The automobile method updates the model's actual hinge and frame.
	-- Network corrections are silent. Native tasks supply the sound.
	setDoorAngle = ffi.cast('void (__thiscall*)(uintptr_t, uintptr_t, int, int, float, bool)', 0x6A6AE0),
	doorNodes = {[0]=16,17,10,8,11,9},
	extFire = ffi.cast('void (__thiscall*)(uintptr_t)', 0x5393F0),
	bonePos = ffi.new('float[3]'),
	THROWN = {
		[16] = 342, [17] = 343, [18] = 344, [19] = 345, [20] = 345,
		[35] = 345, [36] = 345, [39] = 363,
		[132] = 342, [133] = 343, [134] = 344, [148] = 345, [149] = 345,
	},
	EXPLOSION = 51, seen = {}, satchels = {}, dir = ffi.new('float[3]'),
	a3d = nil, a3dSent = {}, carBlips = {}, pedBlips = {}, blipAt = 0,
	NAMED = {
		{'PED', 'HUNTER_attack'}, {'PED', 'HUNTER_run'}, {'PED', 'HUNTER_walk'},
		{'PED', 'FALL_skyDive'}, {'PED', 'FLOOR_hit'}, {'PED', 'getup'},
		{'FIGHT_C', 'FightC_M'}, {'FIGHT_C', 'FightC_1'}, {'FIGHT_C', 'FightC_2'},
		{'FIGHT_C', 'FightC_3'}, {'FIGHT_C', 'FightC_G'},
		{'PED', 'FIGHT22'}, {'PED', 'FightA_1'}, {'PED', 'FightA_2'},
		{'PED', 'FightA_3'}, {'PED', 'FightA_M'}, {'PED', 'FightA_G'},
		{'PED', 'charger_run'}, {'PED', 'tank_run'},
		{'PED', 'tank_throw'}, {'PED', 'WITCH_run'}, {'PED', 'witch_crying'},
		{'PED', 'zombie_run1'}, {'PED', 'zombie_run2'}, {'PED', 'zombie_run3'},
		{'PED', 'zombie_walk1'}, {'PED', 'zombie_walk2'}, {'PED', 'zombie_walk3'},
		{'PED', 'zombie_slow1'}, {'PED', 'zombie_slow2'}, {'PED', 'zombie_slow3'},
		{'FIGHT_B', 'FightB_1'}, {'FIGHT_B', 'FightB_2'}, {'FIGHT_B', 'FightB_3'},
		{'FIGHT_B', 'FightB_M'}, {'FIGHT_B', 'FightB_G'}, {'BOMBER', 'BOM_PLANT'},
		{'FOOD', 'EAT_Burger'}, {'VENDING', 'VEND_Drink2_P'}, {'MEDIC', 'CPR'},
		{'PED', 'DRIVE_BOAT'},
	},
	namedByHash = nil, namedHashes = nil, carActAt = 0,
	mode = 'survival', localBlipAt = 0,
}
local pendingDel = {}
local deadAt, livedAt

local function isCoopWaveMode()
	local base = mem.scmBase()
	if base == 0 then return false end
	return mem.i32(base + pvp.HOLD) == 1 or mem.i32(base + pvp.CRAZY) == 1
end

local function isHostilePlayer(id, now)
	if not id or id <= 0 or id >= P.FIRST_WORLD_ID or id == myId then return false end
	if group.members[id] or isCoopWaveMode() then return false end
	local exp = pvp.hostile[id]
	return exp ~= nil and exp > (now or clock())
end

local function markHostile(id, now, damage)
	if not id or id <= 0 or id >= P.FIRST_WORLD_ID or id == myId then return end
	if group.members[id] or isCoopWaveMode() then return end
	now = now or clock()
	local d = pvp.dmg[id]
	if not d or now - d[2] > 5000 then d = {0, now} end
	d[1] = d[1] + (damage or 0)
	d[2] = now
	pvp.dmg[id] = d
	if d[1] >= 45 or isHostilePlayer(id, now) then
		pvp.hostile[id] = now + pvp.MS
	end
end

W.restoredCars={}
W.ents, W.mine, W.byPtr, W.players, W.stats = ents, mine, byPtr, players, stats
W.stream = 250

local function call(name, ...)
	local fn = _G[name]
	if type(fn) ~= 'function' then return nil end
	local ok, a, b, c, d = pcall(fn, ...)
	if ok then return a, b, c, d end
end

local function truthy(v) return v == true or v == 1 end

function W.init(n, c)
	net, clock = n, c
	net.readyHit=function(body)
		if #body~=15 or not W.live or deadAt or body:byte(13)~=0 then return false end
		local rd=P.reader(body)
		local id,by,gun=rd:u32(),rd:u32(),rd:u8()
		if by==0 or by>=P.FIRST_WORLD_ID or gun<22 or gun>229 or gun==92 or gun==107 or gun==109 then return false end
		local r=ents[id]
		return r and r.mine and r.ptr and r.key~=0 and r.kind==P.PED and r.spawn
			and r.spawn:byte(1)==23 and r.spawn:byte(5)==0 and not r.pending and weapons.bullets(gun)
	end
	rides.init(W,n,c)
	effects.init(W,n,c,proj)
	gates.init(W,n,c)
	camp.init(n)
	local ok, a3d = pcall(require, 'zamp.audio3d')
	if ok and type(a3d) == 'table' then
		proj.a3d = a3d
		pcall(a3d.init, getGameDirectory())
	end
end

-- ZOMBSYS and the four special threads test their own 'not spawn'
-- globals for zero. Native scripts write only 0 or 1. Reserve 2 while
-- suspended so we never undo a native 1 (wave break, mission or cutscene).
function zh.apply()
	local base=mem.scmBase()
	if base==0 then return end
	for i,off in ipairs(zh.gates) do
		local addr=base+off
		local v=mem.i32(addr)
		local stop=(zh.quiet or bit.band(zh.stop,i)~=0) and mem.u8(zh.CURR_AREA)==0
		-- CAMP and Hold can reopen the switch inside the same script
		-- tick as ZOMBSYS. Their native calls read these reserved rows.
		local nextGate=stop and 2 or 0
		if mem.i32(base+zh.wave[i])~=nextGate then mem.wi32(base+zh.wave[i],nextGate) end
		if stop then
			if v==0 then mem.wi32(addr,2) end
		elseif v==2 then mem.wi32(addr,0) end
	end
	if proj.mode=='crazy' or proj.versus then
		-- Let each native special pool refill once its last actor from
		-- the former host is gone. Keep script-owned switches intact.
		for i,off in ipairs(zh.special) do
			local held=bit.band(zh.stop,bit.lshift(8,i))~=0
			local v=mem.i32(base+off)
			if held and v==0 then mem.wi32(base+off,2)
			elseif not held and v==2 then mem.wi32(base+off,0) end
		end
		local stop=zh.quiet or bit.band(zh.stop,4)~=0
		local block=(zh.quiet or bit.band(zh.stop,8)~=0 or mem.f32(base+0xc508)==0) and 2 or 0
		if mem.i32(base+0xca10)~=block then mem.wi32(base+0xca10,block) end
		if proj.versus then return end
		-- A_HUNT checks NOTSPAWN_ETC before advancing its timer. Its own
		-- value 1 belongs to the mission and must outlive a role change.
		local v=mem.i32(base+0xd2a4)
		if stop and v==0 then mem.wi32(base+0xd2a4,2)
		elseif not stop and v==2 then mem.wi32(base+0xd2a4,0) end
	end
end

function W.population(flags)
	zh.managed=flags~=nil
	zh.stop=bit.band(flags or 0,255)
	if not zh.managed then zh.quiet,zh.resumeAt,zh.paused=nil,nil,nil end
	stats.zoneHost=zh.stop==0
	zh.apply()
end

function W.spawnGate(now)
	if not W.live then gates.tick(now,pingMs,true) end
	if not zh.managed then return end
	-- A peer may already be simulating the old crowd. Let authority and
	-- population messages arrive before waking up another set of slots.
	if zh.paused or net.heardAt and now-net.heardAt>1800 then zh.resumeAt=now+450 end
	zh.quiet=zh.resumeAt and now<zh.resumeAt
	zh.apply()
end

function W.setId(id)
	myId = id
	W.arriving=id~=0
	if id==0 then W.population(nil) end
end
function W.myId() return myId end

-- Special infected handle arrays in main.scm (20 slots each):
-- 1 Tank (0x4198), 2 Hunter (0x4588), 3 Charger (0x45DC), 4 Witch (0x4828).
local spec = {ARRAYS = {0x4198, 0x4588, 0x45DC, 0x4828}, COLS = {0xFF4500FF, 0xFF00CCFF, 0xFF8800FF, 0xCC44FFFF}, map = {}, at = 0}

function W.setOffset(off) offset = off end
function W.setPing(ms) pingMs = ms or 0 end
function W.serverNow() return clock() + offset end
function W.setMode(m)
	proj.mode = type(m) == 'string' and m:lower() or 'survival'
	proj.versus = proj.mode:match('^versus')~=nil
end

-- In survival* and escape*, show ALL NPCs on the minimap (zombies, special infected,
-- hostile humans, squadmates — both local and remote). In wave/battle modes (crazy,
-- hold, versus, mutation, war), show ONLY special infected (+ friendly squadmates and
-- entities whose native ZA script placed an explicit radar blip).
function proj.allNpcRadar()
	local m = proj.mode or 'survival'
	return m:find('^survival') ~= nil or m:find('^escape') ~= nil
end

function proj.independent(r)
	return r and r.kind==P.PED and r.spawn and r.spawn:byte(1)==26 and r.spawn:byte(6)==2
end

function proj.npcRadarStyle(pt, sp, r)
	if sp and sp > 0 and spec.COLS[sp] then
		return spec.COLS[sp], 2
	end
	if pt == 26 and not proj.independent(r) then
		return 0x2288FFFF, 1
	end
	if proj.allNpcRadar() then
		if pt == 23 then return 0xCC2222FF, 1 end
		if (pt >= 7 and pt <= 21) or (pt >= 27 and pt <= 31) then return 0xEE6622FF, 1 end
		if pt >= 4 then return 0xD8C060FF, 1 end
	end
	return nil, nil
end

function proj.clearLocalBlip(r)
	if r and r.localBlip then
		group.clearBlip(r.localBlip)
		r.localBlip = nil
	end
end

function proj.tickLocalBlips(now)
	if now - proj.localBlipAt < 250 then return end
	proj.localBlipAt = now
	local myArea = mem.u8(zh.CURR_AREA)
	for _, r in pairs(mine) do
		if r.kind == P.PED and r.key ~= 0 and r.ptr and r.ptr ~= 0 and r.handle then
			local alivePed = mem.f32(r.ptr + mem.P_HEALTH) > 0 and mem.u8(r.ptr + mem.E_AREA) == myArea
			local nativeHasRadar = proj.pedBlips[r.handle] and (bit.band(proj.pedBlips[r.handle], 128) ~= 0 or proj.pedBlips[r.handle] < 64)
			if not alivePed or nativeHasRadar then
				proj.clearLocalBlip(r)
			else
				local pt = mem.u32(r.ptr + mem.P_TYPE)
				local sp = spec.map[r.handle] or 0
				local col, sz = proj.npcRadarStyle(pt, sp, r)
				if col then
					local x, y, z = mem.pos(r.ptr)
					if x and x == x then
						r.localBlip = group.moveBlip(r.localBlip, x, y, z, col, sz)
					end
				else
					proj.clearLocalBlip(r)
				end
			end
		end
	end
end

-- encoding ------------------------------------------------------------------

local bw = P.writer(256)
local anims = {}
local gearBuf = {}

local function q16(v)
	local n = math.floor(v * 32767 + 0.5)
	if n > 32767 then n = 32767 elseif n < -32767 then n = -32767 end
	return n
end

local function vel16(v)
	if math.abs(v) < 0.0015 then return 0 end
	local n = math.floor(v * 10000 + 0.5)
	if n > 32767 then n = 32767 elseif n < -32767 then n = -32767 end
	return n
end

local function headingU16(h)
	h = h % TWO_PI
	return math.floor(h / TWO_PI * 65536) % 65536
end

function proj.initNamedAnims()
	if proj.namedByHash then return end
	proj.namedByHash, proj.namedHashes = {}, {}
	for i, entry in ipairs(proj.NAMED) do
		local h = tonumber(mem.keyHash(entry[2]))
		proj.namedHashes[i] = h
		proj.namedByHash[h] = i
	end
end

-- Generic group-0 locomotion anim IDs (idle, walk, run, sprint); combat/attack
-- and custom/named ZA animations (e.g. HUNTER_attack, FLOOR_hit, tank_throw,
-- charger_run, WITCH_run, zombie_run1..3) must always take priority over locomotion.
-- Names are stable across ZA models, while GTA's numeric animation
-- groups can differ between clients. Use the same multipliers as ZOMBSYS.
function proj.paceFor(id)
	if id>=23 and id<=25 then return 0xBCAC end
	if id>=26 and id<=31 then return 0xBCB0 end
	if id>=32 and id<=34 or id==17 then return 0xBCB4 end
end

function proj.zombieCombat(r,last)
	-- A generic createChar uses standard punches. 81.9e uses the three
	-- FightB swings, style 5, six moves. Apply this before the first task.
	local h=r.handle
	call('giveMeleeAttackToChar',h,5,6)
	call('setCharAllowedToDuck',h,false)
	local b=mem.scmBase()
	if b==0 then return end
	local rate=mem.i32(b+0xBD5C)
	if rate>0 and rate<=999 then call('setCharShootRate',h,rate) end
	local a=last and last.a
	local off=a and a.group==-2 and proj.paceFor(a.id)
	local speed=off and mem.f32(b+off)
	r.pace=(speed and speed>0 and a.speed and a.speed>0) and math.min(1.4,math.max(0.8,a.speed/speed)) or 1
end

local function pickAnims(ptr)
	proj.initNamedAnims()
	mem.anims(ptr, anims)
	local a, b, ap, bp
	local r=byPtr[ptr]
	local pace=r and r.inherited and r.pace
	local base=pace and mem.scmBase()
	for _, x in ipairs(anims) do
		if x.blend > 0.05 then
			local nid = x.hash and x.hash ~= 0 and proj.namedByHash[x.hash]
			if nid then
				x.group, x.id = -2, nid
				local off=pace and proj.paceFor(nid)
				if off and base~=0 then
					local speed=mem.f32(base+off)*pace
					if speed>0.1 and speed<=4 and math.abs(x.speed-speed)>0.01 then
						x.speed=speed
						mem.wf32(x.ptr+0x24,speed)
					end
				end
			end
			if x.id >= 0 and (x.group >= 0 or x.group == -2) then
				local pr = x.blend
				if x.delta < 0 then pr = pr - 100 end
				if nid and (nid==1 or nid==5 or nid==6 or nid==41) then pr=pr+125
				elseif nid and (nid>=32 and nid<=34 or nid==12) then pr=pr+115
				elseif x.group == -2 then pr = pr + 90
				elseif x.group > 0 or x.id < 118 or x.id > 126 then pr = pr + 50 end
				if x.delta > 0 then pr = pr + 10 end
				if bit.band(x.flags, 0x10) == 0 then
					if not a or pr > ap then a, ap = x, pr end
				elseif not b or pr > bp then
					b, bp = x, pr
				end
			end
		end
	end
	return a, b
end

local function writeAnim(w, a)
	if not a then
		w:i16(-1):i16(-1):u16(0):u8(0):u8(64)
		return
	end
	local t = math.floor(a.time * 1000)
	if t < 0 then t = 0 elseif t > 32767 then t = 32767 end
	if bit.band(a.flags, 1) == 0 then t = t + 32768 end
	local blend = math.floor(math.min(1, a.blend) * 255)
	local spd = math.floor(math.max(0, math.min(3.98, a.speed or 1.0)) * 64 + 0.5)
	w:i16(a.group):i16(a.id):u16(t):u8(blend):u8(spd)
end

-- Leaning out of a car (seat.lua): where the gun points. The player aims
-- with the camera; a ped at its target or the task's point.
local DRIVEBY_FLAG = 32
local DRIVEBY_REACH = 30

local function driveByAim(ptr, isPlayer, t)
	if isPlayer then
		local x, y, z = mem.pos(ptr)
		return seats.aimPoint(x, y, z + 0.6, DRIVEBY_REACH)
	end
	local target = mem.u32(t + 0x34)
	if target ~= 0 then return mem.pos(target) end
	return mem.f32(t + 0x38), mem.f32(t + 0x3C), mem.f32(t + 0x40)
end

local function pedBlob(ptr, isPlayer)
	local w = bw:reset()
	local x, y, z = mem.pos(ptr)
	w:f32(x):f32(y):f32(z)
	local car, seat, carId = mem.pedInCar(ptr), 255, 0
	if car ~= 0 then
		local cr = byPtr[car]
		if cr and cr.id then carId = cr.id end
		seat = mem.seatOf(car, ptr)
	end
	local hp = mem.f32(ptr + mem.P_HEALTH)
	local ar = mem.f32(ptr + mem.P_ARMOUR)
	local state = mem.i32(ptr + mem.P_STATE)
	local pf = mem.u32(ptr + mem.P_FLAGS)
	local flags = 0
	if hp <= 0 or state == 54 or state == 55 then flags = flags + 1 end
	if car == 0 and mem.hasJetpack(ptr) then flags = flags + 2 end
	if bit.band(pf, 0x10) ~= 0 then flags = flags + 4 end
	if mem.u32(ptr + mem.P_FIRE) ~= 0 then flags = flags + 8 end
	if isPlayer then flags = flags + 16 end
	local dby = car ~= 0 and seats.driveByTask(ptr)
	if dby then flags = flags + DRIVEBY_FLAG end
	if bit.band(pf, 0x04000000) ~= 0 then flags = flags + 64 end
	-- Players use bit 7 for Versus. For NPCs it records when the mission
	-- hides a stand-in, e.g. the rescue pilot while SALVAT swaps drivers.
	if isPlayer and mem.infected(mem.scmBase()) or not isPlayer and bit.band(mem.u8(ptr+mem.E_FLAGS),0x80)==0 then
		flags=flags+128
	end
	hp = math.max(0, math.min(65535, math.floor(hp + 0.5)))
	ar = math.max(0, math.min(255, math.floor(ar + 0.5)))
	w:u32(carId):u8(seat):u16(hp):u8(ar):u8(flags)
	local weapon, ammo, wstate = mem.activeWeapon(ptr)
	if ammo < 0 then ammo = 0 elseif ammo > 65535 then ammo = 65535 end
	local a, b = pickAnims(ptr)
	-- GTA keeps the selected weapon in the inventory when a swimmer
	-- stows it. Show empty hands without touching the actual loadout.
	if isPlayer and car==0 and weapon>0 and truthy(call('isCharSwimming',PLAYER_PED)) then
		weapon,ammo,wstate=0,0,0
	end
	local rot = ((b or wstate == 1) and weapon > 0) and mem.f32(ptr + mem.P_AIMROT) or mem.f32(ptr + mem.P_ROT)
	w:u16(headingU16(rot))
	local vx, vy, vz = mem.vel(ptr)
	w:i16(vel16(vx)):i16(vel16(vy)):i16(vel16(vz))
	w:u8(weapon):u16(ammo)
	w:u8(state % 256):u8(mem.i32(ptr + mem.P_MOVE) % 256)
	w:u16(mem.i32(ptr + mem.P_MOTION) % 65536)
	writeAnim(w, a)
	writeAnim(w, b)
	local gear = weapons.gear(ptr, weapon, gearBuf)
	w:u8(#gear)
	for i = 1, #gear do w:u8(gear[i]) end
	if dby then
		local ax, ay, az = driveByAim(ptr, isPlayer, dby)
		w:f32(ax):f32(ay):f32(az)
	end
	local lt = mem.f32(ptr + mem.PH_LIGHT)
	if lt ~= lt or lt < 0 then lt = 0 elseif lt > 1 then lt = 1 end
	w:u8(math.floor(lt * 255 + 0.5))
	local hBlip = 0
	if not isPlayer then
		local h = mem.handleOf(mem.PED_POOL, mem.PED_SIZE, ptr)
		if h then hBlip = proj.pedBlips[h] or 0 end
	end
	w:u8(hBlip)
	local pitchU8 = 128
	local camMode = isPlayer and mem.u16(0xB6F028 + 0x174 + mem.u8(0xB6F028 + 0x59) * 0x238 + 0x0C) or 0
	local isAimCam = camMode == 7 or camMode == 8 or camMode == 34 or camMode == 39 or camMode == 40
		or camMode == 41 or camMode == 42 or camMode == 45 or camMode == 46 or camMode == 51
		or camMode == 52 or camMode == 53 or camMode == 55 or camMode == 65
	if isPlayer and car == 0 and weapon > 0 and (isAimCam or wstate == 1) then
		local cx, cy, cz = call('getActiveCameraCoordinates')
		local tx, ty, tz = call('getActiveCameraPointAt')
		if cx and tx then
			local ddx, ddy, ddz = tx - cx, ty - cy, tz - cz
			local dl = math.sqrt(ddx * ddx + ddy * ddy + ddz * ddz)
			if dl > 0.001 then
				local dz = ddz / dl
				if dz < -0.99 then dz = -0.99 elseif dz > 0.99 then dz = 0.99 end
				pitchU8 = math.max(3, math.min(253, math.floor(math.asin(dz) * 80 + 128.5)))
			end
		end
	end
	w:u8(pitchU8)
	-- Optional suffix for Hunter/victim only. Area must remain the last byte.
	local owner = byPtr[ptr]
	if isPlayer and proj.escaped then
		w:u32(proj.escaped)
	elseif owner and owner.pin then
		w:u32(owner.pin.id)
	end
	w:u8(mem.u8(ptr + mem.E_AREA)) -- ALWAYS last byte (server reads p.Area = state[len-1])
	return w:string()
end

local TURRET_MODELS = {[432] = true, [407] = true, [601] = true}

local function readWheels(ptr)
	local vclass = mem.u32(ptr + mem.V_CLASS)
	local wheels = 0
	if vclass == 0 or vclass == 1 or vclass == 2 then
		for i = 0, 3 do
			if mem.u8(ptr + mem.V_WHEEL_AUTO + i) ~= 0 then wheels = wheels + bit.lshift(1, i) end
		end
	elseif vclass == 9 or vclass == 10 then
		for i = 0, 1 do
			if mem.u8(ptr + mem.V_WHEEL_BIKE + i) ~= 0 then wheels = wheels + bit.lshift(1, i) end
		end
	end
	return wheels
end

local function applyWheels(ptr, h, old, want)
	local vclass = mem.u32(ptr + mem.V_CLASS)
	local nw = (vclass == 9 or vclass == 10) and 2 or ((vclass == 0 or vclass == 1 or vclass == 2) and 4 or 0)
	for i = 0, nw - 1 do
		local mask = bit.lshift(1, i)
		local w = bit.band(want, mask) ~= 0
		if w ~= (bit.band(old, mask) ~= 0) then
			if w then call('burstCarTire', h, i) else call('fixCarTire', h, i) end
		end
	end
end

local function vehBlob(ptr)
	local w = bw:reset()
	local m = mem.matrix(ptr)
	if not m then return nil end
	w:f32(m[12]):f32(m[13]):f32(m[14])
	w:i16(q16(m[0])):i16(q16(m[1])):i16(q16(m[2]))
	w:i16(q16(m[4])):i16(q16(m[5])):i16(q16(m[6]))
	local vx, vy, vz = mem.vel(ptr)
	w:i16(vel16(vx)):i16(vel16(vy)):i16(vel16(vz))
	local t = mem.fp(ptr + mem.PH_TURN)
	w:i16(vel16(t[0])):i16(vel16(t[1])):i16(vel16(t[2]))
	local hp = mem.f32(ptr + mem.V_HEALTH)
	w:f32(hp==hp and math.max(0,math.min(100000,hp)) or 0)
	w:u8(mem.u8(ptr + mem.V_COLOR)):u8(mem.u8(ptr + mem.V_COLOR + 1))
	local f0 = mem.u8(ptr + mem.V_FLAGS)
	local flags = 0
	-- A seated driver can have a stalled engine or an empty tank.
	if bit.band(f0, 0x10) ~= 0 then
		flags = flags + 1
	end
	if bit.band(f0, 0x40) ~= 0 then flags = flags + 2 end
	if bit.band(mem.u8(ptr + mem.V_FLAGS + 5), 0x80) ~= 0 then flags = flags + 4 end
	if mem.u32(ptr + mem.V_FIRE) ~= 0 then flags = flags + 8 end
	if mem.u8(ptr + mem.V_HORN) ~= 0 then flags = flags + 16 end
	local vclass = mem.u32(ptr + mem.V_CLASS)
	local isAuto = (vclass == 0 or vclass == 1 or vclass == 2)
	local d0, d1, d2, d3, d4, d5, lights, panels = 0, 0, 0, 0, 0, 0, 0, 0
	local hasDmg = false
	if isAuto then
		d0 = mem.u8(ptr + mem.V_DOORS)
		d1 = mem.u8(ptr + mem.V_DOORS + 1)
		d2 = mem.u8(ptr + mem.V_DOORS + 2)
		d3 = mem.u8(ptr + mem.V_DOORS + 3)
		d4 = mem.u8(ptr + mem.V_DOORS + 4)
		d5 = mem.u8(ptr + mem.V_DOORS + 5)
		lights = mem.u32(ptr + mem.V_LIGHTS)
		panels = mem.u32(ptr + mem.V_PANELS)
		hasDmg = (d0 + d1 + d2 + d3 + d4 + d5 ~= 0) or lights ~= 0 or panels ~= 0
		if hasDmg then flags = flags + 32 end
	end
	local hasTurret = TURRET_MODELS[mem.model(ptr)] == true
	if hasTurret then flags = flags + 64 end
	local trPtr = mem.u32(ptr + mem.V_TRAILER)
	local trRec = trPtr ~= 0 and byPtr[trPtr]
	local trailerId = (trRec and trRec.id) or 0
	if trailerId ~= 0 then flags = flags + 128 end
	w:u8(flags)
	local steer = math.floor(mem.f32(ptr + mem.V_STEER) * 100)
	if steer > 127 then steer = 127 elseif steer < -127 then steer = -127 end
	w:u8(steer % 256)
	w:u8(mem.u8(ptr + ZA_CAR_FLAGS))
	w:u8(mem.u32(ptr + mem.V_LOCK) % 256)
	w:u8(readWheels(ptr))
	w:u8(mem.u8(ptr + mem.E_AREA))
	if hasDmg then
		w:u8(d0):u8(d1):u8(d2):u8(d3):u8(d4):u8(d5):u32(lights):u32(panels)
	end
	if hasTurret then
		local th = math.floor(math.max(-3.14, math.min(3.14, mem.f32(ptr + mem.V_TURRET_H))) * 10000 + 0.5)
		local tv = math.floor(math.max(-3.14, math.min(3.14, mem.f32(ptr + mem.V_TURRET_V))) * 10000 + 0.5)
		w:i16(th):i16(tv)
	end
	if trailerId ~= 0 then w:u32(trailerId) end
	local gas = mem.f32(ptr + mem.V_GAS)
	if gas ~= gas then gas = 0 end
	gas = math.floor(math.max(-1, math.min(1, gas)) * 100)
	local brake = mem.f32(ptr + mem.V_BRAKE)
	if brake ~= brake then brake = 0 end
	brake = math.floor(math.max(0, math.min(1, brake)) * 100)
	w:u8(gas % 256):u8(brake)
	-- Zombie Andreas GAS_CAR stores fuel-init bit at car+4 and fuel float at car+5.
	local fuel = mem.f32(ptr + 5)
	if fuel ~= fuel or fuel < 0 then fuel = 0 elseif fuel > 10000 then fuel = 10000 end
	w:u8(mem.u8(ptr + 4)):f32(fuel)
	local lt = mem.f32(ptr + mem.PH_LIGHT)
	if lt ~= lt or lt < 0 then lt = 0 elseif lt > 1 then lt = 1 end
	w:u8(math.floor(lt * 255 + 0.5))
	local vh = mem.handleOf(mem.VEH_POOL, mem.VEH_SIZE, ptr)
	w:u8((vh and proj.carBlips[vh]) or 0)
	-- Live swing angles of CAutomobile::m_doors[0..5] (ptr + 0x5B8, 0x18 bytes each):
	-- hood, trunk, FL driver, FR passenger, RL, RR. 1 byte mask + 1 byte per open door.
	if isAuto then
		local dmask = 0
		local vals = {}
		for i = 0, 5 do
			local ratio=rides.ratio(ptr,i)
			if ratio>0.004 and mem.u8(ptr+mem.V_DOORS+i)~=4 then
				dmask = dmask + bit.lshift(1, i)
				vals[#vals + 1] = math.floor(ratio * 255 + 0.5)
			end
		end
		w:u8(dmask)
		for i = 1, #vals do w:u8(vals[i]) end
		w:u8(rides.checks(ptr))
	end
	return w:string()
end

local function objBlob(ptr)
	local w = bw:reset()
	local m = mem.matrix(ptr)
	if not m then return nil end
	w:f32(m[12]):f32(m[13]):f32(m[14])
	w:i16(q16(m[0])):i16(q16(m[1])):i16(q16(m[2]))
	w:i16(q16(m[4])):i16(q16(m[5])):i16(q16(m[6]))
	local to = mem.u32(ptr + mem.PH_ATTACHED)
	-- A C_SAVE attachment may be empty for a frame when the same
	-- motorcycle switches local handles. Keep the rider's last binding.
	if to==0 and byPtr[ptr] and byPtr[ptr].bike then return nil end
	local tr = to ~= 0 and byPtr[to]
	if tr and not tr.id then return nil end -- wait for the parent binding
	if tr and tr.id and (tr.kind==P.VEH or tr.kind==P.PED) then
		local o = mem.fp(ptr + 0x100)
		local r = mem.fp(ptr + 0x10C)
		w:u32(tr.id):f32(o[0]):f32(o[1]):f32(o[2]):f32(r[0]):f32(r[1]):f32(r[2])
	else
		w:u32(0)
	end
	w:u8(mem.u8(ptr + mem.E_AREA))
	if to==0 then
		local x,y,z = mem.vel(ptr)
		if x*x+y*y+z*z > 0.00001 then w:i16(vel16(x)):i16(vel16(y)):i16(vel16(z)) end
	end
	if rides.enabled then
		local scale=mem.f32(ptr+0x15c)
		if not (scale>0 and scale<=32) then scale=1 end
		w:u8(bit.band(mem.u8(ptr+mem.E_FLAGS),0x81)):u16(math.max(1,math.floor(scale*1000+0.5)))
	end
	return w:string()
end

local function posBlob(x, y, z)
	return bw:reset():f32(x):f32(y):f32(z):string()
end

-- decoding ------------------------------------------------------------------

local function readAnim(r)
	local g, id, t, b, spd = r:i16(), r:i16(), r:u16(), r:u8(), r:u8()
	if (g < 0 and g ~= -2) or id < 0 then return nil end
	return {group = g, id = id, time = t % 32768 / 1000, held = t >= 32768, blend = b / 255, speed = spd / 64}
end

local function decodePed(s)
	local r = P.reader(s)
	local d = {x = r:f32(), y = r:f32(), z = r:f32()}
	d.car, d.seat, d.hp, d.ar, d.flags = r:u32(), r:u8(), r:u16(), r:u8(), r:u8()
	d.h = r:u16() / 65536 * TWO_PI
	d.vx, d.vy, d.vz = r:i16() / 10000, r:i16() / 10000, r:i16() / 10000
	d.w, d.ammo = r:u8(), r:u16()
	d.pstate, d.move, d.motion = r:u8(), r:u8(), r:u16()
	d.a = readAnim(r)
	d.b = readAnim(r)
	local n = r:u8()
	d.gear = {}
	for i = 1, math.min(n, 8) do d.gear[i] = r:u8() end
	if bit.band(d.flags, DRIVEBY_FLAG) ~= 0 and r:left() >= 12 then
		d.dby = {r:f32(), r:f32(), r:f32()}
	end
	if r:left() >= 4 then
		d.light = r:u8() / 255
		d.blip = r:u8()
		d.pitch = (r:u8() - 128) / 80
		if r:left() == 5 then d.pin = r:u32() end
		d.area = r:u8()
	elseif r:left() >= 3 then
		d.light = r:u8() / 255
		d.blip = r:u8()
		d.pitch = 0
		d.area = r:u8()
	elseif r:left() >= 2 then
		d.light = r:u8() / 255
		d.pitch = 0
		d.area = r:u8()
	else
		d.pitch = 0
		d.area = r:left() > 0 and r:u8() or 0
	end
	if r.bad then return nil end
	d.dead = bit.band(d.flags, 1) ~= 0
	d.jetpack = bit.band(d.flags, 2) ~= 0
	d.onFire = bit.band(d.flags, 8) ~= 0
	d.duck = bit.band(d.flags, 64) ~= 0
	d.infected = bit.band(d.flags, 144) == 144
	d.hidden = bit.band(d.flags, 144) == 128
	return d
end

local function decodeVeh(s)
	local r = P.reader(s)
	local d = {x = r:f32(), y = r:f32(), z = r:f32()}
	d.rx, d.ry, d.rz = r:i16() / 32767, r:i16() / 32767, r:i16() / 32767
	d.fx, d.fy, d.fz = r:i16() / 32767, r:i16() / 32767, r:i16() / 32767
	d.vx, d.vy, d.vz = r:i16() / 10000, r:i16() / 10000, r:i16() / 10000
	d.tx, d.ty, d.tz = r:i16() / 10000, r:i16() / 10000, r:i16() / 10000
	d.hp = r:f32()
	if not (d.hp>=0 and d.hp<=100000) then return nil end
	d.c1, d.c2 = r:u8(), r:u8()
	d.flags = r:u8()
	local st = r:u8()
	if st > 127 then st = st - 256 end
	d.steer = st / 100
	if r:left() > 0 then d.za = r:u8() end
	if r:left() > 0 then d.lock = r:u8() end
	if r:left() > 0 then d.wheels = r:u8() end
	d.area = r:left() > 0 and r:u8() or 0
	if bit.band(d.flags, 32) ~= 0 and r:left() >= 14 then
		d.doors = {r:u8(), r:u8(), r:u8(), r:u8(), r:u8(), r:u8()}
		d.lights = r:u32()
		d.panels = r:u32()
	end
	if bit.band(d.flags, 64) ~= 0 and r:left() >= 4 then
		d.th = r:i16() / 10000
		d.tv = r:i16() / 10000
	end
	if bit.band(d.flags, 128) ~= 0 and r:left() >= 4 then
		d.trailer = r:u32()
	end
	if r:left() >= 2 then
		local g = r:u8()
		if g > 127 then g = g - 256 end
		d.gas = g / 100
		d.brake = r:u8() / 100
	end
	if r:left() >= 5 then
		d.fuelFlag = r:u8()
		d.fuel = r:f32()
		if not (d.fuel>=0 and d.fuel<=10000) then return nil end
	end
	if r:left() >= 1 then d.light = r:u8() / 255 end
	if r:left() >= 1 then d.blip = r:u8() end
	if r:left() >= 1 then
		local dmask = r:u8()
		local da = {0, 0, 0, 0, 0, 0}
		for i = 0, 5 do
			if bit.band(dmask, bit.lshift(1, i)) ~= 0 and r:left() >= 1 then
				da[i + 1] = r:u8() / 255
			end
		end
		d.doorAng = da
		if r:left()>=1 then d.checks=r:u8() end
	end
	if r.bad then return nil end
	return d
end

local function decodeObj(s)
	local r = P.reader(s)
	local d = {x = r:f32(), y = r:f32(), z = r:f32()}
	d.rx, d.ry, d.rz = r:i16() / 32767, r:i16() / 32767, r:i16() / 32767
	d.fx, d.fy, d.fz = r:i16() / 32767, r:i16() / 32767, r:i16() / 32767
	d.to = r:u32()
	if d.to ~= 0 then
		d.ox, d.oy, d.oz = r:f32(), r:f32(), r:f32()
		d.ax, d.ay, d.az = r:f32(), r:f32(), r:f32()
	end
	d.area = r:left() > 0 and r:u8() or 0
	if d.to==0 and r:left()>=6 then
		d.vx,d.vy,d.vz=r:i16()/10000,r:i16()/10000,r:i16()/10000
	end
	if r:left()==3 then
		d.flags,d.scale=r:u8(),r:u16()/1000
		if d.scale<=0 or d.scale>32 or bit.band(d.flags,0x7e)~=0 then return nil end
	elseif r:left()~=0 then return nil end
	if d.to~=0 and not (math.abs(d.ox)<1000 and math.abs(d.oy)<1000 and math.abs(d.oz)<1000
		and math.abs(d.ax)<1000 and math.abs(d.ay)<1000 and math.abs(d.az)<1000) then return nil end
	if r.bad then return nil end
	return d
end

local function decodePos(s)
	local r = P.reader(s)
	local d = {x = r:f32(), y = r:f32(), z = r:f32()}
	if r.bad then return nil end
	return d
end

local decoders = {[P.PED] = decodePed, [P.VEH] = decodeVeh, [P.PICKUP] = decodePos, [P.OBJECT] = decodeObj}

-- remote players ----------------------------------------------------------

function W.join(id, nick, color)
	players[id] = players[id] or {}
	players[id].nick, players[id].color = nick, color
end

function W.leave(id)
	players[id] = nil
	motion.forget(id)
	effects.forget(id)
	pvp.hostile[id],pvp.dmg[id]=nil,nil
	for _,r in pairs(mine) do
		if r.threat==id then r.threatUntil=0 end
	end
end

function W.setAfk(id, afk, since, stopped)
	if id==myId then zh.paused=stopped end
	local p = players[id]
	if p then
		p.afk,p.paused = afk,stopped
		p.afkSince = afk and since or nil
	end
end

-- Positions of the other players, from their copies.
local function remotePositions(out)
	for k = #out, 1, -1 do out[k] = nil end
	for id in pairs(players) do
		local r = ents[id]
		if r and r.lx then out[#out + 1] = r end
	end
	return out
end

local remotes = {}

local function nearRemote(x, y, range)
	local r2 = range * range
	for i = 1, #remotes do
		local r = remotes[i]
		local dx, dy = r.lx - x, r.ly - y
		if dx * dx + dy * dy <= r2 then return true end
	end
	return false
end

-- our own entities ----------------------------------------------------------

local function isMission(obj)
	-- m_nObjectType precedes m_nObjectFlags by four bytes. Model 321
	-- is the invisible, constantly repositioned spawn/ground probe in ZA.
	if proj.jetObjects and proj.jetObjects[obj] or gates.native(obj) then return false end
	local kind=mem.u8(obj+0x13C)
	return (kind==2 or kind==6) and mem.model(obj)~=321
end

-- CPickup: pos i16x3 /8 at +0x10, model +0x18, ref +0x1A, type +0x1C,
-- flags +0x1D (1 = disabled until it regenerates).
local function pickupLive(base)
	return mem.u8(base + 0x1C) ~= 0 and mem.i16(base + 0x18) > 0 and mem.u8(base + 0x1D) % 2 == 0
end

local function pickupPos(base)
	return mem.i16(base + 0x10) / 8, mem.i16(base + 0x12) / 8, mem.i16(base + 0x14) / 8
end

-- Zombie Andreas places the same loot in every game, so most remote pickups
-- already exist here. Use that one instead of a second pickup on top.
function proj.samePickup(x,y,z,px,py,pz)
	return math.abs(px-x)<0.0625 and math.abs(py-y)<0.0625 and math.abs(pz-z)<0.0625
end

local function findTwin(x, y, z, model, includeCopies)
	for i = 0, mem.PICKUP_N - 1 do
		local base = mem.PICKUPS + i * mem.PICKUP_SIZE
		if mem.i16(base + 0x18) == model and pickupLive(base) and (includeCopies or not copyPtr[base]) then
			if proj.samePickup(x,y,z,pickupPos(base)) then return base, i end
		end
	end
end

-- Our player took loot: the same loot goes away in every game around.
function W.pickedUp(x, y, z, model)
	local w = P.writer(32):u8(P.EV_PICKUP):f32(x):f32(y):f32(z):u16(model % 65536)
	net:sendReliable(P.EVENT, w:string())
end

local function removeLocalPickup(base, i)
	local h=mem.u16(base + 0x1A) * 65536 + i
	local rec=byPtr[base]
	if rec and rec.kind==P.PICKUP and rec.handle==h then
		-- A remote collection must not look like a local one at scan time.
		rec.removed=true
	end
	call('removePickup', h)
end

-- Shots. A copy only replays the shooter's animations and never fires, so
-- the owner reports each burst of a bullet gun (the active weapon's ammo
-- going down) with where it went: along the camera for the player, at the
-- kill target or along the aim heading for a ped. The copy then shows what
-- CWeapon::Fire shows: the gun sound, muzzle smoke, the flash (only guns
-- whose model has one), a trace, blood on a ped it hit and a zero-damage
-- bullet for the impact on anything else. Damage, and with it the victim's
-- flinch, still comes as HIT.
local addAudioEvent = ffi.cast('void (__thiscall*)(uintptr_t, int)', 0x4E69F0)
local triggerGunshot = ffi.cast('void (__thiscall*)(uintptr_t, uintptr_t, float*, float*, bool)', 0x4A0DE0)
local setGunFlashAlpha = ffi.cast('bool (__thiscall*)(uintptr_t, int, bool)', 0x5DF340)
local addTrace = ffi.cast('void (__cdecl*)(float*, float*, int, uintptr_t)', 0x726AF0)
local addBlood = ffi.cast('void (__thiscall*)(uintptr_t, float*, float*, int, float)', 0x49EB00)
local G_FX = 0xA9AE00
local P_WEAPON_AUDIO = 0x394
local AE_WEAPON_FIRE = 0x91
local ET_PED = 3
local shotA, shotB, shotDir = ffi.new('float[3]'), ffi.new('float[3]'), ffi.new('float[3]')
local shotBack = ffi.new('float[3]')

-- TheCamera: active cam index +0x59, cams +0x174 (0x238 each), mode u16 +0x0C.
-- In these modes the player's bullets follow the camera; otherwise the aim
-- heading (hip fire, lock-on, a script's shoot task).
local CAMERA = 0xB6F028
local AIM_MODES = {[7] = true, [8] = true, [34] = true, [39] = true, [40] = true, [41] = true, [42] = true,
	[45] = true, [46] = true, [51] = true, [52] = true, [53] = true, [55] = true, [65] = true}

local function cameraAims()
	return AIM_MODES[mem.u16(CAMERA + 0x174 + mem.u8(CAMERA + 0x59) * 0x238 + 0x0C)] or false
end

local function unit(x, y, z)
	local n = math.sqrt(x * x + y * y + z * z)
	if n < 1e-4 then return 0, 1, 0 end
	return x / n, y / n, z / n
end

-- CWorld::pIgnoreEntity: lines of sight pass through it, as the engine's
-- own shots from a car pass through that car.
local IGNORE_ENTITY = 0xB7CD68

local function sight(sx, sy, sz, ex, ey, ez, ignore)
	if ignore then mem.w32(IGNORE_ENTITY, ignore) end
	local ok, hit, cp = pcall(processLineOfSight, sx, sy, sz, ex, ey, ez, true, true, true, true, false, false, false, true)
	if ignore then mem.w32(IGNORE_ENTITY, 0) end
	if ok and hit and type(cp) == 'table' and cp.pos then
		return cp.pos[1], cp.pos[2], cp.pos[3], cp.entityType == ET_PED and cp.entity or 0
	end
	return ex, ey, ez, 0
end

function proj.muzzleOrigin(ptr, car, isDuck, w, dx, dy, dz)
	local x, y, z = mem.pos(ptr)
	local blen, bzOff = weapons.barrelLen(w)
	-- Try the live right-hand bone (bone 25) with updateSkinBones=true so standing,
	-- crouching, aiming, and leaning out of a car window all match the actual gun.
	local okB = pcall(proj.bone, ptr, proj.bonePos, 25, true)
	if okB and proj.bonePos[0] == proj.bonePos[0] then
		local bx, by, bz = proj.bonePos[0], proj.bonePos[1], proj.bonePos[2]
		if (bx - x)^2 + (by - y)^2 + (bz - z)^2 < 4.5 then
			if car == 0 and isDuck and bz > z + 0.30 then bz = z + 0.08 end
			-- In a moving car, if the bone is still tucked inside the cabin center,
			-- push it out to the car's window edge using the vehicle's live matrix.
			if car ~= 0 then
				local m = mem.matrix(car)
				if m and (bx - m[12])^2 + (by - m[13])^2 < 0.36 then
					local right = (mem.seatOf(car, ptr) % 2 == 1) and 1.0 or -1.0
					bx, by, bz = m[12] + m[0] * 0.95 * right, m[13] + m[1] * 0.95 * right, m[14] + 0.55
				end
			end
			return bx + dx * blen, by + dy * blen, bz + dz * blen + bzOff
		end
	end
	if car ~= 0 then
		local m = mem.matrix(car)
		if m then
			local right = (mem.seatOf(car, ptr) % 2 == 1) and 1.0 or -1.0
			local wx, wy, wz = m[12] + m[0] * 0.95 * right, m[13] + m[1] * 0.95 * right, m[14] + 0.55
			return wx + dx * blen, wy + dy * blen, wz + dz * blen + bzOff
		end
	end
	local zOff = isDuck and 0.08 or 0.50
	return x + dx * (0.25 + blen), y + dy * (0.25 + blen), z + zOff + dz * blen + bzOff
end

local function sendShot(r, w, count)
	local ptr = r.ptr
	local x, y, z = mem.pos(ptr)
	local range = weapons.range(w)
	local sx, sy, sz, dx, dy, dz
	local car = mem.pedInCar(ptr)
	local isDuck = bit.band(mem.u32(ptr + mem.P_FLAGS), 0x04000000) ~= 0
	if r.key == 0 and car ~= 0 then
		-- Passenger drive-by (camMode 55) uses 3rd-person aimPoint; driver drive-by
		-- (Q/E + Fire) aims straight along the active camera vector out the side window.
		if seats.camMode() == seats.CAM_AIM_FROM_CAR then
			sx, sy, sz = x, y, z + 0.6
			local tx, ty, tz = seats.aimPoint(sx, sy, sz, range)
			dx, dy, dz = unit(tx - sx, ty - sy, tz - sz)
		else
			local cx, cy, cz = call('getActiveCameraCoordinates')
			local tx, ty, tz = call('getActiveCameraPointAt')
			if cx and tx then
				dx, dy, dz = unit(tx - cx, ty - cy, tz - cz)
			else
				local m = mem.matrix(car)
				if m then dx, dy, dz = unit(m[4], m[5], m[6]) else dx, dy, dz = 0, 1, 0 end
			end
		end
		sx, sy, sz = proj.muzzleOrigin(ptr, car, false, w, dx, dy, dz)
	elseif r.key == 0 and cameraAims() then
		local cx, cy, cz = call('getActiveCameraCoordinates')
		if not cx then return end
		-- Aim through GTA SA's actual 3rd-person crosshair (0xB6EC14/0xB6EC10) instead
		-- of screen center so remote tracers match where bullets truly land.
		local sw, sh = call('getScreenResolution')
		local tx, ty, tz
		if sw and sh and sw > 0 and sh > 0 then
			local chx = mem.f32(0xB6EC14)
			local chy = mem.f32(0xB6EC10)
			if chx <= 0.1 or chx >= 0.9 then chx = 0.53 end
			if chy <= 0.1 or chy >= 0.9 then chy = 0.40 end
			tx, ty, tz = call('convertScreenCoordsToWorld3D', sw * chx, sh * chy, range)
		end
		if not tx then tx, ty, tz = call('getActiveCameraPointAt') end
		if not tx then return end
		dx, dy, dz = unit(tx - cx, ty - cy, tz - cz)
		local along = (x - cx) * dx + (y - cy) * dy + (z - cz) * dz + 0.6
		sx, sy, sz = cx + dx * along, cy + dy * along, cz + dz * along
	else
		local dby = car ~= 0 and seats.driveByTask(ptr) or nil
		local _, target = mem.killTask(ptr)
		sx, sy, sz = x, y, z + (isDuck and 0.08 or 0.50)
		if dby then
			local tx, ty, tz = driveByAim(ptr, false, dby)
			if tx and tx == tx and (tx ~= 0 or ty ~= 0) then
				dx, dy, dz = unit(tx - x, ty - y, tz - sz)
			else
				local h = mem.f32(ptr + mem.P_AIMROT)
				dx, dy, dz = -math.sin(h), math.cos(h), 0
			end
		elseif target ~= 0 then
			local tx, ty, tz = mem.pos(target)
			dx, dy, dz = unit(tx - x, ty - y, tz + 0.3 - sz)
		else
			local h = mem.f32(ptr + mem.P_AIMROT)
			dx, dy, dz = -math.sin(h), math.cos(h), 0
			-- If a shooting NPC has no primary killTask (e.g. secondary UseGun), align pitch
			-- toward the nearest enemy ped within a tight cone in front of its aim heading.
			if r.key ~= 0 then
				local bestD2, btx, bty, btz = 45 * 45, nil, nil, nil
				local myType = mem.u32(ptr + mem.P_TYPE)
				for _, cr in pairs(ents) do
					if cr.kind == P.PED and cr.ptr and cr.ptr ~= 0 and cr.ptr ~= ptr
						and mem.f32(cr.ptr + mem.P_HEALTH) > 0 then
						local ct = mem.u32(cr.ptr + mem.P_TYPE)
						local enemy = (myType == 26 and ct == 23) or (myType == 23 and ct ~= 23) or (myType ~= 23 and myType ~= 26 and ct ~= myType)
						if enemy then
							local cx2, cy2, cz2 = mem.pos(cr.ptr)
							if cx2 then
								local vx, vy, vz = cx2 - x, cy2 - y, cz2 + 0.2 - sz
								local d2 = vx * vx + vy * vy
								if d2 > 1 and d2 < bestD2 then
									local inv = 1 / math.sqrt(d2)
									if vx * inv * dx + vy * inv * dy > 0.88 then
										bestD2, btx, bty, btz = d2, cx2, cy2, cz2 + 0.2
									end
								end
							end
						end
					end
				end
				if btx then dx, dy, dz = unit(btx - x, bty - y, btz - sz) end
			end
		end
		sx, sy, sz = proj.muzzleOrigin(ptr, car, isDuck, w, dx, dy, dz)
	end
	local ex, ey, ez, hitPed = sight(sx, sy, sz, sx + dx * range, sy + dy * range, sz + dz * range, car ~= 0 and car or ptr)
	local victim = 0
	if hitPed ~= 0 and hitPed ~= ptr then
		local vr = byPtr[hitPed]
		if hitPed == mem.playerPed() then victim = myId
		elseif vr and vr.id then victim = vr.id end
	end
	local wr = P.writer(44):u8(P.EV_SHOT):f32(x):f32(y):f32(z):u32(r.id)
	wr:u8(math.min(count, 255)):f32(ex):f32(ey):f32(ez):u32(victim):u8(w % 256)
	net:send(P.EVENT, wr:string())
end

local gun = {
	SPRAY = {[37] = 'flamethrower', [41] = 'spraycan', [42] = 'extinguisher'},
	VEH = {[425] = true, [447] = true, [476] = true, [430] = true, [520] = true},
	at = 0,
	localFireAt = 0,
}

local function watchShots()
	local now = clock()
	local pp = mem.playerPed()
	local playerLive = pp ~= 0 and not deadAt and mem.f32(pp + mem.P_HEALTH) > 0 and mem.u8(mem.MENU_ACTIVE) == 0
	if playerLive and (truthy(call('isButtonPressed', 0, 17)) or truthy(call('isButtonPressed', 0, 4))) then
		gun.localFireAt = now
	end
	if playerLive and now - gun.at >= 120 then
		local car = mem.pedInCar(pp)
		if car ~= 0 and mem.u32(car + mem.V_DRIVER) == pp and gun.VEH[mem.model(car)] then
			if truthy(call('isButtonPressed', 0, 17)) or truthy(call('isButtonPressed', 0, 4)) then
				local m = mem.matrix(car)
				if m then
					gun.at = now
					local x, y, z = m[12], m[13], m[14]
					local dx, dy, dz = unit(m[4], m[5], m[6])
					local sx, sy, sz = x + dx * 4.5, y + dy * 4.5, z + dz * 4.5
					local ex, ey, ez, hitPed = sight(sx, sy, sz, sx + dx * 120, sy + dy * 120, sz + dz * 120, car)
					local victim = 0
					if hitPed ~= 0 then
						local vr = byPtr[hitPed]
						if vr and vr.id then victim = vr.id end
					end
					local wr = P.writer(40):u8(P.EV_SHOT):f32(x):f32(y):f32(z):u32(myId)
					wr:u8(1):f32(ex):f32(ey):f32(ez):u32(victim)
					net:send(P.EVENT, wr:string())
				end
			end
		end
	end
	for _, r in pairs(mine) do
		local ptr = r.ptr
		if r.kind == P.PED and r.id and ptr and ptr ~= 0 then
			local w, ammo, wstate, nextShot = mem.activeWeapon(ptr)
			if (r.key ~= 0 or playerLive) and w == r.shotW and wstate ~= 2 and wstate ~= 3 and (weapons.bullets(w) or gun.SPRAY[w]) then
				local fired = 0
				if ammo < (r.shotAmmo or 0) and (r.shotAmmo - ammo) <= 30 then
					fired = r.shotAmmo - ammo
				elseif wstate == 1 and ((r.shotNext and nextShot > r.shotNext)
					or (r.key == 0 and w == 38 and (not r.shotAt or now - r.shotAt >= 85))) then
					fired = 1
				end
				if fired > 0 then
					r.shotAt = now
					if r.key==0 then aggro.shot(r,w,fired,now) end
					sendShot(r, w, fired)
				end
			end
			r.shotW, r.shotAmmo, r.shotNext = w, ammo, nextShot
		elseif r.kind == P.VEH and r.id and ptr and ptr ~= 0 and r.model == 432 then
			-- Rhino tank cannon: m_nLastTimeFired (+0x954) jumps on each shot.
			local ft = mem.u32(ptr + mem.V_FIRE_TIME)
			if r.tankFire and ft ~= r.tankFire and ft ~= 0 then
				local m = mem.matrix(ptr)
				if m then
					local x, y, z = m[12], m[13], m[14] + 2.2
					local carH = math.atan2(-m[4], m[5])
					local yaw = carH + mem.f32(ptr + mem.V_TURRET_H)
					local pitch = mem.f32(ptr + mem.V_TURRET_V)
					local cp = math.cos(pitch)
					local dx, dy, dz = -math.sin(yaw) * cp, math.cos(yaw) * cp, math.sin(pitch)
					local sx, sy, sz = x + dx * 4.5, y + dy * 4.5, z + dz * 4.5
					local ex, ey, ez = sight(sx, sy, sz, sx + dx * 120, sy + dy * 120, sz + dz * 120, ptr)
					effects.publish(ex,ey,ez,10)
				end
			end
			r.tankFire = ft
		end
	end
end

local function playShot(r, count, ex, ey, ez, victim, shotW)
	if players[r.owner] and players[r.owner].paused then return end
	local ptr = r.ptr
	if mem.u8(ptr + mem.E_AREA) ~= mem.u8(zh.CURR_AREA) then return end
	local x, y, z = mem.pos(ptr)
	local vr = victim ~= 0 and ents[victim]
	local onPed = vr and vr.ptr and vr.ptr ~= 0 and vr.kind == P.PED
	if onPed then
		ex, ey, ez = mem.pos(vr.ptr)
		ez = ez + 0.2
	end
	local car = mem.pedInCar(ptr)
	local slot = mem.u8(ptr + mem.P_SLOT)
	local w = slot <= 12 and mem.i32(ptr + mem.P_WEAPONS + slot * mem.WEAPON_SIZE) or 0
	if w <= 0 and shotW and shotW > 0 then w = shotW end
	local inGunVeh = car ~= 0 and gun.VEH[mem.model(car)]
	if w <= 0 then
		if inGunVeh then w = 31 else return end
	end
	local isDuck = r.duck or (bit.band(mem.u32(ptr + mem.P_FLAGS), 0x04000000) ~= 0)
	local dx, dy, dz
	if inGunVeh then
		local m = mem.matrix(car)
		local ox, oy, oz = m and m[12] or x, m and m[13] or y, (m and m[14] or z) + 0.3
		dx, dy, dz = unit(ex - ox, ey - oy, ez - oz)
		shotA[0], shotA[1], shotA[2] = ox + dx * 3.5, oy + dy * 3.5, oz + dz * 3.5
	else
		local aimZ = z + (isDuck and 0.12 or 0.50)
		dx, dy, dz = unit(ex - x, ey - y, ez - aimZ)
		local mx, my, mz = proj.muzzleOrigin(ptr, car, isDuck, w, dx, dy, dz)
		dx, dy, dz = unit(ex - mx, ey - my, ez - mz)
		shotA[0], shotA[1], shotA[2] = mx, my, mz
		if car == 0 then
			local aimH = math.atan2(-(ex - x), ey - y)
			mem.wf32(ptr + mem.P_AIMROT, aimH)
		end
	end
	shotB[0], shotB[1], shotB[2] = ex, ey, ez
	shotDir[0], shotDir[1], shotDir[2] = dx, dy, dz
	if car ~= 0 then
		local dt = seats.driveByTask(ptr)
		if dt then seats.aimDriveBy(dt, ex, ey, ez) end
	end
	-- Ensure the active weapon slot holds `w` so CAEPedWeaponAudioEntity plays
	-- the right gunshot sound even while a custom weapon model is still streaming.
	local origSlot, wSlot, origW = slot, weapons.slot(w), nil
	if wSlot >= 0 and wSlot <= 12 and (origSlot ~= wSlot or mem.i32(ptr + mem.P_WEAPONS + wSlot * mem.WEAPON_SIZE) ~= w) then
		origW = mem.i32(ptr + mem.P_WEAPONS + wSlot * mem.WEAPON_SIZE)
		mem.wi32(ptr + mem.P_WEAPONS + wSlot * mem.WEAPON_SIZE, w)
		mem.w8(ptr + mem.P_SLOT, wSlot)
	end
	if gun.SPRAY[w] then
		local fx = call('createFxSystem', gun.SPRAY[w], shotA[0], shotA[1], shotA[2], true)
			if type(fx)=='number' and fx>=0 then call('playAndKillFxSystem', fx) end
		addAudioEvent(ptr + P_WEAPON_AUDIO, AE_WEAPON_FIRE)
		if origW ~= nil then
			mem.wi32(ptr + mem.P_WEAPONS + wSlot * mem.WEAPON_SIZE, origW)
			mem.w8(ptr + mem.P_SLOT, origSlot)
		end
		return
	end
	-- Play 1 gunshot sound per burst (with 90 ms throttle for remote NPCs and 95 m
	-- distance cap so distant fights don't starve GTA SA's 47 hardware audio channels).
	local nowSnd = clock()
	local isRemoteNpc = r.id and r.id >= P.FIRST_WORLD_ID
	local cx, cy, cz = call('getActiveCameraCoordinates')
	local dist2Cam = cx and ((x - cx)^2 + (y - cy)^2 + (z - cz)^2) or 0
	local inRange = (not cx) or (dist2Cam <= 95 * 95)
	if inRange and (not isRemoteNpc or not r.sndAt or nowSnd - r.sndAt >= 90) then
		r.sndAt = nowSnd
		local bassWep = proj.a3d and (
			(w == 38 and 'AUDIO\\sounds\\weapons\\minigun.wav')
			or ((w == 35 or w == 36) and 'AUDIO\\sounds\\weapons\\rocket1.wav')
			or (w == 34 and 'AUDIO\\sounds\\weapons\\sniper.wav')
			or (w == 24 and 'AUDIO\\sounds\\weapons\\magnum.wav')
		) or nil
		if inGunVeh then
			pcall(proj.sound, 0xB6BC90, AE_WEAPON_FIRE, w, car)
		elseif bassWep then
			-- Play heavy/high-priority remote weapons through bass.dll so GTA SA's 47 channels never drop them!
			local sfxScale = mem.u8(0xBA6798) / 64.0
			if sfxScale > 0.01 then
				local d = math.sqrt(dist2Cam)
				local att = d <= 10.0 and 1.0 or math.pow(math.max(0.0, 1.0 - (d - 10.0) / 85.0), 1.35)
				local fv = sfxScale * att * 0.85
				if fv > 0.02 then
					pcall(proj.a3d.play, bassWep, x, y, z, fv)
				end
			end
		elseif w >= 22 and w <= 37 then
			pcall(proj.sound, 0xB6BC90, AE_WEAPON_FIRE, w, ptr)
		else
			addAudioEvent(ptr + P_WEAPON_AUDIO, AE_WEAPON_FIRE)
		end
	end
	if origW ~= nil then
		mem.wi32(ptr + mem.P_WEAPONS + wSlot * mem.WEAPON_SIZE, origW)
		mem.w8(ptr + mem.P_SLOT, origSlot)
	end
	-- Given the ped, the smoke hangs on its frame and outlives a copy deleted
	-- right after (death drops all copies): D3D then draws from freed memory.
	triggerGunshot(G_FX, 0, shotA, shotDir, true)
	setGunFlashAlpha(ptr, 250, false)
	addTrace(shotA, shotB, w, ptr)
	if onPed then
		shotBack[0], shotBack[1], shotBack[2] = -dx, -dy, -dz
		addBlood(G_FX, shotB, shotBack, 8, 1.0)
	else
		-- Spawn real GTA SA bullet impact sparks, wall chips, dust & smoke at (ex, ey, ez).
		local surf = 0
		shotBack[0], shotBack[1], shotBack[2] = -dx, -dy, -dz
		local okC, hitC, cp = pcall(processLineOfSight,
			ex - dx * 0.6, ey - dy * 0.6, ez - dz * 0.6,
			ex + dx * 0.6, ey + dy * 0.6, ez + dz * 0.6,
			true, true, false, true, false, false, false, true)
		if okC and hitC and type(cp) == 'table' then
			if cp.normal then
				shotBack[0], shotBack[1], shotBack[2] = cp.normal[1], cp.normal[2], cp.normal[3]
			end
			if type(cp.surfaceTypeB) == 'number' and cp.surfaceTypeB >= 0 and cp.surfaceTypeB < 180 then
				surf = cp.surfaceTypeB
			end
		end
		pcall(proj.addImpact, G_FX, shotB, shotBack, surf, 10, 1.0)
	end
	mem.w32(IGNORE_ENTITY, car ~= 0 and car or ptr)
	call('fireSingleBullet', shotA[0] + dx * 0.5, shotA[1] + dy * 0.5, shotA[2] + dz * 0.5,
		ex + dx * 0.3, ey + dy * 0.3, ez + dz * 0.3, 0)
	mem.w32(IGNORE_ENTITY, 0)
end

-- Thrown and fired projectiles. The owner reports each new one its player,
-- peds or cars made, with where it is and how fast it goes; every other game
-- launches the same one from the thrower's copy. The explosion then happens
-- in every game and hurts that game's own things there, so explosion damage
-- on a copy is not sent as a HIT.
-- CProjectileInfo (0x24): +0 weapon, +4 creator, +0x10 in use, +0x14 last
-- position. CProjectileInfo::AddProjectile(creator, weapon, CVector pos,
-- force, CVector* dir, victim). (proj table declared above playShot.)

local function projectile(i)
	local info = proj.INFO + i * proj.SIZE
	if mem.u8(info + 0x10) == 0 then return nil end
	local obj = mem.u32(proj.OBJ + i * 4)
	if obj == 0 then return nil end
	return info, obj
end

local function watchThrows()
	local pp, now = mem.playerPed(), clock()
	for i = 0, proj.N - 1 do
		local info, obj = projectile(i)
		if obj and proj.seen[i] ~= obj then
			proj.seen[i] = obj
			proj.satchels[i] = nil
			local weapon, creator = mem.i32(info), mem.u32(info + 4)
			local cr = byPtr[creator]
			local id = (creator == pp and pp ~= 0) and myId or (cr and cr.mine and cr.id)
			if id and proj.THROWN[weapon] then
				local x, y, z = mem.pos(obj)
				if weapon == 39 then proj.satchels[i] = {obj = obj, x = x, y = y, z = z} end
				effects.launch(i,id,weapon,info,obj)
			end
		elseif obj and proj.satchels[i] and proj.satchels[i].obj == obj then
			local x, y, z = mem.pos(obj)
			if x and x == x then proj.satchels[i].x, proj.satchels[i].y, proj.satchels[i].z = x, y, z end
		elseif not obj then
			local st = proj.satchels[i]
			if st then
				proj.satchels[i] = nil
				effects.publish(st.x,st.y,st.z,0)
			end
			proj.seen[i] = nil
		end
		effects.move(i,info,obj,now)
	end
end

local function playThrow(r, weapon, x, y, z, vx, vy, vz)
	if not r.ptr or mem.u8(r.ptr + mem.E_AREA) ~= mem.u8(zh.CURR_AREA) then return end
	local model = proj.THROWN[weapon]
	if not model then return end
	if not truthy(call('hasModelLoaded', model)) then
		call('requestModel', model)
		call('loadAllModelsNow')
		if not truthy(call('hasModelLoaded', model)) then return end
	end
	local was = {}
	for i = 0, proj.N - 1 do
		local _, obj = projectile(i)
		was[i] = obj
	end
	-- Map custom VC/III thrown weapon IDs to stock GTA SA projectile weapon types
	local projW = (weapon == 132 and 16) or (weapon == 133 and 17) or (weapon == 134 and 18)
		or ((weapon == 148 or weapon == 149) and 19) or weapon
	proj.dir[0], proj.dir[1], proj.dir[2] = unit(vx, vy, vz)
	if not proj.add(r.ptr, projW, x, y, z, 1.0, proj.dir, 0) then return end
	local sndW = (projW == 19 and 35) or (projW == 20 and 36) or projW
	pcall(proj.sound, 0xB6BC90, AE_WEAPON_FIRE, sndW, r.ptr)
	for i = 0, proj.N - 1 do
		local info, obj = projectile(i)
		if obj and obj ~= was[i] and mem.u32(info + 4) == r.ptr then
			proj.seen[i] = obj
			mem.setPos(obj, x, y, z)
			mem.setVel(obj, vx, vy, vz)
			local last = mem.fp(info + 0x14)
			last[0], last[1], last[2] = x, y, z
			return i,info,obj
		end
	end
end

-- MTA:SA-style native car enter/exit task sync for BOTH players and owned NPCs:
-- detects CTaskComplexEnterCarAsDriver (0x86EAAC), EnterCarAsPassenger (0x86EADC),
-- and LeaveCar (0x86E828) and runs the real GTA SA enter/exit task on remote clients.
function proj.watchCarActions()
	local now = clock()
	if now - proj.carActAt < 80 then return end
	proj.carActAt = now
	for _, r in pairs(mine) do
		if r.kind == P.PED and r.id and r.ptr and r.ptr ~= 0 then
			local act, carPtr = rides.carTask(r.ptr)
			local car=mem.pedInCar(r.ptr)
			if car~=0 and byPtr[car] then
				local n=mem.seatOf(car,r.ptr)
				if n<9 then r.lastSeat=n end
			end
			local key = act * 4294967296 + carPtr
			if act > 0 and carPtr ~= 0 and r.lastCarAct ~= key then
				local cr = byPtr[carPtr]
				if cr and cr.id then
					r.lastCarAct = key
					local seat=act==1 and 0 or act==3 and (r.lastSeat or 0) or (r.key==0 and rides.seat(cr) or 1)
					if r.key==0 then
						rides.start(cr,act,seat)
					else
						local x,y,z=mem.pos(r.ptr)
						if x then net:sendReliable(P.EVENT,P.writer(32):u8(P.EV_CARACT):f32(x):f32(y):f32(z)
							:u32(r.id):u32(cr.id):u8(act):u8(seat):string()) end
					end
				end
			elseif act == 0 then
				r.lastCarAct = nil
			end
		end
	end
end

function proj.playCarAction(pedId, carId, act, seat)
	local r = ents[pedId]
	local cr = ents[carId]
	if not r or not r.copy or not r.made or r.kind ~= P.PED or not r.handle or not r.ptr
		or mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, r.handle) ~= r.ptr then return end
	if not cr or not cr.handle or not cr.ptr or cr.kind ~= P.VEH
		or mem.fromHandle(mem.VEH_POOL, mem.VEH_SIZE, cr.handle) ~= cr.ptr then return end
	if mem.u8(r.ptr + mem.E_AREA) ~= mem.u8(zh.CURR_AREA) then return end
	if r.carAct==act and r.carActCar==carId and clock()<(r.carActUntil or 0) then return end
	if act == 1 or act == 2 then
		if mem.pedInCar(r.ptr) == cr.ptr or r.unseat==carId then return end
		r.seatWait=nil
		-- A remote task may never seize a local player's controls.
		local index = act==1 and 0 or math.max(1,seat)
		if index>8 or mem.u32(cr.ptr+mem.V_DRIVER+index*4)~=0 then return end
		r.carAct, r.carActCar, r.carActUntil = act, carId, clock() + 5200
		rides.task(cr,r,seat)
		mem.physFlag(r.ptr, mem.PF_DONT_APPLY_SPEED, false)
		call('clearCharTasks', r.handle)
		if act == 1 then
			call('taskEnterCarAsDriver', r.handle, cr.handle, 4000)
		else
			call('taskEnterCarAsPassenger', r.handle, cr.handle, 4000, seat>=1 and seat-1 or -1)
		end
	elseif act == 3 then
		if mem.pedInCar(r.ptr) ~= cr.ptr or r.exitTryAt then return end
		if rides.shownDoor(cr,mem.seatOf(cr.ptr,r.ptr)) then return end
		r.seatWait=nil
		r.carAct, r.carActCar, r.carActUntil = 3, carId, clock() + 2200
		rides.task(cr,r,seat)
		pcall(seats.endDriveBy, r.ptr)
		mem.physFlag(r.ptr, mem.PF_DONT_APPLY_SPEED, false)
		call('taskLeaveCar', r.handle, cr.handle)
	end
end

local esc = {
 CAR=0xd7c4, ACTIVE=0xd7e0, FAILED=0xd7f0, METHOD=0xd7ac, VERSUS=49192, HOLD=50872, EVAC_TIMER=55248,
 STARTED=0xe71c, RADIO=0xe3d8, ZAMP_ON=59200, ZAMP_MS=55044,
 GET_IN=0xc48c, ENDED=0xd184, COMING=0xd7d4,
 markers={0xd458,0xd46c,0xd468,0xd45c,0xd470,0xd460,0xd474,0xd454,0xd464,0xd478},
 x=0,y=0,z=0,etaAt=0,untilAt=0
}

-- Once a Survival spawn is complete the native mission reuses the
-- arena coordinates exclusively for its rescue HUD and passenger cut.
function esc.fade(out)
	local base=mem.scmBase()
	if base~=0 then mem.wi32(base+0xf2ec,out and -3 or -4) end
end

local function clearEvacBlip()
	esc.retryFx=nil
	if esc.cueUntil and not esc.rescued then esc.fade(false) end
	esc.cueUntil,esc.cueSeen,esc.pilotReported=nil,nil,nil
	if esc.blip then
		group.clearBlip(esc.blip)
		esc.blip = nil
	end
	if esc.fx then
		call('killFxSystemNow', esc.fx)
		esc.fx = nil
	end
	local base = mem.scmBase()
	if base ~= 0 then mem.wi32(base + esc.ZAMP_ON, 0) end
	if base~=0 and esc.owner==myId and esc.site then mem.wi32(base+0xf2e8,0) end
	esc.etaAt, esc.untilAt, esc.site, esc.owner = 0, 0, nil, nil
	esc.fresh,esc.call,esc.pickup=nil,nil,nil
	esc.shared,esc.joined,esc.use,esc.flare=nil,nil,nil,nil
	esc.waiting,esc.transport,esc.vehicleModel=nil,nil,nil
	esc.pilotWaiting,esc.awaiting=nil,nil
	esc.gear,esc.pilotReported,esc.attached,esc.inside=nil,nil,nil,nil
	esc.boarding,esc.reported,esc.retry=false,false,nil
end

function esc.marker()
 if not esc.site or esc.blip then return end
 local dest=esc.pickup
 if dest then
  esc.blip=group.setBlip(dest[1],dest[2],dest[3],0xFFD000FF,3,2)
 else
  esc.blip=group.setBlip(esc.x,esc.y,esc.z,0xFFD000FF,3,2)
 end
end

function esc.join(use)
	local now=clock()
	if not esc.shared or not esc.call or not W.live or deadAt or esc.waiting then return end
	if use then
		if now<(esc.use or 0) then return end
		-- The first swimming request can beat the movement packet that
		-- says we reached the water. Retry before the boat departs.
		esc.use=now+(use==2 and 300 or 1000)
	elseif esc.joined and now-esc.joined<10000 then return end
	esc.joined=now
	net:sendReliable(P.EVENT,P.writer(6):u8(P.EV_RESCUE_JOIN):u32(esc.call):u8(use or 0):string()..(use and esc.gear or ''))
end

function esc.pilotAboard()
	if esc.shared and esc.call and not esc.pilotReported then
		esc.pilotReported=true
		net:sendReliable(P.EVENT,P.writer(6):u8(P.EV_RESCUE_JOIN):u32(esc.call):u8(3):string()..(esc.gear or ''))
	end
end

function esc.nearDock()
	if not esc.shared or not esc.boarding or not esc.pickup or esc.owner==myId then return false end
	local p=mem.playerPed()
	if p==0 or mem.pedInCar(p)~=0 or mem.u8(p+mem.E_AREA)~=0 or mem.f32(p+mem.P_HEALTH)<=0 then
		esc.inside=nil
		return false
	end
	local x,y,z=mem.pos(p)
	local at=esc.pickup
	-- A shove near the edge must not disable Use under a visible prompt.
	local radius=esc.inside and 22 or 20
	esc.inside=x and math.abs(x-at[1])<=radius and math.abs(y-at[2])<=radius and math.abs(z-at[3])<=10
	return esc.inside
end

local function ensureEvacFx()
	if not esc.site or not W.live or deadAt or esc.rescued then return end
	esc.join(false)
 local now=clock()
 local base=mem.scmBase()
 esc.marker()
	if esc.etaAt <= now and not esc.waiting then
		if base ~= 0 and not esc.sent and mem.i32(base + esc.ZAMP_ON) ~= 0 then
			mem.wi32(base + esc.ZAMP_ON, 0)
		end
		return
	end
	local dock=not esc.waiting and esc.nearDock()
	if base~=0 and esc.waiting then
		if not esc.attached and mem.i32(base+0xf2e4)==-1 then
			-- The native task has actually seated us. The earlier request
			-- can predate our last shots by a round trip plus a frame.
			esc.attached=true
			mem.wi32(base+0xf2e4,0)
			net:sendReliable(P.EVENT,P.writer(6):u8(P.EV_RESCUE_JOIN):u32(esc.call):u8(4):string()..(esc.gear or ''))
		elseif not esc.attached then
			local h=esc.transportHandle(esc.transport,esc.vehicleModel)
			if h~=0 then mem.wi32(base+0xf2e4,h) end
		end
	elseif dock and esc.walkUp() then
		esc.join(2)
	end
	if base~=0 and esc.owner~=myId and mem.i32(base+0xca1c)==46 then
		mem.wi32(base+0xca1c,0)
		if dock then esc.join(1) end
	end
	-- Keep the same native timer and label on every client.
	if base ~= 0 and not esc.sent and not esc.fresh then
		local remMs = math.max(1000, math.floor(esc.etaAt - now))
		local cur = mem.i32(base + esc.ZAMP_MS)
		local mode=esc.waiting and 5 or dock and 4 or (esc.boarding and 2 or 1)
		if mem.i32(base + esc.ZAMP_ON) ~= mode or math.abs(cur - remMs) > 300 then
			mem.wi32(base + esc.ZAMP_MS, remMs)
		end
		mem.wi32(base + esc.ZAMP_ON, mode)
	end
	local pp = mem.playerPed()
	if pp == 0 then return end
	local px, py = mem.pos(pp)
	if not px then return end
	local near = (px - esc.x)^2 + (py - esc.y)^2 < 140 * 140
	if near and esc.owner~=myId and not esc.sent and not esc.fx and now>=(esc.retryFx or 0) then
		local f=esc.flare
		local fx = call('createFxSystem', 'smoke_flare', f and f[1] or esc.x, f and f[2] or esc.y, f and f[3] or esc.z, true)
		-- After a teleport the area can still be loading. GTA returns -1
		-- until it can create the effect. Lua treats -1 as true.
		if type(fx)=='number' and fx>=0 then
			call('playFxSystem', fx)
			esc.fx,esc.retryFx = fx,nil
		else
			esc.retryFx=now+350
		end
	elseif (not near or esc.sent or esc.owner==myId) and esc.fx then
		call('killFxSystemNow', esc.fx)
		esc.fx = nil
	end
end

local function setEvacBlip(x,y,z,deadline,seq,site,owner,boarding,id,pickup,flare,model,vehicle,waiting,phase)
 if esc.rescued then return end
 -- Discard out-of-order reliable retries. Use the absolute server time
 -- so a long pause cannot add time to a queued countdown.
 if esc.seq and (seq-esc.seq-1)%4294967296>=2147483648 then return end
 esc.seq=seq
 local ms=(deadline-W.serverNow()+2147483648)%4294967296-2147483648
 if site==0 or ms<=-60000 then
  clearEvacBlip()
  esc.cancelled=esc.sent
  return
 end
 if not esc.markers[site] or ms>481000 then return end
 if esc.x~=x or esc.y~=y or esc.z~=z or (esc.call and esc.call~=id) then clearEvacBlip() end
 if boarding~=esc.boarding and esc.blip then group.clearBlip(esc.blip); esc.blip=nil end
 if boarding and esc.route then group.clearBlip(esc.route); esc.route=nil end
 if esc.owner~=owner and esc.fx then
  call('killFxSystemNow',esc.fx)
  esc.fx=nil
 end
 if esc.owner~=owner or esc.boarding~=boarding then esc.joined=nil end
 esc.call,esc.pickup,esc.flare,esc.shared=id,pickup,flare,flare~=nil
 esc.awaiting=phase==1
 if esc.owner~=owner or not boarding then
  if esc.cueUntil then esc.fade(false) end
  esc.cueUntil,esc.cueSeen,esc.pilotReported=nil,nil,nil
  if esc.owner~=owner then esc.gear=nil end
  esc.attached,esc.inside=nil,nil
 end
 if boarding and phase==2 and owner~=myId and not esc.cueSeen and W.live and not deadAt then
  esc.cueSeen,esc.cueUntil=true,clock()+2500
  esc.fade(true)
 end
 esc.transport,esc.vehicleModel=vehicle,model
 esc.waiting=boarding and waiting and owner~=myId and esc.transportHandle(vehicle,model)~=0
 esc.x,esc.y,esc.z=x,y,z
 esc.etaAt=clock()+ms
 if esc.owner~=owner then esc.retry,esc.reported=nil,false end
 esc.boarding=boarding
 if owner==myId or esc.shared then
  local base=mem.scmBase()
  if base~=0 then
   local key=mem.i32(base+0xcad8)
   local name=require('vkeys').id_to_name(key)
   require('zamp.ui').dockLabel(name or 'E',model and model~=0 and model~=473 and model~=15242 and model~=15589)
  end
 end
 esc.untilAt,esc.site,esc.owner=esc.etaAt+60000,site,owner
 esc.cancelled=false
 ensureEvacFx()
end

-- Resume a distress call using SALVAT's own marker and radio branch.
-- The fresh world may have randomly omitted this particular site.
function esc.handoff(base,now)
 if esc.owner~=myId or not esc.site or esc.sent or esc.fresh or esc.request or deadAt or not W.live
  or now>=esc.etaAt+(esc.boarding and 0 or 10000) or now<(esc.retry or 0) or mem.i32(base+esc.STARTED)==1
  or mem.i32(base+esc.RADIO)~=0 or mem.u16(base+0x16c140)~=esc.RADIO then return end
 local p=mem.playerPed()
 if p==0 or mem.pedInCar(p)~=0 then return end
 local x,y,z=mem.pos(p)
 if not x or (x-esc.x)^2+(y-esc.y)^2>30*30 or math.abs(z-esc.z)>12 then return end
 local at=base+esc.markers[esc.site]
 if not call('doesBlipExist',mem.i32(at)) then
  local id=group.setBlip(esc.x,esc.y,esc.z,0xFFD000FF,3,2)
  if not id then return end
  mem.wi32(at,id)
 end
 mem.wi32(base+esc.RADIO,1)
 esc.retry=now+5000
end

-- SALVAT 81.9e creates only a subset of the rescue icons each run.
-- Read the active SCM markers instead of routing to an unavailable location.
function W.rescueSite(map,free)
	local say=require('zamp.ui').say
	local en=require('zamp.i18n').get()=='en'
	local b,p=mem.scmBase(),mem.playerPed()
	if b==0 or p==0 or not W.live then return end
	if esc.site then
		esc.marker()
		say(en and 'Rescue is underway. Use /evac for the time left.' or 'Спасение уже идёт. Узнать оставшееся время можно через /evac.',0xFFFFD060)
		return
	end
	local points=map=='sa' and {
		{0xd458,338.08,2533.28,16.80},{0xd46c,-2228.37,2326.53,7.55},
		{0xd468,-396.56,-1832.21,2.4},{0xd45c,2940.3,-2051.51,3.55},
		{0xd470,-2947.7,501.76,2.43},{0xd460,2293.76,540.33,1.79},
		{0xd474,-1464.61,1086.09,1.59},{0xd454,2093.39,2414.11,74.58},
		{0xd464,836.86,-2060.23,12.87},{0xd478,-779.59,2424.64,157.14}
	} or {
		{0xd468,139.58,652.18,11.82},{0xd46c,-2293.02,505.56,2.6},
		{0xd458,194.32,-2426.15,10.12},{0xd45c,2942.3,180.88,12.38}
	}
	local x,y,z=mem.pos(p)
	local point,distance=nil,math.huge
	for _,pt in ipairs(points) do
		local id=mem.i32(b+pt[1])
		local d=math.sqrt((pt[2]-x)^2+(pt[3]-y)^2)
		if id>0 and d<distance and call('doesBlipExist',id) then point,distance=pt,d end
	end
	if not point then say(en and 'No rescue sites available.' or 'Сейчас нет доступных точек спасения.',0xFFFFD060); return end
	if esc.route then group.clearBlip(esc.route) end
	esc.route=group.setBlip(point[2],point[3],point[4],0xFFD000FF,3,2)
	local path=free and 'Рация > Режим FM > Вызвать спасателей' or 'Рация > Вызвать спасателей'
	if en then path=free and 'Radio > FM > Call for rescue' or 'Radio > Call for rescue' end
	say(string.format(en and 'Rescue site %.0f m. %s.' or 'До точки спасения %.0f м. %s.',distance,path),0xFFFFD060)
end

-- Keep saving equipment, but never offer an airborne or submerged
-- location as the next spawn. The server keeps the last safe point.
function W.unsafeSpawn()
	return call('isCharInWater',PLAYER_PED) or call('isCharInAir',PLAYER_PED)
		or call('isCharInAnyHeli',PLAYER_PED) or call('isCharInAnyPlane',PLAYER_PED)
		or call('isCharInAnyBoat',PLAYER_PED) or mem.hasJetpack(mem.playerPed())
end

function W.extractionState()
	local aboard=esc.rescued or esc.waiting or esc.pilotWaiting
	return aboard,not aboard and esc.boarding and (esc.owner==myId or esc.nearDock()) and esc.etaAt>clock()
end

W.live = false

function proj.resetAudio()
	proj.a3dSent, proj.audioX, proj.audioY, proj.audioArea = {}, nil, nil, nil
	if proj.a3d and proj.a3d.reset then pcall(proj.a3d.reset) end
end

function W.arenaLife()
	return rides.enabled and (proj.mode=='crazy' or proj.versus) or false
end

function W.setLive(v)
	if W.live and not v then proj.resetAudio(); motion.reset() end
	W.live = v and true or false
	if not W.live then proj.pinned, proj.escaped = nil, nil end
end

-- Called when Starting new game (main) wipes all pools: drop all stale native
-- pointers/handles without calling native delete functions on freed memory.
function W.onWorldRestart()
	effects.reset()
	gates.reset(true)
	W.arriving=true
	rides.reset()
	W.restoredCars={}
	proj.resetAudio()
	proj.jetObjects = nil
	proj.pinned, proj.escaped, proj.hunterScripts = nil, nil, nil
	W.live = false
	proj.combatAnimsLoaded = false
	esc.blip,esc.fx,esc.sent,esc.rescued,esc.cancelled=nil,nil,false,false,false
	esc.route,esc.retry,esc.reported=nil,nil,false
	esc.request,esc.fresh,esc.joined,esc.use,esc.waiting=nil,nil,nil,nil,nil
	-- Tell the server to remove all of our pre-restart world entities so they
	-- never remain as frozen statues on other clients during Starting new game.
	if net then
		local gone = {}
		for id, r in pairs(ents) do
			if r.mine and r.key ~= 0 and r.id then gone[#gone + 1] = r.id end
		end
		local i = 1
		while i <= #gone do
			local n = math.min(200, #gone - i + 1)
			local w = P.writer(1 + n * 4):u8(n)
			for j = 0, n - 1 do w:u32(gone[i + j]) end
			net:sendReliable(P.DEL, w:string())
			i = i + n
		end
	end
	for i = #pendingDel, 1, -1 do pendingDel[i] = nil end
	for k in pairs(byPtr) do byPtr[k] = nil end
	for k in pairs(copyPtr) do copyPtr[k] = nil end
	for k in pairs(proj.seen) do proj.seen[k] = nil end
	for k in pairs(proj.satchels) do proj.satchels[k] = nil end
	for _, r in pairs(mine) do proj.clearLocalBlip(r) end
	for k in pairs(mine) do mine[k] = nil end
	for id, r in pairs(ents) do
		if r.copy then
			r.handle, r.ptr, r.made, r.blip, r.blipCol, r.adopted = nil
			r.loan,r.loanHandle,r.garageSlot,r.awaitCar,r.pauseShield,r.heldPose=nil,nil,nil,nil,nil,nil
			r.nativeAI,r.twinKey,r.pilot,r.guard,r.seatBusy,r.seatWait,r.carAct,r.claiming,r.clipped=nil,nil,nil,nil,nil,nil,nil,nil,nil
			motion.clear(r)
			r.deadDone, r.held, r.given, r.carry, r.animA, r.animB = nil
			r.engine, r.lights, r.siren, r.c1, r.c2, r.pj, r.hpSet, r.stuckTo = nil
		elseif r.mine then
			if r.key ~= 0 then
				ents[id] = nil
			else
				r.ptr, r.handle = 0, nil
			end
		end
	end
end

-- Each NEW arrives too late to hide the client's own native pickup
-- during a rejoin. Match the CPickup coordinates once under the fade.
function proj.rememberPickup(model,x,y,z)
	local missing=W.loadingLoot or {}
	W.loadingLoot=missing
	local set=missing[model] or {}
	missing[model]=set
	set[(x*65536+y)*65536+z]=true
end

function W.takenPickups(rd)
	while rd:left()>=8 do
		proj.rememberPickup(rd:u16(),rd:i16(),rd:i16(),rd:i16())
	end
end

function W.applyTakenPickups()
	for i=0,mem.PICKUP_N-1 do
		local p=mem.PICKUPS+i*mem.PICKUP_SIZE
		local set=W.loadingLoot[mem.i16(p+0x18)]
		if set and pickupLive(p) and mem.u8(p+0x1C)==3 then
			local key=(mem.i16(p+0x10)*65536+mem.i16(p+0x12))*65536+mem.i16(p+0x14)
			if set[key] then removeLocalPickup(p,i) end
		end
	end
	if W.live then W.loadingLoot=nil end
end

function W.onEvent(rd)
	local from, typ = rd:u16(), rd:u8()
	if not W.live and typ ~= P.EV_EVAC and typ ~= P.EV_PICKUP and typ ~= P.EV_GATE and typ ~= P.EV_FENCE then return end
	if typ == P.EV_PICKUP then
		local x, y, z, model = rd:f32(), rd:f32(), rd:f32(), rd:u16()
		if rd.bad then return end
		if not W.live then proj.rememberPickup(model,x*8,y*8,z*8); return end
		local base, i = findTwin(x, y, z, model)
		if base then removeLocalPickup(base, i) end
		for _, r in pairs(ents) do
			if r.copy and r.kind == P.PICKUP and not r.taken and r.model == model then
				local s = r.samples[#r.samples]
				if s and proj.samePickup(x,y,z,s.x,s.y,s.z) then
					r.taken = true
					if r.handle then call('removePickup', r.handle) end
					if r.ptr and copyPtr[r.ptr]==r then copyPtr[r.ptr]=nil end
				end
			end
		end
	elseif typ == P.EV_EVAC then
  local x,y,z=rd:f32(),rd:f32(),rd:f32()
  local deadline,seq,site=rd:u32(),rd:u32(),rd:u8()
  local boarding,id=rd:u8()==1,rd:u32()
  local pickup=boarding and {rd:f32(),rd:f32(),rd:f32()} or nil
		local flare,model,vehicle,waiting,phase
		if rd:left()>=19 and rd:u8()==1 then
			model=rd:u16()
			vehicle=rd:u32()
			flare={rd:f32(),rd:f32(),rd:f32()}
			waiting=rd:left()>=1 and rd:u8()==1
			phase=rd:left()>=1 and rd:u8() or 0
		end
		if not rd.bad then setEvacBlip(x,y,z,deadline,seq,site,from,boarding,id,pickup,flare,model,vehicle,waiting,phase) end
	elseif typ == P.EV_EXPLOSION then
		local x, y, z, et = rd:f32(), rd:f32(), rd:f32(), rd:u8()
		if rd.bad then return end
		effects.explode(x,y,z,et)
	elseif typ == P.EV_FIRE then
		local x, y, z, sz = rd:f32(), rd:f32(), rd:f32(), rd:u8()
		if rd.bad then return end
		effects.oldFire(x,y,z)
	elseif typ == P.EV_CARACT then
		rd:f32(); rd:f32(); rd:f32()
		local pedId, carId, act, seat = rd:u32(), rd:u32(), rd:u8(), rd:u8()
		if rd.bad then return end
		pcall(proj.playCarAction, pedId, carId, act, seat)
	elseif typ==P.EV_GATE then
		gates.receive(from,rd)
	elseif typ==P.EV_FENCE then
		gates.receiveFence(from,rd)
	elseif typ == P.EV_SHOT then
		rd:f32(); rd:f32(); rd:f32()
		local id, count = rd:u32(), rd:u8()
		local ex, ey, ez, victim = rd:f32(), rd:f32(), rd:f32(), rd:u32()
		local shotW = rd:left() > 0 and rd:u8() or 0
		local r = ents[id]
		if rd.bad or not r or not r.copy or not r.made or r.kind ~= P.PED or not r.ptr or r.ptr == 0 then return end
		if r.owner~=from or (players[from] and players[from].paused) then return end
		if id==from then aggro.shot(r,shotW,count,clock()) end
		local ok, err = pcall(playShot, r, count, ex, ey, ez, victim, shotW)
		if not ok then log('выстрел ' .. tostring(err)) end
	elseif typ==P.EV_THROW or typ==P.EV_FLIGHT then
		local ok,err=pcall(effects.receive,from,typ,rd,playThrow)
		if not ok then log('бросок '..tostring(err)) end
	elseif typ==P.EV_IMPACT then
		effects.impact(from,rd)
	elseif typ==P.EV_GROUND_FIRE then
		effects.ground(from,rd)
	elseif typ == P.EV_CARFLAGS or typ == P.EV_CARLOCK or typ == P.EV_CARWHEELS then
		rd:f32(); rd:f32(); rd:f32()
		local id, v = rd:u32(), rd:u8()
		local r = ents[id]
		if rd.bad or not r or not r.ptr or r.kind ~= P.VEH then return end
		if typ == P.EV_CARFLAGS then
			mem.w8(r.ptr + ZA_CAR_FLAGS, v)
			r.za = v
		elseif typ == P.EV_CARLOCK then
			mem.w32(r.ptr + mem.V_LOCK, v)
			r.lock = v
		elseif r.handle and mem.fromHandle(mem.VEH_POOL, mem.VEH_SIZE, r.handle) == r.ptr then
			local cur = readWheels(r.ptr)
			local merged = bit.bor(cur, v)
			if merged ~= cur then applyWheels(r.ptr, r.handle, cur, merged) end
			if r.copy then r.wheels = merged end
		end
	elseif typ == P.EV_SOUND3D then
		local sx, sy, sz = rd:f32(), rd:f32(), rd:f32()
		local vol = rd:u8()
		local rel = rd:str()
		if rd.bad or not proj.a3d or not rel or rel == '' then return end
		local cx, cy, cz = call('getActiveCameraCoordinates')
		if not cx or cx ~= cx then return end
		local dist = math.sqrt((sx - cx)^2 + (sy - cy)^2 + (sz - cz)^2)
		if dist > 75.0 then return end
		local nowS = clock()
		local rkey = string.format('r:%s@%d,%d', rel, math.floor(sx / 6), math.floor(sy / 6))
		local prev = proj.a3dSent[rkey]
		if prev and nowS - prev < 260 then return end
			local sfxScale = mem.u8(0xBA6798) / 64.0
		if sfxScale > 0.01 then
			local att = dist <= 8.0 and 1.0 or math.pow(math.max(0.0, 1.0 - (dist - 8.0) / 67.0), 1.35)
			local finalVol = (vol / 255.0) * sfxScale * att * 0.90
			if finalVol > 0.02 then
				local path = rel:lower()
				local boss = path:find('tank') or path:find('hunter') or path:find('charger') or path:find('witch')
				local ok, played = pcall(proj.a3d.play, rel, sx, sy, sz, finalVol, boss and 1 or 0)
				if ok and played then proj.a3dSent[rkey] = nowS end
			end
		end
	elseif typ == P.EV_CARFUEL then
		rd:f32(); rd:f32(); rd:f32()
		local id, fl, fuel = rd:u32(), rd:u8(), rd:f32()
		local r = ents[id]
		if rd.bad or not r or not r.ptr or r.kind ~= P.VEH or not mem.matrix(r.ptr) then return end
		if not (fuel>=0 and fuel<=10000) then return end
		mem.w8(r.ptr + 4, fl)
		mem.wf32(r.ptr + 5, fuel)
		r.fuelFlag, r.fuel = fl, fuel
	end
end

-- Car bytes the game changes on a copy too: Zombie Andreas's flags (trunk
-- searched) and the door lock (broken into). A change made here goes to the
-- car's owner and everyone else near it; otherwise the owner's value holds.
local CAR_BYTES = {
	{field = 'za', ev = 'EV_CARFLAGS', read = function(p) return mem.u8(p + ZA_CAR_FLAGS) end,
		write = function(p, v) mem.w8(p + ZA_CAR_FLAGS, v) end},
	{field = 'lock', ev = 'EV_CARLOCK', read = function(p) return mem.u32(p + mem.V_LOCK) % 256 end,
		write = function(p, v) mem.w32(p + mem.V_LOCK, v) end},
}

local function syncCarBytes(r, ptr, s)
	for _, c in ipairs(CAR_BYTES) do
		local want = s[c.field]
		if want then
			local here, hold = c.read(ptr), c.field .. 'Hold'
			if c.field=='lock' and mem.u32(ptr+mem.V_DRIVER)~=0 and mem.u32(ptr+mem.V_DRIVER)~=mem.playerPed() then
				if want~=here then c.write(ptr,want) end
				r.lock=want
			elseif r[c.field] ~= nil and here ~= r[c.field] then
				net:sendReliable(P.EVENT, P.writer(24):u8(P[c.ev]):f32(s.x):f32(s.y):f32(s.z):u32(r.id):u8(here):string())
				r[c.field], r[hold] = here, clock() + 2000
			elseif want ~= here and clock() > (r[hold] or 0) then
				c.write(ptr, want)
				r[c.field] = want
			else
				r[c.field] = here
			end
		end
	end
end

local scanTick = 0

-- Placed: put at its spot by a script or a car generator when first seen.
-- Every game places the same things at the same spots from the shared
-- world, so the server makes the ones that meet into one entity.
-- Zombie Andreas hands its parked cars to the engine (created by "random"),
-- like the engine's own car generators, and traffic always comes with a
-- driver: a car empty when first seen was placed. It may already move, when
-- it appeared inside a copy and got pushed out.
local function anchorOf(kind, ptr, handle)
	if kind == P.PED then
		local t=mem.i32(ptr+mem.P_TYPE)
		-- A mission flag alone does not make two roaming actors twins.
		if t==23 or (t==26 and proj.companionSlot(handle)>0) then return 0 end
		return camp.anchor(handle) or (mem.u8(ptr + 0x484) == 2 and 1 or 0)
	end
	if kind == P.VEH then
		return proj.state.parkingAnchor(handle) or
			((mem.u8(ptr + 0x4A4) == 2 or mem.u32(ptr + mem.V_DRIVER) == 0) and 1 or 0)
	end
	return kind==P.OBJECT and mem.u32(ptr+mem.PH_ATTACHED)==0 and 1 or 0
end

local function touch(key, kind, ptr, handle, now)
	local r = mine[key]
	if r and r.ptr ~= ptr then
		if r.id then W.queueDel(r) end
		mine[key] = nil
		r = nil
	end
	if not r then
		r = {key = key, kind = kind, ptr = ptr, handle = handle, mine = true, sentAt = 0}
		if key ~= 0 and kind ~= P.PICKUP then r.anchor = anchorOf(kind, ptr, handle) end
		-- The SCM handle array already knows a new special's type. Refresh
		-- it once for the batch, before the first NEW can call it a common.
		if kind==P.PED and key~=0 and mem.i32(ptr+mem.P_TYPE)==23 then
			spec.at=-1e9
			r.bornAt=now
		end
		if kind==P.VEH then
			r.garageSlot=W.restoredCars[handle] or (rides.enabled and rides.garageSlot(handle,mem.model(ptr)))
			W.restoredCars[handle]=nil
		end
		mine[key] = r
	end
	r.seen = scanTick
	byPtr[ptr] = r
	return r
end

local delQueue = {}

function W.queueDel(r)
	proj.clearLocalBlip(r)
	if r.id then
		delQueue[#delQueue + 1] = r.id
		if ents[r.id] == r then ents[r.id] = nil end
		r.id = nil
	end
	r.pending = nil
end

local function scan(now)
	gates.refresh(now)
	scanTick = scanTick + 1
	local pp = mem.playerPed()
	if pp ~= 0 then touch(0, P.PED, pp, PLAYER_PED, now) end
	mem.each(mem.PED_POOL, mem.PED_SIZE, function(i, f, ptr)
		if ptr ~= pp and not copyPtr[ptr] then touch(KIND + i * 256 + f, P.PED, ptr, i * 256 + f, now) end
	end)
	mem.each(mem.VEH_POOL, mem.VEH_SIZE, function(i, f, ptr)
		if not copyPtr[ptr] then touch(2 * KIND + i * 256 + f, P.VEH, ptr, i * 256 + f, now) end
	end)
	mem.each(mem.OBJ_POOL, mem.OBJ_SIZE, function(i, f, ptr)
		if mem.u8(ptr+0x13c)==1 then
			gates.inspectFence(ptr,i*256+f,now)
		elseif not copyPtr[ptr] and isMission(ptr) then
			local r=touch(4 * KIND + i * 256 + f, P.OBJECT, ptr, i * 256 + f, now)
			rides.bags(r,now)
		end
	end)
	for i = 0, mem.PICKUP_N - 1 do
		local base = mem.PICKUPS + i * mem.PICKUP_SIZE
		if pickupLive(base) and not copyPtr[base] and mem.i16(base + 0x18) ~= rules.SAVE_PICKUP then
			local ref = mem.u16(base + 0x1A)
			local r = touch(3 * KIND + i * 256 + ref % 256, P.PICKUP, base, ref * 65536 + i, now)
			r.px, r.py, r.pz = pickupPos(base)
			r.pm = mem.i16(base + 0x18)
		end
	end
	local px, py, pz
	if pp ~= 0 then px, py, pz = mem.pos(pp) end
	for key, r in pairs(mine) do
		if r.seen ~= scanTick then
			if r.kind == P.PICKUP and not r.removed and px and r.px and (r.px - px) ^ 2 + (r.py - py) ^ 2 + (r.pz - pz) ^ 2 < 9 then
				W.pickedUp(r.px, r.py, r.pz, r.pm or 0)
			end
			W.queueDel(r)
			mine[key] = nil
			if byPtr[r.ptr] == r then byPtr[r.ptr] = nil end
		end
	end
end

-- Zombie Andreas draws backpacks with a CLEO+ render object from the SCM
-- thread "ped_bkp" (locals: 0@ ped handle, 1@ model, 2@ render object). The
-- thread swaps 371 for the configured backpack and keeps any other 1@. Once
-- the object exists (BKP_SET) 1@ is reused for memory reads and armour, so
-- the model is read from the object (+0x14) and copies get a thread started
-- with that exact model. BKP_DROP deletes the object and ends the thread.
local BKP_IP, BKP_SET, BKP_DROP, BKP_END = 0x3F88A3, 0x3F89C5, 0x3F8D45, 0x3F8D4A
local RO_MODEL = 0x14
local backpacks, backpacksAt = {}, 0

local function eachBackpack(fn)
	local s, n = mem.u32(mem.ACTIVE_SCRIPTS), 0
	while s ~= 0 and n < 4000 do
		local nxt = mem.u32(s)
		if mem.u32(s + 8) == 0x5F646570 and mem.u32(s + 12) == 0x706B62 then fn(s) end
		s, n = nxt, n + 1
	end
end

local function backpackModel(s, setUp)
	if mem.u32(s + 0x14) < setUp then return nil end
	local o = mem.u32(s + 0x44)
	if o < 0x10000 then return nil end
	local m = mem.i32(o + RO_MODEL)
	if m < 2 or m > 40000 then return nil end
	return m
end

local function scanBackpacks(now)
	if now - backpacksAt < 2000 then return end
	backpacksAt = now
	for k in pairs(backpacks) do backpacks[k] = nil end
	local setUp = mem.scmBase() + BKP_SET
	eachBackpack(function(s)
		local m = backpackModel(s, setUp)
		if m then backpacks[mem.i32(s + 0x3C)] = m end
	end)
end

local function scanSpecials(now)
	if now - spec.at < 500 then return end
	spec.at = now
	for k in pairs(spec.map) do spec.map[k] = nil end
	local base = mem.scmBase()
	if base == 0 then return end
	for kind, off in ipairs(spec.ARRAYS) do
		for i = 0, 19 do
			local h = mem.i32(base + off + i * 4)
			if h and h > 0 then spec.map[h] = kind end
		end
	end
end

local function hasBackpackThread(h)
	local found = false
	eachBackpack(function(s)
		if mem.i32(s + 0x3C) == h then found = true end
	end)
	return found
end

local function dropBackpack(h, endOnly)
	local base = mem.scmBase()
	eachBackpack(function(s)
		if mem.i32(s + 0x3C) ~= h then return end
		local set = not endOnly and mem.u32(s + 0x14) >= base + BKP_SET
		mem.w32(s + 0x14, base + (set and BKP_DROP or BKP_END))
		mem.w32(s + 0xCC, 0)
	end)
end

local function flushPendingDel(now, force)
	for i = #pendingDel, 1, -1 do
		local d = pendingDel[i]
		if force or (now >= d.at and (not hasBackpackThread(d.handle) or now >= d.at + 400)) then
			table.remove(pendingDel, i)
			if force then pcall(dropBackpack, d.handle, true) end
			if mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, d.handle) == d.ptr then
				if mem.pedInCar(d.ptr) ~= 0 then
					call('warpCharFromCarToCoord', d.handle, 0.0, 0.0, -50.0)
				end
				call('clearCharTasksImmediately', d.handle)
				call('deleteChar', d.handle)
			end
			if mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, d.handle) ~= d.ptr then
				if copyPtr[d.ptr] == d then copyPtr[d.ptr] = nil end
			end
		end
	end
end

local function giveBackpack(h, model)
	if model < 2 or not mem.available(model) then return end
	dropBackpack(h)
	local sc = mem.startScript(mem.scmBase() + BKP_IP)
	sc = tonumber(sc)
	if sc and sc ~= 0 then
		mem.wi32(sc + 0x3C, h)
		mem.wi32(sc + 0x40, model)
	end
end

function proj.humanRole(r,t)
	if t==26 then
		if proj.mode=='crazy' or proj.versus then
			-- VERSUS_PEOPLE actors defend the survivor side. They
			-- can guard a position during a pause, without taking a slot
			-- from SURVVER or entering a player's permanent party.
			local b=mem.scmBase()
			if b~=0 then
				for i=0,19 do
					if mem.i32(b+0x8f70+4*i)==r.handle then return true end
				end
			end
		end
		local g=call('getPlayerGroup',PLAYER_HANDLE)
		return g and call('isGroupMember',r.handle,g)
	elseif t==25 or t==27 or t==28 or t==29 then
		local _,victim=mem.killTask(r.ptr)
		local target=byPtr[victim]
		-- Remember confirmed aggression across brief task changes.
		if victim~=0 and (victim==mem.playerPed() or (target and target.kind==P.PED and
			(target.key==0 or (target.id and players[target.id])))) then
			r.aggressor=true
		end
		return r.aggressor
	end
end

-- SURVVER uses five ordered handles. This is separate from network IDs
-- and avoids guessing identity from the skin when two allies look alike.
function proj.companionSlot(h)
	local b=mem.scmBase()
	if b~=0 then
		for i=0,4 do
			if mem.i32(b+0x165c+4*i)==1 and mem.i32(b+0x39a0+4*i)==h then return i+1 end
		end
	end
	return 0
end

function W.crewAway()
	for _,r in pairs(ents) do
		if r.nativeAI and r.spawn and r.spawn:byte(1)==26 then return true end
	end
	return false
end

W.savedSkins={}
function W.savedSkin(slot,h,model)
	local saved=W.savedSkins[slot]
	if saved and h==saved.handle and model==7 then return saved end
	W.savedSkins[slot]=nil
end

local function spawnOf(r)
	if r.pilot and r.spawn then return r.spawn end
	if r.kind == P.PED then
		local t = mem.i32(r.ptr + mem.P_TYPE)
		local h = r.key == 0 and PLAYER_PED or r.handle
		local bm = (r.key == 0 and mem.infected(mem.scmBase())) and 0 or backpacks[h] or 0
		local sp = r.key ~= 0 and (spec.map[h] or 0) or 0
		local spawn=string.char(math.max(0, math.min(255, t)), r.key == 0 and 1 or 0, bm % 256, math.floor(bm / 256), sp)
		if proj.independent(r) then return spawn..string.char(2) end
		local slot=t==26 and proj.companionSlot(h) or 0
		if r.key~=0 and sp==0 and (slot>0 or proj.humanRole(r,t)) then
			if t==26 then
				local base=spawn..string.char(1,slot)
				local original=W.savedSkin(slot,h,mem.model(r.ptr))
				if not original then return base end
				return base..string.char(original.model%256,math.floor(original.model/256))
			end
			return spawn..string.char(1)
		end
		-- Most camp guards and traders are type 26 too. Explicitly
		-- distinguish them from a player's hand-picked companions.
		if t==26 and r.key~=0 then return spawn..string.char(0) end
		return spawn
	elseif r.kind == P.PICKUP then
		local typ = mem.u8(r.ptr + 0x1C)
		local ammo = mem.u32(r.ptr + 8)
		return bw:reset():u8(typ):u32(ammo):string()
	elseif r.kind == P.VEH then
		local w = bw:reset()
		w:u8(mem.u8(r.ptr + mem.V_COLOR)):u8(mem.u8(r.ptr + mem.V_COLOR + 1))
		local mods = {}
		for i = 0, 14 do
			local m = mem.i16(r.ptr + mem.V_UPGRADES + i * 2)
			if m >= 1000 and m <= 1193 then mods[#mods + 1] = m end
		end
		w:u8(#mods)
		for i = 1, #mods do w:u16(mods[i]) end
		local pj = r.handle and call('getCurrentVehiclePaintjob', r.handle)
		w:u8((type(pj) == 'number' and pj >= 0 and pj <= 3) and pj or 255)
		w:u8(mem.u8(r.ptr+0x438)):u8(mem.u8(r.ptr+0x439))
		w:u8(mem.u8(r.ptr+mem.V_COLOR+2)):u8(mem.u8(r.ptr+mem.V_COLOR+3))
		w:str(mem.carPlate(r.ptr),8)
		return w:string()
	end
	return ''
end

local function blobOf(r)
	if r.kind == P.PED then return pedBlob(r.ptr, r.key == 0) end
	if r.kind == P.VEH then return vehBlob(r.ptr) end
	if r.kind == P.OBJECT then return objBlob(r.ptr) end
	local b = r.ptr
	return posBlob(mem.i16(b + 0x10) / 8, mem.i16(b + 0x12) / 8, mem.i16(b + 0x14) / 8)
end

local function modelOf(r)
	if r.kind == P.PICKUP then return mem.i16(r.ptr + 0x18) % 65536 end
	return mem.model(r.ptr)
end

-- The native outdoor generators only measure distance from PLAYER_ACTOR.
-- When players separate, the 165..230 m car ring or the infected spawn
-- ring can run straight through a teammate. Reject that roll at its normal
-- wait point, before the script commits the handle. Never move an actor,
-- remove a parked vehicle or change the population of a scripted wave.
function zh.nearPeer(x,y,z,radius)
	for i=1,#remotes do
		local peer=remotes[i]
		local sample=peer.samples and peer.samples[#peer.samples]
		if sample and not sample.dead and (sample.area or 0)==0 and math.abs(sample.z-z)<12
			and (sample.x-x)^2+(sample.y-y)^2<radius*radius then return true end
	end
	return false
end

function zh.guardSpawns()
	if #remotes==0 or not proj.allNpcRadar() or esc.call or mem.u8(zh.CURR_AREA)~=0 then return end
	local pp=mem.playerPed()
	if pp==0 then return end
	local px,py=mem.pos(pp)
	if not px then return end
	local split=false
	for i=1,#remotes do
		local r=remotes[i]
		local d=(px-r.lx)^2+(py-r.ly)^2
		if d>20*20 and d<320*320 then split=true; break end
	end
	if not split then return end
	local base=mem.scmBase()
	if base==0 or mem.i32(base+0xd720)~=0 then return end -- scripted coordinates
	-- ZA 81.9e. Check both the wait continuations and the native retry
	-- paths. Different script builds must not run this adjustment.
	local cars=mem.u32(base+0xfed72)==0x000400d6 and mem.u32(base+0xfed76)==0x0103056e
		and mem.u32(base+0xfedf4)==0x9001004f and mem.u32(base+0xfedf7)==0x101890
	local common=mem.u32(base+0x1ef61c)==0x00030001 and mem.u32(base+0x1ef621)==0x37010002
		and mem.u32(base+0x1eef34)==0x00040001
	if not cars and not common then return end
	local s=mem.u32(mem.ACTIVE_SCRIPTS)
	for n=1,4000 do
		if s==0 then break end
		local ip=mem.u32(s+20)-base
		if cars and ip==0xfed72 and mem.u16(s+0x38)==0 then
			-- BRK_CAR local 1@ is an unpublished, invisible test car.
			-- Take the same CAR_DST branch as a failed ground check.
			local h=mem.i32(s+0x40)
			local p=mem.fromHandle(mem.VEH_POOL,mem.VEH_SIZE,h)
			if p and bit.band(mem.u8(p+mem.E_FLAGS),0x80)==0 and mem.u32(p+mem.V_DRIVER)==0 then
				local x,y,z=mem.pos(p)
				if x and zh.nearPeer(x,y,z,55) then mem.w32(s+20,base+0xfedf4) end
			end
		elseif common and ip==0x1ef621 and mem.u16(s+0x38)==0 then
			-- ZOMBSYS has picked 2@..4@, but hasn't reserved the model or
			-- created a ped yet. Keep the two scripted event slots intact.
			local slot=mem.i32(s+0x9c)
			if slot>=0 and slot<20 and not (slot==19 and mem.i32(base+0xef14)==2)
				and not (slot==18 and mem.i32(base+0xef18)==2)
				and zh.nearPeer(mem.f32(s+0x44),mem.f32(s+0x48),mem.f32(s+0x4c),32) then
				mem.w32(s+20,base+0x1eef34)
			end
		end
		s=mem.u32(s)
	end
end

local function announce(r,occupied,now)
	if r.announceAt and clock()<r.announceAt then return end
	-- BRK_CAR tests an invisible candidate and discards bad placements.
	-- Give the infected their initial roof check too, but never wait for
	-- the owner's camera: Loop 3 can keep a live zombie hidden off screen.
	if not r.id and r.key~=0 and not r.garageSlot then
		if r.kind==P.VEH and r.ptr~=occupied and mem.u32(r.ptr+mem.V_DRIVER)==0 then
			if bit.band(mem.u8(r.ptr+mem.E_FLAGS),0x80)==0 then
				r.placing=true
				return
			end
			if r.placing then
				-- A released car may be culled by the engine immediately
				-- after BRK_CAR's check, while CAR_ALP is still fading it in.
				if r.placing==true then r.placing=now+400 end
				if now<r.placing then return end
				r.placing=nil
			end
		elseif r.bornAt and now-r.bornAt<200 and not spec.map[r.handle]
			and bit.band(mem.u8(r.ptr+mem.E_FLAGS),0x80)==0 then return end
	end
	local state = blobOf(r)
	if not state then return end
	r.model = modelOf(r)
	r.spawn = spawnOf(r)
	if r.kind==P.PED and r.key~=0 and r.spawn:byte(1)==26 and (r.spawn:byte(6) or 0)~=0 then r.anchor=0 end
	local w = P.writer(320)
	w:u32(r.key):u8(r.kind):u16(r.model):blob(r.spawn):blob(state):u32(r.anchor or 0)
	if r.garageSlot then w:u8(r.garageSlot) end
	r.firstStamp=nil
	if not r.id and r.key~=0 and r.kind==P.PED and r.spawn:byte(1)==23 and r.spawn:byte(5)==0 then
		r.firstStamp=math.floor(W.serverNow())%4294967296
		w:u32(r.firstStamp)
	end
	net:sendReliable(P.NEW, w:string())
	r.pending = true
	r.sentAt = clock()
	r.last = state
end

function W.onBind(r)
	local key, id = r:u32(), r:u32()
	if r.bad then return end
	local rec = mine[key]
	if rec then rec.firstStamp=nil end
	if id==0 then
		if rec and rec.pending then
			rec.pending=nil
			rec.announceAt=clock()+math.min(3500,400*2^(rec.retries or 0))+key%153
			rec.retries=math.min(4,(rec.retries or 0)+1)
			rec.announceRetry=true
		end
		return
	end
	if not rec or not rec.pending then
		if not rec or rec.id ~= id then
			net:sendReliable(P.DEL, P.writer(8):u8(1):u32(id):string())
		end
		return
	end
	rec.pending,rec.retries,rec.announceAt,rec.announceRetry=nil,nil,nil,nil
	rec.id = id
	ents[id] = rec
end

local function interval(r, now)
	if r.key == 0 then return 33 end
	if r.kind == P.PICKUP then return 1e9 end
	local x, y = r.lx or 0, r.ly or 0
	if r.kind == P.PED then
		if r.lastDead and r.fellAt and now-r.fellAt>1300 then return 160 end
		if nearRemote(x, y, 45) then return 33 end
		return nearRemote(x, y, 110) and 55 or 160
	end
	if r.kind == P.VEH then
		local pp = mem.playerPed()
		if pp ~= 0 and r.ptr and mem.u32(r.ptr + mem.V_DRIVER) == pp then return 33 end
		return 50
	end
	if r.kind == P.OBJECT and r.ptr then
		local vx, vy, vz = mem.vel(r.ptr)
		if vx * vx + vy * vy + vz * vz > 0.002 or mem.u32(r.ptr + mem.PH_ATTACHED) ~= 0 then return 33 end
	end
	return 100
end

local syncW = P.writer(1400)
local syncN = 0

local function syncStart()
	syncW:reset():u32(math.floor(W.serverNow()) % 4294967296):u8(0)
	syncN = 0
end

local function syncFlush()
	if syncN > 0 then
		syncW.buf[4] = syncN
		net:send(P.SYNC, syncW:string())
		stats.sent = stats.sent + syncN
	end
	syncStart()
end

local function pushSync(id, blob)
	if syncW.n + 5 + #blob > P.MTU - P.HDR or syncN >= 255 then syncFlush() end
	syncW:u32(id):blob(blob)
	syncN = syncN + 1
end

local function flushDels()
	while #delQueue > 0 do
		local n = math.min(#delQueue, 200)
		local w = P.writer(8 + n * 4):u8(n)
		for i = 1, n do w:u32(table.remove(delQueue, 1)) end
		net:sendReliable(P.DEL, w:string())
	end
end

local function sendOwned(now)
	-- A slot reused this frame announces under the same key; the server must
	-- drop the old entity first or it binds the new one to the dying id.
	flushDels()
	syncStart()
	local count = 0
	local pp = mem.playerPed()
	local occupied = pp~=0 and mem.pedInCar(pp) or 0
	local px,py
	if pp~=0 then px,py=mem.pos(pp) end
	for _, r in pairs(mine) do
		count = count + 1
		local x, y, z
		if r.kind == P.PICKUP then
			x, y = mem.i16(r.ptr + 0x10) / 8, mem.i16(r.ptr + 0x12) / 8
		else
			x, y, z = mem.pos(r.ptr)
		end
		r.lx, r.ly = x, y
		-- Never discard an occupied or restored car just because the other
		-- client is still loading. Its network id is needed for the saved
		-- seats and for a late joiner approaching an already paused driver.
		local keep = r.kind==P.VEH and (r.ptr==occupied or r.garageSlot)
		if r.kind==P.OBJECT and rides.enabled then
			local parent=byPtr[mem.u32(r.ptr+mem.PH_ATTACHED)]
			keep=parent and (parent.ptr==occupied or parent.garageSlot or parent.key==0)
		end
		if r.kind==P.PED and r.key~=0 and mem.i32(r.ptr+mem.P_TYPE)==26 then
			-- A player can join while the only current player is in the
			-- pause menu. Keep the same low-rate record as a personal car.
			keep=proj.companionSlot(r.handle)>0 or r.guard~=nil
		end
		local nearby = r.key == 0 or nearRemote(x, y, W.stream + 60)
		-- No one is rendering these yet. One coarse position per second
		-- lets a late joiner see the actual street if we are on pause.
		local idleCrowd = not nearby and zh.managed and r.kind==P.PED and px and x
			and mem.i32(r.ptr+mem.P_TYPE)==23 and (px-x)^2+(py-y)^2<=185*185
		-- Single announcements also preserve nearby loot when the first
		-- player pauses before the next player finishes loading.
		local nearbyLoot = r.kind==P.PICKUP and rides.enabled and px and (px-x)^2+(py-y)^2<=185*185
		local relevant = nearby or keep or idleCrowd or nearbyLoot
		if (r.inherited or r.resumeKind) and not relevant and r.id then
			local pp = mem.playerPed()
			if pp ~= 0 then
				local px,py = mem.pos(pp)
				relevant = px and x and (x-px)^2+(y-py)^2 <= W.stream^2
			end
		end
		if not relevant then
			if r.id and r.key ~= 0 then
				r.idleSince = r.idleSince or now
				if now - r.idleSince > 5000 then W.queueDel(r) end
			end
		else
			r.idleSince = nil
			if not r.id then
				-- a body left from a twin: the other game shows its own
				local corpse = r.kind == P.PED and r.key ~= 0 and mem.f32(r.ptr + mem.P_HEALTH) <= 0
				if not r.pending and not corpse then
					announce(r,occupied,now)
				elseif r.pending and r.firstStamp and now-r.sentAt<1800 and now-r.sentAt>=30
					and (not r.earlyAt or now-r.earlyAt>=30) and r.model==modelOf(r) then
					-- The first bind may need a retransmission. Waiting for it
					-- can cost the first six metres of the charge. ID 0 is
					-- reserved, so an older server simply skips this record.
					local b=blobOf(r)
					if b and b~=r.last and #b<=247 then
						pushSync(0, P.writer(255):u32(r.key):u32(r.firstStamp):bytes(b):string())
						r.earlyAt=now
					end
				end
			elseif (r.announceRetry and not r.pending) or r.model ~= modelOf(r) or (r.kind == P.PED and r.spawn ~= spawnOf(r))
				or (r.kind == P.VEH and now - (r.modAt or 0) > 500 and (function() r.modAt = now; return r.spawn ~= spawnOf(r) end)()) then
				announce(r,occupied,now)
			else
				local urgent = r.key==0 and W.resendPlayer or false
				if r.key==0 then W.resendPlayer=nil end
				local myVeh = r.kind == P.VEH and pp ~= 0 and mem.u32(r.ptr + mem.V_DRIVER) == pp
				if r.kind==P.VEH and r.remoteDoors and mem.u32(r.ptr+mem.V_CLASS)<=2 then proj.applyDoorMotion(r) end
				if r.kind == P.PED then
					local car = mem.pedInCar(r.ptr)
					local dead = mem.f32(r.ptr + mem.P_HEALTH) <= 0
					local tele = r.key == 0 and r.lastX ~= nil and ((x - r.lastX) ^ 2 + (y - r.lastY) ^ 2 > 100)
					if r.lastCar ~= nil and (car ~= r.lastCar or dead ~= r.lastDead or tele) then
						urgent = true
					end
				elseif r.kind == P.VEH then
					local dead = mem.f32(r.ptr + mem.V_HEALTH) <= 0
					local tele = myVeh and r.lastX ~= nil and ((x - r.lastX) ^ 2 + (y - r.lastY) ^ 2 > 100)
					if r.lastDead ~= nil and (dead ~= r.lastDead or tele or (myVeh and r.lastCar ~= pp)) then
						urgent = true
					end
				end
				local period=(nearby or nearbyLoot) and interval(r,now) or idleCrowd and 950 or 200
				-- Preserve cadence when a frame is a couple of ms early. Using
				-- only the previous send time skips every other 31-32 ms frame.
				local due=r.period==period and r.due or r.sentAt+period
				if urgent or r.sentAt==0 or now>=due then
					local blob = blobOf(r)
					-- Repeat the final changed sample once. A lost stop, closed
					-- door or seat transition must not wait for the idle heartbeat.
					local retry = r.repeatAt and now>=r.repeatAt
					if blob and (urgent or blob ~= r.last or retry or now - r.sentAt > 1000) then
						r.repeatAt = (urgent or blob ~= r.last) and now+140 or nil
						r.last = blob
						r.sentAt = now
						r.period=period
						r.due=period<=55 and not urgent and math.max(due+period,now+period*0.60) or now+period
						if r.kind == P.PED then
							r.lastCar = mem.pedInCar(r.ptr)
							r.lastDead = mem.f32(r.ptr + mem.P_HEALTH) <= 0
							r.fellAt=r.lastDead and (r.fellAt or now) or nil
							if r.key == 0 then r.lastX, r.lastY = x, y end
						elseif r.kind == P.VEH then
							r.lastCar = myVeh and pp or 0
							r.lastDead = mem.f32(r.ptr + mem.V_HEALTH) <= 0
							if myVeh then r.lastX, r.lastY = x, y end
						end
						local road
						if myVeh and rides.enabled and x and z then
							road=motion.recordDrive(r,net,now,blob,x,y,z)
						elseif r.drive then r.drive=nil end
						if road then syncFlush() end
						pushSync(r.id, blob)
						if road then
							syncW:u8(#road):bytes(table.concat(road))
							syncFlush()
						end
					end
				end
			end
		end
	end
	syncFlush()
	stats.mine = count
	flushDels()
end

-- copies --------------------------------------------------------------------

local POOLS = {
	[P.PED] = {mem.PED_POOL, mem.PED_SIZE},
	[P.VEH] = {mem.VEH_POOL, mem.VEH_SIZE},
	[P.OBJECT] = {mem.OBJ_POOL, mem.OBJ_SIZE},
}

-- The handle still names the entity at ptr. After a world restart the slot
-- can hold a new local entity, which must not be moved or deleted.
local function valid(r)
	local p = POOLS[r.kind]
	if not p then return true end
	return r.handle ~= nil and r.ptr ~= nil and mem.fromHandle(p[1], p[2], r.handle) == r.ptr
end

-- An adopted copy is this game's own entity, made by its own scripts, shown
-- as another game's one ("twin"). It is borrowed, never deleted: given back
-- when the copy ends, kept as the real one when its owner lets go.
local function adopt(r)
	local ptr = r.ptr
	copyPtr[ptr], byPtr[ptr] = r, r
	if r.kind == P.PED then
		r.ownMax = mem.f32(ptr + mem.P_MAXHP)
		if r.handle then call('setCharSuffersCriticalHits', r.handle, false) end
		mem.wf32(ptr + mem.P_MAXHP, BASE_HP)
		mem.wf32(ptr + mem.P_HEALTH, BASE_HP)
		mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, true)
	elseif r.kind == P.VEH then
		mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, true)
		r.hpSet = nil
	end
end

local function giveBack(r)
	local ptr = r.ptr
	if copyPtr[ptr]==r then copyPtr[ptr]=nil end
	if r.kind == P.PED then
		local s = r.samples and r.samples[#r.samples]
		local hp = s and s.hp or 100
		if r.ownMax and r.ownMax > 0 then mem.wf32(ptr + mem.P_MAXHP, r.ownMax) end
		if r.handle then call('setCharSuffersCriticalHits', r.handle, true) end
		if not (s and s.dead) and hp > 0 then mem.wf32(ptr + mem.P_HEALTH, hp) end
		mem.wf32(ptr + mem.P_ARMOUR, s and s.ar or 0)
		mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, false)
		mem.syncRW(ptr)
		r.animA, r.animB = nil, nil
	elseif r.kind == P.VEH then
		mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, false)
	end
	r.adopted, r.ownMax = nil, nil
end

-- GTA's combat task reads target->vehicle->type if bInVehicle is set
-- (0x62653C). Never invalidate the vehicle before detaching its occupants.
function proj.dropJet(r)
	if not r.jetObject then return end
	local ptr = mem.fromHandle(mem.OBJ_POOL, mem.OBJ_SIZE, r.jetObject)
	if ptr and ptr == r.jetPtr and mem.model(ptr) == 370 then
		call('deleteObject', r.jetObject)
	end
	if proj.jetObjects and r.jetPtr then proj.jetObjects[r.jetPtr] = nil end
	r.jetObject, r.jetPtr, r.jetRetry = nil, nil, nil
end

function proj.unseat(car)
	local x,y,z = mem.pos(car)
	if not x then return false end
	for seat = 0,8 do
		local ptr = mem.u32(car+mem.V_DRIVER+seat*4)
		if ptr ~= 0 then
			local h = mem.handleOf(mem.PED_POOL, mem.PED_SIZE, ptr)
			if not h or not call('doesCharExist',h) or mem.pedInCar(ptr)~=car then return false end
			call('warpCharFromCarToCoord',h,x,y,z+1)
			if mem.pedInCar(ptr)==car or mem.u32(car+mem.V_DRIVER+seat*4)~=0 then return false end
		end
	end
	return true
end

-- gone: the server already forgot the entity. immediate: skip deferred delete (death/reset).
-- A network formation can crowd the near plane while bodies are still
-- interpolating. GTA's temporary visibility list is shared with carried
-- items. Skip already clipped copies at the lens, without changing their
-- collision, health or position. Never take over car or mission visibility.
proj.eye={}
function proj.camera()
	local e=proj.eye
	local x,y,z=call('getActiveCameraCoordinates')
	local u,v,w=call('getActiveCameraPointAt')
	e.x=nil
	if not x or not u then return end
	u,v,w=u-x,v-y,w-z
	local n=math.sqrt(u*u+v*v+w*w)
	if n<0.001 then return end
	e.x,e.y,e.z,e.u,e.v,e.w=x,y,z,u/n,v/n,w/n
end

function proj.unclip(r)
	if not r.clipped then return end
	if not r.awaitCar and valid(r) then call('setCharVisible',r.handle,true) end
	r.clipped=nil
end

function proj.clip(r)
	if r.scriptHidden then
		if not r.clipped or bit.band(mem.u8(r.ptr+mem.E_FLAGS),0x80)~=0 then
			call('setCharVisible',r.handle,false)
			r.clipped=true
		end
		return
	end
	local e=proj.eye
	if e.x and not r.awaitCar and not r.inCar and not r.seatBusy and not r.carAct and not r.deadDone then
		local x,y,z=mem.pos(r.ptr)
		local dx,dy,dz=x-e.x,y-e.y,z-e.z
		if dx*dx+dy*dy<1.6*1.6 and math.abs(dz)<1.9 and dx*e.u+dy*e.v+(dz+0.35)*e.w<0.42 then
			if not r.clipped then call('setCharVisible',r.handle,false); r.clipped=true end
			return
		end
	end
	proj.unclip(r)
end

local function dropLocal(r, gone, immediate)
	proj.unclip(r)
	proj.dropJet(r)
	if r.loan and gone and W.live and valid(r) then
		rides.returnCar(r)
		-- The garage still references this body after its network ID goes away.
		r.adopted=true
		W.restoredCars[r.handle]=r.garageSlot
	end
	if r.adopted then
		if r.ptr and valid(r) then
			if r.heldPose then proj.releasePose(r,r.ptr) end
			pcall(giveBack,r)
			if r.nativeAI and r.kind==P.PED then
				-- The new owner retired this actor during our pause. The last
				-- unreliable snapshot may still contain its full pre-pause HP.
				call('setCharDropsWeaponsWhenDead',r.handle,false)
				mem.wf32(r.ptr+mem.P_ARMOUR,0)
				if mem.f32(r.ptr+mem.P_HEALTH)>0 then call('setCharHealth',r.handle,0) end
			end
		end
		r.nativeAI=nil
		if r.id and not gone then net:sendReliable(P.DEL, P.writer(8):u8(1):u32(r.id):string()) end
		if r.ptr then
			-- A different body may already occupy this pool slot. Clearing
			-- its marker makes the next scan announce our own network copy.
			if copyPtr[r.ptr]==r then copyPtr[r.ptr]=nil end
			if byPtr[r.ptr] == r then byPtr[r.ptr] = nil end
		end
		r.adopted = nil
		r.handle, r.ptr, r.made, r.deadDone, r.held, r.given, r.carry, r.animA, r.animB = nil
		r.engine, r.lights, r.siren, r.c1, r.c2, r.pj, r.hpSet, r.stuckTo = nil
		return
	end
	if r.blip then
		group.clearBlip(r.blip)
		r.blip = nil
	end
	r.blipCol = nil
	local deferred = false
	if r.handle then
		if r.kind == P.PED then
			if valid(r) then
				if proj.a3d and proj.a3d.setAimPitch then
					pcall(proj.a3d.setAimPitch, r.ptr, 0, 0)
				end
				pcall(seats.endDriveBy, r.ptr)
				-- Detach seated copy peds BEFORE hiding/deleting so GTA SA never pops
				-- an untracked phantom copy out standing beside the vehicle.
				if mem.pedInCar(r.ptr) ~= 0 then
					call('warpCharFromCarToCoord', r.handle, 0.0, 0.0, -50.0)
				end
				if not immediate and hasBackpackThread(r.handle) then
					-- Let ped_bkp finish 0E2F (DELETE_RENDER_OBJECT) + 004E while the
					-- ped still exists so CLEO+ never double-frees the render object.
					pcall(dropBackpack, r.handle, false)
					call('setCharVisible', r.handle, false)
					call('setCharCollision', r.handle, false)
					call('freezeCharPosition', r.handle, true)
					mem.setPos(r.ptr, 0.0, 0.0, -50.0)
					mem.syncRW(r.ptr)
					local d = {handle = r.handle, ptr = r.ptr, at = clock() + 150}
					copyPtr[r.ptr] = d
					pendingDel[#pendingDel + 1] = d
					deferred = true
				else
					pcall(dropBackpack, r.handle, true)
					call('clearCharTasksImmediately', r.handle)
					call('deleteChar', r.handle)
				end
			end
		elseif r.kind == P.VEH then
			if valid(r) then
				if proj.unseat(r.ptr) then call('deleteCar', r.handle)
				else call('markCarAsNoLongerNeeded',r.handle) end
			end
		elseif r.kind == P.OBJECT then
			if valid(r) then call('deleteObject', r.handle) end
		elseif r.kind == P.PICKUP and not r.twin then
			call('removePickup', r.handle)
		end
	end
	if r.ptr then
		if not deferred and copyPtr[r.ptr]==r then copyPtr[r.ptr] = nil end
		if byPtr[r.ptr] == r then byPtr[r.ptr] = nil end
	end
	r.handle, r.ptr, r.made, r.deadDone, r.held, r.given, r.carry, r.animA, r.animB, r.twin = nil
	r.pauseShield=nil
	r.carAct,r.seatWait,r.exitTryAt,r.unseat,r.remoteDoors,r.doorTasks,r.shownDoors,r.heldPose=nil,nil,nil,nil,nil,nil,nil,nil
	r.realMaxHp, r.hadDmg, r.trailerId, r.wheels, r.exploded, r.inCar, r.duck, r.jetpack = nil
	r.engine, r.lights, r.siren, r.c1, r.c2, r.pj, r.hpSet, r.stuckTo = nil
end

local function pushSample(r, t, blob, now)
	local dec = decoders[r.kind]
	local d = dec and dec(blob)
	if not d then return end
	if d.x ~= d.x or d.y ~= d.y or d.z ~= d.z
		or math.abs(d.x) > 30000 or math.abs(d.y) > 30000 or math.abs(d.z) > 30000 then
		return
	end
	t = motion.unwrap(t,now or W.serverNow())
	d.t = t
	local ss = r.samples
	local n = #ss
	if n > 0 and t <= ss[n].t then
		if t == ss[n].t then return end
		local i = n
		while i > 0 and ss[i].t > t do i = i - 1 end
		if i == 0 or ss[i].t == t then return end
		table.insert(ss, i + 1, d)
	else
		if n>0 and t-ss[n].t>650 and proj.mode=='crazy' and r.kind==P.VEH and r.model==425
			and r.made and r.track and not r.airPath and valid(r) and d.hp>250 and ss[n].area==d.area then
			local pilot=byPtr[mem.u32(r.ptr+mem.V_DRIVER)]
			if pilot and pilot.spawn and pilot.spawn:byte(1)==27 then
				motion.rejoinFlight(r,now or W.serverNow())
			end
		end
		if n>0 and (t-ss[n].t>1600 or d.area~=ss[n].area
			or (d.x-ss[n].x)^2+(d.y-ss[n].y)^2+(d.z-ss[n].z)^2>1600) then
			local prev = ss[n]
			local bridge = t-prev.t>1600 and d.area==prev.area and d.car==prev.car
				and d.to==prev.to and d.seat==prev.seat and not (d.dead or prev.dead)
			local passenger=false
			if bridge and r.kind==P.VEH and r.track and r.made and r.ptr and
				((d.x-prev.x)^2+(d.y-prev.y)^2+(d.z-prev.z)^2>=900 or math.abs(d.z-prev.z)>=6) then
				local pp=mem.playerPed()
				passenger=pp~=0 and mem.pedInCar(pp)==r.ptr
			end
			for k = n, 1, -1 do ss[k] = nil end
			n = 0
			motion.clear(r,bridge and (passenger or math.abs(d.z-prev.z)<6),passenger)
		end
		if now then
			motion.arrival(r,d,ss[n],now)
			if d.straight and d.straight>=2 then
				local me=mine[0]
				d.openRun=me and me.lx and (d.x-me.lx)^2+(d.y-me.ly)^2>25 and not nearRemote(d.x,d.y,5)
			end
		end
		if r.ordinary then r.lastMovement=now and blob or nil end
		ss[n + 1] = d
	end
	while #ss > 24 or (#ss>3 and ss[2].t < ss[#ss].t-700) do table.remove(ss, 1) end
	local latest = ss[#ss]
	r.lx, r.ly, r.lz = latest.x, latest.y, latest.z
	stats.recv = stats.recv + 1
end

function W.onNew(rd)
	local id, owner, kind, model = rd:u32(), rd:u16(), rd:u8(), rd:u16()
	local spawn, state, at = rd:blob(), rd:blob(), rd:u32()
	if rd.bad then return end
	local r = ents[id]
	if r and r.mine then
		if owner==myId or r.key==0 or not deadAt then return end
		-- This actor changed hands during death. The native script owns
		-- the old handle until the restart, so leave it alone.
		mine[r.key]=nil
		if r.ptr and byPtr[r.ptr]==r then byPtr[r.ptr]=nil end
		ents[id],r=nil,nil
	end
	if r and (r.kind ~= kind or r.model ~= model) then
		dropLocal(r)
		r = nil
	end
	-- The same entity re-announced, e.g. a car handed to a new driver or tuned:
	-- keep it, applying backpack or vehicle mod changes in place.
	if r and r.made and r.spawn ~= spawn and valid(r) then
		if kind == P.PED and #spawn >= 4 then
			local bm = spawn:byte(3) + spawn:byte(4) * 256
			local old = r.spawn and #r.spawn >= 4 and (r.spawn:byte(3) + r.spawn:byte(4) * 256) or 0
			if bm > 0 and bm ~= old then
				giveBackpack(r.handle, bm)
			elseif bm == 0 and old > 0 then
				dropBackpack(r.handle)
			end
			local sp = #spawn >= 5 and spawn:byte(5) or 0
			if sp > 0 and spec.COLS[sp] and r.blipCol ~= spec.COLS[sp] then
				r.blipCol = spec.COLS[sp]
				r.blipSize = 2
			end
		elseif kind == P.VEH and #spawn >= 3 then
			local rd2 = P.reader(spawn)
			rd2:u8(); rd2:u8()
			local nmods = rd2:u8()
			for _ = 1, math.min(nmods, 15) do
				local m = rd2:u16()
				if not rd2.bad and m >= 1000 and m <= 1193 then
					if truthy(call('hasVehicleModLoaded', m)) then
						call('addVehicleMod', r.handle, m)
					else
						call('requestVehicleMod', m)
					end
				end
			end
			if not rd2.bad and rd2:left() >= 1 then
				local pj = rd2:u8()
				if not rd2.bad and pj <= 3 and pj ~= r.pj then
					call('giveVehiclePaintjob', r.handle, pj)
					r.pj = pj
				end
			end
		end
	end
	if not r then
		r = {id = id, kind = kind, samples = {}, copy = true}
		ents[id] = r
	end
	r.owner, r.model, r.spawn = owner, model, spawn
	pushSample(r, at, state)
	if kind==P.PED and id>=P.FIRST_WORLD_ID then
		local now=W.serverNow()
		local ahead=motion.afterSpawn(r,now)
		if ahead then pushSample(r,ahead.t,ahead.blob,now) end
	end
	if kind==P.VEH and not rd.bad and rd:left()>0 then motion.rideRoute(r,rd) end
end

function W.onSync(rd)
	local t = rd:u32()
	local n = rd:u8()
	local now = W.serverNow()
	for _ = 1, n do
		local id, age, blob = rd:u32(), rd:u16(), rd:blob()
		if rd.bad then return end
		local r = ents[id]
		if r and r.copy then
			pushSample(r, t - age, blob, now)
			if n==1 and r.kind==P.VEH and rd:left()>0 then motion.rideRoute(r,rd) end
		elseif not r then
			motion.beforeSpawn(id,t-age,blob,now)
		end
	end
end

function W.onDel(rd)
	local n = rd:u8()
	local now = W.serverNow()
	for _ = 1, n do
		local id = rd:u32()
		if rd.bad then return end
		local r = ents[id]
		if r then
			if not W.live and not (W.arenaLife() and deadAt) then
				r.handle, r.ptr, r.made, r.blip = nil
			end
			if r.copy then
				if r.ordinary then motion.leaveStream(r,now) end
				if r.kind == P.VEH then
					for _, p in pairs(ents) do
						if p.copy and p.kind == P.PED and p.inCar and p.samples and #p.samples > 0 then
							local last = p.samples[#p.samples]
							if last.car == id then p.inCar = nil end
						end
					end
				end
				dropLocal(r, true)
			elseif r.mine and r.pilot and r.guard then
				-- The squad left the server while we were looking after it.
				mine[r.key]=nil
				if r.ptr then byPtr[r.ptr]=nil end
				dropLocal(r,true)
			elseif r.mine then
				r.id = nil
			end
			ents[id] = nil
		end
	end
end

-- Something another game made is ours from now on: the server gave us
-- the entity our own entity was the twin of.
function W.onTwin(rd)
	local key, id = rd:u32(), rd:u32()
	if rd.bad then return end
	local r = mine[key]
	local c = ents[id]
	if c and c.twinKey == key and c.adopted then return end
	if not r or not r.ptr or key == 0 or not valid(r) or (r.id and r.id ~= id) then
		net:sendReliable(P.DEL, P.writer(8):u8(1):u32(id):string())
		return
	end
	mine[key] = nil
	local samples, owner, spawn = {}, nil, r.spawn
	if c and c ~= r and c.copy then
		samples, owner, spawn = c.samples or {}, c.owner, c.spawn or spawn
		dropLocal(c, true)
	end
	r.pending, r.mine, r.idleSince = nil, nil, nil
	r.id, r.copy, r.made, r.adopted, r.twinKey = id, true, true, true, key
	r.owner, r.samples, r.spawn = owner, samples, spawn
	ents[id] = r
	adopt(r)
	if r.kind==P.VEH then rides.borrow(r) end
end

-- 81.9e: main thread's idle WAIT continuation, continuation after CREATE_CHAR,
-- spawned flag, model, manual spawn request. Never borrow another slot's AI.
spec.resume = {
	{0x20846e,0x208ce3,0xd224,0x210,0xd794},
	{0x1fe989,0x1ff258,0xdb14,0x214,0xdb04},
	{0x211cc1,0x21258e,0xdb44,0x21c,0xdb30},
	{0x219960,0x21a3a0,0xdb28,0x218,0xd8b0},
}

function spec.available(base, kind)
	local d = spec.resume[kind]
	if not d or base == 0 or mem.u32(base+d[1]-4) ~= 0x00040001
		or mem.u32(base+d[2]) ~= 0x000400d6 or mem.u16(base+d[2]-24) ~= 0x9a
		or mem.u16(base+d[2]-6) ~= spec.ARRAYS[kind]
		or mem.i32(base+d[3]) ~= 0 or mem.i32(base+d[5]) ~= 0
		or mem.i32(base+0xcdd8+kind*4) ~= 1 or mem.i32(base+0xc300) ~= 23
		or mem.i32(base+0xc470) ~= 0 or mem.i32(base+0xd718) ~= 0
		or mem.i32(base+0xc2b0) ~= 0 then return false end
	local h = mem.i32(base+spec.ARRAYS[kind])
	return h <= 0 or not mem.fromHandle(mem.PED_POOL,mem.PED_SIZE,h)
end

function W.specialSlots(want)
	local base = mem.scmBase()
	if base == 0 or not W.live or mem.playerPed()==0 then
		if want then return nil end
		return 0
	end
	local mask = 0
	local s,n = mem.u32(mem.ACTIVE_SCRIPTS),0
	while s ~= 0 and n < 4000 do
		local ip = mem.u32(s+20)-base
		local kind = spec.idle[ip]
		if kind and mem.i32(s+0x9c)==0 and mem.u16(s+0x38)==0 and spec.available(base,kind) then
			if want == kind then return s end
			mask = bit.bor(mask, bit.lshift(1,kind-1))
		end
		s,n = mem.u32(s),n+1
	end
	if want then return nil end
	return mask
end

spec.idle = {}
for kind,d in ipairs(spec.resume) do spec.idle[d[1]] = kind end

function spec.attach(r,kind,sc,last)
	local base,d = mem.scmBase(),spec.resume[kind]
	local x,y,z = mem.pos(r.ptr)
	mem.wi32(sc+0x40,r.model)
	mem.wf32(sc+0x44,x)
	mem.wf32(sc+0x48,y)
	mem.wf32(sc+0x4c,z)
	mem.wi32(sc+0xb8,0)
	mem.wi32(base+spec.ARRAYS[kind],r.handle)
	mem.wi32(base+d[3],1)
	spec.map[r.handle] = kind
	r.resumeHp,r.resumeThread,r.resumeKind = last.hp,sc,kind
	mem.w32(sc+20,base+d[2])
end

function proj.survivorAI(r,now)
	if not r.threat or now<(r.threatCheck or 0) then return end
	r.threatCheck=now+350
	local selfTarget=r.threat==myId
	local target=ents[r.threat]
	local p=players[r.threat]
	local ptr=selfTarget and mem.playerPed() or (target and target.made and valid(target) and target.ptr)
	local _,current=mem.killTask(r.ptr)
	if now>=r.threatUntil or (not selfTarget and (not p or p.paused)) or isCoopWaveMode()
		or (ptr and ptr~=0 and mem.f32(ptr+mem.P_HEALTH)<=0) then
		if current==r.threatPtr or current==0 then
			call('clearCharTasks',r.handle)
			call('taskWanderStandard',r.handle)
		end
		r.threat,r.threatPtr=nil,nil
	elseif ptr and ptr~=0 and mem.u8(ptr+mem.E_AREA)==mem.u8(r.ptr+mem.E_AREA)
		and current==0 and mem.pedInCar(r.ptr)==0 then
		local x,y,z=mem.pos(ptr)
		local a,b,c=mem.pos(r.ptr)
		if x and a and (x-a)^2+(y-b)^2+(z-c)^2<70*70 then
			r.threatPtr=ptr
			call('taskKillCharOnFoot',r.handle,selfTarget and PLAYER_PED or target.handle)
		end
	end
end

-- A rendered copy can have dummy ammunition. Never lend it to a combat
-- task or put it back into the real inventory of an original companion.
function proj.combatAmmo(r,s)
	if not s or not s.w or s.w==0 or not s.ammo then return end
	local slot=weapons.slot(s.w)
	if not slot or slot<0 or slot>12 then return end
	local p=r.ptr+mem.P_WEAPONS+slot*mem.WEAPON_SIZE
	if mem.i32(p)~=s.w or mem.u32(p+12)>65535 then return end
	mem.w32(p+12,s.ammo)
	if mem.u32(p+8)>s.ammo then mem.w32(p+8,s.ammo) end
end

-- Vehicles move to whoever drives them; anything with twins goes to one of
-- them when its owner lets go.
proj.aircraft = require 'zamp.aircraft'

function W.onOwner(rd,flightID,flightOwner)
	local id, owner
	if flightID then id,owner=flightID,flightOwner else id,owner=rd:u32(),rd:u16() end
	local r = ents[id]
	local transfer = not flightID and rd:left() > 0 and rd:u8() or 0
	local pilot, returning = transfer==3, transfer==4
	local handoff = transfer==1 or pilot or returning
	local carState = transfer == 2 and rd:blob() or nil
	local resume = owner == myId and handoff
	local sp = handoff and rd:left()>0 and rd:u8() or 0
	local pt = handoff and rd:left()>0 and rd:u8() or 23
	if transfer==1 and pt==26 and r and r.spawn and r.spawn:byte(1)==26 and r.spawn:byte(6)==1 then
		r.spawn=r.spawn:sub(1,5)..string.char(2)
	end
	local threat, threatMs
	if transfer==1 and pt==26 and rd:left()>=4 then threat,threatMs=rd:u16(),rd:u16() end
	local pose
	if pilot or returning then pose=decodePed(rd:blob()) end
	local transferHp,transferAr
	if resume and rd:left()>=3 then transferHp,transferAr=rd:u16(),rd:u8() end
	local sc = resume and not pilot and not returning and sp>0 and W.live and W.specialSlots(sp)
	-- A temporary peer must not start a second native mission thread. Only
	-- the game with the original handle may resume it from the final pose.
	local badPose=(pilot or returning) and (rd.bad or not pose or pose.dead or pose.hp<=0 or pose.car~=0
		or not (math.abs(pose.x)<=30000 and math.abs(pose.y)<=30000 and math.abs(pose.z)<=30000)
		or not r or (returning and not (r.adopted and r.nativeAI)) or (pilot and r.adopted))
	local refused = resume and (badPose or not r or not r.copy or not W.live
		or (deadAt and not (returning and W.arenaLife())) or not r.made or not valid(r)
		or (not pose and (not r.samples or not r.samples[1] or r.samples[#r.samples].dead)) or r.inCar
		or r.kind ~= P.PED or not r.spawn or r.spawn:byte(1) ~= pt or r.spawn:byte(5) ~= sp
		or (pt~=23 and (sp~=0 or r.spawn:byte(6)~=(pt==26 and transfer==1 and 2 or 1) or (r.adopted and not returning) or mem.pedInCar(r.ptr)~=0
			or (pt~=26 and pt~=25 and pt~=27 and pt~=28 and pt~=29)))
		or (sp>0 and not pose and (not sc or r.adopted or r.model~=mem.i32(mem.scmBase()+spec.resume[sp][4])
			or mem.u8(r.ptr+mem.E_AREA)~=mem.u8(mem.playerPed()+mem.E_AREA))))
	if refused then
		-- The copy may have streamed out between selection and delivery.
		net:sendReliable(P.DEL,P.writer(5):u8(1):u32(id):string())
		if r and r.copy then
			if W.live then dropLocal(r,true) end
			ents[id] = nil
		end
		return
	end
	if not r then return end
	if r.owner ~= owner then r.pin,r.prey=nil,nil; motion.clear(r) end
	if not W.live then
		r.owner = owner
		return
	end
	if owner == myId and r.copy then
		proj.dropJet(r)
		if r.blip then group.clearBlip(r.blip); r.blip = nil end
		r.blipCol = nil
		if pt==23 and r.kind == P.PED and r.handle and valid(r) then
			pcall(dropBackpack, r.handle, false)
		end
		local last = pose or (r.samples and r.samples[#r.samples])
		if pose then
			r.samples={pose}
			r.shotW,r.shotAmmo,r.shotNext=nil,nil,nil
		end
		local hadClaim = r.claimKey ~= nil
		if last and transferHp then last.hp,last.ar=transferHp,transferAr end
		if r.heldPose and r.ptr and valid(r) then proj.releasePose(r,r.ptr) end
		if carState and not rd.bad and r.kind == P.VEH and valid(r) then
			local car = decodeVeh(carState)
			-- A new driver already has local control. A passenger may be
			-- resuming after minutes without a single movement sample.
			if car and (not hadClaim or car.hp <= 0) and math.abs(car.x) <= 30000
				and math.abs(car.y) <= 30000 and math.abs(car.z) <= 30000 then
				r.hpSet,r.fuel,r.fuelHold = nil,nil,nil
				pcall(W.applyRide,r,car,car,1,0)
			end
		end
		proj.unclip(r)
		r.copy, r.mine, r.owner, r.claiming = nil, true, myId, nil
		if r.loan then rides.returnCar(r) end
		local adopted, scripted = r.adopted, r.nativeAI
		r.nativeAI=nil
		if adopted then
			r.key = r.twinKey
			if r.ptr and valid(r) then giveBack(r) end
		else
			r.key = r.claimKey or (r.kind * KIND + (r.handle or 0))
		end
		r.claimKey, r.last, r.hpSet = nil, nil, nil
		r.sentAt, r.samples, r.deadDone, r.seen = 0, nil, nil, scanTick
		r.hadDmg, r.extAt, r.trailerId, r.wheels, r.wheelsHold, r.exploded, r.engine, r.lights, r.siren, r.c1, r.c2, r.pj = nil
		motion.clear(r)
		mine[r.key] = r
		if not flightID and (returning or not adopted and not hadClaim) and r.key and r.key ~= 0 then
			-- Sync our real local key to the server so future re-announces never duplicate.
			net:sendReliable(P.CLAIM, P.writer(8):u32(id):u32(r.key):string())
		end
		if r.ptr then
			if copyPtr[r.ptr]==r then copyPtr[r.ptr]=nil end
			byPtr[r.ptr] = r
			mem.physFlag(r.ptr, mem.PF_DONT_APPLY_SPEED, false)
			if r.kind == P.PED and valid(r) then
				if not adopted then
					mem.wf32(r.ptr + mem.P_MAXHP, r.realMaxHp or 100)
					call('setCharSuffersCriticalHits', r.handle, true)
					call('setCharCantBeDraggedOut', r.handle, false)
					call('setCharStayInCarWhenJacked', r.handle, false)
					call('setCharKeepTask', r.handle, false)
				end
				r.realMaxHp = nil
				if pose then
					if pilot and pt~=23 then weapons.dress(r,r.handle,r.ptr,pose.w,pose.ammo,pose.gear) end
					if pt~=23 then proj.combatAmmo(r,pose) end
					mem.setPos(r.ptr,pose.x,pose.y,pose.z)
					mem.setHeadingMatrix(r.ptr,pose.h)
					mem.setVel(r.ptr,pose.vx,pose.vy,pose.vz)
					mem.syncRW(r.ptr)
					r.pilot=pilot or nil
				end
				if last then
					mem.wf32(r.ptr + mem.P_HEALTH, math.max(1, last.hp or 100))
					mem.wf32(r.ptr + mem.P_ARMOUR, last.ar or 0)
				end
				call('setCharOnlyDamagedByPlayer', r.handle, false)
				call('setCharProofs', r.handle, false, false, false, false, false)
				if resume then
					call('clearCharTasksImmediately', r.handle)
					call('setCharKeepTask', r.handle, true)
					if pt==23 and not scripted and (pilot or sp==0) then proj.zombieCombat(r,last) end
					if scripted then
						-- A second handoff can return an actor to its own game.
						-- Its script, not the inherited actor timer, owns deletion.
						if pt~=23 then
							local dm=mem.i32(mem.scmBase()+0xBC58) -- DEC_PEOPLE
							if dm>0 then call('setCharDecisionMaker',r.handle,dm) end
							call('setCharCantBeDraggedOut',r.handle,false)
							call('setCharStayInCarWhenJacked',r.handle,false)
						end
						if pt~=26 and not (pt==23 and (returning or mem.infected(mem.scmBase()))) then call('taskKillCharOnFoot',r.handle,PLAYER_PED) end
					elseif sc then
						spec.attach(r,sp,sc,last)
					else
						if pt==26 and pilot then
							-- Defend the spot without recruiting the actor into our group.
							r.guard={pose.x,pose.y,pose.z}
							call('setCharRelationship',r.handle,0,0)
							call('setCharRelationship',r.handle,0,26)
							call('setCharRelationship',r.handle,0,28)
						elseif pt==26 then
							-- The new simulation peer is not the survivor's leader.
							call('taskWanderStandard',r.handle)
							if threat and threat>0 then
								r.threat=threat
								r.threatUntil=clock()+math.min(60000,threatMs)
							end
						else
							if pt~=23 then r.aggressor=true end
							if pt==23 and (pilot and sp==0 or mem.infected(mem.scmBase())) then
								-- The temporary simulator is not automatically the
								-- victim. The normal hearing/target radius still applies.
								call('taskWanderStandard',r.handle)
							else
								call('taskKillCharOnFoot', r.handle, PLAYER_PED)
							end
						end
						r.inherited = true
						if not r.guard or W.arenaLife() then
							r.waveSlot = proj.versus and 54672 or proj.mode == 'crazy' and 54660 or ((proj.mode or ''):match('^hold') and 54288 or nil)
						end
						if r.waveSlot then r.wave = mem.i32(mem.scmBase()+r.waveSlot) end
					end
				end
				if not resume and mem.u32(r.ptr + mem.P_TYPE) == 26 then
					call('clearCharTasks', r.handle)
					call('setCharRelationship', r.handle, 0, 0)
					call('setCharRelationship', r.handle, 0, 26)
					call('setCharRelationship', r.handle, 0, 28)
				end
			end
		end
		if not flightID and not adopted and r.handle then
			if r.kind == P.VEH then call('markCarAsNoLongerNeeded', r.handle)
			elseif r.kind == P.PED and not resume then call('markCharAsNoLongerNeeded', r.handle) end
		end
		log((r.kind == P.VEH and 'машина ' or 'сущность ') .. id .. ' теперь моя')
	elseif owner ~= myId and r.mine then
		mine[r.key] = nil
		local inherited = r.inherited
		r.pilot,r.guard=nil,nil
		r.inherited,r.waveSlot,r.wave,r.retireAt,r.pace = nil,nil,nil,nil,nil
		r.resumeKind,r.resumeThread,r.resumeHp = nil,nil,nil
		-- A running ZOMBSYS thread can resume inside its animation check
		-- (0611) after a wait. Its original handle stays valid until the
		-- thread itself retires it. Only camp twins are given back alive.
		r.nativeAI=handoff and r.kind==P.PED and not inherited
		if flightID then r.anchor=0 end
		local anchored = r.nativeAI or r.anchor and r.anchor ~= 0
		r.mine, r.copy, r.owner, r.claiming, r.samples = nil, true, owner, nil, {}
		r.hadDmg, r.extAt = nil, nil
		r.made = true
		-- Seed the buffer with our last known state so the vehicle does not
		-- freeze while waiting for the new owner's first SYNC.
		if r.ptr and valid(r) then
			local b = blobOf(r)
			if b then pushSample(r, math.floor(W.serverNow())-1000, b) end
		end
		if anchored then
			r.adopted, r.twinKey = true, r.key
			if r.ptr then adopt(r) end
		end
		if r.ptr and valid(r) then
			copyPtr[r.ptr] = r
			mem.physFlag(r.ptr, mem.PF_DONT_APPLY_SPEED, true)
			if r.kind==P.PED and (not anchored or r.nativeAI) then
				if mem.pedInCar(r.ptr)==0 then call('clearCharTasksImmediately',r.handle) end
				proj.quiet(r.handle,r.ptr)
				mem.w32(r.ptr+mem.P_HIT_BY,0)
			end
			if r.kind == P.VEH and not flightID then
				local drv = mem.u32(r.ptr + mem.V_DRIVER)
				rides.borrow(r)
				if drv~=0 and drv==mem.playerPed() and rides.enabled then rides.release(r,0) end
				if drv ~= 0 and drv ~= mem.playerPed() and not copyPtr[drv] then
					local h = call('getCharPointerHandle', drv)
					if h then call('warpCharFromCarToCoord', h, r.lx or 0, (r.ly or 0) + 3, (r.lz or 0) + 1) end
				end
			end
		end
	else
		r.owner = owner
		r.hadDmg, r.extAt = nil, nil
		if r.claiming and owner ~= myId then
			r.claiming = nil
			if r.ptr and valid(r) then mem.physFlag(r.ptr, mem.PF_DONT_APPLY_SPEED, true) end
		end
	end
end

function W.onAir(rd)
	local car,driver,old,owner = rd:u32(),rd:u32(),rd:u16(),rd:u16()
	local at,cb,pb = rd:u32(),rd:blob(),rd:blob()
	if rd.bad or proj.mode~='crazy' or (myId~=old and myId~=owner) then return end
	local c,d,flight = ents[car],ents[driver],proj.aircraft
	if old==myId then
		if not W.live then return end
		local wreck=false
		if c and d and c.mine and d.mine then
			flight.release(c,d)
			-- A disconnected pilot can crash after the other game has
			-- taken over. GTA cannot restore a wreck by changing its HP.
			local authoritative=decodeVeh(cb)
			wreck=authoritative and authoritative.hp>250 and valid(c) and c.model==425
				and mem.f32(c.ptr+mem.V_HEALTH)<=250 and mem.playerPed()~=0 and mem.pedInCar(mem.playerPed())~=c.ptr
		end
		-- Change the pilot first. The helicopter must keep its driver.
		if d and d.mine then
			W.onOwner(nil,driver,owner)
			if wreck then dropLocal(d,true,true); d.samples={} end
			pushSample(d,at,pb)
		end
		if c and c.mine then
			W.onOwner(nil,car,owner)
			motion.rejoinFlight(c,W.serverNow(),wreck)
			if wreck then dropLocal(c,true,true); c.samples={} end
			pushSample(c,at,cb)
		end
		return
	end
	local v,p = decodeVeh(cb),decodePed(pb)
	local sc,addr
	if W.live and flight.pair(c,d,valid) and c.owner==old and v and v.hp>250 and p and p.hp>0
		and not p.dead and p.car==car and p.seat==0 and math.abs(v.x)<=30000 and math.abs(v.y)<=30000 and math.abs(v.z)<=30000 then
		sc,addr=flight.available()
	end
	if not sc then
		-- The round may have changed during delivery. Don't leave an
		-- unpiloted pair or overwrite an already running mission.
		net:sendReliable(P.DEL,P.writer(9):u8(2):u32(driver):u32(car):string())
		for _,id in ipairs({driver,car}) do
			local r=ents[id]
			if r and r.copy and r.owner==old then
				if W.live then dropLocal(r,true) end
				ents[id]=nil
			end
		end
		return
	end
	c.hpSet,c.airPending,c.airPath=nil,nil,nil
	-- Keep the metre or two the observer already predicted while the
	-- server was waiting for the old host. Resume the last real velocity.
	local x,y,z=mem.pos(c.ptr)
	if x and (x-v.x)^2+(y-v.y)^2+(z-v.z)^2<=25 then v.x,v.y,v.z=x,y,z end
	motion.clear(c)
	W.applyRide(c,v,v,1,0)
	W.onOwner(nil,driver,owner)
	W.onOwner(nil,car,owner)
	c.anchor,d.anchor,d.inCar=0,0,nil
	mem.wf32(d.ptr+mem.P_HEALTH,p.hp)
	flight.attach(sc,addr,c,d,call)
end

local MAX_EXTRAP = motion.extrap

local function lerp(a, b, k) return a + (b - a) * k end

local function lerpAngle(a, b, k)
	local d = (b - a + math.pi) % TWO_PI - math.pi
	return a + d * k
end

-- Other players become MISSION5, a type the Zombie Andreas squad respects.
-- Player types 0..3 are not allowed: the game treats those as CPlayerPed.
local REMOTE_PLAYER_TYPE = 28

local function pedTypeFor(r)
	if r.spawn and r.spawn:byte(2) == 1 then return REMOTE_PLAYER_TYPE end
	local t = r.spawn and r.spawn:byte(1) or 4
	if not t or t < 4 or t > 31 then t = 4 end
	return t
end

local function modelReady(model,r)
	if model and model>=0 and model<20000 and truthy(call('hasModelLoaded',model)) then return true end
	-- Pending streams or a missing optional model must not hold all six
	-- creation slots every frame and starve unrelated players and vehicles.
	if mem.available(model) then
		call('requestModel',model)
		if r then r.retryAt=clock()+65 end
	elseif r then
		r.retryAt=clock()+2500
	end
	return false
end

-- Without a decision maker a copy reacts like a farmer: hands up when aimed
-- at. Every decision-maker slot is taken by then, so a new one fails (-1);
-- Zombie Andreas keeps an empty one (type 0) in $48224.
local EMPTY_DM = 48224

function proj.quiet(h, ptr)
	local dm = mem.i32(mem.scmBase() + EMPTY_DM)
	if dm > 0 then call('setCharDecisionMaker', h, dm) end
	call('setCharSuffersCriticalHits', h, false)
	call('setCharDropsWeaponsWhenDead', h, false)
	call('setCharCantBeDraggedOut', h, true)
	call('setCharStayInCarWhenJacked', h, true)
	call('setCharKeepTask', h, true)
	mem.wf32(ptr + mem.P_MAXHP, BASE_HP)
	mem.wf32(ptr + mem.P_HEALTH, BASE_HP)
	mem.wf32(ptr + mem.P_ARMOUR, 0)
	mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, true)
end

-- An anim group is usable once its IFP block is resident and its
-- associations exist. A ped whose motion group is missing crashes the game
-- in CAnimManager::BlendAnimation on its next task update, so load the block
-- now, synchronously, before anything uses it.
-- A group whose block this game never loaded (another player's muscular or
-- fat body moves) does not exist yet: no block, no associations. The game
-- creates it when that block loads; the block's name is in its definition,
-- CAnimManager::ms_aAnimAssocDefinitions (0x30 each: group name, block name).
local ANIM_DEFS, ANIM_DEF_SIZE, ANIM_DEF_N = 0x8AA5A8, 0x30, 118
local groupFailedAt = {}

local function groupBlockName(g, entry)
	local blk = mem.u32(entry)
	if blk ~= 0 then return ffi.string(ffi.cast('const char*', blk), 15):match('^[^%z]*') end
	if g >= ANIM_DEF_N then return nil end
	return ffi.string(ffi.cast('const char*', ANIM_DEFS + g * ANIM_DEF_SIZE + 16), 15):match('^[^%z]*')
end

local function groupLoaded(entry)
	local blk = mem.u32(entry)
	return blk ~= 0 and mem.u8(blk + 0x10) ~= 0 and mem.u32(entry + 4) ~= 0
end

local function groupReady(g)
	local groups = mem.u32(mem.ANIM_GROUPS)
	if groups == 0 or g < 0 or g >= 400 then return false end
	local entry = groups + g * 0x14
	if not groupLoaded(entry) then
		if groupFailedAt[g] and clock() - groupFailedAt[g] < 1000 then return false end
		local name = groupBlockName(g, entry)
		if not name or name == '' then return false end
		groupFailedAt[g] = clock()
		call('requestAnimation', name)
		return false
	end
	return true
end

local function makeCopy(r, s)
	if r.kind == P.PED then
		-- Player positions are global, vehicles are streamed by proximity.
		-- Wait for the matching car instead of creating a seated ped in the road.
		if not s.dead and s.seat<9 then
			local car=ents[s.car]
			if not car or car.kind~=P.VEH or not (car.made or car.mine) or not valid(car) then
				r.retryAt=clock()+100
				return
			end
		end
		if not modelReady(r.model,r) then return end
		r.awaitCar=nil
		local h = call('createChar', pedTypeFor(r), r.model, s.x, s.y, s.z - 1)
		local ptr = mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, h)
		if not ptr then
			if type(h) == 'number' then call('deleteChar', h) end
			r.retryAt = clock() + 2000
			return
		end
		if not groupReady(mem.i32(ptr + mem.P_MOTION)) then mem.wi32(ptr + mem.P_MOTION, 0) end
		motion.startPed(r)
		r.handle, r.ptr = h, ptr
		copyPtr[ptr], byPtr[ptr] = r, r
		proj.quiet(h, ptr)
		if s.light ~= nil then mem.wf32(ptr + mem.PH_LIGHT, s.light) end
		mem.setPos(ptr, s.x, s.y, s.z)
		mem.setHeadingMatrix(ptr, s.h or 0)
		mem.wf32(ptr + mem.P_ROT, s.h or 0)
		mem.wf32(ptr + mem.P_AIMROT, s.h or 0)
		mem.syncRW(ptr)
		if s.area ~= nil then
			call('setCharInterior', h, s.area)
			mem.w8(ptr + mem.E_AREA, s.area)
		end
		local bm = r.spawn and #r.spawn >= 4 and (r.spawn:byte(3) + r.spawn:byte(4) * 256) or 0
		if bm > 0 and not s.infected and mem.u32(ptr + 0x18) ~= 0 then giveBackpack(h, bm) end
		-- Give remote NPCs minimap-only dots via CRadar according to current mode:
		-- survival*/escape*: all NPCs; crazy/hold/versus/mutation/war*: special infected + squad only.
		if not (r.spawn and r.spawn:byte(2) == 1) then
			local sp = (r.spawn and #r.spawn >= 5) and r.spawn:byte(5) or 0
			local pt = pedTypeFor(r)
			local col, sz = proj.npcRadarStyle(pt, sp, r)
			if col then
				r.blipCol, r.blipSize = col, sz
				if (s.area or 0) == mem.u8(zh.CURR_AREA) then
					r.blip = group.setBlip(s.x, s.y, s.z, r.blipCol, r.blipSize, 2)
				end
			end
		end
	elseif r.kind == P.VEH then
		if not modelReady(r.model,r) then return end
		-- Don't let an orphan from a restart or /tp share a body with
		-- the arriving car. Keep active native slots and garage cars.
		local pp = mem.playerPed()
		local myCar = pp ~= 0 and mem.pedInCar(pp) or 0
		for _, mr in pairs(mine) do
			if mr.kind == P.VEH and not mr.garageSlot and mr.ptr and mr.ptr ~= myCar and mr.model == r.model
				and valid(mr) and mem.u32(mr.ptr + mem.V_DRIVER) == 0 then
				local mx, my, mz = mem.pos(mr.ptr)
				local occupied = false
				for seat=0,7 do
					if mem.u32(mr.ptr+mem.V_PASSENGERS+seat*4)~=0 then occupied=true;break end
				end
				if not occupied and mx and (mx - s.x)^2 + (my - s.y)^2 + (mz - s.z)^2 < 2.5 * 2.5 then
					-- The other car's NEW can arrive before our TWIN. Deleting
					-- this handle would cause PARK_C to generate yet another car.
					if mr.pending then
						r.retryAt = clock() + 50
						return
					end
					if (mr.anchor or 0) > 1 then break end
					call('deleteCar', mr.handle)
					W.queueDel(mr)
					break
				end
			end
		end
		-- The game generates a random registration for each createCar.
		-- Assign the sender's plate just before creation on this client.
		local c3,c4
		if r.spawn and #r.spawn>=9 then
			local n=r.spawn:byte(3)
			local pos=9+2*n
			if n<=15 and pos<=#r.spawn then
				local e1,e2=r.spawn:byte(pos-4,pos-3)
				call('setCarModelComponents',r.model,e1<6 and e1 or -1,e2<6 and e2 or -1)
				c3,c4=r.spawn:byte(pos-2,pos-1)
				local len=r.spawn:byte(pos)
				local plate=r.spawn:sub(pos+1)
				if len==#plate and len<=8 and plate:match('^[%w_ %-]+$') then
					call('customPlateForNextCar',r.model,plate)
				end
			end
		end
		local h = call('createCar', r.model, s.x, s.y, s.z)
		local ptr = mem.fromHandle(mem.VEH_POOL, mem.VEH_SIZE, h)
		if not ptr then
			if type(h) == 'number' then call('deleteCar', h) end
			r.retryAt = clock() + 2000
			return
		end
		r.handle, r.ptr = h, ptr
		copyPtr[ptr], byPtr[ptr] = r, r
		mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, true)
		if s.light ~= nil then mem.wf32(ptr + mem.PH_LIGHT, s.light) end
		mem.setBasis(ptr, s.rx, s.ry, s.rz, s.fx, s.fy, s.fz)
		mem.setPos(ptr, s.x, s.y, s.z)
		mem.setVel(ptr, s.vx, s.vy, s.vz)
		mem.setTurn(ptr, s.tx, s.ty, s.tz)
		mem.syncRW(ptr)
		if s.area ~= nil then
			call('setVehicleInterior', h, s.area)
			mem.w8(ptr + mem.E_AREA, s.area)
		end
		if r.spawn and #r.spawn >= 3 then
			local rd = P.reader(r.spawn)
			rd:u8(); rd:u8()
			local nmods = rd:u8()
			for _ = 1, math.min(nmods, 15) do
				local m = rd:u16()
				if not rd.bad and m >= 1000 and m <= 1193 then
					if truthy(call('hasVehicleModLoaded', m)) then
						call('addVehicleMod', h, m)
					else
						call('requestVehicleMod', m)
					end
				end
			end
			if not rd.bad and rd:left() >= 1 then
				local pj = rd:u8()
				if not rd.bad and pj <= 3 and pj ~= r.pj then
					call('giveVehiclePaintjob', h, pj)
					r.pj = pj
				end
			end
		end
		if c3 then mem.w8(ptr+mem.V_COLOR+2,c3); mem.w8(ptr+mem.V_COLOR+3,c4) end
		mem.wf32(ptr + mem.V_HEALTH, s.hp)
		r.hpSet = s.hp
		if r.model == 425 or r.model == 520 then call('requestModel', 345) end
	elseif r.kind == P.PICKUP then
		local twin = findTwin(s.x, s.y, s.z, r.model, true)
		if twin then
			r.twin, r.ptr, r.twinPeer = true, twin, copyPtr[twin]
		else
			local rd = P.reader(r.spawn or '')
			local typ, ammo = rd:u8(), rd:u32()
			local h
			if typ == 8 or typ == 19 then
				h = call('createMoneyPickup', s.x, s.y, s.z, math.max(1, ammo), false)
			else
				if not modelReady(r.model,r) then return end
				if ammo > 0 then
					h = call('createPickupWithAmmo', r.model, 3, ammo, s.x, s.y, s.z)
				else
					h = call('createPickup', r.model, 3, s.x, s.y, s.z)
				end
			end
			if type(h) ~= 'number' or h < 0 then
				r.retryAt = clock() + 3000
				return
			end
			r.handle = h
			r.ptr = mem.PICKUPS + (h % 65536) * mem.PICKUP_SIZE
			copyPtr[r.ptr] = r
		end
	else
		if not modelReady(r.model,r) then return end
		local h = call('createObject', r.model, s.x, s.y, s.z)
		local ptr = mem.fromHandle(mem.OBJ_POOL, mem.OBJ_SIZE, h)
		if not ptr then
			if type(h) == 'number' then call('deleteObject', h) end
			r.retryAt = clock() + 2000
			return
		end
		r.handle, r.ptr = h, ptr
		copyPtr[ptr], byPtr[ptr] = r, r
		mem.setBasis(ptr, s.rx, s.ry, s.rz, s.fx, s.fy, s.fz)
		mem.setPos(ptr, s.x, s.y, s.z)
		mem.syncRW(ptr)
		proj.objectFlags(ptr,h,s)
		if s.area ~= nil then mem.w8(ptr + mem.E_AREA, s.area) end
	end
	r.made = true
end

local function alive(r)
	if r.twin then
		local s=r.samples[#r.samples]
		return s and pickupLive(r.ptr) and mem.i16(r.ptr+0x18)==r.model and proj.samePickup(s.x,s.y,s.z,pickupPos(r.ptr))
	end
	if not r.handle then return false end
	return valid(r)
end

function proj.preloadCombatAnims()
	if proj.combatAnimsLoaded then return end
	proj.combatAnimsLoaded = true
	for _, blk in ipairs({'FIGHT_B', 'FIGHT_C', 'FIGHT_D', 'FIGHT_E'}) do
		call('requestAnimation', blk)
	end
	for _, mid in ipairs({342, 343, 344, 345, 363}) do
		call('requestModel', mid)
	end
end

local function animValid(group, id)
	local groups = mem.u32(mem.ANIM_GROUPS)
	if groups == 0 or group < 0 or group > 1000 then return false end
	local g = groups + group * 0x14
	if not groupLoaded(g) then
		local name = groupBlockName(group, g)
		if name and name ~= '' then
			local now = clock()
			proj.animReqAt = proj.animReqAt or {}
			if not proj.animReqAt[name] or now - proj.animReqAt[name] > 1000 then
				proj.animReqAt[name] = now
				call('requestAnimation', name)
			end
		end
		return false
	end
	local arr = mem.u32(g + 4)
	local count = mem.i32(g + 8)
	local first = mem.i32(g + 0x0C)
	if arr < 0x10000 or count <= 0 or count > 2000 then return false end
	local idx = id - first
	if idx < 0 or idx >= count then return false end
	-- CAnimBlendStaticAssociation is 0x14 bytes, its CAnimBlendHierarchy pointer
	-- sits at +0x10 (CAnimBlendAssocGroup::CopyAnimation reads exactly that);
	-- a NULL hierarchy crashes CAnimManager::UncompressAnimation (0x4D41C5).
	local hier = mem.u32(arr + idx * 0x14 + 0x10)
	return hier >= 0x10000
end

local function findAssoc(ptr, group, id)
	proj.initNamedAnims()
	mem.anims(ptr, anims)
	if group == -2 then
		local h = proj.namedHashes[id]
		if not h then return nil end
		for _, x in ipairs(anims) do
			if x.hash == h then return x end
		end
		return nil
	end
	for _, x in ipairs(anims) do
		if x.group == group and x.id == id then return x end
	end
end

-- Aiming holds the gun anim paused on one frame (flag 1 off); a copy that
-- played it on would run to the end and restart, raising the arm in a loop.
local function holdAnim(assoc, flags, a)
	local playing = bit.band(flags, 1) ~= 0
	if a.held then
		if playing then mem.w16(assoc + 0x2E, flags - 1) end
		if playing or math.abs(mem.f32(assoc + 0x20) - a.time) > 0.01 then
			mem.setAnimTime(assoc, a.time)
		end
	elseif not playing then
		mem.w16(assoc + 0x2E, flags + 1)
		mem.setAnimTime(assoc, a.time)
	end
end

local function isLoopNamed(name)
	if not name then return false end
	local lo = name:lower()
	if lo == 'hunter_attack' or lo == 'floor_hit' or lo == 'drive_boat' then return true end
	return lo:find('run') ~= nil or lo:find('walk') ~= nil or lo:find('slow') ~= nil
		or lo:find('cry') ~= nil or lo:find('skydive') ~= nil or lo:find('cpr') ~= nil
end

-- These clips include forward travel. BlendAnimation inherits the engine's
-- root-motion flag, but BlendAnimation by hierarchy must supply it explicitly.
-- Otherwise the mesh walks up to five metres ahead of the network ped, then
-- snaps back every time the clip loops. The ped's matrix already carries the
-- owner's travel, so let GTA extract it from the skeleton exactly once.
function proj.namedMotion(id)
	return id==2 or id==3 or id==6 or id==18 or id==19 or id==21
		or (id>=23 and id<=34)
end

local function playAnim(r, ptr, a, slot, tOverride)
	proj.initNamedAnims()
	local key = a and (a.group * 4096 + a.id) or -1
	local targetTime = tOverride or (a and a.time)
	local allowHold = slot=='animB' or (a and a.group==-2 and (a.id==1 or a.id==5 or a.id==6))
	if a and a.group == -2 and r[slot] ~= key then
		local entry = proj.NAMED[a.id]
		local h = proj.namedHashes[a.id]
		local clump = mem.u32(ptr + mem.E_CLUMP)
		if entry and h and clump ~= 0 then
			local blk = tonumber(mem.getAnimBlock(entry[1]))
			if blk == 0 then
				call('requestAnimation', entry[1])
			elseif mem.u8(blk + 0x10) ~= 0 then
				local hier = tonumber(mem.getAnimByHash(h, blk))
				if hier >= 0x10000 then
					local fl = isLoopNamed(entry[2]) and 0x03 or 0x09
					if proj.namedMotion(a.id) then fl=bit.bor(fl,0x40) end
					-- The second network slot is a partial layer even for named attacks.
					if slot == 'animB' then fl = bit.bor(fl, 0x10) end
					local ok, assoc = pcall(mem.blendHier, clump, hier, fl, 8.0)
					if ok and tonumber(assoc) ~= 0 then
						assoc = tonumber(assoc)
						mem.setAnimTime(assoc, targetTime)
						if a.speed and a.speed > 0 then mem.wf32(assoc + 0x24, a.speed) end
						if allowHold then holdAnim(assoc, mem.u16(assoc + 0x2E), a) end
						r[slot] = key
					end
				end
			else
				call('requestAnimation', entry[1])
			end
		end
	elseif a and r[slot] ~= key and animValid(a.group, a.id) then
		local clump = mem.u32(ptr + mem.E_CLUMP)
		if clump ~= 0 then
			local ok, assoc = pcall(mem.blendAnimation, clump, a.group, a.id, 8.0)
			if ok and assoc ~= 0 then
				mem.setAnimTime(assoc, targetTime)
				if a.speed and a.speed > 0 then mem.wf32(assoc + 0x24, a.speed) end
				if allowHold then holdAnim(assoc, mem.u16(assoc + 0x2E), a) end
				r[slot] = key
			end
		end
	elseif a and r[slot] == key then
		local x = findAssoc(ptr, a.group, a.id)
		if not x then
			r[slot] = nil
		else
			if a.speed and a.speed > 0 and math.abs((x.speed or 1) - a.speed) > 0.05 then
				mem.wf32(x.ptr + 0x24, a.speed)
			end
			if a.group==-2 and proj.namedMotion(a.id) and bit.band(x.flags,0x40)==0 then
				x.flags=bit.bor(x.flags,0x40)
				mem.w16(x.ptr+0x2E,x.flags)
			end
			if allowHold and (a.held or bit.band(x.flags, 1) == 0) then
				holdAnim(x.ptr, x.flags, a)
			elseif not allowHold and bit.band(x.flags, 1) == 0 then
				mem.w16(x.ptr + 0x2E, bit.bor(x.flags, 1))
			elseif a.group==-2 and a.id>=23 and a.id<=31 and not a.held then
				-- The local clip is already looping at the owner's rate.
				-- Seeking it back across the loop boundary on a delayed
				-- packet repeats a step. Keep attacks on network time.
			elseif targetTime < x.time - 0.15 or math.abs(x.time - targetTime) > 0.20 then
				mem.setAnimTime(x.ptr, targetTime)
			end
			if a.blend and a.blend > 0.05 and x.delta == 0 and math.abs(x.blend - a.blend) > 0.15 then
				mem.wf32(x.ptr + 0x18, a.blend)
			end
		end
	elseif not a then
		r[slot] = nil
	end
end

-- The game's own reactions on a copy (a hit flinch, hands up) can stay on it
-- at full weight with their time stuck, holding the upper body in a pose its
-- owner left long ago. Whatever the owner doesn't play is blended out.
local PARTIAL = 0x10

local function trimAnims(r, ptr, s)
	local main = s.a and r.animA == s.a.group * 4096 + s.a.id and s.a
	mem.anims(ptr, anims)
	local nMain = 0
	for _, x in ipairs(anims) do
		if bit.band(x.flags, PARTIAL) == 0 and x.blend > 0 and x.delta >= 0 then
			nMain = nMain + 1
		end
	end
	for _, x in ipairs(anims) do
		local partial = bit.band(x.flags, PARTIAL) ~= 0
		local want = partial and s.b or main
		local keepDuck = r.duck and x.group == 0 and (x.id == 212 or x.id == 213 or x.id == 214 or x.id == 215 or x.id == 216)
		local matchWant = want and ((want.group == -2 and x.hash ~= 0 and proj.namedHashes and x.hash == proj.namedHashes[want.id])
			or (want.group == x.group and want.id == x.id))
		if x.blend > 0 and x.delta >= 0 and (want or partial)
			and not keepDuck
			and not matchWant then
			if partial or nMain > 1 then
				mem.wf32(x.ptr + 0x1C, -8.0)
				if not partial then nMain = nMain - 1 end
			end
		end
	end
end

local function seatInto(r, s)
	local cr = ents[s.car]
	if not cr or not (cr.made or cr.mine) or not valid(cr) then return false end
	local car = mem.pedInCar(r.ptr)
	local seat = mem.seatOf(cr.ptr, r.ptr)
	if car == cr.ptr and seat == s.seat then return true end
	if s.seat == 0 then
		local drv = mem.u32(cr.ptr + mem.V_DRIVER)
		if drv ~= 0 and drv ~= r.ptr then
			if drv == mem.playerPed() or mem.f32(drv + mem.P_HEALTH) > 0 then return false end
			local dh = call('getCharPointerHandle', drv)
			if dh then call('warpCharFromCarToCoord', dh, s.x, s.y, s.z + 1) end
		end
		if car ~= 0 then
			pcall(seats.endDriveBy, r.ptr)
			call('clearCharTasksImmediately', r.handle)
			call('warpCharFromCarToCoord', r.handle, s.x, s.y, s.z)
		end
		call('warpCharIntoCar', r.handle, cr.handle)
	else
		local ps = s.seat - 1
		local maxP = mem.u8(cr.ptr + mem.V_MAX_PASSENGERS)
		if ps < 0 or ps >= math.min(maxP, 8) then return false end
		local occ = mem.u32(cr.ptr + mem.V_PASSENGERS + ps * 4)
		if occ ~= 0 and occ ~= r.ptr then
			if occ == mem.playerPed() or mem.f32(occ + mem.P_HEALTH) > 0 then return false end
			local oh = call('getCharPointerHandle', occ)
			if oh then call('warpCharFromCarToCoord', oh, s.x, s.y, s.z + 1) end
		end
		if car ~= 0 then
			pcall(seats.endDriveBy, r.ptr)
			call('clearCharTasksImmediately', r.handle)
			call('warpCharFromCarToCoord', r.handle, s.x, s.y, s.z)
		end
		call('warpCharIntoCarAsPassenger', r.handle, cr.handle, ps)
	end
	return true
end

-- A copy leans out of the car with its owner and points where the owner
-- aims; it never fires itself: shots come as EV_SHOT, damage as HIT.
local function copyDriveBy(r, ptr, s)
	local t = seats.driveByTask(ptr)
	if not s.dby then
		if t then seats.endDriveBy(ptr) end
		return
	end
	if s.w ~= 0 then seats.holdWeapon(ptr, s.w) end
	if not t then
		local now = clock()
		if r.dbyAt and now - r.dbyAt < 500 then return end
		r.dbyAt = now
		t = seats.startDriveBy(r.handle, ptr, mem.pedInCar(ptr), s.dby[1], s.dby[2], s.dby[3], 0)
		if not t then return end
	end
	seats.aimDriveBy(t, s.dby[1], s.dby[2], s.dby[3])
	playAnim(r, ptr, s.b, 'animB')
end

-- Our squad (MISSION3, in the player's group or not) is the other players'
-- squad too: its shots don't count against them, and their hits on it don't
-- turn it on their copies.
local P_TYPE, SQUAD_TYPE = 0x598, 26

local function inSquad(ptr)
	return mem.u32(ptr + P_TYPE) == SQUAD_TYPE and not proj.independent(byPtr[ptr] or copyPtr[ptr])
end

function W.isCopy(ptr)
	return copyPtr[ptr]~=nil
end

-- Apply the same visible damage to a local garage car and a network copy.
function proj.applyDoorMotion(r,a,b,k)
	local ptr,now=r.ptr,clock()
	for i=0,5 do
		if mem.u8(ptr+mem.V_DOORS+i)~=4 and not rides.taskDoor(r,i,now) then
			local want=rides.remoteDoor(r,i,now)
			if not want and a then
				want=lerp(a.doorAng and a.doorAng[i+1] or 0,b.doorAng and b.doorAng[i+1] or 0,k)
			end
			if i>=2 and want and want>0.15 then
				r.shownDoors=r.shownDoors or {}
				r.shownDoors[i]=now
			end
			if want and math.abs(rides.ratio(ptr,i)-want)>0.005 then
				local d=ptr+0x5B8+i*0x18
				if math.abs(mem.f32(d)-mem.f32(d+4))>0.01 then
					pcall(proj.setDoorAngle,ptr,0,proj.doorNodes[i],i,want,false)
				end
			end
		end
	end
end

proj.undamaged={doors={0,0,0,0,0,0},panels=0,lights=0}
function W.applyCarDamage(ptr,h,s,ride)
	local now=ride and clock()
	local deferred
	for i = 0, 5 do
		local want = s.doors[i + 1]
		local addr=ptr+mem.V_DOORS+i
		local cur=mem.u8(addr)
		if cur~=want and ride then
			-- 0/1 and 2/3 are the latched/unlatched variants of the same
			-- panel. GTA's door opcodes play audio, even when a native
			-- boarding task is already working that hinge. Only rebuild a
			-- panel if the damage changed. applyDoorMotion owns the angle.
			local task=rides.taskDoor(ride,i,now)
			local d=ride.remoteDoors and ride.remoteDoors[i]
			if want==4 then
				call('popCarDoor',h,i,false)
			else
				if cur==4 or (cur>=2 and want<2) then call('fixCarDoor',h,i) end
				if want>=2 and (cur<2 or cur==4) then call('damageCarDoor',h,i) end
				if cur<4 and (task or d and d.untilAt>now) then
					want=want-want%2+cur%2
					if want~=s.doors[i+1] then deferred=true end
				end
			end
			if cur~=want then mem.w8(addr,want) end
		elseif cur~=want then
			if want == 4 then call('popCarDoor', h, i, false)
			elseif want == 0 then call('fixCarDoor', h, i)
			elseif want == 1 then call('openCarDoor', h, i)
			elseif want == 2 then call('damageCarDoor', h, i)
			elseif want == 3 then call('damageCarDoor', h, i); call('openCarDoor', h, i) end
			mem.w8(ptr + mem.V_DOORS + i, want)
		end
	end
	if mem.u32(ptr + mem.V_LIGHTS) ~= s.lights then mem.w32(ptr + mem.V_LIGHTS, s.lights) end
	local curP = mem.u32(ptr + mem.V_PANELS)
	if curP ~= s.panels then
		for p = 0, 6 do
			local wSt = bit.band(bit.rshift(s.panels, p * 4), 0xF)
			local cSt = bit.band(bit.rshift(curP, p * 4), 0xF)
			if wSt ~= cSt then
				if wSt == 0 then call('fixCarPanel', h, p)
				elseif wSt >= 3 then call('popCarPanel', h, p, false)
				else call('damageCarPanel', h, p) end
			end
		end
		mem.w32(ptr + mem.V_PANELS, s.panels)
	end
	if s.open then
		for i=0,5 do
			local door=ptr+0x5B8+i*0x18
			if s.open[i+1]>0 and s.doors[i+1]~=4 and math.abs(mem.f32(door))>0.01 then
				pcall(proj.setDoorAngle,ptr,0,proj.doorNodes[i],i,s.open[i+1]/255,false)
			end
		end
	end
	return deferred
end

local function isPlayerCopy(ptr)
	local r = copyPtr[ptr]
	if not r then return false end
	if r.kind == P.VEH then
		local drv = mem.u32(ptr + mem.V_DRIVER)
		return drv ~= 0 and isPlayerCopy(drv)
	end
	return r.kind == P.PED and r.spawn ~= nil and r.spawn:byte(2) == 1
end

local function isHostileCopy(ptr, now)
	local r = copyPtr[ptr]
	if not r then return false end
	if r.kind == P.VEH then
		local drv = mem.u32(ptr + mem.V_DRIVER)
		return drv ~= 0 and isHostileCopy(drv, now)
	end
	if r.kind ~= P.PED then return false end
	if r.spawn and r.spawn:byte(2) == 1 then
		return isHostilePlayer(r.id, now)
	end
	if r.owner and inSquad(ptr) then
		return isHostilePlayer(r.owner, now)
	end
	return false
end

local function hitFrom(ptr)
	local by = mem.u32(ptr + mem.P_HIT_BY)
	if by == 0 then return nil end
	if by == mem.playerPed() then return myId end
	local ar = byPtr[by]
	if ar and ar.mine and ar.id then
		local victim = copyPtr[ptr]
		if ar.kind == P.PED and inSquad(by)
			and (isPlayerCopy(ptr) or (victim and victim.kind == P.PED and inSquad(ptr)))
			and not isHostileCopy(ptr, clock()) then
			return nil
		end
		return ar.id
	end
	return nil
end

-- Zombie Andreas's squad holds fire on peaceful players and /group allies,
-- but retaliates against any non-group player (and their squad) who attacks
-- us, our squad, our vehicle, or a /group teammate.
local holdFireAt = 0

function proj.squadTarget(r)
	if not r or not r.copy or not r.made or r.kind ~= P.PED or not r.spawn
		or r.spawn:byte(2)==1 or r.spawn:byte(1)~=23 or r.deadDone or r.inCar
		or not valid(r) or not r.samples then return false end
	local last = r.samples[#r.samples]
	return last and not last.dead and last.hp>0 and last.car==0
		and W.serverNow()-last.t<1800 and mem.f32(r.ptr+mem.P_HEALTH)>0
end

-- Team allegiance comes from INF_SIDE, including the brief unarmed
-- interval between two survivor loadouts. Paused players are not targets.
function proj.enemyPlayer(c)
	if not proj.versus or not c or not c.spawn or c.spawn:byte(2)~=1 then return false end
	if c.mine then return c.key==0 and mem.infected(mem.scmBase()) and c.ptr==mem.playerPed() and mem.f32(c.ptr+mem.P_HEALTH)>0 end
	local p=players[c.id]
	local last=c.samples and c.samples[#c.samples]
	return p and not p.paused and c.copy and c.made and not c.deadDone and valid(c)
		and last and last.infected and not last.dead and last.hp>0 and W.serverNow()-last.t<1800
end

-- A temporary guard defends the spot the owner left. Native PEPL_S
-- already fights local opponents. Give it a visible infected peer when
-- idle and free it from an opponent who has paused or changed sides.
function proj.defend(r,now)
	local g=r.guard or r.arenaCombat
	if not g then g={}; r.arenaCombat=g end
	if now<(g.check or 0) then return end
	g.check=now+350
	local _,victim=mem.killTask(r.ptr)
	local sx,sy,sz=mem.pos(r.ptr)
	if not sx or mem.pedInCar(r.ptr)~=0 then return end
	local area=mem.u8(r.ptr+mem.E_AREA)
	local chosen,score=nil,35*35
	if not r.guard and victim~=0 then
		local c=byPtr[victim]
		if not c or not c.copy or not players[c.id] or proj.enemyPlayer(c) then return end
	end
	for _,c in pairs(ents) do
		if c.kind==P.PED and c.handle and c.spawn and
			((r.guard and c.spawn:byte(1)==23 and c.spawn:byte(2)==0
				and ((c.mine and valid(c) and mem.f32(c.ptr+mem.P_HEALTH)>0 and mem.pedInCar(c.ptr)==0)
					or proj.squadTarget(c)))
			or ((r.guard or c.copy) and proj.enemyPlayer(c))) and mem.u8(c.ptr+mem.E_AREA)==area then
			local x,y,z=mem.pos(c.ptr)
			if x and (not r.guard or (x-g[1])^2+(y-g[2])^2+(z-g[3])^2<35*35) then
				local d=(x-sx)^2+(y-sy)^2+(z-sz)^2
				if victim==c.ptr then return end
				if d<score and call('isLineOfSightClear',sx,sy,sz+0.6,x,y,z+0.4,true,true,false,true,false) then
					chosen,score=c,d
				end
			end
		end
	end
	if victim~=0 then call('clearCharTasks',r.handle) end
	if chosen and now>=(g.nextTask or 0) then
		g.nextTask=now+1100
		call('taskKillCharOnFoot',r.handle,chosen.handle)
	end
end

local function holdFire(now)
	if now < holdFireAt then return end
	holdFireAt = now + 250
	for id, exp in pairs(pvp.hostile) do
		local er = ents[id]
		if exp <= now or group.members[id] or not players[id] or (er and er.deadDone) then
			pvp.hostile[id] = nil
		end
	end
	local cands = {}
	do
		for id, r in pairs(ents) do
			if r.copy and r.made and r.kind == P.PED and r.ptr and r.ptr ~= 0 and r.handle and not r.deadDone
				and valid(r) and mem.f32(r.ptr + mem.P_HEALTH) > 0 then
				local isPl = r.spawn and r.spawn:byte(2) == 1
				local p = isPl and players[id]
				if proj.squadTarget(r) then
					cands[#cands+1] = {r=r, infected=true, bias=(r.spawn:byte(5) or 0)>0 and -4 or 0}
				elseif isPl and isHostilePlayer(id, now) and not (p and p.paused) then
					cands[#cands + 1] = {r = r, bias = 0}
				elseif not isPl and r.owner and isHostilePlayer(r.owner, now) and inSquad(r.ptr) then
					cands[#cands + 1] = {r = r, bias = 3}
				end
			end
		end
	end
	for _, r in pairs(mine) do
		local fighter=proj.versus and r.kind==P.PED and r.key~=0 and r.spawn
			and r.spawn:byte(1)==26 and r.spawn:byte(6)==1
		if (r.guard or fighter) and valid(r) and mem.f32(r.ptr+mem.P_HEALTH)>0 then
			proj.defend(r,now)
		elseif not r.guard and r.kind == P.PED and r.key ~= 0 and valid(r) and inSquad(r.ptr) and mem.f32(r.ptr + mem.P_HEALTH) > 0 then
			local _, victim = mem.killTask(r.ptr)
			if victim ~= 0 then
				local vc = copyPtr[victim]
				local isOtherAlly = isPlayerCopy(victim) or (vc and vc.kind == P.PED and valid(vc) and inSquad(victim))
				if isOtherAlly and not isHostileCopy(victim, now) then
					call('clearCharTasks', r.handle)
					victim = 0
				end
			end
			if #cands > 0 and mem.pedInCar(r.ptr) == 0 and (victim == 0 or not isHostileCopy(victim, now)) then
				local sx, sy, sz = mem.pos(r.ptr)
				local sArea = mem.u8(r.ptr + mem.E_AREA)
				local best, bestEff = nil, 70
				for i = 1, #cands do
					local c = cands[i].r
					if mem.u8(c.ptr + mem.E_AREA) == sArea then
						local tx, ty, tz = mem.pos(c.ptr)
						local d = math.sqrt((tx - sx) ^ 2 + (ty - sy) ^ 2 + (tz - sz) ^ 2)
						local eff = d + cands[i].bias
						local eligible = true
						if cands[i].infected then
							eligible = victim == 0 and d < 40 and eff < bestEff
								and call('isGroupMember',r.handle,call('getPlayerGroup',PLAYER_HANDLE))
								and call('isLineOfSightClear',sx,sy,sz+0.6,tx,ty,tz+0.4,true,true,false,true,false)
						end
						if eligible and d < 70 and eff < bestEff then best, bestEff = c, eff end
					end
				end
				if best and now - (pvp.taskAt[r.ptr] or -1000) >= 1000 then
					pvp.taskAt[r.ptr] = now
					local car = mem.pedInCar(best.ptr)
					if car == 0 then
						call('taskKillCharOnFoot', r.handle, best.handle)
					else
						local ch = mem.handleOf(mem.VEH_POOL, mem.VEH_SIZE, car)
						if ch then call('taskDestroyCar', r.handle, ch) end
					end
				end
			end
		end
	end
end

local function sendHit(target, attacker, weapon, damage, piece, action)
	if damage < 0.5 then return end
	if not piece or piece < 3 or piece > 9 then piece = 3 end
	local w = P.writer(16)
	w:u32(target):u32(attacker or 0):u8(math.max(0, math.min(255, weapon or 0)))
	-- A burst can hit the same actor several times between two frames.
	-- The receiver accepts at most 500 HP per report, including headshots.
	w:u16(math.min(5000, math.floor(damage * 10 + 0.5))):u8(piece):u8(action or 0)
	net:sendReliable(P.HIT, w:string())
end

-- Keep the physical target and the displayed actor on the owner's path.
-- Projecting every nearby actor onto a circle around the spectator moved
-- it across the full diameter in one frame when the two paths crossed.
function proj.copyPedPose(r, a, b, k, over)
	local x, y, z = motion.position(r,a,b,k,over)
	if r.waterZ and math.abs(r.waterZ-z)<0.6 then z=r.waterZ end
	return x, y, z, lerpAngle(a.h, b.h, k)
end

-- GTA simulates the fall independently on every machine. Even after HP
-- reaches zero the owner still sends the knockback and the resting spot.
-- Keep the death task, but never let a copy drift off on its own.
function proj.followBody(r,a,b,k,over)
	local ptr=r.ptr
	if mem.pedInCar(ptr)~=0 then return end
	local x,y,z,h=proj.copyPedPose(r,a,b,k,over)
	mem.setPos(ptr,x,y,z)
	mem.setHeadingMatrix(ptr,h)
	mem.wf32(ptr+mem.P_ROT,h)
	mem.wf32(ptr+mem.P_AIMROT,h)
	mem.setVel(ptr,0,0,0)
	mem.syncRW(ptr)
end

-- Fit the pack to the upper spine, not the ped origin at the hips.
-- Preserve the shoulder line while the torso twists or leans in flight.
function proj.fitJet(r)
	local p = r.ptr
	if not r.jetObject or mem.fromHandle(mem.OBJ_POOL,mem.OBJ_SIZE,r.jetObject) ~= r.jetPtr then return end
	local mat = mem.matrix(r.jetPtr)
	if not mat or mem.u32(p+mem.E_CLUMP)==0 then return end
	local v = proj.bonePos
	proj.bone(p,v,3,true)
	local x,y,z = v[0],v[1],v[2]
	proj.bone(p,v,4,true)
	local ux,uy,uz = v[0]-x,v[1]-y,v[2]-z
	if ux*ux+uy*uy+uz*uz < 0.001 then return end
	ux,uy,uz = unit(ux,uy,uz)
	proj.bone(p,v,32,true)
	local lx,ly,lz = v[0],v[1],v[2]
	proj.bone(p,v,22,true)
	local rx,ry,rz = v[0]-lx,v[1]-ly,v[2]-lz
	local fx,fy,fz = uy*rz-uz*ry,uz*rx-ux*rz,ux*ry-uy*rx
	if fx*fx+fy*fy+fz*fz < 0.001 then return end
	fx,fy,fz = unit(fx,fy,fz)
	mat[0],mat[1],mat[2] = fy*uz-fz*uy,fz*ux-fx*uz,fx*uy-fy*ux
	mat[4],mat[5],mat[6] = fx,fy,fz
	mat[8],mat[9],mat[10] = ux,uy,uz
	mem.setPos(r.jetPtr,x+ux*.07-fx*.17,y+uy*.07-fy*.17,z+uz*.07-fz*.17)
	mem.syncRW(r.jetPtr)
end

function proj.copyJet(r, now)
	if r.jetObject then
		if mem.fromHandle(mem.OBJ_POOL, mem.OBJ_SIZE, r.jetObject) == r.jetPtr then return end
		proj.dropJet(r)
	end
	if now < (r.jetRetry or 0) then return end
	r.jetRetry = now + 250
	if not modelReady(370) then return end
	local x,y,z = mem.pos(r.ptr)
	if not x then return end
	local h = call('createObject',370,x,y,z)
	if not h then return end
	local ptr = mem.fromHandle(mem.OBJ_POOL,mem.OBJ_SIZE,h)
	if not ptr or not call('doesObjectExist',h) then return end
	proj.jetObjects = proj.jetObjects or {}
	proj.jetObjects[ptr] = true
	r.jetObject,r.jetPtr = h,ptr
	call('setObjectCollision',h,false)
	call('freezeObjectPosition',h,true)
end

-- A stopped owner has no future animation keys. Hold its actual pose once.
-- Only touch associations that still exist in the current clump when releasing.
function proj.releasePose(r,ptr)
	local held=r.heldPose
	if not held then return end
	for _,a in ipairs(mem.anims(ptr,anims)) do
		local was=held[a.ptr]
		if was and was.hash==a.hash and was.group==a.group and was.id==a.id then
			mem.w16(a.ptr+0x2E,bit.bor(a.flags,1))
		end
	end
	r.heldPose,r.animA,r.animB=nil,nil,nil
end

function proj.holdPose(r,ptr,now)
	local held=r.heldPose
	if not held then
		held={}
		r.heldPose=held
		pcall(seats.endDriveBy,ptr)
		if proj.a3d and proj.a3d.setAimPitch then pcall(proj.a3d.setAimPitch,ptr,0,0) end
	end
	if held.next and now<held.next then return end
	held.next=now+120
	for _,a in ipairs(mem.anims(ptr,anims)) do
		if a.blend>0 and a.delta>=0 and bit.band(a.flags,1)~=0 then
			held[a.ptr]=a
			mem.w16(a.ptr+0x2E,a.flags-1)
		end
	end
end

local function driveCopyPed(r, a, b, k, over)
	local ptr, h = r.ptr, r.handle
	local s = (k >= 0.5) and b or a
	r.waterZ=nil
	if not s.jetpack or s.dead or s.car ~= 0 then proj.dropJet(r) end
	-- Only neutral scripted actors may be hidden. A player or a hostile
	-- infected must remain visible regardless of the advertised flags.
	r.scriptHidden=r.id>=P.FIRST_WORLD_ID and r.spawn and r.spawn:byte(1)==26 and s.hidden
	r.seatBusy=nil
	local owner=players[r.owner]
	local paused=(owner and owner.paused) or (r.lastArrival and W.serverNow()-r.lastArrival>1650)
	if r.heldPose and (not paused or s.dead or r.carAct or r.unseat) then proj.releasePose(r,ptr) end
	local shield=owner and r.id==r.owner and owner.paused and not s.dead or false
	if shield~=(r.pauseShield or false) then
		r.pauseShield=shield
		call('setCharProofs',h,shield,shield,shield,shield,shield)
		call('setCharCanBeDamaged',h,not shield)
		mem.w32(ptr+mem.P_HIT_BY,0)
		mem.wf32(ptr+mem.P_HEALTH,BASE_HP)
	end
	if r.awaitCar and (s.dead or s.seat==255) then
		r.awaitCar=nil
		call('setCharVisible',h,true)
		call('setCharCollision',h,true)
	end
	if s.dead then
		r.carAct,r.seatWait,r.exitTryAt=nil,nil,nil
		if not r.deadDone then
			r.deadDone = true
			r.jetpack, r.duck, r.inCar = nil, nil, nil
			r.animA, r.animB = nil, nil
			if proj.a3d and proj.a3d.setAimPitch then pcall(proj.a3d.setAimPitch, ptr, 0, 0) end
			pcall(seats.endDriveBy, ptr)
			if r.blip then group.clearBlip(r.blip); r.blip = nil end
			mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, false)
			if mem.pedInCar(ptr) == 0 then
				mem.setPos(ptr, s.x, s.y, s.z)
				mem.syncRW(ptr)
			end
			call('setCharHealth', h, 0)
		end
		proj.followBody(r,a,b,k,over)
		return
	end
	if r.deadDone then
		if s.hp > 0 then
			r.inCar, r.animA, r.animB = nil, nil, nil
			dropLocal(r)
		end
		return
	end
	local hp = mem.f32(ptr + mem.P_HEALTH)
	if hp > BASE_HP then
		-- Native scripts can heal a local copy. An extra 44 HP here
		-- silently absorbed the next bullet before it reached the owner.
		-- Only the owner's health sample determines the displayed ratio.
		mem.wf32(ptr + mem.P_HEALTH, BASE_HP)
	elseif hp < BASE_HP - 0.5 then
		local who = hitFrom(ptr)
		local weapon = mem.i32(ptr + mem.P_HIT_WEAPON)
		local part = mem.i32(ptr + mem.P_HIT_PART)
		local targetAfk = r.id and r.id < P.FIRST_WORLD_ID and players[r.id] and players[r.id].paused
		if who and weapon ~= proj.EXPLOSION and not targetAfk
			and not (who==myId and weapon==0 and r.vaBlock and clock()<r.vaBlock) then
			local dmg = BASE_HP - hp
			if isPlayerCopy(ptr) then
				if who >= P.FIRST_WORLD_ID then
					local source = ents[who]
					local sp = source and source.kind == P.PED and spec.map[source.handle]
					if sp and weapon >= 0 and weapon <= 15 then
						local now = clock()
						if source.pin or (sp ~= 2 and now - (source.impactAt or -1e9) < 650) then
							dmg = 0
						else
							dmg = proj.specialDamage(sp)
							source.impactAt = now
						end
					end
					-- Unified player-vs-NPC balance matching hk_ComputeDmg in zamp.dll:
					-- real players are tougher than NPCs and cannot be 2-shotted by bandits.
					part = 3
					if weapons.fireType(weapon) == 1 then
						local wDmg = weapons.damage(weapon)
						local slot = weapons.slot(weapon)
						local cap = (slot == 3 or slot == 6) and 18 or 12
						dmg = math.min(dmg, math.min(cap, math.max(4, wDmg * 0.30)))
					elseif dmg > 18 then
						dmg = 18
					end
				elseif weapons.fireType(weapon) == 0 then
					if dmg > 25 then dmg = 25 end
				else
					-- MISSION5 copies take ZA's DMG_PRC NPC multipliers (x3..x10);
					-- compute fair PvP bullet damage from CWeaponInfo::m_nDamage instead.
					local wDmg = weapons.damage(weapon)
					local mult = (part == 9) and 0.85 or 0.55
					local slot = weapons.slot(weapon)
					local cap = (slot == 3 or slot == 6) and 55 or 35
					dmg = math.min(dmg, math.min(cap, math.max(6, wDmg * mult)))
				end
			end
			sendHit(r.id, who, weapon, dmg, part)
		end
		mem.w32(ptr + mem.P_HIT_BY, 0)
		mem.wi32(ptr + mem.P_HIT_PART, 3)
		mem.wf32(ptr + mem.P_HEALTH, BASE_HP)
	end
	if s.hp > 0 then
		if not r.realMaxHp or s.hp > r.realMaxHp then r.realMaxHp = math.max(100, s.hp) end
		local ratio = math.max(0.05, math.min(1.0, s.hp / r.realMaxHp))
		mem.wf32(ptr + mem.P_MAXHP, BASE_HP / ratio)
	end
	mem.wf32(ptr + mem.P_ARMOUR, 0)
	if s.light ~= nil then mem.wf32(ptr + mem.PH_LIGHT, s.light) end
	local wantArea = s.area or 0
	if not (r.spawn and r.spawn:byte(2) == 1) and not s.dead then
		local bc = s.blip or 0
		r.blipCode = bc
		local sp = (r.spawn and #r.spawn >= 5) and r.spawn:byte(5) or 0
		if sp == 0 then
			local hasRadar = bc > 0 and (bit.band(bc, 128) ~= 0 or bc < 64)
			if hasRadar then
				local col = group.BLIP_RGBA[bc % 16] or 0xE02020FF
				local sz = math.max(1, math.min(3, math.floor(bc / 16) % 4))
				if r.blipCol ~= col or r.blipSize ~= sz then
					r.blipCol, r.blipSize = col, sz
				end
				if wantArea == mem.u8(zh.CURR_AREA) and not r.blip then
					r.blip = group.setBlip(s.x, s.y, s.z, r.blipCol, r.blipSize, 2)
				end
			else
				local pt = pedTypeFor(r)
				local col, sz = proj.npcRadarStyle(pt, 0, r)
				if col then
					r.blipCol, r.blipSize = col, sz
					if wantArea == mem.u8(zh.CURR_AREA) and not r.blip then
						r.blip = group.setBlip(s.x, s.y, s.z, r.blipCol, r.blipSize, 2)
					end
				elseif r.blip then
					group.clearBlip(r.blip)
					r.blip, r.blipCol = nil, nil
				end
			end
		end
	elseif s.dead then
		r.blipCode = 0
	end
	if mem.u8(ptr + mem.E_AREA) ~= wantArea then
		call('setCharInterior', h, wantArea)
		mem.w8(ptr + mem.E_AREA, wantArea)
		mem.syncRW(ptr)
		if r.blipCol then
			if wantArea == mem.u8(zh.CURR_AREA) then
				if not r.blip then r.blip = group.setBlip(s.x, s.y, s.z, r.blipCol, r.blipSize or 1, 2) end
			elseif r.blip then
				group.clearBlip(r.blip)
				r.blip = nil
			end
		end
	end
	-- Never overwrite a real companion's inventory with a renderer's
	-- 16-bit ammo count (native NPC slots can contain 99999).
	if not r.nativeAI then weapons.dress(r, h, ptr, s.w, s.ammo, s.gear) end
	if s.motion > 0 and s.motion ~= mem.i32(ptr + mem.P_MOTION) and groupReady(s.motion) then
		mem.wi32(ptr + mem.P_MOTION, s.motion)
	end
	if r.carAct then
		local nowA = clock()
		local curCar = mem.pedInCar(ptr)
		local done=(r.carAct~=3 and curCar~=0) or (r.carAct==3 and curCar==0)
		if done or nowA >= (r.carActUntil or 0) then
			if done then
				-- The native task can finish before the interpolation clock
				-- reaches the changed seat. Don't replay the previous seat.
				r.seatWait={car=r.carActCar,exit=r.carAct==3,untilAt=nowA+1000}
				r.inCar=curCar~=0
				r.exitTryAt=nil
			elseif r.carAct==3 then
				r.exitTryAt=nowA
			end
			r.carAct, r.carActCar, r.carActUntil = nil, nil, nil
			mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, true)
			r.animA, r.animB = nil, nil
		else
			-- Let GTA SA finish the native walk-to-door / open-door / climb-in / step-out task!
			if r.blip then
				local bx, by, bz = mem.pos(ptr)
				if bx then r.blip = group.moveBlip(r.blip, bx, by, bz, r.blipCol, r.blipSize or 1) end
			end
			return
		end
	end
	if r.seatWait then
		local t=r.seatWait
		if clock()<t.untilAt and ((t.exit and s.car==t.car) or (not t.exit and s.car==0 and not r.unseat)) then
			r.seatBusy=true
			return
		end
		r.seatWait=nil
	end
	local forced = r.unseat and r.unseat==s.car and clock()<r.unseatUntil
	if r.unseat and not forced then r.unseat,r.unseatUntil=nil,nil end
	if not forced and (s.car ~= 0 or s.seat<9) then
		r.track = nil
		if s.car~=0 and seatInto(r, s) then
			r.exitTryAt=nil
			if r.awaitCar then
				r.awaitCar=nil
				call('setCharVisible',h,true)
			end
			r.inCar = true
			if paused then
				proj.holdPose(r,ptr,clock())
				if r.blip then
					local x,y,z=mem.pos(ptr)
					if x then r.blip=group.moveBlip(r.blip,x,y,z,r.blipCol,r.blipSize or 1) end
				end
				return
			end
			copyDriveBy(r, ptr, s)
			-- Replay in-car enter/exit/door animations (CAR_open, CAR_getin, CAR_getout,
			-- CAR_closedoor) whenever the ped isn't leaning out in drive-by.
			if not s.dby and s.a then
				local tInCar
				if a.a and b.a and a.a.group == b.a.group and a.a.id == b.a.id
					and not b.a.held and b.a.time >= a.a.time and b.a.time - a.a.time < 0.5 then
					tInCar = lerp(a.a.time, b.a.time, k)
				end
				playAnim(r, ptr, s.a, 'animA', tInCar)
			end
			local bx, by, bz = mem.pos(ptr)
			if s.onFire and mem.u32(ptr + mem.P_FIRE) == 0 then
				call('startCharFire', h)
			elseif not s.onFire and mem.u32(ptr + mem.P_FIRE) ~= 0 then
				local now = clock()
				if not r.extAt or now - r.extAt >= 250 then
					r.extAt = now
					call('extinguishFireAtPoint', bx, by, bz, 2.5)
				end
			end
			if r.blip then
				r.blip = group.moveBlip(r.blip, bx, by, bz, r.blipCol, r.blipSize or 1)
			end
			return
		end
		-- A present but occupied seat is not a missing car. Keep the
		-- losing player visible beside it until the server decision arrives.
		local vehicle=ents[s.car]
		if vehicle and vehicle.kind==P.VEH and vehicle.ptr and valid(vehicle) and s.seat<=8 then
			if r.awaitCar then
				call('setCharVisible',h,true)
				call('setCharCollision',h,true)
				r.awaitCar=nil
			end
			if mem.pedInCar(ptr)==0 then
				local m=mem.matrix(vehicle.ptr)
				if m then
					local side=s.seat%2==0 and -1.65 or 1.65
					mem.setPos(ptr,m[12]+side*m[0],m[13]+side*m[1],m[14]+0.45)
					mem.syncRW(ptr)
				end
			end
			r.seatBusy=true
			return
		end
		-- Player state is global, vehicle state is local. Leaving the last
		-- pedestrian position on screen gives a phantom target after a long
		-- pause, a distant respawn or a tow beyond the stream boundary.
		if not r.awaitCar then
			r.awaitCar=true
			if mem.pedInCar(ptr)~=0 then
				pcall(seats.endDriveBy,ptr)
				call('warpCharFromCarToCoord',h,s.x,s.y,s.z)
				r.inCar=nil
			end
			call('setCharVisible',h,false)
			call('setCharCollision',h,false)
		end
		if mem.pedInCar(ptr)==0 then
			mem.setPos(ptr,s.x,s.y,s.z)
			mem.setVel(ptr,0,0,0)
			mem.syncRW(ptr)
		end
		if r.blip then r.blip = group.moveBlip(r.blip,s.x,s.y,s.z,r.blipCol,r.blipSize or 1) end
		return
	elseif r.inCar or mem.pedInCar(ptr) ~= 0 then
		local curCar = mem.pedInCar(ptr)
		if curCar ~= 0 and not r.exitTryAt then
			-- Recover a missed action only if its hinge hasn't already
			-- moved in the vehicle stream. Otherwise finish the exit below.
			local ch = mem.handleOf(mem.VEH_POOL, mem.VEH_SIZE, curCar)
			local seat=mem.seatOf(curCar,ptr)
			if ch and not rides.shownDoor(byPtr[curCar],seat) then
				r.exitTryAt = clock() + 1800
				rides.task(byPtr[curCar],r,seat)
				pcall(seats.endDriveBy, ptr)
				mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, false)
				call('taskLeaveCar', h, ch)
				return
			end
		elseif curCar ~= 0 and r.exitTryAt and clock() < r.exitTryAt then
			return
		end
		r.exitTryAt = nil
		r.inCar = nil
		mem.physFlag(ptr, mem.PF_DONT_APPLY_SPEED, true)
		if curCar ~= 0 then
			pcall(seats.endDriveBy, ptr)
			call('clearCharTasksImmediately', h)
			call('warpCharFromCarToCoord', h, s.x, s.y, s.z)
		end
		r.animA, r.animB = nil, nil
		return
	end
	r.exitTryAt = nil
	local x, y, z, heading = proj.copyPedPose(r, a, b, k, over)
	-- The wave phase is local. For the stock tread-water pose only, fit
	-- the hips to the local surface. Keep dives and boarding in world space.
	if r.id<P.FIRST_WORLD_ID and s.a and s.a.group==0 and s.a.id==14 then
		local level=call('getWaterHeightAtCoords',x,y,z+1)
		if type(level)=='number' and math.abs(level-0.55-z)<0.6 then
			z=level-0.55
			r.waterZ=z
		end
	end
	mem.setPos(ptr, x, y, z)
	mem.setHeadingMatrix(ptr, heading)
	mem.wf32(ptr + mem.P_ROT, heading)
	mem.wf32(ptr + mem.P_AIMROT, heading)
	local damp = over > 0 and math.max(0, 1 - over / MAX_EXTRAP) or 1
	mem.setVel(ptr, lerp(a.vx, b.vx, k) * damp, lerp(a.vy, b.vy, k) * damp, lerp(a.vz, b.vz, k) * damp)
	mem.syncRW(ptr)
	if r.blip then r.blip = group.moveBlip(r.blip, x, y, z, r.blipCol, r.blipSize or 1) end
	local nowC = clock()
	if paused then
		mem.setVel(ptr,0,0,0)
		proj.holdPose(r,ptr,nowC)
		return
	end
	if s.duck then r.duckUntil = nowC + 180 end
	local wantDuck = s.duck or (r.duckUntil and nowC < r.duckUntil)
	local pitch = lerp(a.pitch or 0, b.pitch or 0, k)
	if s.jetpack and not s.dead and isPlayerCopy(ptr) then
		proj.copyJet(r,nowC)
		proj.fitJet(r)
	end
	if r.jetpack ~= s.jetpack then
		r.jetpack = s.jetpack
		if s.jetpack then
			if not isPlayerCopy(ptr) then call('taskJetpack', h) end
		else
			call('clearCharTasksImmediately', h)
			r.animA, r.animB = nil, nil
		end
	elseif r.duck ~= wantDuck then
		r.duck = wantDuck
		if wantDuck then
			call('taskDuck', h, -2)
		else
			call('taskDuck', h, 1)
		end
	elseif not wantDuck and not s.jetpack and mem.foreignTask(ptr) then
		call('clearCharTasksImmediately', h)
		r.animA, r.animB = nil, nil
	end
	-- Native GTA SA CPedIK::PointGunInDirection (called right after CPed::PreRenderAfterTest
	-- in zamp.dll): tilts spine, shoulders, arms & weapon smoothly up/down both standing and
	-- crouched with ZERO task conflicts against TASK_SIMPLE_DUCK or playAnim!
	if proj.a3d and proj.a3d.setAimPitch then
		if isPlayerCopy(ptr) and not s.jetpack and s.w > 0 and math.abs(pitch) > 0.04 then
			proj.a3d.setAimPitch(ptr, heading, pitch)
		else
			proj.a3d.setAimPitch(ptr, 0, 0)
		end
	end
	if isPlayerCopy(ptr) and not s.jetpack and math.abs(pitch) > 0.12 then
		if not r.aimAt or nowC - r.aimAt >= 120 then
			r.aimAt = nowC
			local cp = math.cos(pitch)
			local ax = x - math.sin(heading) * cp * 25
			local ay = y + math.cos(heading) * cp * 25
			local az = z + (wantDuck and 0.25 or 0.65) + math.sin(pitch) * 25
			call('taskLookAtCoord', h, ax, ay, az, 350)
		end
	end
	if s.onFire and mem.u32(ptr + mem.P_FIRE) == 0 then
		call('startCharFire', h)
	elseif not s.onFire and mem.u32(ptr + mem.P_FIRE) ~= 0 then
		if not r.extAt or nowC - r.extAt >= 250 then
			r.extAt = nowC
			call('extinguishFireAtPoint', x, y, z, 2.5)
		end
	end
	local tA
	if a.a and b.a and a.a.group == b.a.group and a.a.id == b.a.id
		and not b.a.held and b.a.time >= a.a.time and b.a.time - a.a.time < 0.5 then
		tA = lerp(a.a.time, b.a.time, k)
	end
	local tB
	if a.b and b.b and a.b.group == b.b.group and a.b.id == b.b.id
		and not b.b.held and b.b.time >= a.b.time and b.b.time - a.b.time < 0.5 then
		tB = lerp(a.b.time, b.b.time, k)
	end
	playAnim(r, ptr, s.a, 'animA', tA)
	playAnim(r, ptr, s.b, 'animB', tB)
	trimAnims(r, ptr, s)
end

-- Who here could have damaged a copy car: a ped of ours told to destroy it,
-- or the local player ONLY when outside the car and actively attacking/ramming
-- it (never from passenger-side physics bumps that would burn the car).
local function carDamager(car, x, y)
	for _, m in pairs(mine) do
		if m.kind == P.PED and m.id and m.key ~= 0 then
			local _, victim = mem.killTask(m.ptr)
			if victim == car then return m.id end
			if victim ~= 0 then
				local vr = byPtr[victim]
				if vr and vr.kind == P.PED and mem.pedInCar(victim) == car then return m.id end
			end
		end
	end
	local pp = mem.playerPed()
	if pp == 0 then return nil end
	local myCar = mem.pedInCar(pp)
	if myCar == car then return nil end
	local px, py = mem.pos(pp)
	if not px then return nil end
	local d2 = (px - x) ^ 2 + (py - y) ^ 2
	if clock() - gun.localFireAt < 600 and d2 < 200 * 200 then return myId end
	if myCar ~= 0 and myCar ~= car and d2 < 60 * 60 then return myId end
end

-- Pure transform update for a vehicle copy; safe to run from onD3DPresent.
local function poseCopyVeh(r, a, b, k, over)
	local ptr = r.ptr
	local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
	if dx * dx + dy * dy + dz * dz > 40 * 40 then
		mem.setInterpBasis(ptr, b, b, 1)
		mem.setPos(ptr, b.x, b.y, b.z)
		mem.setVel(ptr, 0, 0, 0)
		mem.setTurn(ptr, 0, 0, 0)
		mem.syncRW(ptr)
		return
	end
	local x, y, z, ra, rb, rk = motion.position(r,a,b,k,over)
	if ra then
		mem.setInterpBasis(ptr, ra, rb, rk)
	elseif over > 0 then
		local f = motion.advance(over)
		mem.setExtrapBasis(ptr, b, f)
	else
		mem.setInterpBasis(ptr, a, b, k)
	end
	mem.setPos(ptr, x, y, z)
	local damp = over > 0 and math.max(0, 1 - over / MAX_EXTRAP) or 1
	mem.setVel(ptr, lerp(a.vx, b.vx, k) * damp, lerp(a.vy, b.vy, k) * damp, lerp(a.vz, b.vz, k) * damp)
	mem.setTurn(ptr, lerp(a.tx, b.tx, k) * damp, lerp(a.ty, b.ty, k) * damp, lerp(a.tz, b.tz, k) * damp)
	mem.syncRW(ptr)
end

function W.applyRide(r, a, b, k, over)
	if r.loan then rides.follow(r) end
	local ptr, h = r.ptr, r.handle
	local s = (k >= 0.5) and b or a
	local hp = mem.f32(ptr + mem.V_HEALTH)
	if r.hpSet and hp < r.hpSet - 2 then
		local who = carDamager(ptr, s.x, s.y)
		if who then sendHit(r.id, who, 0, r.hpSet - hp) end
	end
	if hp ~= s.hp or r.hpSet ~= s.hp then
		mem.wf32(ptr + mem.V_HEALTH, s.hp)
		r.hpSet = s.hp
	end
	poseCopyVeh(r, a, b, k, over)
	if s.light ~= nil then mem.wf32(ptr + mem.PH_LIGHT, s.light) end
	local wantArea = s.area or 0
	if not r.exploded and s.blip and s.blip > 0 then
		r.blipCode = s.blip
		local hasRadar = bit.band(s.blip, 128) ~= 0 or s.blip < 64
		if hasRadar then
			local col = group.BLIP_RGBA[s.blip % 16] or 0xE02020FF
			local sz = math.max(1, math.min(3, math.floor(s.blip / 16) % 4))
			if wantArea == mem.u8(zh.CURR_AREA) then
				r.blip = group.moveBlip(r.blip, s.x, s.y, s.z, col, sz)
			elseif r.blip then
				group.clearBlip(r.blip)
				r.blip = nil
			end
		elseif r.blip then
			group.clearBlip(r.blip)
			r.blip = nil
		end
	else
		r.blipCode = 0
		if r.blip then
			group.clearBlip(r.blip)
			r.blip = nil
		end
	end
	if mem.u8(ptr + mem.E_AREA) ~= wantArea then
		call('setVehicleInterior', h, wantArea)
		mem.w8(ptr + mem.E_AREA, wantArea)
		mem.syncRW(ptr)
	end
	mem.wf32(ptr + mem.V_STEER, lerp(a.steer, b.steer, k))
	if a.gas ~= nil and b.gas ~= nil then
		mem.wf32(ptr + mem.V_GAS, lerp(a.gas, b.gas, k))
		mem.wf32(ptr + mem.V_BRAKE, lerp(a.brake, b.brake, k))
	elseif s.gas ~= nil then
		mem.wf32(ptr + mem.V_GAS, s.gas)
		mem.wf32(ptr + mem.V_BRAKE, s.brake)
	end
	if r.c1 ~= s.c1 or r.c2 ~= s.c2 then
		r.c1, r.c2 = s.c1, s.c2
		call('changeCarColour', h, s.c1, s.c2)
	end
	local engine = bit.band(s.flags, 1) ~= 0
	-- The native enter/exit task can start or stop an engine locally.
	-- Correct it even if the authoritative value itself did not change.
	if mem.u32(ptr+mem.V_DRIVER)~=mem.playerPed() and not r.exploded then
		local now=clock()
		if r.engine~=engine or now>=(r.engineCheck or 0) then
			r.engine,r.engineCheck=engine,now+250
			if (bit.band(mem.u8(ptr+mem.V_FLAGS),0x10)~=0)~=engine then
				call('switchCarEngine',h,engine)
			end
		end
	end
	if engine and not r.exploded then
		-- Leave audio initialisation to GTA. A moving car needs physics
		-- status so its sound follows the simulated speed.
		local stByte = mem.u8(ptr + 0x36)
		if bit.rshift(stByte, 3) == 4 and mem.u32(ptr+mem.V_DRIVER)~=0 then
			mem.w8(ptr + 0x36, bit.bor(bit.band(stByte, 7), 24))
		end
		-- The rotor is updated with the other class-specific controls below.
	end
	local lights = bit.band(s.flags, 2) ~= 0
	if r.lights ~= lights then
		r.lights = lights
		call('forceCarLights', h, lights and 2 or 1)
	end
	local siren = bit.band(s.flags, 4) ~= 0
	if r.siren ~= siren then
		r.siren = siren
		call('switchCarSiren', h, siren)
	end
	local burning = (bit.band(s.flags, 8) ~= 0 or (s.hp > 0 and s.hp < 250)) and not r.exploded
	if burning and mem.u32(ptr + mem.V_FIRE) == 0 then
		call('startCarFire', h)
	elseif not burning and mem.u32(ptr + mem.V_FIRE) ~= 0 then
		local fp = mem.u32(ptr + mem.V_FIRE)
		if fp ~= 0 then pcall(proj.extFire, fp) end
		local now = clock()
		if not r.extAt or now - r.extAt >= 250 then
			r.extAt = now
			call('extinguishFireAtPoint', s.x, s.y, s.z, 3.0)
		end
	end
	if s.hp <= 0 then
		if not r.exploded then
			r.exploded = true
			call('explodeCar', h)
		end
	else
		r.exploded = nil
	end
	if bit.band(s.flags, 16) ~= 0 then
		mem.w8(ptr + mem.V_HORN, 1)
	end
	local vclass = mem.u32(ptr + mem.V_CLASS)
	if s.doors then
		if vclass == 0 or vclass == 1 or vclass == 2 then
			r.hadDmg = true
			W.applyCarDamage(ptr,h,s,r)
		end
	elseif r.hadDmg then
		-- An intact panel or latched door must not repair tyres or reset fire.
		r.hadDmg=W.applyCarDamage(ptr,h,proj.undamaged,r)
	end
	if vclass<=2 and (a.doorAng or b.doorAng) then
		rides.applyChecks(ptr,s.checks)
		proj.applyDoorMotion(r,a,b,k)
	end
	if a.th ~= nil and b.th ~= nil then
		mem.wf32(ptr + mem.V_TURRET_H, lerpAngle(a.th, b.th, k))
		mem.wf32(ptr + mem.V_TURRET_V, lerp(a.tv, b.tv, k))
	elseif s.th ~= nil then
		mem.wf32(ptr + mem.V_TURRET_H, s.th)
		mem.wf32(ptr + mem.V_TURRET_V, s.tv)
	end
	local wantTr = s.trailer or 0
	if wantTr ~= 0 then
		local tr = ents[wantTr]
		if tr and tr.handle and tr.ptr and valid(tr) then
			if r.trailerId ~= wantTr or mem.u32(ptr + mem.V_TRAILER) ~= tr.ptr then
				if r.trailerId and r.trailerId ~= 0 and r.trailerId ~= wantTr then
					local old = ents[r.trailerId]
					if old and old.handle and valid(old) then call('detachTrailerFromCab', old.handle, h) end
				end
				call('attachTrailerToCab', tr.handle, h)
				r.trailerId = wantTr
			end
		end
	elseif r.trailerId and r.trailerId ~= 0 then
		local old = ents[r.trailerId]
		if old and old.handle and valid(old) then
			call('detachTrailerFromCab', old.handle, h)
		else
			local curTr = mem.u32(ptr + mem.V_TRAILER)
			if curTr ~= 0 then
				local th = mem.handleOf(mem.VEH_POOL, mem.VEH_SIZE, curTr)
				if th then call('detachTrailerFromCab', th, h) end
			end
		end
		r.trailerId = 0
	end
	if s.wheels ~= nil then
		local curW = readWheels(ptr)
		local burstHere = r.wheels ~= nil and bit.band(curW, bit.bnot(r.wheels)) or 0
		if burstHere ~= 0 then
			net:sendReliable(P.EVENT, P.writer(24):u8(P.EV_CARWHEELS):f32(s.x):f32(s.y):f32(s.z):u32(r.id):u8(burstHere):string())
			r.wheels, r.wheelsHold = curW, clock() + 2000
		elseif curW ~= s.wheels and clock() > (r.wheelsHold or 0) then
			applyWheels(ptr, h, curW, s.wheels)
			r.wheels = s.wheels
		else
			r.wheels = curW
		end
	end
	if engine and vclass == 3 then call('setHeliBladesFullSpeed', h) end
	if s.fuelFlag ~= nil and mem.matrix(ptr) then
		local curF = mem.f32(ptr + 5)
		if curF ~= curF or curF < 0 then curF = 0 elseif curF > 10000 then curF = 10000 end
		if r.fuel ~= nil and curF > r.fuel + 1.0 then
			local fl = mem.u8(ptr + 4)
			net:sendReliable(P.EVENT, P.writer(24):u8(P.EV_CARFUEL):f32(s.x):f32(s.y):f32(s.z):u32(r.id):u8(fl):f32(curF):string())
			r.fuelFlag, r.fuel, r.fuelHold = fl, curF, clock() + 2000
		elseif clock() > (r.fuelHold or 0) then
			mem.w8(ptr + 4, s.fuelFlag)
			mem.wf32(ptr + 5, s.fuel)
			r.fuelFlag, r.fuel = s.fuelFlag, s.fuel
		end
	end
	syncCarBytes(r, ptr, s)
end

-- A bag, turret or mission prop can be visible but non-solid. Preserve the
-- source flags even when the native attach/detach opcodes change them.
function proj.objectFlags(ptr,h,s)
	local desired=s.flags or (s.to~=0 and 0x80 or 0x81)
	local addr=ptr+mem.E_FLAGS
	local flags=mem.u8(addr)
	if bit.band(flags,1)~=bit.band(desired,1) then
		call('setObjectCollision',h,bit.band(desired,1)~=0)
		flags=mem.u8(addr)
	end
	if bit.band(flags,0x80)~=bit.band(desired,0x80) then
		mem.w8(addr,bit.bor(bit.band(flags,0x7f),bit.band(desired,0x80)))
	end
	if s.scale and math.abs(mem.f32(ptr+0x15c)-s.scale)>0.0006 then
		call('setObjectScale',h,s.scale)
	end
end

function proj.detachProp(r)
	-- 0682 takes release impulse, not the position in the world.
	if mem.u32(r.ptr+mem.PH_ATTACHED)~=0 then call('detachObject',r.handle,0,0,0,false) end
	mem.setVel(r.ptr,0,0,0)
	mem.setTurn(r.ptr,0,0,0)
	r.stuckTo,r.attachment,r.track=nil,nil,nil
end

local function driveCopyObj(r, a, b, k, over)
	local ptr, h = r.ptr, r.handle
	local s = (k >= 0.5) and b or a
	local wantArea = s.area or 0
	if mem.u8(ptr + mem.E_AREA) ~= wantArea then
		mem.w8(ptr + mem.E_AREA, wantArea)
		mem.syncRW(ptr)
	end
	if s.to ~= 0 then
		local tr = ents[s.to]
		local th = tr and tr.handle
		if tr and tr.mine and tr.key == 0 then th = PLAYER_PED end
		local ready = tr and th and ((tr.mine and tr.key == 0) or ((tr.made or tr.mine) and valid(tr)))
		if ready and (tr.kind==P.VEH or tr.kind==P.PED) then
			local old = r.attachment
			if r.stuckTo ~= s.to or not old or old.ox~=s.ox or old.oy~=s.oy or old.oz~=s.oz
				or old.ax~=s.ax or old.ay~=s.ay or old.az~=s.az or mem.u32(ptr + mem.PH_ATTACHED) ~= tr.ptr then
				if r.stuckTo then proj.detachProp(r) end
				proj.objectFlags(ptr,h,s)
				if tr.kind == P.VEH then
					call('attachObjectToCar', h, th, s.ox, s.oy, s.oz, math.deg(s.ax), math.deg(s.ay), math.deg(s.az))
				else
					call('attachObjectToChar', h, th, s.ox, s.oy, s.oz, math.deg(s.ax), math.deg(s.ay), math.deg(s.az))
				end
				if mem.u32(ptr+mem.PH_ATTACHED)==tr.ptr then
					r.stuckTo,r.attachment,r.track=s.to,s,nil
				end
			end
			proj.objectFlags(ptr,h,s)
			if r.stuckTo then return end
		end
	end
	if r.stuckTo then
		proj.detachProp(r)
		call('setObjectCoordinates',h,s.x,s.y,s.z)
	end
	proj.objectFlags(ptr,h,s)
	local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
	if dx * dx + dy * dy + dz * dz > 40 * 40 then
		mem.setInterpBasis(ptr, b, b, 1)
		mem.setPos(ptr, b.x, b.y, b.z)
	else
		mem.setInterpBasis(ptr, a, b, k)
		mem.setPos(ptr, motion.position(r,a,b,k,over))
	end
	mem.syncRW(ptr)
end

local function driveCopyPickup(r, now)
	if r.taken then return end
	if truthy(call('hasPickupBeenCollected', r.handle)) then
		r.taken = true
		net:sendReliable(P.TAKE, P.writer(8):u32(r.id):string())
		local s = r.samples[#r.samples]
		if s then W.pickedUp(s.x, s.y, s.z, r.model or 0) end
		return
	end
	-- Zombie Andreas may place its own copy of this loot after ours was made;
	-- keep one, or the same loot can be taken twice.
	if now < (r.twinAt or 0) then return end
	r.twinAt = now + 1000
	local s = r.samples[#r.samples]
	local base = s and findTwin(s.x, s.y, s.z, r.model)
	if base then
		call('removePickup', r.handle)
		if copyPtr[r.ptr]==r then copyPtr[r.ptr]=nil end
		r.twin, r.ptr, r.handle = true, base, nil
	end
end

local function driveCopies(now)
	proj.camera()
	local srvNow = W.serverNow()
	local crowdNow=motion.crowdClock(srvNow)
	local made, budget = 0, 6
	for _, r in pairs(ents) do
		if r.copy and r.samples and #r.samples > 0 then
			if r.claiming and now - r.claiming > 1500 then
				r.claiming = nil
				if r.ptr and valid(r) then mem.physFlag(r.ptr, mem.PF_DONT_APPLY_SPEED, true) end
			end
			if r.made and not alive(r) then
				if r.kind == P.PICKUP then
					if not r.twinPeer or r.twinPeer.taken then r.taken = true end
					r.twinPeer=nil
				end
				dropLocal(r)
			end
			if not r.made and not r.taken and not deadAt and budget > 0 and (not r.retryAt or now >= r.retryAt)
				and (r.kind~=P.PED or motion.readyPed(r,srvNow)) then
				budget = budget - 1
				W.stage, W.stageRec = 'make', r
				local ok, err = pcall(makeCopy, r, r.samples[#r.samples])
				if not ok then
					r.retryAt = now + 3000
					if not r.warned then
						r.warned = true
						log('копия ' .. tostring(r.id) .. ': ' .. tostring(err))
					end
				end
			end
			if r.made then made = made + 1 end
			if r.made and r.ptr and not r.twin and not r.claiming then
				W.stage, W.stageRec = 'drive', r
				local sampleNow=r.ordinary and crowdNow or srvNow
				local a, b, k, over = motion.sample(r.samples, motion.time(r, sampleNow, pingMs))
				local ok, err
				if r.kind == P.PED then
					ok, err = pcall(driveCopyPed, r, a, b, k, over)
					if ok and r.made and r.ptr and valid(r) then proj.clip(r) end
				elseif r.kind == P.VEH then
					ok, err = pcall(W.applyRide, r, a, b, k, over)
				elseif r.kind == P.OBJECT then
					ok, err = pcall(driveCopyObj, r, a, b, k, over)
				else
					ok, err = pcall(driveCopyPickup, r, now)
				end
				if not ok and not r.warned then
					r.warned = true
					log('копия ' .. tostring(r.id) .. ': ' .. tostring(err))
				end
			end
		end
	end
	stats.copies = made
end

-- The game moves things after scripts run. Put copies back right before
-- the frame is drawn using the exact same interpolation as driveCopies,
-- touching only transform memory (no opcodes or network I/O in Present).
function W.beforePresent()
	if not W.live or deadAt or mem.playerPed() == 0 then return end
	local srvNow = W.serverNow()
	for _, r in pairs(ents) do
		if r.copy and r.made and r.ptr and r.samples and #r.samples > 0 and not r.inCar and not r.awaitCar and not r.seatBusy and not r.claiming and not r.twin and not r.carAct and valid(r) then
			if r.kind == P.PED or (r.kind == P.VEH and not r.exploded) or (r.kind == P.OBJECT and not r.stuckTo) then
				-- Do not run a second integration step for a zombie between
				-- simulating the hitbox and applying the final transform.
				local same=r.ordinary and not r.deadDone and r.poseAt and r.track and
					r.track.at==r.poseAt and not r.samples[#r.samples].dead
				local a, b, k, over = motion.sample(r.samples, same and r.poseTime or motion.time(r, srvNow, pingMs))
				if r.kind == P.VEH then
					poseCopyVeh(r, a, b, k, over)
				elseif r.kind==P.PED and r.deadDone then
					proj.followBody(r,a,b,k,over)
				elseif r.kind == P.PED then
					local x,y,z,heading
					if same then
						x,y,z,heading=r.track.x,r.track.y,r.track.z,lerpAngle(a.h,b.h,k)
					else
						x,y,z,heading=proj.copyPedPose(r,a,b,k,over)
					end
					mem.setPos(r.ptr, x, y, z)
					mem.setHeadingMatrix(r.ptr, heading)
					mem.syncRW(r.ptr)
					if r.jetObject then proj.fitJet(r) end
				else
					local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
					if dx * dx + dy * dy + dz * dz > 40 * 40 then
						mem.setInterpBasis(r.ptr, b, b, 1)
						mem.setPos(r.ptr, b.x, b.y, b.z)
					else
						mem.setInterpBasis(r.ptr, a, b, k)
						mem.setPos(r.ptr, motion.position(r,a,b,k,over))
					end
					mem.syncRW(r.ptr)
				end
			end
		end
	end
end

-- hits arriving for things we own -------------------------------------------

-- The setCharHealth fallback leaves the game no damager, so the death report
-- falls back on the last networked hit on the local player or the car they
-- sit in.
local lastHit = {id = 0, weapon = 0, at = -1e9}

-- Zombie Andreas keeps the player invulnerable to the engine (CPhysical
-- +0x40 bit 0x100000) and counts damage itself, so a networked hit makes no
-- damage event there and nothing reacts. Flinch from where it came, upper
-- body only so control stays.
local HIT_ANIMS = {'HIT_front', 'HIT_L', 'HIT_back', 'HIT_R'}

local function flinch(r, h, by, weapon)
	local ft = weapons.fireType(weapon)
	if (ft ~= 0 and ft ~= 1) or mem.pedInCar(r.ptr) ~= 0 then return end
	local now = clock()
	if r.flinchAt and now - r.flinchAt < 300 then return end
	r.flinchAt = now
	local q = 0
	if by ~= 0 then
		local x, y = mem.pos(r.ptr)
		local ax, ay = mem.pos(by)
		local rel = (math.atan2(-(ax - x), ay - y) - mem.heading(r.ptr)) % TWO_PI
		q = math.floor((rel + math.pi / 4) / (math.pi / 2)) % 4
	end
	call('taskPlayAnimSecondary', h, HIT_ANIMS[q + 1], 'PED', 8.0, false, false, false, false, -1)
end

-- Death restarts the Zombie Andreas run and clears the pools. Copies that
-- other players' peds sat in break that restart (d3d9 crash after dying in a
-- car another player drove), so let it run on a world as single player has
-- it; copies come back from their samples after the respawn.
local function clearCopies(pp)
	flushPendingDel(clock(), true)
	local seat = mem.pedInCar(pp)
	for _, r in pairs(ents) do
		if r.copy and r.made and not (r.kind == P.VEH and r.ptr == seat) then dropLocal(r, false, true) end
	end
end

local npcDmg = {shieldUntil = 0, shieldOn = false, wasDead = false}

function W.grantSpawnShield(ms)
	local t = (clock and clock() or 0) + (ms or 3000)
	if t > npcDmg.shieldUntil then npcDmg.shieldUntil = t end
end

function W.setGod(on)
	npcDmg.god = on and true or false
	if proj.a3d and proj.a3d.setGodMode then pcall(proj.a3d.setGodMode, npcDmg.god and 1 or 0) end
	if not npcDmg.god and not npcDmg.shieldOn and mem.playerPed() ~= 0 then
		call('setCharProofs', PLAYER_PED, false, false, false, false, false)
	end
end
function W.isGod() return npcDmg.god == true end

-- Full invulnerability during world loading/respawn + 3 seconds after entering
-- the world so zombies or explosions never instakill before the player can move.
function W.updateSpawnShield(now, inWorld, loading, dead)
	if dead then
		npcDmg.wasDead = true
		npcDmg.shieldOn = false
		return
	end
	if loading or not inWorld then
		npcDmg.shieldUntil = now + 3000
	elseif npcDmg.wasDead then
		npcDmg.wasDead = false
		if now + 3000 > npcDmg.shieldUntil then npcDmg.shieldUntil = now + 3000 end
	end
	local pp = mem.playerPed()
	if pp == 0 or mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, PLAYER_PED) ~= pp then
		npcDmg.shieldOn = false
		return
	end
	if npcDmg.god then
		call('setCharProofs', PLAYER_PED, true, true, true, true, true)
		local maxHp = math.max(100, mem.f32(pp + mem.P_MAXHP))
		if mem.f32(pp + mem.P_HEALTH) < maxHp then
			mem.wf32(pp + mem.P_HEALTH, maxHp)
		end
		if mem.u32(pp + mem.P_FIRE) ~= 0 then
			local px, py, pz = mem.pos(pp)
			if px then call('extinguishFireAtPoint', px, py, pz, 2.5) end
		end
		npcDmg.shieldOn = true
		return
	end
	local want = W.extractionState() or now < npcDmg.shieldUntil
	if want then
		call('setCharProofs', PLAYER_PED, true, true, true, true, true)
		npcDmg.shieldOn = true
	elseif npcDmg.shieldOn then
		call('setCharProofs', PLAYER_PED, false, false, false, false, false)
		npcDmg.shieldOn = false
	end
end

-- 81.9e ZMB_DMG rolls damage on the victim, not on the attacking player's proxy.
-- Use the same input as opcode 031D (unarmed) when that thread is running.
-- It consumes the flag once via 0467 and handles armour, resistance, falls
-- and the hit window. Never install a foreign ped pointer on the victim.
function proj.nativeBite(ptr,now)
	local thread=npcDmg.bites
	if thread==nil or now>npcDmg.bitesCheck then
		local s=mem.u32(mem.ACTIVE_SCRIPTS)
		thread=false
		for i=1,4000 do
			if s==0 then break end
			if mem.u32(s+8)==0x5f626d7a and bit.band(mem.u32(s+12),0xffffff)==0x676d64 then
				thread=true
				break
			end
			s=mem.u32(s)
		end
		npcDmg.bites,npcDmg.bitesCheck=thread,now+1000
	end
	if not thread then return false end
	mem.w8(ptr+mem.P_HIT_WEAPON,0)
	return true
end

function proj.zombieDamage(base, ptr)
	if base == 0 then return nil end
	local lo, hi = mem.i32(base + 0xBCA4), mem.i32(base + 0xBCA8)
	local resist = mem.f32(base + 0xBC84)
	if lo < 0 or hi <= 0 or hi < lo or hi > 500 or not (resist >= 0 and resist <= 1) then return nil end
	local roll = hi == lo and lo or math.random(lo, hi - 1)
	local bonus = mem.f32(ptr + mem.P_ARMOUR) > 0 and 0.30 or 0
	return math.max(0, roll - math.floor(roll * resist + bonus))
end

-- 81.9e Witch.txt: difficulty protection precedes the Last Chance perk.
function proj.witchSurvival(base, hp)
	if mem.i32(base + 0xF040) ~= 0 then return nil end
	local easy = mem.i32(base + 0xBC80) == 1
	local normal = mem.i32(base + 0xBF30) == 1
	local custom = mem.i32(base + 0xBF44) == 1
	if not (easy or normal or custom) then return nil end
	local threshold = (normal or mem.i32(base + 0x3E4) == 1) and 30 or 60
	if custom then threshold = mem.i32(base + 0x3E8) end
	if threshold > 0 and hp > threshold then return threshold end
	if easy and hp > 30 then return 30 end
end

function proj.lastChance(base)
	if mem.i32(base + 0xDC50) ~= 1 or mem.i32(base + 0xDBBC) ~= 0
		or mem.i32(base + 0xDDBC) ~= 0 then return false end
	local ip = base + 0x40B852
	if mem.u16(ip) ~= 0x03A4 or mem.u32(ip + 3) ~= 0x5F54534C then return false end
	return tonumber(mem.startScript(ip)) ~= 0
end

-- Only the victim owns player physics. Do not push the attacker's proxy.
function proj.specialImpact(sp, ar, ptr, base)
	if base == 0 or not ar.copy or not ar.made or ar.deadDone or not valid(ar)
		or mem.pedInCar(ptr) ~= 0 or mem.u8(ar.ptr + mem.E_AREA) ~= mem.u8(ptr + mem.E_AREA)
		or mem.i32(base + 0xD0C8) ~= 0 then return 0 end
	local x,y,z = mem.pos(ptr)
	local ax,ay,az = mem.pos(ar.ptr)
	if not x or not ax or math.abs(z - az) > 2 then return 0 end
	local dx,dy = x - ax, y - ay
	local dist = math.sqrt(dx * dx + dy * dy)
	if dist > 3 then return 0 end
	local hp = mem.f32(ptr + mem.P_HEALTH)
	local armour = mem.f32(ptr + mem.P_ARMOUR)
	local damage
	if sp == 4 then
		local left = proj.witchSurvival(base, math.floor(hp))
		if left then
			call('setCharHealth', PLAYER_PED, left)
			return 0
		end
		damage = hp + armour
	else
		local amount = mem.i32(base + (sp == 1 and 0xBCD8 or 0xBCE0))
		local resist = mem.f32(base + 0xBC84)
		if amount < 0 or amount > 9999 or not (resist >= 0 and resist <= 1) then return nil end
		local factor = sp == 1 and (0.85 + math.random() * 0.30) or 1
		damage = math.max(0, math.floor(amount * (factor - resist)))
	end
	if damage >= hp and proj.lastChance(base) then
		call('setCharHealth', PLAYER_PED, 30)
		return 0
	end
	if sp ~= 4 and damage < hp + armour and dist > 0.001 then
		call('taskFallAndGetUp', PLAYER_PED, false, 100)
		npcDmg.launch = {ptr=ptr, tank=sp == 1, x=dx/dist, y=dy/dist, at=clock()}
	end
	return damage
end

function proj.advanceLaunch(now)
	local t = npcDmg.launch
	if not t or now <= t.at then return end
	npcDmg.launch = nil
	if now - t.at > 400 or t.ptr ~= mem.playerPed() or mem.pedInCar(t.ptr) ~= 0
		or mem.f32(t.ptr + mem.P_HEALTH) <= 0 or npcDmg.god or now < npcDmg.shieldUntil then return end
	-- Tank.txt uses two SET_CHAR_VELOCITY calls, separated by a 50 ms wait.
	local speed, lift = 19, 12
	if t.tank and not t.second then
		speed, lift = 30, 150
		t.at, t.second = now + 49, true
		npcDmg.launch = t
	elseif t.tank then
		speed, lift = 20, 30
	end
	if t.tank then
		local x,y,z=mem.pos(t.ptr)
		if x and not truthy(call('isLineOfSightClear',x,y,z,x,y,z+12,true,false,false,true,false)) then lift=3 end
	end
	call('setCharVelocity', PLAYER_PED, t.x * speed, t.y * speed, lift)
end

function W.onHit(rd)
	local target, attacker, weapon = rd:u32(), rd:u32(), rd:u8()
	local damage = rd:u16() / 10
	local piece,action=rd:u8(),rd:u8()
	if rd.bad or not W.live then return end
	local r = ents[target]
	if not r or not r.mine or not r.ptr or not valid(r) then return end
	if action==1 then
		rd:u16()
		local hp,armour,model=rd:f32(),rd:u8(),rd:u16()
		if rd.bad or r.key==0 or mem.model(r.ptr)~=model or not (hp>=0 and hp<=100000) then return end
		-- One authoritative result, never replay the same delayed bullet twice.
		if r.kind==P.PED then
			mem.wf32(r.ptr+mem.P_ARMOUR,math.min(armour,mem.f32(r.ptr+mem.P_ARMOUR)))
			if hp<mem.f32(r.ptr+mem.P_HEALTH) then call('setCharHealth',r.handle,hp) end
			if hp>0 then
				pcall(camp.onHit,r.ptr,attacker,clock())
				aggro.hit(r,ents[attacker],clock())
			end
		elseif r.kind==P.VEH and hp<mem.f32(r.ptr+mem.V_HEALTH) then
			mem.wf32(r.ptr+mem.V_HEALTH,hp)
			if hp<=0 then call('explodeCar',r.handle) end
		end
		r.last,r.sentAt=nil,0
		return
	end
	if r.key == 0 and (W.extractionState() or npcDmg.god or clock() < npcDmg.shieldUntil) then return end
	local ar = ents[attacker]
	if r.key==0 and attacker>=P.FIRST_WORLD_ID and weapon<=15
		and (not ar or not ar.made or not ar.copy or ar.awaitCar or not valid(ar)) then return end
	local by = (ar and ar.ptr) or 0
	if action>=2 then
		if not proj.versus or not ar or not ar.copy or not ar.made or not valid(ar)
			or r.kind~=P.PED or not players[attacker] or players[attacker].paused then return end
		if r.key==0 then
			if mem.infected(mem.scmBase()) or action==3 then return end
			damage=proj.specialImpact(action-1,ar,r.ptr,mem.scmBase()) or damage
			if damage<=0 then return end
		else
			versus.react(r,ar,action,call)
		end
	end
	if attacker ~= 0 and (r.key == 0 and attacker < P.FIRST_WORLD_ID or r.ptr == mem.pedInCar(mem.playerPed())) then
		lastHit.id, lastHit.weapon, lastHit.at = attacker, weapon, clock()
	end
	if attacker ~= 0 and attacker < P.FIRST_WORLD_ID then
		if r.key == 0 or (r.kind == P.PED and inSquad(r.ptr)) or (r.kind == P.VEH and r.ptr == mem.pedInCar(mem.playerPed())) then
			markHostile(attacker, clock(), damage)
		end
	end
	if r.kind == P.PED then
		local remoteNpcOnMe = (r.key == 0 and attacker >= P.FIRST_WORLD_ID)
		if remoteNpcOnMe then
			local nowH = clock()
			-- In Versus ignore friendly zombie hits on an infected player
			-- and friendly human-squad hits on a human player.
			local base = mem.scmBase()
			if mem.versus(base) and ar then
				local attZmb = (ar.ptr and ar.ptr ~= 0 and mem.u32(ar.ptr + mem.P_TYPE) == 23)
					or (ar.spawn and #ar.spawn >= 5 and ar.spawn:byte(5) > 0)
				local localInf = mem.infected(base)
				if (localInf and attZmb) or (not localInf and not attZmb and ar.ptr and ar.ptr ~= 0 and mem.u32(ar.ptr + mem.P_TYPE) == 26) then
					return
				end
			end
			local spawn = ar and ar.spawn
			local special = spawn and spawn:byte(5) or 0
			local ordinary = weapon == 0 and special == 0 and spawn and spawn:byte(1) == 23
			local isGun = weapons.fireType(weapon) == 1
			-- A fighter's follow-up cannot cancel a different fighter's
			-- strike or an infected leap. Discard retries that arrived after
			-- the fight, and never play a hit by a dead or distant copy.
			if ordinary then
				if rd:left()==6 then
					rd:u16()
					local nowS=W.serverNow()
					if nowS-motion.unwrap(rd:u32(),nowS)>850 then return end
				end
				local x,y,z=mem.pos(r.ptr)
				local sx,sy,sz=mem.pos(ar.ptr)
				if ar.deadDone or not sx or not x or (x-sx)^2+(y-sy)^2>3.2^2 or math.abs(z-sz)>2.7
					or mem.u8(r.ptr+mem.E_AREA)~=mem.u8(ar.ptr+mem.E_AREA) then return end
				if ar.biteAt and nowH-ar.biteAt<350 then return end
				ar.biteAt=nowH
				lastHit.id,lastHit.weapon,lastHit.at=attacker,weapon,nowH
				if proj.nativeBite(r.ptr,nowH) then return end
			else
				local source=ar or npcDmg
				local key=isGun and 'gunHitAt' or 'meleeHitAt'
				if nowH-(source[key] or 0)<(isGun and 350 or 650) then return end
				source[key]=nowH
				lastHit.id,lastHit.weapon,lastHit.at=attacker,weapon,nowH
			end
			-- Damage is not a second animation event. Follow the owner even during impact.
			piece = 3
			local maxHp = math.max(100, mem.f32(r.ptr + mem.P_MAXHP))
			local slot = weapons.slot(weapon)
			local absCap = isGun and ((slot == 3 or slot == 6) and 14 or 9) or 14
			local fracCap = isGun and 0.08 or 0.10
			local mult = isGun and 0.65 or 0.70
			local effect
			if weapon == 0 and (special == 1 or special == 3 or special == 4) then
				effect = proj.specialImpact(special, ar, r.ptr, base)
			end
			damage = effect or (ordinary and proj.zombieDamage(base, r.ptr)) or math.min(damage * mult, math.min(absCap, maxHp * fracCap))
			if damage <= 0 then return end
		end
		if r.key ~= 0 then
			pcall(camp.onHit, r.ptr, attacker, clock())
			aggro.hit(r,ar,clock())
		end
		local before = mem.f32(r.ptr + mem.P_HEALTH) + mem.f32(r.ptr + mem.P_ARMOUR)
		local lethal = r.key == 0 and damage >= before - 0.5
		if lethal then
			-- A full native restart destroys the pool. Arena lives retain
			-- the pool and all ongoing tasks, even after a lethal remote hit.
			if not W.arenaLife() then pcall(clearCopies, r.ptr) end
			mem.wf32(r.ptr + mem.P_ARMOUR, 0)
			call('setCharHealth', PLAYER_PED, 0)
			return
		end
		local ok = false
		-- Apply remote NPC and PvP damage on the local player directly (skip
		-- generateDamageEvent so ZA's ZMB_DMG / DMG_PRC scripts never double-dip
		-- bonus script damage on top).
		if r.key ~= 0 and not (players[attacker] and inSquad(r.ptr) and not isHostilePlayer(attacker, clock())) then
			ok = pcall(mem.generateDamageEvent, r.ptr, by, weapon, math.max(1, math.floor(damage + 0.5)), piece, 0)
		end
		local after = mem.f32(r.ptr + mem.P_HEALTH) + mem.f32(r.ptr + mem.P_ARMOUR)
		if not ok or after >= before - 0.1 then
			local h = r.key == 0 and PLAYER_PED or call('getCharPointerHandle', r.ptr)
			local ar2 = mem.f32(r.ptr + mem.P_ARMOUR)
			local left = damage
			if ar2 > 0 then
				local take = math.min(ar2, left)
				mem.wf32(r.ptr + mem.P_ARMOUR, ar2 - take)
				left = left - take
			end
			local hp = mem.f32(r.ptr + mem.P_HEALTH) - left
			if h then
				call('setCharHealth', h, math.max(0, math.floor(hp)))
				if hp > 0 then
					if r.key ~= 0 or not npcDmg.launch then flinch(r, h, by, weapon) end
					if r.key == 0 then
						local ft = weapons.fireType(weapon)
						if ft == 0 or ft == 1 then
							local x, y, z = mem.pos(r.ptr)
							shotB[0], shotB[1], shotB[2] = x, y, z + 0.35
							local dx, dy, dz = 0, 0, 0.2
							if by ~= 0 then
								local ax, ay, az = mem.pos(by)
								dx, dy, dz = unit(x - ax, y - ay, z - az)
							end
							shotBack[0], shotBack[1], shotBack[2] = dx, dy, dz
							addBlood(G_FX, shotB, shotBack, 6, 1.0)
						end
					end
				end
			end
		end
	elseif r.kind == P.VEH then
		local hp = mem.f32(r.ptr + mem.V_HEALTH)
		local dmg = math.min(damage, 350)
		local newHp = math.max(0, hp - dmg)
		mem.wf32(r.ptr + mem.V_HEALTH, newHp)
		if newHp <= 0 and hp > 0 and r.handle and valid(r) then
			call('explodeCar', r.handle)
		end
	end
end

-- Someone picked up our loot. It is gone here too and nobody gets it twice.
function W.onTake(rd)
	local id, key = rd:u32(), rd:u32()
	if rd.bad then return end
	local r = mine[key]
	if not r or r.kind~=P.PICKUP or (id~=0 and r.id~=id) or (id==0 and not r.pending) then return end
	if r.ptr and r.handle and mem.u16(r.ptr+0x1A)==math.floor(r.handle/65536)%65536 then
		call('removePickup', r.handle)
	end
	if byPtr[r.ptr]==r then byPtr[r.ptr]=nil end
	mine[key]=nil
	if r.id and ents[r.id]==r then ents[r.id]=nil end
end

-- per frame -------------------------------------------------------------------

local lastClaim = {}

local function claimSeat(now)
	local pp = mem.playerPed()
	if pp == 0 then return end
	local car = mem.pedInCar(pp)
	if car == 0 or mem.u32(car + mem.V_DRIVER) ~= pp then return end
	local r = byPtr[car]
	if not r or not r.copy or not r.id or rides.blocked(r) then return end
	if not r.claiming then
		r.claiming = now
		mem.physFlag(car, mem.PF_DONT_APPLY_SPEED, false)
	end
	if lastClaim[r.id] and now - lastClaim[r.id] < 800 then return end
	lastClaim[r.id] = now
	local h = call('getVehiclePointerHandle', car)
	r.claimKey = 2 * KIND + (h or 0) % KIND
	net:sendReliable(P.CLAIM, P.writer(8):u32(r.id):u32(r.claimKey):string())
end

-- Local NPC/zombie damage is already mitigated natively by ZA's HUD_SYS
-- (Hud System.txt:5007-5064 PLAYER_RESIST_MULT); never refund HP on top of it.

-- The SCM can apply damage directly without leaving a native hit source on
-- the proxy. Observe the original attack, never start an extra animation.
function proj.scriptedImpacts(now)
	local base = mem.scmBase()
	if base == 0 then return end
	proj.initNamedAnims()
	for h, sp in pairs(spec.map) do
		if sp ~= 2 then
			local ptr = mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, h)
			local r = ptr and byPtr[ptr]
			if r and r.mine and r.id and r.handle == h and mem.f32(ptr + mem.P_HEALTH) > 0 then
				local swing
				for _, a in ipairs(mem.anims(ptr, anims)) do
					if a.hash == proj.namedHashes[12] and a.delta >= 0 and a.blend > 0.05 then
						swing = a
						break
					end
				end
				if not swing then
					r.attackTime, r.attackSent, r.attackTarget = nil, nil, nil
				else
					if not r.attackTime or swing.time < r.attackTime then
						r.attackSent, r.attackTarget = false, nil
						for i = 0, 19 do
							local slot = base + spec.ARRAYS[sp] + i * 4
							if mem.i32(slot) == h then
								local target = mem.i32(slot + 0x54)
								r.attackSlot = slot
								r.attackTarget = copyPtr[mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, target)]
								break
							end
						end
					end
					r.attackTime = swing.time
					local pr = r.attackTarget
					if not r.attackSent and pr and (sp ~= 4 or swing.time >= 0.175) then
						r.attackSent = true
						local p = players[pr.id]
						if p and not p.paused and pr.copy and pr.made and not pr.deadDone and valid(pr)
							and mem.i32(r.attackSlot + 0x54) == pr.handle and mem.i32(r.attackSlot + 0xFC) == 0
							and mem.pedInCar(pr.ptr) == 0 and mem.u8(pr.ptr + mem.E_AREA) == mem.u8(ptr + mem.E_AREA)
							and now - (r.impactAt or -1e9) >= 650 then
							local x,y,z = mem.pos(ptr)
							local px,py,pz = mem.pos(pr.ptr)
							if x and px and (px-x)^2 + (py-y)^2 <= 4 and math.abs(pz-z) <= 2 then
								sendHit(pr.id, r.id, 0, proj.specialDamage(sp), 3)
								r.impactAt = now
							end
						end
					end
				end
			end
		end
	end
end

function proj.specialDamage(sp)
	return (sp == 1 and 15) or (sp == 3 and 12) or (sp == 4 and 15) or 10
end

local function watchDeath(now)
	local pp = mem.playerPed()
	if pp == 0 then return end
	local dead = mem.f32(pp + mem.P_HEALTH) <= 0 or truthy(call('isCharDead', PLAYER_PED))
	if not dead then livedAt = livedAt or now end
	if dead and not deadAt and livedAt and now - livedAt > 3000 then
		deadAt = now
		if proj.versus then versus.stop(byPtr[pp]) end
  esc.sent,esc.cancelled=false,true
  local by = mem.u32(pp + mem.P_HIT_BY)
		local br = by ~= 0 and byPtr[by]
		local killer = (br and br.id) or 0
		local weapon = mem.i32(pp + mem.P_HIT_WEAPON) % 256
		if killer == 0 and weapon ~= 53 and weapon ~= 54 and now - lastHit.at < 10000 then killer, weapon = lastHit.id, lastHit.weapon end
		local death = P.writer(272):u8(P.EV_DEATH):u32(killer):u8(weapon)
		-- GTA can clear the driver's vehicle pointer in the same frame
		-- as an explosion. The previous scan still knows that seat.
		local ride = byPtr[mem.pedInCar(pp)]
		if not ride then
			for _,v in pairs(mine) do
				if v.kind == P.VEH and v.lastCar == pp then ride=v; break end
			end
		end
		if ride and ride.kind == P.VEH and ride.mine and ride.id and valid(ride) then
			local ok, snapshot=pcall(vehBlob,ride.ptr)
			if ok and snapshot then death:u32(ride.id):blob(snapshot) end
		end
		net:sendReliable(P.EVENT,death:string())
		-- Keep the final player pose even though the regular world scan is
		-- suspended until respawn. Do not re-announce lost NPC pool slots.
		local state = pedBlob(pp, true)
		syncStart()
		pushSync(myId, state)
		syncFlush()
		if not W.arenaLife() then pcall(clearCopies, pp) end
	elseif not dead and deadAt then
		deadAt, livedAt = nil, now
		lastHit.id, lastHit.weapon, lastHit.at = 0, 0, -1e9
		for k in pairs(pvp.hostile) do pvp.hostile[k] = nil end
	end
end

-- SALVAT sets END_SAVING on both failure and success. Only a successful
-- boarding then sets SAVESTATUS, before the (possibly long) awards sequence.
-- SALVAT has verified the icon, map and proximity, but has not started
-- the siege yet. Reserve one site on the server. An inheriting defender
-- already owns the existing call and does not send a second one.
function esc.reserve(base,now)
	if mem.i32(base+0xca1c)~=55 then esc.request=nil; return end
	if not W.live or deadAt then
		mem.wi32(base+0xca1c,0)
		esc.request=nil
	elseif esc.site then
		if esc.owner==myId then
			if esc.request then
				esc.fresh=true
				mem.wi32(base+esc.ZAMP_ON,0)
			end
			mem.wi32(base+0xca1c,56)
		else
			mem.wi32(base+0xca1c,0)
			require('zamp.ui').say(require('zamp.i18n').t('rescue_marked'),0xFFFFD060)
		end
		esc.request=nil
	elseif not esc.request then
		local pp=mem.playerPed()
		if pp==0 then return end
		local x,y,z=mem.pos(pp)
		if not x then return end
		esc.request=now
		local duration=(W.rescueSeconds or 480)*1000
		net:sendReliable(P.EVENT,P.writer(17):u8(P.EV_EVAC):f32(x):f32(y):f32(z):u32(duration):string())
	elseif now-esc.request>5000 then
		esc.request=nil
		mem.wi32(base+0xca1c,0)
		require('zamp.ui').say(require('zamp.i18n').t('rescue_retry'),0xFFFFD060)
	end
end

function esc.vehicle(base)
 return mem.fromHandle(mem.VEH_POOL,mem.VEH_SIZE,mem.i32(base+esc.CAR))
end

function esc.report(base,typ)
 if not esc.call then return false end
 local car=esc.vehicle(base)
 if not car or car==0 then return false end
 local x,y,z=mem.pos(car)
 local model=mem.model(car)
 log(('rescue call=%d event=%d route=%d vehicle=%d position=%.1f,%.1f,%.1f'):format(esc.call,typ,mem.i32(base+0xd760),model,x,y,z))
 net:sendReliable(P.EVENT,P.writer(19):u8(typ):u32(esc.call):u16(model):f32(x):f32(y):f32(z):string())
 return true
end

function esc.outcome(base)
 if esc.owner~=myId or not esc.call or deadAt or mem.i32(base+esc.ENDED)~=1 then return false end
 local p=mem.playerPed()
 if p==0 or mem.f32(p+mem.P_HEALTH)<=0 or truthy(call('isCharDead',PLAYER_PED)) then return false end
 -- SALVAT sets END_SAVING and SAVESTATUS for failure cutscenes too.
 -- The only success path seats the local player in this exact pool handle.
 if mem.i32(base+esc.FAILED)==1 or mem.i32(base+esc.ACTIVE)==0 then
  log('rescue failed, call='..tostring(esc.call))
  net:sendReliable(P.EVENT,P.writer(5):u8(P.EV_EVAC_FAILED):u32(esc.call):string())
  clearEvacBlip()
  return true
 end
 if mem.i32(base+esc.GET_IN)~=1 or not (esc.reported or esc.boarding) then return false end
 esc.pilotAboard()
 local car=mem.pedInCar(p)
 if car~=0 and car==esc.vehicle(base) and esc.report(base,P.EV_ESCAPED) then
  esc.rescued=true
  clearEvacBlip()
  return true
 end
 return false
end

function esc.transportHandle(id,model)
	local r=ents[id]
	if r and r.kind==P.VEH and r.copy and r.made and valid(r) and mem.model(r.ptr)==model then return r.handle end
	return 0
end

function esc.walkUp()
	if not esc.pickup or not esc.transport then return false end
	local x,y,z=mem.pos(mem.playerPed())
	if not x then return false end
	local u,v,w=unpack(esc.pickup)
	if esc.transportHandle(esc.transport,esc.vehicleModel)~=0 then u,v,w=mem.pos(ents[esc.transport].ptr) end
	if not u then return false end
	local d=(x-u)^2+(y-v)^2
	if d<=4.5^2 and math.abs(z-w)<=4 then return true end
	-- At the high SA pier the last few seconds are spent surfacing.
	-- Extend automatic pickup only in the water, not on the deck above.
	local boat=esc.vehicleModel==473 or esc.vehicleModel==15242 or esc.vehicleModel==15589
	return boat and d<=10^2 and math.abs(z-w)<=3 and truthy(call('isCharInWater',PLAYER_PED))
end

-- The final message contains a network ID, never a native handle. The
-- server can close the beacon before this reliable message is received.
function W.boardPassenger(id,vehicle,model,site,map)
	if esc.rescued or (esc.call and esc.call~=id) or not esc.markers[site] then return false end
	local base=mem.scmBase()
	if base==0 then return false end
	local handle=esc.transportHandle(vehicle,model)
	local order=map=='sa' and {1,6,5,2,7,3,8,0,4,9} or {2,0,1,3}
	esc.rescued=true
	clearEvacBlip()
	mem.wi32(base+0xe6e4,order[site] or 0)
	mem.wi32(base+0xf2e4,handle)
	mem.wi32(base+esc.ZAMP_ON,3)
	log(('rescue passenger call=%d vehicle=%d local=%d site=%d'):format(id,vehicle,handle,site))
	return true
end

function W.watchEscape(gear)
	local now = clock()
	local base=mem.scmBase()
	if base==0 then return end
	if esc.cueUntil and now>esc.cueUntil then
		-- A missing result or a pilot disconnect cannot leave a black screen.
		esc.cueUntil=nil
		if not esc.rescued then esc.fade(false) end
	end
	if esc.untilAt>0 and now>esc.untilAt then
		esc.cancelled=esc.sent
		clearEvacBlip()
	end
	-- The native boarding task temporarily removes weapons. Cache the last
	-- frame before it starts, including shots fired since the last autosave.
	-- The reservation is a fallback until the native task confirms the seat.
	if gear and W.live and not deadAt and esc.shared and esc.call and not esc.rescued
		and not esc.attached and not esc.pilotReported and (esc.boarding or now>=esc.etaAt-2500)
		and (esc.owner~=myId and mem.i32(base+0xf2e4)~=-1 and (not esc.boarding or esc.nearDock())
			or esc.owner==myId and mem.i32(base+0xf2ec)~=-2 and mem.i32(base+esc.ENDED)~=1) then
		esc.gear=gear(true)
	end
	ensureEvacFx()
	if mem.i32(base + esc.VERSUS) == 1 then
		esc.rescued,esc.sent=false,false
		return
	end
	if esc.rescued or esc.outcome(base) then return end
	-- Notify all players when someone calls rescue in escape/survival (not hold).
	if mem.i32(base + esc.HOLD) ~= 1 then
		esc.reserve(base,now)
		esc.handoff(base,now)
		local ms=mem.i32(base+esc.EVAC_TIMER)
		-- The arena coordinates are free once a Survival spawn is complete.
		-- Let the pier wait for the first boarding reply if the pilot is
		-- already in the water when the boat comes to a stop.
		if esc.owner==myId and esc.site and W.live then
			local hold=esc.shared and (esc.awaiting or not esc.boarding)
			mem.wi32(base+0xf2e8,hold and 1 or 0)
			-- Keep the last human inventory until the script has finished
			-- changing the actor, active slot and uniforms for the outro.
			esc.pilotWaiting=mem.i32(base+0xf2ec)==-2 or esc.boarding and mem.i32(base+esc.ENDED)==1
			if esc.pilotWaiting and esc.boarding then esc.pilotAboard() end
		else
			esc.pilotWaiting=nil
		end
		-- An expired signal on a machine that was paused must not become
		-- a second call when its local approach/boarding finally resumes.
		if esc.cancelled and esc.sent and ms>0 and mem.i32(base+esc.STARTED)==1 then
			if mem.i32(base+esc.COMING)==0 or mem.i32(base+esc.GET_IN)==1 then
				mem.wi32(base+esc.EVAC_TIMER,0)
			end
			return
		end
		if ms>30000 and mem.i32(base+esc.STARTED)==0 then
			local seconds=esc.site and math.max(1,(esc.etaAt-now)/1000) or (W.rescueSeconds or 480)
			mem.wi32(base+0xe718,math.ceil(seconds/60))
		end
		-- The approach stops the first timer at a small positive value.
		-- GET_IN_START + a fresh timer distinguish boarding from that stale value.
		if esc.owner==myId and not esc.reported and ms>10000 and ms<=30000 and now>=esc.etaAt-2000
			and mem.i32(base+esc.GET_IN)==1 and mem.i32(base+esc.COMING)==1 and mem.i32(base+esc.STARTED)==1 then
			esc.reported=esc.report(base,P.EV_BOARDING)
		end
		if esc.boarding and esc.owner==myId then
			-- A new defender may inherit a boarding deadline. Recreate
			-- the local vehicle first, then use only the remaining time.
			if mem.i32(base+esc.STARTED)==1 and ms>0 then
				esc.sent=true
				mem.wi32(base+esc.ZAMP_ON,0)
				if mem.i32(base+esc.GET_IN)==1 and ms<=30000 then
					local left=math.max(0,math.floor(esc.etaAt-now))
					if math.abs(ms-left)>400 then mem.wi32(base+esc.EVAC_TIMER,left) end
				elseif ms>=10000 then
					mem.wi32(base+esc.EVAC_TIMER,1000)
				end
			end
			return
		end
		if ms<=0 or mem.i32(base+esc.STARTED)==0 then
			esc.sent, esc.cancelled = false, false
		elseif not esc.cancelled and ms>30000 and not esc.sent and esc.site and esc.owner==myId then
			esc.sent=true
			esc.fresh=nil
			mem.wi32(base + esc.ZAMP_ON, 0)
		end
		-- SALVAT changes this same global to a separate 30 s boarding timer.
		-- Follow the deadline until SALVAT actually changes phase, even
		-- when the last 10 seconds are interrupted by water or Alt-Tab.
		if esc.sent and esc.etaAt~=0 and not esc.cancelled and ms>0 and mem.i32(base+esc.COMING)==0 then
			local remaining=math.max(500,math.floor(esc.etaAt-now))
			if math.abs(ms - remaining) > 400 then mem.wi32(base + esc.EVAC_TIMER, remaining) end
		end
	end
end

local function watchArea()
	local cur = mem.u8(zh.CURR_AREA)
	if zh.lastArea == cur then return end
	zh.lastArea = cur
	-- Refresh area visibility on all live copies when entering or exiting an
	-- interior so outdoor vehicles, peds and objects never remain invisible on exit.
	for _, r in pairs(ents) do
		if r.copy and r.made and r.ptr and valid(r) then
			local s = r.samples and r.samples[#r.samples]
			local a = (s and s.area) or 0
			if r.kind == P.VEH then
				call('setVehicleInterior', r.handle, a)
				mem.w8(r.ptr + mem.E_AREA, a)
				mem.syncRW(r.ptr)
			elseif r.kind == P.PED then
				call('setCharInterior', r.handle, a)
				mem.w8(r.ptr + mem.E_AREA, a)
				mem.syncRW(r.ptr)
				if r.blipCol and not r.deadDone then
					if a == cur then
						if not r.blip and s then
							r.blip = group.setBlip(s.x, s.y, s.z, r.blipCol, r.blipSize or 1, 2)
						end
					elseif r.blip then
						group.clearBlip(r.blip)
						r.blip = nil
					end
				end
			elseif r.kind == P.OBJECT then
				mem.w8(r.ptr + mem.E_AREA, a)
				mem.syncRW(r.ptr)
			end
		end
	end
	if cur == 0 then
		for _, r in pairs(mine) do
			if r.kind == P.VEH and r.ptr and valid(r) and mem.u8(r.ptr + mem.E_AREA) ~= 0 then
				call('setVehicleInterior', r.handle, 0)
				mem.w8(r.ptr + mem.E_AREA, 0)
				mem.syncRW(r.ptr)
			end
		end
	end
end

local function updateZoneHost()
	watchArea()
end

function W.dead() return deadAt ~= nil end

local function isCopyPtr(ptr) return copyPtr[ptr] ~= nil end

function W.onCamp(rd) camp.onMsg(rd, myId) end

-- Where W.frame is, for the stall report.
function W.where()
	local r = W.stageRec
	if (W.stage == 'make' or W.stage == 'drive') and r then
		return string.format('%s %s k%s m%s', W.stage, tostring(r.id), tostring(r.kind), tostring(r.model))
	end
	return tostring(W.stage)
end

function proj.pinClose(ptr, other, radius)
	if mem.pedInCar(ptr) ~= 0 or mem.pedInCar(other) ~= 0 or
		mem.u8(ptr + mem.E_AREA) ~= mem.u8(other + mem.E_AREA) then return false end
	local x,y,z = mem.pos(ptr)
	local a,b,c = mem.pos(other)
	return x and a and math.abs(z-c) < 1 and (x-a)^2+(y-b)^2 <= radius^2
end

-- 81.9e Hunter.txt: redirect only the wait at 3AIR_CHECK_NO (local
-- player) to 2AIR_CHECK_NO (actor 22@). Both are top-level jump loops.
function proj.hunterScript(h, now)
	local base = mem.scmBase()
	if base == 0 or mem.u32(base+0x20197F) ~= 0x00040001
		or mem.u32(base+0x2010F0) ~= 0x00040001 or mem.u32(base+0x2038BF) ~= 0x00040001
		or mem.u32(base+0x2038C6) ~= 0x206B00 then return end
	if not proj.hunterScripts or now >= proj.hunterRefresh then
		proj.hunterScripts, proj.hunterRefresh = {}, now+200
		local s,n = mem.u32(mem.ACTIVE_SCRIPTS),0
		while s ~= 0 and n < 4000 do
			if mem.u32(s+8) == 0x746E7568 and mem.u8(s+12) == 101 then
				local i = mem.i32(s+0x9C)
				if i >= 0 and i < 20 then proj.hunterScripts[mem.i32(base+0x4588+i*4)] = s end
			end
			s,n = mem.u32(s),n+1
		end
	end
	local s = proj.hunterScripts[h]
	if not s or mem.u32(s+8) ~= 0x746E7568 then return end
	local i = mem.i32(s+0x9C)
	if i >= 0 and i < 20 and mem.i32(base+0x4588+i*4)==h then
		return s,mem.u32(s+20)-base,base
	end
end

function proj.hunterOwner(r, now)
	local sc,ip,base = proj.hunterScript(r.handle,now)
	if not sc then r.pin=nil; return end
	local pr = r.pin or r.prey
	if ip == 0x2038C3 then pr = copyPtr[mem.fromHandle(mem.PED_POOL,mem.PED_SIZE,mem.i32(sc+0x94))] end
	if not pr then r.pin=nil; return end
	local player = players[pr.id]
	local last = pr.samples and pr.samples[#pr.samples]
	local ok = player and not player.paused and pr.copy and pr.made and not pr.deadDone and not (last and last.infected)
		and ents[pr.id] == pr and valid(pr) and last and not last.dead
		and W.serverNow()-last.t < 1000 and mem.f32(r.ptr + mem.P_HEALTH)>0
		and not call('isCharInWater',pr.handle)
	if ip == 0x2038C3 then
		if not player then r.pin=nil;return end
		if not ok or last.pin==r.id or not proj.pinClose(r.ptr,pr.ptr,1.2)
			or (r.pin and mem.f32(r.ptr+mem.P_HEALTH)<r.pinHp) then
			-- HUNTER2_CANCEL releases the original sound, collision and tasks.
			mem.w32(sc+20,base+0x203F20)
			r.pin=nil
		elseif not r.pin then
			r.pin,r.pinHp=pr,mem.f32(r.ptr+mem.P_HEALTH)
		end
		return
	end
	r.pin=nil
	if ip==0x201983 and ok and last.pin~=r.id and now-r.preyAt<=500
		and proj.pinClose(r.ptr,pr.ptr,50) then
		mem.wi32(sc+0x94,pr.handle)
		mem.w32(sc+20,base+0x2010F4)
	end
end

function proj.hunters(now)
	local pp = mem.playerPed()
	local active
	for h,sp in pairs(spec.map) do
		if sp == 2 then
			local r = byPtr[mem.fromHandle(mem.PED_POOL,mem.PED_SIZE,h)]
			if r and r.mine and r.handle == h and r.id then proj.hunterOwner(r,now) end
		end
	end
	if pp == 0 or not W.live or mem.f32(pp+mem.P_HEALTH)<=0 or npcDmg.god or now<npcDmg.shieldUntil then
		proj.pinned = nil
		return
	end
	for id,r in pairs(ents) do
		if r.copy and r.kind==P.PED and r.spawn and r.made and not r.deadDone and r.samples then
			local s = r.samples[#r.samples]
			local peerHunter=proj.versus and players[r.id] and r.model==16989 and s and s.infected
			if (r.spawn:byte(5)==2 or peerHunter) and s and not s.dead and s.hp>0 and s.pin==myId
				and not (players[r.owner] and players[r.owner].paused) and not mem.infected(mem.scmBase())
				and W.serverNow()-s.t<1000 and valid(r) and proj.pinClose(r.ptr,pp,peerHunter and 1.65 or 1.2) then
				active = r
				if r==proj.pinned then break end
			end
		end
	end
	if not active or active.id~=proj.escaped then proj.escaped=nil end
	if not active or proj.escaped then
		if proj.pinned and call('isCharPlayingAnim',PLAYER_PED,'FLOOR_hit') then
			call('taskFallAndGetUp',PLAYER_PED,false,100)
		end
		proj.pinned=nil
		return
	end
	local base=mem.scmBase()
	if base==0 then return end
	if active~=proj.pinned then
		proj.pinned,proj.struggle,proj.pinHit,proj.floorAt=active,0,now,0
	end
	-- Finite tasks cannot leave input locked after stream-out or a lost peer.
	if now>=proj.floorAt then
		call('taskPlayAnim',PLAYER_PED,'FLOOR_hit','PED',4,true,true,true,false,550)
		proj.floorAt=now+400
	end
	local x,y=call('getPcMouseMovement')
	if x and y then
		local scale=mem.f32(0xB6EC1C)*480
		local axes=(math.abs(x*scale)>30 and 1 or 0)+(math.abs(y*scale)>30 and 1 or 0)
		proj.struggle=math.max(0,proj.struggle+(axes-1)*1.4*mem.f32(base+0x1B8))
		if proj.struggle>=50 then proj.escaped=active.id;return end
	end
	if now-proj.pinHit>1000 then
		proj.pinHit=now
		local amount=mem.i32(base+0xBD4C)
		local damage=math.floor(amount*(0.85+math.random()*0.30-mem.f32(base+0xBC84)))
		if damage>0 and damage<1000 then
			if damage>=mem.f32(pp+mem.P_HEALTH) and proj.lastChance(base) then
				call('setCharHealth',PLAYER_PED,30)
				proj.escaped=active.id
			else
				lastHit.id,lastHit.weapon,lastHit.at=active.id,0,now
				call('damageChar',PLAYER_PED,damage,true)
			end
		end
	end
end

-- The SA car park (base 11) places all twenty common infected on a
-- single square centred 20 cm from the default camera. Spread the native
-- slots across the garage lanes. Keep the original height and collision
-- checks. Do not edit the arrays on any other base or custom map.
function proj.holdEntrances()
	local b=mem.scmBase()
	if b==0 or mem.i32(b+0xC6B8)~=1 or mem.i32(b+0xCDAC)~=11 or mem.i32(b+0xD728)~=1 then return end
	local x,y,z=mem.f32(b+0x352C),mem.f32(b+0x3580),mem.f32(b+0x35D4)
	if math.abs(x-2500.554)>0.05 or math.abs(y-2377.0344)>0.05 or math.abs(z-4.2179)>0.05 then return end
	local ground=call('getGroundZFor3dCoord',x,y,z+1)
	if not ground or math.abs(ground-z)>1.65 then return end
	local n=0
	for _,dx in ipairs({-4,2,9,15}) do
		for _,dy in ipairs({-15,15,-9,9}) do
			local px,py=x+dx,y+dy
			local gz=call('getGroundZFor3dCoord',px,py,z+1)
			if gz and math.abs(gz-ground)<0.3
				and truthy(call('isLineOfSightClear',px-0.8,py,z,px+0.8,py,z,true,true,false,true,false))
				and truthy(call('isLineOfSightClear',px,py-0.8,z,px,py+0.8,z,true,true,false,true,false))
				and truthy(call('isLineOfSightClear',px,py,gz+0.25,px,py,gz+2,true,true,false,true,false)) then
				mem.wf32(b+0x352C+4*n,px)
				mem.wf32(b+0x3580+4*n,py)
				mem.wf32(b+0x35D4+4*n,z+gz-ground)
				n=n+1
			end
		end
	end
	if n>0 then mem.wi32(b+0xD728,n) end
end

-- Hold uses a single exact coordinate for the entire team. While the
-- initial fade is still up, use an adjacent flat space if it is occupied.
-- Do not offset saved positions or move anyone during normal gameplay.
function proj.spaceAtSpawn()
	if not proj.mode:match('^hold') then W.arriving=false; return end
	if W.live then W.arriving=false end
	local pp=mem.playerPed()
	if pp==0 or mem.pedInCar(pp)~=0 then return end
	local x,y,z=mem.pos(pp)
	local function free(px,py,rad)
		for _,r in pairs(ents) do
			if r.copy and r.kind==P.PED and r.lx and math.abs(r.lz-z)<1.9
				and (r.lx-px)^2+(r.ly-py)^2<rad*rad then
				local s=r.samples[#r.samples]
				if s and not s.dead then return false end
			end
		end
		return true
	end
	if free(x,y,1.35) then return end
	local ground=call('getGroundZFor3dCoord',x,y,z+1)
	if not ground or math.abs(z-ground)>1.65 then return end
	for i=0,23 do
		local radius=i<8 and 2.45 or 4.1
		local a=mem.heading(pp)+(myId%2)*math.pi+(i+math.floor(myId/3))*math.pi/(i<8 and 4 or 8)
		local px,py=x+radius*math.cos(a),y+radius*math.sin(a)
		local gz=call('getGroundZFor3dCoord',px,py,z+1)
		if gz and math.abs(gz-ground)<0.3 and free(px,py,1.45)
			and truthy(call('isLineOfSightClear',x,y,z,px,py,z,true,true,false,true,false))
			and truthy(call('isLineOfSightClear',px,py,gz+0.25,px,py,gz+2,true,true,true,true,false)) then
			mem.setPos(pp,px,py,z+gz-ground)
			W.arriving=false
			return
		end
	end
end

function W.frame(now)
	-- Publish death before pool scans can queue a reliable DEL for the
	-- owner's still-live actors. Never respawn copies in the dying pool.
	W.stage = 'death'
	pcall(watchDeath, now)
	if deadAt then
		-- A lost arena life does not recreate GTA's pools. Continue the
		-- native wave while the player is waiting to regain control.
		if W.arenaLife() then
			remotePositions(remotes)
			if pcall(scan,now) then
				pcall(scanSpecials,now)
				pcall(sendOwned,now)
			end
			pcall(driveCopies,now)
		end
		return
	end
	if W.arriving then
		if proj.mode:match('^hold') then pcall(proj.holdEntrances) end
		pcall(proj.spaceAtSpawn)
	end
	-- Wave scripts only dispose actors in their own arrays. Retire transferred
	-- copies at the same boundary instead of leaving mobs in yesterday's arena.
	for key,r in pairs(mine) do
		if r.resumeHp and valid(r) then
			local base = mem.scmBase()
			local ip = mem.u32(r.resumeThread+20)-base
			if ip ~= spec.resume[r.resumeKind][2] then
				-- Spawn initialization rolls fresh HP. Retain the last network
				-- value once, never heal the actor on subsequent updates.
				if mem.i32(base+spec.ARRAYS[r.resumeKind]) == r.handle and mem.f32(r.ptr+mem.P_HEALTH)>0 then
					mem.wf32(r.ptr+mem.P_HEALTH,r.resumeHp)
					mem.wf32(r.ptr+mem.P_MAXHP,math.max(r.resumeHp,mem.f32(r.ptr+mem.P_MAXHP)))
				end
				r.resumeHp,r.resumeThread = nil,nil
			end
		end
		if r.inherited and valid(r) then
			if r.threat and W.live and mem.f32(r.ptr+mem.P_HEALTH)>0 then proj.survivorAI(r,now) end
			local wave = r.waveSlot and mem.scmBase() ~= 0 and mem.i32(mem.scmBase()+r.waveSlot) or 0
			if mem.f32(r.ptr+mem.P_HEALTH) <= 0 then
				r.retireAt = r.retireAt or now + 5000
			end
			if (wave > 0 and r.wave > 0 and wave ~= r.wave)
				or (r.retireAt and now >= r.retireAt) or (r.idleSince and now-r.idleSince > 5000) then
				W.queueDel(r)
				mine[key],byPtr[r.ptr] = nil,nil
				dropLocal(r,true)
			elseif wave > 0 then r.wave = wave end
		end
	end
	-- Adjust only Hold's unprotected default roll. ZMB_DMG and the remote
	-- path read the same pair; leave custom difficulty and specials alone.
	if W.live and proj.mode:match('^hold') then
		local base = mem.scmBase()
		if base ~= 0 and mem.i32(base+0xBCA4)==16 and mem.i32(base+0xBCA8)==19
			and mem.f32(base+0xBC84)==0 then
			mem.wi32(base+0xBCA4,10)
			mem.wi32(base+0xBCA8,13)
		end
	end
	proj.advanceLaunch(now)
	proj.preloadCombatAnims()
	remotePositions(remotes)
	if W.live then zh.guardSpawns() end
	W.stage = 'scan'
	-- Release expired native twins before scanning their replacements.
	-- Otherwise NEW for the regenerated handle can beat DEL for the old
	-- one and be mistaken for a second car or camp guard at the same spot.
	for _,r in pairs(ents) do
		if r.copy and r.adopted and r.made and not valid(r) then
			dropLocal(r)
			r.retryAt=now+200
		end
	end
	pcall(flushPendingDel, now, false)
	if now - proj.blipAt >= 250 then
		proj.blipAt = now
		pcall(group.scanEntityBlips, proj.carBlips, proj.pedBlips)
	end
	pcall(proj.tickLocalBlips, now)
	if proj.a3d then
		local pp = mem.playerPed()
		if pp ~= 0 then
			local x,y = mem.pos(pp)
			local area = mem.u8(pp+mem.E_AREA)
			if x and proj.audioX and (area ~= proj.audioArea or
				(x-proj.audioX)^2+(y-proj.audioY)^2 > 150*150) then
				proj.resetAudio()
			end
			proj.audioX,proj.audioY,proj.audioArea = x,y,area
		end
		if now >= (proj.audioSweep or 0) then
			proj.audioSweep = now + 2000
			for k, at in pairs(proj.a3dSent) do
				if now-at > 500 then proj.a3dSent[k] = nil end
			end
		end
		for _ = 1, 6 do
			local rel, sx, sy, sz = proj.a3d.poll()
			if not rel then break end
			local key = string.format('%s@%d,%d', rel, math.floor(sx / 4), math.floor(sy / 4))
			local prev = proj.a3dSent[key]
			if not prev or now - prev >= 250 then
				proj.a3dSent[key] = now
				net:send(P.EVENT, P.writer(24 + #rel):u8(P.EV_SOUND3D):f32(sx):f32(sy):f32(sz):u8(220):str(rel, 150):string())
			end
		end
	end
	pcall(scanBackpacks, now)
	local ok, err = pcall(scan, now)
	if not ok then log('скан ' .. tostring(err)) end
	pcall(scanSpecials, now)
	W.stage = 'send'
	ok,err=pcall(rides.tick,now)
	if not ok then log('seat '..tostring(err)) end
	ok, err = pcall(sendOwned, now)
	if not ok then log('отправка ' .. tostring(err)) end
	W.stage = 'shots'
	ok, err = pcall(watchShots)
	if not ok then log('выстрелы ' .. tostring(err)) end
	W.stage = 'throws'
	ok, err = pcall(watchThrows)
	if not ok then log('броски ' .. tostring(err)) end
	ok,err=pcall(effects.blasts,now)
	if not ok then log('взрывы '..tostring(err)) end
	ok,err=pcall(effects.fires,now)
	if not ok then log('огонь '..tostring(err)) end
	pcall(proj.watchCarActions)
	ok,err=pcall(gates.tick,now,pingMs)
	if not ok then log('ворота '..tostring(err)) end
	W.stage = 'copies'
	if proj.versus and rides.enabled and not zh.quiet and not zh.paused then
		ok,err=pcall(versus.frame,W,proj,valid,call,sendHit,now)
		if not ok then log('Versus '..tostring(err)) end
	end
	ok, err = pcall(driveCopies, now)
	if ok and proj.mode=='crazy' and rides.enabled and W.live and not deadAt and not zh.quiet and not zh.paused then
		ok,err=pcall(proj.aircraft.poll,W,net,valid,now)
	end
	if ok then ok, err = pcall(proj.scriptedImpacts, now) end
	if not ok then log('копии ' .. tostring(err)) end
	W.stage = 'aggro'
	if not deadAt then
	ok, err = pcall(aggro.tick, now, players, ents, byPtr)
	if ok then ok, err = pcall(proj.hunters,now) end
		if not ok then log('агро ' .. tostring(err)) end
	end
	W.stage = 'camp'
	ok, err = pcall(camp.tick, now, players, ents, isCopyPtr)
	if not ok then log('лагерь ' .. tostring(err)) end
	W.stage = 'squad'
	ok, err = pcall(holdFire, now)
	if not ok then log('отряд ' .. tostring(err)) end
	W.stage = 'claim'
	pcall(claimSeat, now)
	pcall(updateZoneHost)
	W.stage = 'done'
end

function W.reset()
	effects.reset()
	gates.reset()
	W.loadingLoot=nil
	rides.reset()
	motion.reset()
	proj.resetAudio()
	proj.pinned, proj.escaped = nil, nil
	npcDmg.launch,npcDmg.bites,npcDmg.bitesCheck = nil,nil,nil
	if esc.route then group.clearBlip(esc.route); esc.route=nil end
	clearEvacBlip()
	esc.sent,esc.seq,esc.cancelled,esc.rescued=false,nil,false,false
 lastHit.id, lastHit.weapon, lastHit.at = 0, 0, -1e9
	W.population(nil)
	flushPendingDel(clock(), true)
	for id, r in pairs(ents) do
		if r.copy or r.inherited then dropLocal(r, true, true) end
		ents[id] = nil
	end
	for k in pairs(mine) do mine[k] = nil end
	for k in pairs(byPtr) do byPtr[k] = nil end
	for k in pairs(copyPtr) do copyPtr[k] = nil end
	delQueue = {}
	for k in pairs(proj.satchels) do proj.satchels[k] = nil end
	for k in pairs(pvp.hostile) do pvp.hostile[k] = nil end
	for k in pairs(pvp.taskAt) do pvp.taskAt[k] = nil end
	for k in pairs(pvp.dmg) do pvp.dmg[k] = nil end
	camp.reset()
end

-- Positions of other players for name tags.
function W.playerCopies()
	return players, ents
end

return W
