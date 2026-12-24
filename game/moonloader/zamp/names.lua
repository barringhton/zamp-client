-- Nicks in Zombie Andreas's own labels.
--
-- The SCM names the player by skin: it builds the GXT key N_ME<model>
-- (N_<model> for big ids, F_NAME for a custom survivor) from the model of
-- $47968 in 47 places of MAIN: the squad list, "Выживший: ~a~" (0384 at
-- 0xD84DA) after a spawn, the player's lines in dialogues. Those keys come
-- from a CLEO fxt, which wins over setGxtEntry, so the key literals of every
-- such builder are renamed in the loaded SCM (ZPME176, ZP12253, ZPNICK) and
-- only our entries exist.
--
-- Aiming at a ped draws its faction by a literal key; copies of other
-- players are type 28, Farmer (GAME195, GAME196 for a few skins). While the
-- aim is on a copy those literals read ZPAIM, the aimed player's nick.
--
-- The SCM is reloaded with every new game, so patches are re-checked each
-- frame, and they are written only over the exact original bytes. The game
-- font has no Cyrillic in GXT, so nicks go in Latin.

local ffi = require 'ffi'
local mem = require 'zamp.mem'

local M = {}

local LATIN = {
	['а'] = 'a', ['б'] = 'b', ['в'] = 'v', ['г'] = 'g', ['д'] = 'd', ['е'] = 'e', ['ё'] = 'yo',
	['ж'] = 'zh', ['з'] = 'z', ['и'] = 'i', ['й'] = 'y', ['к'] = 'k', ['л'] = 'l', ['м'] = 'm',
	['н'] = 'n', ['о'] = 'o', ['п'] = 'p', ['р'] = 'r', ['с'] = 's', ['т'] = 't', ['у'] = 'u',
	['ф'] = 'f', ['х'] = 'kh', ['ц'] = 'ts', ['ч'] = 'ch', ['ш'] = 'sh', ['щ'] = 'sch', ['ъ'] = '',
	['ы'] = 'y', ['ь'] = '', ['э'] = 'e', ['ю'] = 'yu', ['я'] = 'ya',
	['А'] = 'A', ['Б'] = 'B', ['В'] = 'V', ['Г'] = 'G', ['Д'] = 'D', ['Е'] = 'E', ['Ё'] = 'Yo',
	['Ж'] = 'Zh', ['З'] = 'Z', ['И'] = 'I', ['Й'] = 'Y', ['К'] = 'K', ['Л'] = 'L', ['М'] = 'M',
	['Н'] = 'N', ['О'] = 'O', ['П'] = 'P', ['Р'] = 'R', ['С'] = 'S', ['Т'] = 'T', ['У'] = 'U',
	['Ф'] = 'F', ['Х'] = 'Kh', ['Ц'] = 'Ts', ['Ч'] = 'Ch', ['Ш'] = 'Sh', ['Щ'] = 'Sch', ['Ъ'] = '',
	['Ы'] = 'Y', ['Ь'] = '', ['Э'] = 'E', ['Ю'] = 'Yu', ['Я'] = 'Ya',
}

function M.gxt(nick)
	local out = {}
	for ch in tostring(nick):gmatch('[%z\1-\127\194-\244][\128-\191]*') do
		if #ch == 1 then
			if ch:match('[%w _%-%.%[%]%(%)!%?]') then out[#out + 1] = ch end
		else
			out[#out + 1] = LATIN[ch] or '?'
		end
	end
	local s = table.concat(out)
	return s ~= '' and s or 'Survivor'
end

-- {SCM offset of the string, original, replacement}; same length, or the
-- replacement is NUL-padded inside an 8-byte literal. The first bytes
-- differ, so a byte compare tells whether a reloaded SCM needs the patch.
local OWN
local AIM = {
	{0x1122A4, 'GAME195\0', 'ZPAIM\0\0\0'},
	{0x112364, 'GAME196\0', 'ZPAIM\0\0\0'},
	{0x120496, 'GAME195\0', 'ZPAIM\0\0\0'},
	{0x120556, 'GAME196\0', 'ZPAIM\0\0\0'},
}

local function patch(list, on)
	local base = mem.scmBase()
	if base == 0 then return end
	for _, p in ipairs(list) do
		local at = ffi.cast('char *', base + p[1])
		local from, to = p[2], p[3]
		if not on then from, to = to, from end
		if at[0] == from:byte(1) and ffi.string(at, #from) == from then ffi.copy(at, to, #to) end
	end
end

-- Redirect only the GXT operands used by the network menus. Using local
-- aliases allows /language ru to restore the stock text without editing FXT.
local menuSites, menuKeys = {}, {}
local function restoreMenu()
	patch(menuSites, false)
	for id in pairs(menuKeys) do clearGxtEntry(id) end
	menuSites, menuKeys = {}, {}
end

function M.localizeMenu(mode, selection, inventory)
	restoreMenu()
	if not selection and not inventory then return end
	local base = mem.scmBase()
	if base == 0 then return end
	local function label(at, key, text)
		local alias = 'Z' .. key:sub(2)
		if not menuKeys[alias] then
			setGxtEntry(alias, text)
			menuKeys[alias] = true
		end
		menuSites[#menuSites+1] = {at, key .. '\0', alias .. '\0'}
	end
	local function scan(first, limit, dictionary)
		local block = ffi.string(ffi.cast('const char *', base + first), limit - first)
		-- Type 09 precedes each literal. Its one-based match position is
		-- also the zero-based offset of the first letter in the key.
		for pos, key in block:gmatch('()\9([A-Z0-9_]+)%z') do
			local text = dictionary[key]
			if text and #key <= 7 then label(first + pos, key, text) end
		end
	end
	if selection then
		if mode == 0 then scan(0x6a91f, 0x6acb8, selection) end
		if mode == 1 then scan(0x47f00, 0x500c0, selection) end
	end
	if inventory then
		scan(0x12f640, 0x1354e0, inventory)
		if mode ~= 0 then scan(0x16b960, 0x170640, inventory) end
		-- TIME2_STRING holds the label, not the elapsed time. Redirect
		-- both its initializers and its live value when switching languages.
		for _, at in ipairs({0x437df,0x4394d,0x45d92,0x46263,0x3c94e6,0xca98}) do
			label(at,'INV187',inventory.INV187)
		end
		for _, at in ipairs({0x44a16,0x4591e,0x5ada7,0x89aed,0x8a289,0xca98}) do
			label(at,'INV312',inventory.INV312)
		end
	end
	patch(menuSites, true)
end

-- 06D1 v$k "N_ME" + 0665 $47968: a builder of the player's name key. Its
-- "N_" branch and F_NAME assignments sit within a few hundred bytes, on
-- the same var or on the vars 098B joins it into.
local BUILD = '\209\6\16(..)\14\4N_ME\101\6\2\96\187'

local function builders()
	local list = {}
	local f = io.open(getGameDirectory() .. '\\data\\script\\main.scm', 'rb')
	if not f then return list end
	local d = f:read('*a')
	f:close()
	local function u32(o) local a, b, c, e = d:byte(o + 1, o + 4) return a + b * 256 + c * 65536 + e * 16777216 end
	local mainSize = u32(u32(u32(3) + 3) + 8)
	-- a 7-byte "06D1|05A9 v$var, len" prefix before the literal; returns its offset
	local function literal(from, to, var, len, text)
		local win, tail = d:sub(from, to), '\16' .. var .. '\14' .. string.char(len) .. text
		local p = win:find('\209\6' .. tail, 1, true) or win:find('\169\5' .. tail, 1, true)
		return p and from + p + 5
	end
	local at = 1
	while true do
		local s, e, v = d:find(BUILD, at)
		if not s or s + 6 >= mainSize then break end
		at = e + 1
		list[#list + 1] = {s + 6, 'N_ME', 'ZPME'}
		local n = literal(s, s + 0x60, v, 2, 'N_')
		if n then list[#list + 1] = {n, 'N_', 'ZP'} end
		local win, vars, q = d:sub(s, s + 0x80), {v}, 1
		while true do
			local j = win:find('\139\9\16' .. v .. '\16', q, true)
			if not j then break end
			if win:byte(j + 8) == 16 then vars[#vars + 1] = win:sub(j + 9, j + 10) end
			q = j + 1
		end
		for _, var in ipairs(vars) do
			local fn = literal(s, s + 0x180, var, 6, 'F_NAME')
			if fn then list[#list + 1] = {fn, 'F_NAME', 'ZPNICK'} end
		end
	end
	return list
end

local myNick, aimNick
local myKeys = {}

function M.setNick(nick)
	myNick = M.gxt(nick)
	setGxtEntry('ZPNICK', myNick)
	for _, k in ipairs(myKeys) do clearGxtEntry(k) end
	myKeys = {}
end

local function ownName()
	if not myNick then return end
	if not OWN then OWN = builders() end
	patch(OWN, true)
	local ok, model = pcall(getCharModel, PLAYER_PED)
	if not ok or type(model) ~= 'number' then return end
	if myKeys.model == model then return end
	for _, k in ipairs(myKeys) do clearGxtEntry(k) end
	myKeys = {'ZPME' .. model, 'ZP' .. model, model = model}
	for _, k in ipairs(myKeys) do setGxtEntry(k, myNick) end
end

local function aimedNick(players, ents)
	local ok, has, ped = pcall(getCharPlayerIsTargeting, PLAYER_HANDLE)
	if not ok or not has then return nil end
	for id, p in pairs(players) do
		local r = ents[id]
		if r and r.copy and r.handle == ped then return M.gxt(p.nick) end
	end
end

function M.step(players, ents)
	ownName()
	local nick = aimedNick(players, ents)
	if nick then
		if nick ~= aimNick then setGxtEntry('ZPAIM', nick) end
		patch(AIM, true)
	elseif aimNick then
		patch(AIM, false)
	end
	aimNick = nick
end

function M.clear()
	restoreMenu()
	if OWN then patch(OWN, false) end
	patch(AIM, false)
	for _, k in ipairs(myKeys) do clearGxtEntry(k) end
	clearGxtEntry('ZPNICK')
	clearGxtEntry('ZPAIM')
	myNick, aimNick, myKeys = nil, nil, {}
end

function M.sites() return OWN end

return M
