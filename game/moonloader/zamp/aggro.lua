local mem = require 'zamp.mem'

local A = {}

local SLOTS = 20
-- Ped, target, targetFound, targetPlayer global arrays verified in 81.9e main.scm (20 slots each):
--   ZOMBSYS (0x3FF4 / 0x40F0 / 0x4144)
--   TANK    (0x4198 / 0x41EC / 0x4240 / 0x4294)
--   HUNTER  (0x4588)
--   CHARGER (0x45DC / 0x4630 / 0x4684 / 0x46D8)
--   WITCH   (0x4828 / 0x487C / 0x48D0 / 0x4924)
local SLOT_GROUPS = {
	{0x3FF4, 0x40F0, 0x4144, nil,    false},
	{0x4198, 0x41EC, 0x4240, 0x4294, true},
	{0x4588, nil,    nil,    nil,    true},
	{0x45DC, 0x4630, 0x4684, 0x46D8, true},
	{0x4828, 0x487C, 0x48D0, 0x4924, true},
}
local NONE = -69
local REACH = 50 -- m, ZOMBSYS's own pick radius
local MARGIN = 2 -- m closer than the current target to take a zombie over
local SQUAD_BIAS = 3 -- m preference for real players over remote squadmates
local PERIOD = 250 -- ms
local RETASK = 1000 -- ms
local PRUNE = 10000 -- ms

local nextAt = 0
local pruneAt = 0
local taskedAt = {} -- slot or ped ptr -> clock of the last kill task we gave

local function ped(h)
	if not h or h == NONE or h == 0 then return nil end
	return mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, h)
end

local function dist2(a, b)
	local x1, y1, z1 = mem.pos(a)
	local x2, y2, z2 = mem.pos(b)
	if not x1 or not x2 then return math.huge end
	return (x1 - x2) ^ 2 + (y1 - y2) ^ 2 + (z1 - z2) ^ 2
end

local function isPlayerInfected(r)
	local s = r and r.samples and r.samples[#r.samples]
	return s and s.infected == true
end

-- Copies of other players (primary) and remote squadmates (secondary, with a
-- small distance bias) a zombie or hostile NPC could go for.
-- When Versus is active, zombies only target human players/squads
-- (never infected players!), while human NPCs only target infected players.
local function targets(players, ents, out, bias, wantInfected)
	for k = #out, 1, -1 do out[k] = nil end
	for k in pairs(bias) do bias[k] = nil end
	local seen = {}
	for id, p in pairs(players) do
		local r = not (p and p.paused) and ents[id] or nil
		if r and r.copy and r.made and r.handle and r.handle ~= 0 and r.ptr and r.ptr ~= 0 and not r.deadDone
			and ped(r.handle) == r.ptr and mem.f32(r.ptr + mem.P_HEALTH) > 0 then
			local inf = isPlayerInfected(r)
			if wantInfected == nil or inf == wantInfected then
				out[#out + 1] = r
				seen[id] = true
			end
		end
	end
	if wantInfected ~= true then
		for id, r in pairs(ents) do
			if not seen[id] and r and ((r.copy and r.made) or (wantInfected==false and r.mine and r.guard))
				and r.kind == 1 and r.handle and r.handle ~= 0
				and r.ptr and r.ptr ~= 0 and not r.deadDone
				and r.spawn and r.spawn:byte(2) ~= 1
				and ped(r.handle) == r.ptr and mem.f32(r.ptr + mem.P_HEALTH) > 0
				and mem.u32(r.ptr + mem.P_TYPE) == 26 then
				out[#out + 1] = r
				bias[r] = SQUAD_BIAS
			end
		end
	end
	return out
end

local cands = {}
local candBias = {}
local infCands = {}
local infBias = {}
local candByTarget = {}
local inZombSys = {}
-- The native firing_weapon opcode only sees local weapons. Mirror the
-- ZOMBSYS hearing roll once per new remote burst, with its quiet exceptions.
local quiet = {[23]=true,[37]=true,[41]=true,[42]=true,[43]=true,
	[109]=true,[114]=true,[148]=true,[180]=true,[210]=true}

function A.shot(r,weapon,count,now)
	if quiet[weapon] or count<1 then return end
	local n=r.noiseAt and now-r.noiseAt<450 and r.noiseCount or 0
	r.noiseAt,r.noiseCount=now,math.min(8,(n or 0)+count)
end

function A.hit(r,by,now)
	if not by or not by.copy or by.kind~=1 or not by.spawn or by.spawn:byte(2)~=1 then return end
	r.provokedBy,r.provokedUntil=by,now+3200
end

local function hears(base,zp,r,d,now)
	if d>=10000 or not r.noiseCount or not r.noiseAt or now-r.noiseAt>=450 then return false end
	if mem.i32(base+0xC2BC)~=0 or mem.i32(base+0xEF6C)~=0 or mem.i32(base+0xCABC)~=0
		or mem.model(zp)==mem.i32(base+0x220) then return false end
	local max=mem.i32(base+0xC428)
	local roll=mem.i32(base+0xC42C)
	if max<1 or max>1000 or roll<0 or roll>=max then return false end
	return math.random()<1-(1-1/max)^r.noiseCount
end

local function stopped(ptr,owned,players)
	local p=owned[ptr]
	local remote=p and p.copy and players[p.id]
	return remote and remote.paused
end

-- Mirror Zombie.txt when changing targets. Riders on a bike can be hit
-- directly. The ordinary infected use style 25 only against enclosed cars.
local function chase(h,target,car,regular)
	if regular then
		local class=car~=0 and mem.u32(car+mem.V_CLASS)
		if class==9 or class==10 then car=0 end
		pcall(giveMeleeAttackToChar,h,car~=0 and 25 or 5,6)
	end
	if car==0 then
		pcall(taskKillCharOnFoot,h,target)
	else
		local ch=mem.handleOf(mem.VEH_POOL,mem.VEH_SIZE,car)
		if ch then pcall(taskDestroyCar,h,ch) end
	end
end

function A.tick(now, players, ents, owned)
	if now < nextAt then return end
	nextAt = now + PERIOD
	if now >= pruneAt then
		pruneAt = now + PRUNE
		for k, t in pairs(taskedAt) do
			if now - t >= PRUNE then taskedAt[k] = nil end
		end
	end
	local base = mem.scmBase()
	if base == 0 then return end
	local versusMode = mem.versus(base)
	-- Zombies / special infected only target non-infected (human) players & squads.
	if versusMode then
		targets(players, ents, cands, candBias, false)
		targets(players, ents, infCands, infBias, true)
	else
		targets(players, ents, cands, candBias, nil)
		for i = #infCands, 1, -1 do infCands[i] = nil end
	end
	if #cands == 0 and #infCands == 0 then
		local inherited = false
		for _,r in pairs(ents) do
			if r.mine and r.inherited then inherited = true; break end
		end
		if not inherited then
			local paused=false
			for _,p in pairs(players) do if p.paused then paused=true;break end end
			if not paused then return end
		end
	end
	for k in pairs(inZombSys) do inZombSys[k] = nil end
	local pp0 = mem.playerPed()
	local myAlive0 = pp0 ~= 0 and mem.f32(pp0 + mem.P_HEALTH) > 0
	local myArea0 = pp0 ~= 0 and mem.u8(pp0 + mem.E_AREA) or 0
	local myInf0 = mem.infected(base)
	for gIdx, grp in ipairs(SLOT_GROUPS) do
		local zArr, tArr, fArr, pArr, isSpec = grp[1], grp[2], grp[3], grp[4], grp[5]
		for i = 0, SLOTS - 1 do
			local tKey = gIdx * 64 + i
			local zh = mem.i32(base + zArr + 4 * i)
			local zp = ped(zh)
			if zp and zp ~= 0 then inZombSys[zp] = true end
			local actor=owned[zp]
			if zp and zp ~= 0 and not (actor and actor.copy) and mem.f32(zp + mem.P_HEALTH) > 0 and mem.pedInCar(zp) == 0 then
				local zArea = mem.u8(zp + mem.E_AREA)
				local cur = tArr and mem.i32(base + tArr + 4 * i) or NONE
				local cp = ped(cur)
				local asleep=cp and (stopped(cp,owned,players) or versusMode and
					((cp==pp0 and myInf0) or (owned[cp] and owned[cp].copy and isPlayerInfected(owned[cp]))))
				-- A script may leave a previous target handle in a slot it
				-- has stopped tracking. Only a live, acquired target is busy.
				local curOk = cp and not asleep and mem.u8(cp + mem.E_AREA) == zArea
					and mem.f32(cp + mem.P_HEALTH)>0 and (not fArr or mem.i32(base+fArr+4*i)~=0)
				local bd = curOk and dist2(zp, cp) or math.huge
				if myAlive0 and (not versusMode or not myInf0) and myArea0 == zArea then
					local dm = dist2(zp, pp0)
					if dm < bd then bd = dm end
				end
				local best, heard
				for _, r in ipairs(cands) do
					if mem.u8(r.ptr + mem.E_AREA) == zArea then
						local d = dist2(zp, r.ptr)
						local b = candBias[r] or 0
						local eff = math.sqrt(d) + b
						if actor and actor.provokedBy==r and now<actor.provokedUntil and d<10000 then
							best,bd=r,d
							break
						end
						if not isSpec and not curOk and (not best or d<bd) and hears(base,zp,r,d,now) then
							best,bd,heard=r,d,r
						elseif d < REACH * REACH and (r.handle == cur or (eff + MARGIN) ^ 2 < bd) then
							best, bd = r, eff * eff
							if r.handle==cur and b==0 and not (actor and actor.provokedBy and now<actor.provokedUntil) then break end
						end
					end
				end
				local hunter = zArr == 0x4588 and owned[zp]
				if hunter then
					hunter.prey = best
					hunter.preyAt = now
				end
				if asleep and not best then
					local localTarget=myAlive0 and (not versusMode or not myInf0) and myArea0==zArea and bd<REACH*REACH
					if tArr then mem.wi32(base+tArr+4*i,localTarget and PLAYER_PED or NONE) end
					if fArr then mem.wi32(base+fArr+4*i,localTarget and 1 or 0) end
					if pArr then mem.wi32(base+pArr+4*i,localTarget and 1 or 0) end
					pcall(clearCharTasks,zh)
					if localTarget then chase(zh,PLAYER_PED,mem.pedInCar(pp0),not isSpec) end
					taskedAt[tKey]=nil
				elseif best and not (hunter and hunter.pin) then
					if tArr and best.handle ~= cur then
						mem.wi32(base + tArr + 4 * i, best.handle)
						taskedAt[tKey] = nil
					end
					if fArr then mem.wi32(base + fArr + 4 * i, 1) end
					if pArr then mem.wi32(base + pArr + 4 * i, 0) end
					-- For special infected (Tank/Hunter/Charger/Witch), override chase/coord
					-- tasks too so they actively pursue remote players instead of the owner.
					local car = mem.pedInCar(best.ptr)
					local want = car ~= 0 and car or best.ptr
					local any, victim = mem.killTask(zp)
					local canAssign = heard==best or isSpec or victim ~= 0 or not any or (actor and actor.provokedBy==best and now<actor.provokedUntil)
					if victim ~= want and canAssign
						and now - (taskedAt[tKey] or -RETASK) >= RETASK then
						taskedAt[tKey] = now
						chase(zh,best.handle,car,not isSpec)
					end
				end
			end
		end
	end
	-- Redirect all other hostile non-squad NPCs & special zombies/bosses
	-- (Tanks, Hunters, Chargers, Witches, Hold/Versus/Crazy/Nest zombies,
	-- bandits, military, SWAT) between the local player and remote copies
	-- whenever another survivor is meaningfully closer.
	local pp = mem.playerPed()
	if pp == 0 then return end
	local myCar = mem.pedInCar(pp)
	local myArea = mem.u8(pp + mem.E_AREA)
	local myAlive = mem.f32(pp + mem.P_HEALTH) > 0
	local myInf = mem.infected(base)
	for k in pairs(candByTarget) do candByTarget[k] = nil end
	for _, list in ipairs({cands, infCands}) do
		for _, c in ipairs(list) do
			candByTarget[c.ptr] = c
			local cCar = mem.pedInCar(c.ptr)
			if cCar ~= 0 and not candByTarget[cCar] then candByTarget[cCar] = c end
		end
	end
	for _, r in pairs(ents) do
		if r.mine and r.kind == 1 and r.key ~= 0 and r.ptr and r.ptr ~= 0 and r.handle and r.handle ~= 0
			and not inZombSys[r.ptr] and ped(r.handle) == r.ptr then
			local ptype = mem.u32(r.ptr + mem.P_TYPE)
			local isZmb = (ptype == 23) or (r.spawn and #r.spawn >= 5 and r.spawn:byte(5) > 0)
			if ptype ~= 26 and mem.f32(r.ptr + mem.P_HEALTH) > 0 and mem.pedInCar(r.ptr) == 0 then
				-- In Versus: zombies only target non-infected; human NPCs only target infected.
				local useList, useBias, canTargetMe
				if versusMode then
					if isZmb then
						useList, useBias, canTargetMe = cands, candBias, not myInf
					else
						useList, useBias, canTargetMe = infCands, infBias, myInf
					end
				else
					useList, useBias, canTargetMe = cands, candBias, true
				end
				local any, victim = mem.killTask(r.ptr)
				local curIsMe = victim == pp or (myCar ~= 0 and victim == myCar)
				local curCand = not curIsMe and victim ~= 0 and candByTarget[victim] or nil
				if versusMode and ((curIsMe and not canTargetMe) or
					(curCand and curCand.spawn and curCand.spawn:byte(2)==1 and
					isPlayerInfected(curCand)==isZmb)) then
					pcall(clearCharTasks,r.handle)
					curIsMe,curCand=false,nil
				end
				-- GTA may retain the chase task but null its target when the
				-- previous owner respawns. Only inherited peds lack an SCM AI.
				local orphan = (r.inherited and not curIsMe and not curCand) or (any and stopped(victim,owned,players))
				local hit=r.provokedBy and now<r.provokedUntil and (isZmb or r.aggressor)
				if hit or orphan or (any and (curIsMe or curCand)) then
					local rArea = mem.u8(r.ptr + mem.E_AREA)
					local curD = math.huge
					if curIsMe then
						if canTargetMe and myAlive and myArea == rArea then curD = dist2(r.ptr, pp) end
					elseif curCand and mem.u8(curCand.ptr + mem.E_AREA) == rArea then
						local eff = math.sqrt(dist2(r.ptr, curCand.ptr)) + (useBias[curCand] or 0)
						curD = eff * eff
					end
					local best, bestIsMe, bd = nil, false, curD
					if canTargetMe and not curIsMe and myAlive and myArea == rArea then
						local d = dist2(r.ptr, pp)
						local heard=r.pilot and isZmb and not curCand and owned[pp] and hears(base,r.ptr,owned[pp],d,now)
						if (d < REACH * REACH or heard) and (math.sqrt(d) + 4) ^ 2 < bd then
							best, bestIsMe, bd = nil, true, d
						end
					end
					for _, c in ipairs(useList) do
						if mem.u8(c.ptr + mem.E_AREA) == rArea then
							local d = dist2(r.ptr, c.ptr)
							local eff = math.sqrt(d) + (useBias[c] or 0)
							if hit and r.provokedBy==c and d<10000 then
								best,bestIsMe=c~=curCand and c or nil,false
								break
							elseif c~=curCand and isZmb and not curCand and not curIsMe and d<bd and hears(base,r.ptr,c,d,now) then
								best,bestIsMe,bd=c,false,d
							elseif c~=curCand and d < REACH * REACH and (eff + 4) ^ 2 < bd then
								best, bestIsMe, bd = c, false, eff * eff
							end
						end
					end
					if (best or bestIsMe) and now - (taskedAt[r.ptr] or -RETASK) >= RETASK then
						taskedAt[r.ptr] = now
						if orphan and any then pcall(clearCharTasksImmediately, r.handle) end
						chase(r.handle,bestIsMe and PLAYER_PED or best.handle,
							bestIsMe and myCar or mem.pedInCar(best.ptr),
							isZmb and r.spawn and r.spawn:byte(5)==0)
					end
				end
			end
		end
	end
	if owned[pp] then owned[pp].noiseCount=nil end
	for _,r in ipairs(cands) do r.noiseCount=nil end
end

return A