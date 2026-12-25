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
local VRS_TOTAL_A, VRS_TOTAL_B = 0xd59c, 0xd5a0
local VRS_TEAM, VRS_SIDE = 0xd804, 0xc474
local versusSide = 0 -- side for odd rounds. The other side plays even rounds.
local VRS_DURATION = 0xf2b8 -- TIME2 accumulates 90 s at each later round
local WAVE_TIMER  = 55540 -- INF_WVS & WAVES countdown timer (ms)
local CRZ_WAVE    = 54660
local CRZ_LIVES   = 54668 -- 0xD58C: GMD_CR3 ("Жизней" in WAVES)

local HLD_LOC       = 52652
local HLD_WAVE      = 54288 -- 0xD410: GAME54 ("Номер волны", 46 refs in GMD_HLD)
local HLD_PREP      = 55176
local HLD_DURATION, HLD_PLUS = 0xd784, 0xd734
local HLD_TIMER     = 55184
local HLD_EVAC      = 55248

local WAR_F1, WAR_F2, WAR_F3, WAR_F4 = 50428, 50432, 50436, 50440

-- Special bot spawner limits in versus/crazy (PEP_CRE, TAN_CRE, HUN_CRE, CHA_CRE, WIT_CRE)
local SPAWNER_LIMITS = {54732, 53344, 53348, 53356, 53352}

local net
local matchSerial = nil
local epoch, waitingForReset
local myId = 0
local hostId = 0
function M.isHost() return myId>0 and hostId==myId end
local srv = nil         -- latest state received from server
local savedLimits = nil -- non-nil while spawner limits are zeroed on a non-host

-- Host-side tracking
local lastSentAt = 0
local lastSent = nil
local hostArena = nil   -- {x, y, z, round, loc}
local placement = {}
local wasDead = false
local wasHost = false

-- Guest-side tracking
local holdLocation
local stepAt = 0
local warSynced = nil   -- {f1, f2, f3, f4} last synced server values for KIND_WAR
local warStableAt = 0

M.state = nil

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

function M.setTeam(oddSide)
	versusSide = oddSide == 1 and 1 or 0
end

function M.connected(id,oddSide)
	M.setTeam(oddSide)
	myId = id or 0
	matchSerial, epoch, waitingForReset = nil, nil, nil
	hostId = 0
	srv = nil
	lastSentAt, lastSent = 0, nil
	hostArena, placement, wasDead, wasHost = nil, {}, false, false
	holdLocation, stepAt = nil, 0
	warSynced, warStableAt = nil, 0
	pauseSpawners(false)
	M.state = nil
end

function M.onWorldRestart()
	-- Losing a life isn't a new match. Only a full SCM restart by the host
	-- ends the last wave or round for everyone.
	if placement.round and myId == hostId and myId > 0 then
		local request=P.writer(5):u8(0)
		if epoch then
			request:u32(epoch)
			waitingForReset=os.time()
		end
		net:sendReliable(P.MATCH, request:string())
		srv, M.state = nil, nil
	end

	hostArena, lastSent, placement, wasHost = nil, nil, {}, false
end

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

-- Session.txt yields before the game's own spawn and reports the result
-- after ground validation. The round counter increments later in WAVES.
-- A lost reset or a host change at the end of a wave can leave an
-- already started native thread in the previous city. Re-enter through
-- the normal fade and setup once, retaining the new server snapshot.
local function rejoin()
	if placement.reloading then return end
	pauseSpawners(false)
	setNativeArena(false)
	placement, hostArena, lastSent, wasHost = {reloading=true}, nil, nil, false
	mem.w8(0xBA67A5,1)
end

local function differentArena(point,x,y,z)
	return point and (dist2(point.x,point.y,x,y)>12*12 or math.abs(point.z-z)>8)
end

local GATE = 0xca1c
local function placementStep(kind)
	if placement.reloading then return true end
	-- Do not draw another arena while another player may have taken
	-- over. A new epoch, a rejected reset or a handoff resolves this.
	if waitingForReset then
		if os.time()-waitingForReset<6 then return true end
		waitingForReset=nil
	end
	local base = mem.scmBase()
	if base == 0 then return true end
	local gate = mem.i32(base+GATE)
	if gate == 0 then return placement.busy end
	if kind == KIND_VERSUS and (gate==25 or gate==26) then
		local old = placement.round or 0
		local target = gate==26 and old+1 or 1
		if srv and srv.kind == kind and srv.round>=target then
			target=srv.round
		elseif myId~=hostId then
			return true
		end
		local side=(versusSide+target-1)%2
		mem.wi32(base+VRS_SIDE,side)
		mem.wi32(base+VRS_TEAM,1-versusSide)
		ui.log(string.format('versus: round %d, side %s',target,side==0 and 'survivors' or 'infected'))
		mem.wi32(base+GATE,0)
		return true
	end
	local first = kind == KIND_CRAZY and 11 or 21
	local counter = base + (kind == KIND_CRAZY and CRZ_WAVE or VRS_ROUND)
	if gate == first + 3 then
		local ped = mem.playerPed()
		if ped == 0 then return true end
		local x,y,z = mem.pos(ped)
		if not validArenaCoord(x,y,z) then return true end
		if srv and srv.kind==kind and srv.round==placement.target and
			differentArena({x=x,y=y,z=z},srv.ax,srv.ay,srv.az) then
			rejoin()
			return true
		end
		local point = placement.center or {x=x, y=y, z=z, loc=0, round=placement.target}
		placement.center, placement.round = point, placement.target
		placement.busy = false
		if hostId == myId then hostArena = point end
		setNativeArena(true,point.x,point.y,point.z)
		mem.wi32(base+GATE,0)
		ui.log(string.format('arena %d: round %d, native spawn %.1f %.1f %.1f', kind, placement.round, x,y,z))
		return true
	end
	if gate ~= first and gate ~= first+1 and gate ~= 13 then return true end
	local shared = srv and srv.kind == kind and srv.round > 0 and validArenaCoord(srv.ax,srv.ay,srv.az)
	local nextRound = gate == first+1
	local respawn = gate == 13
	local old = placement.round or 0
	-- A late join or host migration adopts the existing wave. Only a
	-- fresh host or the start of its next wave may draw a random point.
	local point
	local target = nextRound and old + 1 or 1
	if respawn and old > 0 then
		target, point = old, placement.center
	end
	if shared and (not nextRound or srv.round > old) and srv.round >= target then
		target = srv.round
		point = {x=srv.ax,y=srv.ay,z=srv.az,round=target,loc=0}
	elseif myId ~= hostId and not point then
		return true
	end
	if point then setNativeArena(true,point.x,point.y,point.z)
	else setNativeArena(false) end
	mem.wi32(counter,respawn and target or target-1)
	if kind == KIND_VERSUS then
		-- Native setup normally assumes the first local round is
		-- round one, even for a player joining in the middle.
		mem.wi32(base+VRS_TEAM,1-versusSide)
		if shared and srv.round == target then
			mem.wi32(base+VRS_TOTAL_A,srv.totalA)
			mem.wi32(base+VRS_TOTAL_B,srv.totalB)
		end
		local total = 120000 + (target-1)*90000
		mem.wi32(base+VRS_DURATION, total - (nextRound and 90000 or 120000))
	end
	placement.target,placement.center,placement.busy = target,point,true
	mem.wi32(base+GATE,0)
	return true
end

-- Before SELECT_MAP, the server supplies a zero-based location even
-- when the world was restarted and all SCM variables were cleared.
local function setHoldParam(loc)
	if loc and loc>=0 and loc<12 then holdLocation=loc end
end
local holdMap={sa={0,12},iii={12,4},vc={16,4},lcs={20,2},vcs={22,2}}
function M.startHold(base,map,fallback)
	local ids=holdMap[map] or holdMap.sa
	local loc=holdLocation or fallback or 0
	if loc<0 or loc>=ids[2] then loc=0 end
	mem.wi32(base+ZAMP_HOLD_LOC,loc)
	mem.wi32(base+0xcb0c,ids[1]+loc)
	ui.log('=== ZAMP: Hold '..tostring(map)..', base '..loc)
end

function M.reset()
	pauseSpawners(false)
	epoch, waitingForReset = nil, nil
	srv, hostArena, placement, wasDead, wasHost = nil, nil, {}, false, false
	holdLocation, stepAt = nil, 0
	warSynced, warStableAt = nil, 0
	M.state = nil
end

function M.onMatch(rd, now, serverNow)
	local serial = rd:u32()
	if rd.bad or (matchSerial and (serial == matchSerial or (serial-matchSerial)%4294967296 > 2147483647)) then return end
	matchSerial = serial
	local h = rd:u16()
	local kind = rd:u8()
	if rd.bad then return end
	if h ~= hostId then wasHost, waitingForReset = false, nil end
	hostId = h
	if kind == 0 then
		pauseSpawners(false)
		setNativeArena(false)
		srv = nil
		hostArena, lastSent = nil, nil
		M.state, waitingForReset = nil, nil
		if rd:left() >= 1 then setHoldParam(rd:u8()) end
		local nextEpoch=rd:left()>=4 and rd:u32() or nil
		local changed=nextEpoch and epoch and nextEpoch~=epoch
		epoch=nextEpoch
		if (placement.round or placement.busy) and (h~=myId or changed) then rejoin() end
		return
	end
	local phase = rd:u8()
	local round = rd:i32()
	local loc = rd:i32()
	local ax, ay, az = rd:f32(), rd:f32(), rd:f32()
	local timerMs = rd:i32()
	local scoreA, scoreB = rd:i32(), rd:i32()
	local totalA, totalB = 0, 0
	if kind == KIND_VERSUS then totalA,totalB=rd:i32(),rd:i32() end
	if rd.bad then return end
	-- A host change queued during packet loss carries the remaining
	-- time when sent. Account for the wait even on retransmission.
	local sampledAt=now
	local stamp=kind~=KIND_WAR and rd:left()>=4 and rd:u32() or 0
	if serverNow and stamp~=0 then
		local age=(serverNow-stamp+2147483648)%4294967296-2147483648
		if age>0 and age<60000 then sampledAt=now-math.floor(age) end
	end
	if kind == KIND_HOLD and loc >= 0 then setHoldParam(loc) end
	if kind == KIND_CRAZY or kind == KIND_VERSUS then
		local nextEpoch=rd:left()>=4 and rd:u32() or nil
		local changed=nextEpoch and epoch and nextEpoch~=epoch
		epoch=nextEpoch
		if changed then waitingForReset=nil end
		-- Serial order is already checked above. A newer server sample
		-- from a fresh game supersedes even a delayed reliable reset.
		if (changed and (placement.round or placement.busy)) or
			(placement.round and not placement.busy and
				((not nextEpoch and round<placement.round) or
				 round==placement.round and differentArena(placement.center,ax,ay,az))) then
			rejoin()
		end
		if placement.round == round and not placement.busy and validArenaCoord(ax,ay,az) then
			placement.center = {x=ax,y=ay,z=az,round=round,loc=0}
			setNativeArena(true,ax,ay,az)
		end
	end
	srv = {
		host = h, kind = kind, phase = phase, round = round, loc = loc,
		ax = ax, ay = ay, az = az, timerMs = timerMs,
		scoreA = scoreA, scoreB = scoreB, totalA = totalA, totalB = totalB, recvAt = sampledAt,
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

-- Advance the native thread through its normal pickup cleanup and timer
-- setup. Writing both clocks at once can make it start the wave twice.
-- This also runs when a newly joined client immediately becomes the host.
local function syncHold(now, st, host)
	if not srv or srv.kind~=KIND_HOLD or srv.round<1 or (host and srv.adopted) then return true end
	if not st or st.round<1 or st.loc~=srv.loc or st.timerMs<=0 then return false end
	if st.round>srv.round or (st.round==srv.round and st.phase>srv.phase) then return true end
	local b = mem.scmBase()
	if st.round<srv.round and st.phase==1 then
		-- End the old wave and let GMD_HLD run its rewards sequence first.
		mem.wi32(b+HLD_TIMER,0)
		return false
	end
	if st.round~=srv.round then
		mem.wi32(b+HLD_WAVE,srv.round)
		st.round=srv.round
	end
	-- Duration accumulates in HORDE_TIMER2. The native script adds the
	-- map's increment when preparation finishes (except the first wave).
	local count = srv.round - (st.phase==0 and 1 or 0)
	local total = count==0 and 0 or 80000+(count-1)*mem.i32(b+HLD_PLUS)
	mem.wi32(b+HLD_DURATION,total)
	local off = st.phase==0 and HLD_PREP or (st.phase==1 and HLD_TIMER or HLD_EVAC)
	if st.phase<srv.phase then
		mem.wi32(b+off,0)
		return false
	end
	local left=math.max(0,srv.timerMs-math.max(0,now-srv.recvAt))
	if math.abs(st.timerMs-left)>300 or left==0 then
		if math.abs(st.timerMs-left)>1000 then
			ui.log(string.format('hold: base %d wave %d phase %d, clock %d -> %d ms',st.loc,st.round,st.phase,st.timerMs,left))
		end
		mem.wi32(b+off,left)
		st.timerMs=left
	end
	srv.adopted=true
	return true
end

local function hostTick(now, kind, dead)
	pauseSpawners(false)
	local st = readLocal(kind)
	if not st then return end
	if kind==KIND_HOLD and (dead or st.round<1 or st.timerMs<=0 or not syncHold(now,st,true)) then return end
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
			end
		end
		lastSent = nil
	end
	if kind == KIND_CRAZY or kind == KIND_VERSUS then
		if not placement.round or st.round ~= placement.round then return end
		if srv and srv.kind == kind and srv.round > placement.round then
			mem.wi32(mem.scmBase()+WAVE_TIMER,0)
			return
		end
		-- An AFK handoff can promote a player while WAVES is still
		-- initializing. Seed only after the native round has started.
		if srv and srv.kind == kind and srv.round == st.round and not srv.adopted then
			local base = mem.scmBase()
			local left = math.max(0, srv.timerMs - math.max(0,now-srv.recvAt))
			if st.timerMs-left > 250 or (kind ~= KIND_CRAZY and left-st.timerMs > 250) then
				ui.log(string.format('arena %d: round %d, clock %d -> %d ms',kind,st.round,st.timerMs,left))
				mem.wi32(base+WAVE_TIMER,left)
				st.timerMs = left
			end
			if kind == KIND_VERSUS and not lastSent then
				mem.wi32(base+VRS_SCORE_A,srv.scoreA)
				mem.wi32(base+VRS_SCORE_B,srv.scoreB)
				st.scoreA,st.scoreB=srv.scoreA,srv.scoreB
			end
			srv.adopted = true
		end
		hostArena = placement.center
	elseif dead then
		wasDead = true
		if kind == KIND_WAR then return end
	else
		if kind == KIND_WAR and wasDead and lastSent and st.round == 0 and st.loc == 0
			and st.scoreA == 0 and st.scoreB == 0 and
			(lastSent.round > 0 or lastSent.loc > 0 or lastSent.scoreA > 0 or lastSent.scoreB > 0) then return end
		if not hostArena or hostArena.round ~= st.round or hostArena.loc ~= st.loc then
			if validArenaCoord(st.x, st.y, st.z) then
				hostArena = {x=st.x,y=st.y,z=st.z,round=st.round,loc=st.loc}
			end
		end
		wasDead = false
	end
	if not hostArena then return end
	if kind == KIND_HOLD and hostArena.loc >= 0 then setHoldParam(hostArena.loc) end
	local changed = not lastSent
		or lastSent.kind ~= st.kind or lastSent.phase ~= st.phase
		or lastSent.round ~= st.round or lastSent.loc ~= st.loc
		or lastSent.scoreA ~= st.scoreA or lastSent.scoreB ~= st.scoreB
		or (st.timerMs - (lastSent.timerMs or 0) > 3000)
		or dist2(lastSent.ax, lastSent.ay, hostArena.x, hostArena.y) > 25
	if not changed and now - lastSentAt < 1000 then return end

	local w = P.writer(48)
	w:u8(st.kind):u8(st.phase):u32(st.round):u32(st.loc)
	w:f32(hostArena.x):f32(hostArena.y):f32(hostArena.z)
	w:u32(math.max(0, st.timerMs)):u32(st.scoreA):u32(st.scoreB)
	if kind == KIND_VERSUS then
		local base = mem.scmBase()
		w:u32(mem.i32(base+VRS_TOTAL_A)):u32(mem.i32(base+VRS_TOTAL_B))
	end
	if epoch and (kind==KIND_CRAZY or kind==KIND_VERSUS) then w:u32(epoch) end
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

local function guestTick(now, kind, dead)
	wasHost = false
	if not srv or srv.kind ~= kind then
		pauseSpawners(false)
		return
	end
	if kind == KIND_VERSUS or kind == KIND_CRAZY then
		pauseSpawners(true)
	else
		pauseSpawners(false)
	end
	local base = mem.scmBase()
	local ped = mem.playerPed()
	if base == 0 or ped == 0 then return end
	if dead then return end
	if kind == KIND_HOLD then
		syncHold(now,readLocal(kind),false)
		return
	end
	if kind == KIND_CRAZY or kind == KIND_VERSUS then
		if not placement.round or placement.round > srv.round then return end
		if placement.round < srv.round then
			-- Let the local script clean up the old wave and fade out.
			mem.wi32(base+WAVE_TIMER,0)
			return
		end
		local counter = kind == KIND_CRAZY and CRZ_WAVE or VRS_ROUND
		if mem.i32(base+counter) < placement.round then return end
	end
	local elapsed = math.max(0, now - srv.recvAt)
	local expected = math.max(0, math.floor(srv.timerMs - elapsed))

	-- Sync timers, round and scores.
	if kind == KIND_VERSUS then
		if mem.i32(base+0xc490)==1 then return end -- ROUND_ENDED
		mem.wi32(base+VRS_TOTAL_A,srv.totalA)
		mem.wi32(base+VRS_TOTAL_B,srv.totalB)
		if mem.i32(base + VRS_SCORE_A) ~= srv.scoreA then mem.wi32(base + VRS_SCORE_A, srv.scoreA) end
		if mem.i32(base + VRS_SCORE_B) ~= srv.scoreB then mem.wi32(base + VRS_SCORE_B, srv.scoreB) end
		local cur = mem.i32(base + WAVE_TIMER)
		-- End the round through the native transition only after the
		-- host has moved on. A final result is allowed to reach zero.
		if srv.round == 5 and srv.timerMs == 0 then
			mem.wi32(base + WAVE_TIMER,0)
		else
			local want = math.max(900,expected)
			if cur < 700 or math.abs(cur-want) > 400 then mem.wi32(base+WAVE_TIMER,want) end
		end
	elseif kind == KIND_CRAZY then
		-- Never let a guest hit 0 lives (solo Game Over / Wave 1 restart) while
		-- the host is still alive and fighting; server resets only on team wipe.
		if mem.i32(base + CRZ_LIVES) <= 1 then mem.wi32(base + CRZ_LIVES, 2) end
		-- Keep the guest's local WAVES timer strictly locked to the server's clock
		-- and never let it reach 0 on its own (prevents rogue local 30 s wave-end
		-- teleports while the host is still fighting the current wave).
		local cur = mem.i32(base + WAVE_TIMER)
		-- WAVES advances at zero. Keep the guest inside the last displayed
		-- second until the host advances, with room for multiple 200 ms ticks.
		if srv.round >= 8 and srv.timerMs == 0 then
			mem.wi32(base+WAVE_TIMER,0)
			return
		end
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

-- WAVES briefly parks a wasted character in the sky during the fade.
-- Announce the native spawn after the script's placement handshake.
function M.inTransit(mode)
	if mode~=4 and mode~=5 then return false end
	if not placement.round or placement.busy then return true end
	local p=mem.playerPed()
	if p==0 then return true end
	local x,y,z=mem.pos(p)
	return not x or z>2600 and math.abs(x-28)<40 and math.abs(y-28)<40
end

function M.step(now, inWorld, dead, loading, mode)
	if myId == 0 or hostId == 0 then return end
	if (mode == 4 or mode == 5) and placementStep(mode == 5 and KIND_CRAZY or KIND_VERSUS) then return end
	if not inWorld or loading then return end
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
