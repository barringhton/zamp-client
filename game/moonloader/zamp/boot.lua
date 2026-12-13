-- Zombie Andreas start-up: skip the menu and the story tutorial and land in
-- the mode the launcher selected, then keep the shared clock and weather.

local ffi = require 'ffi'
local bit = require 'bit'
local mem = require 'zamp.mem'
local log = require('zamp.ui').log

local M = {}

local MENU_ACTIVE = 0xBA67A4

local function call(name, ...)
	local fn = _G[name]
	if type(fn) ~= 'function' then return nil end
	local ok, a, b, c, d = pcall(fn, ...)
	if ok then return a, b, c, d end
end
M.call = call

function M.menuOn()
	return mem.u8(MENU_ACTIVE) == 1
end

function M.playing()
	local ok = call('isPlayerPlaying', PLAYER_HANDLE)
	return ok == true or ok == 1
end

local booted, released, connectedAt, introMuted = false, false, 0, false
local officeSkipped     -- nil until this map's main.scm is checked for the office
local outsideAt         -- when the player last left the start-up scenes
local SETTLE = 1        -- seconds there before taking over: the way from the
                        -- menu to the office passes a spot for ~0.3 s
local WATCHDOG = 3.5    -- seconds survival may still restart the mode

function M.connected(now)
	connectedAt = now
	if M.inWorld() then
		booted, released = true, true
		outsideAt = outsideAt or (now - WATCHDOG)
	else
		booted, released, outsideAt = false, false, nil
	end
end

-- Press "start game" in the main menu once the server has answered.
local function bootGame(now)
	if booted or not M.menuOn() or now - connectedAt < 1.5 then return end
	booted = true
	local ok, err = pcall(function()
		ffi.cast('void (__thiscall*)(uintptr_t)', 0x573330)(0xBA6748)
	end)
	log('меню пропущено ' .. (ok and '' or tostring(err)))
end

-- The tutorial starts usher_music and never releases it. These SCM globals
-- hold the CLEO audio handles.
local AUDIO_GLOBALS = {51840, 51848, 49964, 51928, 52140, 53644}

-- A CLEO stream object keeps its BASS channel right after the vtable. BASS
-- checks handles itself, so a wrong guess is a no-op.
ffi.cdef[[
uint32_t BASS_ChannelIsActive(uint32_t handle);
int BASS_ChannelPause(uint32_t handle);
typedef struct {
	void* BaseAddress;
	void* AllocationBase;
	uint32_t AllocationProtect;
	size_t RegionSize;
	uint32_t State;
	uint32_t Protect;
	uint32_t Type;
} ZMBI;
size_t __stdcall VirtualQuery(const void* lpAddress, ZMBI* lpBuffer, size_t dwLength);
]]
local bassOk, bass = pcall(ffi.load, 'bass')
local mbi = ffi.new('ZMBI[1]')
local function readableAddr(a)
	if a < 0x10000 or a >= 0x7FFF0000 or (a % 4) ~= 0 then return false end
	if ffi.C.VirtualQuery(ffi.cast('const void*', a), mbi, ffi.sizeof('ZMBI')) == 0 then return false end
	if mbi[0].State ~= 0x1000 then return false end -- MEM_COMMIT
	local p = mbi[0].Protect
	return p == 0x02 or p == 0x04 or p == 0x20 or p == 0x40
end

local function stopIntroAudio()
	if not bassOk then return end
	local base = mem.scmBase()
	if base == 0 then return end
	for _, off in ipairs(AUDIO_GLOBALS) do
		local obj = mem.u32(base + off)
		if readableAddr(obj) then
			local vt = mem.u32(obj)
			if vt > 0x400000 and readableAddr(vt) then
				for _, at in ipairs({4, 8}) do
					local ch = mem.u32(obj + at)
					if ch ~= 0 and bass.BASS_ChannelIsActive(ch) == 1 then bass.BASS_ChannelPause(ch) end
				end
			end
		end
	end
end

-- Death re-reads GAMEMODE_AUTOSELECT; still 1 means fade to black and a
-- restart of the mode. Turn it off once we are in. The launcher re-arms it.
-- The mode's start-up is still reading it when the player first appears, and
-- -1 then makes it start the whole mode over, menu and office included.
local DISARM_AFTER = 15
local disarmAt
local function disarmRestart()
	local path = getGameDirectory() .. '\\saves\\ZACM.set'
	local f = io.open(path, 'rb')
	if not f then return end
	local text = f:read('*a')
	f:close()
	local keys = {
		GAMEMODE_AUTOSELECT = '-1',
		GAMEMODE_AUTOSELECT_CRASH = '0',
		GAMEMODE_AUTOSELECT_TIMER = '0',
		GAMEMODE_AUTOSELECT_RESTART_WHOLE_GAME = '0',
	}
	for key, value in pairs(keys) do
		local n
		text, n = text:gsub(key .. '=[^\r\n]*', key .. '=' .. value, 1)
		if n == 0 then text = text .. '\r\n' .. key .. '=' .. value end
	end
	local w = io.open(path, 'wb')
	if not w then return end
	w:write(text)
	w:close()
	local base = mem.scmBase()
	if base ~= 0 then mem.wi32(base + 51668, -1) end
end

-- Zombie Andreas's start-up scenes: the mode menu runs with the player high
-- above the sea, then the office shows the build title. Both stay behind the
-- loading curtain, like the plain fade on the United maps.
local function startScene(x, y, z)
	if math.abs(x - 987.6) < 30 and math.abs(y + 1612.5) < 30 then return true end
	return z > 1000 and math.abs(x - 1378) < 60 and math.abs(y + 3932) < 60
end

local function scriptRunning(name)
	local s, n = mem.u32(mem.ACTIVE_SCRIPTS), 0
	while s ~= 0 and n < 4000 do
		if ffi.string(ffi.cast('const char*', s + 8), 8):match('^[^%z]*') == name then return true end
		s, n = mem.u32(s), n + 1
	end
	return false
end

-- Also covers a fresh spawn until survival's start check is over.
function M.loading(now)
	if M.menuOn() then return false end
	if scriptRunning('main') then return true end
	local ped = mem.playerPed()
	if ped == 0 then return true end
	local x, y, z = mem.pos(ped)
	if not x or x ~= x or math.abs(x) > 20000 or (x == 0 and y == 0) then return true end
	if startScene(x, y, z) then return true end
	return outsideAt ~= nil and now - outsideAt < WATCHDOG
end

-- The office scene puts the player in interior 1 with its lighting
-- (04BB 1, 0860 1, 04F9 1 0). The launcher's autoselect starts the mode
-- straight from there (main, scm+0x44C41) without the way out, so the
-- street kept the office's interior, grey sky and lighting, and INT_ZOM
-- (0x0E2B89) took it for a house: it froze the outdoor peds and cars and
-- raised "in an interior" ($55908), which stops every outdoor spawner.
-- main only builds the office while $51832 is 0 (scm+0x42D8E, +0x4472A,
-- +0x44958, +0x5A2CF) and sets it itself on the way in, so raising it first
-- leaves the office out entirely.
local OFFICE_BUILT = 51828
local OFFICE_CHECK = {0x38, 0x00, 0x02, 0x74, 0xCA, 0x04, 0x00} -- 0038 $51828 == 0

local function officeScm()
	local at = mem.scmBase() + 0x42C6D
	for i, b in ipairs(OFFICE_CHECK) do
		if mem.u8(at + i - 1) ~= b then return false end
	end
	return true
end

local function skipOffice()
	local base = mem.scmBase()
	if base == 0 then return end
	if officeSkipped == nil then officeSkipped = officeScm() end
	if not officeSkipped or not scriptRunning('main') then return end
	local at = base + OFFICE_BUILT
	if mem.i32(at) == 0 then
		mem.wi32(at, 1)
		log('офис пропущен')
	end
end

-- The office ends in a stuck fade and a scripted camera while the player
-- already stands in the city. Give the gameplay camera back right away:
-- survival's start (GMD_SRV, 0x0B6082) waits 3 s for the squad to join the
-- player and otherwise ends the game and starts the mode over, which it also
-- does after a bad spawn.
local function releaseWorld(now)
	if M.menuOn() then return end
	local ped = mem.playerPed()
	if ped == 0 then return end
	local x, y, z = mem.pos(ped)
	if not x or math.abs(x) > 20000 or startScene(x, y, z) then
		released, outsideAt = false, nil
		return
	end
	outsideAt = outsideAt or now
	if now - outsideAt < SETTLE then return end
	if released then return end
	released = true
	call('switchWidescreen', false)
	call('fade', 0, 1)
	call('setPlayerControl', PLAYER_HANDLE, true)
	call('restoreCameraJumpcut')
	call('setCameraBehindPlayer')
	-- Only pause tutorial intro audio once in open-world modes; pausing these
	-- globals in crazy/versus/hold mutes mode music and wave audio.
	if not introMuted then
		introMuted = true
		if not scriptRunning('gmd_crz') and not scriptRunning('waves')
			and not scriptRunning('gmd_vrs') and not scriptRunning('inf_wvs')
			and not scriptRunning('gmd_hld') then
			pcall(stopIntroAudio)
		end
	end
	disarmAt = now + DISARM_AFTER
	call('requestCollision', x, y)
	log(string.format('в мире %.0f %.0f %.0f', x, y, z))
end

-- The player's inventory (I) is the INV_SYS thread. Story, hold and the other
-- modes start it; survival's start block for it (scm+0x0B6D54) is never
-- reached, so the thread is started here once survival has settled. It never
-- ends, and a new game drops it with the rest of the scripts.
local INV_SYS = 0x12B7F3
local INV_HEAD = {0xA4, 0x03, 0x09, 0x49, 0x4E, 0x56, 0x5F, 0x53, 0x59, 0x53} -- 03A4 "INV_SYS"
local SURVIVAL = 51672
local startScript = ffi.cast('void *(__cdecl *)(uint8_t *)', 0x464C20) -- CTheScripts::StartNewScript
local inventoryAt, inventoryOn = 0, false

local function startInventory(now)
	if not released or not outsideAt or now - outsideAt < WATCHDOG then
		inventoryOn = false
		return
	end
	if now < inventoryAt then return end
	inventoryAt = now + 2
	if scriptRunning('inv_sys') then
		inventoryOn = true
		return
	end
	local base = mem.scmBase()
	if base == 0 or mem.i32(base + SURVIVAL) ~= 1 then
		inventoryOn = false
		return
	end
	inventoryOn = false
	for i, b in ipairs(INV_HEAD) do
		if mem.u8(base + INV_SYS + i - 1) ~= b then return end
	end
	startScript(ffi.cast('uint8_t *', base + INV_SYS))
	log('инвентарь запущен')
end

-- Survival, escape and mutation start with the player proofed: GMD_SRV sets
-- $54764 (scm+0x0B1A0E) and C_DOOR applies 02AB player 1,1,1,1,1 every frame
-- while it is 1. Only the unreached start block above clears it
-- (scm+0x0B6E69), and a proofed player takes no hits from zombies or NPCs of
-- their own game (other players' hits still land), so it is cleared here.
local SPAWN_GUARD = 54764
local GUARD_TEST = 0x2AAD65 -- C_DOOR: 0038 $54764 == 1
local GUARD_HEAD = {0x38, 0x00, 0x02, 0xEC, 0xD5, 0x04, 0x01}

local function endSpawnGuard(now)
	if not released or not outsideAt or now - outsideAt < WATCHDOG then return end
	local base = mem.scmBase()
	if base == 0 or mem.i32(base + SPAWN_GUARD) ~= 1 then return end
	for i, b in ipairs(GUARD_HEAD) do
		if mem.u8(base + GUARD_TEST + i - 1) ~= b then return end
	end
	mem.wi32(base + SPAWN_GUARD, 0)
	call('setCharProofs', PLAYER_PED, false, false, false, false, false)
	log('защита после появления снята')
end

-- 81.9e GMD_SRV at 0xBB6FF: 04EA 02 4C D5 tests DUMMY_OBJECT
-- without checking that it exists. The spawners (ARMY_SP, SWAT_SP, ...)
-- create it on their first pass, which used to come first while the menus
-- and fades ran; with those skipped, GMD_SRV gets there on handle 0 and the
-- game crashes. Created here the same way (029B 321, invisible, no
-- collision), the spawners then reuse it.
local ESCAPE, PROBE, PROBE_MODEL = 49196, 0xD54C, 321

local function escapeProbe()
	local base = mem.scmBase()
	if base == 0 or mem.i32(base + ESCAPE) ~= 1 then return end
	if mem.u16(base + 0xBB6FF) ~= 0x04EA or mem.u16(base + 0xBB702) ~= PROBE then return end
	local h = mem.i32(base + PROBE)
	if h ~= 0 and call('doesObjectExist', h) then return end
	local ped = mem.playerPed()
	if ped == 0 then return end
	local x, y = mem.pos(ped)
	if not x or x ~= x then return end
	if not call('hasModelLoaded', PROBE_MODEL) then
		call('requestModel', PROBE_MODEL)
		return
	end
	local obj = call('createObject', PROBE_MODEL, x, y, 40.0)
	if not obj or not call('doesObjectExist', obj) then return end
	call('setObjectVisible', obj, false)
	call('setObjectCollision', obj, false)
	mem.wi32(base + PROBE, obj)
end

-- Survival has settled and its inventory thread runs: the counts are the
-- player's own.
function M.inventoryReady()
	return inventoryOn and not M.menuOn()
end

function M.step(now)
	pcall(bootGame, now)
	pcall(escapeProbe)
	-- A skipped spawn fade may leave the local ped hidden while its
	-- independently rendered backpack is visible. Never reveal menu actors.
	local base = mem.scmBase()
	if base ~= 0 and mem.i32(base+ESCAPE)==1 and M.inWorld() and not M.loading(now) then
		local p = mem.playerPed()
		if p ~= 0 and bit.band(mem.u32(p+mem.E_FLAGS),0x80)==0
			and mem.f32(p+mem.P_HEALTH)>0 and mem.pedInCar(p)==0
			and call('isPlayerControlOn',PLAYER_HANDLE) and not call('getFadingStatus') then
			call('setCharVisible',PLAYER_PED,true)
		end
	end
	pcall(skipOffice)
	pcall(releaseWorld, now)
	pcall(startInventory, now)
	pcall(endSpawnGuard, now)
	if disarmAt and now > disarmAt then
		disarmAt = nil
		pcall(disarmRestart)
	end
end

function M.mainRunning()
	return scriptRunning('main')
end

function M.inWorld()
	if M.menuOn() or scriptRunning('main') or not M.playing() then return false end
	local ped = mem.playerPed()
	if ped == 0 then return false end
	local x, y, z = mem.pos(ped)
	if not x or x ~= x or math.abs(x) >= 20000 or (x == 0 and y == 0) then return false end
	return not startScene(x, y, z)
end

-- Another mode or map needs a fresh game: the launcher waits for this process
-- to exit, sets the game up for the server and starts it again.
ffi.cdef[[
uint32_t GetCurrentProcessId(void);
intptr_t ShellExecuteA(void *hwnd, const char *op, const char *file, const char *params, const char *dir, int show);
]]
local RS_QUIT = 0xC17050

function M.relaunch(host, port)
	local dir = getGameDirectory()
	local exe = dir .. '\\zamp.exe'
	local f = io.open(exe, 'rb')
	if not f then return false, 'нет zamp.exe' end
	f:close()
	local args = string.format('--relaunch %d "%s:%d"', ffi.C.GetCurrentProcessId(), host, port)
	local r = tonumber(ffi.load('shell32').ShellExecuteA(nil, 'open', exe, args, dir, 1))
	if not r or r <= 32 then return false, 'ShellExecute ' .. tostring(r) end
	log('перезапуск в другом режиме: ' .. exe .. ' ' .. args)
	mem.w32(RS_QUIT, 1)
	return true
end

-- Shared clock. The mode script rewrites time every frame, so this runs
-- again right before the frame is presented.
-- Date: 0xB70154 day and 0xB70155 month (the HUD shows them), 0xB7014E day
-- of the week.
local hour, minute, weather, day, month, wday
function M.setClock(w, h, m, d, mo, wd)
	if w and w >= 0 and w <= 255 then
		-- United VC timecyc: 2/3 blow out highlights, 5 is a blue filter.
		-- Keep old servers deterministic and leave the Stories profile alone.
		if M.map == 'vc' then
			if w == 2 or w == 6 then w = 1 elseif w == 3 then w = 0 elseif w >= 5 then w = 4 end
		end
		weather = w
	end
	if h then hour = h % 24 end
	if m then minute = m % 60 end
	if d and d >= 1 and d <= 31 and mo and mo >= 1 and mo <= 12 then
		day, month, wday = d, mo, wd
	end
end

function M.applyClock()
	if mem.scmBase() == 0 then return end
	if mem.f32(0xB7CB64) ~= 1.0 then mem.wf32(0xB7CB64, 1.0) end
	if not hour then return end
	mem.w8(0xB70153, hour)
	mem.w8(0xB70152, minute or 0)
	if day then
		mem.w8(0xB70154, day)
		mem.w8(0xB70155, month)
		if wday and wday >= 1 and wday <= 7 then mem.w8(0xB7014E, wday) end
	end
	mem.w8(0xB70150, 0)
	mem.w32(0xB7015C, 86400000)
	if weather then
		ffi.cast('int16_t*', 0xC81318)[0] = weather
		ffi.cast('int16_t*', 0xC8131C)[0] = weather
		ffi.cast('int16_t*', 0xC81320)[0] = weather
		mem.wf32(0xC8130C, 0.0)
	end
end

return M