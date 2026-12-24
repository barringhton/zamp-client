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
local mem = require 'zamp.mem'
local VISIBLE = 10
local previous,lastPage,lastSelection

function G.init(n)
	net = n
end

function G.isOpen()
	return open
end

function G.open(tid, tnick)
	if open or ui.typing() or ui.panelOpen() then return end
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
	local b=mem.scmBase()
	if b~=0 and previous~=nil then
		local row=mem.i32(b+0xca18)
		if row>=60 and row<70 then mem.wi32(b+0xca18,previous) end
	end
	previous,lastPage,lastSelection=nil,nil,nil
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

function G.onWindowMessage(msg, wparam, wm, vk, flags)
	if not open then return end
	if msg ~= wm.WM_KEYDOWN and msg ~= wm.WM_KEYUP then return end
	local aliases={[87]=vk.VK_UP,[83]=vk.VK_DOWN,[65]=vk.VK_LEFT,[68]=vk.VK_RIGHT}
	wparam=aliases[wparam] or wparam
	if wparam == vk.VK_RETURN and require('bit').band(flags or 0,0x40000000)~=0 then
		consumeWindowMessage(true,false)
		return
	end
	if wparam == vk.VK_UP or wparam == vk.VK_DOWN or wparam == vk.VK_LEFT or wparam == vk.VK_RIGHT
		or wparam == vk.VK_PRIOR or wparam == vk.VK_NEXT or wparam == vk.VK_RETURN
		or wparam == vk.VK_ESCAPE or wparam == vk.VK_BACK then
		consumeWindowMessage(true, false)
	else
		return
	end
	if msg ~= wm.WM_KEYDOWN then return end
	local items, cats = curItems()
	lastSelection=nil
	if wparam == vk.VK_ESCAPE or wparam == vk.VK_BACK then
		G.close()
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
	local b=mem.scmBase()
	if b==0 or mem.playerPed()==0 or mem.f32(mem.playerPed()+mem.P_HEALTH)<=0 then
		G.close()
		return
	end
	local row=mem.i32(b+0xca18)
	if (previous and (row<60 or row>=70)) or (not previous and (row<0 or (row>2 and row~=49) or ui.panelOpen())) then
		G.close()
		return
	end
	if not previous then previous=row end
	local items,cats=curItems()
	local page=catIdx*1000+topIdx
	if page~=lastPage then
		local label=i18n.t(cats[catIdx].key)
		setGxtEntry('ZGWHEAD',ui.nativeText(label,label))
		setGxtEntry('ZGWTO',targetNick~='' and targetNick or ('#'..targetId))
		setGxtEntry('ZGWHELP',ui.nativeText(
			'~p~A / D~w~   Категория~n~~g~W / S~w~   Выбор~n~~b~Enter~w~   Выдать~n~~y~Esc~w~   Выход',
			'~p~A / D~w~   Category~n~~g~W / S~w~   Select~n~~b~Enter~w~   Give~n~~y~Esc~w~   Exit'))
		for i=0,VISIBLE-1 do
			local it=items[topIdx+i]
			local title=it and (it.ru and ui.nativeText(it.ru,it.name) or it.name)
			local name=it and (it.id..'   '..title:gsub('_',' ')) or ' '
			setGxtEntry('ZGW'..i,name)
			setGxtEntry('ZGA'..i,it and tostring(it.ammo) or ' ')
		end
		lastPage=page
	end
	if selIdx~=lastSelection then
		setGxtEntry('ZGWNUM',string.format('%d/%d',selIdx,#items))
		lastSelection=selIdx
	end
	mem.wi32(b+0xca18,60+selIdx-topIdx)
end

return G
