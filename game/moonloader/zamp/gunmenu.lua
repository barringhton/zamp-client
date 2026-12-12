-- Interactive categorized admin weapon menu (/guns [id|nick] or /weapons [id|nick]).
-- Loads all stock + custom Zombie Andreas weapons dynamically from gtasa_weapon_config.dat.

local ui = require 'zamp.ui'
local i18n = require 'zamp.i18n'
local weapons = require 'zamp.weapons'
local P = require 'zamp.proto'

local G = {}

local net
local open = false
local targetId, targetNick = 0, ''
local catIdx, selIdx, topIdx = 1, 1, 1
local VISIBLE = 14

function G.init(n)
	net = n
end

function G.isOpen()
	return open
end

function G.open(tid, tnick)
	local cats = weapons.catalog()
	if not cats or #cats == 0 then return end
	targetId = tid or 0
	targetNick = tnick or ''
	if catIdx < 1 or catIdx > #cats then catIdx = 1 end
	local items = cats[catIdx].items
	if selIdx > #items then selIdx = 1; topIdx = 1 end
	open = true
end

function G.close()
	open = false
end

local function curItems()
	local cats = weapons.catalog()
	local c = cats[catIdx]
	return (c and c.items) or {}, cats
end

local function clampSel()
	local items = curItems()
	local n = #items
	if n == 0 then selIdx, topIdx = 1, 1; return end
	if selIdx < 1 then selIdx = n elseif selIdx > n then selIdx = 1 end
	if selIdx < topIdx then topIdx = selIdx
	elseif selIdx > topIdx + VISIBLE - 1 then topIdx = selIdx - VISIBLE + 1 end
	if topIdx < 1 then topIdx = 1 end
end

function G.onWindowMessage(msg, wparam, wm, vk)
	if not open then return end
	if msg ~= wm.WM_KEYDOWN and msg ~= wm.WM_KEYUP then return end
	if wparam == vk.VK_UP or wparam == vk.VK_DOWN or wparam == vk.VK_LEFT or wparam == vk.VK_RIGHT
		or wparam == vk.VK_PRIOR or wparam == vk.VK_NEXT or wparam == vk.VK_RETURN
		or wparam == vk.VK_ESCAPE or wparam == vk.VK_BACK then
		consumeWindowMessage(true, false)
	else
		return
	end
	if msg ~= wm.WM_KEYDOWN then return end
	local items, cats = curItems()
	if wparam == vk.VK_ESCAPE or wparam == vk.VK_BACK then
		open = false
	elseif wparam == vk.VK_LEFT then
		catIdx = catIdx > 1 and (catIdx - 1) or #cats
		selIdx, topIdx = 1, 1
		clampSel()
	elseif wparam == vk.VK_RIGHT then
		catIdx = catIdx < #cats and (catIdx + 1) or 1
		selIdx, topIdx = 1, 1
		clampSel()
	elseif wparam == vk.VK_UP then
		selIdx = selIdx - 1
		clampSel()
	elseif wparam == vk.VK_DOWN then
		selIdx = selIdx + 1
		clampSel()
	elseif wparam == vk.VK_PRIOR then
		selIdx = math.max(1, selIdx - VISIBLE)
		clampSel()
	elseif wparam == vk.VK_NEXT then
		selIdx = math.min(#items, selIdx + VISIBLE)
		clampSel()
	elseif wparam == vk.VK_RETURN then
		local it = items[selIdx]
		if it and net then
			local cmd = string.format('/giveweapon %d %d %d', targetId, it.id, it.ammo)
			net:sendReliable(P.CHAT, P.writer(96):str16(cmd):string())
		end
	end
end

function G.draw()
	if not open then return end
	local items, cats = curItems()
	local cat = cats[catIdx]
	local catTitle = i18n.t(cat.key)
	local title = string.format('%s: %s (%d/%d) [%s]',
		i18n.t('wmenu_title'),
		targetNick ~= '' and targetNick or ('#' .. targetId),
		catIdx, #cats, catTitle)
	local rows = {}
	local last = math.min(#items, topIdx + VISIBLE - 1)
	for i = topIdx, last do
		local it = items[i]
		rows[#rows + 1] = {string.format('[%d] %s', it.id, it.name), it.ammo}
	end
	local relSel = selIdx - topIdx + 1
	local hint = i18n.t('wmenu_hint', selIdx, #items)
	ui.drawMenu(title, rows, relSel, hint)
end

return G