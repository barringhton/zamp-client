-- The player's own inventory (INV_SYS) kept on the server, and giving items
-- to the group, like single player's squad backpack exchange (SURVVER):
-- next to a group member B opens the player's items, Enter gives one of the
-- chosen item. Nobody can take. The server keeps the counts by nick
-- (inventory.go) and gives them back to a game that joins again; an NPC's
-- backpack stays in its own game.
--
-- The counts are main-script globals the inventory menu shows (0x12CE59);
-- BKCP_WE recomputes the weight from them.

local mem = require 'zamp.mem'
local P = require 'zamp.proto'
local ui = require 'zamp.ui'
local i18n = require 'zamp.i18n'
local group = require 'zamp.group'

local I = {}

-- the server's item index is the position here
local ITEMS = {
	{53464, 'item_1'}, {53468, 'item_2'}, {53472, 'item_3'},
	{53476, 'item_4'}, {53484, 'item_5'}, {53488, 'item_6'},
}
local REACH = 3
local SETTLE = 2000  -- ms after the inventory is ready before the first report
local REPORT = 500
local GOT, DONE = 0, 1

local net, players
local sent, sentAt, readyAt = nil, 0, nil
local pendingRestore = nil
local target
local open, sel = false, 1

function I.init(n, list)
	net, players = n, list
end

function I.connected()
	sent, sentAt, readyAt, pendingRestore, target, open = nil, 0, nil, nil, nil, false
end
I.reset = I.connected

local function count(i)
	local base = mem.scmBase()
	if base == 0 then return 0 end
	return mem.i32(base + ITEMS[i][1])
end

local function setCount(i, n)
	local base = mem.scmBase()
	if base == 0 then return end
	mem.wi32(base + ITEMS[i][1], math.max(0, math.min(9999, n)))
end

local function counts()
	local c = {}
	for i = 1, #ITEMS do c[i] = math.max(0, math.min(9999, count(i))) end
	return c
end

local function report(now)
	local c = counts()
	if sent then
		local same = true
		for i = 1, #ITEMS do
			if c[i] ~= sent[i] then same = false break end
		end
		if same then return end
	end
	local w = P.writer(2 * #ITEMS)
	for i = 1, #ITEMS do w:u16(c[i]) end
	net:sendReliable(P.INV, w:string())
	sent, sentAt = c, now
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
		if m.flags % 4 == 0 and r and r.copy and r.ptr and r.made and r.kind == 1 and r.handle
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

function I.step(now, ready, ents)
	local ped = ready and mem.playerPed() or 0
	if not ready or mem.scmBase() == 0 or ped == 0 or mem.f32(ped + mem.P_HEALTH) <= 0 then
		readyAt, target, open = nil, nil, false
		return
	end
	readyAt = readyAt or now
	if now - readyAt < SETTLE then return end
	if pendingRestore then
		for i = 1, #ITEMS do setCount(i, pendingRestore[i]) end
		sent, sentAt = pendingRestore, now
		pendingRestore = nil
	end
	if not sent or now - sentAt >= REPORT then report(now) end
	target = nearMember(ents)
	if not target then open = false end
end

-- The kept inventory, answering the first report of this connection.
function I.onInv(rd)
	local c = {}
	for i = 1, #ITEMS do c[i] = math.min(9999, rd:u16()) end
	if rd.bad then return end
	if mem.scmBase() ~= 0 then
		for i = 1, #ITEMS do setCount(i, c[i]) end
	end
	if not readyAt then pendingRestore = c else pendingRestore = nil end
	sent = c
	ui.say(i18n.t('inv_restored'), 0xFF80FF80)
end

function I.onGive(rd)
	local kind, other, item, n = rd:u8(), rd:u16(), rd:u8() + 1, rd:u16()
	if rd.bad then return end
	local it = ITEMS[item]
	if not it then return end
	local what = i18n.t(it[2]) .. (n > 1 and (' x' .. n) or '')
	if kind == DONE then
		ui.say(i18n.t('inv_gave', nick(other), what), 0xFF80FF80)
		return
	end
	setCount(item, count(item) + n)
	if sent then sent[item] = math.min(9999, (sent[item] or 0) + n) end
	if pendingRestore then
		pendingRestore[item] = math.min(9999, (pendingRestore[item] or 0) + n)
	end
	if kind == GOT then
		ui.say(i18n.t('inv_got', nick(other), what), 0xFF80FF80)
		pcall(addOneOffSound, 0, 0, 0, 1052)
	end
end

local function give(now)
	if not target or mem.playerPed() == 0 or mem.scmBase() == 0 then
		open = false
		return
	end
	local have = count(sel)
	if have <= 0 then
		ui.say(i18n.t('inv_none', i18n.t(ITEMS[sel][2])), 0xFFFFD060)
		return
	end
	report(now)
	setCount(sel, have - 1)
	if sent then sent[sel] = math.max(0, have - 1) end
	net:sendReliable(P.GIVE, P.writer(8):u16(target):u8(sel - 1):u16(1):string())
end

-- Keys go to the list while it is open; the game reads its keyboard from the
-- same window messages.
function I.onWindowMessage(msg, wparam, wm, vk, now)
	if msg ~= wm.WM_KEYDOWN and msg ~= wm.WM_KEYUP then return end
	if not open then
		if target and wparam == vk.VK_B then
			if msg == wm.WM_KEYDOWN then open, sel = true, 1 end
			consumeWindowMessage(true, false)
		end
		return
	end
	if wparam == vk.VK_UP or wparam == vk.VK_DOWN or wparam == vk.VK_RETURN
		or wparam == vk.VK_B or wparam == vk.VK_BACK or wparam == vk.VK_ESCAPE then
		consumeWindowMessage(true, false)
	else
		return
	end
	if msg ~= wm.WM_KEYDOWN then return end
	if wparam == vk.VK_UP then
		sel = sel > 1 and sel - 1 or #ITEMS
	elseif wparam == vk.VK_DOWN then
		sel = sel < #ITEMS and sel + 1 or 1
	elseif wparam == vk.VK_RETURN then
		give(now)
	else
		open = false
	end
end

function I.draw()
	if not target then return end
	if not open then
		ui.drawHint(i18n.t('inv_hint', nick(target)))
		return
	end
	local rows = {}
	for i, it in ipairs(ITEMS) do rows[i] = {i18n.t(it[2]), count(i)} end
	ui.drawMenu(i18n.t('inv_title', nick(target)), rows, sel, i18n.t('inv_menu_hint'))
end

return I