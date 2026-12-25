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
		versus_team    = 'В следующем раунде вы играете за команду «%s».',
		team_surv      = 'Выжившие',
		team_inf       = 'Заражённые',
		lang_now       = 'Язык: русский (ru). Сменить: /language en',
		lang_set       = 'Язык: русский (ru)',
		lang_usage     = 'Использование: /language ru | /language en',
		chat_hint      = 'PgUp / PgDn   Листать     Вверх / Вниз   История     Esc   Закрыть',
		chat_scrolled  = 'Прокрутка: +%d (End - вниз)',
		afk_min        = 'AFK %dм %02dс',
		afk_sec        = 'AFK %dс',
		paused_min     = 'Пауза %dм %02dс',
		paused_sec     = 'Пауза %dс',
		evac_left      = 'Осталось времени',
		rescue_marked  = 'Спасатели уже в пути. Точка отмечена на карте.',
		rescue_retry   = 'Сигнал не подтверждён. Попробуйте ещё раз.',
		garage_skin = 'Скин напарника не найден. До следующего входа он будет в обычной одежде.',
		garage_incomplete = 'Не всё удалось загрузить. Сохранение команды и транспорта приостановлено до следующего входа.',
		inv_restored   = 'Инвентарь восстановлен',
		inv_gave       = 'Ты передал %s: %s',
		inv_got        = '%s передал тебе: %s',
		inv_none       = 'У тебя нет: %s',
		inv_hint       = 'B   Передать предмет игроку %s',
		item_1         = 'Еда',
		item_2         = 'Аптечка',
		item_3         = 'Бинты',
		item_4         = 'Рация',
		item_5         = 'Отмычка',
		item_6         = 'Инструменты',
		item_7         = 'Канистра',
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
		wcat_sniper    = 'Винтовки',
		wcat_heavy     = 'Тяжелое оружие',
		wcat_explosive = 'Взрывчатка',
		wcat_misc      = 'Снаряжение',
		tp_map_done    = 'Телепорт по метке: %.0f, %.0f, %.1f',
	},
	en = {
		connected      = 'Connected to %s (%s, id %d)',
		relaunch_soon  = 'Server mode %s, map %s. Restarting in 5s.',
		relaunch_fail  = 'server changed mode, please rejoin via launcher',
		disconnected   = 'Disconnected: %s',
		reconnecting   = 'Lost connection, reconnecting...',
		versus_team    = 'Your team next round: %s.',
		team_surv      = 'Survivors',
		team_inf       = 'Infected',
		lang_now       = 'Language: English (en). Switch: /language ru',
		lang_set       = 'Language: English (en)',
		lang_usage     = 'Usage: /language ru | /language en',
		chat_hint      = 'PgUp / PgDn   Scroll     Up / Down   History     Esc   Close',
		chat_scrolled  = 'Scrolled: +%d (End - bottom)',
		afk_min        = 'AFK %dm %02ds',
		afk_sec        = 'AFK %ds',
		paused_min     = 'Paused %dm %02ds',
		paused_sec     = 'Paused %ds',
		evac_left      = 'Time remaining',
		rescue_marked  = 'Rescue is on the way. Check the marker on your map.',
		rescue_retry   = 'No reply to your distress call. Try again.',
		garage_skin = 'A squad member’s skin is missing. A temporary skin is in use.',
		garage_incomplete = 'Some data could not be loaded. Squad and vehicle saves are paused until you sign in again.',
		inv_restored   = 'Inventory restored',
		inv_gave       = 'You gave %s: %s',
		inv_got        = '%s gave you: %s',
		inv_none       = 'You do not have: %s',
		inv_hint       = 'B   Give an item to %s',
		item_1         = 'Food',
		item_2         = 'Medkit',
		item_3         = 'Bandages',
		item_4         = 'Radio',
		item_5         = 'Lockpick',
		item_6         = 'Tools',
		item_7         = 'Fuel can',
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
		wcat_sniper    = 'Snipers',
		wcat_heavy     = 'Heavy weapons',
		wcat_explosive = 'Explosives',
		wcat_misc      = 'Equipment',
		tp_map_done    = 'Teleported to waypoint: %.0f, %.0f, %.1f',
	},
}

-- Only the English client needs aliases for the original Russian menus.
-- The extra labels live for the current network session. No shared FXT files change.
local war = {
	GAME109='Faction', GAME110='Choose a faction',
	GAME111='Army', GAME112='Bandits', GAME113='SWAT', GAME114='Farmers', GAME351='Random',
	GMD_75='Join the army.', GMD_76='Join the bandits.', GMD_77='Join SWAT.', GMD_78='Join the farmers.',
	GMD_101='Join a random faction.',
}

local scroll='~g~~k~~GO_FORWARD~~w~ / ~g~~k~~GO_BACK~~w~   '
local accept='~n~~b~~k~~PED_SPRINT~~w~   Confirm'
local yesNo='~n~~b~~k~~CONVERSATION_YES~~w~   Yes     ~r~~k~~CONVERSATION_NO~~w~   No'
local editor = {
	GME1268='Choose a voice', GME1269='Voice ~b~~1~~w~',
	GME1267=scroll..'Voice'..accept..'~n~~y~~k~~VEHICLE_ENTER_EXIT~~w~   Skip',
	GAME948='Your squad is ready.',
	GME991B='Animation style~n~~b~~k~~PED_JUMPING~~w~ Regular    ~r~~k~~PED_SPRINT~~w~ Muscular    ~y~~k~~PED_FIREWEAPON~~w~ Heavy',
	GME1288='Enable ~p~expert mode~w~?~n~No radar or markers. Allies have limited ammo. Buy a map from a trader. It will not show your position. Quests give you areas to search.'..yesNo,
	GME1634='Expert mode assumes you already know the map and the mod. Are you sure?'..yesNo,
	GME1609='~b~~k~~CAMERA_CHANGE_VIEW_ALL_SITUATIONS~~w~   Change clothes',
	GME1108='Heavy', GME1109='Muscular', GME1110='Regular',
	GAME865='Original characters', GAME866='New survivors (1)', AME866B='New survivors (2)',
	GAME867='Other characters', GAME868='Story characters', GAME869='Custom characters',
	AME869B='To add custom skins, read the instructions in modloader\\MODLOADER GLOBAL FILES\\ExtraContent\\New Selectable Skins. Place your .dff and .txd files there.',
	GAME947='Player setup', GAME944='Companion 1', AME944B='Player 2', GAME945='Companion 2', GAME946='Companion 3',
	GAME822=scroll..'Background'..accept,
	MS111R2='Survivor', MS112R2='Trapper', MS113R2='Patrol officer', MS114R2='Anarchist',
	MS115R2='Sniper', MS116R2='Juggernaut', MS117R2='Deserter', MS118R2='Demolition expert',
	MS119R2='Disease control officer', MS120R2='Cannibal', MS125R2='Reaper',
	MS132R2='The power in your bunker finally gave out. You took the last of the supplies you had stashed a month ago and opened the steel door.',
	TX112R2='You spent your life on the move in the backcountry. Even now, you can get by with a double-barreled shotgun and a head start.',
	TX113R2='A routine call brought you face to face with a horde. It took your partner. You swore you would help anyone else you could reach.',
	TX114R2='You never cared for the old order. Now it is gone. You still have your AK, a couple of Molotovs and a bite to eat.',
	TX115R2='First came the cold hospital ward, then the long walk home. Your hands remembered the rifle before you did. The voices of your family still echo in the dark.',
	TX116R2='Alpha was sent to defend the disease control settlements in Los Santos. You carried the heavy machine gun against raiders and the infected.',
	TX117R2='Jordan wanted a man in a red shirt. You wanted to live. You deserted on your first mission, but you still have your military training.',
	TX118R2='Bravo came to Los Santos with a four-tube launcher and orders to stop armored vehicles. You still carry the launcher.',
	TX119R2='Years in disease control taught you how to stay alive. The flamethrower you salvaged from a fallen settlement helped too.',
	TX120R2='You kept the family appetite a secret for years. Now there is no one left to judge you, and food is scarce.',
	TX125R2='They called you the Reaper. You made a name hunting other mercenaries. You could always tell what people were worth. At least, you thought you could.',
	GME1521='~b~Bicycles~w~~n~Stronger, longer acceleration.',
	GME1524='~b~Motorcycles~w~~n~More power. Fire while riding.',
	GME1527='~b~Military vehicles~w~~n~Better power and handling. Rhino and Hunter use 40% of normal fuel. Patriot uses two thirds.',
}

for key,name in pairs({GME1522='Off-road vehicles',GME1523='Police and muscle cars',GME1525='Four-door sedans',
	GME1526='Armored vehicles',GME1528='Armored vehicles',GME1529='Vans',GME1530='Vans',GME1531='Sports cars'}) do
	editor[key]='~b~'..name..'~w~~n~Better power and handling.'
end

-- Controller and keyboard branches use different bindings and patrol bonuses.
local function loadouts(pad)
	local prefix=pad and 'GMBS' or 'GM_S'
	local power=pad and '~b~~k~~PED_JUMPING~+~k~~VEHICLE_ENTER_EXIT~~w~' or '~b~~k~~GROUP_CONTROL_BWD~~w~'
	local use=pad and '~b~~k~~CONVERSATION_YES~~w~' or '~b~E~w~'
	local phone=pad and '~r~~k~~PED_ANSWER_PHONE~~w~' or '~r~Q~w~'
	editor[prefix..'111']='Random weapons and perks up to level 10. ~g~+35% XP.~w~~n~Every 30 minutes, press '..power..' in a safe area to read and gain 2 skill points.'
	editor[prefix..'112']='Axe, revolver, double-barreled shotgun, rifle and frag grenades.~n~~g~+50% stamina~w~ and recovery in rural areas. ~r~+20% shotgun and rifle damage.~w~~n~Press '..power..' to sprint for 15s. Cooldown 60s.'
	editor[prefix..'113']='Baton, pump shotgun, MP5, M4 and tear gas.~n~Accuracy II. ~r~+35% pistol damage.~w~ Break down doors. '..
		(pad and 'Hits have a 15% chance to disarm and a 7% chance to knock down.' or 'Right arm hits have a 30% chance to disarm. Leg hits have a 15% chance to knock down.')
	editor[prefix..'114']='Glass bat, Colt .45, TEC-9, AK-47 and Molotovs.~n~~g~+25% ammo capacity.~w~ ~r~+40% damage to soldiers and farmers.~w~~n~Press '..power..' to take pills. Lasts 5 min. Cooldown 8 min.'
	editor[prefix..'115']='Machete, Five-SeveN, Bolt .308 or SVD, and tear gas.~n~~r~+45% sniper rifle damage.~w~~n~Hold '..use..' to steady your breath for up to 10s. Cooldown up to 30s.'
	editor[prefix..'116']='Crowbar and portable machine gun.~n~~g~+10 kg capacity.~w~ ~r~+15% machine gun damage.~w~ Less recoil. Break down doors. Press '..power..' for 50% damage reduction and 25% more damage for 10s. Cooldown 120s.'
	editor[prefix..'117']='Machete, Five-SeveN, Bizon, IA2 and frag grenades.~n~Accuracy III. ~r~+30% rifle damage.~w~~n~Hold '..power..' to play dead. No time limit or cooldown.'
	editor[prefix..'118']='Machete, grenades and Quadrocket.~n~~g~+10 kg capacity.~w~ ~r~+35% explosive damage.~w~ Disarm trapped caches.~n~Press '..power..' to turn a grenade into a mine.'
	editor[prefix..'124']='Chainsaw.~n~Metabolism III. Strong stomach. ~r~+100% chainsaw damage.~w~~n~Hold '..use..' to harvest meat or '..phone..' to eat a body.'
	editor[prefix..'125']='Golf club, Desert Eagle, XM1014 and MP5K.~n~Charisma II. Allies wait at camp indefinitely. Survivors ask to join you. Press '..(pad and phone or power)..' to take a captive for 15 to 20 min. Cooldown 30s.'
end
editor.GM_S123='Machete, Beretta, XM1014, MP5K and flamethrower.~n~Health III. Nests do not harm you up close. Stand beside a nest to burn it with 0.25 units of fuel.'
loadouts(false)
loadouts(true)

local exit='~n~~y~~k~~VEHICLE_ENTER_EXIT~~w~   Exit'
local choose=scroll..'Choose item'..accept..exit
local packHelp=choose..'~n~~r~~k~~PED_JUMPING~~w~   Skills~n~~p~~k~~PED_FIREWEAPON~~w~   Notes'..
	'~n~~p~~k~~PED_LOCK_TARGET~~w~   Recordings~n~~k~~PED_ANSWER_PHONE~~w~   Drop item~n~~p~~k~~PED_CYCLE_WEAPON_LEFT~~w~   Achievements'
local pack = {
	INV1=STR.en.item_1, INV5=STR.en.item_2, INV9=STR.en.item_3, INV18='Fuel',
	INV35=STR.en.item_4, INV90=STR.en.item_5, INV196=STR.en.item_6,
	INV3B='~1~ units', INV3C='N/A', INV88='Weight', INV153='Cash', INV187='Minutes elapsed', INV312='Minutes played',
	INV8=packHelp, INV8A=packHelp..'~n~~p~~k~~PED_CYCLE_WEAPON_RIGHT~~w~   Map', INV8B=choose,
	INV4='You ate some food.', INV6='Medkit used.', INV32='Bandage used.', INV7='~r~You do not have this item.',
	INV7B='~r~Find a fuel can first.', GAME836='~r~The food was spoiled!', INV10='~y~You are hungry.',
	INV11='~r~You are starving. Eat something before you start losing health.', INV13='~r~You are full.',
	INV23='~r~You are at full health.', INV33='~r~You have no food.', INV34='~r~You are out of medicine.',
	INV87='~r~You cannot open your backpack right now.', INV155='~r~They are at full health.',
	INV101='Food dropped.', INV102='Medkit dropped.', INV103='Bandage dropped.', INV161='Fuel can dropped.',
	INV184='Radio dropped.', INV185='Lockpick dropped.', INV223='Tools dropped.',
	INV247='~r~You cannot drop your last radio.', INV370='~r~Dirt got into the wound. You recovered very little health.',
	INV20='Take fuel from the vehicle', INV21='Refuel the vehicle', INV22='Fuel in can',
	INV26='The can is full.', INV29='The can is empty.',
	INV286=scroll..'Choose action'..accept..'~n~~r~~k~~PED_JUMPING~~w~   Refuel chainsaw or flamethrower'..exit,
	INV93='~r~Your lockpick broke.', INV94='Lock picked.', INV94B='~y~Lock picked, but the pick broke.',
	INV95='~r~This lock is already open.', INV104='~r~Your last lockpick broke.',
	INV227='AM radio', INV228='SSB radio', INV231='Call for rescue', INV232='Request supplies',
	INV233='Scan stations', INV234=scroll..'Choose action'..accept..exit, INV235='Notes', INV332='Call an airstrike',
	INV302='~r~Supplies cannot be dropped here.', INV334='~r~Mark the target on your map.', INV338='~r~That target is too far away.',
	GMD_120='Switch to FM.', GMD_121='Switch to AM.', GMD_122='Switch to SSB.',
	GMD_123='Tell the rescue team you are at the pickup point.', GMD_124='Request a military supply drop.',
	GMD_125='Scan this band for stations.', GMD_126='Read the notes that came with the radio.',
	GMD_158='Request an airstrike at your waypoint.',
	INV41='~r~Go to a rescue site before you call.', INV42='Calling for rescue.',
	INV43='~b~Rescue team~w~   We hear you. What is your location?',
	INV45='~b~Rescue team~w~   Stay there. We will be there in ~1~ min.',
	INV48='~b~Rescue team~w~   Get ready. We are almost there.',
	INV52='Return to the rescue zone now!', INV53='Time left', INV152='Point of no return',
	GMD_S2='~r~Get out of the water now!',
}
for suffix,key in pairs({['']='E',_2='Use',_3='~k~~CONVERSATION_YES~'}) do
	local press='~g~'..key..'~w~'
	pack['INV24'..suffix]='Stand by the fuel tank and press '..press..' to fill the can.'
	pack['INV25'..suffix]='Stand by the fuel tank and press '..press..' to refuel the vehicle.'
	pack['INV92'..suffix]='Stand by a vehicle door and press '..press..' to pick the lock.'
end

function M.menuEnglish(mode)
	if cur~='en' then return end
	if mode==0 then return war,pack end
	if mode==1 then return editor,pack end
	if mode==2 or mode==6 or mode==9 then return nil,pack end
end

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
