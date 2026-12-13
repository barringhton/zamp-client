-- Round / arena synchronization for Zombie Andreas game modes:
--   versus (GMD_VRS + INF_WVS): shared arena, round, timer, scores, single-host bot spawners
--   hold   (GMD_HLD):           shared location, wave, prep/hold/evac timer, arena
--   crazy  (GMD_CRZ + WAVES):   shared arena, wave, timer, single-host bot spawners

local ffi = require 'ffi'
local mem = require 'zamp.mem'
local P = require 'zamp.proto'
local ui = require 'zamp.ui'

local M = {}

local KIND_VERSUS, KIND_HOLD, KIND_CRAZY, KIND_WAR = 1, 2, 3, 4

-- Mode SCM globals (verified in build 81.9e main.scm)
local VRS_ROUND   = 54672
local VRS_SCORE_A = 54676 -- infected score
local VRS_SCORE_B = 54680 -- survivor score
local WAVE_TIMER  = 55540 -- INF_WVS & WAVES countdown timer (ms)
local CRZ_WAVE    = 54660
local CRZ_LIVES   = 54668 -- 0xD58C: GMD_CR3 ("Жизней" in WAVES)

local HLD_LOC       = 52652
local HLD_WAVE      = 54288 -- 0xD410: GAME54 ("Номер волны", 46 refs in GMD_HLD)
local HLD_PREP      = 55176
local HLD_TIMER     = 55184
local HLD_EVAC      = 55248

local WAR_F1, WAR_F2, WAR_F3, WAR_F4 = 50428, 50432, 50436, 50440

-- Special bot spawner limits in versus/crazy (PEP_CRE, TAN_CRE, HUN_CRE, CHA_CRE, WIT_CRE)
local SPAWNER_LIMITS = {54732, 53344, 53348, 53356, 53352}

local net
local myId = 0
local hostId = 0
local srv = nil         -- latest state received from server
local savedLimits = nil -- non-nil while spawner limits are zeroed on a non-host

-- Host-side tracking
local lastSentAt = 0
local lastSent = nil
local hostArena = nil   -- {x, y, z, round, loc}
local prevPos = nil     -- {x, y, z} to detect mode-triggered arena teleports
local roundWaitAt = 0   -- brief wait for crazy/versus arena teleport on round increment
local pendingJump = nil -- {x, y, z, at} debounce intermediate staging teleports
local wasDead = false
local wasHost = false

-- Guest-side tracking
local syncedRound = nil
local syncedArena = nil
local lastTpAt = 0
local tpShieldUntil = 0 -- brief explosion/fire immunity after warpToArena
local guestWasDead = false
local guestRespawnAt = 0
local holdWarped = false
local stepAt = 0
local warSynced = nil   -- {f1, f2, f3, f4} last synced server values for KIND_WAR
local warStableAt = 0

M.state = nil

local function call(name, ...)
	local fn = _G[name]
	if type(fn) ~= 'function' then return nil end
	local ok, a, b, c = pcall(fn, ...)
	if ok then return a, b, c end
end

local function findScript(name)
	local s, n = mem.u32(mem.ACTIVE_SCRIPTS), 0
	while s ~= 0 and n < 4000 do
		if ffi.string(ffi.cast('const char*', s + 8), 8):match('^[^%z]*') == name then return s end
		s, n = mem.u32(s), n + 1
	end
	return nil
end

local function scriptRunning(name)
	return findScript(name) ~= nil
end

local function detectKind()
	if scriptRunning('gmd_vrs') or scriptRunning('inf_wvs') then return KIND_VERSUS end
	if scriptRunning('gmd_hld') then return KIND_HOLD end
	if scriptRunning('gmd_crz') or scriptRunning('waves') then return KIND_CRAZY end
	if scriptRunning('war_mod') then return KIND_WAR end
	return 0
end

local function dist2(ax, ay, bx, by)
	local dx, dy = ax - bx, ay - by
	return dx * dx + dy * dy
end

local function validArenaCoord(ax, ay, az)
	return type(ax) == 'number' and type(ay) == 'number' and type(az) == 'number'
		and ax == ax and ay == ay and az == az
		and math.abs(ax) < 10000 and math.abs(ay) < 10000 and az > -20 and az < 350
		and (ax ~= 0 or ay ~= 0)
end

-- Sync WAVES/INF_WVS arena locals 20@, 21@, 22@ (+0x8C/+0x90/+0x94) so wave
-- scripts run from the shared arena (never use overrideNextRestart, which
-- bypasses ZA's own respawn weapon/armour/HUD setup).
local function syncWaveLocals(kind, ax, ay, az)
	if (kind ~= KIND_CRAZY and kind ~= KIND_VERSUS) or not validArenaCoord(ax, ay, az) then return end
	local sc = findScript(kind == KIND_CRAZY and 'waves' or 'inf_wvs')
	if sc then
		local lx, ly = mem.f32(sc + 0x3C + 20 * 4), mem.f32(sc + 0x3C + 21 * 4)
		if not lx or lx ~= lx or dist2(lx, ly, ax, ay) > 30 * 30 then
			mem.wf32(sc + 0x3C + 20 * 4, ax)
			mem.wf32(sc + 0x3C + 21 * 4, ay)
			mem.wf32(sc + 0x3C + 22 * 4, az)
		end
	end
end

local function pauseSpawners(pause)
	local base = mem.scmBase()
	if base == 0 then return end
	if pause then
		if not savedLimits then
			savedLimits = {}
			for i, off in ipairs(SPAWNER_LIMITS) do
				local v = mem.i32(base + off)
				savedLimits[i] = v > 0 and v or 19
			end
		end
		for _, off in ipairs(SPAWNER_LIMITS) do
			if mem.i32(base + off) ~= 0 then mem.wi32(base + off, 0) end
		end
	elseif savedLimits then
		for i, off in ipairs(SPAWNER_LIMITS) do
			mem.wi32(base + off, savedLimits[i] or 19)
		end
		savedLimits = nil
	end
end

function M.init(n)
	net = n
end

function M.connected(id)
	myId = id or 0
	hostId = 0
	srv = nil
	lastSentAt, lastSent = 0, nil
	hostArena, prevPos, wasDead, wasHost = nil, nil, false, false
	syncedRound, syncedArena, lastTpAt, stepAt = nil, nil, 0, 0
	warSynced, warStableAt = nil, 0
	pauseSpawners(false)
	M.state = nil
end

function M.onWorldRestart()
	syncedRound, syncedArena, lastTpAt = nil, nil, 0
	hostArena, prevPos, lastSent, roundWaitAt, pendingJump = nil, nil, nil, 0, nil
	tpShieldUntil, guestWasDead, guestRespawnAt, holdWarped = 0, false, 0, false
end

-- Native ZAMP 81.9e SCM hook globals (unused slots $16004..$16008 = 64016..64032):
-- WAVES & INF_WVS read ZAMP_ARENA_* directly during spawn/respawn (full weapons/HUD, 0 post-spawn warp),
-- and GMD_HLD reads ZAMP_HOLD_LOC before spawning the player or starting BOUNDAR.
local ZAMP_ARENA_ON = 59200
local ZAMP_ARENA_X  = 62180
local ZAMP_ARENA_Y  = 62184
local ZAMP_ARENA_Z  = 62188
local ZAMP_HOLD_LOC = 55044

local function setNativeArena(on, ax, ay, az)
	local base = mem.scmBase()
	if base == 0 then return end
	if on and validArenaCoord(ax, ay, az) then
		mem.wf32(base + ZAMP_ARENA_X, ax)
		mem.wf32(base + ZAMP_ARENA_Y, ay)
		mem.wf32(base + ZAMP_ARENA_Z, az)
		mem.wi32(base + ZAMP_ARENA_ON, 1)
	else
		mem.wi32(base + ZAMP_ARENA_ON, 0)
	end
end

local function setHoldParam(loc)
	if not loc or loc < 0 or loc > 127 then return end
	local base = mem.scmBase()
	if base ~= 0 then
		mem.wi32(base + ZAMP_HOLD_LOC, loc)
		if mem.u16(base + 0x426CC - 6) == 0x0004
			and mem.u8(base + 0x426CC - 4) == 0x02
			and mem.u16(base + 0x426CC - 3) == 0xC9DC
			and mem.u8(base + 0x426CC - 1) == 0x04 then
			mem.w8(base + 0x426CC, loc)
			mem.wi32(base + 51676, loc)
		end
	end
end

function M.reset()
	pauseSpawners(false)
	srv, hostArena, prevPos, wasDead, wasHost = nil, nil, nil, false, false
	syncedRound, syncedArena, stepAt = nil, nil, 0
	warSynced, warStableAt = nil, 0
	M.state = nil
end

function M.onMatch(rd, now)
	local h = rd:u16()
	local kind = rd:u8()
	if rd.bad then return end
	hostId = h
	if kind == 0 then
		pauseSpawners(false)
		setNativeArena(false)
		srv = nil
		hostArena, prevPos, lastSent = nil, nil, nil
		syncedRound, syncedArena, holdWarped = nil, nil, false
		M.state = nil
		if rd:left() >= 1 then setHoldParam(rd:u8()) end
		return
	end
	local phase = rd:u8()
	local round = rd:i32()
	local loc = rd:i32()
	local ax, ay, az = rd:f32(), rd:f32(), rd:f32()
	local timerMs = rd:i32()
	local scoreA, scoreB = rd:i32(), rd:i32()
	if rd.bad then return end
	if kind == KIND_HOLD and loc >= 0 then setHoldParam(loc) end
	if (kind == KIND_CRAZY or kind == KIND_VERSUS) and validArenaCoord(ax, ay, az) then
		setNativeArena(true, ax, ay, az)
	elseif kind ~= KIND_CRAZY and kind ~= KIND_VERSUS then
		setNativeArena(false)
	end
	-- Detect when GMD_HLD has paused the wave timer (e.g. "Убейте танка!"):
	-- two consecutive updates with the exact same timerMs on the same round/phase.
	local paused = false
	if kind == KIND_HOLD and srv and srv.kind == kind and srv.round == round and srv.phase == phase
		and timerMs > 0 and srv.timerMs == timerMs and (now - srv.recvAt) >= 800 then
		paused = true
	end
	srv = {
		host = h, kind = kind, phase = phase, round = round, loc = loc,
		ax = ax, ay = ay, az = az, timerMs = timerMs, paused = paused,
		scoreA = scoreA, scoreB = scoreB, recvAt = now,
	}
	M.state = srv
end

local function readLocal(kind)
	local base = mem.scmBase()
	local ped = mem.playerPed()
	if base == 0 or ped == 0 then return nil end
	local x, y, z = mem.pos(ped)
	if not x or x ~= x or math.abs(x) > 10000 or (x == 0 and y == 0) then return nil end
	local phase, round, loc, timerMs, scoreA, scoreB = 0, 0, 0, 0, 0, 0
	if kind == KIND_VERSUS then
		round = mem.i32(base + VRS_ROUND)
		timerMs = mem.i32(base + WAVE_TIMER)
		scoreA = mem.i32(base + VRS_SCORE_A)
		scoreB = mem.i32(base + VRS_SCORE_B)
	elseif kind == KIND_HOLD then
		loc = mem.i32(base + HLD_LOC)
		round = mem.i32(base + HLD_WAVE)
		local prep = mem.i32(base + HLD_PREP)
		local hold = mem.i32(base + HLD_TIMER)
		local evac = mem.i32(base + HLD_EVAC)
		if evac > 0 then phase, timerMs = 2, evac
		elseif hold > 0 then phase, timerMs = 1, hold
		else phase, timerMs = 0, prep end
	elseif kind == KIND_CRAZY then
		round = mem.i32(base + CRZ_WAVE)
		timerMs = mem.i32(base + WAVE_TIMER)
	elseif kind == KIND_WAR then
		round = mem.i32(base + WAR_F1)
		loc = mem.i32(base + WAR_F2)
		scoreA = mem.i32(base + WAR_F3)
		scoreB = mem.i32(base + WAR_F4)
	end
	return {
		kind = kind, phase = phase, round = round, loc = loc,
		x = x, y = y, z = z, timerMs = timerMs, scoreA = scoreA, scoreB = scoreB,
	}
end

local function hostTick(now, kind, dead)
	pauseSpawners(false)
	local st = readLocal(kind)
	if not st then return end
	-- Host migration: when transitioning from guest to host while an active
	-- match state already exists from the previous host, seed hostArena (or
	-- war faction counts) from srv so we don't warp everyone to a wrong spot
	-- or reset faction counters backwards.
	if not wasHost then
		wasHost = true
		if srv and srv.kind == kind then
			if kind == KIND_WAR then
				local base = mem.scmBase()
				if base ~= 0 then
					local pairsWar = {
						{WAR_F1, srv.round}, {WAR_F2, srv.loc},
						{WAR_F3, srv.scoreA}, {WAR_F4, srv.scoreB},
					}
					for _, pair in ipairs(pairsWar) do
						if pair[2] > 0 and mem.i32(base + pair[1]) < pair[2] then
							mem.wi32(base + pair[1], pair[2])
						end
					end
				end
				st = readLocal(kind) or st
			elseif not hostArena and validArenaCoord(srv.ax, srv.ay, srv.az) then
				hostArena = {x = srv.ax, y = srv.ay, z = srv.az, round = st.round, loc = st.loc}
				prevPos = {st.x, st.y, st.z}
			end
		end
		lastSent = nil
	end
	-- Match restart / round reset: when st.round drops back to <= 1 after
	-- being > 1, clear hostArena and lastSent so we capture the new match's
	-- starting position and broadcast immediately.
	if kind ~= KIND_WAR and hostArena and hostArena.round > 1 and st.round <= 1 then
		hostArena, prevPos, lastSent = nil, nil, nil
	end
	-- Record arena center on first spawn, on round/location change, or when the
	-- mode script warps a living host to a new arena (>120 m jump). Never
	-- overwrite the arena with a death/respawn jump while dead or on the first
	-- alive tick after dying in the same round.
	if dead then
		wasDead = true
		if kind == KIND_WAR or not hostArena then return end
	else
		if kind == KIND_WAR and wasDead and lastSent then
			-- Don't broadcast zeroed war counters right after host respawn.
			if st.round == 0 and st.loc == 0 and st.scoreA == 0 and st.scoreB == 0
				and (lastSent.round > 0 or lastSent.loc > 0 or lastSent.scoreA > 0 or lastSent.scoreB > 0) then
				return
			end
		end
		local jumped = not wasDead and prevPos and dist2(st.x, st.y, prevPos[1], prevPos[2]) > 350 * 350
		if kind == KIND_CRAZY or kind == KIND_VERSUS then
			-- Ignore sky/staging coordinates (e.g. 28, 28, 2801) AND jetpack / in-air
			-- flight so flying around the arena with the jetpack bonus never broadcasts
			-- a fake mid-air arena teleport (e.g. Z=124) to guests.
			local ped = mem.playerPed()
			local airborne = ped ~= 0 and (mem.hasJetpack(ped) or call('isCharInAir', PLAYER_PED))
			if not validArenaCoord(st.x, st.y, st.z) or airborne then
				prevPos = {st.x, st.y, st.z}
				return
			end
			-- Real crazy/versus wave teleports jump >350 m across the map; wait 1.2 s
			-- for the host to settle before broadcasting so guests warp only ONCE.
			if hostArena and dist2(st.x, st.y, hostArena.x, hostArena.y) > 350 * 350 then
				if not pendingJump or dist2(st.x, st.y, pendingJump.x, pendingJump.y) > 50 * 50 then
					pendingJump = {x = st.x, y = st.y, z = st.z, at = now}
					prevPos = {st.x, st.y, st.z}
					return
				elseif now - pendingJump.at < 1200 then
					prevPos = {st.x, st.y, st.z}
					return
				end
				hostArena = {x = st.x, y = st.y, z = st.z, round = st.round, loc = st.loc}
				pendingJump, roundWaitAt = nil, 0
			elseif hostArena and st.round > hostArena.round then
				if roundWaitAt == 0 then roundWaitAt = now end
				if now - roundWaitAt < 2000 then
					prevPos = {st.x, st.y, st.z}
					return
				end
				hostArena = {x = st.x, y = st.y, z = st.z, round = st.round, loc = st.loc}
				roundWaitAt = 0
			elseif not hostArena then
				hostArena = {x = st.x, y = st.y, z = st.z, round = st.round, loc = st.loc}
			else
				pendingJump = nil
			end
		elseif not hostArena or hostArena.round ~= st.round or hostArena.loc ~= st.loc or jumped then
			if validArenaCoord(st.x, st.y, st.z) then
				hostArena = {x = st.x, y = st.y, z = st.z, round = st.round, loc = st.loc}
			end
		end
		prevPos = {st.x, st.y, st.z}
		wasDead = false
	end

	if kind == KIND_HOLD and hostArena and hostArena.loc >= 0 then
		setHoldParam(hostArena.loc)
	elseif (kind == KIND_CRAZY or kind == KIND_VERSUS) and hostArena then
		-- Keep native SCM respawn locked to the active arena while host is dead,
		-- and unlock during normal alive play so WAVES can roll the next wave's new arena.
		setNativeArena(dead, hostArena.x, hostArena.y, hostArena.z)
	end
	local changed = not lastSent
		or lastSent.kind ~= st.kind or lastSent.phase ~= st.phase
		or lastSent.round ~= st.round or lastSent.loc ~= st.loc
		or lastSent.scoreA ~= st.scoreA or lastSent.scoreB ~= st.scoreB
		or (st.timerMs - (lastSent.timerMs or 0) > 3000)
		or dist2(lastSent.ax, lastSent.ay, hostArena.x, hostArena.y) > 25
	if not changed and now - lastSentAt < 1000 then return end

	local w = P.writer(40)
	w:u8(st.kind):u8(st.phase):u32(st.round):u32(st.loc)
	w:f32(hostArena.x):f32(hostArena.y):f32(hostArena.z)
	w:u32(math.max(0, st.timerMs)):u32(st.scoreA):u32(st.scoreB)
	net:sendReliable(P.MATCH, w:string())
	lastSentAt = now
	lastSent = {
		kind = st.kind, phase = st.phase, round = st.round, loc = st.loc,
		ax = hostArena.x, ay = hostArena.y, az = hostArena.z,
		timerMs = st.timerMs, scoreA = st.scoreA, scoreB = st.scoreB,
	}
	M.state = {
		host = myId, kind = st.kind, phase = st.phase, round = st.round, loc = st.loc,
		ax = hostArena.x, ay = hostArena.y, az = hostArena.z,
		timerMs = st.timerMs, scoreA = st.scoreA, scoreB = st.scoreB, recvAt = now,
	}
end

local BOUNDAR_END = 0x3C2EBF -- 004E end_thread in BOUNDAR (81.9e)

local function stopBoundar()
	local base = mem.scmBase()
	if base == 0 or mem.u16(base + BOUNDAR_END) ~= 0x004E then return end
	local s, n = mem.u32(mem.ACTIVE_SCRIPTS), 0
	while s ~= 0 and n < 4000 do
		if ffi.string(ffi.cast('const char*', s + 8), 8):match('^[^%z]*') == 'boundar' then
			mem.w32(s + 0x14, base + BOUNDAR_END)
			mem.w32(s + 0xCC, 0)
		end
		s, n = mem.u32(s), n + 1
	end
end

local warpSeq = 0
local function warpToArena(ax, ay, az, kind)
	local ped = mem.playerPed()
	if mem.i32(0xB72914) ~= 0 or (ped ~= 0 and mem.u8(ped + mem.E_AREA) ~= 0) then
		call('setActiveInterior', 0)
		mem.w8(0xB72914, 0)
		call('setCharInterior', PLAYER_PED, 0)
		if call('isCharInAnyCar', PLAYER_PED) then
			local car = call('storeCarCharIsInNoSave', PLAYER_PED)
			if car then call('setVehicleInterior', car, 0) end
		end
	end
	-- Keep hold spawns tightly inside the base/underground garage (3 m); vary
	-- crazy/versus spawns 8..15 m around the arena so players don't stack.
	warpSeq = warpSeq + 1
	local ang = (((myId or 1) * 2.39996) + warpSeq * 1.61803) % (math.pi * 2)
	local r = (kind == KIND_HOLD) and 3.0 or (8.0 + ((warpSeq * 3) % 8))
	local tx, ty = ax + math.cos(ang) * r, ay + math.sin(ang) * r
	call('requestCollision', tx, ty)
	local tz = az + 0.5
	if az >= 2.0 then
		local gz = call('getGroundZFor3dCoord', tx, ty, az + 1.5)
		if not gz or gz < 1.0 then
			local gzHigh = call('getGroundZFor3dCoord', tx, ty, az + 15.0)
			if gzHigh and gzHigh > 1.0 and math.abs(gzHigh - az) < 12.0 then gz = gzHigh end
		end
		if gz and gz > -50 and math.abs(gz - az) < 3.0 then tz = gz + 0.5 end
	end
	if call('isCharInAnyCar', PLAYER_PED) then
		local car = call('storeCarCharIsInNoSave', PLAYER_PED)
		if car then call('setCarCoordinates', car, tx, ty, tz) end
	elseif az < 2.0 and ped ~= 0 then
		-- Underground bases (e.g. LS airport garage at Z=-1.2): setCharCoordinates
		-- snaps negative Z up to the surface/train tracks above! Set transform directly.
		mem.setPos(ped, tx, ty, az + 0.4)
		mem.setVel(ped, 0, 0, 0)
		mem.syncRW(ped)
	else
		call('setCharCoordinates', PLAYER_PED, tx, ty, tz)
	end
	local okW, W = pcall(require, 'zamp.world')
	if okW and W and W.grantSpawnShield then W.grantSpawnShield(3000) end
end

local function guestTick(now, kind, dead)
	wasHost = false
	if not srv or srv.kind ~= kind then
		pauseSpawners(false)
		return
	end
	if kind == KIND_VERSUS or kind == KIND_HOLD or kind == KIND_CRAZY then
		pauseSpawners(true)
	else
		pauseSpawners(false)
	end
	local base = mem.scmBase()
	local ped = mem.playerPed()
	if base == 0 or ped == 0 then return end
	local x, y, z = mem.pos(ped)
	if not x or x ~= x or math.abs(x) > 10000 then return end

	-- Match restart / round reset: when srv.round drops back to <= 1 after
	-- being > 1, clear syncedRound/syncedArena so we immediately re-sync to
	-- the new match's starting arena and wave.
	if kind ~= KIND_WAR and syncedRound and syncedRound > 1 and srv.round <= 1 then
		syncedRound, syncedArena, lastTpAt = nil, nil, 0
	end

	if dead then
		guestWasDead = true
		syncedRound, syncedArena = nil, nil
		return
	end
	if guestWasDead then
		guestWasDead = false
		guestRespawnAt = now
	end
	-- In crazy/versus, wait 2.5 s after respawning so WAVES finishes its own
	-- respawn fade & skin-swap cleanly before we warp to the shared arena
	-- (prevents 8s black-screen respawn loops and losing extra lives).
	local respawning = (kind == KIND_CRAZY or kind == KIND_VERSUS) and guestRespawnAt > 0 and (now - guestRespawnAt < 2500)
	local elapsed = srv.paused and 0 or math.max(0, now - srv.recvAt)
	local expected = math.max(0, math.floor(srv.timerMs - elapsed))
	local holdLateJoin = kind == KIND_HOLD and syncedRound == nil
		and (srv.phase == 2 or srv.phase == 1)

	-- For a late-joiner entering KIND_HOLD mid-wave or mid-evac, sync location,
	-- wave and skip prep/hold timers BEFORE warping to the arena so gmd_hld
	-- advances immediately into the active phase.
	-- Sync hold location BEFORE warping so local BOUNDAR matches the host's base.
	if kind == KIND_HOLD and srv.loc >= 0 and mem.i32(base + HLD_LOC) ~= srv.loc then
		mem.wi32(base + HLD_LOC, srv.loc)
	end
	if holdLateJoin then
		if srv.round > 0 and mem.i32(base + HLD_WAVE) ~= srv.round then
			mem.wi32(base + HLD_WAVE, srv.round)
		end
		if mem.i32(base + HLD_PREP) > 1 then mem.wi32(base + HLD_PREP, 1) end
		if srv.phase >= 2 and mem.i32(base + HLD_TIMER) > 1 then
			mem.wi32(base + HLD_TIMER, 1)
		end
		if expected > 0 then
			local off = srv.phase == 2 and HLD_EVAC or HLD_TIMER
			mem.wi32(base + off, expected)
		end
	end

	-- Sync arena position: on first sync, when round/arena changes, or if the
	-- local mode script warped us away (>260 m from host arena).
	-- War mode is open-world, so never force-warp players together there.
	local waveEnding = (kind == KIND_CRAZY or kind == KIND_VERSUS) and syncedRound == srv.round and expected <= 4000
	local validArena = kind ~= KIND_WAR and validArenaCoord(srv.ax, srv.ay, srv.az)
	if validArena then
		syncWaveLocals(kind, srv.ax, srv.ay, srv.az)
		if kind == KIND_CRAZY or kind == KIND_VERSUS then
			setNativeArena(true, srv.ax, srv.ay, srv.az)
		end
	end
	if validArena and not dead and not respawning and not waveEnding and (holdLateJoin or now - lastTpAt > 2500) then
		local arenaMoved = not syncedArena or dist2(syncedArena[1], syncedArena[2], srv.ax, srv.ay) > 60 * 60
		local d2 = dist2(x, y, srv.ax, srv.ay)
		local badZ = kind == KIND_HOLD and z and math.abs(z - srv.az) > 8.0
		local needTp = (holdLateJoin and (d2 > 25 * 25 or badZ))
			or badZ
			or (syncedRound ~= srv.round and d2 > 140 * 140)
			or (arenaMoved and d2 > 280 * 280)
			or d2 > 360 * 360
		if needTp then
			if kind == KIND_HOLD then
				if d2 > 80 * 80 then holdWarped = true end
				pcall(stopBoundar)
			end
			warpToArena(srv.ax, srv.ay, srv.az, kind)
			syncedRound = srv.round
			syncedArena = {srv.ax, srv.ay, srv.az}
			lastTpAt = now
			ui.log(string.format('матч: перенос на общую арену %.0f %.0f %.0f (раунд %d)', srv.ax, srv.ay, srv.az, srv.round))
		elseif syncedRound == nil then
			syncedRound = srv.round
			syncedArena = {srv.ax, srv.ay, srv.az}
		end
	end

	-- Sync timers, round and scores.
	if kind == KIND_VERSUS then
		if srv.round > 0 and mem.i32(base + VRS_ROUND) ~= srv.round then
			mem.wi32(base + VRS_ROUND, srv.round)
		end
		if mem.i32(base + VRS_SCORE_A) ~= srv.scoreA then mem.wi32(base + VRS_SCORE_A, srv.scoreA) end
		if mem.i32(base + VRS_SCORE_B) ~= srv.scoreB then mem.wi32(base + VRS_SCORE_B, srv.scoreB) end
		local cur = mem.i32(base + WAVE_TIMER)
		if expected > 2000 then
			if cur > 0 and math.abs(cur - expected) > 400 then
				mem.wi32(base + WAVE_TIMER, expected)
			end
		elseif cur > expected + 400 then
			mem.wi32(base + WAVE_TIMER, math.max(200, expected))
		end
	elseif kind == KIND_HOLD then
		if holdWarped then pcall(stopBoundar) end
		-- GMD_HLD stops the old timer only below 1 and then increments
		-- HLD_WAVE itself. Let it finish before copying the next round.
		if srv.phase == 0 and srv.round > 1 and mem.i32(base+HLD_PREP) <= 0
			and mem.i32(base+HLD_TIMER) > 0 and mem.i32(base+HLD_WAVE) < srv.round then
			mem.wi32(base+HLD_TIMER,0)
			return
		end
		if srv.loc >= 0 and mem.i32(base + HLD_LOC) ~= srv.loc then
			mem.wi32(base + HLD_LOC, srv.loc)
		end
		if srv.round > 0 and mem.i32(base + HLD_WAVE) ~= srv.round then
			mem.wi32(base + HLD_WAVE, srv.round)
		end
		-- Continuously skip prep/hold countdowns if host is already in a later phase
		-- (even if GMD_HLD initialized HLD_WAVE=1 / HLD_PREP=12000 after first tick).
		if srv.phase >= 1 and mem.i32(base + HLD_PREP) > 1 then
			mem.wi32(base + HLD_PREP, 1)
		end
		if srv.phase >= 2 and mem.i32(base + HLD_TIMER) > 1 then
			mem.wi32(base + HLD_TIMER, 1)
		end
		local off = srv.phase == 2 and HLD_EVAC or (srv.phase == 1 and HLD_TIMER or HLD_PREP)
		local cur = mem.i32(base + off)
		if expected > 2000 then
			if (cur > 0 and math.abs(cur - expected) > 400) or (srv.phase >= 1 and cur == 0 and mem.i32(base + HLD_PREP) <= 1) then
				mem.wi32(base + off, expected)
			end
		elseif cur > expected + 400 then
			mem.wi32(base + off, math.max(200, expected))
		end
	elseif kind == KIND_CRAZY then
		if srv.round > 0 and mem.i32(base + CRZ_WAVE) ~= srv.round then
			mem.wi32(base + CRZ_WAVE, srv.round)
		end
		-- Never let a guest hit 0 lives (solo Game Over / Wave 1 restart) while
		-- the host is still alive and fighting; server resets only on team wipe.
		if mem.i32(base + CRZ_LIVES) <= 1 then mem.wi32(base + CRZ_LIVES, 2) end
		-- Keep the guest's local WAVES timer strictly locked to the server's clock
		-- and never let it reach 0 on its own (prevents rogue local 30 s wave-end
		-- teleports while the host is still fighting the current wave).
		local cur = mem.i32(base + WAVE_TIMER)
		-- WAVES advances at zero. Keep the guest inside the last displayed
		-- second until the host advances, with room for multiple 200 ms ticks.
		local want = math.max(900, expected)
		if cur < 700 or math.abs(cur - want) > 400 then
			mem.wi32(base + WAVE_TIMER, want)
		end
	elseif kind == KIND_WAR then
		-- Sync WAR_F1..F4 without fighting transient local +/-1 script increments:
		-- apply immediately whenever the host's value changes, or if local has
		-- drifted by >1, or after the host value has been stable for >2s.
		local incoming = {srv.round, srv.loc, srv.scoreA, srv.scoreB}
		local offs = {WAR_F1, WAR_F2, WAR_F3, WAR_F4}
		local srvChanged = not warSynced
		if not srvChanged then
			for i = 1, 4 do
				if warSynced[i] ~= incoming[i] then srvChanged = true; break end
			end
		end
		if srvChanged then
			warStableAt = now
		end
		for i = 1, 4 do
			local want = incoming[i]
			if want >= 0 then
				local cur = mem.i32(base + offs[i])
				if cur ~= want then
					local changedField = (not warSynced) or (warSynced[i] ~= want)
					if changedField or math.abs(cur - want) > 1 or (now - warStableAt > 2000) then
						mem.wi32(base + offs[i], want)
					end
				end
			end
		end
		warSynced = incoming
	end
end

function M.step(now, inWorld, dead, loading)
	if not inWorld or loading or myId == 0 or hostId == 0 then return end
	if now < stepAt then return end
	stepAt = now + 200
	local kind = detectKind()
	if kind == 0 then
		pauseSpawners(false)
		return
	end
	if myId == hostId then
		hostTick(now, kind, dead)
	else
		guestTick(now, kind, dead)
	end
end

return M