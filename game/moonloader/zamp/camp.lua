-- Hideouts (Zombie Andreas camps) fight the player who attacked them and that
-- player's group, in every game.
--
-- The SCM thread CAMP runs the one camp near the local player: its index in
-- local 24@, its ten NPC handles in $5D78[0..9]. A camp turns on the local
-- player when one of its NPCs is damaged by $47968 (0x1B547D) and then keeps
-- CAMP_AGRED_FLAG $5C78[camp] at 1 until it is wiped out or the run ends.
-- In the game that owns the NPCs, a remote player's hits come from that
-- player's copy, so nothing reacts; and the camp only ever goes for $47968.
--
-- So a hit on a camp NPC, here by the local player (the flag going up) or
-- reported to the owner (HIT from a copy), is sent as CAMP; the server adds
-- the attacker's group and tells everyone. Whoever is on that list raises
-- the flag for that camp, and the SCM turns the camp on its own player as
-- in single player. The owner of the NPCs also points them at the copies on
-- the list, through the camp's own per-NPC enemy slot ($3C70 set, $3D14
-- target, $3DB8 time), which keeps the SCM from picking a zombie instead.

local ffi = require 'ffi'
local P = require 'zamp.proto'
local mem = require 'zamp.mem'
local log = require('zamp.ui').log

local C = {}

local CAMPS = 15
local AGGRO, DEAD = 0x5C78, 0x57F8      -- per camp
local NPCS = 0x5D78                     -- the current camp's NPC handles
local HAS_ENEMY, ENEMY, ENEMY_T = 0x3C70, 0x3D14, 0x3DB8 -- per NPC slot
local SLOTS = 10
local LOCAL_CAMP = 24                   -- CAMP's local 24@
local LOCALS = 0x3C                     -- CRunningScript locals
local NONE = -69
local REACH = 120   -- m from the NPC
local PERIOD = 250  -- ms
local RETASK = 1000 -- ms
local REPORT = 3000 -- ms between reports of one attacker on one camp
local PRUNE = 10000 -- ms between pruning stale report timestamps

local net
local hostile = {}   -- camp -> {player id = true}, other players it fights
local raised = {}    -- camp -> the flag was raised here because of CAMP
local wasUp = {}     -- camp -> flag seen last tick
local reported = {}  -- camp * 65536 + attacker -> clock
local taskedAt = {}  -- slot -> clock
local assigned = {}  -- slot -> copy handle written into its enemy slot
local lastCamp = nil
local nextAt = 0
local pruneAt = 0

function C.init(n) net = n end

local function base() return mem.scmBase() end
local function g(off) return mem.i32(base() + off) end
local function wg(off, v) mem.wi32(base() + off, v) end

local function campScript()
	local s, n = mem.u32(mem.ACTIVE_SCRIPTS), 0
	while s ~= 0 and n < 4000 do
		if ffi.string(ffi.cast('const char*', s + 8), 8):match('^[^%z]*') == 'camp' then return s end
		s, n = mem.u32(s), n + 1
	end
end

local function warRunning()
	local s, n = mem.u32(mem.ACTIVE_SCRIPTS), 0
	while s ~= 0 and n < 4000 do
		if ffi.string(ffi.cast('const char*', s + 8), 8):match('^[^%z]*') == 'war_mod' then return true end
		s, n = mem.u32(s), n + 1
	end
	return false
end

local function currentCamp()
	local s = campScript()
	if not s then return nil end
	local c = mem.i32(s + LOCALS + 4 * LOCAL_CAMP)
	if c < 0 or c >= CAMPS then return nil end
	return c
end

-- Identify a resident by his CAMP slot even when a fight has taken
-- him away from the original guard post. Handles stay local to GTA.
function C.anchor(h)
	if not h or h<=0 or base()==0 then return end
	for i=0,SLOTS-1 do
		if g(NPCS+4*i)==h then
			local c=currentCamp()
			if c then return 0x5D7800+c*16+i end
			return
		end
	end
end

local function ped(h)
	if not h or h == NONE or h == 0 then return nil end
	return mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, h)
end

local function report(c, attacker, now)
	local k = c * 65536 + attacker
	if reported[k] and now - reported[k] < REPORT then return end
	reported[k] = now
	net:sendReliable(P.CAMP, P.writer(8):u8(c):u16(attacker):string())
end

-- A HIT from another player reached a ped of ours.
function C.onHit(ptr, attacker, now)
	if not ptr or ptr == 0 or attacker == 0 or attacker >= P.FIRST_WORLD_ID then return end
	if base() == 0 or warRunning() then return end
	local c = currentCamp()
	if not c or g(DEAD + 4 * c) ~= 0 then return end
	if mem.f32(ptr + mem.P_HEALTH) <= 0 then return end
	for i = 0, SLOTS - 1 do
		local p = ped(g(NPCS + 4 * i))
		if p and p == ptr and mem.f32(p + mem.P_HEALTH) > 0 then
			report(c, attacker, now)
			return
		end
	end
end

-- CAMP: u8 camp, u8 n, n x u16 player id.
function C.onMsg(rd, myId)
	local c, n = rd:u8(), rd:u8()
	if c >= CAMPS or warRunning() then return end
	for _ = 1, n do
		local id = rd:u16()
		if rd.bad then return end
		if id == myId then
			if g(AGGRO + 4 * c) == 0 then
				wg(AGGRO + 4 * c, 1)
				raised[c], wasUp[c] = true, true
				log('лагерь ' .. c .. ' враждебен: напала группа')
			end
		else
			hostile[c] = hostile[c] or {}
			hostile[c][id] = true
		end
	end
end

-- The copy of a hostile player the NPC at ptr should go for, or nil when
-- the local player (whom the SCM handles) is nearer or none is in reach.
local function pick(ptr, list, ents, meToo, players)
	local x, y, z = mem.pos(ptr)
	local area = mem.u8(ptr + mem.E_AREA)
	local best, bd = nil, REACH * REACH
	for id in pairs(list) do
		local p = players and players[id]
		local r = not (p and p.paused) and ents[id] or nil
		if r and r.copy and r.made and r.handle and r.handle ~= 0 and r.ptr and r.ptr ~= 0 and not r.deadDone and ped(r.handle) == r.ptr
			and mem.f32(r.ptr + mem.P_HEALTH) > 0 and mem.u8(r.ptr + mem.E_AREA) == area then
			local tx, ty, tz = mem.pos(r.ptr)
			local d = (tx - x) ^ 2 + (ty - y) ^ 2 + (tz - z) ^ 2
			if d < bd then best, bd = r, d end
		end
	end
	if best and meToo then
		local pp = mem.playerPed()
		if pp ~= 0 and mem.u8(pp + mem.E_AREA) == area then
			local px, py, pz = mem.pos(pp)
			if (px - x) ^ 2 + (py - y) ^ 2 + (pz - z) ^ 2 < bd then return nil end
		end
	end
	return best
end

local function forget(players, ents)
	for c, list in pairs(hostile) do
		for id in pairs(list) do
			local r = ents[id]
			if not players[id] or (r and r.deadDone) then list[id] = nil end
		end
		if g(DEAD + 4 * c) ~= 0 then hostile[c] = nil end
	end
end

local seeded = false

function C.tick(now, players, ents, isCopy)
	if now < nextAt or base() == 0 then return end
	nextAt = now + PERIOD
	-- In war modes (war_mod), faction bases set AGGRO=1 for all enemy camps on
	-- startup; do not mirror faction hostility through survival hideout raids.
	if warRunning() then return end
	if now >= pruneAt then
		pruneAt = now + PRUNE
		for k, t in pairs(reported) do
			if now - t >= REPORT then reported[k] = nil end
		end
	end
	if not seeded then
		for c = 0, CAMPS - 1 do wasUp[c] = g(AGGRO + 4 * c) ~= 0 end
		seeded = true
	else
		for c = 0, CAMPS - 1 do
			local up = g(AGGRO + 4 * c) ~= 0
			if up and not wasUp[c] and not raised[c] then report(c, 0, now) end
			if not up then raised[c] = nil end
			wasUp[c] = up
		end
	end
	forget(players, ents)
	local c = currentCamp()
	if c ~= lastCamp or (c and g(DEAD + 4 * c) ~= 0) then
		for i = 0, SLOTS - 1 do
			assigned[i] = nil
			taskedAt[i] = nil
		end
		lastCamp = c
	end
	if c and g(DEAD + 4 * c) ~= 0 then return end
	local list = c and hostile[c] or {}
	local meToo = c and g(AGGRO + 4 * c) ~= 0
	for i = 0, SLOTS - 1 do
		local h = c and g(NPCS + 4 * i) or NONE
		local p = ped(h)
		local enemy = g(ENEMY + 4 * i)
		local busy = g(HAS_ENEMY + 4 * i) ~= 0
		local mineNow = assigned[i] and busy and enemy == assigned[i]
		if not mineNow then assigned[i] = nil end
		if p and not isCopy(p) and mem.f32(p + mem.P_HEALTH) > 0 and mem.pedInCar(p) == 0 then
			if busy and not mineNow then
				-- a zombie or the local player, chosen by the SCM
			else
				local t = pick(p, list, ents, meToo, players)
				if not t or not t.handle or t.handle == 0 then
					if mineNow then
						wg(HAS_ENEMY + 4 * i, 0)
						assigned[i] = nil
						pcall(clearCharTasks, h)
					end
				else
					if t.handle ~= enemy or not busy then
						wg(ENEMY + 4 * i, t.handle)
						wg(HAS_ENEMY + 4 * i, 1)
						taskedAt[i] = nil
					end
					assigned[i] = t.handle
					wg(ENEMY_T + 4 * i, 0)
					local car = mem.pedInCar(t.ptr)
					local want = car ~= 0 and car or t.ptr
					local _, victim = mem.killTask(p)
					if victim ~= want and now - (taskedAt[i] or -RETASK) >= RETASK then
						taskedAt[i] = now
						if car == 0 then
							pcall(taskKillCharOnFoot, h, t.handle)
						else
							local ch = mem.handleOf(mem.VEH_POOL, mem.VEH_SIZE, car)
							if ch then
								pcall(taskDestroyCar, h, ch)
							else
								pcall(taskKillCharOnFoot, h, t.handle)
							end
						end
					end
				end
			end
		end
	end
end

function C.reset()
	hostile, raised, wasUp, reported, taskedAt, assigned = {}, {}, {}, {}, {}, {}
	lastCamp, seeded = nil, false
	nextAt, pruneAt = 0, 0
end

return C