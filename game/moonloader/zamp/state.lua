-- World facts shared through the server (server/state.go): the SCM globals
-- that define Zombie Andreas's world, such as camp traders and parking slots.
--
-- Zombie Andreas generates them from random numbers when a run starts, and
-- again after every death. Right after that the server's world is put back
-- over the generated one ("settling"), and whatever the world does not have
-- yet is offered as a seed. During play every change here is reported and
-- the others' changes are written in.

local ffi = require 'ffi'
local bit = require 'bit'
local P = require 'zamp.proto'
local mem = require 'zamp.mem'
local log = require('zamp.ui').log

local M = {}

local SETTLE_MS = 8000  -- generation is over well within this after a (re)start
local POLL_MS = 250
local BURST = 1 / 3     -- this share changing at once is a regeneration, not play

local net
local offs = {}         -- shared offsets
local world = {}        -- offset -> the world's value
local last = {}         -- offset -> value last seen here
local settleUntil, pollAt = 0, 0
local live = false
local wasIn = false
local fields = {}
local canAck, prepared, waiting = false, false, nil
local parkingGate, parkingPending = false, false
local PARKING = 0x67d0 -- PARK_CAR_CREATED[0], the unused slot before car 1
M.groups = {}

function M.init(n) net = n end

function M.newRound()
	prepared, waiting, live, wasIn, pollAt = false, nil, false, false, 0
	parkingPending = false
end

function M.reset()
	M.newRound()
	fields, canAck = {}, false
	parkingGate = false
	offs, world, last, M.groups = {}, {}, {}, {}
	settleUntil, pollAt = 0, 0
	live, wasIn = false, false
end

local function scmSize()
	local f = io.open(getGameDirectory() .. '\\data\\script\\main.scm', 'rb')
	if not f then return 0 end
	local n = f:seek('end')
	f:close()
	return n or 0
end

local function globals()
	return ffi.cast('int32_t *', mem.scmBase())
end

-- PARK_C writes the local pool handle at 0x5F24, then releases the car
-- to the engine. Only the slot number has meaning in another game.
local PARK_HANDLE = 0x5f24
function M.parkingAnchor(handle)
	if not parkingGate or mem.scmBase() == 0 then return end
	local g = globals()
	for i = 1, 109 do
		if g[PARKING/4+i] == 1 and g[PARK_HANDLE/4+i] == handle then
			return PARK_HANDLE*256 + i
		end
	end
end

function M.settle(now)
	settleUntil = math.max(settleUntil, now + SETTLE_MS)
	live = false
end

function M.onDef(rd, now)
	local size, n = rd:u32(), rd:u8()
	local groups = {}
	for _ = 1, n do
		local name, base, count = rd:str(), rd:u32(), rd:u16()
		groups[#groups + 1] = {name = name, base = base, count = count}
	end
	if rd.bad then return end
	M.reset()
	canAck = rd:left() > 0 and bit.band(rd:u8(), 8) ~= 0
	local here = scmSize()
	-- The 81.9e launcher appends native session code after the globals.
	-- The 10 KiB section has exactly the same world layout as the 8 KiB
	-- one. Keep the existing wire and save identifier for both clients.
	parkingGate = here == 7968232 + 10240
	local sameLayout = parkingGate and size == 7968232 + 8192
	if here ~= size and not sameLayout then
		log(string.format('общий мир выключен: main.scm %d байт, сервер знает %d', here, size))
		return
	end
	M.groups = groups
	for _, g in ipairs(groups) do
		for i = 0, g.count - 1 do
			local off = g.base + i * 4
			offs[#offs + 1] = off
			fields[off] = g.name
		end
	end
	M.settle(now)
end

local function applicable(off, v)
	local name = fields[off]
	if not name then return false end
	if v > 0 and (name == 'trader.model' or name == 'park.model' or name:match('^camp%.model')) then
		return mem.available(v)
	end
	return true
end

function M.onState(rd, now)
	local flags, n = rd:u8(), rd:u16()
	if rd.bad or rd:left() ~= 8*n then return end
	if bit.band(flags, 8) ~= 0 then waiting = nil end
	if bit.band(flags, 1) ~= 0 then world, last = {}, {} end
	if bit.band(flags, 4) ~= 0 then
		world, last = {}, {}
		M.settle(now)
	end
	local g = (live or wasIn or prepared) and mem.scmBase() ~= 0 and globals()
	for _ = 1, n do
		local off, v = rd:u32(), rd:i32()
		if rd.bad then return end
		if applicable(off, v) then
			world[off] = v
			if g then
				if parkingGate and v == 0 and fields[off] == 'park.model' and g[off / 4] > 0 then
					-- The driver may be in another game. Retire our reference too,
					-- or PARK_C destroys the taken car once it is 230 m away.
					local i = (off - 0x698c) / 4
					if i > 0 and i < 110 then g[PARKING/4+i] = 0 end
				end
				g[off / 4] = v
				if live or prepared then last[off] = v end
			end
		end
	end
end

local function send(flags, list, barrier)
	local i = 1
	while i <= #list do
		local j = math.min(#list, i + 139)
		local extra = barrier and j == #list and 8 or 0
		local w = P.writer(16 + (j - i + 1) * 8):u8(flags + extra):u16(j - i + 1)
		for k = i, j do w:u32(list[k][1]):u32(list[k][2]) end
		net:sendReliable(P.STATE, w:string())
		i = j + 1
	end
end

-- What the world lacks and this game has generated: a group still all zero
-- is not generated yet and waits.
local function seeds(g, parking)
	local out = {}
	for _, gr in ipairs(M.groups) do
		local some, any = {}, false
		for i = 0, gr.count - 1 do
			local off = gr.base + i * 4
			local v = g[off / 4]
			if v ~= 0 then any = true end
			if world[off] == nil then some[#some + 1] = {off, v} end
		end
		if any and (parking == nil or parking == (gr.name:sub(1,5) == 'park.')) then
			for _, s in ipairs(some) do
				out[#out + 1] = s
				world[s[1]] = s[2]
				last[s[1]] = s[2]
			end
		end
	end
	return out
end

-- GMD_SRV is at the native spawn point, before CAMP and TRADER.
-- Apply the roster while no local handles exist. For a populated world
-- this is a single pass, with no round trip. A genuinely new world first
-- resolves concurrent random seeds on the reliable channel.
function M.prepare(now)
	if #offs == 0 or mem.scmBase() == 0 then return true end
	if not prepared then
		prepared = true
		local g = globals()
		local have = 0
		for _, off in ipairs(offs) do
			local v = world[off]
			if v ~= nil then
				g[off / 4] = v
				have = have + 1
			end
			last[off] = v
		end
		-- Parking settings are rolled separately, after the player spawns.
		local seed = seeds(g, false)
		if #seed > 0 then
			if canAck then waiting = now + 4200 end
			send(1, seed, canAck)
		end
		log(string.format('=== ZAMP: pre-spawn world=%d seed=%d', have, #seed))
	end
	if waiting and now < waiting then return false end
	waiting = nil
	return true
end

-- PARK_C rolls models and even the location of some slots. Never publish
-- that local reroll as a change to an already populated street. In an
-- empty world, wait for the same seed acknowledgement used for camps.
local function prepareParking(base, now)
	if not parkingGate or base == 0 or mem.i32(base+PARKING) ~= -1 then return false end
	if waiting and now < waiting then return true end
	local g = globals()
	if not parkingPending and #offs > 0 then
		local seed = seeds(g, true)
		if #seed > 0 then
			send(1, seed, canAck)
			if canAck then
				parkingPending, waiting = true, now + 4200
				return true
			end
		end
	end
	for _, off in ipairs(offs) do
		local v = world[off]
		if v ~= nil and fields[off]:sub(1,5) == 'park.' then
			g[off/4], last[off] = v, v
		end
	end
	parkingPending, waiting = false, nil
	mem.wi32(base+PARKING, 0)
	return false
end

-- dead: the local player is dead, the run is about to start over.
function M.step(now, inWorld, dead)
	if parkingGate and prepareParking(mem.scmBase(), now) then return end
	if #offs == 0 then return end
	if not inWorld then
		wasIn, live = false, false
		return
	end
	if not wasIn or dead then
		wasIn = true
		if prepared and not dead then
			-- No eight-second blind spot for a trader death or car taken
			-- on entry. Values used during generation are authoritative.
			live, settleUntil = true, 0
		else
			M.settle(now)
		end
	end
	if now < pollAt then return end
	pollAt = now + POLL_MS
	if mem.scmBase() == 0 then return end
	local g = globals()
	if now < settleUntil then
		for _, off in ipairs(offs) do
			local v = world[off]
			if v ~= nil and g[off / 4] ~= v then g[off / 4] = v end
		end
		return
	end
	if not live then
		local have = 0
		for _, off in ipairs(offs) do
			local v = world[off]
			if v ~= nil then
				if g[off / 4] ~= v then g[off / 4] = v end
				have = have + 1
			end
			last[off] = v
		end
		live = true
		local seed = seeds(g)
		if #seed > 0 then send(1, seed) end
		log(string.format('общий мир: %d значений с сервера, %d своих', have, #seed))
		return
	end
	local changed = {}
	for _, off in ipairs(offs) do
		local v = g[off / 4]
		if world[off] ~= nil and v ~= last[off] then changed[#changed + 1] = {off, v} end
	end
	if #changed > #offs * BURST then
		log(string.format('мир сгенерирован заново (%d изменений), возвращаю общий', #changed))
		for _, off in ipairs(offs) do
			local v = world[off]
			if v ~= nil and g[off / 4] ~= v then g[off / 4] = v end
		end
		M.settle(now)
		return
	end
	for _, c in ipairs(changed) do
		last[c[1]] = c[2]
		world[c[1]] = c[2]
	end
	if #changed > 0 then send(0, changed) end
	local seed = seeds(g)
	if #seed > 0 then send(1, seed) end
end

-- For the dev console: group name -> values here and in the world.
function M.dump(name)
	if mem.scmBase() == 0 then return '' end
	local g = globals()
	for _, gr in ipairs(M.groups) do
		if gr.name == name then
			local t = {}
			for i = 0, gr.count - 1 do
				local off = gr.base + i * 4
				t[#t + 1] = string.format('%d:%d/%s', i, g[off / 4], tostring(world[off]))
			end
			return table.concat(t, ' ')
		end
	end
end

function M.status(now)
	local n = 0
	for _ in pairs(world) do n = n + 1 end
	return string.format('live=%s offs=%d known=%d settle=%d', tostring(live), #offs, n, math.max(0, settleUntil - (now or 0)))
end

return M
