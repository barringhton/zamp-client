-- Track the native multiplayer start and keep the shared clock and weather.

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

-- The main script is the only owner of the startup scene. Once GMD_SRV
-- has built the squad it creates INV_SYS and clears ASS_FLAG. Waiting on
-- those events covers slower spawns without padding every round by 3.5 s.
local mainActive,inventoryOn,released,needsSquad=true,false,false,false
local ASS_FLAG=0xD5EC

function M.connected(mode)
	needsSquad=mode==0 or mode==1 or mode==2 or mode==6 or mode==9
	released=false
end

-- Cache these flags once per game frame instead of scanning the entire
-- running script list on each loading, chat, HUD and networking check.
function M.pollScripts()
	local s,n=mem.u32(mem.ACTIVE_SCRIPTS),0
	local active,inv=false,false
	while s~=0 and n<4000 do
		local prefix=mem.u32(s+8)
		if prefix==0x6e69616d and mem.u8(s+12)==0 then active=true end -- main
		if prefix==0x5f766e69 and mem.u32(s+12)==0x00737973 then inv=true end -- inv_sys
		if active and inv then break end
		s,n=mem.u32(s),n+1
	end
	mainActive,inventoryOn=active,inv
	if active then released=false end
end

-- Hud System.txt remembers the previous armour in 9@ across each of its
-- three frame waits. On a load the temporary starting roll is not damage.
-- Reset the baseline only at those waits, for the current player's HUD.
function M.restoreArmour(pp,value)
	local addr=pp+mem.P_ARMOUR
	mem.wf32(addr,value)
	local base=mem.scmBase()
	if base==0 then return end
	local s=mem.u32(mem.ACTIVE_SCRIPTS)
	for n=1,4000 do
		if s==0 then break end
		local ip=mem.u32(s+0x14)-base
		if (ip==0x10e016 or ip==0x11e65c or ip==0x11e7f6)
			and mem.u32(s+0x3c+27*4)==addr and ffi.string(ffi.cast('const char*',s+8),7):lower()=='hud_sys' then
			mem.wf32(s+0x3c+9*4,value)
			return
		end
		s=mem.u32(s)
	end
end

local function startScene(x,y,z)
	return z>1000 and math.abs(x-1378)<60 and math.abs(y+3932)<60
end

function M.loading()
	if M.menuOn() then return false end
	return mainActive or not released
end

local function releaseWorld()
	if released or not M.inWorld() then return end
	local base=mem.scmBase()
	if needsSquad and (base==0 or not inventoryOn or mem.i32(base+ASS_FLAG)==1) then return end
	released=true
	log('=== ZAMP: world ready')
end

-- Session.txt reuses two dormant mode-panel rows. They are cleared
-- by GTA before each new game. No Lua input or polling in the showroom.
local ESCAPE = 49196
function M.showroom()
	local base=mem.scmBase()
	return mainActive and base~=0 and mem.i32(base+0xcaf8)==2
end

-- Survival has settled and its inventory thread runs: the counts are the
-- player's own.
function M.inventoryReady()
	return inventoryOn and not M.menuOn()
end

function M.step(now)
	pcall(releaseWorld)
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

end

function M.mainRunning()
	return mainActive
end

function M.inWorld()
	if M.menuOn() or mainActive or not M.playing() then return false end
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

function M.relaunch(host, port, nick)
	local dir = getGameDirectory()
	local exe = dir .. '\\zamp.exe'
	local f = io.open(exe, 'rb')
	if not f then return false, 'нет zamp.exe' end
	f:close()
	local args = string.format('--relaunch %d "%s:%d" %s', ffi.C.GetCurrentProcessId(), host, port, nick)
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

function M.calendarMonth() return month end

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
