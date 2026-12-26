-- Sender time is already in server milliseconds. Measure the complete path
-- for each owner separately, including queueing before the server's next tick.
local P = require 'zamp.proto'
local M = {extrap = 120}
local peers = {}
local early,earlyCount={},0
local lastFrame,frameTime,period

function M.reset()
	peers = {}
	early,earlyCount={},0
	lastFrame,frameTime,period=nil,nil,nil
end

-- A busy frame can spend nearly a whole tick streaming models before
-- it gets to the crowd. Use one bounded, gently corrected clock per
-- simulation frame. Both the collision pose and the visible pose use it.
function M.crowdClock(now)
	local dt=lastFrame and now-lastFrame
	lastFrame=now
	if not dt or dt<0 or dt>180 then
		frameTime,period=now,nil
	elseif dt>0 then
		local step=math.min(150,dt)
		period=period and period+(step-period)*0.20 or step
		local gap=now-frameTime
		-- Slow down a single hitch, but keep up with a sustained low
		-- frame rate. A fixed per-frame cap would fall behind at 15 fps.
		local advance=math.min(period+(gap-period)*0.34,math.max(65,period*1.1))
		frameTime=frameTime+math.max(0,gap-65,math.min(advance,gap+8))
	end
	return frameTime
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

-- A newer unordered movement packet may overtake the reliable creation
-- message. Keep only the newest candidate and never create anything from it.
function M.beforeSpawn(id,t,blob,now,previous)
	if id<P.FIRST_WORLD_ID or #blob<57 or #blob>65 or #blob~=57+blob:byte(53) then return end
	local at=M.unwrap(t,now)
	if at<now-900 or at>now+90 then return end
	local rec=early[id]
	if rec and rec.t>=at then return end
	if not rec then
		if earlyCount>=128 then
			local first,oldest
			for key,v in pairs(early) do
				if not oldest or v.t<oldest then first,oldest=key,v.t end
			end
			if at<=oldest then return end
			early[first]=nil
		else
			earlyCount=earlyCount+1
		end
	end
	early[id]={t=at,blob=blob,owner=previous and previous.owner,model=previous and previous.model}
end

function M.afterSpawn(r,now)
	local s=early[r.id]
	if not s then return end
	early[r.id]=nil
	earlyCount=earlyCount-1
	if s.owner and (s.owner~=r.owner or s.model~=r.model) then return end
	local prev=r.samples[#r.samples]
	if prev and s.t>prev.t and s.t>=now-900 and r.kind==P.PED and
		r.spawn:byte(1)==23 and r.spawn:byte(5)==0 then return s end
end

-- A DEL followed by another NEW for the same runner can overtake SYNC
-- after a stream boundary or a teleport. Delete the handle immediately,
-- but let a fresher movement sample survive the short round trip.
function M.leaveStream(r,now)
	local s=r.samples and r.samples[#r.samples]
	if s and r.ordinary and r.lastMovement then
		M.beforeSpawn(r.id,s.t,r.lastMovement,now,r)
	end
end

-- Never display a runner at an old creation point while a retransmission
-- catches up. Wait only for a very stale running pose, for at most a few
-- ticks. Idle actors and the normal arrival path have no extra delay.
function M.readyPed(r,now)
	local s=r.samples[#r.samples]
	if r.spawn and r.spawn:byte(1)==23 and r.spawn:byte(5)==0 and
		now-s.t>480 and not s.dead and s.a and s.a.group==-2 and s.a.id>=23 and s.a.id<=25 then
		r.waitRun=r.waitRun or now+180
		if now<r.waitRun then return false end
	end
	r.waitRun=nil
	return true
end

-- A receiver returning to a crowded area can get a retransmitted NEW
-- and several fresh SYNCs in one frame. The old spawn point was never
-- displayed. Do not travel from it after creating the ped at its live
-- position. Preserve the contiguous tail for normal interpolation.
function M.startPed(r)
	r.ordinary=r.spawn and r.spawn:byte(1)==23 and r.spawn:byte(5)==0
	if not r.ordinary then return end
	local ss=r.samples
	local n=#ss
	local first=n
	while first>1 and ss[first].t-ss[first-1].t<=180 and ss[n].t-ss[first-1].t<=240 do
		first=first-1
	end
	for _=2,first do table.remove(ss,1) end
	r.poseAt,r.poseTime,r.track=nil,nil,nil
end

-- RUN can be driven by the animation, with little to no physical velocity.
-- Only shorten the queue after three consistent snapshots of an ordinary
-- infected. Never predict a melee swing, a leap or a turn from an old run.
local function running(r,d,b,dt)
	if not r.ordinary or not b or dt<14 or dt>210 or d.area~=b.area then return end
	if d.dead or d.hp<=0 or d.car~=0 or d.pin or d.onFire then return end
	-- The stock ambient partial 0:160 remains on most ZA runners.
	if d.b and not (d.b.group==0 and d.b.id==160) then return end
	if not d.a or d.a.group~=-2 or d.a.id<23 or d.a.id>25 or d.a.held then return end
	local x,y=(d.x-b.x)*20/dt,(d.y-b.y)*20/dt
	local v=x*x+y*y
	if v<0.0036 or v>0.0729 or math.abs(d.z-b.z)>dt*0.0035 then return end
	-- The relay can measure a stride even if this client missed several
	-- frames. Only trust a velocity that agrees with actual travel. This
	-- also works with a relay that just forwards GTA's instantaneous speed.
	if (d.vx-x)^2+(d.vy-y)^2<v*0.15 then
		x,y=x*0.4+d.vx*0.6,y*0.4+d.vy*0.6
	end
	d.runX,d.runY=x,y
	if b.runX and (x-b.runX)^2+(y-b.runY)^2<v*0.25 then
		d.straight=math.min(4,(b.straight or 0)+1)
		-- An animation step oscillates slightly within each stride. Use a
		-- short weighted history instead of extending one noisy footfall.
		local k=dt/(dt+65)
		d.runX,d.runY=x*k+b.runX*(1-k),y*k+b.runY*(1-k)
	end
end

function M.arrival(r, d, previous, now)
	r.lastArrival = now
	local dt = previous and d.t - previous.t
	if r.kind==P.PED then
		r.ordinary=r.spawn and r.spawn:byte(1)==23 and (r.spawn:byte(5) or 0)==0
		running(r,d,previous,dt)
	end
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
		p = {lag = math.max(0,age), spread=5, at = now}
		peers[r.owner] = p
	end
	-- One clock sample per owner frame. A single delayed packet used to
	-- keep the entire crowd near the worst delay for several seconds.
	if p.stamp and d.t <= p.stamp then return end
	local err=math.max(0,age)-p.lag
	p.lag=p.lag+math.max(-150,math.min(150,err))*0.14
	p.spread=p.spread+(math.min(140,math.abs(err))-p.spread)*0.12
	p.at, p.stamp = now, d.t
end

function M.time(r, now, ping)
	if r.ordinary and r.poseAt and now<r.poseAt and r.poseAt-now<250 then now=r.poseAt end
	local p = peers[r.owner]
	local lag = p and now - p.at < 1800 and p.lag or math.min(140,ping * 0.5)
	local step = math.min(r.dt or 40, 105)
	local jitter = math.min(r.jitter or 0, 65)
	-- Arrival spread includes both network hops and the server tick.
	-- Keep roughly half a frame in reserve on a clean connection and
	-- increase it for bursty links. A short gap can coast, never rewind.
	local spread=p and now-p.at<1800 and p.spread or 14
	local delay = math.max(48,math.min(365,lag+spread*1.25+step*0.52+jitter*0.42+3))
	local newest = r.samples and r.samples[#r.samples]
	local stride=newest and now-newest.t<300 and newest.straight
	if stride then
		-- Only spend more of the buffer on a sustained straight run.
		delay=delay-math.min(74+stride*7,(delay-45)*(0.65+0.045*stride))
	end
	-- The horizontal filter consumes part of this buffer. Keep at least
	-- one tick available on a clean link, even while running.
	if r.ordinary then delay=math.max(38,delay-math.min(19,(delay-38)*0.46)) end
	local t = now - delay
	if r.poseAt then
		local dt = now - r.poseAt
		if dt > -250 and dt < 500 then
			-- A target delay change can slow down playback, never rewind it.
			local tick = math.max(0, dt)
			local pace=stride and 1.16 or 1.10
			t = math.max(r.poseTime + tick * 0.82, math.min(r.poseTime + tick * pace, t))
		else
			r.track = nil
		end
	end
	-- Once death is confirmed, stop offering a live hit target even if
	-- there are a few old running frames left in the interpolation queue.
	if newest and newest.dead and not r.deadDone then t=math.max(t,newest.t) end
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
	local coast=1
	if over>0 and b.vx then
		local f=M.advance(over)
		if b.straight then
			-- Allow a second missing frame only on a stable open run.
			-- Near a player the next sample may already be a melee strike.
			local knee=b.openRun and 78 or 44
			local horizon=b.openRun and 178 or M.extrap
			local elapsed=b.openRun and math.min(horizon,r.poseTime-b.t) or over
			local tail=math.max(0,elapsed-knee)
			coast=1-tail/(horizon-knee)
			local lead=(elapsed-tail*(1-coast)*0.5)/20
			x,y,z=x+b.runX*lead,y+b.runY*lead,z+b.vz*f
		else
			x,y,z=x+b.vx*f,y+b.vy*f,z+b.vz*f
		end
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
	if dt and dt>=0 and (dt<=200 or r.ordinary and dt<500) and t.area==b.area and not b.jetpack and not b.pin then
		-- The simulation and the renderer can both ask for a pose in the
		-- same frame. Use elapsed milliseconds to blend the correction.
		-- When a runner reaches a wall or turns sharply, damp the reverse
		-- component for a few frames without extending the old run.
		local walking=r.ordinary and b.car==0 and a.car==0 and not b.dead and not b.onFire
		if walking then
			local vx,vy=t.runVX or 0,t.runVY or 0
			local vv=vx*vx+vy*vy
			local x1,y1=x-t.x,y-t.y
			local dist=x1*x1+y1*y1
			local dot=x1*vx+y1*vy
			if b.straight and not recovering and dist<4 and x1*b.runX+y1*b.runY>0 then
				-- Advance by the measured stride. Repay errors from a burst of
				-- packets over several frames, including a brief gap at 30 Hz.
				-- Ease to rest as soon as the prediction horizon is exhausted.
				local lead=math.min(dt,145)/20*coast
				local sx,sy=b.runX*lead,b.runY*lead
				local correction=dt/(dt+78)
				x,y=t.x+sx+(x1-sx)*correction,t.y+sy+(y1-sy)*correction
			elseif dist<4 and not recovering then
				local turn=not b.straight and (vv<0.0005 or dot<0 or dot*dot<0.16*vv*dist)
				local weight=dt/(dt+(turn and 62 or 30))
				if dot<0 and vv>0.0005 and dist<1.44 then
					local scale=dot/vv*0.85
					x1,y1=x1-vx*scale,y1-vy*scale
				end
				x,y=t.x+x1*weight,t.y+y1*weight
			end
		end
		local ex,ey,ez=x-t.x,y-t.y,z-t.z
		local dd=ex*ex+ey*ey+ez*ez
		local ped = r.kind==P.PED
		local v = math.max((a.vx or 0)^2+(a.vy or 0)^2+(a.vz or 0)^2,
			(b.vx or 0)^2+(b.vy or 0)^2+(b.vz or 0)^2)
		local speed = math.sqrt(v)*50
		local leap = ped and r.spawn and (r.spawn:byte(5) or 0)>0 and
			(b.t>a.t and (dx*dx+dy*dy+dz*dz) > ((b.t-a.t)*0.016)^2 or speed>14)
		local limit = recovering and (ped and 100 or 900) or (ped and 36 or 400)
		if walking and math.abs(ez)<3 then limit=400 end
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
			if walking then
				-- Neither a large physical velocity nor a correction backlog
				-- should fling a runner across the crosshair in one frame.
				maxStep=math.min(maxStep,math.min(dt,145)*0.0128)
			end
			if dist>maxStep then
				t.recovering=recovering
				local f=maxStep/dist
				x,y,z=t.x+ex*f,t.y+ey*f,t.z+ez*f
			end
		end
		if walking then
			t.runVX=((t.runVX or 0)*40+(x-t.x)*20)/(40+dt)
			t.runVY=((t.runVY or 0)*40+(y-t.y)*20)/(40+dt)
		else
			t.runVX,t.runVY=nil,nil
		end
	end
	t.at,t.area,t.x,t.y,t.z=now,b.area,x,y,z
	return x,y,z
end

return M
