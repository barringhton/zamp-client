-- Save the player's own native SURVVER and C_SAVE slots. All offsets are
-- global byte offsets from the 81.9e symbol table. The on-wire records are
-- defined by server/party.go. No game pointers or handles leave the client.
local ffi = require 'ffi'
local bit = require 'bit'
local P = require 'zamp.proto'
local mem = require 'zamp.mem'
local world = require 'zamp.world'
local carCheck = require 'zamp.rides'
local call = require('zamp.boot').call
local weapons = require 'zamp.weapons'
local ui = require 'zamp.ui'
local M = {}

ffi.cdef[[
unsigned int __stdcall GetPrivateProfileIntA(const char*,const char*,int,const char*);
int __stdcall WritePrivateProfileStringA(const char*,const char*,const char*,const char*);
]]
local ini = ffi.load('kernel32')
local chunk=1080
local names={0xcb44,0xcb54,0xcb64}
local skins={0xcb3c,0xcb40,0xca70}
local crewItems={0x16bc,0x16d4,0x16ec,0x1704,0x171c,0x1734,0x9094}
local trunkItems={0x925c,0x9274,0x928c,0x92a4,0x92d4,0x92ec,0x9304}
local stage=0xcaf8
local function number(v,hi,lo)
	return v==v and math.max(lo or 0,math.min(hi,v)) or 0
end
local function flag(v) return v==1 and 1 or 0 end
local function contains(mask,i) return bit.band(mask,bit.lshift(1,i-1))~=0 end
local function fixed(s,n)
	return s:sub(1,n)..string.rep('\0',math.max(0,n-#s))
end
local function textAt(address,n)
	return ffi.string(ffi.cast('const char*',address),n):match('^[^%z]*')
end
local function putText(address,s,n)
	ffi.copy(ffi.cast('char*',address),fixed(s,n),n)
end

-- Preserve the showroom's native name storage and GXT font. Characters
-- come from the active keyboard layout, including taps shorter than a
-- frame. The first typed character replaces the suggested name.
local edit
function M.nameSlot()
	local b=mem.scmBase()
	local i=b~=0 and mem.i32(b+stage)==2 and mem.i32(b+0xca1c)-70 or 0
	if i<1 or i>3 then edit=nil; return end
	if not edit or edit.slot~=i then
		local p=b+names[i]
		edit={slot=i,addr=p,name=textAt(p,16):sub(1,15),suggested=true}
		ui.companionName(edit.name)
	end
	return edit
end

function M.nameKey(wm,msg,key)
	local a=M.nameSlot()
	if not a then return end
	if key==17 or key==162 or key==163 then a.ctrl=msg==wm.WM_KEYDOWN end
	local s=a.name
	if msg==wm.WM_KEYDOWN and key==8 then
		s=a.suggested and '' or s:sub(1,-2)
	elseif msg==wm.WM_KEYDOWN and a.ctrl and key==86 then
		local paste=ui.pasteText()
		if not paste then return end
		local result=''
		for ch in paste:gmatch('[%z\1-\127\194-\244][\128-\191]*') do
			local c=ui.nameGlyph(ch)
			if c then result=result..c end
			if #result==15 then break end
		end
		if result=='' then return end
		s=result
	elseif msg==wm.WM_CHAR and not a.ctrl then
		local ch=ui.nameGlyph(ui.inputCharacter(key))
		if not ch then return end
		s=((a.suggested and '' or s)..ch):sub(1,15)
	else return end
	a.name,a.suggested=s,false
	putText(a.addr,s,16)
	ui.companionName(s)
end
local function copyBytes(addr,count)
	return ffi.string(ffi.cast('const char*',addr),count)
end
local function array(rd,count)
	local a={}
	for i=1,count do a[i]=rd:u8() end
	return a
end
local function updateBits(p,mask,value)
	mem.w8(p,bit.bor(bit.band(mem.u8(p),bit.bnot(mask)),bit.band(value,mask)))
end
local function angle(p)
	return math.deg(mem.heading(p))%360
end
local function place(p)
	local x,y,z=mem.pos(p)
	return {x=x,y=y,z=z,a=angle(p)}
end
local function writePlace(w,v)
	w:f32(v.x):f32(v.y):f32(v.z):f32(v.a)
end
local function readPlace(rd)
	return {x=rd:f32(),y=rd:f32(),z=rd:f32(),a=rd:f32()}
end
local function writeItems(w,b,offsets)
	for _,off in ipairs(offsets) do w:u16(number(mem.i32(b+off),9999)) end
end
local function readItems(rd)
	local items={}
	for i=1,7 do items[i]=rd:u16() end
	return items
end
local function applyItems(b,offsets,items)
	for i,off in ipairs(offsets) do mem.wi32(b+off,items[i]) end
end

-- Check the installed map's vehicle list before any model request or
-- creation. A train needs the rail script and cannot use CREATE_CAR.
local cars,peds,specials={},{},{}
local loadedMap
-- The United and Stories games load extra pedestrians through the limit
-- adjuster. These are the [MINID, MAXID) ranges used by the native recruit
-- generator in main.txt, plus the active character pack in the editor.
local recruitPacks={
	sa={file='otherskins.ini'},
	iii={15850,15964,file='otherskins1.ini'},
	vc={15599,15743,file='otherskins2.ini'},
	lcs={15743,15848,file='otherskins4.ini'},
	vcs={16791,16899,file='otherskins5.ini'}
}
local function loadModels(map)
	cars,peds,specials={},{},{}
	loadedMap=map
	local pack=recruitPacks[map] or recruitPacks.sa
	if pack[1] then
		for id=pack[1],pack[2]-1 do peds[id]=true end
	end
	local dir=getGameDirectory()..'\\data\\'
	local function read(file,fn)
		local f=io.open(dir..file,'r')
		if not f then return end
		for line in f:lines() do fn(line) end
		f:close()
	end
	read('vehicles.ide',function(line)
		local id,kind=line:match('^%s*(%d+)%s*,[^,]+,[^,]+,%s*(%w+)')
		if id and kind:lower()~='train' then cars[tonumber(id)]=true end
	end)
	read('peds.ide',function(line)
		local id=line:match('^%s*(%d+)%s*,')
		if id then peds[tonumber(id)]=true end
	end)
	-- The limit adjuster also loads additional peds per map. Several
	-- ordinary recruits (e.g. 11739 on SA) do not appear in peds.ide.
	local group
	read('skins.ini',function(line)
		group=line:match('^%[([%w_]+)%]') or group
		if group=='LOCKED' or group=='SKINS' or group and group:match('^BODYTYPE') or group=='FEMALE' then
			local id=line:match('^%s*(%d+)%s*=')
			if id then peds[tonumber(id)]=true end
		end
	end)
	read(pack.file,function(line)
		local id=line:match('^%s*%d+%s*=%s*(%d+)')
		if id then peds[tonumber(id)]=true end
	end)
	read('otherskinscs.ini',function(line)
		local s=line:match('^%s*%d+%s*=%s*([%w_]+)')
		if s then specials[s:upper()]=true end
	end)
end
local function readSpecial(addr)
	local s=textAt(addr,8)
	return specials[s:upper()] and s or ''
end
local function validPed(b,model,s)
	if model>=296 and model<=299 then return specials[s:upper()] end
	if not mem.available(model) then return false end
	-- The installed New Survivors packs specify their real ranges
	-- in NEWSKINS.ini, loaded by Additional Memory Changes.txt.
	for off=0xbfd8,0xbfe0,8 do
		local first,last=mem.i32(b+off),mem.i32(b+off+4)
		if first>0 and model>=first and model<=last then return true end
	end
	return peds[model] or model>=290 and model<=299
end
local function iniFile() return getGameDirectory()..'\\data\\zamp_sur.set' end

-- PLD_TME owns the native HUD. PLD_TM4 uses its own locals for life
-- statistics, so seed both once before control is returned to the player.
function M.restoreTime(base,seconds)
	if seconds>315360000 then return end
	local elapsed={seconds%60,math.floor(seconds/60)%60,math.floor(seconds/3600)}
	local units={'SECONDS','MINUTES','HOURS'}
	for i=1,3 do
		mem.wi32(base+0xc414+i*4,elapsed[i])
		ini.WritePrivateProfileStringA('SCR','SURVIVAL_'..units[i],tostring(elapsed[i]),iniFile())
	end
	local s=mem.u32(mem.ACTIVE_SCRIPTS)
	for n=1,4000 do
		if s==0 then break end
		if ffi.string(ffi.cast('const char*',s+8),7):lower()=='pld_tm4' then
			for i=1,3 do mem.wi32(s+0x3c+(i+1)*4,elapsed[i]) end
			break
		end
		s=mem.u32(s)
	end
end

-- CR0..CR4 are the native trunk inventory sections. Only touch the four
-- weapon pairs. Time, weather and all other sections belong to SCM.
local function writeTrunk(w,b,i)
	local sec,path='CR'..(i-1),iniFile()
	if i<=5 then
		writeItems(w,b,trunkItems)
		for j=1,4 do
			local key='WEP_SLOT'..j..'_'
			w:u8(number(ini.GetPrivateProfileIntA(sec,key..'ID',0,path),255))
			w:u32(number(ini.GetPrivateProfileIntA(sec,key..'AMMO',0,path),99999))
		end
	else
		w:bytes(string.rep('\0',34))
	end
end

local function applyTrunk(i,v)
	local sec,path='CR'..(i-1),iniFile()
	for j=1,4 do
		local key='WEP_SLOT'..j..'_'
		local g=v and v.guns[j]
		ini.WritePrivateProfileStringA(sec,key..'ID',g and tostring(g[1]) or nil,path)
		ini.WritePrivateProfileStringA(sec,key..'AMMO',g and tostring(g[2]) or nil,path)
	end
end

local function saveCrew(w,b,i,m)
	local p,t=m.p,m.place
	local name,skin='',''
	if i<=3 then
		if mem.i32(b+skins[i])>0 then
			name=textAt(b+names[i],16):gsub('[%c~]','')
		end
		if mem.model(p)>=296 and mem.model(p)<=299 then
			skin=readSpecial(b+0xcc04+8*(i-1))
		end
	end
	local model=mem.model(p)
	local h=mem.i32(b+0x39a0+4*(i-1))
	local original=world.savedSkin(i,h,model)
	if original then model,skin=original.model,original.special end
	w:u16(model):bytes(fixed(name,16)):bytes(fixed(skin,8))
	writePlace(w,t)
	w:f32(number(mem.f32(p+mem.P_HEALTH),100000)):f32(number(mem.f32(p+mem.P_ARMOUR),10000))
	w:u8(m.car):u8(m.seat)
	local g=b+4*(i-1)
	w:u8(flag(mem.i32(g+0xd258))):u8(flag(mem.i32(g+0x16a4)))
	w:u16(number(mem.i32(g+0x174c),10000)):u32(number(mem.i32(g+0xba48),2147483647))
	w:u32(number(mem.i32(g+0xd244),2147483647))
	writeItems(w,g,crewItems)
	w:f32(mem.i32(g+0x1704)>0 and number(mem.f32(g+0xe758),25) or 0)
	w:u8(number(mem.i32(g+0xba8c),255)):u8(number(mem.i32(g+0xba78),255))
	w:u32(number(mem.i32(g+0xba60),99999)):u8(number(mem.u8(p+mem.P_SLOT),12))
	for j=0,12 do
		local a=p+mem.P_WEAPONS+j*mem.WEAPON_SIZE
		local ammo=number(mem.u32(a+12),99999)
		w:u8(number(mem.i32(a),255)):u32(ammo):u16(math.min(65535,ammo,mem.u32(a+8)))
	end
end

local function readCrew(r)
	local m={model=r:u16(),name=r:bytes(16):match('^[^%z]*'),special=r:bytes(8):match('^[^%z]*')}
	m.place,m.hp,m.armour=readPlace(r),r:f32(),r:f32()
	m.car,m.seat,m.stay,m.bleed=r:u8(),r:u8(),r:u8(),r:u8()
	m.satiety,m.hunger,m.time=r:u16(),r:u32(),r:u32()
	m.items=readItems(r)
	m.fuel=r:f32()
	m.weapon,m.melee,m.reserve,m.active=r:u8(),r:u8(),r:u32(),r:u8()
	m.guns={}
	for j=1,13 do m.guns[j]={r:u8(),r:u32(),r:u16()} end
	return m
end

local function vehicle(h)
	if not h or h<=0 or h%256>=128 then return end
	local p=mem.fromHandle(mem.VEH_POOL,mem.VEH_SIZE,h)
	if p and cars[mem.model(p)] and mem.f32(p+mem.V_HEALTH)>0 and mem.matrix(p) then return p end
end
local function actor(b,i)
	local h=mem.i32(b+0x39a0+4*(i-1))
	if h<0 or h%256>=128 then return end
	local p=mem.fromHandle(mem.PED_POOL,mem.PED_SIZE,h)
	if p and p~=mem.playerPed() and not world.isCopy(p) and mem.f32(p+mem.P_HEALTH)>0 then return p,h end
end
function M.nearCompanion(b)
	local p=mem.playerPed()
	if p==0 or mem.pedInCar(p)~=0 then return end
	local x,y,z=mem.pos(p)
	if not x then return end
	local slot,best=nil,2.2*2.2
	for i=1,5 do
		if mem.i32(b+0x165c+4*(i-1))==1 then
			local npc=actor(b,i)
			if npc and mem.pedInCar(npc)==0 and mem.u8(npc+mem.E_AREA)==mem.u8(p+mem.E_AREA) then
				local a,c,d=mem.pos(npc)
				if a then
					local ds=(a-x)^2+(c-y)^2+(d-z)^2
					if ds<best and math.abs(d-z)<1.4 then slot,best=i-1,ds end
				end
			end
		end
	end
	return slot
end
local function saveCar(b,i,p)
	local w=P.writer(192)
	local m=mem.matrix(p)
	local g=i<=5 and b+4*(i-1) or nil
	local class=mem.u32(p+mem.V_CLASS)
	local auto=class<=2
	local bike=class==9 or class==10
	w:u16(mem.model(p))
	writePlace(w,place(p))
	w:f32(m[0]):f32(m[1]):f32(m[2]):f32(m[4]):f32(m[5]):f32(m[6])
	w:f32(number(mem.f32(p+mem.V_HEALTH),100000,1)):f32(number(mem.f32(p+5),10000))
	w:bytes(copyBytes(p+mem.V_COLOR,4)):bytes(copyBytes(p+0x438,2))
	-- Bit zero is a ZA engine failure, distinct from a stopped engine.
	-- Send it only to a server which negotiated the vehicle extension.
	local broken=carCheck.enabled and bit.band(mem.u8(p+17),16)~=0
	w:u8(number(mem.u32(p+mem.V_LOCK),10)):u8(bit.band(mem.u8(p+mem.V_FLAGS),0x50)+(broken and 1 or 0))
	w:u8(mem.u8(p+0x10)):u8(bit.band(mem.u8(p+4),2)/2)
	w:u8(auto and mem.u8(p+0x5a4) or 0)
	for j=0,3 do
		local tyre=auto and p+mem.V_WHEEL_AUTO+j or bike and j<2 and p+mem.V_WHEEL_BIKE+j
		w:u8(tyre and number(mem.u8(tyre),3) or 0)
	end
	for j=0,5 do w:u8(auto and number(mem.u8(p+mem.V_DOORS+j),4) or 0) end
	for j=0,5 do
		local a=p+0x5b8+j*0x18
		local limit=auto and mem.f32(a) or 0
		w:u8(math.abs(limit)>0.01 and number(mem.f32(a+12)/limit*255+0.5,255) or 0)
	end
	w:u32(auto and mem.u32(p+mem.V_LIGHTS) or 0):u32(auto and mem.u32(p+mem.V_PANELS) or 0)
	w:u8(g and number(mem.i32(g+0x91e4),2) or 0):u8(g and flag(mem.i32(g+0x91fc)) or 0)
	w:f32(number(mem.f32(p+2553),100000,-100000)):f32(g and number(mem.f32(g+0x92bc),10000) or 0)
	writeTrunk(w,g,i)
	for j=0,14 do
		local id=mem.u16(p+0x43a+j*2)
		w:u16(id>=1000 and id<=1193 and id or 0)
	end
	w:bytes(fixed(mem.carPlate(p),8))
	local record=world.byPtr[p]
	local h=mem.handleOf(mem.VEH_POOL,mem.VEH_SIZE,p)
	local paint=call('getCurrentVehiclePaintjob',h)
	w:u8(type(paint)=='number' and paint>=0 and paint<=3 and paint+1 or 0)
	w:u32(record and record.id or 0)
	return w:string()
end
local function readCar(r)
	local v={model=r:u16(),place=readPlace(r),basis={}}
	for j=1,6 do v.basis[j]=r:f32() end
	v.hp,v.fuel=r:f32(),r:f32()
	v.colors,v.extras=array(r,4),array(r,2)
	v.lock,v.run,v.flags,v.init=r:u8(),r:u8(),r:u8(),r:u8()
	v.engine,v.tyres=r:u8(),array(r,4)
	v.doors,v.open=array(r,6),array(r,6)
	v.lights,v.panels=r:u32(),r:u32()
	v.storage,v.hydro,v.power,v.can=r:u8(),r:u8(),r:f32(),r:f32()
	v.items=readItems(r)
	v.guns,v.upgrades={},{}
	for j=1,4 do v.guns[j]={r:u8(),r:u32()} end
	for j=1,15 do v.upgrades[j]=r:u16() end
	v.plate=r:bytes(8):match('^[^%z]*')
	v.paint,v.netId=r:u8(),r:u32()
	return v
end

local function snapshot(b,player)
	local crew,rides,indices={}, {}, {}
	local cm,vm=0,0
	-- Use SCM's real slot order. Cars stream out at 180 m. Keep their
	-- last complete state while C_SAVE owns just the parked marker.
	for i=1,5 do
		local g=b+4*(i-1)
		if mem.i32(g+0x9334)==1 then
			local p=vehicle(mem.i32(g+0x9124))
			if p then
				indices[p]=i
				rides[i]=saveCar(b,i,p)
				M.parked[i]={model=mem.model(p),raw=rides[i]}
			else
				local v=M.parked[i]
				if v and v.model==mem.i32(g+0x90ac) then rides[i]=v.raw end
			end
		else M.parked[i]=nil end
	end
	local slot=5
	local function occupant(p)
		local v=mem.pedInCar(p)
		if v==0 then return 0,0 end
		local h=mem.handleOf(mem.VEH_POOL,mem.VEH_SIZE,v)
		if vehicle(h)~=v then return 0,0 end
		local seat=mem.seatOf(v,p)
		if seat>8 then return 0,0 end
		if not indices[v] then
			slot=slot+1
			rides[slot]=saveCar(b,slot,v)
			indices[v]=slot
		end
		return indices[v],seat
	end
	local car,seat=occupant(player)
	for i=1,5 do
		local g=b+4*(i-1)
		if mem.i32(g+0x165c)==1 then
			local p=actor(b,i)
			if p then
				local m={p=p,place=place(p)}
				m.car,m.seat=occupant(p)
				crew[i]=m
				cm=cm+2^(i-1)
			end
		end
	end
	for i=1,11 do if rides[i] then vm=vm+2^(i-1) end end
	local w=P.writer(1200)
	local spec=mem.model(player)==299 and readSpecial(b+0xcbfc) or ''
	w:u8(car):u8(seat):f32(angle(player))
	w:u8(flag(mem.i32(b+0xd0e8))):f32(number(mem.f32(b+0xd148),10000))
	w:bytes(fixed(spec,8)):u8(cm):u16(vm)
	for i=1,5 do if crew[i] then saveCrew(w,b,i,crew[i]) end end
	for i=1,11 do if rides[i] then w:bytes(rides[i]) end end
	return w:string()
end

function M.save(net,version,base,ped,final)
	if not M.active or M.blocked or world.crewAway() or mem.u8(ped+mem.E_AREA)~=0 then return end
	local data=snapshot(base,ped)
	if not final and data==M.last then return end
	M.last=data
	M.seq=M.seq+1
	local count=math.ceil(#data/chunk)
	for pass=1,(final and 3 or 1) do
		for i=0,count-1 do
			local part=P.writer(chunk+10):u32(version):u32(M.seq):u8(i):u8(count+(final and 128 or 0))
				:bytes(data:sub(1+i*chunk,(1+i)*chunk)):string()
			if final then net:send(P.PARTY,part)
			else net:sendReliable(P.PARTY,part) end
		end
	end
end

-- Reliable messages arrive in sequence before the account record.
function M.receive(rd)
	local version,seq,index,count=rd:u32(),rd:u32(),rd:u8(),rd:u8()
	if seq~=0 or count<1 or count>3 or index>=count or rd:left()>chunk then return end
	if index==0 then M.parts={version=version} end
	local t=M.parts
	if not t or t.version~=version or #t~=index then return end
	t[index+1]=rd:bytes(rd:left())
	if #t<count then return end
	M.parts=nil
	local r=P.reader(table.concat(t))
	local v={version=version,crew={},rides={}}
	v.car,v.seat,v.angle=r:u8(),r:u8(),r:f32()
	v.gas,v.fuel=r:u8(),r:f32()
	v.special=r:bytes(8):match('^[^%z]*')
	local cm,vm=r:u8(),r:u16()
	for i=1,5 do if contains(cm,i) then v.crew[i]=readCrew(r) end end
	for i=1,11 do
		if contains(vm,i) then
			local at=r.i
			local car=readCar(r)
			car.raw=r.s:sub(at+1,r.i)
			v.rides[i]=car
		end
	end
	if not r.bad and r:left()==0 then M.received=v end
end

function M.reset(version,enabled,map)
	M.active,M.last,M.seq,M.blocked,M.parked=enabled,nil,0,false,{}
	world.savedSkins={}
	M.v=M.received and M.received.version==version and M.received or nil
	M.received,M.parts,M.since=nil,nil,nil
	if enabled and (loadedMap~=map or not next(cars)) then loadModels(map) end
end

local function closeToPlayer(player,i)
	local x,y,z=mem.pos(player)
	return {x=x+2.8*math.cos(2.4*i),y=y+2.8*math.sin(2.4*i),z=z,a=angle(player)}
end
local function preload(v)
	for _,car in pairs(v.rides) do
		if cars[car.model] and mem.available(car.model) then
			call('requestModel',car.model)
			for _,id in ipairs(car.upgrades) do
				if id>=1000 and id<=1193 then call('requestVehicleMod',id) end
			end
		end
	end
end

-- Pass spawn coordinates and the original slot numbers to @ZMP_SQUAD.
-- This runs before SURVVER or the random-car generator can start.
local function stageCrew(b,resume)
	local v=M.v
	local n=0
	for i=1,5 do
		local m=v.crew[i]
		local g=b+4*(i-1)
		mem.wi32(g+0x1b20,-1)
		if i<=3 then mem.wi32(b+skins[i],0) end
		if m and not validPed(b,m.model,m.special) then
			-- Never request an absent map model. Restore the actual crew
			-- slot and possessions, preserving the original skin in saves.
			ui.log('ZAMP: missing companion model '..m.model)
			if peds[7] and mem.available(7) then
				m.original={model=m.model,special=m.special}
				m.model,m.special=7,''
			else
				v.crew[i],m=nil,nil
				M.blocked=true
			end
		end
		if m then
			n=n+1
			local p=resume and m.place or closeToPlayer(mem.playerPed(),i)
			-- A seated pedestrian belongs at the car, not inside its mesh
			-- before seating. Let the native thread stand clear until fade.
			if m.car~=0 and resume then
				p={x=p.x+3,y=p.y,z=p.z+0.4,a=p.a}
			end
			mem.wi32(g+0x1b20,m.model)
			mem.wf32(g+0x913c,p.x)
			mem.wf32(g+0x9154,p.y)
			mem.wf32(g+0x916c,p.z)
			mem.wf32(g+0x9184,p.a)
			mem.wi32(g+0xd258,resume and m.stay or 0)
			if i<=3 then
				if m.name~='' then
					mem.wi32(b+skins[i],m.model)
					putText(b+names[i],m.name,16)
				end
				putText(b+0xcc04+8*(i-1),m.special,8)
			end
		end
	end
	preload(v)
	ui.log('=== ZAMP: restoring '..n..' recruits')
	mem.wi32(b+stage,5)
end

local function setVehicle(v,h,p)
	local t=v.place
	local class=mem.u32(p+mem.V_CLASS)
	local auto=class<=2
	local bike=class==9 or class==10
	for _,id in ipairs(v.upgrades) do
		if id>=1000 and id<=1193 and call('hasVehicleModLoaded',id) then
			call('addVehicleMod',h,id)
			call('markVehicleModAsNoLongerNeeded',id)
		end
	end
	mem.setBasis(p,unpack(v.basis))
	mem.setPos(p,t.x,t.y,t.z)
	mem.setVel(p,0,0,0)
	mem.setTurn(p,0,0,0)
	mem.syncRW(p)
	if v.paint>0 and v.paint<=4 then call('giveVehiclePaintjob',h,v.paint-1) end
	call('changeCarColour',h,v.colors[1],v.colors[2])
	for j=1,4 do mem.w8(p+mem.V_COLOR+j-1,v.colors[j]) end
	mem.wf32(p+mem.V_HEALTH,v.hp)
	mem.w32(p+mem.V_LOCK,v.lock)
	-- C_SAVE and PARK_ENGINE both mark restored cars as already checked.
	carCheck.applyChecks(p,bit.band(v.run,1)==1 and 7 or 3)
	updateBits(p+mem.V_FLAGS,0x50,v.run)
	mem.w8(p+0x10,v.flags)
	updateBits(p+4,2,2*v.init)
	mem.wf32(p+5,v.fuel)
	mem.wf32(p+2553,v.power)
	if auto then
		mem.w8(p+0x5a4,v.engine)
		world.applyCarDamage(p,h,v)
	end
	for j=0,(auto and 3 or bike and 1 or -1) do
		local state=v.tyres[j+1]
		if state~=0 then
			if state==1 then call('burstCarTire',h,j) end
			mem.w8(p+(auto and mem.V_WHEEL_AUTO or mem.V_WHEEL_BIKE)+j,state)
		end
	end
end

local function attachGarage(b,i,v,h,p)
	local g,t=b+4*(i-1),v.place
	M.parked[i]={raw=v.raw,model=v.model}
	mem.wi32(g+0x90ac,v.model)
	mem.wi32(g+0x90c4,0)
	mem.wi32(g+0x90dc,1)
	mem.wi32(g+0x90f4,0)
	mem.wi32(g+0x9124,h)
	mem.wf32(g+0x913c,t.x)
	mem.wf32(g+0x9154,t.y)
	mem.wf32(g+0x916c,t.z)
	mem.wf32(g+0x9184,t.a)
	mem.wi32(g+0x919c,v.colors[1])
	mem.wi32(g+0x91b4,v.colors[2])
	mem.wi32(g+0x91cc,math.floor(v.hp))
	-- C_SAVE uses 2 as a request to create motorcycle bags. On cars the
	-- same field records fitted off-road wheels and must stay at 1.
	local class=mem.u32(p+mem.V_CLASS)
	local bike=class==9 or class==10
	mem.wi32(g+0x943c,bike and 1 or 0)
	mem.wi32(g+0x91e4,v.storage~=0 and (bike and 2 or 1) or 0)
	mem.wi32(g+0x91fc,v.hydro)
	mem.wi32(g+0x9214,bit.band(v.flags,2)/2)
	mem.wi32(g+0x922c,bit.band(v.flags,64)/64)
	mem.wf32(g+0x9244,v.fuel)
	applyItems(g,trunkItems,v.items)
	mem.wf32(g+0x92bc,v.can)
	mem.wf32(g+0x931c,v.power)
	mem.wi32(g+0xba30,v.extras[1])
	updateBits(p+11,16,16)
	-- C_SAVE creates the map marker and can now park / stream this car.
	mem.wi32(g+0x9334,1)
end

local function createRide(b,i,v)
	if not cars[v.model] or not mem.available(v.model) then return false end
	if not call('hasModelLoaded',v.model) then
		call('requestModel',v.model)
		call('loadAllModelsNow')
	end
	if not call('hasModelLoaded',v.model) then return false end
	local t=v.place
	local a,c=v.extras[1],v.extras[2]
	call('setCarModelComponents',v.model,a<6 and a or -1,c<6 and c or -1)
	if v.plate:match('^[%w_ %-]+$') then call('customPlateForNextCar',v.model,v.plate) end
	local h=call('createCar',v.model,t.x,t.y,t.z)
	local p=vehicle(h)
	if not p then return false end
	v.h,v.p=h,p
	world.restoredCars[h]=i
	setVehicle(v,h,p)
	if i<=5 then attachGarage(b,i,v,h,p) end
	call('markModelAsNoLongerNeeded',v.model)
	return true
end
local function takeSeat(v,m,ped,h)
	if m.car==0 then return true end
	local car=v.rides[m.car]
	if not car or not car.p or m.seat>8 then return false end
	if m.seat==0 then
		if mem.u32(car.p+mem.V_DRIVER)~=0 then return false end
		call('warpCharIntoCar',h,car.h)
	else
		if m.seat>mem.u8(car.p+mem.V_MAX_PASSENGERS) or mem.u32(car.p+mem.V_PASSENGERS+4*(m.seat-1))~=0 then return false end
		call('warpCharIntoCarAsPassenger',h,car.h,m.seat-1)
	end
	return mem.seatOf(car.p,ped)==m.seat
end
local function applyCrew(b,i,m,p,h)
	local g=b+4*(i-1)
	mem.wf32(p+mem.P_HEALTH,m.hp)
	mem.wf32(p+mem.P_ARMOUR,m.armour)
	mem.wi32(g+0x16a4,m.bleed)
	mem.wi32(g+0x174c,m.satiety)
	mem.wi32(g+0xba48,m.hunger)
	mem.wi32(g+0xd244,m.time)
	mem.wi32(g+0x1974,1)
	applyItems(g,crewItems,m.items)
	mem.wf32(g+0xe758,m.fuel)
	call('removeAllCharWeapons',h)
	for j,g in ipairs(m.guns) do
		if g[1]~=0 and weapons.slot(g[1])==j-1 and weapons.giveTo(h,p,g[1],math.max(1,g[2])) then
			local addr=p+mem.P_WEAPONS+(j-1)*mem.WEAPON_SIZE
			mem.w32(addr+12,g[2])
			mem.w32(addr+8,math.min(g[3],g[2]))
		end
	end
	local active=m.guns[m.active+1]
	if active then call('setCurrentCharWeapon',h,active[1]) end
	mem.wi32(g+0xba8c,m.weapon)
	mem.wi32(g+0xba78,m.melee)
	mem.wi32(g+0xba60,m.reserve)
end

local function crewReady(b)
	for i,m in pairs(M.v.crew) do
		local p=actor(b,i)
		if not p or mem.model(p)~=m.model or mem.i32(b+0x177c+(i-1)*4)==1 then return false end
	end
	return true
end
local function restore(b,resume)
	local v=M.v
	local count,team,seated=0,0,0
	local p=mem.playerPed()
	mem.wi32(b+0xd0e8,v.gas)
	mem.wf32(b+0xd148,v.fuel)
	for i=1,5 do applyTrunk(i,v.rides[i]) end
	for i=1,11 do
		local car=v.rides[i]
		if car then
			if createRide(b,i,car) then count=count+1
			else
				ui.log('ZAMP: missing vehicle model '..car.model)
				M.blocked=true
			end
		end
	end
	if resume then
		if v.car~=0 then
			if not takeSeat(v,v,p,PLAYER_PED) then M.blocked=true end
		else call('setCharHeading',PLAYER_PED,v.angle) end
	end
	for i,m in pairs(v.crew) do
		local ptr,h=actor(b,i)
		if ptr and mem.model(ptr)==m.model then
			applyCrew(b,i,m,ptr,h)
			if m.original then
				m.original.handle=h
				world.savedSkins[i]=m.original
			end
			team=team+1
			if resume then
				if m.car~=0 then
					if takeSeat(v,m,ptr,h) then seated=seated+1 else M.blocked=true end
				else
					local t=m.place
					call('setCharCoordinatesDontWarpGangNoOffset',h,t.x,t.y,t.z)
					mem.setPos(ptr,t.x,t.y,t.z)
					call('setCharHeading',h,t.a)
					mem.syncRW(ptr)
				end
			end
		else
			M.blocked=true
		end
	end
	for _,car in pairs(v.rides) do
		if car.p then
			-- Seating may turn on the engine or close an open door.
			updateBits(car.p+mem.V_FLAGS,0x50,car.run)
			if mem.u32(car.p+mem.V_CLASS)<=2 then world.applyCarDamage(car.p,car.h,car) end
			call('markCarAsNoLongerNeeded',car.h)
		end
	end
	call('restoreCameraJumpcut')
	ui.log(string.format('=== ZAMP: vehicles=%d player=%d/%d crew=%d seated=%d',count,resume and v.car or 0,v.seat,team,seated))
end

function M.start(b,a)
	if not M.active then return end
	M.parked,M.last,M.since={},nil,nil
	world.savedSkins={}
	if not a.pending then
		M.v=nil
		M.blocked=false
		return
	end
	local v=M.v
	if v then
		if v.special~='' and specials[v.special:upper()] then putText(b+0xcbfc,v.special,8) end
		mem.wi32(b+0xcb0c,a.resume and 1 or 2)
	elseif a.resume then
		-- Profiles written before the garage existed should still resume
		-- at their saved point without rolling another starting vehicle.
		M.v={car=0,seat=0,gas=0,fuel=0,angle=0,rides={},crew={}}
		mem.wi32(b+0xcb0c,1)
	else M.v=nil end
end

function M.step(b,a,now)
	if not M.active or not a.pending then return false end
	local phase=mem.i32(b+stage)
	if phase==4 or phase==5 or phase==6 then
		if phase==5 then return true end
		M.since=M.since or now
		if phase==6 and M.v and not crewReady(b) and now-M.since<8000 then return true end
		local ok,err=pcall(phase==4 and stageCrew or restore,b,a.resume)
		if not ok then
			M.blocked=true
			ui.log('ZAMP: garage '..tostring(err))
			if phase==4 then
				for j=0,4 do mem.wi32(b+0x1b20+4*j,-1) end
			end
		end
		if phase==6 and M.blocked then
			ui.say(require('zamp.i18n').t('garage_incomplete'),0xffffb966)
		elseif phase==6 and next(world.savedSkins) then
			ui.say(require('zamp.i18n').t('garage_skin'),0xffffb966)
		end
		mem.wi32(b+stage,phase+1)
		return true
	end
	return M.v~=nil and phase~=7
end
return M
