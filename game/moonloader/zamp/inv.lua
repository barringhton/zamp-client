-- INV_SYS owns the menu, key bindings and live counts. A transfer names
-- one item in our own backpack. Only the server can approve the change,
-- and the two clients apply its ordered replies exactly once.
local bit = require 'bit'
local mem = require 'zamp.mem'
local P = require 'zamp.proto'
local ui = require 'zamp.ui'
local i18n = require 'zamp.i18n'
local group = require 'zamp.group'

local I = {}
-- Network indices 0..5 keep the old order. The fuel can also carries
-- the exact (fractional) number of litres from the native script.
local ITEMS = {0xd0d8,0xd0dc,0xd0e0,0xd0e4,0xd0ec,0xd0f0,0xd0e8}
local ROW = {1,2,3,7,4,5,6}
local GATE, REACH = 0xca1c, 3
local GOT,DONE,RETURNED = 0,1,2
local net,players,sent,checkAt,readyAt,pendingRestore,target,recipient,waiting,started
local revision = 0
local function close()
	local b=mem.scmBase()
	if recipient and b~=0 then
		local g=mem.i32(b+GATE)
		if g>=34 and g<=43 then mem.wi32(b+GATE,0) end
	end
	recipient=nil
end

function I.init(n,list)
	net,players=n,list
end

function I.connected()
	close()
	sent,checkAt,readyAt,pendingRestore,target,waiting,revision=nil,0,nil,nil,nil,nil,0
end
I.reset=I.connected

local function count(i)
	local b=mem.scmBase()
	return b~=0 and math.max(0,math.min(i==7 and 1 or 9999,mem.i32(b+ITEMS[i]))) or 0
end

local function setCount(i,n,fuel)
	local b=mem.scmBase()
	if b==0 then return end
	mem.wi32(b+ITEMS[i],math.max(0,math.min(i==7 and 1 or 9999,n)))
	if i==7 then mem.wf32(b+0xd148,n>0 and fuel or 0) end
end

local function contents()
	local b=mem.scmBase()
	local c={}
	for i=1,7 do c[i]=count(i) end
	c.fuel=c[7]==1 and math.min(25,math.max(0,mem.f32(b+0xd148))) or 0
	local kit=mem.i32(b+0xcb20)
	c.kit=kit>=0 and kit<=10 and kit or 0
	c.weight=math.min(10000,math.max(0,mem.f32(b+0xd564)))
	return c
end

local function append(w,c)
	for i=1,6 do w:u16(c[i]) end
	w:u32(revision):u8(c[7]):f32(c.fuel)
end

function I.append(w)
	append(w,contents())
end

local function report(now)
	checkAt=now+500
	local c=contents()
	if sent and sent.kit==c.kit and c.fuel==sent.fuel and math.abs(c.weight-sent.weight)<0.05 then
		local same=true
		for i=1,7 do if c[i]~=sent[i] then same=false; break end end
		if same then return end
	end
	local w=P.writer(26)
	append(w,c)
	net:sendReliable(P.INV,w:f32(c.weight):u8(c.kit):string())
	sent=c
end

function I.restore(pack,now)
	if not pack then return end
	for i=1,6 do setCount(i,pack[i]) end
	pendingRestore,sent=nil,nil
	report(now)
end

local function nick(id)
	local p = players[id]
	return p and p.nick or ('#' .. id)
end

local function nearMember(ents)
	local me = mem.playerPed()
	if me == 0 then return nil end
	local okCar, inCar = pcall(isCharInAnyCar, PLAYER_PED)
	if okCar and inCar then return nil end
	local mx, my, mz = mem.pos(me)
	if not mx then return nil end
	local myArea = mem.u8(me + mem.E_AREA)
	local best, bestD = nil, REACH * REACH
	for id, m in pairs(group.members) do
		local r = ents[id]
		if (not recipient or id==recipient) and m.flags % 4 == 0
			-- A paused client may still have the old ped on screen. Check
			-- the last group update as well as the actual local distance.
			and (m.x-mx)^2+(m.y-my)^2+(m.z-mz)^2<=3.5^2
			and r and r.copy and r.ptr and r.made and r.kind == 1 and r.handle
			and mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, r.handle) == r.ptr
			and mem.u8(r.ptr + mem.E_AREA) == myArea then
			local x, y, z = mem.pos(r.ptr)
			if x then
				local d = (x - mx) ^ 2 + (y - my) ^ 2 + (z - mz) ^ 2
				if d < bestD then best, bestD = id, d end
			end
		end
	end
	return best
end

-- Keep the addressee fixed even if another member walks closer. A player
-- who leaves, enters a car, or changes group closes the native panel.
local function give(now,item)
	if waiting or not recipient or not item then return end
	local b=mem.scmBase()
	if count(item)<1 then
		mem.wi32(b+GATE,35)
		ui.giveNotice(0)
		return
	end
	report(now)
	waiting=true
	mem.wi32(b+GATE,43)
	net:sendReliable(P.GIVE,P.writer(9):u16(recipient):u8(item-1):u16(1):u32(revision):string())
end

function I.step(now,ready,ents,available)
	local b=mem.scmBase()
	local ped=ready and mem.playerPed() or 0
	if not ready or b==0 or ped==0 or mem.f32(ped+mem.P_HEALTH)<=0 then
		close()
		readyAt,target=nil,nil
		return
	end
	readyAt=readyAt or now
	if now-readyAt<2000 then return end
	if pendingRestore then
		for i=1,7 do setCount(i,pendingRestore[i],pendingRestore.fuel) end
		pendingRestore,sent=nil,nil
	end
	if not sent or now>=checkAt then report(now) end
	target=available and (recipient or isPlayerControlOn(PLAYER_HANDLE)) and nearMember(ents) or nil
	if not recipient then return end
	local gate=mem.i32(b+GATE)
	if target~=recipient or gate<34 or gate>43 or (gate==34 and now-started>500) then
		close()
	elseif gate>=36 and gate<=42 then
		give(now,ROW[gate-35])
	end
end

function I.onInv(rd)
	local c={}
	for i=1,6 do c[i]=math.min(9999,rd:u16()) end
	local version=rd:u32()
	c[7],c.fuel=rd:u8(),rd:f32()
	if rd.bad or c[7]>1 or not (c.fuel>=0 and c.fuel<=25) then return end
	revision=version
	for i=1,7 do setCount(i,c[i],c.fuel) end
	if not readyAt then pendingRestore=c end
	sent=nil
end

function I.onGive(rd,selfId)
	local kind,other,item,n=rd:u8(),rd:u16(),rd:u8()+1,rd:u16()
	local version,fuel=rd:u32(),rd:f32()
	if rd.bad or not ITEMS[item] or n<1 or kind>RETURNED or not (fuel>=0 and fuel<=25) then return end
	local reason=kind==RETURNED and rd:left()>0 and rd:u8() or nil
	if kind~=GOT then
		waiting=nil
		local b=mem.scmBase()
		if recipient and b~=0 and mem.i32(b+GATE)==43 then
			mem.wi32(b+GATE,35)
		end
		if recipient or kind==RETURNED then ui.giveNotice(kind,reason) end
	end
	if kind==RETURNED or version==revision then return end
	revision=version
	local diff=kind==DONE and -n or n
	setCount(item,count(item)+diff,fuel)
	if pendingRestore then
		pendingRestore[item]=math.max(0,pendingRestore[item]+diff)
		if item==7 then pendingRestore.fuel=fuel end
	end
	sent=nil
	local what=i18n.t('item_'..item)..(n>1 and (' x'..n) or '')
	if kind==DONE then
		ui.say(i18n.t('inv_gave',nick(other),what),0xFF80FF80)
	elseif other~=selfId then
		ui.say(i18n.t('inv_got',nick(other),what),0xFF80FF80)
	end
end

function I.onWindowMessage(msg,key,flags,wm,vk,now)
	if key~=vk.VK_B or (msg~=wm.WM_KEYDOWN and msg~=wm.WM_KEYUP) then return end
	if not recipient and (not target or ui.panelOpen()) then return end
	consumeWindowMessage(true,false)
	if msg~=wm.WM_KEYDOWN or bit.band(flags or 0,0x40000000)~=0 then return end
	if recipient then close(); return end
	local b=mem.scmBase()
	if b==0 or mem.i32(b+GATE)~=0 or waiting then return end
	ui.giveLabels(nick(target))
	recipient,started=target,now
	mem.wi32(b+GATE,34)
end

function I.draw()
	if target and not recipient and not ui.typing() and not ui.panelOpen() and not ui.helpVisible then
		ui.drawHint(i18n.t('inv_hint',nick(target)))
	end
end

return I
