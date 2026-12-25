-- G: get into the nearest car as a passenger, like SA-MP. The seat reaches
-- the other games through the ped state (car id and seat), as a driver's
-- does, whoever drives: the player, another player or an NPC.
--
-- G again on a passenger seat leans out of the window with a gun, G once
-- more sits back. It is the engine's own drive-by task (0713,
-- TASK_SIMPLE_GANG_DRIVEBY, primary slot 3): the camera aims from the car
-- (mode 55), the mouse aims and fire shoots as on foot. Inside a car
-- setCurrentCharWeapon does nothing, so the gun is chosen with
-- CPed::SetCurrentWeapon. Zombie Andreas draws its own crosshair, on foot
-- only, so the one from the car is drawn here.

local ffi = require 'ffi'
local mem = require 'zamp.mem'
local i18n = require 'zamp.i18n'
local weapons = require 'zamp.weapons'

local M = {}

local RANGE = 8
-- CARLOCK_LOCKED, _LOCKOUT_PLAYER_ONLY, _LOCKED_PLAYER_INSIDE: Zombie Andreas
-- parks its cars with 4 until the player breaks in.
local LOCKED = {[2] = true, [3] = true, [4] = true}

local DRIVEBY = 1022
local P_INTEL = 0x47C
local TASK_PRIMARY = 3
local T_FREQUENCY, T_ENTITY, T_TARGET = 0x13, 0x34, 0x38
local ABORT_URGENT = 1
-- TheCamera: active cam index +0x59, cams +0x174 (0x238 each), mode u16 +0x0C
local CAMERA = 0xB6F028
M.CAM_AIM_FROM_CAR = 55
-- TheCamera.m_f3rdPersonCHairMultX / Y: where on the screen the gun aims
local CHAIR_X, CHAIR_Y = 0xB6EC14, 0xB6EC10
local REACH = 300.0
-- weapon slots that lean out: pistols, shotguns, SMGs, assault rifles (and slot 6
-- bullet rifles like GTA III AK-47 id 112 in war_iii)
local USABLE = {[2] = true, [3] = true, [4] = true, [5] = true, [6] = true}
local PREFER = {4, 2, 5, 6, 3}
-- CVehicle::m_nVehicleSubClass values that support passenger window drive-by
-- (0 = automobile, 1 = monster truck). Bikes, quads, helis, planes, boats,
-- trains and trailers glitch or crash with TASK_SIMPLE_GANG_DRIVEBY.
local DRIVEBY_CLASS = {[0] = true, [1] = true}
local ENTER_MAX_DIST = 15
local ENTER_TIMEOUT = 8 -- seconds

local enteringCar = nil -- {handle = h, ptr = car, seen = false}
local enteringAt = 0
local driveByArea = nil

local setCurrentWeapon = ffi.cast('void (__thiscall*)(uintptr_t, int)', 0x5E61F0)
local find3rdPersonTarget = ffi.cast('void (__thiscall*)(uintptr_t, float, float, float, float, float*, float*)', 0x514970)
local aimSrc, aimDst = ffi.new('float[3]'), ffi.new('float[3]')

function M.camMode()
	return mem.u16(CAMERA + 0x174 + mem.u8(CAMERA + 0x59) * 0x238 + 0x0C)
end

-- The point range metres out where the player's gun aims in the over the
-- shoulder modes (CCamera::Find3rdPersonCamTargetVector), from x, y, z.
function M.aimPoint(x, y, z, range)
	find3rdPersonTarget(CAMERA, range, x, y, z, aimSrc, aimDst)
	return aimDst[0], aimDst[1], aimDst[2]
end

function M.locked(car)
	return LOCKED[mem.u32(car + mem.V_LOCK)] == true
end

local function validTask(t)
	if not t or t < 0x10000 then return false end
	local vt = mem.u32(t)
	return vt >= 0x850000 and vt <= 0x8B0000
end

local function vfunc(obj, i, sig)
	return ffi.cast(sig, ffi.cast('void***', obj)[0][i])
end

function M.driveByTask(ped)
	local intel = mem.u32(ped + P_INTEL)
	if intel < 0x10000 then return nil end
	local t = mem.u32(intel + 4 + TASK_PRIMARY * 4)
	if not validTask(t) then return nil end
	if vfunc(t, 4, 'int (__thiscall*)(uintptr_t)')(t) ~= DRIVEBY then return nil end
	return t
end

function M.endDriveBy(ped)
	local t = M.driveByTask(ped)
	if validTask(t) then vfunc(t, 6, 'bool (__thiscall*)(uintptr_t, uintptr_t, int, void*)')(t, ped, ABORT_URGENT, nil) end
end

function M.aimDriveBy(t, x, y, z)
	mem.wf32(t + T_TARGET, x)
	mem.wf32(t + T_TARGET + 4, y)
	mem.wf32(t + T_TARGET + 8, z)
end

-- The driver and the rear left seat lean out to the left.
local function rightSide(car, ped)
	return mem.seatOf(car, ped) % 2 == 1
end

function M.canDriveBy(car)
	if not car or car == 0 then return false end
	return DRIVEBY_CLASS[mem.u32(car + mem.V_CLASS)] == true and mem.f32(car + mem.V_HEALTH) > 0
end

-- Lean a ped out of its passenger seat towards x, y, z; rate 0 never fires
-- by itself (a copy only aims, its shots come from the shooter's game).
function M.startDriveBy(handle, ped, car, x, y, z, rate)
	if not M.canDriveBy(car) then return nil end
	taskDriveBy(handle, -1, -1, x, y, z, REACH, 0, rightSide(car, ped), rate)
	local t = M.driveByTask(ped)
	if t and rate == 0 then mem.w8(t + T_FREQUENCY, 0) end
	return t
end

function M.holdWeapon(ped, weapon)
	for slot = 0, 12 do
		if mem.i32(ped + mem.P_WEAPONS + slot * mem.WEAPON_SIZE) == weapon then
			if mem.u8(ped + mem.P_SLOT) ~= slot then setCurrentWeapon(ped, slot) end
			return true
		end
	end
	return false
end

local function gunSlot(pp)
	local function loaded(slot)
		local w, ammo = mem.weaponInSlot(pp, slot)
		return w > 0 and ammo > 0
	end
	local cur = mem.u8(pp + mem.P_SLOT)
	if USABLE[cur] and loaded(cur) then return cur end
	for _, slot in ipairs(PREFER) do
		if loaded(slot) then return slot end
	end
end

local function toggleDriveBy(pp, car, say)
	if M.driveByTask(pp) then
		M.endDriveBy(pp)
		return
	end
	if mem.f32(pp + mem.P_HEALTH) <= 0 then return end
	local seat = mem.seatOf(car, pp)
	if seat == 0 or seat == 255 then return end
	if not M.canDriveBy(car) then
		say(i18n.t('seat_no_shoot'))
		return
	end
	local slot = gunSlot(pp)
	if not slot then
		say(i18n.t('seat_no_gun'))
		return
	end
	if mem.u8(pp + mem.P_SLOT) ~= slot then setCurrentWeapon(pp, slot) end
	local x, y, z = mem.pos(pp)
	local h = mem.f32(pp + mem.P_ROT)
	driveByArea = mem.u8(0xB72914)
	M.startDriveBy(PLAYER_PED, pp, car, x - math.sin(h) * 30, y + math.cos(h) * 30, z, 100)
end

local fire = ffi.cast('bool (__thiscall*)(uintptr_t, uintptr_t, float*, float*, uintptr_t, float*, float*)',0x742300)
local bone = ffi.cast('void (__thiscall*)(uintptr_t, float*, int, bool)',0x5E4280)
local hand, muzzle, target = ffi.new('float[3]'), ffi.new('float[3]'), ffi.new('float[3]')

-- The United/Stories animation task aims but never calls CWeapon::Fire. Keep GTA's
-- weapon state, clip, cooldown and the normal watchShots network path.
local function passengerInput(pp, map, enabled)
	if isKeyDown(2) then mem.w16(0xB73458 + 4*2,0) end
	if map ~= 'vc' and map ~= 'iii' and map ~= 'lcs' and map ~= 'vcs' then return end
	local pressed = isKeyDown(1)
	if not pressed then return end
	-- Leave Circle pressed: clearing it mid-shot cancels the lean task.
	if not enabled or mem.u16(0xB73566) ~= 0 or mem.u32(pp+mem.E_CLUMP)==0 then return end
	local w,ammo,state,nextShot = mem.activeWeapon(pp)
	if state ~= 0 or ammo <= 0 or not weapons.bullets(w) or not USABLE[mem.u8(pp+mem.P_SLOT)] then return end
	if mem.u32(0xB7CB84) < nextShot then return end
	bone(pp,hand,25,true)
	local x,y,z = mem.pos(pp)
	if not x or (x-hand[0])^2+(y-hand[1])^2+(z-hand[2])^2 > 4 then return end
	target[0],target[1],target[2] = M.aimPoint(hand[0],hand[1],hand[2],weapons.range(w))
	ffi.copy(muzzle,hand,ffi.sizeof(hand))
	fire(pp+mem.P_WEAPONS+mem.u8(pp+mem.P_SLOT)*mem.WEAPON_SIZE,pp,hand,muzzle,0,target,nil)
end

-- Every frame while the player leans out or walks to enter a car as passenger.
-- The drive-by task shows up a frame after 0713. With no target entity it fires
-- at its point whatever the camera does; a zero point makes the engine aim the
-- player's shots by camera.
function M.frame(map, enabled)
	local pp = mem.playerPed()
	if pp == 0 then
		enteringCar = nil
		driveByArea = nil
		return
	end
	local inCar = mem.pedInCar(pp)
	if enteringCar then
		if inCar ~= 0 or mem.f32(pp + mem.P_HEALTH) <= 0 then
			enteringCar = nil
		else
			local intel = mem.u32(pp + P_INTEL)
			local pt = intel ~= 0 and mem.u32(intel + 4 + TASK_PRIMARY * 4) or 0
			if pt ~= 0 then enteringCar.seen = true end
			local elapsed = os.clock() - enteringAt
			if pt == 0 and (enteringCar.seen or elapsed > 0.5) then
				enteringCar = nil
			else
				local car = mem.fromHandle(mem.VEH_POOL, mem.VEH_SIZE, enteringCar.handle)
				local abort = false
				if not car or car ~= enteringCar.ptr then
					abort = true
				elseif mem.f32(car + mem.V_HEALTH) <= 0 or M.locked(car) then
					abort = true
				elseif mem.u8(car + mem.E_AREA) ~= mem.u8(pp + mem.E_AREA) then
					abort = true
				elseif elapsed > ENTER_TIMEOUT then
					abort = true
				else
					local px, py, pz = mem.pos(pp)
					local cx, cy, cz = mem.pos(car)
					if not px or not cx or (cx - px) ^ 2 + (cy - py) ^ 2 + (cz - pz) ^ 2 > ENTER_MAX_DIST * ENTER_MAX_DIST then
						abort = true
					end
				end
				if abort then
					enteringCar = nil
					pcall(clearCharTasks, PLAYER_PED)
				end
			end
		end
	end

	local t = M.driveByTask(pp)
	if not t then
		driveByArea = nil
		return
	end
	local curArea = mem.u8(0xB72914)
	if driveByArea == nil then driveByArea = curArea end
	local carValid = false
	if inCar ~= 0 then
		local ch = mem.handleOf(mem.VEH_POOL, mem.VEH_SIZE, inCar)
		if ch and mem.fromHandle(mem.VEH_POOL, mem.VEH_SIZE, ch) == inCar then
			carValid = true
		end
	end
	if mem.f32(pp + mem.P_HEALTH) <= 0 or not carValid or not M.canDriveBy(inCar)
		or curArea ~= driveByArea or mem.u8(pp + mem.E_AREA) ~= curArea then
		M.endDriveBy(pp)
		driveByArea = nil
		return
	end
	mem.w32(t + T_ENTITY, 0)
	M.aimDriveBy(t, 0, 0, 0)
	if M.camMode() ~= M.CAM_AIM_FROM_CAR then return end
	-- In camera 55 GTA treats both L1 (RMB) and Circle (LMB) as fire.
	-- Suppress only the redundant mouse binding, not on-foot aim.
	local seat = mem.seatOf(inCar,pp)
	if seat > 0 and seat < 255 then passengerInput(pp,map,enabled) end
	local w, h = getScreenResolution()
	local x, y = math.floor(w * mem.f32(CHAIR_X)), math.floor(h * mem.f32(CHAIR_Y))
	local len, gap, th = math.floor(h / 90), math.floor(h / 180), math.max(2, math.floor(h / 450))
	local function bar(bx, by, bw, bh)
		renderDrawBox(bx - 1, by - 1, bw + 2, bh + 2, 0xB0000000)
		renderDrawBox(bx, by, bw, bh, 0xFFFFFFFF)
	end
	local half = math.floor(th / 2)
	bar(x - gap - len, y - half, len, th)
	bar(x + gap, y - half, len, th)
	bar(x - half, y - gap - len, th, len)
	bar(x - half, y + gap, th, len)
end

local function nearestCar(pp)
	local px, py, pz = mem.pos(pp)
	local myArea = mem.u8(pp + mem.E_AREA)
	local best, handle, bestD = nil, nil, RANGE * RANGE
	mem.each(mem.VEH_POOL, mem.VEH_SIZE, function(i, f, p)
		if mem.f32(p + mem.V_HEALTH) <= 0 then return end
		if mem.u8(p + mem.E_AREA) ~= myArea then return end
		local x, y, z = mem.pos(p)
		local d = (x - px) ^ 2 + (y - py) ^ 2 + (z - pz) ^ 2
		if d < bestD then best, handle, bestD = p, i * 256 + f, d end
	end)
	return best, handle
end

-- say(text) shows why nothing happened.
function M.enter(say)
	local pp = mem.playerPed()
	if pp == 0 or mem.f32(pp + mem.P_HEALTH) <= 0 then return end
	local inCar = mem.pedInCar(pp)
	if inCar ~= 0 then
		enteringCar = nil
		toggleDriveBy(pp, inCar, say)
		return
	end
	local car, h = nearestCar(pp)
	if not car then return end
	if mem.u8(car + mem.E_AREA) ~= mem.u8(pp + mem.E_AREA) then return end
	local seats = mem.u8(car + mem.V_MAX_PASSENGERS)
	if seats == 0 then
		say(i18n.t('seat_no_pass'))
		return
	end
	if M.locked(car) then
		say(i18n.t('seat_locked'))
		return
	end
	for s = 0, math.min(seats, 8) - 1 do
		if mem.u32(car + mem.V_PASSENGERS + s * 4) == 0 then
			taskEnterCarAsPassenger(PLAYER_PED, h, 10000, s)
			enteringCar = {handle = h, ptr = car, seen = false}
			enteringAt = os.clock()
			return car,s+1
		end
	end
	say(i18n.t('seat_full'))
end

return M