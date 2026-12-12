-- Weapons on copies. Ids 0..46 are stock and go through the script command.
-- Zombie Andreas adds more ids whose CPed::GiveWeapon path crashes on a ped
-- the mode script does not know, so those are written into the slot and the
-- model is parented to the hand with CPed::AddWeaponModel.

local ffi = require 'ffi'
local mem = require 'zamp.mem'

local M = {}

local function call(name, ...)
	local fn = _G[name]
	if type(fn) ~= 'function' then return nil end
	local ok, a, b = pcall(fn, ...)
	if ok then return a, b end
end

-- CWeaponInfo::GetWeaponInfo(type, skill). The limit adjuster hooks it and
-- moves the table, so always ask the function. +0 fire type, +8 range,
-- +0x0C model, +0x14 slot.
local getInfo = ffi.cast('uintptr_t (__cdecl*)(int, int)', 0x743C60)
local removeWeaponModel = ffi.cast('void (__thiscall*)(uintptr_t, int)', 0x5E3990)
local setCurrentWeapon = ffi.cast('void (__thiscall*)(uintptr_t, int)', 0x5E61F0)
local cache = {}

local function info(w)
	if not w or w <= 0 or w > 255 then return nil end
	local c = cache[w]
	if c == nil then
		local p = tonumber(getInfo(w, 1))
		c = false
		if p and p > 0x10000 then
			local m, s = mem.i32(p + 0x0C), mem.i32(p + 0x14)
			if m < 300 or m > 40000 then m = 0 end
			if s < 0 or s > 12 then s = -1 end
			local range = mem.f32(p + 8)
			if not (range > 1 and range < 1000) then range = 50 end
			-- CWeaponInfo::m_vecFireOffset (+0x24, +0x28, +0x2C): real muzzle offset from hand bone.
			local fx, fy, fz = mem.f32(p + 0x24), mem.f32(p + 0x28), mem.f32(p + 0x2C)
			local blen = math.sqrt((fx == fx and fx or 0)^2 + (fy == fy and fy or 0)^2)
			if blen < 0.15 or blen > 1.2 then blen = 0.35 end
			if fz ~= fz or math.abs(fz) > 0.6 then fz = 0.05 end
			local dmg = mem.i16(p + 0x22)
			if dmg < 5 or dmg > 200 then dmg = 20 end
			c = {m, s, mem.i32(p), range, blen, fz, dmg}
		end
		cache[w] = c
	end
	return c or nil
end

function M.damage(w)
	local c = info(w)
	return c and c[7] or 18
end

function M.barrelLen(w)
	local c = info(w)
	return c and c[5] or 0.35, c and c[6] or 0.05
end

function M.model(w)
	local c = info(w)
	return c and c[1] or 0
end

function M.slot(w)
	local c = info(w)
	return c and c[2] or -1
end

-- Fire type: 0 melee, 1 bullets (instant hit), 2 projectile, 3 area.
function M.fireType(w)
	local c = info(w)
	return c and c[3] or -1
end

function M.bullets(w) return M.fireType(w) == 1 end

function M.range(w)
	local c = info(w)
	return c and c[4] or 50
end

-- The weapon's anim group (+0x1C) lives in its own IFP block (colt45, rifle,
-- ...). Tasks of a ped holding the weapon blend from it and crash in
-- CAnimManager::BlendAnimation if it is not resident. A script request keeps
-- the block loaded.
local animInfo = {}
local animReqAt = {}
local modelReqAt = {}

local function animReady(w)
	if not w or w <= 0 or w > 255 then return true end
	local ai = animInfo[w]
	if ai == nil then
		ai = false
		local p = tonumber(getInfo(w, 1))
		local groups = mem.u32(mem.ANIM_GROUPS)
		if p and p > 0x10000 and groups > 0x10000 then
			local g = mem.i32(p + 0x1C)
			local blk = (g > 0 and g < 400) and mem.u32(groups + g * 0x14) or 0
			if blk > 0x10000 then
				local name = ffi.string(ffi.cast('const char*', blk), 15):match('^[^%z]*') or ''
				ai = {blk = blk, name = name}
			end
		end
		animInfo[w] = ai
	end
	if not ai then return true end
	-- CAnimBlock::bLoaded (+0x10): built-in blocks ('ped'/'default') and
	-- already-resident custom ZA blocks are ready even if hasAnimationLoaded
	-- does not report them.
	if mem.u8(ai.blk + 0x10) ~= 0 then return true end
	local name = ai.name
	if name == '' or name == 'ped' or name == 'default' then return true end
	local ok = call('hasAnimationLoaded', name)
	if ok == true or ok == 1 then return true end
	local now = os.clock()
	if not animReqAt[name] or now - animReqAt[name] > 1.0 then
		animReqAt[name] = now
		call('requestAnimation', name)
	end
	return false
end

local function loaded(model, w)
	if not model or model < 300 or model > 40000 then return false end
	if w and not animReady(w) then return false end
	local ok = call('hasModelLoaded', model)
	if ok == true or ok == 1 then return true end
	local now = os.clock()
	if modelReqAt[model] and now - modelReqAt[model] < 1.0 then return false end
	modelReqAt[model] = now
	call('requestModel', model)
	return false
end

-- Make the copy hold `w` and carry `gear` (other slots, e.g. backpacks).
function M.dress(r, h, ptr, w, ammo, gear)
	if not ptr or ptr == 0 then return end
	if type(r.carry) ~= 'table' then r.carry = {} end
	if type(r.given) ~= 'table' then r.given = {} end
	if type(gear) == 'table' then
		for i = 1, #gear do
			local g = gear[i]
			if g > 0 and not r.carry[g] then
				local model, slot = M.model(g), M.slot(g)
				if model == 0 or slot < 0 then
					r.carry[g] = true
				elseif loaded(model, g) then
					if g <= 46 then
						call('giveWeaponToChar', h, g, 1)
						r.given[g] = true
					else
						local b = ptr + mem.P_WEAPONS + slot * mem.WEAPON_SIZE
						mem.wi32(b, g)
						mem.wi32(b + 0x0C, 1)
					end
					r.carry[g] = true
				end
			end
		end
	end
	w = w or 0
	local inCar = mem.pedInCar(ptr)
	local curModel = mem.i32(ptr + mem.P_WEAPON_MODEL)
	local curSlot = mem.u8(ptr + mem.P_SLOT)
	if w == r.held and (
		w == 0 and curModel <= 0 and curSlot == 0
		or w ~= 0 and curSlot == M.slot(w) and (inCar ~= 0 or curModel == M.model(w))
	) then
		return
	end
	if w == 0 then
		if inCar ~= 0 then
			pcall(setCurrentWeapon, ptr, 0)
		else
			call('setCurrentCharWeapon', h, 0)
		end
		if mem.u8(ptr + mem.P_SLOT) ~= 0 then
			mem.w8(ptr + mem.P_SLOT, 0)
		end
		if mem.i32(ptr + mem.P_WEAPON_MODEL) > 0 then
			removeWeaponModel(ptr, -1)
		end
		r.held = 0
		return
	end
	local model, slot = M.model(w), M.slot(w)
	if model == 0 or slot < 0 then
		if mem.i32(ptr + mem.P_WEAPON_MODEL) > 0 then
			removeWeaponModel(ptr, -1)
		end
		r.held = w
		return
	end
	if not loaded(model, w) then return end
	local wasCustom = r.held and r.held > 46
	if w <= 46 then
		local curInSlot = mem.i32(ptr + mem.P_WEAPONS + slot * mem.WEAPON_SIZE)
		if not r.given[w] or curInSlot ~= w then
			call('giveWeaponToChar', h, w, math.max(ammo or 0, 50))
			r.given[w] = true
		end
		if wasCustom and mem.i32(ptr + mem.P_WEAPON_MODEL) > 0 then
			removeWeaponModel(ptr, -1)
		end
		if inCar ~= 0 then
			if mem.u8(ptr + mem.P_SLOT) ~= slot then
				pcall(setCurrentWeapon, ptr, slot)
			end
		else
			call('setCurrentCharWeapon', h, w)
		end
		if mem.u8(ptr + mem.P_SLOT) ~= slot then
			mem.w8(ptr + mem.P_SLOT, slot)
		end
		if inCar == 0 and mem.i32(ptr + mem.P_WEAPON_MODEL) ~= model then
			if mem.i32(ptr + mem.P_WEAPON_MODEL) > 0 then
				removeWeaponModel(ptr, -1)
			end
			mem.addWeaponModel(ptr, model)
		end
	else
		local b = ptr + mem.P_WEAPONS + slot * mem.WEAPON_SIZE
		mem.wi32(b, w)
		mem.wi32(b + 0x0C, math.max(ammo or 0, 1))
		if inCar ~= 0 then
			if mem.u8(ptr + mem.P_SLOT) ~= slot then
				pcall(setCurrentWeapon, ptr, slot)
			end
		end
		if mem.u8(ptr + mem.P_SLOT) ~= slot then
			mem.w8(ptr + mem.P_SLOT, slot)
		end
		if inCar == 0 and mem.i32(ptr + mem.P_WEAPON_MODEL) ~= model then
			if mem.i32(ptr + mem.P_WEAPON_MODEL) > 0 then
				removeWeaponModel(ptr, -1)
			end
			mem.addWeaponModel(ptr, model)
		end
	end
	r.held = w
end

-- Gear the source carries besides the gun in hand, slot order.
function M.gear(ptr, active, out)
	out = out or {}
	for k = #out, 1, -1 do out[k] = nil end
	for s = 0, 12 do
		local w = mem.i32(ptr + mem.P_WEAPONS + s * mem.WEAPON_SIZE)
		if w > 0 and w < 256 and w ~= active and #out < 8 then out[#out + 1] = w end
	end
	return out
end

-- Safely give ANY stock or custom Zombie Andreas weapon (1..255) to the local player,
-- preloading its model & IFP animation block first so it never crashes.
function M.giveLocal(w, ammo)
	w = math.floor(tonumber(w) or 0)
	if w <= 0 or w > 255 then return false end
	local pp = mem.playerPed()
	if pp == 0 then return false end
	local model, slot = M.model(w), M.slot(w)
	if model <= 0 or slot < 0 then return false end
	if not animReady(w) then
		local ai = animInfo[w]
		if ai and ai.name and ai.name ~= '' then
			call('requestAnimation', ai.name)
		end
	end
	if not (call('hasModelLoaded', model) == true or call('hasModelLoaded', model) == 1) then
		call('requestModel', model)
		call('loadAllModelsNow')
	end
	local ft = M.fireType(w)
	if not ammo or ammo <= 0 then
		ammo = (ft == 0 or ft == 4 or ft == 5) and 1 or ((ft == 2 or slot == 7 or slot == 8) and 30 or 500)
	end
	ammo = math.max(1, math.min(99999, math.floor(ammo)))
	call('giveWeaponToChar', PLAYER_PED, w, ammo)
	-- Verify slot got populated (custom FLA weapons > 46 may need direct slot write fallback)
	local b = pp + mem.P_WEAPONS + slot * mem.WEAPON_SIZE
	if mem.i32(b) ~= w then
		mem.wi32(b, w)
		mem.wi32(b + 0x08, math.min(ammo, 50))
		mem.wi32(b + 0x0C, ammo)
		pcall(setCurrentWeapon, pp, slot)
		if mem.pedInCar(pp) == 0 and mem.i32(pp + mem.P_WEAPON_MODEL) ~= model then
			if mem.i32(pp + mem.P_WEAPON_MODEL) > 0 then removeWeaponModel(pp, -1) end
			mem.addWeaponModel(pp, model)
		end
	else
		call('setCurrentCharWeapon', PLAYER_PED, w)
	end
	return true
end

-- Parse data\gtasa_weapon_config.dat + live CWeaponInfo into categorized weapon list
-- for the interactive /guns admin menu (includes all stock + custom ZA weapons).
local catalogCache
function M.catalog()
	if catalogCache then return catalogCache end
	local cats = {
		{key = 'wcat_melee', items = {}},   -- 1: Melee (slot 0, 1)
		{key = 'wcat_pistol', items = {}},  -- 2: Pistols (slot 2)
		{key = 'wcat_shot', items = {}},    -- 3: Shotguns (slot 3)
		{key = 'wcat_smg', items = {}},     -- 4: SMGs (slot 4)
		{key = 'wcat_rifle', items = {}},   -- 5: Rifles (slot 5)
		{key = 'wcat_heavy', items = {}},   -- 6: Snipers & Heavy (slot 6, 7)
		{key = 'wcat_misc', items = {}},    -- 7: Explosives & Gear (slot 8..12)
	}
	local path = (type(getGameDirectory) == 'function' and (getGameDirectory() .. '\\') or '') .. 'data\\gtasa_weapon_config.dat'
	local f = io.open(path, 'rb')
	local seen = {}
	if f then
		for line in f:lines() do
			local idStr, name = line:match('^%s*(%d+)%s+([%w_]+)')
			if idStr and name then
				local id = tonumber(idStr)
				if id and id >= 1 and id <= 255 and not seen[id] and id ~= 19 and id ~= 20 and id ~= 21 and id ~= 40 then
					local mdl, slot, ft = M.model(id), M.slot(id), M.fireType(id)
					if mdl > 0 and slot >= 0 then
						seen[id] = true
						local ci = (slot <= 1) and 1
							or (slot == 2) and 2
							or (slot == 3) and 3
							or (slot == 4) and 4
							or (slot == 5) and 5
							or (slot == 6 or slot == 7) and 6
							or 7
						local defAmmo = (ft == 0 or slot <= 1 or slot >= 9) and 1
							or ((ft == 2 or slot == 7 or slot == 8) and 30 or 500)
						cats[ci].items[#cats[ci].items + 1] = {id = id, name = name, ammo = defAmmo}
					end
				end
			end
		end
		f:close()
	end
	catalogCache = cats
	return cats
end

return M