-- One driver per network vehicle. The server arbitrates competing players,
-- GTA runs the actual leave/enter tasks. Never write driver or passenger pointers.
local P = require 'zamp.proto'
local mem = require 'zamp.mem'
local seats = require 'zamp.seat'
local motion = require 'zamp.motion'
local R = {}
local W, net, clock
local current, entering, leaving, requestAt, tap, wasDown
local AVAILABLE, REQUEST, CHANGE, REJECT, DOOR, CANCEL = 0,1,2,3,4,5

local function carOK(c)
	return c and c.kind==P.VEH and c.ptr and c.handle
		and mem.fromHandle(mem.VEH_POOL,mem.VEH_SIZE,c.handle)==c.ptr
end

function R.reset()
	current,entering,leaving,requestAt,tap,wasDown=nil,nil,nil,nil,nil,nil
end

function R.init(world,n,c)
	W,net,clock=world,n,c
	R.enabled=false
	R.reset()
end

-- C_DOOR and C_ENG each roll once, independently. Zombie Andreas uses
-- spare CPlaceable bytes only on vehicles with a transformation matrix.
-- Leave as-yet unsearched parked cars to their original scripts.
function R.checks(p)
	if not mem.matrix(p) then return 0 end
	local occupied=mem.u32(p+mem.V_DRIVER)~=0
	local door=occupied or bit.band(mem.u8(p+18),4)~=0
	local tested=occupied or bit.band(mem.u8(p+9),4)~=0
	local broken=bit.band(mem.u8(p+17),16)~=0
	return (door and 1 or 0)+(tested and 2 or 0)+(broken and 4 or 0)
end

function R.applyChecks(p,checks)
	if not mem.matrix(p) then return end
	local occupied=mem.u32(p+mem.V_DRIVER)~=0
	if occupied or bit.band(checks or 0,1)~=0 then
		local flags=mem.u8(p+18)
		if bit.band(flags,4)==0 then mem.w8(p+18,bit.bor(flags,4)) end
	end
	if occupied or bit.band(checks or 0,6)~=0 then
		local flags=mem.u8(p+9)
		if bit.band(flags,4)==0 then mem.w8(p+9,bit.bor(flags,4)) end
		if checks and bit.band(checks,6)~=0 then
			local f=mem.u8(p+17)
			local value=bit.band(checks,4)~=0 and bit.bor(f,16) or bit.band(f,239)
			if f~=value then mem.w8(p+17,value) end
		end
	end
end

-- A saved vehicle is still the same garage slot when another player
-- drives it away. While the network supplies its body, don't let C_SAVE
-- run its local parking/despawn routine on the same handle.
function R.garageSlot(h,model)
	local base=mem.scmBase()
	if base==0 or not h then return end
	for i=1,5 do
		local g=base+4*(i-1)
		if mem.i32(g+0x9334)==1 and mem.i32(g+0x9124)==h and mem.i32(g+0x90ac)==model then return i end
	end
end

-- 81.9e C_SAVE keeps the physical saddlebag object in local 29@ and
-- the slot number in 28@. Adopting a different peer's vehicle handle can
-- clear the native attachment. Reuse that same object and its own offset.
function R.bags(r,now)
	local model=mem.model(r.ptr)
	if model~=12247 and model~=12248 and model~=12483 then return end
	local parent=mem.u32(r.ptr+mem.PH_ATTACHED)
	if parent~=0 then
		local c=W.byPtr[parent]
		if carOK(c) and not r.bike then
			local o=mem.fp(r.ptr+0x100)
			r.bike={c.handle,o[0],o[1],o[2]}
		end
		return
	end
	if now<(r.refitAt or 0) then return end
	r.refitAt=now+300
	local b=mem.scmBase()
	if not b or b==0 then return end
	local thread=mem.u32(mem.ACTIVE_SCRIPTS)
	for _=1,4000 do
		if thread==0 then return end
		if mem.i32(thread+0x3c+29*4)==r.handle and bit.bor(mem.u32(thread+8),0x20200020)==0x61735f63
			and bit.bor(mem.u16(thread+12),0x2020)==0x6576 then
			local i=mem.i32(thread+0x3c+28*4)
			if i<0 or i>4 then return end
			local g=b+4*i
			local h=mem.i32(g+0x9124)
			local ptr=mem.fromHandle(mem.VEH_POOL,mem.VEH_SIZE,h)
			if not ptr or mem.i32(g+0x9334)~=1 or mem.model(ptr)~=mem.i32(g+0x90ac) then return end
			local class=mem.u32(ptr+mem.V_CLASS)
			if class~=9 and class~=10 then return end
			local o=mem.fp(r.ptr+0x100)
			local saved=r.bike or {h,o[0],o[1],o[2]}
			if math.abs(saved[2])<2 and math.abs(saved[3])<2 and math.abs(saved[4])<2 then
				pcall(setObjectCollision,r.handle,false)
				pcall(attachObjectToCar,r.handle,h,saved[2],saved[3],saved[4],0,0,0)
				if mem.u32(r.ptr+mem.PH_ATTACHED)==ptr then
					r.bike,r.refitAt=saved,nil
				end
			end
			return
		end
		thread=mem.u32(thread)
	end
end

function R.borrow(c)
	if not R.enabled or not carOK(c) then return end
	local i=R.garageSlot(c.handle,c.model)
	if not i then return end
	c.loan,c.garageSlot,c.loanHandle=i,i,c.handle
	R.follow(c)
end

function R.follow(c)
	if not c.loan then return end
	local base=mem.scmBase()
	if base==0 or not carOK(c) then return end
	local g=base+4*(c.loan-1)
	local h=mem.i32(g+0x9124)
	if mem.i32(g+0x9334)~=1 or mem.i32(g+0x90ac)~=c.model or
		(h~=c.handle and h~=c.loanHandle and h>0 and mem.fromHandle(mem.VEH_POOL,mem.VEH_SIZE,h)) then
		c.loan,c.garageSlot,c.loanHandle=nil,nil,nil
		return
	end
	if mem.i32(g+0x90c4)==1 then
		local b=mem.i32(g+0x910c)
		if b>0 then pcall(require('zamp.group').clearBlip,b) end
		mem.wi32(g+0x910c,0)
		mem.wi32(g+0x90c4,0)
	end
	if h~=c.handle then mem.wi32(g+0x9124,c.handle) end
	c.loanHandle=c.handle
	if mem.i32(g+0x90dc)~=0 then mem.wi32(g+0x90dc,0) end
end

function R.returnCar(c)
	if not c.loan then return end
	R.follow(c)
	if c.loan and carOK(c) and mem.scmBase()~=0 then
		local g=mem.scmBase()+4*(c.loan-1)
		local x,y,z=mem.pos(c.ptr)
		if x then
			mem.wf32(g+0x913c,x)
			mem.wf32(g+0x9154,y)
			mem.wf32(g+0x916c,z)
			mem.wf32(g+0x9244,mem.f32(c.ptr+5))
			mem.wi32(g+0x91cc,math.floor(mem.f32(c.ptr+mem.V_HEALTH)))
		end
		-- Entered=1 lets the original game create its own marker on exit.
		mem.wi32(g+0x90dc,1)
	end
	c.loan,c.loanHandle=nil,nil
end

function R.ratio(p,i)
	local d=p+0x5B8+i*0x18
	local open,closed=mem.f32(d),mem.f32(d+4)
	local span=open-closed
	if not (math.abs(span)>0.01 and math.abs(span)<7) then return 0 end
	local f=(mem.f32(d+12)-closed)/span
	return f==f and math.max(0,math.min(1,f)) or 0
end

-- Exact native entry/exit task and its target. A rejection for an old
-- attempt must not interrupt another action or a different vehicle.
function R.carTask(ped)
	local intel=mem.u32(ped+mem.P_INTEL)
	if intel~=0 then
		for sl=0,3 do
			local t=mem.u32(intel+4+sl*4)
			if t~=0 then
				local vt=mem.u32(t)
				if vt==0x86EAAC then return 1,mem.u32(t+0x0C) end
				if vt==0x86EADC then return 2,mem.u32(t+0x0C) end
				if vt==0x86E828 then return 3,mem.u32(t+0x0C) end
			end
		end
	end
	return 0,0
end

function R.start(c,action,seat)
	if not c or not c.id or not carOK(c) then return end
	local now=clock()
	if current and current.car==c and current.act==action and now-current.at<1500 then return end
	if action==1 then seat=0 end
	if not seat or seat>8 then return end
	local x,y,z=mem.pos(mem.playerPed())
	if not x then return end
	local door=seat
	if action==1 then
		-- GTA can slide a new driver across from the other side.
		local m=mem.matrix(c.ptr)
		if m and (x-m[12])*m[0]+(y-m[13])*m[1]>0.15 then door=1 end
	end
	current={car=c,act=action,seat=seat,door=door,at=now}
	-- Entering through the passenger side after a takeover. The previous
	-- driver already shut the left door here. Its delayed open samples
	-- can still arrive while GTA is sliding us across the front seats.
	if action==1 and door==1 and entering and entering.id==c.id and mem.u32(c.ptr+mem.V_CLASS)<=2
		and mem.u8(c.ptr+mem.V_DOORS+2)==0 and R.ratio(c.ptr,2)<0.02 then
		current.driverLatched=true
	end
	if c.remoteDoors then c.remoteDoors[door+2]=nil end
	if c.shownDoors then c.shownDoors[door+2]=nil end
	if c.doorTasks then c.doorTasks[door+2]=nil end
	net:sendReliable(P.EVENT,P.writer(32):u8(P.EV_CARACT):f32(x):f32(y):f32(z)
		:u32(W.myId()):u32(c.id):u8(action):u8(door):string())
end

function R.passenger(ptr,seat)
	if ptr and seat then R.start(W.byPtr[ptr],2,seat) end
end

function R.seat(c)
	return current and current.car==c and current.seat
end

function R.localDoor(c,i)
	if not current or current.car~=c then return false end
	if current.driverLatched and i==2 then
		if mem.u8(c.ptr+mem.V_DOORS+2)==0 then return true end
		current.driverLatched=nil
	end
	return current.door<=3 and i==current.door+2
end

-- GTA emits an effect on an open/closed edge. Rewinding an animated
-- hinge with a delayed sample would make the next native frame emit it
-- again. Only the local task animates that hinge until its latch settles.
function R.task(c,ped,door)
	if not c or not ped.id or not door or door<0 or door>3 then return end
	local now=clock()
	if c.shownDoors then c.shownDoors[door+2]=nil end
	c.doorTasks=c.doorTasks or {}
	c.doorTasks[door+2]={ped=ped.id,at=now,last=now}
end

-- A passenger's on-foot state can arrive a full exit animation after the
-- vehicle samples. In that case the observer has already seen the door
-- open and must not run a second leave task on the same seat.
function R.shownDoor(c,seat)
	if not c or not c.shownDoors or not seat or seat>3 then return false end
	local at=c.shownDoors[seat+2]
	return at and clock()-at<850
end

function R.taskDoor(c,i,now)
	if R.localDoor(c,i) then return true end
	local t=c.doorTasks and c.doorTasks[i]
	if not t then return false end
	local ped=W.ents[t.ped]
	if now-t.at<5800 and ped and ped.copy and ped.made and
		((ped.carAct and ped.carActCar==c.id) or (ped.exitTryAt and ped.exitTryAt>now)
			or (ped.seatWait and ped.seatWait.car==c.id and now<ped.seatWait.untilAt)) then
		t.last=now
		return true
	end
	-- The seat flag flips before GTA finishes closing the door. Do not
	-- rewind a partly open hinge with an earlier network sample either.
	if now-t.last<480 then return true end
	c.doorTasks[i]=nil
	return false
end

function R.remoteDoor(c,i,now)
	local d=c.remoteDoors and c.remoteDoors[i]
	if not d then return end
	if d.untilAt>now then
		-- The remote ped runs a real GTA task on the vehicle owner's PC.
		-- It can finish closing the door before the last angle reaches us.
		-- Keep the physical latch until the sender finishes its own task.
		if c.mine and not d.final and mem.u8(c.ptr+mem.V_DOORS+i)==0 then
			local angle=R.ratio(c.ptr,i)
			if angle>0.3 then d.opened=true end
			if d.opened and angle<0.015 then d.latched=true end
			if d.latched then return 0 end
		end
		return d.value
	end
	if now-d.untilAt>1400 then c.remoteDoors[i]=nil end
end

local function updateDoor(now,pp)
	local d=current
	if not d then return end
	local c=d.car
	-- Passing behind a car to board on the far side can take 5 s.
	-- Do not relinquish the door between its native latch and the
	-- confirmation that this ped finished entering the seat.
	if (not d.finish and now-d.at>7500) or not carOK(c) or not c.id then current=nil; return end
	local inCar=mem.pedInCar(pp)==c.ptr
	if R.enabled and d.act==1 and not inCar and not d.finish and now-d.at>250 then
		local act,ptr=R.carTask(pp)
		if act==1 and ptr==c.ptr then
			d.stopped=nil
		else
			d.stopped=d.stopped or now
			if now-d.stopped>220 then
				net:sendReliable(P.SEAT,P.writer(5):u8(CANCEL):u32(c.id):string())
				current=nil
				return
			end
		end
	end
	if (d.act==3 and not inCar) or (d.act~=3 and inCar) then d.finish=d.finish or now+480 end
	local done=d.finish and now>=d.finish
	if d.door<4 and mem.u32(c.ptr+mem.V_CLASS)<=2 then
		local i=d.door+2
		local value=math.floor(R.ratio(c.ptr,i)*255+0.5)
		-- Once GTA latched an intact door, don't adopt an earlier open
		-- angle from the previous owner's snapshots during a claim.
		if done and mem.u8(c.ptr+mem.V_DOORS+i)==0 then
			value=0
			c.remoteDoors=c.remoteDoors or {}
			c.remoteDoors[i]={t=W.serverNow(),value=0,untilAt=now+650}
		end
		if R.enabled and (c.copy or d.sent) and (done or (not d.sent or now-d.sent>=44)
			and (value~=d.value or not d.sent or now-d.sent>220)) then
			local data=P.writer(13):u8(DOOR):u32(c.id):u8(d.door):u8(value)
				:u32(math.floor(W.serverNow())%4294967296):u8(done and 1 or 0):string()
			if done then net:sendReliable(P.SEAT,data) else net:send(P.SEAT,data) end
			d.value,d.sent=value,now
		end
	end
	if done then current=nil end
end

function R.press()
	if R.enabled then tap=clock() end
end

local function request(pp,now)
	if not R.enabled or mem.pedInCar(pp)~=0 or leaving or entering or
		(requestAt and now-requestAt<1100) or mem.f32(pp+mem.P_HEALTH)<=0 then return end
	local x,y,z=mem.pos(pp)
	local best,dist=nil,4.4^2
	for _,c in pairs(W.ents) do
		if carOK(c) and mem.u8(c.ptr+mem.E_AREA)==mem.u8(pp+mem.E_AREA) then
			local cx,cy,cz=mem.pos(c.ptr)
			local d=(cx-x)^2+(cy-y)^2+(cz-z)^2
			if d<dist then best,dist=c,d end
		end
	end
	if not best or seats.locked(best.ptr) then return end
	local driver=mem.u32(best.ptr+mem.V_DRIVER)
	local other=W.byPtr[driver]
	if not other or not other.copy or not other.id or not W.players[other.id] then return end
	requestAt=now
	net:sendReliable(P.SEAT,P.writer(8):u8(REQUEST):u32(best.id):u16(other.id):string())
end

local function forceOut(c,ped,h,seat,origin)
	if not carOK(c) or mem.pedInCar(ped)~=c.ptr then return end
	local m=mem.matrix(c.ptr)
	if not m then return end
	local side=seat%2==0 and -1.7 or 1.7
	local x,y,z=m[12]+side*m[0],m[13]+side*m[1],m[14]+0.45
	if origin then x,y,z=origin.x,origin.y,origin.z end
	pcall(seats.endDriveBy,ped)
	pcall(clearCharTasksImmediately,h)
	pcall(warpCharFromCarToCoord,h,x,y,z)
	pcall(setCharVisible,h,true)
	pcall(setCharCollision,h,true)
end

function R.blocked(c)
	return leaving and (leaving.car==c or leaving.id==c.id)
end

function R.release(c,seat)
	if not c or R.blocked(c) then return end
	leaving={car=c,id=c.id,seat=seat}
end

function R.message(rd)
	local op=rd:u8()
	if op==AVAILABLE then R.enabled=true; return end
	local id=rd:u32()
	local c=W.ents[id]
	if op==DOOR then
		local seat,value,t=rd:u8(),rd:u8(),rd:u32()
		local final=rd:left()>0 and rd:u8()==1
		if rd.bad or seat>3 or not carOK(c) or mem.u32(c.ptr+mem.V_CLASS)>2 then return end
		local now=W.serverNow()
		t=motion.unwrap(t,now)
		if now-t>(final and 1500 or 750) or t-now>300 then return end
		c.remoteDoors=c.remoteDoors or {}
		local prev=c.remoteDoors[seat+2]
		if (not prev or t>prev.t) and not R.localDoor(c,seat+2) then
			local now=clock()
			local d=prev and not prev.final and prev.untilAt>now and prev or {}
			d.t,d.value,d.final=t,value/255,final
			d.untilAt=now+(final and 700 or 360)
			c.remoteDoors[seat+2]=d
		end
		return
	end
	local old,nextID,seat=rd:u16(),rd:u16(),rd:u8()
	if rd.bad or (op~=CHANGE and op~=REJECT) or seat>8 then return end
	if old==W.myId() then
		if not leaving or leaving.id~=id then leaving={car=c,id=id,seat=seat} end
		leaving.denied=(op==REJECT and seat==0)
		if op==CHANGE and rd:left()>=12 then
			local x,y,z=rd:f32(),rd:f32(),rd:f32()
			if not rd.bad and math.abs(x)<30000 and math.abs(y)<30000 and math.abs(z)<30000 then
				leaving.origin={x=x,y=y,z=z}
			end
		end
	end
	if op~=CHANGE then return end
	local r=W.ents[old]
	if r and r.copy then
		r.unseat=id
		r.unseatUntil=clock()+4000
		r.carAct,r.exitTryAt=nil,nil
	end
	if nextID==W.myId() and requestAt and clock()-requestAt<4500 then
		entering={id=id,at=clock(),old=old}
	end
end

function R.tick(now)
	local pp=mem.playerPed()
	if pp==0 or not W.live then return end
	local down=isButtonPressed(0,15)
	down=down==true or down==1
	if (tap and now-tap<250) or (down and not wasDown) then request(pp,now) end
	tap,wasDown=nil,down
	if leaving then
		local c=W.ents[leaving.id] or leaving.car
		if leaving.denied and carOK(c) and mem.pedInCar(pp)==0 and current and current.car==c and current.act==1 then
			local act,ptr=R.carTask(pp)
			if act==1 and ptr==c.ptr then
				pcall(clearCharTasksImmediately,PLAYER_PED)
				current=nil
			end
			leaving=nil
		elseif not carOK(c) or mem.pedInCar(pp)~=c.ptr or mem.seatOf(c.ptr,pp)~=leaving.seat then
			leaving=nil
		elseif leaving.origin then
			c.claiming,c.claimKey=nil,nil
			forceOut(c,pp,PLAYER_PED,leaving.seat,leaving.origin)
			leaving=nil
		elseif not leaving.at then
			leaving.car,leaving.at=c,now
			c.claiming,c.claimKey=nil,nil
			pcall(seats.endDriveBy,pp)
			R.start(c,3,leaving.seat)
			pcall(taskLeaveCar,PLAYER_PED,c.handle)
		elseif now-leaving.at>2300 then
			forceOut(c,pp,PLAYER_PED,leaving.seat)
			leaving=nil
		end
	end
	local t=entering
	if t then
		local c=W.ents[t.id]
		if not carOK(c) or mem.pedInCar(pp)~=0 or now-t.at>4200 or seats.locked(c.ptr) then
			entering=nil
		else
			local drv=mem.u32(c.ptr+mem.V_DRIVER)
			local old=W.ents[t.old]
			if drv==0 then
				-- The driver pointer clears before the delayed exit animation
				-- finishes. Let its last closing frames reach the next driver.
				t.emptyAt=t.emptyAt or now
				local closing=now-t.emptyAt<460 and mem.u32(c.ptr+mem.V_CLASS)<=2
					and mem.u8(c.ptr+mem.V_DOORS+2)==0 and R.ratio(c.ptr,2)>0.015
				if not closing then
					pcall(clearCharTasks,PLAYER_PED)
					R.start(c,1,0)
					pcall(taskEnterCarAsDriver,PLAYER_PED,c.handle,4000)
					entering=nil
				end
			elseif now-t.at>2150 and old and old.copy and old.ptr==drv
				and mem.fromHandle(mem.PED_POOL,mem.PED_SIZE,old.handle)==drv then
				forceOut(c,drv,old.handle,0)
			end
		end
	end
	updateDoor(now,pp)
end

return R
