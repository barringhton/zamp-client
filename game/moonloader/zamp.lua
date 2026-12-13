script_name('ZAMP')
script_author('ZAMP')
script_description('Zombie Andreas multiplayer client')

local ffi = require 'ffi'
local P = require 'zamp.proto'
local Net = require 'zamp.net'
local W = require 'zamp.world'
local boot = require 'zamp.boot'
local ui = require 'zamp.ui'
local i18n = require 'zamp.i18n'
local mem = require 'zamp.mem'
local fixes = require 'zamp.fixes'
local names = require 'zamp.names'
local state = require 'zamp.state'
local rules = require 'zamp.rules'
local group = require 'zamp.group'
local scripttext = require 'zamp.scripttext'
local seat = require 'zamp.seat'
local inv = require 'zamp.inv'
local weapons = require 'zamp.weapons'
local gunmenu = require 'zamp.gunmenu'
local match = require 'zamp.match'
local keys = require 'zamp.keys'
local vk = require 'vkeys'
local wm = require 'windows.message'

ffi.cdef[[
int QueryPerformanceCounter(int64_t*);
int QueryPerformanceFrequency(int64_t*);
void* GetForegroundWindow(void);
uint32_t GetWindowThreadProcessId(void*, uint32_t*);
uint32_t GetCurrentProcessId(void);
void ExitProcess(uint32_t uExitCode);
]]

local qpc = ffi.new('int64_t[1]')
ffi.C.QueryPerformanceFrequency(qpc)
local qpf = tonumber(qpc[0]) / 1000
local function clock()
	ffi.C.QueryPerformanceCounter(qpc)
	return tonumber(qpc[0]) / qpf
end

local myPid = ffi.C.GetCurrentProcessId()
local fgPid = ffi.new('uint32_t[1]')
local function windowFocused()
	local hwnd = ffi.C.GetForegroundWindow()
	if hwnd == nil then return false end
	fgPid[0] = 0
	ffi.C.GetWindowThreadProcessId(hwnd, fgPid)
	return fgPid[0] == myPid
end

local session, net
local welcomed = false
local kicked
local info = {}
local lastHello, helloDelay, lastPing, pingMs = 0, 1000, 0, 0
local rttEwma, offJumps = nil, 0
local statusAt = 0
local pongs = {}
local inbox = {}
local pausedInbox = {}
local tmpInbox = {}
local lastActiveAt, lastActX, lastActY, lastActH = 0, nil, nil, nil
local AFK_IDLE_MS = 60000
-- where the main loop is, reported by onD3DPresent if it stops advancing
local stage, stageMsg, mainAt, stallSent = 'start', nil, 0, false

local function loadSession()
	local s
	local ok, t = pcall(dofile, getWorkingDirectory() .. '\\zamp\\session.lua')
	if ok and type(t) == 'table' then s = t end
	local env = os.getenv
	if env('ZAMP_HOST') then
		s = s or {}
		s.host = env('ZAMP_HOST')
	end
	if s then
		s.port = tonumber(env('ZAMP_PORT') or s.port) or 7777
		s.nick = env('ZAMP_NICK') or s.nick or 'Survivor'
	end
	if s and not s.host then return nil end
	return s
end

-- Screenshot on the next presented frame, while the back buffer holds it.
local shotPath
local function shot(name)
	shotPath = getGameDirectory() .. '\\zamp-source\\shots\\' .. (name or 'shot') .. '.bmp'
	return shotPath
end

local function takeShot()
	local path = shotPath
	shotPath = nil
	local ok, err = require('zamp.shot').capture(path)
	if not ok then ui.log('снимок: ' .. tostring(err)) end
end

-- remote Lua console for development (server: lua <id|all> <code>)
local function devRun(rd)
	local req, code = rd:u32(), rd:str16()
	local out = {}
	local oldPrint = print
	print = function(...)
		local t = {}
		for i = 1, select('#', ...) do t[#t + 1] = tostring((select(i, ...))) end
		out[#out + 1] = table.concat(t, '\t')
	end
	local fn, err = loadstring('return ' .. code, 'dev')
	if not fn then fn, err = loadstring(code, 'dev') end
	if fn then
		setfenv(fn, setmetatable({W = W, mem = mem, P = P, boot = boot, ui = ui, net = net, ffi = ffi, state = state, rules = rules, group = group, seat = seat,
			inv = inv, bit = require 'bit', shot = shot}, {__index = _G}))
		local res = {pcall(fn)}
		if not res[1] then
			out[#out + 1] = 'ошибка: ' .. tostring(res[2])
		else
			for i = 2, #res do out[#out + 1] = tostring(res[i]) end
		end
	else
		out[#out + 1] = 'синтаксис: ' .. tostring(err)
	end
	print = oldPrint
	local text = table.concat(out, '\n')
	if text == '' then text = 'ok' end
	for i = 1, #text, 900 do
		net:sendReliable(P.DEVOUT, P.writer(1000):u32(req):str16(text:sub(i, i + 899)):string())
	end
end

-- The game runs the map and mode number the launcher started it for
-- (session.lua). When the server runs others, restart through the launcher.
local relaunchAt
local function checkMode(mode, map, auto, now)
	boot.map = map
	W.setMode(mode)
	if not session.map then
		session.map, session.auto = map, auto
	end
	if session.map == map and session.auto == auto then
		relaunchAt = nil
	elseif not relaunchAt then
		relaunchAt = now + 5000
		ui.say(i18n.t('relaunch_soon', mode, map), 0xFFFFD060)
	end
end

local function relaunch()
	relaunchAt = nil
	local ok, err = boot.relaunch(session.host, session.port)
	if not ok then
		ui.log('перезапуск: ' .. tostring(err))
		kicked = i18n.t('relaunch_fail')
		ui.say(i18n.t('disconnected', kicked), 0xFFFF6060)
		for _ = 1, 3 do net:send(P.BYE, '') end
	end
end

local function onWelcome(rd, now)
	local id = rd:u16()
	info.mode, info.map, info.host = rd:str(), rd:str(), rd:str()
	info.auto = rd:u8()
	checkMode(info.mode, info.map, info.auto, now)
	local hour, minute, weather = rd:u8(), rd:u8(), rd:u16()
	local serverNow = rd:u32()
	W.stream = rd:u16()
	info.color = rd:u32()
	info.nick = rd:str()
	local day, month, wday = rd:u8(), rd:u8(), rd:u8()
	if rd.bad then day = nil end
	helloDelay = 1000
	-- Ignore duplicate WELCOME replies from in-flight HELLO packets.
	if welcomed and id == W.myId() then
		boot.setClock(weather, hour, minute, day, month, wday)
		return
	end
	pcall(names.setNick, info.nick)
	W.setId(id)
	match.connected(id)
	W.setOffset(serverNow - now)
	pongs, lastPing, rttEwma, offJumps = {}, 0, nil, 0
	if net and net.setRtt then net:setRtt(0) end
	boot.setClock(weather, hour, minute, day, month, wday)
	boot.connected(now / 1000)
	inv.connected()
	welcomed = true
	ui.say(i18n.t('connected', info.host, info.nick, id), 0xFF80FF80)
end

local function onPong(rd, now)
	local t, srv = rd:u32(), rd:u32()
	if rd.bad then return end
	local rtt = (now % 4294967296) - t
	if rtt < -2147483648 then rtt = rtt + 4294967296 end
	if rtt < 0 or rtt > 5000 then return end
	local alpha = #pongs < 4 and 0.5 or 0.25
	rttEwma = rttEwma and (rttEwma + (rtt - rttEwma) * alpha) or rtt
	pingMs = math.floor(rttEwma + 0.5)
	W.setPing(pingMs)
	if net and net.setRtt then net:setRtt(pingMs) end
	pongs[#pongs + 1] = {rtt = rtt, off = srv + rtt / 2 - now}
	if #pongs > 12 then table.remove(pongs, 1) end
	local best = pongs[1]
	for _, p in ipairs(pongs) do
		if p.rtt < best.rtt then best = p end
	end
	local cur = W.serverNow() - now
	if #pongs <= 4 then
		offJumps = 0
		W.setOffset(best.off)
		return
	end
	-- Ignore single outlier RTT spikes for clock offset updates.
	if rtt > best.rtt * 2 + 60 then return end
	if math.abs(best.off - cur) > 300 then
		offJumps = offJumps + 1
		if offJumps >= 2 then
			offJumps = 0
			W.setOffset(best.off)
		end
	else
		offJumps = 0
		W.setOffset(cur + (best.off - cur) * 0.15)
	end
end

local function onChat(rd)
	local from, kind, text = rd:u16(), rd:u8(), rd:str16()
	if kind == 1 then
		ui.say(text, 0xFFFFD060)
	elseif kind == 2 then
		ui.say('* ' .. text, 0xFFC080FF)
	else
		local p = W.players[from]
		local nick = (from == W.myId() and info.nick) or (p and p.nick) or ('#' .. from)
		local color = (from == W.myId() and info.color) or (p and p.color) or 0xFFFFFFFF
		ui.say(nick .. ': ' .. text, color)
	end
end

local specTarget = 0
local specArea = 0
local isRcon = false
local wpScanAt = 0
local lastWpX, lastWpY = nil, nil
local pendingMapTp = nil -- {x, y, step, tries, car, freezeOn}

local function probeSafeGroundZ(wx, wy)
	-- Probe from high sky straight down with buildings+objects collision (handles bridges,
	-- roofs, hills, and ZA custom mapping), falling back to getGroundZFor3dCoord.
	local okL, hit, col = pcall(processLineOfSight, wx, wy, 450.0, wx, wy, -50.0, true, false, false, true, false, false, false, false)
	if okL and hit and type(col) == 'table' and col.position and type(col.position[3]) == 'number' and col.position[3] > -40 then
		return col.position[3]
	end
	for _, startZ in ipairs({450.0, 150.0, 60.0, 25.0}) do
		local okG, gz = pcall(getGroundZFor3dCoord, wx, wy, startZ)
		if okG and type(gz) == 'number' and gz == gz and math.abs(gz) > 0.05 then
			return gz
		end
	end
	return nil
end

local function tickMapTp()
	-- 1. Check for a pause-menu map waypoint whenever gameplay is active (MoonLoader
	-- pauses main() while inside Esc -> Map, so this fires on the very first frame
	-- after closing the pause menu!). Server strictly verifies p.Rcon on /tpmap.
	if not pendingMapTp and isRcon and welcomed and boot.inWorld() and not boot.menuOn() and specTarget == 0 then
		local tnow = clock()
		if tnow - wpScanAt >= 150 then
			wpScanAt = tnow
			local okW, wx, wy = pcall(group.getTargetBlip)
			if okW and wx and wy and wx == wx and wy == wy then
				if not lastWpX or math.abs(wx - lastWpX) > 1.5 or math.abs(wy - lastWpY) > 1.5 then
					lastWpX, lastWpY = wx, wy
					net:sendReliable(P.CHAT, P.writer(96):str16(string.format('/tpmap %.2f %.2f', wx, wy)):string())
				end
			else
				lastWpX, lastWpY = nil, nil
			end
		end
	end

	-- 2. Execute streaming-safe ground-probed teleport once server authorizes (flags == 26).
	if not pendingMapTp then return end
	local tp = pendingMapTp
	local pp = mem.playerPed()
	if pp == 0 then pendingMapTp = nil; return end
	local wx, wy = tp.x, tp.y
	if tp.step == 0 then
		if mem.u8(0xB72914) ~= 0 then
			if type(setActiveInterior) == 'function' then pcall(setActiveInterior, 0) end
			mem.w8(0xB72914, 0)
			pcall(setCharInterior, PLAYER_PED, 0)
		end
		local carPtr = mem.pedInCar(pp)
		if carPtr ~= 0 and mem.u32(carPtr + mem.V_DRIVER) == pp then
			tp.car = storeCarCharIsInNoSave(PLAYER_PED)
			pcall(setVehicleInterior, tp.car, 0)
			pcall(freezeCarPosition, tp.car, true)
			pcall(setCarCoordinates, tp.car, wx, wy, 220.0)
		else
			if carPtr ~= 0 then
				pcall(seat.endDriveBy, pp)
				pcall(warpCharFromCarToCoord, PLAYER_PED, wx, wy, 220.0)
			end
			pcall(freezeCharPosition, PLAYER_PED, true)
			mem.setPos(pp, wx, wy, 220.0)
			mem.setVel(pp, 0, 0, 0)
			mem.syncRW(pp)
		end
		pcall(requestCollision, wx, wy)
		pcall(loadScene, wx, wy, 50.0)
		tp.step = 1
		tp.tries = 0
		W.grantSpawnShield(3000)
		return
	end

	tp.tries = tp.tries + 1
	pcall(requestCollision, wx, wy)
	if tp.tries < 3 then return end
	local gz = probeSafeGroundZ(wx, wy)
	if not gz and tp.tries < 18 then
		if tp.tries == 6 or tp.tries == 12 then pcall(loadScene, wx, wy, 30.0) end
		return
	end
	local finalZ = (gz or 20.0) + (tp.car and 1.3 or 1.1)
	if tp.car and doesVehicleExist(tp.car) then
		pcall(setCarCoordinates, tp.car, wx, wy, finalZ)
		pcall(freezeCarPosition, tp.car, false)
	else
		pcall(setCharCoordinates, PLAYER_PED, wx, wy, finalZ)
		mem.setVel(pp, 0, 0, 0)
		pcall(freezeCharPosition, PLAYER_PED, false)
	end
	pcall(restoreCameraJumpcut)
	pcall(setCameraBehindPlayer)
	pcall(group.clearTargetBlip)
	lastWpX, lastWpY = nil, nil
	W.grantSpawnShield(2500)
	ui.say(i18n.t('tp_map_done', wx, wy, finalZ), 0xFF80FF80)
	pendingMapTp = nil
end

local function stopSpecClient(rx, ry, rz, rarea)
	specTarget = 0
	pcall(restoreCameraJumpcut)
	pcall(setCameraBehindPlayer)
	pcall(setCharVisible, PLAYER_PED, true)
	pcall(freezeCharPosition, PLAYER_PED, false)
	pcall(setCharCollision, PLAYER_PED, true)
	if not W.isGod() then pcall(setCharProofs, PLAYER_PED, false, false, false, false, false) end
	if rx and (rx ~= 0 or ry ~= 0 or rz ~= 0) then
		if rarea ~= nil and rarea <= 18 and mem.u8(0xB72914) ~= rarea then
			if type(setActiveInterior) == 'function' then pcall(setActiveInterior, rarea) end
			mem.w8(0xB72914, rarea)
			pcall(setCharInterior, PLAYER_PED, rarea)
		end
		pcall(requestCollision, rx, ry)
		pcall(setCharCoordinates, PLAYER_PED, rx, ry, rz + 0.4)
	end
end

local function tickSpec()
	if specTarget == 0 then return end
	local pp = mem.playerPed()
	local r = W.ents[specTarget]
	local p = W.players[specTarget]
	if not p then
		stopSpecClient()
		return
	end
	local tx, ty, tz, th, hp, ar, tarea
	if r and r.samples and #r.samples > 0 then
		local s = r.samples[#r.samples]
		tx, ty, tz, th, hp, ar, tarea = s.x, s.y, s.z, s.h or 0, s.hp or 0, s.ar or 0, s.area or 0
		if r.ptr and r.ptr ~= 0 and r.made and r.handle and mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, r.handle) == r.ptr then
			local px, py, pz = mem.pos(r.ptr)
			if px and px == px then tx, ty, tz = px, py, pz end
			th = mem.f32(r.ptr + mem.P_ROT)
		end
	end
	if tx and tx == tx then
		if tarea ~= nil and tarea <= 18 and mem.u8(0xB72914) ~= tarea then
			if type(setActiveInterior) == 'function' then pcall(setActiveInterior, tarea) end
			mem.w8(0xB72914, tarea)
			pcall(setCharInterior, PLAYER_PED, tarea)
		end
		if pp ~= 0 then
			pcall(requestCollision, tx, ty)
			pcall(setCharVisible, PLAYER_PED, false)
			pcall(freezeCharPosition, PLAYER_PED, true)
			pcall(setCharCollision, PLAYER_PED, false)
			pcall(setCharProofs, PLAYER_PED, true, true, true, true, true)
			mem.setPos(pp, tx, ty, tz - 15.0)
			mem.setVel(pp, 0, 0, 0)
			mem.syncRW(pp)
		end
		local cx = tx + math.sin(th) * 4.5
		local cy = ty - math.cos(th) * 4.5
		local cz = tz + 1.8
		pcall(setFixedCameraPosition, cx, cy, cz, 0.0, 0.0, 0.0)
		pcall(pointCameraAtPoint, tx, ty, tz + 0.5, 2)
		ui.drawHint(i18n.t('spec_hint', p.nick or '?', specTarget, math.floor(hp or 0), math.floor(ar or 0)))
	end
end

local function onSpawn(rd)
	if not welcomed then return end
	local x, y, z, h, flags = rd:f32(), rd:f32(), rd:f32(), rd:f32(), rd:u8()
	local area = rd:left() > 0 and rd:u8() or nil
	if flags == 16 then
		local on = x > 0.5
		W.setGod(on)
		ui.say(i18n.t(on and 'god_on' or 'god_off'), on and 0xFF80FF80 or 0xFFFFD060)
		return
	elseif flags == 17 then
		local pp = mem.playerPed()
		if pp ~= 0 then
			local px, py, pz = mem.pos(pp)
			local boost = (x > 0.5 and x < 30) and x or 4.5
			if mem.pedInCar(pp) ~= 0 then
				pcall(seat.endDriveBy, pp)
				pcall(warpCharFromCarToCoord, PLAYER_PED, px, py, pz + boost)
			else
				mem.setPos(pp, px, py, pz + boost)
				mem.setVel(pp, 0, 0, 0.22)
				mem.syncRW(pp)
			end
		end
		return
	elseif flags == 18 then
		local pp = mem.playerPed()
		if pp ~= 0 then
			if mem.hasJetpack(pp) then
				pcall(clearCharTasksImmediately, PLAYER_PED)
				ui.say(i18n.t('jetpack_off'), 0xFFFFD060)
			else
				if mem.pedInCar(pp) ~= 0 then
					local px, py, pz = mem.pos(pp)
					pcall(warpCharFromCarToCoord, PLAYER_PED, px, py, pz + 0.5)
				end
				pcall(taskJetpack, PLAYER_PED)
				ui.say(i18n.t('jetpack_on'), 0xFF80FF80)
			end
		end
		return
	elseif flags == 19 then
		ui.clear()
		return
	elseif flags == 20 then
		local tid = math.floor(h + 0.5)
		if tid > 0 then
			local pp = mem.playerPed()
			if pp ~= 0 and mem.pedInCar(pp) ~= 0 then
				pcall(seat.endDriveBy, pp)
				pcall(warpCharFromCarToCoord, PLAYER_PED, x, y, z - 15.0)
			end
			specTarget = tid
			specArea = area or 0
			if pp ~= 0 then
				pcall(requestCollision, x, y)
				if specArea <= 18 and mem.u8(0xB72914) ~= specArea then
					if type(setActiveInterior) == 'function' then pcall(setActiveInterior, specArea) end
					mem.w8(0xB72914, specArea)
					pcall(setCharInterior, PLAYER_PED, specArea)
				end
				pcall(setCharVisible, PLAYER_PED, false)
				pcall(freezeCharPosition, PLAYER_PED, true)
				pcall(setCharCollision, PLAYER_PED, false)
				pcall(setCharProofs, PLAYER_PED, true, true, true, true, true)
				mem.setPos(pp, x, y, z - 15.0)
				mem.setVel(pp, 0, 0, 0)
				mem.syncRW(pp)
			end
		end
		return
	elseif flags == 21 then
		stopSpecClient(x, y, z, area)
		return
	elseif flags == 22 then
		pcall(givePlayerMoney, PLAYER_HANDLE, math.floor(x + 0.5))
		return
	elseif flags == 23 then
		pcall(weapons.giveLocal, math.floor(x + 0.5), math.floor(y + 0.5))
		return
	elseif flags == 24 then
		local tid = math.floor(h + 0.5)
		local tnick = (tid == W.myId() and info.nick) or (W.players[tid] and W.players[tid].nick) or ''
		gunmenu.open(tid, tnick)
		return
	elseif flags == 25 then
		isRcon = x > 0.5
		return
	elseif flags == 26 then
		pendingMapTp = {x = x, y = y, step = 0, tries = 0}
		return
	end
	if flags % 2 == 1 then
		setCharHealth(PLAYER_PED, 0)
		return
	end
	local teamBits = math.floor(flags / 4) % 4
	if teamBits ~= 0 then
		local base = mem.scmBase()
		local cur = mem.i32(base + 50292)
		local want = teamBits == 1 and 0 or (teamBits == 2 and 1 or (cur == 0 and 1 or 0))
		mem.wi32(base + 50292, want)
		mem.wi32(base + 52968, want == 0 and 1 or 0)
		ui.say(i18n.t('versus_team', want == 0 and i18n.t('team_surv') or i18n.t('team_inf')), 0xFFFFD060)
		return
	end
	if math.floor(flags / 2) % 2 == 1 then
		setCharHealth(PLAYER_PED, 100)
	end
	if x == 0 and y == 0 and z == 0 then return end
	local pp = mem.playerPed()
	requestCollision(x, y)
	if area ~= nil and area <= 18 and mem.u8(0xB72914) ~= area then
		if type(setActiveInterior) == 'function' then pcall(setActiveInterior, area) end
		mem.w8(0xB72914, area)
		setCharInterior(PLAYER_PED, area)
	end
	local carPtr = pp ~= 0 and mem.pedInCar(pp) or 0
	if carPtr ~= 0 and mem.u32(carPtr + mem.V_DRIVER) == pp then
		local car = storeCarCharIsInNoSave(PLAYER_PED)
		if area ~= nil then pcall(setVehicleInterior, car, area) end
		setCarCoordinates(car, x, y, z + 0.4)
	elseif carPtr ~= 0 then
		pcall(seat.endDriveBy, pp)
		warpCharFromCarToCoord(PLAYER_PED, x, y, z + 0.4)
	elseif z < 1.0 and pp ~= 0 then
		mem.setPos(pp, x, y, z + 0.4)
		mem.setVel(pp, 0, 0, 0)
		mem.syncRW(pp)
	else
		setCharCoordinates(PLAYER_PED, x, y, z + 0.4)
	end
	if h ~= 0 then setCharHeading(PLAYER_PED, h) end
	W.grantSpawnShield(2000)
end

local function dispatch(typ, payload, now)
	local rd = P.reader(payload)
	if typ == P.WELCOME then onWelcome(rd, now)
	elseif typ == P.SYNC then W.onSync(rd)
	elseif typ == P.NEW then W.onNew(rd)
	elseif typ == P.DEL then W.onDel(rd)
	elseif typ == P.BIND then W.onBind(rd)
	elseif typ == P.OWNER then W.onOwner(rd)
	elseif typ == P.HIT then W.onHit(rd)
	elseif typ == P.TAKE then W.onTake(rd)
	elseif typ == P.EVENT then W.onEvent(rd)
	elseif typ == P.PONG then onPong(rd, now)
	elseif typ == P.CHAT then onChat(rd)
	elseif typ == P.JOIN then
		local id, nick, color = rd:u16(), rd:str(), rd:u32()
		W.join(id, nick, color)
	elseif typ == P.LEAVE then W.leave(rd:u16())
	elseif typ == P.TIME then
		local weather, hour, minute = rd:u16(), rd:u8(), rd:u8()
		local day, month, wday = rd:u8(), rd:u8(), rd:u8()
		if rd.bad then day = nil end
		boot.setClock(weather, hour, minute, day, month, wday)
	elseif typ == P.SPAWN then onSpawn(rd)
	elseif typ == P.DEV then devRun(rd)
	elseif typ == P.KICK then
		kicked = rd:str16()
		ui.say(i18n.t('disconnected', kicked), 0xFFFF6060)
	elseif typ == P.STATE then state.onState(rd, now)
	elseif typ == P.STATEDEF then state.onDef(rd, now)
	elseif typ == P.TWIN then W.onTwin(rd)
	elseif typ == P.GROUP then group.onGroup(rd)
	elseif typ == P.CAMP then W.onCamp(rd)
	elseif typ == P.INV then inv.onInv(rd)
	elseif typ == P.GIVE then inv.onGive(rd)
	elseif typ == P.MATCH then match.onMatch(rd, now)
	elseif typ == P.AFK then
		local id, afk, since = rd:u16(), rd:u8(), rd:u32()
		if not rd.bad and W.setAfk then W.setAfk(id, afk ~= 0, since) end
	elseif typ == P.MODE then
		info.mode, info.map, info.auto = rd:str(), rd:str(), rd:u8()
		checkMode(info.mode, info.map, info.auto, now)
	end
end

local function pump(now)
	if #pausedInbox > 0 then
		for i = 1, #pausedInbox do
			local m = pausedInbox[i]
			pausedInbox[i] = nil
			stage, stageMsg = 'msg', m[1]
			local ok, err = pcall(dispatch, m[1], m[2], now)
			if not ok then ui.log('пакет ' .. m[1] .. ': ' .. tostring(err)) end
			if kicked then return end
		end
	end
	for k = #inbox, 1, -1 do inbox[k] = nil end
	net:poll(inbox)
	for _, m in ipairs(inbox) do
		stage, stageMsg = 'msg', m[1]
		local ok, err = pcall(dispatch, m[1], m[2], now)
		if not ok then ui.log('пакет ' .. m[1] .. ': ' .. tostring(err)) end
		if kicked then return end
	end
end

local function ping(now, pausedFlag)
	lastPing = now
	local flags = 0
	if pausedFlag or boot.menuOn() then flags = flags + 1 end
	if lastActiveAt > 0 and now - lastActiveAt > AFK_IDLE_MS then flags = flags + 2 end
	if W.live and not W.dead() and flags == 0 then flags = 4 + W.specialSlots() * 8 end
	net:send(P.PING, P.writer(8):u32(math.floor(now) % 4294967296):u16(pingMs):u8(flags):u8(0x80):string())
end

function onWindowMessage(msg, wparam, lparam)
	if not net then return end
	if msg == wm.WM_KEYDOWN or msg == wm.WM_CHAR or msg == wm.WM_LBUTTONDOWN or msg == wm.WM_RBUTTONDOWN then
		lastActiveAt = clock()
	end
	local allowOpen = not boot.menuOn() and not kicked
	local line = ui.onWindowMessage(msg, wparam, lparam, wm, vk, allowOpen)
	if line and line ~= '' then
		local cmd, arg = line:match('^%s*(/%S+)%s*(.-)%s*$')
		local lcmd = cmd and cmd:lower() or ''
		if lcmd == '/q' or lcmd == '/quit' then
			ui.close()
			if net then
				for _ = 1, 3 do pcall(net.send, net, P.BYE, '') end
				pcall(net.service, net)
				pcall(net.close, net)
			end
			ffi.C.ExitProcess(0)
			return
		elseif lcmd == '/language' or lcmd == '/lang' then
			if arg == '' then
				ui.say(i18n.t('lang_now'), 0xFFFFD060)
			elseif i18n.set(arg) then
				ui.say(i18n.t('lang_set'), 0xFF80FF80)
				if welcomed then
					net:sendReliable(P.CHAT, P.writer(64):str16('/language ' .. i18n.get()):string())
				end
			else
				ui.say(i18n.t('lang_usage'), 0xFFFFD060)
			end
		elseif welcomed then
			net:sendReliable(P.CHAT, P.writer(512):str16(line):string())
		end
	end
	if welcomed and not ui.typing() then
		if gunmenu.isOpen() then
			local ok, err = pcall(gunmenu.onWindowMessage, msg, wparam, wm, vk)
			if not ok then ui.log('оружие: ' .. tostring(err)) end
		else
			local ok, err = pcall(inv.onWindowMessage, msg, wparam, wm, vk, clock())
			if not ok then ui.log('инвентарь: ' .. tostring(err)) end
		end
	end
end

-- Runs every presented frame, also while the game is paused or minimised.
function onD3DPresent()
	ui.ready = true
	if shotPath then pcall(takeShot) end
	if not net or kicked then return end
	local now = clock()
	local okM, menuOn = pcall(boot.menuOn)
	local focused = windowFocused()
	if ui.typing() and ((okM and menuOn) or not focused) then
		ui.close()
		pcall(keys.step, now, false)
	end
	local paused = (mainAt > 0 and now - mainAt > 500) or (okM and menuOn)
	if mainAt > 0 and now - mainAt > 3000 and not stallSent and focused and not (okM and menuOn) then
		stallSent = true
		local text = 'main loop stalled at ' .. stage .. (stage == 'msg' and (' ' .. tostring(stageMsg)) or '') .. ' / ' .. W.where()
		ui.log(text)
		net:sendReliable(P.DEVOUT, P.writer(300):u32(0):str16(text):string())
		net:service()
	end
	if welcomed then
		pcall(boot.applyClock)
		local okL, loading = pcall(boot.loading, now / 1000)
		if okM and not menuOn and okL and not loading and not paused then
			pcall(W.beforePresent)
			pcall(fixes.trimAudio)
		end
		-- While paused (Alt-Tab or Esc menu), main() stops running: keep ACKing
		-- reliable messages and buffering them for main(), dropping transient
		-- unreliable packets (SYNC/TIME/GROUP/shots/explosions/throws).
		if paused and mainAt > 0 and now - mainAt > 500 then
			for k = #tmpInbox, 1, -1 do tmpInbox[k] = nil end
			net:poll(tmpInbox)
			for i = 1, #tmpInbox do
				local m = tmpInbox[i]
				local t = m[1]
				if t == P.PONG then
					pcall(onPong, P.reader(m[2]), now)
				elseif t ~= P.SYNC and t ~= P.TIME and t ~= P.GROUP then
					local transient = false
					if t == P.EVENT and #m[2] >= 3 then
						local ev = m[2]:byte(3)
						transient = (ev == P.EV_SHOT or ev == P.EV_EXPLOSION or ev == P.EV_THROW)
					end
					if not transient and #pausedInbox < 4096 then
						pausedInbox[#pausedInbox + 1] = m
					end
				end
			end
			net:service()
		end
		if now - lastPing > 1000 then ping(now, paused) end
	end
end

-- Where every SCM script stands; when the game quits, the one that called
-- ExitProcess is still parked right after that call.
local function scriptIPs()
	local base, out, s = mem.scmBase(), {}, mem.u32(mem.ACTIVE_SCRIPTS)
	for _ = 1, 400 do
		if s == 0 then break end
		local name = ffi.string(ffi.cast('const char*', s + 8), 8):gsub('%z.*', '')
		out[#out + 1] = string.format('%s@%X', name, mem.u32(s + 0x14) - base)
		s = mem.u32(s)
	end
	return table.concat(out, ' ')
end

function onScriptTerminate(s, quit)
	if s == thisScript() and quit then pcall(function() ui.log('игра закрывается: ' .. scriptIPs()) end) end
	if s == thisScript() then
		pcall(fixes.clear)
		pcall(names.clear)
		pcall(rules.clear)
		pcall(group.clear)
		pcall(match.reset)
	end
	if s == thisScript() and net then
		for _ = 1, 3 do net:send(P.BYE, '') end
		W.reset()
		net:close()
	end
end

local function openNet()
	net = nil
	while not net do
		local n, err = Net.open(session.host, session.port, clock)
		if n then net = n else ui.log('сокет ' .. tostring(err)); wait(1000) end
	end
	W.init(net, clock)
	state.init(net)
	inv.init(net, W.players)
	gunmenu.init(net)
	match.init(net)
end

-- The server stopped answering: it restarted or dropped us. Start a new
-- session from a new socket; the server replaces our silent old one.
local function reconnect()
	ui.say(i18n.t('reconnecting'), 0xFFFF6060)
	ui.log('переподключение')
	W.reset()
	pcall(match.reset)
	if group.reset then pcall(group.reset) elseif group.clear then pcall(group.clear) end
	if state.reset then pcall(state.reset) end
	if inv.reset then pcall(inv.reset) else pcall(inv.connected) end
	for k in pairs(W.players) do W.players[k] = nil end
	net:close()
	openNet()
	welcomed, lastHello, helloDelay = false, 0, 1000
	isRcon, pendingMapTp = false, nil
	pongs, lastPing, pingMs, rttEwma, offJumps = {}, 0, 0, nil, 0
	for k = #pausedInbox, 1, -1 do pausedInbox[k] = nil end
	lastActiveAt, lastActX, lastActY, lastActH = 0, nil, nil, nil
	statusAt, relaunchAt = 0, nil
end

function main()
	session = loadSession()
	if not session then
		ui.log('нет session.lua, одиночная игра')
		return
	end
	ui.log(string.format('=== ZAMP start: %s -> %s:%d (mode=%s map=%s) ===',
		session.nick, session.host, session.port, tostring(session.mode), tostring(session.map)))
	fixes.install()
	pcall(fixes.installCrashLog, function()
		local pp = mem.playerPed()
		local px, py, pz = 0, 0, 0
		if pp ~= 0 then px, py, pz = mem.pos(pp) end
		return string.format('mode=%s/%s stage=%s(%s) where=%s pos=%.1f,%.1f,%.1f mine=%d copies=%d scripts=%s',
			tostring(info.mode or session.mode), tostring(info.map or session.map),
			tostring(stage), tostring(stageMsg), tostring(W.where()),
			px or 0, py or 0, pz or 0, W.stats.mine or 0, W.stats.copies or 0, scriptIPs())
	end)
	keys.install()
	local err = scripttext.install()
	if err then ui.log('строки списка отряда не стоят: ' .. err) end
	rules.install()
	openNet()
	local hello = P.writer(72):str(session.nick, 48):u16(P.PROTO):str(i18n.get(), 8):string()
	local okA3, a3d = pcall(require, 'zamp.audio3d')
	local hbFn = okA3 and type(a3d) == 'table' and a3d.heartbeat or nil
	local wasMainRunning = false
	while true do
		stage = 'wait'
		wait(0)
		if hbFn then hbFn() end
		local now = clock()
		if mainAt > 0 and now - mainAt > 500 then
			lastActiveAt = now
			if net then
				net.heardAt = now
				for _, m in pairs(net.pending) do
					m.firstAt = now
					m.sentAt = 0
				end
			end
		end
		mainAt, stallSent = now, false
		if ui.typing() and (boot.menuOn() or not windowFocused()) then
			ui.close()
		end
		if gunmenu.isOpen() and (boot.menuOn() or not windowFocused()) then
			gunmenu.close()
		end
		pcall(ui.holdCamera)
		pcall(tickMapTp)
		pcall(keys.step, now, ui.typing())
		local pp = mem.playerPed()
		if pp ~= 0 then
			PLAYER_PED = mem.handleOf(mem.PED_POOL, mem.PED_SIZE, pp) or PLAYER_PED
			local px, py = mem.pos(pp)
			local ph = mem.f32(pp + mem.P_ROT)
			if px and (not lastActX or (px - lastActX) ^ 2 + (py - lastActY) ^ 2 > 0.09 or math.abs(ph - (lastActH or ph)) > 0.05) then
				lastActX, lastActY, lastActH = px, py, ph
				lastActiveAt = now
			elseif lastActiveAt == 0 then
				lastActiveAt = now
			end
		end
		if kicked then
			ui.drawChat()
		else
			if not welcomed and (lastHello == 0 or now - lastHello >= helloDelay) then
				local first = lastHello == 0
				lastHello = now
				net:send(P.HELLO, hello)
				if not first then helloDelay = math.min(helloDelay * 2, 4000) end
			end
			if welcomed then
				local mainOn = boot.mainRunning()
				if mainOn and not wasMainRunning then
					pcall(W.onWorldRestart)
					pcall(match.onWorldRestart)
				end
				wasMainRunning = mainOn
				W.setLive(boot.inWorld() and not W.dead() and not boot.loading(now / 1000))
			end
			stage = 'pump'
			pump(now)
			if relaunchAt and now > relaunchAt then relaunch() end
			if welcomed and (now - (net.heardAt or now) > 10000 or net:stalled(now, 20000)) then
				stage = 'reconnect'
				reconnect()
			end
			if welcomed then
				stage = 'boot'
				boot.step(now / 1000)
				pcall(boot.applyClock)
				fixes.step(now)
				pcall(rules.step, now)
				local pingEvery = #pongs < 4 and 250 or 1000
				if now - lastPing > pingEvery then ping(now) end
				local inWorld = boot.inWorld()
				local dead = W.dead()
				local loading = boot.loading(now / 1000)
				pcall(W.updateSpawnShield, now, inWorld, loading, dead)
				stage = 'state'
				local ok, err = pcall(state.step, now, inWorld, dead)
				if not ok then ui.log('мир: ' .. tostring(err)) end
				ok, err = pcall(match.step, now, inWorld, dead, loading)
				if not ok then ui.log('матч: ' .. tostring(err)) end
				stage = 'world'
				if inWorld then
					W.frame(now)
					pcall(names.step, W.players, W.ents)
				end
				ok, err = pcall(group.step, W.players, W.ents, inWorld)
				if not ok then ui.log('группа: ' .. tostring(err)) end
				ok, err = pcall(inv.step, now, inWorld and boot.inventoryReady() and not dead and not loading, W.ents)
				if not ok then ui.log('инвентарь: ' .. tostring(err)) end
			end
			stage = 'service'
			net:service()
			stage = 'draw'
			if boot.loading(now / 1000) then pcall(ui.drawCurtain) end
			if welcomed then
				if boot.inWorld() then
					pcall(fixes.trimAudio)
					pcall(ui.drawTags, W.players, W.ents, W.serverNow(), info.mode)
					pcall(seat.frame, info.map, windowFocused() and not ui.typing() and not boot.menuOn())
					local ok, err = pcall(group.drawSquad, W.players)
					if ok == false then ui.log('отряд: ' .. tostring(err)) end
					pcall(inv.draw)
					pcall(gunmenu.draw)
					pcall(tickSpec)
				end
				scripttext.flush()
				if now - statusAt > 500 then
					statusAt = now
					local ok, pct, tier = pcall(group.ownStatus)
					if ok and pct then
						local okS, sq = pcall(group.ownSquad)
						sq = (okS and sq) or {}
						local w = P.writer(8 + #sq * 12):u16(math.min(pct, 65535)):u8(tier):u8(#sq)
						for i = 1, #sq do
							w:str(sq[i][1], 8):u16(sq[i][2]):u8(sq[i][3])
						end
						net:send(P.STATUS, w:string())
					end
				end
				pcall(ui.drawStatus, string.format('ZAMP %s  id %d  ping %d  ents %d/%d',
					info.mode or '', W.myId(), pingMs, W.stats.mine, W.stats.copies))
			end
			pcall(ui.drawChat)
			if welcomed and boot.inWorld() and not ui.typing() and not boot.menuOn() and wasKeyPressed(vk.VK_G) then
				local ok, err = pcall(seat.enter, function(text) ui.say(text, 0xFFFFC060) end)
				if not ok then ui.log('G: ' .. tostring(err)) end
			end
		end
	end
end