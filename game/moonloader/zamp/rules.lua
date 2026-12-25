-- Multiplayer rules over Zombie Andreas's single-player features.
--
-- Cheats. The engine's typed cheats (CCheat::AddToCheatString, 0x438480)
-- look the typed buffer's hash up in a table; the jump taken on a match is
-- removed, so the buffer still fills but nothing fires. Zombie Andreas's own
-- codes, gamepad cheat keyboard included, are `0ADC test_cheat "..."` checks
-- in the main script and in missions. The first letter of each one becomes
-- \1, which no key types. The survival quest 19 answers (SFQ19*) stay.
--
-- Time. Bullet time (TAB), kill-cams and script pauses scale CTimer time;
-- one game cannot run slower than the others. The store in the 015D
-- (set_time_scale) handler is removed, and any other writer is undone the
-- next frame. Bullet time does more than that: the SLOWMO thread triples the
-- player's and the partner's ped +0x560 so they move normally in a slowed
-- world, and makes the player fireproof. Without the slow world that is a
-- speed-up, so its energy (the variable SLOWMO starts by clamping) is kept
-- at 0: TAB needs more than 4, and at 0 an active bullet time ends itself
-- and puts everything back. Versus checks INF_SIDE == 0 before
-- activating slow motion. HTR_JMP and TNK_JMP reuse the same energy
-- meter for normal infected abilities on the other side.
--
-- Saves. Every save in Zombie Andreas (save points, camps, traders, zones,
-- the office, the bunker, missions, the cheat menu) is `03D8`
-- show_save_screen, then a wait for `03D9` has_save_game_finished. The menu
-- would pause the game until the server drops it, and a save means nothing
-- in a shared world. Each 03D8 (48, all in MAIN, after 03F0 0, wait 10 or a
-- 004D) becomes 0000, a NOP of the same size; 03D9 is true with no menu, so
-- the script goes on as after a save.
--
-- Save points still showed: each is `0213 -73` (pickup model 1277) and an
-- `04CE` radar icon (35, once 28) on the same spot. Both are only hidden so
-- the scripts keep valid handles: the pickup is disabled with a regeneration
-- time that never comes (nothing drawn, nothing to collect), its object made
-- invisible, and the icon's display flag set to "neither".
--
-- Missions load at ScriptSpace[mainSize] as they lie in main.scm; the loaded
-- one is recognised by its first bytes. The SCM is reloaded with every new
-- game, so everything is re-checked and written only over original bytes.

local ffi = require 'ffi'
local bit = require 'bit'
local mem = require 'zamp.mem'
local log = require('zamp.ui').log

pcall(ffi.cdef, [[
int VirtualProtect(void *addr, size_t size, uint32_t protect, uint32_t *old);
]])

local M = {}

-- {address, original, replacement}
local CODE = {
	{0x438517, {0x74, 0x17}, {0x90, 0x90}},  -- cheat hash loop: je found
	{0x47C527, {0x89, 0x15, 0x64, 0xCB, 0xB7, 0x00}, {0x90, 0x90, 0x90, 0x90, 0x90, 0x90}},  -- 015D: mov [scale], edx
}
local TIME_SCALE = 0xB7CB64   -- CTimer::ms_fTimeScale
local MARK = 1
local QUEST = {['84514962'] = true, ['15826492'] = true, ['74140771'] = true}
local SIG = 12

local SAVE_SCREEN = 0x03D8
local main = {}      -- {offset, first letter} in the main part
local saves = {}     -- offsets of 03D8 in the main part
local missions = {}  -- first bytes -> {sites relative to the mission start}
local mainSize = 0
local energy         -- SCM global offset of the bullet time energy (float)
local patched = {}
local mainAt, missionAt = 0, 0

M.SAVE_PICKUP = 1277
local PICKUPS, PICKUP_N, PICKUP_SIZE = 0x9788C0, 620, 0x20
local hiddenPickups = {}  -- pickup address -> original regeneration time
local hiddenBlips = {}    -- radar trace address -> original +0x26 byte

local function radarTraces()
	local f = 0x582870
	for k = 0, 0x30 do
		if mem.u8(f + k) == 0x66 and mem.u8(f + k + 1) == 0x3B and mem.u8(f + k + 2) == 0x8A then
			return mem.u32(f + k + 3) - 0x14
		end
	end
	return 0xBA86F0
end

local function hideSavePoints()
	local spots = {}
	for i = 0, PICKUP_N - 1 do
		local p = PICKUPS + i * PICKUP_SIZE
		if mem.u8(p + 0x1C) ~= 0 and mem.i16(p + 0x18) == M.SAVE_PICKUP then
			if not hiddenPickups[p] then hiddenPickups[p] = mem.u32(p + 0x0C) end
			mem.w32(p + 0x0C, 0xFFFFFFFF)
			local fl = mem.u8(p + 0x1D)
			if fl % 2 == 0 then mem.w8(p + 0x1D, fl + 1) end
			local obj = mem.u32(p + 4)
			if obj ~= 0 then
				local ef = mem.u8(obj + 0x1C)
				if ef >= 0x80 then mem.w8(obj + 0x1C, ef - 0x80) end
			end
			spots[#spots + 1] = {mem.i16(p + 0x10) / 8, mem.i16(p + 0x12) / 8}
		end
	end
	if #spots == 0 then return end
	local trace = radarTraces()
	for i = 0, 8749 do
		local e = trace + i * 0x28
		local s = mem.u8(e + 0x24)
		if (s == 35 or s == 28) and bit.band(mem.u8(e + 0x25), 2) ~= 0 then
			local x, y = mem.f32(e + 8), mem.f32(e + 12)
			for _, sp in ipairs(spots) do
				if math.abs(sp[1] - x) < 3 and math.abs(sp[2] - y) < 3 then
					local d = mem.u8(e + 0x26)
					if d % 4 ~= 0 then
						if not hiddenBlips[e] then hiddenBlips[e] = d end
						mem.w8(e + 0x26, d - d % 4)
					end
					break
				end
			end
		end
	end
end

local function showSavePoints()
	for p, regen in pairs(hiddenPickups) do
		if mem.i16(p + 0x18) == M.SAVE_PICKUP then
			mem.w32(p + 0x0C, regen)
			local fl = mem.u8(p + 0x1D)
			if fl % 2 == 1 then mem.w8(p + 0x1D, fl - 1) end
		end
	end
	for e, d in pairs(hiddenBlips) do
		local now = mem.u8(e + 0x26)
		if now % 4 == 0 then mem.w8(e + 0x26, now + d % 4) end
	end
	hiddenPickups, hiddenBlips = {}, {}
end

local function protect(at, n, fn)
	local old = ffi.new('uint32_t[1]')
	if ffi.C.VirtualProtect(ffi.cast('void*', at), n, 0x40, old) == 0 then return false end
	fn()
	ffi.C.VirtualProtect(ffi.cast('void*', at), n, old[0], old)
	return true
end

local function same(at, list)
	for i, b in ipairs(list) do
		if mem.u8(at + i - 1) ~= b then return false end
	end
	return true
end

local function code(c, on)
	local at, have, want = c[1], c[2], c[3]
	if not on then have, want = want, have end
	if same(at, want) then return true end
	if not same(at, have) then return false end
	return protect(at, #want, function()
		for i, b in ipairs(want) do mem.w8(at + i - 1, b) end
	end)
end

-- `0ADC` / `8ADC` with a string operand: 0E len chars, or 09 / 0F fixed.
local function cheatString(d, at)
	local t = d:byte(at + 2)
	local s, len
	if t == 0x0E then
		len = d:byte(at + 3)
		s = at + 4
	elseif t == 0x09 or t == 0x0F then
		len = t == 0x09 and 8 or 16
		s = at + 3
	else
		return nil
	end
	local text = d:sub(s, s + len - 1):gsub('%z.*', '')
	if text == '' or not text:match('^[%w_]+$') then return nil end
	return s - 1, text
end

local function scan()
	local f = io.open(getGameDirectory() .. '\\data\\script\\main.scm', 'rb')
	if not f then return 'нет main.scm' end
	local d = f:read('*a')
	f:close()
	local function u32(o) local a, b, c, e = d:byte(o + 1, o + 4) return a + b * 256 + c * 65536 + e * 16777216 end
	local function u16(o) local a, b = d:byte(o + 1, o + 2) return a + b * 256 end
	local s3 = u32(u32(3) + 3)
	mainSize = u32(s3 + 8)
	local starts = {}
	for k = 0, u16(s3 + 16) - 1 do starts[#starts + 1] = u32(s3 + 24 + k * 4) end
	starts[#starts + 1] = #d
	local function missionOf(off)
		for k = 1, #starts - 1 do
			if off >= starts[k] and off < starts[k + 1] then return starts[k] end
		end
	end
	local kept, cut = {}, 0
	for _, op in ipairs({'\220\10', '\220\138'}) do
		local at = 1
		while true do
			at = d:find(op, at, true)
			if not at then break end
			local off, text = cheatString(d, at)
			if off then
				if QUEST[text] then
					kept[text] = true
				else
					cut = cut + 1
					local site = {off, text:byte(1)}
					if off < mainSize then
						main[#main + 1] = site
					else
						local m = missionOf(off)
						if m then
							local sig = d:sub(m + 1, m + SIG)
							local list = missions[sig] or {}
							list[#list + 1] = {off - m, site[2]}
							missions[sig] = list
						end
					end
				end
			end
			at = at + 2
		end
	end
	local k = {}
	for t in pairs(kept) do k[#k + 1] = t end
	log(string.format('читы: %d проверок убрано, оставлены коды квестов %s', cut, table.concat(k, ' ')))
	local at = 1
	while true do
		at = d:find('\216\3', at, true)
		if not at or at > mainSize then break end
		local before = d:sub(at - 4, at - 1)
		if before == '\240\3\4\0' or before == '\1\0\4\10' or d:sub(at - 7, at - 5) == '\77\0\1' then
			saves[#saves + 1] = at - 1
		end
		at = at + 2
	end
	log(string.format('сохранения: %d вызовов экрана сохранения убрано', #saves))
	-- 03A4 "SLOWMO", then 0086 $energy, $max
	at = d:find('\164\3\9SLOWMO\0\0', 1, true)
	if at and d:byte(at + 11) == 0x86 and d:byte(at + 12) == 0 and d:byte(at + 13) == 2 then
		energy = u16(at + 13)
		log(string.format('Энергия $%d доступна только заражённым в Versus', energy))
	else
		log('замедление: поток SLOWMO не найден')
	end
end

local function mark(at, sites, on)
	for _, s in ipairs(sites) do
		local p = at + s[1]
		local from, to = s[2], MARK
		if not on then from, to = to, from end
		if mem.u8(p) == from then mem.w8(p, to) end
	end
end

local function cutSaves(base, on)
	local from, to = SAVE_SCREEN, 0
	if not on then from, to = to, from end
	for _, off in ipairs(saves) do
		if mem.u16(base + off) == from then mem.w16(base + off, to) end
	end
end

local function loadedMission()
	local base = mem.scmBase()
	if base == 0 then return 0, nil end
	local block = base + mainSize
	return block, missions[ffi.string(ffi.cast('const char*', block), SIG)]
end

local function clearWanted()
	if not PLAYER_HANDLE then return end
	if type(isPlayerPlaying) == 'function' and not isPlayerPlaying(PLAYER_HANDLE) then return end
	if type(setMaxWantedLevel) == 'function' then setMaxWantedLevel(0) end
	if type(storeWantedLevel) == 'function' and storeWantedLevel(PLAYER_HANDLE) > 0 then
		if type(clearWantedLevel) == 'function' then clearWantedLevel(PLAYER_HANDLE) end
	end
end

function M.install()
	local ok, err = pcall(scan)
	if not ok or err then log('читы: ' .. tostring(err)) end
	for i, c in ipairs(CODE) do
		patched[i] = code(c, true)
		if not patched[i] then log(string.format('правило %X: не тот код игры', c[1])) end
	end
end

function M.step(now)
	if mem.f32(TIME_SCALE) ~= 1.0 then mem.wf32(TIME_SCALE, 1.0) end
	if mainSize == 0 then return end
	local base = mem.scmBase()
	if base == 0 then return end
	if energy and not mem.infected(base) then
		local at = base + energy
		if mem.f32(at) ~= 0 then mem.wf32(at, 0) end
	end
	if now - mainAt > 1000 then
		mainAt = now
		mark(base, main, true)
		cutSaves(base, true)
		hideSavePoints()
		pcall(clearWanted)
	end
	if now - missionAt > 100 then
		missionAt = now
		local block, sites = loadedMission()
		if sites then mark(block, sites, true) end
	end
end

function M.clear()
	for i, c in ipairs(CODE) do
		if patched[i] then code(c, false) end
	end
	patched = {}
	showSavePoints()
	if mainSize == 0 then return end
	local base = mem.scmBase()
	if base == 0 then return end
	mark(base, main, false)
	cutSaves(base, false)
	local block, sites = loadedMission()
	if sites then mark(block, sites, false) end
end

return M