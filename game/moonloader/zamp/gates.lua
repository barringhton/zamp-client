-- Gates already exist on both machines. Drive that same native collision
-- object, identified by its model and closed position, never a second panel.
local P = require 'zamp.proto'
local mem = require 'zamp.mem'
local rides = require 'zamp.rides'
local motion = require 'zamp.motion'
local G = {}
local world,net,clock
local panels, pending, scanAt
local watched, broken, purgeAt
local fenceModel={[1411]=true,[1412]=true,[1413]=true,[1447]=true,[1468]=true}
local MOVING, OPEN, CLOSED = 0,1,2
-- Handles used by GATES (including the Area 69 pair) and the custom gate
-- threads. Offsets refer to the unmodified ZA 81.9e script global table.
local ranges={{0xbbf4,0xbbf8},{0xc964,0xc9bc},{0xf30c,0xf374},{0xc618,0xc624},{195*4,209*4}}

function G.reset(restart)
	panels,pending,scanAt={},restart and pending or {},0
	watched,broken,purgeAt={},restart and broken or {},0
end

function G.init(w,n,c)
	world,net,clock=w,n,c
	G.reset()
end

local function pose(m)
	return {x=m[12],y=m[13],z=m[14],rx=m[0],ry=m[1],rz=m[2],fx=m[4],fy=m[5],fz=m[6]}
end
local function changed(m,r)
	return (m[12]-r.x)^2+(m[13]-r.y)^2+(m[14]-r.z)^2>0.0004
		or (m[0]-r.rx)^2+(m[1]-r.ry)^2+(m[2]-r.rz)^2>0.00004
		or (m[4]-r.fx)^2+(m[5]-r.fy)^2+(m[6]-r.fz)^2>0.00004
end

function G.refresh(now)
	if now<scanAt then return end
	local base=mem.scmBase()
	if not base or base==0 then return end
	scanAt=now+(#pending>0 and 100 or 350)
	for ptr,r in pairs(panels) do
		if mem.fromHandle(mem.OBJ_POOL,mem.OBJ_SIZE,r.handle)~=ptr or mem.model(ptr)~=r.model then panels[ptr]=nil end
	end
	for _,span in ipairs(ranges) do
		for off=span[1],span[2],4 do
			local h=mem.i32(base+off)
			local ptr=h>0 and mem.fromHandle(mem.OBJ_POOL,mem.OBJ_SIZE,h)
			if ptr and not panels[ptr] and mem.u8(ptr+0x13c)==2 then
				local m=mem.matrix(ptr)
				if m then
					local origin=pose(m)
					panels[ptr]={ptr=ptr,handle=h,model=mem.model(ptr),home=origin,last=origin,next=0}
				end
			end
		end
	end
end

function G.native(ptr)
	return panels[ptr]~=nil
end

-- Level objects have unrelated pool handles on different machines. Match the
-- actual installed panel (including height), never a neighbouring fence or
-- one of the script-created gates. A pool unload is not an impact.
local function fenceKey(model,x,y,z)
	return ('%d:%.2f:%.2f:%.2f'):format(model,x,y,z)
end

function G.receiveFence(from,rd)
	if from~=0 or rd:left()~=14 then return end
	local x,y,z,model=rd:f32(),rd:f32(),rd:f32(),rd:u16()
	if rd.bad or not fenceModel[model] then return end
	broken[fenceKey(model,x,y,z)]={x=x,y=y}
end

function G.inspectFence(ptr,h,now)
	local model=mem.model(ptr)
	if not fenceModel[model] or mem.u8(ptr+mem.E_AREA)~=0 then return end
	local pp=mem.playerPed()
	if pp==0 then return end
	local x,y,z=mem.pos(ptr)
	local px,py,pz=mem.pos(pp)
	local distance=(px-x)^2+(py-y)^2
	if distance>110^2 then return end
	local r=watched[h]
	if not r or r.model~=model or r.x~=x or r.y~=y or r.z~=z then
		r={key=fenceKey(model,x,y,z),model=model,x=x,y=y,z=z}
		watched[h]=r
	end
	r.seen=now
	local intact=mem.f32(ptr+0x154)>0 and bit.band(mem.u32(ptr+0x140),0x400)==0
	if broken[r.key] then
		if intact and now>=(r.retry or 0) and mem.u32(ptr+0x18)~=0 then
			-- 0723 creates the same falling fragment and removes the collision.
			r.retry=now+1000
			pcall(breakObject,h,1500.0)
			-- 0723 tears the model down but leaves the old HP on some builds.
			if mem.fromHandle(mem.OBJ_POOL,mem.OBJ_SIZE,h)==ptr and bit.band(mem.u32(ptr+0x140),0x400)~=0 then
				pcall(setObjectHealth,h,0)
			end
		end
	elseif not intact and r.intact and distance<12^2 and math.abs(pz-z)<6 and rides.enabled then
		local car=mem.pedInCar(pp)
		if car~=0 and mem.u32(car+mem.V_DRIVER)==pp then
			local w=P.writer(19):u8(P.EV_FENCE):f32(x):f32(y):f32(z):u16(model)
			net:sendReliable(P.EVENT,w:u32(math.floor(world.serverNow())%4294967296):string())
		end
	end
	r.intact=intact
end

local function match(model,hx,hy,hz)
	for _,r in pairs(panels) do
		local h=r.home
		if r.model==model and (h.x-hx)^2+(h.y-hy)^2+(h.z-hz)^2<0.24 then return r end
	end
end

local function axis(v)
	return math.floor(math.max(-1,math.min(1,v))*32767+0.5)
end

local function send(r,m,mark,now)
	local h,s=r.home,pose(m)
	local w=P.writer(56):u8(P.EV_GATE):f32(s.x):f32(s.y):f32(s.z):u16(r.model)
	w:f32(h.x):f32(h.y):f32(h.z):f32(s.x):f32(s.y):f32(s.z)
	if rides.enabled then
		w:u32(math.floor(world.serverNow())%4294967296):u8(mark)
		w:i16(axis(s.rx)):i16(axis(s.ry)):i16(axis(s.rz)):i16(axis(s.fx)):i16(axis(s.fy)):i16(axis(s.fz))
	end
	if mark==MOVING then net:send(P.EVENT,w:string()) else net:sendReliable(P.EVENT,w:string()) end
	r.last,r.sent,r.localPhase=s,now,mark
end

local function accept(r,d,from,now)
	if r.newest and d.t<=r.newest then return end
	r.newest=d.t
	if d.mark==CLOSED or not d.rx then
		local h=r.home
		d.rx,d.ry,d.rz,d.fx,d.fy,d.fz=h.rx,h.ry,h.rz,h.fx,h.fy,h.fz
		if d.mark==CLOSED then d.x,d.y,d.z=h.x,h.y,h.z end
	end
	if not r.samples or r.owner~=from then
		r.samples,r.owner={},from
		motion.clear(r)
	end
	local ss=r.samples
	local old=ss[#ss]
	motion.arrival(r,d,old,now)
	if old and d.mark==CLOSED and (old.mark==OPEN or d.t-old.t>750) then
		-- An abandoned open gate receives one return-to-home notification.
		-- Animate the close locally, including the panels that rotate.
		local dt=math.min(1800,math.max(350,math.sqrt((old.x-d.x)^2+(old.y-d.y)^2+(old.z-d.z)^2)*300))
		old.t=now-200
		d.t=old.t+dt
		r.closing=true
	elseif r.closing then
		r.samples={}
		ss=r.samples
		r.closing=nil
	end
	ss[#ss+1]=d
	if #ss>16 then table.remove(ss,1) end
	r.localPhase,r.remoteAt=nil,clock()
end

function G.receive(from,rd)
	rd:f32();rd:f32();rd:f32()
	local model,hx,hy,hz=rd:u16(),rd:f32(),rd:f32(),rd:f32()
	local now=world.serverNow()
	local d={x=rd:f32(),y=rd:f32(),z=rd:f32(),t=now,mark=MOVING}
	if rd:left()>0 then
		if rd:left()~=17 then return end
		d.t,d.mark=motion.unwrap(rd:u32(),now),rd:u8()
		d.rx,d.ry,d.rz=rd:i16()/32767,rd:i16()/32767,rd:i16()/32767
		d.fx,d.fy,d.fz=rd:i16()/32767,rd:i16()/32767,rd:i16()/32767
	end
	if rd.bad or d.mark>CLOSED then return end
	local r=match(model,hx,hy,hz)
	if r then accept(r,d,from,now)
	else
		-- Only retain the newest pose while waiting for the map script.
		for i,item in ipairs(pending) do
			if item[1]==model and item[2]==hx and item[3]==hy and item[4]==hz then
				if d.t>item[6].t then item[5],item[6],item[7]=from,d,clock()+45000 end
				return
			end
		end
		if #pending==0 then scanAt=0 end
		if #pending<80 then pending[#pending+1]={model,hx,hy,hz,from,d,clock()+45000} end
	end
end

local function render(r,m,t,ping,now)
	local ss=r.samples
	local finish=ss[#ss]
	local at=motion.time(r,t,ping)
	local a,b,k
	if r.closing and #ss>1 then
		a,b=ss[#ss-1],finish
		k=math.max(0,math.min(1,(at-a.t)/(b.t-a.t)))
	else
		a,b,k=motion.sample(ss,at)
	end
	local x,y,z=a.x+(b.x-a.x)*k,a.y+(b.y-a.y)*k,a.z+(b.z-a.z)*k
	local ptr=r.ptr
	local moved=(x-m[12])^2+(y-m[13])^2+(z-m[14])^2
	if moved>0.000001 or a~=b or changed(m,b) then
		if moved>0.000001 and type(setObjectCoordinates)=='function' then
			pcall(setObjectCoordinates,r.handle,x,y,z)
		end
		mem.setPos(ptr,x,y,z)
		mem.setInterpBasis(ptr,a,b,k)
		mem.syncRW(ptr)
	end
	if finish.mark==CLOSED and at>=finish.t or now-r.remoteAt>7500 then
		r.samples,r.owner,r.closing=nil,nil,nil
		r.last=pose(mem.matrix(ptr) or m)
		r.next=now+100
	end
end

function G.tick(now,ping,loading)
	if loading and #pending==0 then return end
	G.refresh(now)
	local t=world.serverNow()
	for i=#pending,1,-1 do
		local item=pending[i]
		local r=match(item[1],item[2],item[3],item[4])
		if r then accept(r,item[6],item[5],t) end
		if r or now>item[7] then table.remove(pending,i) end
	end
	if loading then
		for ptr,r in pairs(panels) do
			if r.samples and mem.fromHandle(mem.OBJ_POOL,mem.OBJ_SIZE,r.handle)==ptr and mem.model(ptr)==r.model then
				local m=mem.matrix(ptr)
				if m then render(r,m,t,ping,now) end
			end
		end
		return
	end
	local pp=mem.playerPed()
	if pp==0 then return end
	local x,y=mem.pos(pp)
	if not x then return end
	if now>=purgeAt then
		purgeAt=now+1000
		for h,r in pairs(watched) do if now-r.seen>1500 then watched[h]=nil end end
		for k,r in pairs(broken) do
			if (x-r.x)^2+(y-r.y)^2>190^2 then broken[k]=nil end
		end
	end
	for ptr,r in pairs(panels) do
		if (r.samples or now>=r.next) and mem.fromHandle(mem.OBJ_POOL,mem.OBJ_SIZE,r.handle)==ptr then
			local m=mem.matrix(ptr)
			if m and r.samples then
				render(r,m,t,ping,now)
			elseif m then
				local dist=(x-r.home.x)^2+(y-r.home.y)^2
				r.next=now+(dist>140^2 and 350 or 62)
				if dist<=140^2 then
					if changed(m,r.last) then
						send(r,m,MOVING,now)
					elseif r.localPhase==MOVING and now-r.sent>140 then
						send(r,m,changed(m,r.home) and OPEN or CLOSED,now)
					elseif r.localPhase==OPEN and now-r.sent>=1650 and rides.enabled then
						send(r,m,OPEN,now)
					end
				end
			end
		end
	end
end

return G
