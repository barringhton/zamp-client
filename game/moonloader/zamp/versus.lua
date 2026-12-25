-- PEPL_S handles local fighters in Random Survivors Versus. For a remote
-- fighter or survivor, report the swing once and let the victim simulate
-- it. A Hunter shares the existing pin/escape state with a human victim.
local mem = require 'zamp.mem'
local P = require 'zamp.proto'
local V = {}
local tank, hunter, witch, charger = 16988, 16989, 16990, 16991
local function yes(x) return x==true or x==1 end
local function alive(r,W,valid,t)
	if not r or r.kind~=P.PED or r.deadDone or r.inCar or not r.spawn or W.ents[r.id]~=r then return end
	-- A fighter on loan has no active PEPL_S thread on this machine.
	if r.mine and r.guard and r.spawn:byte(1)==26 and valid(r) and mem.pedInCar(r.ptr)==0
		and mem.f32(r.ptr+mem.P_HEALTH)>0 then return {area=mem.u8(r.ptr+mem.E_AREA)} end
	if not r.copy or not r.made or not r.samples or not valid(r) then return end
	local s=r.samples[#r.samples]
	if not s or s.dead or s.hp<=0 or s.car~=0 or s.infected or t-s.t>1100 then return end
	local p=W.players[r.id]
	if p then
		if not p.paused then return s end
	elseif r.spawn:byte(2)==0 and r.spawn:byte(1)==26 and r.spawn:byte(6)==1 then
		return s
	end
end

local function contact(W,valid,t,call,pp,jump)
	local best,score
	local x,y,z=mem.pos(pp)
	if not x then return end
	local angle=mem.f32(pp+mem.P_ROT)
	local fx,fy=-math.sin(angle),math.cos(angle)
	for _,r in pairs(W.ents) do
		local s=alive(r,W,valid,t)
		if s and s.area==mem.u8(pp+mem.E_AREA) and s.pin~=W.myId() then
			local a,b,c=mem.pos(r.ptr)
			if a and math.abs(x-a)<=1.3 and math.abs(y-b)<=1.3 and z-c<=(jump and 3 or 1.3) and c-z<=1.3 then
				local dist=(x-a)^2+(y-b)^2+(z-c)^2
				-- The native test checks the attacker's view as well as range.
				if (not score or dist<score) and (jump or fx*(a-x)+fy*(b-y)>-0.1)
					and yes(call('isLineOfSightClear',x,y,z+0.4,a,b,c+0.4,true,true,false,true,false)) then
					best,score=r,dist
				end
			end
		end
	end
	return best
end

local function release(r)
	r.pin,r.vaTarget,r.vaUntil,r.vaHit,r.vaHp=nil,nil,nil,nil,nil
end

local function strike(r,dst,model,call,send)
	if dst.copy then send(dst.id,r.id,0,1,3,2); return end
	local kind=model==tank and 2 or model==hunter and 3 or model==charger and 4 or 5
	V.react(dst,r,kind,call)
	call('damageChar',dst.handle,kind==3 and (r.vaHit and 280 or 50) or 999,kind~=3)
end

function V.stop(r)
	if not r then return end
	if r.vaTarget then release(r) end
	r.vaAir,r.vaLanding,r.vaSent,r.vaNext=nil,nil,nil,nil
	r.vaPending,r.vaDeadline=nil,nil
end

local function leap(W,pr,valid,call,send,now,t,base,pp,r)
	local airborne=mem.i32(base+0xd900)==1
	-- HTR_JMP clears HUNTER_IN_AIR at 1.5 m, before the next
	-- collision step. Only a genuine leap opens the landing window.
	if airborne then r.vaLanding=now+240
	elseif now>(r.vaLanding or 0) then r.vaAir=nil end
	local hp=mem.f32(pp+mem.P_HEALTH)
	if r.vaTarget then
		local dst=r.vaTarget
		local last=alive(dst,W,valid,t)
		if not last or last.pin==r.id or hp<r.vaHp or not pr.pinClose(pp,dst.ptr,1.65) then
			release(r)
			return
		end
	elseif r.vaPending or now<=(r.vaLanding or 0) and not r.vaAir then
		-- A collision high on the target can finish the script's airborne
		-- phase before the two actors are on the same level. Keep only the
		-- target seen in flight. One downward impulse, then normal gravity.
		if not r.vaPending then
			if yes(call('isCharPlayingAnim',PLAYER_PED,'hunter_attack')) then return end
			local dst=contact(W,valid,t,call,pp,true)
			if not dst then return end
			r.vaPending,r.vaDeadline,r.vaAir=dst,now+520,true
			call('setCharVelocity',PLAYER_PED,0,0,-8)
		end
		local dst=r.vaPending
		local last=alive(dst,W,valid,t)
		if not last or last.pin==r.id or now>r.vaDeadline or yes(call('isCharInWater',PLAYER_PED)) then
			r.vaPending=nil
			return
		end
		if not pr.pinClose(pp,dst.ptr,1.5) then return end
		r.vaTarget,r.vaHp,r.vaPending=dst,hp,nil
		if W.players[dst.id] then r.pin=dst end
	end
	if not r.vaTarget then return end
	if not r.vaUntil or now>=r.vaUntil then
		call('taskPlayAnim',PLAYER_PED,'hunter_attack','PED',4,true,false,false,false,540)
		r.vaUntil=now+380
	end
	if not r.pin and (not r.vaHit or now>=r.vaHit) then
		strike(r,r.vaTarget,hunter,call,send)
		r.vaHit=now+455
	end
end

function V.frame(W,pr,valid,call,send,now)
	local pp=mem.playerPed()
	local r=W.byPtr[pp]
	if not r or not r.mine or r.key~=0 or not r.id then return end
	local base=mem.scmBase()
	if not mem.infected(base) or mem.pedInCar(pp)~=0 or mem.f32(pp+mem.P_HEALTH)<=0
		or mem.i32(base+0xc490)~=0 or mem.i32(base+0xd908)~=0 then
		V.stop(r)
		return
	end
	local model=mem.model(pp)
	local t=W.serverNow()
	if model==hunter then return leap(W,pr,valid,call,send,now,t,base,pp,r) end
	if r.vaTarget or r.vaPending then V.stop(r) end
	if model~=tank and model~=witch and model~=charger then return end
	pr.initNamedAnims()
	local swing
	for _,a in ipairs(mem.anims(pp,V.scratch)) do
		local i=pr.namedByHash[a.hash]
		-- INFAFIX changes FightA into FightA_M during a single punch.
		if i and ((i>=12 and i<=17) or (i>=32 and i<=36)) and a.blend>0.04 and a.delta>=0 then
			swing=a
			break
		end
	end
	if not swing then r.vaSent=nil; return end
	if r.vaSent or now<(r.vaNext or 0) then return end
	local dst=contact(W,valid,t,call,pp,false)
	if dst then
		strike(r,dst,model,call,send)
		r.vaSent,r.vaNext,dst.vaBlock=true,now+400,now+650
	end
end

-- Only the victim's game may change the fighter's physical state.
function V.react(dst,src,action,call)
	if action==3 then
		call('taskPlayAnim',dst.handle,'FLOOR_hit','PED',4,true,true,true,false,550)
	elseif action==2 or action==4 then
		local x,y,z=mem.pos(dst.ptr)
		local a,b=mem.pos(src.ptr)
		if not x or not a then return end
		local d=math.max(0.01,math.sqrt((x-a)^2+(y-b)^2))
		local speed=action==2 and 20 or 5
		local lift=action==2 and 30 or 12
		if not yes(call('isLineOfSightClear',x,y,z,x,y,z+12,true,false,false,true,false)) then lift=3 end
		call('taskFallAndGetUp',dst.handle,false,100)
		call('setCharVelocity',dst.handle,(x-a)*speed/d,(y-b)*speed/d,lift)
	end
end

V.scratch={}
return V
