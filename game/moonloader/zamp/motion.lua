-- Sender time is already in server milliseconds. Measure the complete path
-- for each owner separately, including queueing before the server's next tick.
local P = require 'zamp.proto'
local M = {extrap = 120}
local peers = {}

function M.reset()
	peers = {}
end

function M.forget(id)
	peers[id] = nil
end

function M.clear(r, bridge, passenger)
	r.dt, r.jitter, r.poseAt, r.poseTime, r.lastArrival = nil, nil, nil, nil, nil
	-- A long silence invalidates velocities, not the pose still on screen.
	if bridge and r.track then
		local t=r.track
		t.recovering,t.road=true,nil
		-- An unordered SYNC can arrive just before the resume snapshot.
		t.waitRoad=passenger and t.at and t.at+230 or nil
	else
		r.track=nil
	end
end

-- Map a 32-bit wire clock to the nearest point on a continuous timeline.
function M.unwrap(t, now)
	return t + math.floor((now - t + 2147483648) / 4294967296) * 4294967296
end

function M.arrival(r, d, previous, now)
	r.lastArrival = now
	local dt = previous and d.t - previous.t
	if dt and dt >= 12 and dt <= 350 then
		local period = r.dt or math.min(dt, 75)
		r.jitter = (r.jitter or 0) * 0.85 + math.abs(dt - period) * 0.15
		-- One lost packet should not double the estimated send interval.
		r.dt = period + (dt - period) * (dt > period and 0.10 or 0.22)
	end
	local age = now - d.t
	if not r.owner or age < -50 or age > 650 then return end
	local p = peers[r.owner]
	if not p or now - p.at > 2000 then
		p = {lag = math.max(0,age), at = now}
		peers[r.owner] = p
	end
	-- Many records share the same packet. Decay the envelope by elapsed
	-- time, not by actor count, and ignore retransmits of stationary state.
	if p.stamp and d.t <= p.stamp then return end
	p.lag = math.max(age, p.lag - math.max(0, now - p.at) * 0.042)
	p.at, p.stamp = now, d.t
end

function M.time(r, now, ping)
	local p = peers[r.owner]
	local lag = p and now - p.at < 1800 and p.lag or math.min(140,ping * 0.5)
	local step = math.min(r.dt or 40, 105)
	local jitter = math.min(r.jitter or 0, 65)
	local delay = math.max(64, math.min(365, lag + step * 1.15 + jitter * 0.85 + 9))
	local t = now - delay
	if r.poseAt then
		local dt = now - r.poseAt
		if dt > -250 and dt < 500 then
			-- A target delay change can slow down playback, never rewind it.
			local tick = math.max(0, dt)
			t = math.max(r.poseTime + tick * 0.82, math.min(r.poseTime + tick * 1.10, t))
		else
			r.track = nil
		end
	end
	r.poseAt, r.poseTime = now, t
	return t
end

function M.sample(ss, t)
	local n = #ss
	if n == 0 then return nil end
	local last = ss[n]
	if n == 1 or t <= ss[1].t then return ss[1], ss[1], 0, 0 end
	if t >= last.t then
		return last, last, 0, math.min(t - last.t, M.extrap)
	end
	for i = n - 1, 1, -1 do
		local a = ss[i]
		if a.t <= t then
			local b = ss[i + 1]
			if a.area ~= b.area or a.to ~= b.to or a.car ~= b.car then
				return a,a,0,0
			end
			-- A stalled copy has already coasted up to the prediction
			-- limit. Keep that pose until the first new frame is due.
			if b.t-a.t>650 then return a,a,0,math.min(t-a.t,M.extrap) end
			return a,b,(t-a.t)/(b.t-a.t),0
		end
	end
	return ss[1],ss[1],0,0
end

function M.advance(over)
	return over * (1 - over / (2 * M.extrap)) / 20
end

local function distance2(a,b)
	return (a.x-b.x)^2+(a.y-b.y)^2+(a.z-b.z)^2
end

-- A driver keeps the recent bends locally too. Send the extra data only
-- across an acknowledgement gap and the first few frames on reconnection.
function M.recordDrive(r,net,now,blob,x,y,z)
	local d=r.drive
	local area=blob:byte(48)
	if not d or area~=d.area or now-d.at>1800 then
		d={area=area}
		r.drive=d
	end
	d.at=now
	local step=d.x and ((d.x-x)^2+(d.y-y)^2+(d.z-z)^2)
	if not step or step>=9 then
		if step and (step>144 or math.abs(d.z-z)>6) then
			d={area=area,at=now}
			r.drive=d
		end
		if #d>=24 then table.remove(d,1) end
		d[#d+1]=blob:sub(1,24)
		d.x,d.y,d.z=x,y,z
	end
	if #d>=3 and ((net.ackAt and now-net.ackAt>1300) or now<(net.rideRecoverUntil or 0)) then
		return d
	end
end

-- Only a returning passenger receives these points. Use a known section
-- of the driver's route, never a straight chord through a turn or hill.
function M.rideRoute(r,rd)
	local t=r.track
	if not t or not t.waitRoad or rd:left()<1 then return end
	local n=rd:u8()
	if n<3 or n>24 or rd:left()~=n*24 then return end
	local road,from,nearest={},0,25
	for i=1,n do
		local p={x=rd:f32(),y=rd:f32(),z=rd:f32()}
		if not (math.abs(p.x)<30000 and math.abs(p.y)<30000 and math.abs(p.z)<30000) then return end
		p.rx,p.ry,p.rz=rd:i16()/32767,rd:i16()/32767,rd:i16()/32767
		p.fx,p.fy,p.fz=rd:i16()/32767,rd:i16()/32767,rd:i16()/32767
		if i>1 and distance2(p,road[i-1])>145 then return end
		local d=distance2(t,p)
		if d<=nearest then from,nearest=i,d end
		road[i]=p
	end
	local last=r.samples[#r.samples]
	if rd.bad or not last or t.area~=last.area or from==0 or from>=n or distance2(road[n],last)>144 then return end
	local start=road[from]
	start.x,start.y,start.z=t.x,t.y,t.z
	road.next,road.untilAt=from+1,t.at+2200
	t.road,t.waitRoad=road,nil
end

local function followRoad(t,last,now,dt)
	local road=t.road
	if not road then
		if now<t.waitRoad then t.at=now;return t.x,t.y,t.z end
		t.waitRoad=nil
		return
	end
	local d=distance2(road[#road],last)
	if now>road.untilAt or d>144 then t.road=nil;return end
	if d>=9 then road[#road+1]=last end
	local step=math.min(dt,60)*0.046
	while road.next<=#road do
		local i=road.next
		local a,b=road[i-1],road[i]
		local left=math.sqrt(distance2(t,b))
		if left>step then
			local f=step/left
			t.x,t.y,t.z=t.x+(b.x-t.x)*f,t.y+(b.y-t.y)*f,t.z+(b.z-t.z)*f
			t.at=now
			local k=1-(left-step)/math.max(0.001,math.sqrt(distance2(a,b)))
			return t.x,t.y,t.z,a,b,math.max(0,k)
		end
		step=step-left
		t.x,t.y,t.z=b.x,b.y,b.z
		road.next=i+1
	end
	t.road=nil
	t.at=now
	return t.x,t.y,t.z
end

-- The former host may have flown for several seconds while disconnected.
-- Catch up from the pose it was actually displaying. This is limited to
-- a continuing, piloted A_HUNT flight and never used for a ground vehicle.
function M.rejoinFlight(r,now,replaceWreck)
	local start = r.samples and r.samples[#r.samples]
	if start and (start.hp>250 or replaceWreck) and r.model==425 then
		local t = r.track and r.track.x and r.track or start
		r.airPath={start=start,x=t.x,y=t.y,z=t.z,owner=r.owner,at=now,untilAt=now+3500}
	end
end

local function followFlight(r,t,b,x,y,z,now)
	local path=r.airPath
	local dt=now-path.at
	local start=path.start
	if r.owner~=path.owner or start.area~=b.area or b.hp<=250 or dt< -80 or dt>300 or now>path.untilAt then
		r.airPath=nil
		return
	end
	dt=math.max(dt,0)
	path.at=now
	if b.t<=start.t then
		t.x,t.y,t.z,t.area,t.at=path.x,path.y,path.z,b.area,now
		return t.x,t.y,t.z,start,start,1
	end
	local dx,dy,dz=x-path.x,y-path.y,z-path.z
	local remaining=math.sqrt(dx*dx+dy*dy+dz*dz)
	if remaining>350 or remaining<0.01 then r.airPath=nil;return end
	path.initial=path.initial or remaining
	local speed=math.max(44,math.min(125,path.initial*0.78))
	local f=math.min(1,math.min(65,dt)*speed/1000/remaining)
	path.x,path.y,path.z=path.x+dx*f,path.y+dy*f,path.z+dz*f
	path.progress=(path.progress or 0)*(1-f)+f
	if f>=1 then r.airPath=nil end
	t.x,t.y,t.z,t.area,t.at=path.x,path.y,path.z,b.area,now
	return t.x,t.y,t.z,start,b,path.progress
end

-- Keep the physical transform used for hits and the displayed transform on
-- one trajectory. Pay off prediction errors over several frames rather than
-- snapping to the first position after a gap. Never smooth a real teleport,
-- an attachment/seat change or a special infected's scripted leap.
function M.position(r,a,b,k,over)
	local dx,dy,dz = b.x-a.x,b.y-a.y,b.z-a.z
	local now = r.poseAt
	if not now or dx*dx+dy*dy+dz*dz > 1600 then
		r.track = nil
		return b.x,b.y,b.z
	end
	local x,y,z = a.x+dx*k,a.y+dy*k,a.z+dz*k
	if over>0 and b.vx then
		local f=M.advance(over)
		x,y,z = x+b.vx*f,y+b.vy*f,z+b.vz*f
	end
	local t = r.track
	if not t then t={}; r.track=t end
	local dt = t.at and now-t.at
	local recovering = t.recovering or (t.sample and b.t-t.sample>350)
	t.sample=b.t
	if r.airPath then
		local u,v,w,ra,rb,f=followFlight(r,t,b,x,y,z,now)
		if u then return u,v,w,ra,rb,f end
	end
	if t.waitRoad or t.road then
		if dt and dt>=0 and dt<=200 and t.area==b.area and not b.dead and (b.hp or 0)>0 then
			local u,v,w,ra,rb,f=followRoad(t,b,now,dt)
			if u then return u,v,w,ra,rb,f end
		end
		t.waitRoad,t.road=nil,nil
	end
	t.recovering = nil
	if dt and dt>=0 and dt<=200 and t.area==b.area and not b.jetpack and not b.pin then
		local ex,ey,ez=x-t.x,y-t.y,z-t.z
		local dd=ex*ex+ey*ey+ez*ez
		local ped = r.kind==P.PED
		local v = math.max((a.vx or 0)^2+(a.vy or 0)^2+(a.vz or 0)^2,
			(b.vx or 0)^2+(b.vy or 0)^2+(b.vz or 0)^2)
		local speed = math.sqrt(v)*50
		local leap = ped and r.spawn and (r.spawn:byte(5) or 0)>0 and
			(b.t>a.t and (dx*dx+dy*dy+dz*dz) > ((b.t-a.t)*0.016)^2 or speed>14)
		local limit = recovering and (ped and 100 or 900) or (ped and 36 or 400)
		if not leap and dd>0 and dd<limit then
			local dist=math.sqrt(dd)
			local top=math.max(ped and 2.2 or 3.5,speed*1.12+0.65)
			-- Some animation-driven actors have zero physical velocity.
			if b.t>a.t then
				top=math.max(top,math.min(ped and 8.0 or 60,
					math.sqrt(dx*dx+dy*dy+dz*dz)*1050/(b.t-a.t)))
			end
			local correction=math.min(dist*5.5,ped and 8 or 28)
			local maxStep=dt*0.001*(top+correction)
			if dist>maxStep then
				t.recovering=recovering
				local f=maxStep/dist
				x,y,z=t.x+ex*f,t.y+ey*f,t.z+ez*f
			end
		end
	end
	t.at,t.area,t.x,t.y,t.z=now,b.area,x,y,z
	return x,y,z
end

return M
