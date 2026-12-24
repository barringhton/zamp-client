-- Personal quest state for Survival and Escape. Only known numeric fields
-- are copied. Script handles and a running mission never cross sessions.
local ffi = require 'ffi'
local mem = require 'zamp.mem'
local J = {}
local ini = ffi.load('kernel32')
ffi.cdef[[
int __stdcall WritePrivateProfileStringA(const char*,const char*,const char*,const char*);
]]
local function path() return getGameDirectory()..'\\data\\zamp_sur.set' end

local checkpoints,quests={},{}
for i=1,14 do checkpoints[i]='MQ'..i..'_CHECKPOINT' end
for _,k in ipairs({'OOS_CHECKPOINT','MQ4_CARS_DONE','MQ4_CARS_ROOT','MQ4_GUNS_DONE','MQ4_GUNS_ROOT'}) do
	checkpoints[#checkpoints+1]=k
end
for _,block in ipairs({{'OT',8},{'LV',4},{'BC',3},{'TR',3},{'SF',22},{'WS',1},{'FC',4},{'RC',4},{'LS',9}}) do
	for i=1,block[2] do quests[#quests+1]=block[1]..'Q'..i..'GT' end
end
assert(#checkpoints==19 and #quests==58)

-- CAMP1_RESPECT..CAMP15_RESPECT, good and bad karma. The main mission
-- flags are aliases of WEAPON_DAMAGE, in a non-consecutive story order.
local reputation={}
for i=0,14 do reputation[#reputation+1]=0x8a08+i*4 end
reputation[16],reputation[17]=0xd4d4,0xcb38
local missions={}
for i,n in ipairs({8,9,10,11,12,13,15,14,16,21,20,19,18,17}) do missions[i]=0x3e5c+n*4 end
local flags={0xd56c,0xd578,0xc690}
-- Current-run statistics shown by STATS, separate from account totals.
local totals={0xf100,0xd408,0xd414,0xe508,0xe59c,0xf10c,0xe63c,0xe6d8,
	0xe7b0,0xe7ac,0xe73c,0xefbc,0xeff0,0xf038,0xf010,0xf134}

local function readIni()
	local f=io.open(path(),'rb')
	if not f then return end
	local rows={SCR={},SRV={}}
	local t
	for line in f:lines() do
		local section=line:match('^%[([%w_]+)%]')
		if section then t=rows[section]
		elseif t then
			local key,v=line:match('^([%w_]+)%s*=%s*(%d+)')
			if key then t[key]=tonumber(v) end
		end
	end
	f:close()
	return rows
end

function J.read(r)
	local present=r:u8()
	local j={globals={},SCR={},SRV={}}
	for i=1,15 do j.globals[reputation[i]]=r:i16() end
	for i=0,14 do j.globals[0x5c78+4*i]=math.min(1,r:u8()) end
	for i=16,17 do j.globals[reputation[i]]=r:i16() end
	for _,off in ipairs(missions) do j.globals[off]=math.min(8,r:u8()-1) end
	for _,off in ipairs(flags) do j.globals[off]=math.min(1,r:u8()) end
	for _,k in ipairs(checkpoints) do j.SCR[k]=r:u8() end
	for _,k in ipairs(quests) do j.SRV[k]=math.min(3,r:u8()) end
	for _,off in ipairs(totals) do j.globals[off]=math.min(2147483647,r:u32()) end
	if not r.bad and present==1 then return j end
end

function J.restore(b,j)
	if not j then return end
	for off,n in pairs(j.globals) do mem.wi32(b+off,n) end
	local rows=readIni()
	for _,section in ipairs({'SCR','SRV'}) do
		for k,n in pairs(j[section]) do
			if not rows or rows[section][k]~=n then
				ini.WritePrivateProfileStringA(section,k,tostring(n),path())
			end
		end
	end
end

function J.write(w,b)
	local t=readIni()
	if not t or t.SCR.MQ1_CHECKPOINT==nil or t.SRV.LSQ9GT==nil then return end
	w:u8(1)
	for i=1,15 do w:i16(mem.i32(b+reputation[i])) end
	for i=0,14 do w:u8(mem.i32(b+0x5c78+4*i)==1 and 1 or 0) end
	for i=16,17 do w:i16(mem.i32(b+reputation[i])) end
	for _,off in ipairs(missions) do w:u8(math.min(9,math.max(0,mem.i32(b+off)+1))) end
	for _,off in ipairs(flags) do w:u8(mem.i32(b+off)==1 and 1 or 0) end
	for _,k in ipairs(checkpoints) do w:u8(math.min(255,t.SCR[k] or 0)) end
	for _,k in ipairs(quests) do w:u8(math.min(3,t.SRV[k] or 0)) end
	for _,off in ipairs(totals) do w:u32(math.max(0,mem.i32(b+off))) end
end
return J
