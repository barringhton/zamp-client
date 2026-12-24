-- The player's group of real players (server group.go): a radar blip in the
-- player's colour for every other member, anywhere on the map, like SA-MP.
--
-- Blips are made by calling CRadar directly: in Zombie Andreas every blip
-- opcode (0187, 018A, 02A8) faults inside the limit adjuster's hooks when a
-- MoonLoader script calls it. The limit adjuster also moved the radar trace
-- array, so its address is read from GetActualBlipArrayIndex.

local ffi = require 'ffi'
local proto = require 'zamp.proto'
local mem = require 'zamp.mem'
local names = require 'zamp.names'
local scripttext = require 'zamp.scripttext'

local M = {}

local BLIP_COORD, DISPLAY_BLIP = 4, 2
local SIZE = 3
local DEAD = 2
local TRACE_SIZE = 0x28

local setCoordBlip = ffi.cast('int(__cdecl*)(int, float, float, float, int, int, const char*)', 0x583820)
local clearBlip = ffi.cast('void(__cdecl*)(int)', 0x587CE0)
local getActualBlipIdx = ffi.cast('int(__cdecl*)(int)', 0x582870)

local trace
local function traceArray()
	if trace then return trace end
	trace = 0xBA86F0
	local f = 0x582870
	for k = 0, 0x30 do
		if mem.u8(f + k) == 0x66 and mem.u8(f + k + 1) == 0x3B and mem.u8(f + k + 2) == 0x8A then
			trace = mem.u32(f + k + 3) - 0x14
			break
		end
	end
	return trace
end

-- members[id] = {x, y, z, hp, flags, blip}
M.members = {}

local MAX_BLIP_INDEX = 4096

local function validCoord(x, y, z)
	return type(x) == 'number' and type(y) == 'number' and type(z) == 'number'
		and x == x and y == y and z == z
		and math.abs(x) < 20000 and math.abs(y) < 20000 and math.abs(z) < 20000
end

local function entry(blip)
	return traceArray() + (blip % 65536) * TRACE_SIZE
end

local function alive(blip)
	if type(blip) ~= 'number' or blip <= 0 or blip ~= blip then return false end
	local idx = blip % 65536
	if idx < 0 or idx >= MAX_BLIP_INDEX then return false end
	local a = entry(blip)
	return mem.u8(a + 0x25) % 4 >= 2 and mem.u16(a + 0x14) == math.floor(blip / 65536)
end

local function drop(m)
	if alive(m.blip) then pcall(clearBlip, m.blip) end
	m.blip = nil
end

-- Safe CRadar coord blips (avoids FLA opcode faults on 0187/018A).
function M.setBlip(x, y, z, col, size, display)
	if not validCoord(x, y, z) then return nil end
	local ok, b = pcall(setCoordBlip, BLIP_COORD, x, y, z, 0, display or DISPLAY_BLIP, 'zamp')
	if not ok or type(b) ~= 'number' or b <= 0 or (b % 65536) >= MAX_BLIP_INDEX then return nil end
	local a = entry(b)
	mem.w32(a, col or 0xFFFFFFFF)
	mem.wf32(a + 8, x)
	mem.wf32(a + 12, y)
	mem.wf32(a + 16, z)
	mem.w16(a + 0x1C, size or 2)
	return b
end

function M.moveBlip(b, x, y, z, col, size)
	if not validCoord(x, y, z) then return b end
	if not alive(b) then return M.setBlip(x, y, z, col, size) end
	local a = entry(b)
	if col then mem.w32(a, col) end
	mem.wf32(a + 8, x)
	mem.wf32(a + 12, y)
	mem.wf32(a + 16, z)
	if size then mem.w16(a + 0x1C, size) end
	return b
end

function M.clearBlip(b)
	if alive(b) then pcall(clearBlip, b) end
end

-- Palette mapping for synced CRadar entity blips (1=red enemy, 2=green ally,
-- 3=yellow/orange, 4=purple, 5=blue, 6=cyan, 7=white).
M.BLIP_RGBA = {
	[1] = 0xE02020FF,
	[2] = 0x20D040FF,
	[3] = 0xFFD020FF,
	[4] = 0xD040FFFF,
	[5] = 0x3080FFFF,
	[6] = 0x30D8FFFF,
	[7] = 0xE8E8E8FF,
}

local function classifyBlipCol(c)
	-- Stock GTA SA palette indices (0..7)
	if c == 0 then return 1
	elseif c == 1 then return 2
	elseif c == 2 or c == 5 then return 5
	elseif c == 3 then return 7
	elseif c == 4 then return 3
	elseif c == 6 then return 4
	elseif c < 0x100 then return 1
	end
	-- Custom RGBA (stored in CRadar as 0xRRGGBBAA)
	local r = math.floor(c / 16777216) % 256
	local g = math.floor(c / 65536) % 256
	local b = math.floor(c / 256) % 256
	if r >= 160 and g < 110 and b < 110 then return 1 end -- red (enemy)
	if g >= 150 and r < 110 and b < 110 then return 2 end -- green (ally)
	if r >= 180 and g >= 140 and b < 110 then return 3 end -- yellow/orange
	if r >= 140 and b >= 140 and g < 110 then return 4 end -- purple/magenta
	if b >= 160 and r < 110 and g < 130 then return 5 end -- blue
	if g >= 150 and b >= 150 and r < 110 then return 6 end -- cyan
	return 7
end

-- Read the pause-menu map waypoint (right-click target marker) safely through
-- FLA's relocated CRadar::ms_RadarTrace (MoonLoader's getTargetBlipCoordinates
-- reads the hardcoded pre-FLA address and returns nil in Zombie Andreas).
function M.getTargetBlip()
	local base = traceArray()
	if not base or base == 0 then return nil end
	local idx = mem.i32(0xBA6748 + 0x2C) -- FrontEndMenuManager.m_nTargetBlipIndex (verified at 0x5775D2)
	if idx > 0 then
		local ok, slot = pcall(getActualBlipIdx, idx)
		if ok and slot and slot >= 0 and slot < MAX_BLIP_INDEX then
			local a = base + slot * TRACE_SIZE
			local x, y, z = mem.f32(a + 0x08), mem.f32(a + 0x0C), mem.f32(a + 0x10)
			if validCoord(x, y, z) and (math.abs(x) > 0.1 or math.abs(y) > 0.1) then
				return x, y, idx
			end
		end
	end
	for i = 0, 511 do
		local a = base + i * TRACE_SIZE
		if mem.u8(a + 0x26) == 41 and (mem.u8(a + 0x25) % 4) >= 1 then -- RADAR_SPRITE_WAYPOINT
			local x, y, z = mem.f32(a + 0x08), mem.f32(a + 0x0C), mem.f32(a + 0x10)
			if validCoord(x, y, z) and (math.abs(x) > 0.1 or math.abs(y) > 0.1) then
				return x, y, 0
			end
		end
	end
	return nil
end

function M.clearTargetBlip()
	local idx = mem.i32(0xBA6748 + 0x2C)
	if idx > 0 then
		pcall(clearBlip, idx)
		mem.wi32(0xBA6748 + 0x2C, 0)
	end
end

-- Scan CRadar::ms_RadarTrace for active car (type 1) and char (type 2) blips.
-- Encoded byte: bits 0..3 = colorClass, bits 4..5 = size (1..3),
-- bit 6 (0x40) = 3D floating triangle (disp 1 or 3), bit 7 (0x80) = minimap blip (disp 2 or 3).
function M.scanEntityBlips(carsOut, pedsOut)
	for k in pairs(carsOut) do carsOut[k] = nil end
	for k in pairs(pedsOut) do pedsOut[k] = nil end
	local base = traceArray()
	if not base or base == 0 then return end
	for i = 0, 511 do
		local a = base + i * TRACE_SIZE
		local disp = mem.u8(a + 0x25) % 4
		if disp >= 1 then
			local btype = mem.u8(a + 0x24)
			if btype == 1 or btype == 2 then
				local h = mem.i32(a + 4)
				if h > 0 then
					local sz = mem.u16(a + 0x1C)
					if sz < 1 then sz = 1 elseif sz > 3 then sz = 3 end
					local code = sz * 16 + classifyBlipCol(mem.u32(a))
					if disp == 1 or disp == 3 then code = code + 64 end
					if disp == 2 or disp == 3 then code = code + 128 end
					if btype == 1 then carsOut[h] = code else pedsOut[h] = code end
				end
			end
		end
	end
end

local fragments,lastSnapshot
function M.onGroup(rd)
	local count = rd:u8()
	if count==255 then
		local seq,idx,n=rd:u32(),rd:u8(),rd:u8()
		if rd.bad or n<2 or n>12 or idx>=n or rd:left()>1179 then return end
		if fragments and seq~=fragments.seq and (seq-fragments.seq)%4294967296>=2147483648 then return end
		if not fragments or fragments.seq~=seq then fragments={seq=seq,n=n,got=0} end
		if n~=fragments.n or fragments[idx+1] then return end
		fragments[idx+1]=rd:bytes(rd:left())
		fragments.got=fragments.got+1
		if fragments.got<n then return end
		rd=proto.reader(table.concat(fragments))
		count=rd:u8()
	end
	fragments=nil
	if rd.bad or count>64 or rd:left()<4 then return end
	local seen, order = {}, {}
	for _ = 1, count do
		local id = rd:u16()
		local x, y, z = rd:f32(), rd:f32(), rd:f32()
		local hp, flags = rd:u16(), rd:u8()
		local ar, pct, tier = rd:u8(), rd:u16(), rd:u8()
		if rd.bad then return end
		if seen[id] or not validCoord(x,y,z) then return end
		local m = {}
		m.x, m.y, m.z = x, y, z
		m.hp, m.flags = hp, flags
		m.ar, m.pct, m.tier = ar, pct, tier
		m.squad = nil
		seen[id] = m
		order[#order + 1] = id
	end
	if rd:left() > 0 then
		for _, id in ipairs(order) do
			if rd:left() < 1 then return end
			local sn = rd:u8()
			if sn>8 then return end
			local sq = {}
			for _ = 1, math.min(sn, 8) do
				local skey, spct, stier = rd:str(), rd:u16(), rd:u8()
				if rd.bad then return end
				if skey and #skey<=8 and skey:match('^[%w_]+$') then
					sq[#sq + 1] = {key = skey, pct = spct, tier = stier}
				elseif skey and #skey<=17 and skey:match('^![^%c~]+$') then
					sq[#sq+1]={key=string.format('ZQ%X_%d',id,#sq),name=skey:sub(2),pct=spct,tier=stier}
				end
			end
			seen[id].squad = sq
		end
	end
	local seq=rd:u32()
	if rd.bad or rd:left()~=0 then return end
	if lastSnapshot and (seq==lastSnapshot or (seq-lastSnapshot)%4294967296>=2147483648) then return end
	lastSnapshot=seq
	for id, m in pairs(M.members) do
		if seen[id] then seen[id].blip=m.blip else drop(m) end
	end
	M.members=seen
end

local function rgba(color, dead)
	if dead then return 0x808080FF end
	return (color % 0x1000000) * 256 + 0xFF
end

-- The personal waypoint stays in place. The group has just one
-- temporary meeting point, refreshed or replaced by each FM message.
local meeting
function M.onMeet(rd)
	local x,y,z,expires=rd:f32(),rd:f32(),rd:f32(),rd:u32()
	if rd.bad or not validCoord(x,y,z) then return end
	meeting={x=x,y=y,z=z,expires=expires,blip=meeting and meeting.blip}
end

local function radioStep(ready,serverNow,net)
	local grouped=next(M.members)~=nil
	if meeting then
		local left=(meeting.expires-serverNow+2147483648)%4294967296-2147483648
		if not grouped or left<=0 then
			drop(meeting)
			meeting=nil
		elseif ready then
			meeting.blip=M.moveBlip(meeting.blip,meeting.x,meeting.y,meeting.z,0xFFCE33FF,5)
		else drop(meeting) end
	end
	if not ready or not net then return end
	local b=mem.scmBase()
	if b==0 then return end
	local panel=mem.i32(b+0xca18)
	if panel==0 and grouped then mem.wi32(b+0xca18,49)
	elseif panel==49 and not grouped then mem.wi32(b+0xca18,0) end
	if mem.i32(b+0xca1c)==48 then
		mem.wi32(b+0xca1c,0)
		local x,y=M.getTargetBlip()
		local payload=x and proto.writer(8):f32(x):f32(y):string() or ''
		net:sendReliable(proto.MEET,payload)
	end
end

-- Every frame: a streamed member is where its copy ped is, a far one where
-- the server last saw it.
function M.step(players, ents, inWorld, serverNow, net)
	local ready = inWorld and mem.playerPed() ~= 0
	radioStep(ready,serverNow,net)
	for id, m in pairs(M.members) do
		if not ready then
			drop(m)
		else
			local x, y, z = m.x, m.y, m.z
			local r = ents[id]
			if r and r.ptr and r.ptr ~= 0 and r.made and r.kind == 1 and r.handle
				and mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, r.handle) == r.ptr then
				local px,py,pz = mem.pos(r.ptr)
				-- Smooth small differences, but never pin a blip to a stale
				-- ped left behind when the game was out of focus.
				if validCoord(px,py,pz) and (px-x)^2+(py-y)^2+(pz-z)^2<15^2 then
					x,y,z=px,py,pz
				end
			end
			if not validCoord(x, y, z) then
				drop(m)
			else
				local p = players[id]
				local col = rgba(p and p.color or 0xFFFFFFFF, (m.flags or 0) % 4 >= DEAD)
				m.blip = M.moveBlip(m.blip, x, y, z, col, SIZE)
			end
		end
	end
end

-- Zombie Andreas's squad list under the weapon icon (thread hud_sys, from
-- 0x110830): the player's line, then one line per squad member 10 units
-- lower. The player's percent is health * 6 plus armour * 5.3 (times a
-- difficulty factor), coloured by that sum and divided by a mode factor;
-- the difficulty differs per game, so every game computes its own line and
-- the server hands it to the group (STATUS).
--
-- MoonLoader's displayText queues nothing in this game, so the lines are
-- copies of the list's own last name and percent lines of this frame
-- (scripttext.lua; colour +8, x +0x2C, y +0x30, GXT key +0x34, number +0x3C):
-- same font, size and outline, and nothing is drawn when Zombie Andreas does
-- not draw its list.
local ARMOUR_MULT = {[1] = 1.15, [2] = 1.295, [3] = 1.45}
local DIVISOR = {[0] = 10.56, 12.66, 13.68, 15.3}
local TIER_RGB = {{180, 10, 10}, {210, 230, 55}, {114, 229, 14}, {20, 100, 232}}
local LIST_X, LIST_Y0, LIST_Y = 56444, 56448, 56464
local LINES, LINE_SIZE, LINE_COUNT, LINE_MAX = 0xA913E8, 0x44, 0xA44B68, 96
local PCT_KEY = 'DISP3'

function M.ownStatus()
	local b, p = mem.scmBase(), mem.playerPed()
	if b == 0 or p == 0 then return nil end
	local g = function(o) return mem.i32(b + o) end
	local hp = math.floor(mem.f32(p + mem.P_HEALTH))
	local ar = math.floor(mem.f32(p + mem.P_ARMOUR))
	if g(52756) == 1 then ar = 0 end
	local diff = g(35136)
	local a = math.floor(ar * 5.3)
	if ARMOUR_MULT[diff] then a = math.floor(a * ARMOUR_MULT[diff]) end
	local raw = hp * 6 + a
	local tier = raw < 300 and 1 or raw < 700 and 2 or raw < 1057 and 3 or 4
	local div
	if g(49804) == 1 and g(54632) == 1 then div = 10.56
	elseif g(49800) == 1 then div = 8.4
	elseif g(49796) == 1 then div = 15.3
	else div = DIVISOR[diff] or 10.56 end
	return math.max(0, math.floor(raw / div + 0.5)), tier
end

local shownKeys = {}

local function lineKey(e)
	return ffi.string(ffi.cast('const char*', e + 0x34), 8):match('^[^%z]*')
end

-- The name and percent lines queued this frame at height y.
local function listLine(n, y)
	local name, pct
	for i = 0, n - 1 do
		local e = LINES + i * LINE_SIZE
		if math.abs(mem.f32(e + 0x30) - y) < 0.01 then
			if lineKey(e) == PCT_KEY then pct = e elseif not name then name = e end
		end
	end
	return name, pct
end

local function rgbToTier(r, g, b)
	if b > 170 then return 4 end
	if g > 140 and r < 140 then return 3 end
	if g > 140 then return 2 end
	return 1
end

-- Local player's ACTUAL NPC squadmates read directly from HUD_SYS's queued rows
-- (LIST_Y0 + 10 .. LIST_Y): exact ZA GXT name keys, exact HP%, never random street NPCs.
function M.ownSquad()
	local list = {}
	local b = mem.scmBase()
	if b == 0 then return list end
	local n = mem.u16(LINE_COUNT)
	if n == 0 or n >= LINE_MAX then return list end
	local y0 = mem.f32(b + LIST_Y0)
	local yEnd = mem.f32(b + LIST_Y)
	if yEnd <= y0 + 1 then return list end
	local y = y0 + 10
	while y <= yEnd + 0.5 and #list < 8 do
		local nameE, pctE = listLine(n, y)
		if nameE and pctE then
			local k = lineKey(nameE)
			if k and #k > 0 and k:sub(1, 2) ~= 'ZP' then
				local pct = math.max(0, math.min(65535, mem.i32(pctE + 0x3C)))
				local tier = rgbToTier(mem.u8(pctE + 8), mem.u8(pctE + 9), mem.u8(pctE + 10))
				list[#list + 1] = {k, pct, tier}
			end
		end
		y = y + 10
	end
	return list
end

local function queue(template, x, y, rgb, key, number)
	local e = scripttext.add(template)
	if not e then return end
	mem.w8(e + 8, rgb[1])
	mem.w8(e + 9, rgb[2])
	mem.w8(e + 10, rgb[3])
	mem.wf32(e + 0x2C, x)
	mem.wf32(e + 0x30, y)
	if key and #key<=8 then
		ffi.fill(ffi.cast('void*', e + 0x34), 8)
		ffi.copy(ffi.cast('void*', e + 0x34), key, #key)
	end
	if number then mem.wi32(e + 0x3C, number) end
	return e
end

-- Every frame, from the script thread, after hud_sys queued its list: the
-- group's players below its last line.
function M.drawSquad(players)
	local b = mem.scmBase()
	if b == 0 or next(M.members) == nil then return end
	local n = mem.u16(LINE_COUNT)
	if n == 0 or n >= LINE_MAX then return end
	local y = mem.f32(b + LIST_Y)
	local nameT, pctT = listLine(n, y)
	if not nameT or not pctT then return end
	-- the list measures names its own way; scale ours like the player's line
	local scale = 1
	local own, ownPct = listLine(n, mem.f32(b + LIST_Y0))
	if own and ownPct then
		local w = getStringWidth(lineKey(own))
		if w and w > 0 then scale = (mem.f32(ownPct + 0x2C) - mem.f32(own + 0x2C)) / w end
	end
	local x = mem.f32(b + LIST_X)
	-- In hold mode, wave counters sit right below the 4-person squad list; place
	-- /group teammates in a clean column to the left with explicit non-overlapping % positions.
	local isHold = mem.i32(b + 50872) == 1
	if isHold then
		x = math.max(120, x - 145)
		y = mem.f32(b + LIST_Y0) - 10
	end
	local ids = {}
	for id in pairs(M.members) do ids[#ids + 1] = id end
	table.sort(ids)
	for _, id in ipairs(ids) do
		local m, p = M.members[id], players[id]
		local key = 'ZPG' .. (id % 10000)
		local nick = names.gxt(p and p.nick or '?')
		if shownKeys[key] ~= nick then
			setGxtEntry(key, nick)
			shownKeys[key] = nick
		end
		local dead = (m.flags or 0) % 4 >= DEAD
		y = y + 10
		local grey = dead and 128 or 225
		queue(nameT, x, y, {grey, grey, grey}, key)
		local w = (getStringWidth(key) or 0) * scale
		local pctX = isHold and (x + 82) or (x + w)
		local rgb = dead and TIER_RGB[1] or TIER_RGB[m.tier] or TIER_RGB[3]
		local pe = queue(pctT, pctX, y, rgb, nil, dead and 0 or (m.pct or 0))
		if isHold and pe then mem.w8(pe + 0x22, 0) end
		if not dead and m.squad and #m.squad > 0 then
			for _, sq in ipairs(m.squad) do
				local skey = sq.key
				if sq.name and #skey<=8 and shownKeys[skey]~=sq.name then
					setGxtEntry(skey,sq.name)
					shownKeys[skey]=sq.name
				end
				if skey and #skey > 0 and #skey<=8 then
					local sw = getStringWidth(skey)
					if sw and sw > 0 then
						y = y + 10
						queue(nameT, x + 6, y, {195, 215, 235}, skey)
						local spx = isHold and (x + 82) or (x + 6 + sw * scale)
						local spe = queue(pctT, spx, y, TIER_RGB[sq.tier] or TIER_RGB[3], nil, sq.pct)
						if isHold and spe then mem.w8(spe + 0x22, 0) end
					end
				end
			end
		end
	end
end

function M.clear()
	if meeting then drop(meeting); meeting=nil end
	fragments,lastSnapshot=nil,nil
	for id, m in pairs(M.members) do
		drop(m)
		M.members[id] = nil
	end
	for key in pairs(shownKeys) do clearGxtEntry(key) end
	shownKeys = {}
end

function M.reset()
	M.clear()
end

return M
