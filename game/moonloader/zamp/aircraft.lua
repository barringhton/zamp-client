-- A_HUNT in the 81.9e Crazy mission. The driver and his Hunter form a
-- single simulation unit. A remote host can continue with the two live
-- handles only if its own matching script is idle.
local mem = require 'zamp.mem'
local P = require 'zamp.proto'
local match = require 'zamp.match'
local A, nextTry = {}, 0
local idle = {[0x1a4c7e]=true, [0x1a4efb]=true, [0x1a4f5e]=true}
local flying = {[0x1a55ea]=0, [0x1a6004]=1, [0x1a6d71]=1}
local resume, release = 0x1a54a1, 0x1a586d

local function slot(c, d)
	local b = mem.scmBase()
	if b==0 or mem.u32(b+resume)~=0x7c07077a or mem.u32(b+release)~=0x000400d6
		or mem.u32(b+0x1a55e6)~=0x00040001 or mem.u32(b+0x1a4efb)~=0x070400d6
		or mem.i32(b+0xc2b0)~=0 then return end
	local sc,n = mem.u32(mem.ACTIVE_SCRIPTS),0
	while sc~=0 and n<4000 do
		if mem.u32(sc+8)==0x75685f61 and mem.u16(sc+12)==0x746e then
			local i, ip, depth = mem.i32(sc+0xa4),mem.u32(sc+20)-b,mem.u16(sc+0x38)
			if i>=-1 and i<=4 then
				local addr = b+0x377c+4*i
				local h = mem.i32(addr)
				if not c and depth==0 and idle[ip] and (h<=0 or not mem.fromHandle(mem.PED_POOL,mem.PED_SIZE,h)) then
					return sc,addr
				elseif c and flying[ip]==depth and d.handle==h and c.handle==mem.i32(sc+0x9c) then
					return sc,addr
				end
			end
		end
		sc,n = mem.u32(sc),n+1
	end
end

function A.pair(c,d,valid)
	return c and c.kind==P.VEH and c.model==425 and c.copy and c.made and not c.adopted and not c.claiming and valid(c)
		and d and d.kind==P.PED and d.copy and d.made and not d.adopted and d.owner==c.owner and valid(d)
		and d.spawn and d.spawn:byte(1)==27 and d.spawn:byte(2)==0 and not d.deadDone
		and mem.u32(c.ptr+mem.V_DRIVER)==d.ptr and mem.pedInCar(d.ptr)==c.ptr
end

function A.poll(W,net,valid,now)
	if now<nextTry or not match.isHost() then return end
	nextTry = now+250
	for _,c in pairs(W.ents) do
		if c.kind==P.VEH and c.model==425 and c.copy and c.made and valid(c) and not c.loan
			and W.players[c.owner] and W.players[c.owner].paused then
			local d = W.byPtr[mem.u32(c.ptr+mem.V_DRIVER)]
			local car = c.samples and c.samples[#c.samples]
			local man = d and d.samples and d.samples[#d.samples]
			if car and car.hp>250 and man and man.hp>0 and man.car==c.id and man.seat==0 and A.pair(c,d,valid) then
				if now<(c.airPending or 0) or not slot() then return end
				c.airPending = now+1000
				net:sendReliable(P.AIR,P.writer(16):u32(c.id):u32(d.id):u32(16777216*P.VEH+c.handle)
					:u32(16777216*P.PED+d.handle):string())
				return
			end
		end
	end
end

function A.available() return slot() end

function A.attach(sc,addr,c,d,call)
	-- Resume after creation and paint selection. The native mission starts
	-- the rotors, assigns the pilot, tracks one blip and chooses its targets.
	call('setCharProofs',d.handle,true,true,true,true,true)
	mem.wf32(d.ptr+mem.P_MAXHP,7000)
	mem.wi32(sc+0x9c,c.handle)
	mem.wi32(addr,d.handle)
	mem.w32(sc+20,mem.scmBase()+resume)
end

function A.release(c,d)
	local sc = slot(c,d)
	if not sc then return end
	-- Discard a pending target search, then let the original marker and
	-- faction counters retire without deleting either network body.
	mem.w16(sc+0x38,0)
	mem.w32(sc+20,mem.scmBase()+release)
end

return A
