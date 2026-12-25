-- Shared projectile and ground effect state. Each throw has one native
-- projectile per machine, even if a position arrives before its launch.
local ffi = require 'ffi'
local bit = require 'bit'
local P = require 'zamp.proto'
local rides = require 'zamp.rides'
local motion = require 'zamp.motion'
local mem = require 'zamp.mem'
local E = {}
local world,net,clock,proj
local seq = 0
local launched, received, blasts, echoes
local burning, mirrors, fireFrames, emitters, fireAt, reportAt, announceUntil, lastFrame
local timeBase = 4294967296
local engineTime = 0xB7CB84

-- ZA's limit adjuster can relocate the explosion array. Ask the game for
-- the live position each time. The position is the second field of CExplosion.
local explosionPos = ffi.cast('uintptr_t (__cdecl*)(uint8_t)',0x736940)
local function now32() return math.floor(world.serverNow()) % timeBase end
local function d2(a,x,y,z) return (a.x-x)^2+(a.y-y)^2+(a.z-z)^2 end
local function distance2(a,x,y,z)
	return (a[1]-x)^2+(a[2]-y)^2+(a[3]-z)^2
end

function E.reset()
	launched,received,blasts,echoes={},{},{},{}
	burning,mirrors,fireFrames,emitters={},{},{},{}
	fireAt,reportAt,announceUntil,lastFrame=0,0,0,nil
end

function E.init(w,n,c,p)
	world,net,clock,proj=w,n,c,p
	E.reset()
end

function E.forget(id)
	fireFrames[id]=nil
	for key,r in pairs(received) do
		if r.from==id then received[key]=nil end
	end
end

local function isGrenade(w) return w==16 or w==132 end
local function isBottle(w) return w==18 or w==134 end
local function guided(w) return isGrenade(w) or isBottle(w) or w==17 or w==133 end

local function sendFlight(r,info,obj,initial)
	local x,y,z=mem.pos(obj)
	if not x then return end
	local vx,vy,vz=mem.vel(obj)
	local w=P.writer(40):u8(initial and P.EV_THROW or P.EV_FLIGHT)
	w:f32(x):f32(y):f32(z):u32(r.actor):u8(r.weapon):f32(vx):f32(vy):f32(vz)
	if r.token then
		local left=bit.tobit(mem.u32(info+12)-mem.u32(engineTime))
		w:u16(r.token):u32(now32()):u16(math.max(0,math.min(65535,left)))
	end
	if initial then net:sendReliable(P.EVENT,w:string()) else net:send(P.EVENT,w:string()) end
end

function E.launch(i,id,weapon,info,obj)
	local now=clock()
	local r={actor=id,weapon=weapon,obj=obj,creator=mem.u32(info+4),start=now,sent=now}
	-- A detonator decides the time of a satchel. No prediction for it.
	if rides.enabled and weapon~=39 then
		seq=seq%65535+1
		r.token=seq
	end
	launched[i]=r
	E.move(i,info,obj,now,true)
end

function E.move(i,info,obj,now,first)
	local r=launched[i]
	if not r then return end
	if r.obj~=obj or not info or r.creator~=mem.u32(info+4) then
		-- The explosion can be reported one game tick after the body went away.
		if now-(r.last or r.start)>650 then launched[i]=nil end
		return
	end
	r.x,r.y,r.z=mem.pos(obj)
	r.last=now
	if first or r.token and now-r.sent>=115 and now-r.start<5500 then
		r.sent=now
		sendFlight(r,info,obj,first)
	end
end

local function current(r)
	if not r.info or mem.u8(r.info+0x10)==0 or mem.u32(r.info+4)~=r.creator then return false end
	if mem.u32(proj.OBJ+r.slot*4)~=r.ptr or mem.u32(r.info+12)~=r.fuse then return false end
	return true
end

local function place(r,x,y,z,vx,vy,vz)
	mem.setPos(r.ptr,x,y,z)
	mem.setVel(r.ptr,vx,vy,vz)
	local last=mem.fp(r.info+0x14)
	last[0],last[1],last[2]=x,y,z
end

local function fuse(r,ms)
	r.fuse=(mem.u32(engineTime)+math.max(1,math.floor(ms)))%timeBase
	mem.w32(r.info+12,r.fuse)
end

function E.receive(from,typ,rd,play)
	local x,y,z,id,weapon=rd:f32(),rd:f32(),rd:f32(),rd:u32(),rd:u8()
	local vx,vy,vz=rd:f32(),rd:f32(),rd:f32()
	local actor=world.ents[id]
	if rd.bad or not actor or actor.owner~=from or not actor.copy or not actor.made
		or not actor.ptr or actor.ptr==0 or not proj.THROWN[weapon] then return end
	if rd:left()==0 then
		if typ==P.EV_THROW then play(actor,weapon,x,y,z,vx,vy,vz) end
		return
	end
	if rd:left()~=8 or not rides.enabled then return end
	local token,t,left=rd:u16(),rd:u32(),rd:u16()
	local now=world.serverNow()
	local at=motion.unwrap(t,now)
	local key=from*65536+token
	local r=received[key]
	if token==0 or now-at>1800 or at>now+450 then return end
	if r and (r.done or r.actor~=id or r.weapon~=weapon or at<=r.at) then return end
	local age=math.max(0,now-at)
	if not r then
		if isGrenade(weapon) and left<=age then return end
		local i,info,obj=play(actor,weapon,x,y,z,vx,vy,vz)
		if not i then return end
		r={from=from,actor=id,weapon=weapon,slot=i,info=info,ptr=obj,
			creator=actor.ptr,fuse=mem.u32(info+12)}
		received[key]=r
	end
	r.at=at
	if not current(r) then return end
	-- GTA's linear velocities are in 1/50 s steps. Limit prediction at a
	-- bounce. The next update uses the real collision on the throwing side.
	local dt=math.min(age,160)*0.05
	local gravity=guided(weapon) and 0.008 or 0
	local dz=vz*dt-gravity*dt*(dt+1)*0.5
	if dz< -0.15 and math.abs(vz)<0.035 then dt,dz=0,0 end
	local tx,ty,tz=x+dt*vx,y+dt*vy,z+dz
	local px,py,pz=mem.pos(r.ptr)
	if px then
		local dist=(tx-px)^2+(ty-py)^2+(tz-pz)^2
		if dist>0.0009 then
			local f=dist<0.25 and 0.48 or 1.0
			place(r,px+(tx-px)*f,py+(ty-py)*f,pz+(tz-pz)*f,vx,vy,vz-gravity*dt)
		end
	end
	if isGrenade(weapon) and left<=2400 then
		local ms=left-age
		if math.abs(ms-bit.tobit(r.fuse-mem.u32(engineTime)))>18 then fuse(r,ms) end
	end
end

function E.impact(from,rd)
	local x,y,z,kind,token,actor,t=rd:f32(),rd:f32(),rd:f32(),rd:u8(),rd:u16(),rd:u32(),rd:u32()
	if rd.bad or token==0 or kind>3 then return end
	local now=world.serverNow()
	local at=motion.unwrap(t,now)
	if now-at>1400 or at>now+450 then return end
	local key=from*65536+token
	local r=received[key]
	if r and (r.done or r.actor~=actor) then return end
	if r then
		-- A live grenade gets its one native detonation. An already finished
		-- body must never create a second damage or sound event.
		if current(r) and isGrenade(r.weapon) then
			place(r,x,y,z,0,0,0)
			fuse(r,1)
		end
	else
		-- The thrower may have been outside the streaming radius at launch.
		r={from=from,actor=actor}
		received[key]=r
		E.explode(x,y,z,kind,true)
	end
	r.done,r.at=true,at
end

local function recent(x,y,z,kind,now)
	for i=#echoes,1,-1 do
		local e=echoes[i]
		if now-e.at>1000 then table.remove(echoes,i)
		elseif e.kind==kind and distance2(e,x,y,z)<4 and now-e.at<450 then return true end
	end
	echoes[#echoes+1]={x,y,z,kind=kind,at=now}
	return false
end

function E.explode(x,y,z,kind,unique)
	if kind>12 or recent(x,y,z,kind,clock()) and not unique then return end
	if type(addExplosion)=='function' then pcall(addExplosion,x,y,z,kind) end
end

function E.publish(x,y,z,kind)
	if recent(x,y,z,kind,clock()) then return end
	local w=P.writer(14):u8(P.EV_EXPLOSION):f32(x):f32(y):f32(z):u8(kind)
	net:sendReliable(P.EVENT,w:string())
end

local function matchThrow(w,kind)
	return (kind==0 and (isGrenade(w) or w==39)) or (kind==1 and isBottle(w))
		or ((kind==2 or kind==3) and (w==19 or w==20 or w==35 or w==36 or w==148 or w==149))
end

local function reportImpact(kind,creator,x,y,z,now)
	local nearest,best=nil,16*16
	for _,r in pairs(launched) do
		if r.x and not r.done and r.creator==creator and matchThrow(r.weapon,kind) and now-r.last<=650 then
			local dist=d2(r,x,y,z)
			if dist<best then best,nearest=dist,r end
		end
	end
	if not nearest then return false end
	nearest.done=true
	if nearest.token then
		local w=P.writer(24):u8(P.EV_IMPACT):f32(x):f32(y):f32(z):u8(kind)
		net:sendReliable(P.EVENT,w:u16(nearest.token):u32(nearest.actor):u32(now32()):string())
	end
	return true
end

function E.blasts(now)
	local pp=mem.playerPed()
	if pp==0 then return end
	local px,py=mem.pos(pp)
	if not px then return end
	for i=0,15 do
		local pos=tonumber(explosionPos(i))
		local e=pos-4
		if e>65535 and mem.u8(e+0x28)>0 then
			local stamp=mem.u32(e+0x20)
			if blasts[i]~=stamp then
				blasts[i]=stamp
				local x,y,z=mem.f32(pos),mem.f32(pos+4),mem.f32(pos+8)
				local creator,kind=mem.u32(e+0x18),mem.i32(e)
				local cr,victim=world.byPtr[creator],world.byPtr[mem.u32(e+0x1C)]
				local ours=creator==pp or cr and cr.mine
				-- The wrecked vehicle and tank firing state are already replayed.
				local wreck=victim and victim.kind==P.VEH and kind>=4 and kind<=7
				if ours and kind>=0 and kind<=12 and (x-px)^2+(y-py)^2<260^2 then
					if kind==1 or wreck then
						announceUntil=now+4500
						emitters[-i-1]={x=x,y=y,z=z,untilAt=now+1200}
					end
					if not wreck and kind~=10 and not reportImpact(kind,creator,x,y,z,now) then
						E.publish(x,y,z,kind)
					end
				end
			end
		else blasts[i]=nil end
	end
end

-- CFireManager. Only unbound ground fires belong to this stream. The
-- projectile owner runs spread once. Other machines replay the same ground
-- points without ever modifying a fire attached to a car, ped or mission.
local fireBase,fireStride=0xB71F80,0x28
local light=ffi.cast('uintptr_t (__thiscall*)(uintptr_t,float,float,float,float,int,uintptr_t,uint32_t,int,int)',0x539F00)
local function ground(f)
	return bit.band(mem.u8(f),3)==1 and mem.u32(f+0x10)==0
end
local function atFire(f)
	return mem.f32(f+4),mem.f32(f+8),mem.f32(f+12)
end
local function sameFire(f,r)
	return ground(f) and d2(r,atFire(f))<0.25
end

local function startSpot(from,x,y,z,now)
	-- A timed engine fire goes out by itself on a lost connection. No
	-- permanent SCM handles or later calls on recycled script references.
	local f=tonumber(light(fireBase,x,y,z,1,0,0,3500,0,0))
	if f>=fireBase and f<fireBase+fireStride*60 and (f-fireBase)%fireStride==0 and ground(f) then
		mirrors[f]={from=from,x=x,y=y,z=z,seen=now,used=now,own=true}
	end
end

function E.oldFire(x,y,z)
	for i=0,59 do
		local f=fireBase+i*fireStride
		if ground(f) and (mem.f32(f+4)-x)^2+(mem.f32(f+8)-y)^2+(mem.f32(f+12)-z)^2<4 then return end
	end
	startSpot(0,x,y,z,clock())
end

function E.ground(from,rd)
	local now=world.serverNow()
	local stamp,n=motion.unwrap(rd:u32(),now),rd:u8()
	local prev=fireFrames[from]
	if rd.bad or n>60 or rd:left()~=13*n or now-stamp>2000 or stamp>now+450 or prev and stamp<=prev.at then return end
	local points={}
	for i=1,n do
		local slot,x,y,z=rd:u8(),rd:f32(),rd:f32(),rd:f32()
		if rd.bad or slot>=60 then return end
		points[slot]={x=x,y=y,z=z}
	end
	fireFrames[from]={points=points,at=stamp,updated=clock()}
end

local function nearOrigin(x,y,z,prev)
	for _,r in pairs(prev) do
		if d2(r,x,y,z)<5.5^2 then return true end
	end
	return false
end

local function scanFire(pp,now,managed)
	local nextFires={}
	-- A burning player can ignite further patches that have no creator.
	-- Keep the recent sources to recognise those children. Never include a
	-- body fire in the ground snapshot. Its parent already carries the effect.
	for k,r in pairs(emitters) do if now>=r.untilAt then emitters[k]=nil end end
	for i=0,59 do
		local f=fireBase+i*fireStride
		if bit.band(mem.u8(f),3)==1 then
			local target=mem.u32(f+0x10)
			local rec=world.byPtr[target]
			if target==pp or rec and rec.mine then
				local x,y,z=atFire(f)
				emitters[i]={x=x,y=y,z=z,untilAt=now+750}
			end
		end
	end
	for i=0,59 do
		local f=fireBase+i*fireStride
		local old=mirrors[f]
		if old and not sameFire(f,old) then mirrors[f]=nil; old=nil end
		if ground(f) then
			local x,y,z=atFire(f)
			local who=mem.u32(f+0x14)
			local r=world.byPtr[who]
			if who==pp or r and r.mine then
				mirrors[f]=nil
				nextFires[i]={x=x,y=y,z=z}
			elseif managed and r and r.copy and r.owner then
				if not old or old.from~=r.owner then
					mirrors[f]={from=r.owner,x=x,y=y,z=z,seen=now}
				end
				-- The next frame from the owner includes any descendants.
				mem.w8(f+0x20,0)
			elseif who==0 and not old and managed and (nearOrigin(x,y,z,burning) or nearOrigin(x,y,z,nextFires) or nearOrigin(x,y,z,emitters)) then
				nextFires[i]={x=x,y=y,z=z}
			end
		end
	end
	return nextFires
end

local function showFrame(from,frame,now,px,py,pz)
	for slot,p in pairs(frame.points) do
		if d2(p,px,py,pz)<170^2 then
			local nearest,dist=nil,0.65^2
			for f,r in pairs(mirrors) do
				if r.from==from and r.used~=now then
					local d=d2(r,p.x,p.y,p.z)
					-- Fresh engine fires can differ by a few centimetres.
					-- An existing mirror belongs to exactly one source slot.
					if d<dist and (not r.own or d<0.03 and (not r.slot or r.slot==slot)) then
						nearest,dist=f,d
					end
				end
			end
			if nearest then
				local r=mirrors[nearest]
				r.seen,r.used,r.slot=now,now,slot
				-- Extend only the timed effect this client created for display.
				if r.own and sameFire(nearest,r) and bit.tobit(mem.u32(nearest+0x18)-mem.u32(engineTime))<2000 then
					mem.w32(nearest+0x18,(mem.u32(engineTime)+3200)%timeBase)
				end
			else
				startSpot(from,p.x,p.y,p.z,now)
			end
		end
	end
end

function E.fires(now)
	if now<fireAt then return end
	fireAt=now+120
	local stamp=world.serverNow()
	for k,r in pairs(received) do
		if stamp-r.at>8000 then received[k]=nil end
	end
	local pp=mem.playerPed()
	if pp==0 then return end
	local px,py,pz=mem.pos(pp)
	if not px then return end
	local prev=burning
	burning=scanFire(pp,now,rides.enabled)
	if not rides.enabled then
		for i,r in pairs(burning) do
			if not prev[i] and d2(r,px,py,pz)<120^2 then
				local w=P.writer(14):u8(P.EV_FIRE):f32(r.x):f32(r.y):f32(r.z):u8(1)
				net:sendReliable(P.EVENT,w:string())
			end
		end
		return
	end
	if next(burning) then announceUntil=now+2100 end
	if now>=reportAt and now<announceUntil then
		local w=P.writer(96):u8(0)
		local n=0
		for i=0,59 do
			local r=burning[i]
			if r and d2(r,px,py,pz)<165^2 and math.abs(r.z-pz)<110 then
				w:u8(i):f32(r.x):f32(r.y):f32(r.z)
				n=n+1
			end
		end
		w.buf[0]=n
		local data=w:string()
		if not lastFrame or data~=lastFrame.data or now-lastFrame.at>=770 then
			net:send(P.EVENT,P.writer(5+#data):u8(P.EV_GROUND_FIRE):u32(now32()):bytes(data):string())
			lastFrame={data=data,at=now}
			reportAt=now+220
		end
	end
	for from,frame in pairs(fireFrames) do
		if now-frame.updated>2100 then fireFrames[from]=nil
		else showFrame(from,frame,now,px,py,pz) end
	end
	for f,r in pairs(mirrors) do
		local frame=fireFrames[r.from]
		-- Give the native impact time to arrive on a slow client before
		-- removing spots that were generated differently there.
		if r.own and r.from~=0 and r.seen~=now or
			now-r.seen>470 and frame and frame.updated>=r.seen then
			if sameFire(f,r) then proj.extFire(f) end
			mirrors[f]=nil
		end
	end
end

return E
