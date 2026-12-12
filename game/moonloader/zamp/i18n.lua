-- Client localization (ru / en): auto-detects Windows UI language on first run
-- and persists user choice via /language in saves\zamp_lang.txt.

local ffi = require 'ffi'
local bit = require 'bit'

pcall(ffi.cdef, [[
uint16_t GetUserDefaultUILanguage(void);
]])

local M = {}

local RU_PRIMARY = {
	[0x19] = true, -- Russian
	[0x22] = true, -- Ukrainian
	[0x23] = true, -- Belarusian
	[0x3F] = true, -- Kazakh
}

local function cfgPath()
	if type(getGameDirectory) == 'function' then
		return getGameDirectory() .. '\\saves\\zamp_lang.txt'
	end
	return 'saves\\zamp_lang.txt'
end

local function detectSystemLang()
	local ok, lid = pcall(ffi.C.GetUserDefaultUILanguage)
	if ok and type(lid) == 'number' then
		local prim = bit.band(lid, 0x3FF)
		if RU_PRIMARY[prim] then return 'ru' end
		return 'en'
	end
	return 'ru'
end

local function loadSavedLang()
	local f = io.open(cfgPath(), 'rb')
	if not f then return nil end
	local s = (f:read('*a') or ''):lower():match('%a+')
	f:close()
	if s == 'ru' or s == 'en' then return s end
	return nil
end

local function saveLang(code)
	local f = io.open(cfgPath(), 'wb')
	if f then
		f:write(code)
		f:close()
	end
end

local cur = loadSavedLang() or detectSystemLang()

local STR = {
	ru = {
		connected      = 'Подключено к %s (%s, id %d)',
		relaunch_soon  = 'Сервер в режиме %s, карта %s. Перезапуск через 5 с.',
		relaunch_fail  = 'сервер в другом режиме, перезайди через лаунчер',
		disconnected   = 'Отключено: %s',
		reconnecting   = 'Нет связи с сервером, переподключение...',
		versus_team    = 'Команда в versus: %s (со след. раунда/респавна)',
		team_surv      = 'Выжившие',
		team_inf       = 'Заражённые',
		lang_now       = 'Язык: русский (ru). Сменить: /language en',
		lang_set       = 'Язык: русский (ru)',
		lang_usage     = 'Использование: /language ru | /language en',
		chat_hint      = 'Колесо / PgUp, PgDn: прокрутка | Стрелки: история | Esc: закрыть',
		chat_scrolled  = 'Прокрутка: +%d (End - вниз)',
		afk_min        = 'AFK %dм %02dс',
		afk_sec        = 'AFK %dс',
		evac_left      = 'Осталось времени',
		inv_restored   = 'Инвентарь восстановлен',
		inv_gave       = 'Ты передал %s: %s',
		inv_got        = '%s передал тебе: %s',
		inv_none       = 'У тебя нет: %s',
		inv_hint       = 'B - передать предмет: %s',
		inv_title      = 'Передать: %s',
		inv_menu_hint  = 'Стрелки - выбор, Enter - передать 1, B - закрыть',
		item_1         = 'Еда',
		item_2         = 'Аптечка',
		item_3         = 'Бинты',
		item_4         = 'Рация',
		item_5         = 'Отмычка',
		item_6         = 'Инструменты',
		seat_no_shoot  = 'Из этого транспорта нельзя стрелять',
		seat_no_gun    = 'Нет оружия, чтобы стрелять из машины',
		seat_no_pass   = 'Здесь нет места для пассажира',
		seat_locked    = 'Машина закрыта',
		seat_full      = 'Все места заняты',
		god_on         = 'Режим неуязвимости (/god): ВКЛ',
		god_off        = 'Режим неуязвимости (/god): ВЫКЛ',
		jetpack_on     = 'Реактивный ранец выдан',
		jetpack_off    = 'Реактивный ранец снят',
		spec_hint      = 'Наблюдение: %s (id %d) | HP %d  Броня %d | /spec off - выйти',
		wmenu_title    = 'Оружие',
		wmenu_hint     = '<-/-> категория | Стрелки выбор (%d/%d) | Enter выдать | Esc закрыть',
		wcat_melee     = 'Ближний бой',
		wcat_pistol    = 'Пистолеты',
		wcat_shot      = 'Дробовики',
		wcat_smg       = 'ПП',
		wcat_rifle     = 'Автоматы',
		wcat_heavy     = 'Снайперки и тяж.',
		wcat_misc      = 'Гранаты и прочее',
		tp_map_done    = 'Телепорт по метке: %.0f, %.0f, %.1f',
	},
	en = {
		connected      = 'Connected to %s (%s, id %d)',
		relaunch_soon  = 'Server mode %s, map %s. Restarting in 5s.',
		relaunch_fail  = 'server changed mode, please rejoin via launcher',
		disconnected   = 'Disconnected: %s',
		reconnecting   = 'Lost connection, reconnecting...',
		versus_team    = 'Versus team: %s (next round/respawn)',
		team_surv      = 'Survivors',
		team_inf       = 'Infected',
		lang_now       = 'Language: English (en). Switch: /language ru',
		lang_set       = 'Language: English (en)',
		lang_usage     = 'Usage: /language ru | /language en',
		chat_hint      = 'Wheel / PgUp, PgDn: scroll | Arrows: history | Esc: close',
		chat_scrolled  = 'Scrolled: +%d (End - bottom)',
		afk_min        = 'AFK %dm %02ds',
		afk_sec        = 'AFK %ds',
		evac_left      = 'Time remaining',
		inv_restored   = 'Inventory restored',
		inv_gave       = 'You gave %s: %s',
		inv_got        = '%s gave you: %s',
		inv_none       = 'You do not have: %s',
		inv_hint       = 'B - give item: %s',
		inv_title      = 'Give to: %s',
		inv_menu_hint  = 'Arrows - select, Enter - give 1, B - close',
		item_1         = 'Food',
		item_2         = 'Medkit',
		item_3         = 'Bandages',
		item_4         = 'Radio',
		item_5         = 'Lockpick',
		item_6         = 'Tools',
		seat_no_shoot  = 'Cannot shoot from this vehicle',
		seat_no_gun    = 'No drive-by weapon equipped',
		seat_no_pass   = 'No passenger seat available here',
		seat_locked    = 'Vehicle is locked',
		seat_full      = 'All seats are taken',
		god_on         = 'God mode (/god): ON',
		god_off        = 'God mode (/god): OFF',
		jetpack_on     = 'Jetpack equipped',
		jetpack_off    = 'Jetpack removed',
		spec_hint      = 'Spectating: %s (id %d) | HP %d  Armor %d | /spec off to exit',
		wmenu_title    = 'Weapons',
		wmenu_hint     = '<-/-> category | Arrows pick (%d/%d) | Enter give | Esc close',
		wcat_melee     = 'Melee',
		wcat_pistol    = 'Pistols',
		wcat_shot      = 'Shotguns',
		wcat_smg       = 'SMGs',
		wcat_rifle     = 'Rifles',
		wcat_heavy     = 'Snipers & Heavy',
		wcat_misc      = 'Explosives & Gear',
		tp_map_done    = 'Teleported to waypoint: %.0f, %.0f, %.1f',
	},
}

function M.get()
	return cur
end

function M.normalize(arg)
	if type(arg) ~= 'string' then return nil end
	local s = arg:lower():match('^%s*(.-)%s*$')
	if s == 'ru' or s == 'rus' or s == 'russian' or s == 'рус' or s == 'русский' then return 'ru' end
	if s == 'en' or s == 'eng' or s == 'english' or s == 'англ' or s == 'английский' then return 'en' end
	return nil
end

function M.set(code)
	local c = M.normalize(code)
	if not c then return false end
	cur = c
	saveLang(c)
	return true
end

function M.t(key, ...)
	local tbl = STR[cur] or STR.ru
	local s = tbl[key] or STR.ru[key] or key
	if select('#', ...) > 0 then
		return string.format(s, ...)
	end
	return s
end

return M