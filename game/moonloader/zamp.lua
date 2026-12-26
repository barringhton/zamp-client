script_name('ZAMP')
script_author('ZAMP')
script_description('Zombie Andreas multiplayer client')

local ffi = require 'ffi'
local P = require 'zamp.proto'
local Net = require 'zamp.net'
local W = require 'zamp.world'
local boot = require 'zamp.boot'
local ui = require 'zamp.ui'
local i18n = require 'zamp.i18n'
local mem = require 'zamp.mem'
local fixes = require 'zamp.fixes'
local names = require 'zamp.names'
local state = require 'zamp.state'
local rules = require 'zamp.rules'
local group = require 'zamp.group'
local scripttext = require 'zamp.scripttext'
local seat = require 'zamp.seat'
local inv = require 'zamp.inv'
local garage = require 'zamp.garage'
local journal = require 'zamp.journal'
local weapons = require 'zamp.weapons'
local gunmenu = require 'zamp.gunmenu'
local match = require 'zamp.match'
local keys = require 'zamp.keys'
local vk = require 'vkeys'
local wm = require 'windows.message'

ffi.cdef[[
int QueryPerformanceCounter(int64_t*);
int QueryPerformanceFrequency(int64_t*);
void* GetForegroundWindow(void);
uint32_t GetWindowThreadProcessId(void*, uint32_t*);
uint32_t GetCurrentProcessId(void);
void ExitProcess(uint32_t uExitCode);
]]

local qpc = ffi.new('int64_t[1]')
ffi.C.QueryPerformanceFrequency(qpc)
local qpf = tonumber(qpc[0]) / 1000
local function clock()
	ffi.C.QueryPerformanceCounter(qpc)
	return tonumber(qpc[0]) / qpf
end

local myPid = ffi.C.GetCurrentProcessId()
local fgPid = ffi.new('uint32_t[1]')
local function windowFocused()
	local hwnd = ffi.C.GetForegroundWindow()
	if hwnd == nil then return false end
	fgPid[0] = 0
	ffi.C.GetWindowThreadProcessId(hwnd, fgPid)
	return fgPid[0] == myPid
end

local session, net
local welcomed = false
local kicked
local info = {}
local account = {page='password', pass='', index=1}
function account.timed()
	return info.auto==2 or info.auto==6 or info.auto==9
end
function account.hasRescue()
	return info.auto==1 or account.timed()
end
function account.hasGarage()
	return info.auto==0 or account.hasRescue()
end
function account.warSide(b)
	for n,off in ipairs({0xc6f8,0xc70c,0xc72c,0xc728}) do
		if mem.i32(b+off)==1 then return n end
	end
end
local function lang(ru,en) return i18n.get()=='en' and en or ru end
ffi.cdef[[
int __cdecl zamp_login(const char*,int,const char*,int);
int __cdecl zamp_poll(char*);
]]
function account.input(msg,key)
	local a=account
	if msg~=wm.WM_KEYDOWN and msg~=wm.WM_CHAR and msg~=wm.WM_KEYUP then return end
	consumeWindowMessage(true,false)
	if key==17 or key==162 or key==163 then a.ctrl=msg==wm.WM_KEYDOWN end
	if msg==wm.WM_KEYDOWN and key==27 then a.pass=''; account.quit(); ffi.C.ExitProcess(0); return end
	if msg==wm.WM_KEYUP or a.busy or a.restartAt then return end
	if a.page=='password' then
		if msg==wm.WM_CHAR and not a.ctrl then
			local ch=ui.inputCharacter(key)
			if ch and ui.charCount(a.pass)<96 then a.error=nil; a.pass=a.pass..ch end
		elseif msg==wm.WM_KEYDOWN then
			if key==86 and a.ctrl then
				local value=ui.pasteText()
				if value and not value:find('%c') and ui.charCount(value)<=96 then a.error=nil; a.pass=value
				else a.error=lang('Проверьте длину и символы пароля','Check the password length and characters') end
			elseif key==8 then a.error=nil; a.pass=ui.trimCharacter(a.pass)
			elseif key==9 then a.signup=not a.signup; a.error=nil; a.first=nil; a.pass=''
			elseif key==13 then
				if ui.charCount(a.pass)<10 then a.error=lang('Введите хотя бы 10 символов','Enter at least 10 characters'); return end
				if a.signup then
					if not a.first then a.first,a.pass,a.error=a.pass,'',nil; return end
					if a.first~=a.pass then
						a.pass,a.first,a.error='',nil,lang('Пароли не совпали. Попробуйте ещё раз','Passwords do not match. Try again')
						return
					end
					a.first=nil
				end
				a.busy=a.dll.zamp_login(session.host,session.port,session.nick..'\n'..a.pass,a.signup and 1 or 0)==1
				a.pass=''
				a.error=not a.busy and lang('Не удалось начать вход','Could not sign in') or nil
			end
		end
	elseif msg==wm.WM_KEYDOWN and a.page=='place' then
		if key==38 or key==40 or key==87 or key==83 then a.index=3-a.index
		elseif key==13 or key==32 then
			a.resume=a.index==1
			a.page=nil
			a.pending=true
		end
	end
end

function account.draw()
	local a=account
	local w,h=getScreenResolution()
	if a.page~='place' or a.restartAt then renderDrawBox(0,0,w,h,0x55000000) end
	if a.restartAt then ui.drawHint(lang('Загрузка...','Loading...')); return end
	if a.page=='password' then
		if a.busy then
			local out=ffi.new('char[65]')
			local status=a.dll.zamp_poll(out)
			if status>1 then
				a.busy=false
				if status==200 then
					a.hello=P.writer(180):str(session.nick,48):u16(P.PROTO):str(i18n.get(),8):str(ffi.string(out),64):u8(1):string()
					a.page='wait'; a.waitSince=clock(); a.signup=false
					return
				end
				local invalid=lang('Проверьте ник и пароль','Check your nickname and password')
				a.error=({[400]=invalid,[401]=a.signup and lang('Ник занят. Нажмите Tab для входа','Name taken. Press Tab to sign in') or invalid,
					[409]=lang('Этот ник занят','This nickname is taken'),
					[429]=lang('Попробуйте через несколько секунд','Try again in a few seconds'),
					[503]=lang('Проверьте адрес и сертификат сервера','Check the server address and certificate')})[status]
					or lang('Сервер входа недоступен','Login server unavailable')
			end
		end
		ui.drawLogin(session.nick,a.signup,a.first~=nil,ui.charCount(a.pass),a.busy,a.error)
	elseif a.page=='place' then
		-- Native panel lives in Session.txt, including the control legend.
		return
	elseif clock()-a.waitSince>12000 then
		a.page,a.hello,a.error='password',nil,lang('Нет ответа. Повторите вход','No reply. Please sign in again')
	else ui.drawHint(lang('Подключение...','Connecting...')) end
end

-- Stable wire order of the 81.9e counters. The launcher redirects the
-- corresponding SCM instructions to a separate file before the game starts.
account.statKeys={}
for k in ('STATS_AIRDROPS_GOT STATS_ARMY_CAMPS_CLEARED STATS_ARMY_HELI_KILLED STATS_ARMY_KILLED STATS_ARMY_RHINO_KILLED STATS_BANDIT_HELI_KILLED STATS_BANDITS_CAMPS_CLEARED STATS_BANDITS_KILLED STATS_BANKA_FIND STATS_BANKA_USE STATS_BENZIN_IN_CAR_TOTAL STATS_BENZIN_LOST STATS_BINT_FIND STATS_BINT_USE STATS_BLEEDINGS_GOT STATS_BULLETS_FIRED STATS_BULLETS_THAT_HIT STATS_CANNIBALS_KILLED STATS_CAR_OBISKENO STATS_CARS_BLOWED STATS_CARS_HACKED STATS_CHARGER_KILLED STATS_CHASE_COUNT STATS_CORPSEBACKPACK_LOOTED STATS_CRAZY_COMPLETED STATS_DAYS_PASSED STATS_DEATHS_BY_WITCH STATS_DISTANCE_BY_BIKE STATS_DISTANCE_BY_BOAT STATS_DISTANCE_BY_CAR STATS_DISTANCE_BY_FOOT STATS_DISTANCE_BY_HELICOPTER STATS_DISTANCE_BY_PLANE STATS_DISTANCE_BY_WATER STATS_ENGINES_WORK STATS_FALL_DEATHS STATS_FERMERS_HELI_KILLED STATS_FERMERS_KILLED STATS_FIRE_DEATHS STATS_FIRE_STARTED STATS_FRACTION_WAR_COMPLETED STATS_HEADSHOOTS_GOT STATS_HEADSHOTS STATS_HEAL_FIND STATS_HEAL_USE STATS_HOURS_PLAYED STATS_HOUSE_CRACKED STATS_HOUSES_LOOTED STATS_HUNTER_KILLED STATS_INFECTED_DEATHS STATS_INFECTED_ZONES_CLEARED STATS_JIMMY_FIND STATS_JIMMY_USE STATS_KANISTRA_FIND STATS_KANISTRA_FINDED STATS_KANISTRA_FUEL_IN_TOTAL STATS_KANISTRA_USE STATS_MARODERS_KILLED STATS_MINUTES_PLAYED STATS_MISSIONS_FAILED STATS_MONTHS_PASSED STATS_NESTS_CLEARED STATS_PEOPLE_DEATHS STATS_POLICE_HELI_KILLED STATS_POPITKA_ENGINE STATS_PUST_BAGA STATS_QUESTS_COMPLETED STATS_RAIDS_FAILED STATS_RAIDS_PASSED STATS_RANDOM_ACTORS_SEE STATS_SECONDS_PLAYED STATS_STORY_COMPLETED STATS_SURV_AGRED STATS_SURV_COMPLETED STATS_SURVIVORS_KILLED STATS_SWAT_KILLED STATS_TANK_KILLED STATS_TEAMMATE_BETRAYS_FROM STATS_TEAMMATE_BETRAYS_TO STATS_TEAMMATES_GOT STATS_TEAMMATES_KILLED STATS_TRADERS_KILLED STATS_TREASURES_COLLECTED STATS_TREASURES_TRAPS STATS_VERSUS_COMPLETED STATS_WEAPON_FIND STATS_WITCH_AGRED STATS_WITCH_KILLED STATS_WITCHS_BURNED STATS_Z_KILLED_COLD STATS_Z_KILLED_VEH STATS_ZOMBIE_CLOWN_KILLED STATS_ZOMBIE_FIRE_KILLED STATS_ZOMBIE_HAZMAT_KILLED STATS_ZOMBIE_KILLED STATS_ZOMBIE_SWAT_KILLED'):gmatch('%S+') do table.insert(account.statKeys,k) end
table.insert(account.statKeys,'STATS_GAS_DEATHS')
for i=1,14 do table.insert(account.statKeys,'SALVATION_POINT'..i..'_GOT') end
table.insert(account.statKeys,'SALVATION_POINT_GOT_TOTAL')
for i=1,18 do table.insert(account.statKeys,'MUTATION'..i..'_GOT') end
table.insert(account.statKeys,'MUTATION_GOT_TOTAL')
for i=1,10 do table.insert(account.statKeys,'LORE_TAPE'..i..'_GOT') end
for _,k in ipairs({'SA','VC','LC','LCS','VCS'}) do table.insert(account.statKeys,'PACKAGES_'..k..'_GOT') end
table.insert(account.statKeys,'TOTAL_SPAWNS')
assert(#account.statKeys==147)
function account.cache(rd)
	local rows={'[SCR]'}
	for i=1,147 do rows[#rows+1]='ACHIEVEMENT'..i..'_GOT='..rd:u8() end
	for _,k in ipairs(account.statKeys) do rows[#rows+1]=k..'='..rd:u32() end
	if rd.bad then return end
	local f=io.open(getGameDirectory()..'\\saves\\ZAMP.set','wb')
	if not f then return end
	f:write(table.concat(rows,'\r\n')..'\r\n')
	f:close()
	return true
end
function account.appendStats(w)
	local f=io.open(getGameDirectory()..'\\saves\\ZAMP.set','rb')
	if not f then return end
	local values={}
	for line in f:lines() do
		local k,n=line:match('^([%w_]+)%s*=%s*(%d+)')
		if k then values[k]=tonumber(n) end
	end
	f:close()
	if not values.ACHIEVEMENT147_GOT or not values.STATS_ZOMBIE_KILLED then return end
	for i=1,147 do w:u8(values['ACHIEVEMENT'..i..'_GOT']==1 and 1 or 0) end
	for _,k in ipairs(account.statKeys) do w:u32(math.min(2147483647,values[k] or 0)) end
	return true
end
-- VariablesSet, C_DOOR and PERK_SH, build 81.9e. Each entry is
-- {rank global, required rank}, in the native purchase menu order.
do
	local ranks={}
	local function add(offset,count)
		for level=1,count do ranks[#ranks+1]={offset,level} end
	end
	for offset=0x8928,0x8940,4 do add(offset,3) end
	add(0x8944,1); add(0x8948,2)
	for offset=0x894c,0x8960,4 do add(offset,1) end
	add(0x896c,1); add(0x8970,1); add(0x8974,2); add(0x8978,2)
	add(0x3e78,2); add(0x3f04,1); add(0x3f08,1); add(0xd57c,2)
	ranks[43]={0x8974,3}
	add(0xe3a4,1); add(0xd580,1)
	ranks[46]={0x894c,2}
	add(0xf7fc,1)
	ranks[48]={0x8954,2}
	add(0xd2c4,1); add(0xdc50,1)
	assert(#ranks==50)
	function account.readSkills(rd)
		local v={level=rd:u8(),points=rd:u16(),xp=rd:u32(),target=rd:u32(),perks={}}
		for i=1,#ranks do v.perks[i]=rd:u8()==1 end
		return v
	end
	function account.writeSkills(w,b)
		local function value(off,limit)
			return math.min(limit,math.max(0,mem.i32(b+off)))
		end
		w:u8(value(0xc5dc,38)):u16(value(0xc5e0,9999)):u32(value(0xc5e4,2147483647)):u32(value(0xc5e8,2147483647))
		for _,rule in ipairs(ranks) do w:u8(value(rule[1],3)>=rule[2] and 1 or 0) end
	end

	-- The first part of PERK_SH gives a random starting build. On resume
	-- keep its thread creation and menu, replacing just the initial roll with
	-- calls to the original PERK_INSTALL subroutine in dependency order.
	function account.prepareSkills(b)
		local v=account.skills
		if not account.pending or not v or v.level==0 or not account.hasRescue() then return end
		local at=b+0x35e7a7
		if mem.u32(at)~=0x000400d6 or mem.u32(b+0x3624ff)~=0x06030006 or mem.u32(b+0x35f186)~=0x00040001 then
			ui.log('ZAMP: PERK_SH layout mismatch')
			return
		end
		local function setByte(var,n)
			mem.w16(at,4); mem.w8(at+2,2); mem.w16(at+3,var); mem.w8(at+5,4); mem.w8(at+6,n)
			at=at+7
		end
		local function branch(op,dest)
			mem.w16(at,op); mem.w8(at+2,1); mem.w32(at+3,dest)
			at=at+7
		end
		local got=0
		for i=1,#ranks do
			if v.perks[i] then
				setByte(0xfa5c,i)
				branch(0x50,0x3624ff)
				got=got+1
			end
		end
		setByte(0xfa5c,1)
		setByte(0xf624,got)
		branch(2,0x35f186)
		ui.log('=== ZAMP: level '..v.level..', perks '..got)
	end
end

function account.receive(rd)
	local a=account
	-- The server arms exactly one continuation when it accepts boarding.
	-- Let SALVAT show the entire ending before asking for the new loadout.
	if rd:left()==4 or rd:left()==15 then
		if a.ready and not a.extracted and rd:u32()==a.version then
			if rd:left()>0 then
				local id,vehicle,model,site=rd:u32(),rd:u32(),rd:u16(),rd:u8()
				if not W.boardPassenger(id,vehicle,model,site,info.map) then return end
			end
			a.extracted=true
		end
		return
	end
	local continuing=a.claim~=nil
	a.extracted,a.claim=nil,nil
	a.version,a.skin,a.saved=rd:u32(),rd:u16(),rd:u8()==1
	garage.reset(a.version,account.hasGarage(),info.map)
	a.x,a.y,a.z=rd:f32(),rd:f32(),rd:f32()
	a.hp,a.armour,a.active=rd:u16(),rd:u8(),rd:u8()
	a.vitals,a.satiety,a.fatigue=rd:u8()==1,rd:f32(),rd:f32()
	a.health,a.limit,a.protection=rd:f32(),rd:f32(),rd:f32()
	a.money,a.lifetime=rd:u32(),rd:u32()
	a.guns={}
	for i=1,13 do a.guns[i]={rd:u8(),rd:u32(),rd:u16()} end
	a.skills=a.readSkills(rd)
	a.rescues=rd:u32()
	local hasPack=rd:u8()==1
	local pack={}
	for i=1,6 do pack[i]=rd:u16() end
	a.pack=hasPack and pack or nil
	local cached=a.cache(rd)
	a.journal=journal.read(rd)
	a.faction=info.auto==0 and rd:u8() or 0
	a.origin=info.auto==1 and rd:u8() or 0
	a.style=info.auto==1 and rd:u8() or 0
	a.voice=info.auto==1 and rd:u16() or 0
	if info.auto==0 and a.faction==0 then a.saved=false end
	if not cached or rd.bad then
		kicked=lang('Не удалось открыть saves/ZAMP.set. Проверьте доступ к файлу.','Cannot open saves/ZAMP.set. Check file permissions.')
		ui.say(kicked,0xFFFF6060)
		return
	end
	local restart=a.ready or a.reconnect
	a.reconnect=false
	a.statsAt=0
	a.index,a.resume,a.pending,a.ready=1,false,false,false
	a.confirmed,a.lastStats=false,nil
	a.restartAt=nil
	a.page=nil
	if a.saved and not continuing and account.hasGarage() then a.page='place'
	else a.pending=true end
	if continuing then
		ui.log('=== ZAMP: continuing with rescued equipment')
	elseif restart then
		inv.reset()
		W.setLive(false)
		a.restartAt=clock()
		mem.w8(0xBA67A5,1)
	end
end
function account.statsOnly(now,final)
	local a=account
	if not a.ready or now<a.statsAt then return end
	local w=P.writer(760):u32(a.version)
	a.appendStats(w)
	local body=w:string()
	if #body<=4 then return end
	a.statsAt=now+3000
	if final then return body end
	if body~=a.lastStats then
		net:sendReliable(P.PROFILE,body)
		a.lastStats=body
	end
end
function account.gear(aboard)
	local a=account
	local p=mem.playerPed()
	if p==0 or mem.f32(p+mem.P_HEALTH)<=0 then return end
	-- Bit 7 means "keep the previous safe spawn" in protocol v4.
	local slot=math.min(12,mem.u8(p+mem.P_SLOT))
	local w=P.writer(aboard and 200 or 960):u32(a.version):u8(slot+((aboard or W.unsafeSpawn()) and 128 or 0))
	local base=mem.scmBase()
	if base==0 then return end
	w:f32(math.min(10000,math.max(0,mem.f32(base+0xc330))))
	w:f32(math.min(10000,math.max(0,mem.f32(base+0xc334))))
	w:f32(math.min(2000,math.max(0,mem.f32(p+mem.P_HEALTH))))
	w:f32(math.min(2000,math.max(0,mem.f32(p+mem.P_MAXHP))))
	w:f32(math.min(2000,math.max(0,mem.f32(p+mem.P_ARMOUR))))
	local cash=boot.call('getPlayerMoney',PLAYER_HANDLE)
	w:u32(cash and math.max(0,math.min(cash,99999999)) or 0xffffffff)
	local elapsed=mem.i32(base+0xc420)*3600+mem.i32(base+0xc41c)*60+mem.i32(base+0xc418)
	w:u32((info.auto==0 or info.auto==1) and math.min(315360000,math.max(0,elapsed)) or 0)
	for slot=0,12 do
		local b=p+mem.P_WEAPONS+slot*mem.WEAPON_SIZE
		local id=mem.i32(b)
		local ammo=math.min(99999,mem.u32(b+12))
		w:u8(id>=0 and id<=255 and id or 0):u32(ammo):u16(math.min(65535,ammo,mem.u32(b+8)))
	end
	a.writeSkills(w,base)
	if aboard then return w:string() end
	return w,base,p
end
function account.snapshot(now,final)
	local a=account
	if not a.ready then return end
	if a.extracted or W.dead() or W.extractionState() or not boot.inWorld() then return a.statsOnly(now,final) end
	if now<a.next then return end
	local w,base,p=a.gear(false)
	if not w then return end
	local ok,err=pcall(garage.save,net,a.version,base,p,final)
	if not ok then ui.log('ZAMP: garage save '..tostring(err)) end
	if now>=a.statsAt then
		if a.appendStats(w) and account.hasRescue() then journal.write(w,base) end
		a.statsAt=now+12000
	end
	if final then inv.append(w); return w:string() end
	net:sendReliable(P.PROFILE,w:string())
	a.next=now+4000
end
function account.quit()
	local ok,body=pcall(account.snapshot,math.huge,true)
	for _=1,3 do pcall(net.send,net,P.BYE,(ok and body) or '') end
end
local function nativeSession(base)
	return base~=0 and mem.u32(base+0x11382)==0x4a766d
		and mem.u32(base+0x426bb)==0x4a7674
end

-- Pass session data to native scripts before the first gameplay frame.
function account.localize()
	ui.inventoryLabels()
	names.localizeMenu(info.auto,i18n.menuEnglish(info.auto))
	if ui.boardKey then ui.dockLabel(ui.boardKey,ui.boardTransport) end
	if info.auto==0 then
		setGxtEntry('ZWHELP',ui.nativeText('~g~W / S~w~   Выбор фракции~n~~b~Пробел~w~   Подтвердить',
			'~g~W / S~w~   Select faction~n~~b~Space~w~   Confirm'))
	end
	if account.hasGarage() then ui.roundLabels(boot.calendarMonth()) end
	if info.auto==5 then setGxtEntry('ZCRZOBJ',ui.nativeText('Продержитесь до конца волны.','Survive until the end of the wave.')) end
end

-- On death GTA clears these globals. A login restores the selected point.
-- Rescue carries equipment to a new location. Death uses the native loadout.
function account.startRound(base)
	local a=account
	state.newRound()
	if a.escape then a.escape.second,a.escape.nextRound=nil,nil end
	a.roundWait=nil
	mem.wi32(base+0xcb0c,0)
	mem.wi32(base+0xca18,0)
	if a.skin~=65535 and account.hasRescue() then
		mem.wi32(base+0xbfe8,a.skin)
		mem.wi32(base+0xcb04,1)
		if info.auto==1 then
			mem.wi32(base+0xcb20,a.origin)
			mem.wi32(base+0xcb9c,a.voice)
		end
	end
	if a.pending then
		a.prepareSkills(base)
		if a.resume then
			mem.wf32(base+0xf2e4,a.x)
			mem.wf32(base+0xf2e8,a.y)
			mem.wf32(base+0xf2ec,a.z)
			mem.wi32(base+0xcb0c,1)
		end
	end
	local skipFlyover=account.timed() and (a.saved and a.pending or a.escape and a.escapeMS(a.escape)>=3595000)
	mem.wi32(base+0xca1c,skipFlyover and 57 or 0)
	if info.auto==1 and a.skin~=65535 then mem.wi32(base+0xca1c,100+a.style) end
	a.localize()
	if info.auto==0 and a.faction and a.faction>=1 and a.faction<=4 then
		mem.wi32(base+0xca1c,60+a.faction)
	end
	if info.auto==3 then match.startHold(base,info.map,session.param) end
	garage.start(base,a)
	mem.wi32(base+0xcaf8,1)
	a.startedAt=clock()
	ui.log('=== ZAMP: entering '..info.mode..(a.pending and a.resume and ' (continue)' or ''))
end

-- Escape runs one server clock on all clients. Use the same timestamp as
-- the world clock so reconnects, pauses and a new ped never grant extra time.
-- SALVAT and 3RD_EXP still own the cutscenes, HUD and end of the round.
function account.readEscape(rd,initial)
	local a=account
	if initial then a.escape=nil end
	if not account.timed() or rd.bad or rd:left()<12 then return end
	local stamp,ms,round=rd:u32(),rd:u32(),rd:u32()
	if rd.bad or ms>3930000 then return end
	local c=a.escape or {}
	if c.stamp and (stamp-c.stamp)%4294967296>=2147483648 then return end
	if c.round and round~=c.round then
		c.nextRound=a.ready and true or nil
		c.second,c.warned=nil,nil
	end
	c.round,c.stamp,c.ms=round,stamp,ms
	a.escape=c
end

function account.escapeMS(c)
	local delta=(W.serverNow()-c.stamp+2147483648)%4294967296-2147483648
	return c.ms+math.max(0,math.min(10000,delta))
end

function account.escapeStep(now,b)
	local a=account
	local c=a.escape
	if not c or not account.timed() or b==0 or not a.ready then return false end
	local flag=mem.i32(b+0xda08)
	if c.nextRound then
		c.nextRound=nil
		if flag==1 then
			W.setLive(false)
			a.restartAt=now
			mem.w8(0xBA67A5,1)
			return true
		end
	end
	local ms=math.min(3900000,a.escapeMS(c))
	local sec=math.floor(ms/1000)
	if c.second~=sec then
		-- Once the missiles start the HUD counts down. Keep the pack's
		-- elapsed minutes, using the native plain number in place of 61/60.
		if sec>=3600 then
			local fmt=ffi.cast('char*',b+0xca90)
			if ffi.string(fmt,6)=='INV186' then ffi.copy(fmt,'INV215',6) end
		end
		local m=math.floor(sec/60)
		local wanted=sec%60
		-- Let PLD_TME do its routine per-minute work. Only correct drift
		-- or cross a server minute that the local scene hasn't reached.
		local cur=mem.i32(b+0xc41c)*60+mem.i32(b+0xc418)
		if c.second==nil or math.abs(cur-sec)>1 or (cur>=3600)~=(sec>=3600) or sec>=3598 and sec<3600 then
			mem.wi32(b+0xc41c,m)
			mem.wi32(b+0xc418,sec==3599 and 58 or wanted)
		end
		c.second=sec
	end
	if flag==1 then
		local left=math.max(0,math.floor(3900000-ms))
		if math.abs(mem.i32(b+0xf96c)-left)>120 or left==0 then mem.wi32(b+0xf96c,left) end
		if not c.warned then
			ui.log('=== ZAMP: Escape bombardment, '..left..' ms left')
			c.warned=true
		end
	end
	return false
end

function account.step(now,dead)
	local a=account
	local base=mem.scmBase()
	if a.restartAt then
		if nativeSession(base) and mem.i32(base+0xcaf8)==0 then a.restartAt=nil
		elseif now-a.restartAt>12000 then
			kicked=lang('Не удалось начать раунд. Войдите повторно.','Could not start the round. Sign in again.')
			ui.say(kicked,0xFFFF6060)
			return
		else return end
	end
	if a.claim then
		if now-a.claim>15000 then
			kicked=lang('Не удалось загрузить вещи после спасения. Войдите повторно.','Could not load your gear after rescue. Sign in again.')
			ui.say(kicked,0xFFFF6060)
		end
		return
	end
	if boot.mainRunning() and nativeSession(base) then
		local stage=mem.i32(base+0xcaf8)
		if a.extracted and stage==0 then
			a.statsOnly(now)
			a.extracted,a.ready,a.claim=nil,false,now
			inv.reset()
			net:sendReliable(P.PROFILE,P.writer(4):u32(a.version):string())
			return
		end
		if a.page=='place' then
			if stage==0 then
				ui.placeLabels()
				mem.wi32(base+0xcaf8,8)
			end
			mem.wi32(base+0xcb0c,a.index-1)
			return
		end
		if (a.pending or a.ready) and (stage==0 or stage==8 or stage==9) then
			if a.escape and account.timed() then
				local ms=a.escapeMS(a.escape)
				-- Do not create another doomed character after the last
				-- explosions. Leave MAIN at its ordinary pre-spawn gate.
				if ms>=3900000 or a.ready and ms>=3895000 then
					if not a.roundWait then ui.log('=== ZAMP: waiting for next Escape round') end
					a.roundWait=math.max(1,math.ceil((3930000-ms)/1000))
					return
				end
			end
			a.startRound(base)
		end
	end
	if a.startedAt and base~=0 then
		if not boot.loading() and not boot.menuOn() then a.startedAt=nil
		elseif boot.showroom() then a.startedAt=now
		elseif now-a.startedAt>12000 and not boot.menuOn() and not a.page then
			ui.log(('ZAMP: loading %s, stage=%d resume=%d panel=%d inventory=%s setup=%d main=%s'):format(
				info.mode,mem.i32(base+0xcaf8),mem.i32(base+0xcb0c),mem.i32(base+0xca18),
				tostring(boot.inventoryReady()),mem.i32(base+0xd5ec),tostring(boot.mainRunning())))
			a.startedAt=nil
		end
	end
	if nativeSession(base) and mem.i32(base+0xcaf8)==10 then
		if state.prepare(now) then mem.wi32(base+0xcaf8,3) end
		return
	end
	if a.pending and nativeSession(base) and garage.step(base,a,now) then return end
	if a.perksUntil and now>=a.perksUntil then
		if base~=0 and info.auto==1 and mem.i32(base+0xe38c)==1 then mem.wi32(base+0xe38c,0) end
		a.perksUntil=nil
	end
	if a.inputUntil and now>=a.inputUntil then
		if base~=0 and account.hasRescue() then
			local g=mem.i32(base+0xca1c)
			if g>=31 and g<=33 or g==46 or g==47 or g>=50 and g<=54 then mem.wi32(base+0xca1c,0) end
		end
		a.inputUntil=nil
	end
	if dead or a.extracted or W.extractionState() then a.statsOnly(now); return end
	if a.page or not boot.inWorld() or boot.loading(now/1000) then return end
	if a.escape and a.escapeStep(now,base) then return end
	if a.pending then
		local model=mem.model(mem.playerPed())
		if a.skin==65535 or not account.hasRescue() then a.skin=model end
		if not a.confirmed then
			local w=P.writer(10):u32(a.version):u16(a.skin)
			if info.auto==0 then
				a.faction=account.warSide(base)
				if not a.faction then return end
				ui.log('=== ZAMP: War faction '..a.faction)
				w:u8(a.faction)
			elseif info.auto==1 then
				a.origin=math.max(0,math.min(10,mem.i32(base+0xcb20)))
				a.voice=math.max(0,mem.i32(base+0xcb9c))
				a.style=math.max(0,math.min(2,mem.i32(base+0xc9f0)))
				w:u8(a.origin):u8(a.style):u16(a.voice)
				ui.log('=== ZAMP: origin '..a.origin..', style '..a.style..', voice '..a.voice)
			end
			net:sendReliable(P.PROFILE,w:string())
			a.confirmed=true
			ui.log('=== ZAMP: native model '..model..', saved '..a.skin)
		end
		a.pending=false
		if (a.vitals or a.saved or a.pack) and info.auto~=4 then
			removeAllCharWeapons(PLAYER_PED)
			for slot,g in ipairs(a.guns) do
				if g[1]>0 and weapons.slot(g[1])==slot-1 and weapons.giveLocal(g[1],math.max(1,g[2])) then
					local addr=mem.playerPed()+mem.P_WEAPONS+(slot-1)*mem.WEAPON_SIZE
					mem.w32(addr+12,g[2])
					mem.w32(addr+8,math.min(g[3],g[2]))
				end
			end
			local armed=a.guns[a.active+1]
			if armed then
				local p=mem.playerPed()
				if mem.pedInCar(p)~=0 then seat.holdWeapon(p,armed[1])
				else pcall(setCurrentCharWeapon,PLAYER_PED,armed[1]) end
			end
			local pp=mem.playerPed()
			if a.limit>0 and a.limit<=2000 then mem.wf32(pp+mem.P_MAXHP,a.limit) end
			local hp=a.health>0 and a.health or a.hp>0 and a.hp or 100
			mem.wf32(pp+mem.P_HEALTH,math.min(2000,hp))
			boot.restoreArmour(pp,math.min(2000,a.protection>0 and a.protection or a.armour))
			if account.hasGarage() then
				local base=mem.scmBase()
				local current=boot.call('getPlayerMoney',PLAYER_HANDLE)
				if current and a.money<=99999999 then boot.call('givePlayerMoney',PLAYER_HANDLE,a.money-current) end
				if (info.auto==0 or info.auto==1) and a.lifetime>0 then garage.restoreTime(base,a.lifetime) end
			end
			if account.hasRescue() then
				journal.restore(base,a.journal)
				mem.wf32(base+0xc330,a.vitals and a.satiety or 600)
				mem.wf32(base+0xc334,a.vitals and a.fatigue or 0)
				local v=a.skills
				if v.level>0 and v.level<=38 and v.target>0 then
					mem.wi32(base+0xc5dc,v.level)
					mem.wi32(base+0xc5e0,v.points)
					mem.wi32(base+0xc5e4,v.xp)
					mem.wi32(base+0xc5e8,v.target)
				end
			end
		end
		inv.restore(a.pack,now)
		a.ready,a.next=true,now+2500
	end
	a.snapshot(now)
end
local lastHello, helloDelay, lastPing, pingMs = 0, 1000, 0, 0
local rttEwma, offJumps = nil, 0
local statusAt = 0
local pongs = {}
local inbox = {}
local pausedInbox = {}
local pausedTime
local tmpInbox = {}
local lastActiveAt, lastActX, lastActY, lastActH = 0, nil, nil, nil
local AFK_IDLE_MS = 60000
-- where the main loop is, reported by onD3DPresent if it stops advancing
local stage, stageMsg, mainAt, stallSent = 'start', nil, 0, false

local function loadSession()
	local s
	local ok, t = pcall(require, 'zamp.session')
	if ok and type(t) == 'table' then s = t end
	local env = os.getenv
	if env('ZAMP_HOST') then
		s = s or {}
		s.host = env('ZAMP_HOST')
	end
	if s then
		s.port = tonumber(env('ZAMP_PORT') or s.port) or 7777
		s.nick = env('ZAMP_NICK') or s.nick
		if not s.nick or s.nick=='' then return nil end
	end
	if s and not s.host then return nil end
	return s
end

-- Screenshot on the next presented frame, while the back buffer holds it.
local shotPath
local function shot(name)
	shotPath = getGameDirectory() .. '\\zamp-source\\shots\\' .. (name or 'shot') .. '.bmp'
	return shotPath
end

local function takeShot()
	local path = shotPath
	shotPath = nil
	local ok, err = require('zamp.shot').capture(path)
	if not ok then ui.log('снимок: ' .. tostring(err)) end
end

-- The game runs the map and mode number the launcher started it for
-- (session.lua). When the server runs others, restart through the launcher.
local relaunchAt
local function checkMode(mode, map, auto, now, restart)
	if restart then
		-- Keep the old scripts and profile schema together through the
		-- final save, including a restart on a different Hold base.
		relaunchAt = now + 5000
		ui.say(i18n.t('relaunch_soon',mode,map),0xFFFFD060)
		return
	end
	boot.map = map
	W.setMode(mode)
	if not session.map then
		session.map, session.auto = map, auto
	end
	if session.map == map and session.auto == auto then
		relaunchAt = nil
	elseif not relaunchAt then
		relaunchAt = now + 5000
		ui.say(i18n.t('relaunch_soon', mode, map), 0xFFFFD060)
	end
end

local function relaunch()
	relaunchAt = nil
	local ok, err = boot.relaunch(session.host, session.port, session.nick)
	if not ok then
		ui.log('перезапуск: ' .. tostring(err))
		kicked = i18n.t('relaunch_fail')
		ui.say(i18n.t('disconnected', kicked), 0xFFFF6060)
		for _ = 1, 3 do net:send(P.BYE, '') end
	end
end

local function onWelcome(rd, now)
	local id = rd:u16()
	info.mode, info.map, info.host = rd:str(), rd:str(), rd:str()
	info.auto = rd:u8()
	checkMode(info.mode, info.map, info.auto, now)
	local hour, minute, weather = rd:u8(), rd:u8(), rd:u16()
	local serverNow = rd:u32()
	W.stream = rd:u16()
	info.color = rd:u32()
	info.nick = rd:str()
	local day, month, wday = rd:u8(), rd:u8(), rd:u8()
	W.rescueSeconds=math.max(60,math.min(480,rd:u16()))
	if rd.bad then day = nil end
	helloDelay = 1000
	-- Ignore duplicate WELCOME replies from in-flight HELLO packets.
	if welcomed and id == W.myId() then
		account.readEscape(rd,false)
		boot.setClock(weather, hour, minute, day, month, wday)
		return
	end
	pcall(names.setNick, info.nick)
	W.setId(id)
	match.connected(id,info.auto==4 and rd:u8() or nil)
	W.setOffset(serverNow - now)
	account.readEscape(rd,true)
	pongs, lastPing, rttEwma, offJumps = {}, 0, nil, 0
	if net and net.setRtt then net:setRtt(0) end
	boot.setClock(weather, hour, minute, day, month, wday)
	boot.connected(info.auto)
	inv.connected()
	welcomed = true
	account.hello=nil
	ui.say(i18n.t('connected', info.host, info.nick, id), 0xFF80FF80)
end

local function onPong(rd, now)
	local t, srv = rd:u32(), rd:u32()
	if rd.bad then return end
	srv = require('zamp.motion').unwrap(srv, W.serverNow())
	local rtt = (now % 4294967296) - t
	if rtt < -2147483648 then rtt = rtt + 4294967296 end
	if rtt < 0 or rtt > 5000 then return end
	local alpha = #pongs < 4 and 0.5 or 0.25
	rttEwma = rttEwma and (rttEwma + (rtt - rttEwma) * alpha) or rtt
	pingMs = math.floor(rttEwma + 0.5)
	W.setPing(pingMs)
	if net and net.setRtt then net:setRtt(pingMs) end
	pongs[#pongs + 1] = {rtt = rtt, off = srv + rtt / 2 - now}
	if #pongs > 12 then table.remove(pongs, 1) end
	local best = pongs[1]
	for _, p in ipairs(pongs) do
		if p.rtt < best.rtt then best = p end
	end
	local cur = W.serverNow() - now
	if #pongs <= 4 then
		offJumps = 0
		W.setOffset(best.off)
		return
	end
	-- Ignore single outlier RTT spikes for clock offset updates.
	if rtt > best.rtt * 2 + 60 then return end
	if math.abs(best.off - cur) > 300 then
		offJumps = offJumps + 1
		if offJumps >= 2 then
			offJumps = 0
			W.setOffset(best.off)
		end
	else
		offJumps = 0
		W.setOffset(cur + (best.off - cur) * 0.15)
	end
end

local function onChat(rd)
	local from, kind, text = rd:u16(), rd:u8(), rd:str16()
	if kind == 1 then
		ui.say(text, 0xFFFFD060)
	elseif kind == 2 then
		ui.say('* ' .. text, 0xFFC080FF)
	else
		local p = W.players[from]
		local nick = (from == W.myId() and info.nick) or (p and p.nick) or ('#' .. from)
		local color = (from == W.myId() and info.color) or (p and p.color) or 0xFFFFFFFF
		ui.say(nick .. ': ' .. text, color)
	end
end

local specTarget = 0
local specArea = 0
local isRcon = false
local wpScanAt = 0
local lastWpX, lastWpY = nil, nil
local pendingMapTp = nil -- {x, y, step, tries, car, freezeOn}

local function probeSafeGroundZ(wx, wy)
	-- Probe from high sky straight down with buildings+objects collision (handles bridges,
	-- roofs, hills, and ZA custom mapping), falling back to getGroundZFor3dCoord.
	local okL, hit, col = pcall(processLineOfSight, wx, wy, 450.0, wx, wy, -50.0, true, false, false, true, false, false, false, false)
	if okL and hit and type(col) == 'table' and col.position and type(col.position[3]) == 'number' and col.position[3] > -40 then
		return col.position[3]
	end
	for _, startZ in ipairs({450.0, 150.0, 60.0, 25.0}) do
		local okG, gz = pcall(getGroundZFor3dCoord, wx, wy, startZ)
		if okG and type(gz) == 'number' and gz == gz and math.abs(gz) > 0.05 then
			return gz
		end
	end
	return nil
end

local function tickMapTp()
	-- 1. Check for a pause-menu map waypoint whenever gameplay is active (MoonLoader
	-- pauses main() while inside Esc -> Map, so this fires on the very first frame
	-- after closing the pause menu!). Server strictly verifies p.Rcon on /tpmap.
	if not pendingMapTp and isRcon and welcomed and boot.inWorld() and not boot.menuOn() and specTarget == 0 then
		local tnow = clock()
		if tnow - wpScanAt >= 150 then
			wpScanAt = tnow
			local okW, wx, wy = pcall(group.getTargetBlip)
			if okW and wx and wy and wx == wx and wy == wy then
				if not lastWpX or math.abs(wx - lastWpX) > 1.5 or math.abs(wy - lastWpY) > 1.5 then
					lastWpX, lastWpY = wx, wy
					net:sendReliable(P.CHAT, P.writer(96):str16(string.format('/tpmap %.2f %.2f', wx, wy)):string())
				end
			else
				lastWpX, lastWpY = nil, nil
			end
		end
	end

	-- 2. Execute streaming-safe ground-probed teleport once server authorizes (flags == 26).
	if not pendingMapTp then return end
	local tp = pendingMapTp
	local pp = mem.playerPed()
	if pp == 0 then pendingMapTp = nil; return end
	local wx, wy = tp.x, tp.y
	if tp.step == 0 then
		if mem.u8(0xB72914) ~= 0 then
			if type(setActiveInterior) == 'function' then pcall(setActiveInterior, 0) end
			mem.w8(0xB72914, 0)
			pcall(setCharInterior, PLAYER_PED, 0)
		end
		local carPtr = mem.pedInCar(pp)
		if carPtr ~= 0 and mem.u32(carPtr + mem.V_DRIVER) == pp then
			tp.car = storeCarCharIsInNoSave(PLAYER_PED)
			pcall(setVehicleInterior, tp.car, 0)
			pcall(freezeCarPosition, tp.car, true)
			pcall(setCarCoordinates, tp.car, wx, wy, 220.0)
		else
			if carPtr ~= 0 then
				pcall(seat.endDriveBy, pp)
				pcall(warpCharFromCarToCoord, PLAYER_PED, wx, wy, 220.0)
			end
			pcall(freezeCharPosition, PLAYER_PED, true)
			mem.setPos(pp, wx, wy, 220.0)
			mem.setVel(pp, 0, 0, 0)
			mem.syncRW(pp)
		end
		pcall(requestCollision, wx, wy)
		pcall(loadScene, wx, wy, 50.0)
		tp.step = 1
		tp.tries = 0
		W.grantSpawnShield(3000)
		return
	end

	tp.tries = tp.tries + 1
	pcall(requestCollision, wx, wy)
	if tp.tries < 3 then return end
	local gz = probeSafeGroundZ(wx, wy)
	if not gz and tp.tries < 18 then
		if tp.tries == 6 or tp.tries == 12 then pcall(loadScene, wx, wy, 30.0) end
		return
	end
	-- GTA's ground ray can return the seabed. Use the water surface
	-- when it is above the ground but keep dry land below sea level.
	if not gz or gz<0 then
		local ok,water,level=pcall(getWaterHeightAtCoords,wx,wy,0)
		if ok and type(water)=='number' then level,water=water,true end
		if ok and water and type(level)=='number' and level>(gz or -100) then gz=level
		elseif gz and gz< -20 then gz=0 end
	end
	local finalZ = (gz or 20.0) + (tp.car and 1.3 or 1.1)
	if tp.car and doesVehicleExist(tp.car) then
		pcall(setCarCoordinates, tp.car, wx, wy, finalZ)
		pcall(freezeCarPosition, tp.car, false)
	else
		pcall(setCharCoordinates, PLAYER_PED, wx, wy, finalZ)
		mem.setVel(pp, 0, 0, 0)
		pcall(freezeCharPosition, PLAYER_PED, false)
	end
	pcall(restoreCameraJumpcut)
	pcall(setCameraBehindPlayer)
	pcall(group.clearTargetBlip)
	lastWpX, lastWpY = nil, nil
	W.grantSpawnShield(2500)
	ui.say(i18n.t('tp_map_done', wx, wy, finalZ), 0xFF80FF80)
	pendingMapTp = nil
end

local function stopSpecClient(rx, ry, rz, rarea)
	specTarget = 0
	pcall(restoreCameraJumpcut)
	pcall(setCameraBehindPlayer)
	pcall(setCharVisible, PLAYER_PED, true)
	pcall(freezeCharPosition, PLAYER_PED, false)
	pcall(setCharCollision, PLAYER_PED, true)
	if not W.isGod() then pcall(setCharProofs, PLAYER_PED, false, false, false, false, false) end
	if rx and (rx ~= 0 or ry ~= 0 or rz ~= 0) then
		if rarea ~= nil and rarea <= 18 and mem.u8(0xB72914) ~= rarea then
			if type(setActiveInterior) == 'function' then pcall(setActiveInterior, rarea) end
			mem.w8(0xB72914, rarea)
			pcall(setCharInterior, PLAYER_PED, rarea)
		end
		pcall(requestCollision, rx, ry)
		pcall(setCharCoordinates, PLAYER_PED, rx, ry, rz + 0.4)
	end
end

local function tickSpec()
	if specTarget == 0 then return end
	local pp = mem.playerPed()
	local r = W.ents[specTarget]
	local p = W.players[specTarget]
	if not p then
		stopSpecClient()
		return
	end
	local tx, ty, tz, th, hp, ar, tarea
	if r and r.samples and #r.samples > 0 then
		local s = r.samples[#r.samples]
		tx, ty, tz, th, hp, ar, tarea = s.x, s.y, s.z, s.h or 0, s.hp or 0, s.ar or 0, s.area or 0
		if r.ptr and r.ptr ~= 0 and r.made and r.handle and mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, r.handle) == r.ptr then
			local px, py, pz = mem.pos(r.ptr)
			if px and px == px then tx, ty, tz = px, py, pz end
			th = mem.f32(r.ptr + mem.P_ROT)
		end
	end
	if tx and tx == tx then
		if tarea ~= nil and tarea <= 18 and mem.u8(0xB72914) ~= tarea then
			if type(setActiveInterior) == 'function' then pcall(setActiveInterior, tarea) end
			mem.w8(0xB72914, tarea)
			pcall(setCharInterior, PLAYER_PED, tarea)
		end
		if pp ~= 0 then
			pcall(requestCollision, tx, ty)
			pcall(setCharVisible, PLAYER_PED, false)
			pcall(freezeCharPosition, PLAYER_PED, true)
			pcall(setCharCollision, PLAYER_PED, false)
			pcall(setCharProofs, PLAYER_PED, true, true, true, true, true)
			mem.setPos(pp, tx, ty, tz - 15.0)
			mem.setVel(pp, 0, 0, 0)
			mem.syncRW(pp)
		end
		local cx = tx + math.sin(th) * 4.5
		local cy = ty - math.cos(th) * 4.5
		local cz = tz + 1.8
		pcall(setFixedCameraPosition, cx, cy, cz, 0.0, 0.0, 0.0)
		pcall(pointCameraAtPoint, tx, ty, tz + 0.5, 2)
		ui.drawHint(i18n.t('spec_hint', p.nick or '?', specTarget, math.floor(hp or 0), math.floor(ar or 0)))
	end
end

local function onSpawn(rd)
	if not welcomed then return end
	local x, y, z, h, flags = rd:f32(), rd:f32(), rd:f32(), rd:f32(), rd:u8()
	local area = rd:left() > 0 and rd:u8() or nil
	if flags == 16 then
		local on = x > 0.5
		W.setGod(on)
		ui.say(i18n.t(on and 'god_on' or 'god_off'), on and 0xFF80FF80 or 0xFFFFD060)
		return
	elseif flags == 17 then
		local pp = mem.playerPed()
		if pp ~= 0 then
			local px, py, pz = mem.pos(pp)
			local boost = (x > 0.5 and x < 30) and x or 4.5
			if mem.pedInCar(pp) ~= 0 then
				pcall(seat.endDriveBy, pp)
				pcall(warpCharFromCarToCoord, PLAYER_PED, px, py, pz + boost)
			else
				mem.setPos(pp, px, py, pz + boost)
				mem.setVel(pp, 0, 0, 0.22)
				mem.syncRW(pp)
			end
		end
		return
	elseif flags == 18 then
		local pp = mem.playerPed()
		if pp ~= 0 then
			if mem.hasJetpack(pp) then
				pcall(clearCharTasksImmediately, PLAYER_PED)
				ui.say(i18n.t('jetpack_off'), 0xFFFFD060)
			else
				if mem.pedInCar(pp) ~= 0 then
					local px, py, pz = mem.pos(pp)
					pcall(warpCharFromCarToCoord, PLAYER_PED, px, py, pz + 0.5)
				end
				pcall(taskJetpack, PLAYER_PED)
				ui.say(i18n.t('jetpack_on'), 0xFF80FF80)
			end
		end
		return
	elseif flags == 19 then
		ui.clear()
		return
	elseif flags == 20 then
		local tid = math.floor(h + 0.5)
		if tid > 0 then
			local pp = mem.playerPed()
			if pp ~= 0 and mem.pedInCar(pp) ~= 0 then
				pcall(seat.endDriveBy, pp)
				pcall(warpCharFromCarToCoord, PLAYER_PED, x, y, z - 15.0)
			end
			specTarget = tid
			specArea = area or 0
			if pp ~= 0 then
				pcall(requestCollision, x, y)
				if specArea <= 18 and mem.u8(0xB72914) ~= specArea then
					if type(setActiveInterior) == 'function' then pcall(setActiveInterior, specArea) end
					mem.w8(0xB72914, specArea)
					pcall(setCharInterior, PLAYER_PED, specArea)
				end
				pcall(setCharVisible, PLAYER_PED, false)
				pcall(freezeCharPosition, PLAYER_PED, true)
				pcall(setCharCollision, PLAYER_PED, false)
				pcall(setCharProofs, PLAYER_PED, true, true, true, true, true)
				mem.setPos(pp, x, y, z - 15.0)
				mem.setVel(pp, 0, 0, 0)
				mem.syncRW(pp)
			end
		end
		return
	elseif flags == 21 then
		stopSpecClient(x, y, z, area)
		return
	elseif flags == 22 then
		pcall(givePlayerMoney, PLAYER_HANDLE, math.floor(x + 0.5))
		return
	elseif flags == 23 then
		pcall(weapons.giveLocal, math.floor(x + 0.5), math.floor(y + 0.5))
		return
	elseif flags == 24 then
		local tid = math.floor(h + 0.5)
		local tnick = (tid == W.myId() and info.nick) or (W.players[tid] and W.players[tid].nick) or ''
		gunmenu.open(tid, tnick)
		return
	elseif flags == 25 then
		isRcon = x > 0.5
		return
	elseif flags == 26 then
		pendingMapTp = {x = x, y = y, step = 0, tries = 0}
		return
	end
	if flags % 2 == 1 then
		setCharHealth(PLAYER_PED, 0)
		return
	end
	local teamBits = math.floor(flags / 4) % 4
	if teamBits ~= 0 then
		if info.auto~=4 or rd.bad then return end
		local want = teamBits == 1 and 0 or 1
		match.setTeam(x)
		ui.say(i18n.t('versus_team', want == 0 and i18n.t('team_surv') or i18n.t('team_inf')), 0xFFFFD060)
		return
	end
	if math.floor(flags / 2) % 2 == 1 then
		setCharHealth(PLAYER_PED, 100)
	end
	if x == 0 and y == 0 and z == 0 then return end
	local pp = mem.playerPed()
	requestCollision(x, y)
	if area ~= nil and area <= 18 and mem.u8(0xB72914) ~= area then
		if type(setActiveInterior) == 'function' then pcall(setActiveInterior, area) end
		mem.w8(0xB72914, area)
		setCharInterior(PLAYER_PED, area)
	end
	local carPtr = pp ~= 0 and mem.pedInCar(pp) or 0
	if carPtr ~= 0 and mem.u32(carPtr + mem.V_DRIVER) == pp then
		local car = storeCarCharIsInNoSave(PLAYER_PED)
		if area ~= nil then pcall(setVehicleInterior, car, area) end
		setCarCoordinates(car, x, y, z + 0.4)
	elseif carPtr ~= 0 then
		pcall(seat.endDriveBy, pp)
		warpCharFromCarToCoord(PLAYER_PED, x, y, z + 0.4)
	elseif z < 1.0 and pp ~= 0 then
		mem.setPos(pp, x, y, z + 0.4)
		mem.setVel(pp, 0, 0, 0)
		mem.syncRW(pp)
	else
		setCharCoordinates(PLAYER_PED, x, y, z + 0.4)
	end
	if h ~= 0 then setCharHeading(PLAYER_PED, h) end
	W.grantSpawnShield(2000)
end

local function dispatch(typ, payload, now)
	local rd = P.reader(payload)
	if typ == P.WELCOME then onWelcome(rd, now)
	elseif typ == P.SYNC then W.onSync(rd)
	elseif typ == P.NEW then W.onNew(rd)
	elseif typ == P.DEL then W.onDel(rd)
	elseif typ == P.BIND then W.onBind(rd)
	elseif typ == P.SEAT then W.onSeat(rd)
	elseif typ == P.POPULATION then W.population(rd:u8())
	elseif typ == P.AIR then W.onAir(rd)
	elseif typ == P.TAKEN_PICKUPS then W.takenPickups(rd)
	elseif typ == P.OWNER then W.onOwner(rd)
	elseif typ == P.HIT then W.onHit(rd)
	elseif typ == P.TAKE then W.onTake(rd)
	elseif typ == P.EVENT then W.onEvent(rd)
	elseif typ == P.PONG then onPong(rd, now)
	elseif typ == P.CHAT then onChat(rd)
	elseif typ == P.JOIN then
		local id, nick, color = rd:u16(), rd:str(), rd:u32()
		W.join(id, nick, color)
	elseif typ == P.LEAVE then W.leave(rd:u16())
	elseif typ == P.TIME then
		local weather, hour, minute = rd:u16(), rd:u8(), rd:u8()
		local day, month, wday = rd:u8(), rd:u8(), rd:u8()
		if rd.bad then day = nil end
		account.readEscape(rd,false)
		boot.setClock(weather, hour, minute, day, month, wday)
	elseif typ == P.SPAWN then onSpawn(rd)
	elseif typ == P.KICK then
		kicked = rd:str16()
		ui.say(i18n.t('disconnected', kicked), 0xFFFF6060)
	elseif typ == P.STATE then state.onState(rd, now)
	elseif typ == P.STATEDEF then state.onDef(rd, now)
	elseif typ == P.TWIN then W.onTwin(rd)
	elseif typ == P.GROUP then group.onGroup(rd)
	elseif typ == P.MEET then group.onMeet(rd)
	elseif typ == P.CAMP then W.onCamp(rd)
	elseif typ == P.PARTY then garage.receive(rd)
	elseif typ == P.PROFILE then account.receive(rd)
	elseif typ == P.INV then inv.onInv(rd)
	elseif typ == P.GIVE then inv.onGive(rd,W.myId())
	elseif typ == P.MATCH then
		if not relaunchAt then match.onMatch(rd, now, W.serverNow()) end
	elseif typ == P.AFK then
		local id, afk, since = rd:u16(), rd:u8(), rd:u32()
		local stopped=afk
		if rd:left()>0 then stopped=rd:u8() end
		if not rd.bad and W.setAfk then W.setAfk(id, afk ~= 0, since, stopped ~= 0) end
	elseif typ == P.MODE then
		local mode,map,kind = rd:str(),rd:str(),rd:u8()
		if not rd.bad then checkMode(mode,map,kind,now,true) end
	end
end

local function pump(now)
	if pausedTime then
		pcall(dispatch,P.TIME,pausedTime,now)
		pausedTime=nil
	end
	if #pausedInbox > 0 then
		for i = 1, #pausedInbox do
			local m = pausedInbox[i]
			pausedInbox[i] = nil
			stage, stageMsg = 'msg', m[1]
			local ok, err = pcall(dispatch, m[1], m[2], now)
			if not ok then ui.log('пакет ' .. m[1] .. ': ' .. tostring(err)) end
			if kicked then return end
		end
	end
	for k = #inbox, 1, -1 do inbox[k] = nil end
	net:poll(inbox)
	for _, m in ipairs(inbox) do
		stage, stageMsg = 'msg', m[1]
		local ok, err = pcall(dispatch, m[1], m[2], now)
		if not ok then ui.log('пакет ' .. m[1] .. ': ' .. tostring(err)) end
		if kicked then return end
	end
end

local function ping(now, pausedFlag, focusLost)
	lastPing = now
	local flags = 0
	local stopped=pausedFlag or boot.menuOn() or false
	if stopped~=W.pauseSent then W.pauseRepeat=now+180 end
	W.pauseSent=stopped
	if stopped then flags = flags + 1 end
	if lastActiveAt > 0 and now - lastActiveAt > AFK_IDLE_MS then flags = flags + 2 end
	if W.live and not W.dead() and flags % 2 == 0 then flags = flags + 4 + W.specialSlots() * 8 end
	local data=P.writer(9):u32(math.floor(now) % 4294967296):u16(pingMs):u8(flags):u8(0x80)
	if focusLost then data:u8(1) end
	net:send(P.PING,data:string())
end

-- Keep brief key taps between two game updates. Continuous input, bindings
-- and panel navigation are still handled by GTA and the stock scripts.
local bit=require 'bit'
local panelPad = {[87]={1,-128},[83]={1,128},[38]={1,-128},[40]={1,128},
	[37]={0,-128},[39]={0,128},[32]={16,255},[13]={15,255}}
local function panelEvent(msg,key,flags)
	if msg==wm.WM_KILLFOCUS then account.tap=nil; account.passengerAt=nil; return end
	if msg~=wm.WM_KEYDOWN and msg~=wm.WM_KEYUP then return end
	if not welcomed or ui.typing() or gunmenu.isOpen() or boot.menuOn() or not windowFocused() then
		account.tap=nil; return
	end
	if msg==wm.WM_KEYUP then
		if account.tap and account.tap.key==key then account.tap.released=true end
		return
	end
	if bit.band(flags or 0,0x40000000)~=0 then return end
	if (key==vk.VK_F or key==13) and W.live and not ui.panelOpen() and not boot.showroom() then
		W.driverKey()
	end
	-- Keep even a G tap that starts and ends between two game frames.
	if key==vk.VK_G and W.live and not ui.panelOpen() and not boot.showroom() then
		account.passengerAt=clock()
		return
	end
	local b=mem.scmBase()
	if b==0 or not account.hasGarage() then return end
	if boot.showroom() and key>=49 and key<=53 then
		local gate=mem.i32(b+0xca1c)
		if gate==90 or (gate==80 and key<=51) then
			mem.wi32(b+0xca1c,gate+key-48)
			return
		end
	end
	local answer=key==89 or key==78
	local pad=panelPad[key]
	if boot.showroom() and (key==16 or key==160) then pad={14,255} end
	if ((boot.showroom() or mem.i32(b+0xd154)==1) and (pad or answer))
		or (answer and W.live and ui.helpVisible) then
		account.tap={key=key,pad=pad or {key==89 and 11 or 10,255},at=clock()}
	elseif account.hasRescue() and W.live and boot.inventoryReady() and mem.i32(b+0xd154)==0 then
		local gate=key==76 and 47 or key==mem.i32(b+0xcfc0) and 33 or key==mem.i32(b+0xcfe0) and 31 or key==mem.i32(b+0xcfe4) and 32
		if key==80 and info.auto==1 then
			account.tap={key=key,perks=true,at=clock()}
		elseif key==mem.i32(b+0xcad8) then
			account.tap={key=key,use=true,at=clock()}
		elseif gate then account.tap={key=key,gate=gate,at=clock()} end
	end
end

local function panelStep(now)
	local tap=account.tap
	account.tap=nil
	if not tap or not tap.released or now-tap.at>140 or ui.typing() or account.page
		or boot.menuOn() or not windowFocused() then return end
	local b=mem.scmBase()
	if b==0 then return end
	if tap.perks and W.live and info.auto==1 and not ui.panelOpen() and mem.i32(b+0xe38c)==0 then
		mem.wi32(b+0xe38c,1)
		account.perksUntil=now+180
		return
	end
	if tap.use and W.live and not ui.panelOpen() then
		local _,boarding=W.extractionState()
		local slot=not boarding and garage.nearCompanion(b)
		if boarding then tap.gate=46 elseif slot then tap.gate=50+slot end
	end
	if tap.pad and (boot.showroom() or mem.i32(b+0xd154)==1 or ((tap.key==89 or tap.key==78) and W.live and ui.helpVisible)) then
		setGameKeyState(tap.pad[1],tap.pad[2])
	elseif tap.gate and W.live and boot.inventoryReady() and mem.i32(b+0xd154)==0 and mem.i32(b+0xca1c)==0 then
		mem.wi32(b+0xca1c,tap.gate)
		account.inputUntil=now+180
	end
end

function onWindowMessage(msg, wparam, lparam)
	if not net then return end
	-- WM_KILLFOCUS / WM_ACTIVATEAPP may be the last message before a
	-- fullscreen game stops drawing. A running client cancels the hint
	-- on its very next simulation sample, including background play.
	if welcomed and W.live and not kicked and (msg==8 or (msg==28 and wparam==0)) then
		local now=clock()
		if not W.lastFocusHint or now-W.lastFocusHint>200 then
			W.lastFocusHint,W.resendPlayer=now,true
			pcall(ping,now,true==W.pauseSent,true)
		end
	end
	if account.page and not kicked then
		if boot.menuOn() and (wparam==27 or wparam==13) then return end
		account.input(msg,wparam)
		return
	end
	if msg == wm.WM_KEYDOWN or msg == wm.WM_CHAR or msg == wm.WM_LBUTTONDOWN or msg == wm.WM_RBUTTONDOWN then
		lastActiveAt = clock()
	end
	if not kicked and boot.showroom() and windowFocused() and (msg==wm.WM_KEYDOWN or msg==wm.WM_CHAR or msg==wm.WM_KEYUP) then
		garage.nameKey(wm,msg,wparam)
	end
	if not kicked then panelEvent(msg,wparam,lparam) end
	local allowOpen = not gunmenu.isOpen() and not boot.menuOn() and not kicked and not boot.showroom() and not ui.panelOpen()
	local line = ui.onWindowMessage(msg, wparam, lparam, wm, vk, allowOpen)
	if line and line ~= '' then
		local cmd, arg = line:match('^%s*(/%S+)%s*(.-)%s*$')
		local lcmd = cmd and cmd:lower() or ''
		if lcmd == '/q' or lcmd == '/quit' then
			ui.close()
			if net then
				account.quit()
				pcall(net.service, net)
				pcall(net.close, net)
			end
			ffi.C.ExitProcess(0)
			return
		elseif lcmd=='/rescue' then
			if account.hasRescue() then W.rescueSite(info.map,info.auto==1)
			else ui.say(lang('В этом режиме нет спасения.','Rescue is unavailable in this mode.'),0xFFFFD060) end
			return
		elseif lcmd == '/language' or lcmd == '/lang' then
			if arg == '' then
				ui.say(i18n.t('lang_now'), 0xFFFFD060)
			elseif i18n.set(arg) then
				if welcomed then account.localize() end
				ui.say(i18n.t('lang_set'), 0xFF80FF80)
				if welcomed then
					net:sendReliable(P.CHAT, P.writer(64):str16('/language ' .. i18n.get()):string())
				end
			else
				ui.say(i18n.t('lang_usage'), 0xFFFFD060)
			end
		elseif welcomed then
			net:sendReliable(P.CHAT, P.writer(512):str16(line):string())
		end
	end
	if welcomed and not kicked and not ui.typing() and not boot.menuOn() and windowFocused() then
		if gunmenu.isOpen() then
			local ok, err = pcall(gunmenu.onWindowMessage, msg, wparam, wm, vk, lparam)
			if not ok then ui.log('оружие: ' .. tostring(err)) end
		else
			local ok, err = pcall(inv.onWindowMessage, msg, wparam, lparam, wm, vk, clock())
			if not ok then ui.log('инвентарь: ' .. tostring(err)) end
		end
	end
end

-- Runs every presented frame, also while the game is paused or minimised.
-- Some full-screen setups suspend both main and Present on Alt-Tab. Once
-- the server's ten-minute silent AFK lease is over, queued traffic belongs
-- to the old session. Do not refresh its heartbeat or simulate a local life.
function account.expired(now)
	return welcomed and lastPing>0 and mainAt>0 and now-math.max(lastPing,mainAt)>601000
end

function onD3DPresent()
	ui.ready = true
	if shotPath then pcall(takeShot) end
	if not net or kicked then return end
	if account.page then
		if boot.menuOn() then ui.drawHint(lang('Нажмите Esc, чтобы продолжить вход','Press Esc to continue signing in'))
		else account.draw() end
		if not welcomed then return end
	end
	local now = clock()
	if account.expired(now) then return end
	local okM, menuOn = pcall(boot.menuOn)
	local focused = windowFocused()
	if not focused or menuOn then
		-- An intentional pause stops main(). Don't report its first
		-- resumed frame as a script stall to the server.
		stallSent=true
	end
	if ui.typing() and ((okM and menuOn) or not focused) then
		ui.close()
		pcall(keys.step, now, false)
	end
	local paused = (mainAt > 0 and now - mainAt > 500) or (okM and menuOn)
	if mainAt > 0 and now - mainAt > 3000 and not stallSent and focused and not (okM and menuOn) then
		stallSent = true
		local text = 'main loop stalled at ' .. stage .. (stage == 'msg' and (' ' .. tostring(stageMsg)) or '') .. ' / ' .. W.where()
		ui.log(text)
	end
	if welcomed then
		pcall(boot.applyClock)
		local okL, loading = pcall(boot.loading, now / 1000)
		if okM and not menuOn and okL and not loading and not paused then
			pcall(W.beforePresent)
			pcall(fixes.trimAudio)
		end
		-- While paused (Alt-Tab or Esc menu), main() stops running: keep ACKing
		-- reliable messages and buffering them for main(), dropping transient
		-- unreliable packets. Keep the latest clock and all membership changes.
		if paused and mainAt > 0 then
			for k = #tmpInbox, 1, -1 do tmpInbox[k] = nil end
			net:poll(tmpInbox)
			for i = 1, #tmpInbox do
				local m = tmpInbox[i]
				local t = m[1]
				if t == P.PONG then
					pcall(onPong, P.reader(m[2]), now)
				elseif t == P.TIME then
					pausedTime=m[2]
				elseif t ~= P.SYNC and (t ~= P.GROUP or m[3]) then
					local transient = false
					if t == P.EVENT and #m[2] >= 3 then
						local ev = m[2]:byte(3)
						transient = ev==P.EV_SHOT or ev==P.EV_EXPLOSION or ev==P.EV_THROW
							or ev==P.EV_CARACT or ev==P.EV_SOUND3D or ev==P.EV_FLIGHT
							or ev==P.EV_IMPACT or ev==P.EV_GROUND_FIRE or ev==P.EV_FIRE
					elseif t == P.HIT then
						transient=P.reader(m[2]):u32()==W.myId()
					elseif t == P.SEAT then
						transient=m[2]:byte(1)==4
					end
					if not transient and #pausedInbox < 4096 then
						pausedInbox[#pausedInbox + 1] = m
					end
				end
			end
			net:service()
		end
		-- Present keeps running while the native arena loads. Preserve
		-- acknowledgements but do not hand the game to a different host
		-- during this short gap between scripts. Esc still pauses at once.
		local loadingArena=okL and loading and not menuOn and (info.auto==4 or info.auto==5)
			and now-mainAt<3500
		local reportPause=paused and not loadingArena
		if W.pauseSent~=reportPause or now-lastPing>1000 or (W.pauseRepeat and now>=W.pauseRepeat) then
			W.pauseRepeat=nil
			ping(now, reportPause)
		end
	end
end

-- Where every SCM script stands; when the game quits, the one that called
-- ExitProcess is still parked right after that call.
local function scriptIPs()
	local base, out, s = mem.scmBase(), {}, mem.u32(mem.ACTIVE_SCRIPTS)
	for _ = 1, 400 do
		if s == 0 then break end
		local name = ffi.string(ffi.cast('const char*', s + 8), 8):gsub('%z.*', '')
		out[#out + 1] = string.format('%s@%X', name, mem.u32(s + 0x14) - base)
		s = mem.u32(s)
	end
	return table.concat(out, ' ')
end

function onScriptTerminate(s, quit)
	if s == thisScript() and quit then pcall(function() ui.log('игра закрывается: ' .. scriptIPs()) end) end
	if s == thisScript() then
		pcall(fixes.clear)
		pcall(names.clear)
		pcall(rules.clear)
		pcall(group.clear)
		pcall(match.reset)
	end
	if s == thisScript() and net then
		account.quit()
		W.reset()
		net:close()
	end
end

local function openNet()
	net = nil
	while not net do
		local n, err = Net.open(session.host, session.port, clock)
		if n then net = n else ui.log('сокет ' .. tostring(err)); wait(1000) end
	end
	W.init(net, clock)
	state.init(net)
	inv.init(net, W.players)
	gunmenu.init(net)
	match.init(net)
end

-- The server stopped answering: it restarted or dropped us. Start a new
-- session from a new socket; the server replaces our silent old one.
local function reconnect()
	account.roundWait=nil
	account.reconnect=account.ready or account.claim~=nil or account.reconnect
	account.claim,account.extracted=nil,nil
	account.page,account.hello,account.ready='password',nil,false
	account.busy,account.signup,account.pass,account.error,account.first=false,false,'',nil,nil
	ui.say(i18n.t('reconnecting'), 0xFFFF6060)
	ui.log('переподключение')
	W.reset()
	pcall(match.reset)
	if group.reset then pcall(group.reset) elseif group.clear then pcall(group.clear) end
	if state.reset then pcall(state.reset) end
	if inv.reset then pcall(inv.reset) else pcall(inv.connected) end
	for k in pairs(W.players) do W.players[k] = nil end
	net:close()
	openNet()
	welcomed, lastHello, helloDelay = false, 0, 1000
	isRcon, pendingMapTp = false, nil
	pongs, lastPing, pingMs, rttEwma, offJumps = {}, 0, 0, nil, 0
	pausedTime=nil
	for k = #pausedInbox, 1, -1 do pausedInbox[k] = nil end
	lastActiveAt, lastActX, lastActY, lastActH = 0, nil, nil, nil
	statusAt, relaunchAt = 0, nil
end

function main()
	session = loadSession()
	if not session then
		ui.log('нет session.lua, одиночная игра')
		return
	end
	ui.log(string.format('=== ZAMP start: %s -> %s:%d (mode=%s map=%s) ===',
		session.nick, session.host, session.port, tostring(session.mode), tostring(session.map)))
	fixes.install()
	pcall(fixes.installCrashLog, function()
		local pp = mem.playerPed()
		local px, py, pz = 0, 0, 0
		if pp ~= 0 then px, py, pz = mem.pos(pp) end
		return string.format('mode=%s/%s stage=%s(%s) where=%s pos=%.1f,%.1f,%.1f mine=%d copies=%d scripts=%s',
			tostring(info.mode or session.mode), tostring(info.map or session.map),
			tostring(stage), tostring(stageMsg), tostring(W.where()),
			px or 0, py or 0, pz or 0, W.stats.mine or 0, W.stats.copies or 0, scriptIPs())
	end)
	keys.install()
	local err = scripttext.install()
	if err then ui.log('строки списка отряда не стоят: ' .. err) end
	rules.install()
	openNet()
	account.dll=ffi.load(getGameDirectory()..'\\zamp.dll')
	local okA3, a3d = pcall(require, 'zamp.audio3d')
	local hbFn = okA3 and type(a3d) == 'table' and a3d.heartbeat or nil
	local wasMainRunning = false
	while true do
		stage = 'wait'
		wait(0)
		if hbFn then hbFn() end
		local now = clock()
		if not kicked and account.expired(now) then reconnect() end
		if mainAt > 0 and now - mainAt > 500 then
			lastActiveAt = now
			if net then
				net.heardAt = now
				for _, m in pairs(net.pending) do
					m.firstAt = now
					m.sentAt = 0
				end
			end
		end
		mainAt, stallSent = now, false
		if ui.typing() and (boot.menuOn() or not windowFocused()) then
			ui.close()
		end
		if gunmenu.isOpen() and (boot.menuOn() or not windowFocused() or not W.live) then
			gunmenu.close()
		end
		pcall(ui.holdCamera)
		pcall(tickMapTp)
		pcall(keys.step, now, gunmenu.isOpen() or ui.typing() or (account.page~=nil and not boot.menuOn()))
		if boot.showroom() then garage.nameSlot() end
		if account.tap then pcall(panelStep,now) end
		local pp = mem.playerPed()
		if pp ~= 0 then
			PLAYER_PED = mem.handleOf(mem.PED_POOL, mem.PED_SIZE, pp) or PLAYER_PED
			local px, py = mem.pos(pp)
			local ph = mem.f32(pp + mem.P_ROT)
			if px and (not lastActX or (px - lastActX) ^ 2 + (py - lastActY) ^ 2 > 0.09 or math.abs(ph - (lastActH or ph)) > 0.05) then
				lastActX, lastActY, lastActH = px, py, ph
				lastActiveAt = now
			elseif lastActiveAt == 0 then
				lastActiveAt = now
			end
		end
		if kicked then
			ui.pinned=true
			ui.drawChat()
		else
			if account.hello and not welcomed and (lastHello == 0 or now - lastHello >= helloDelay) then
				local first = lastHello == 0
				lastHello = now
				net:send(P.HELLO, account.hello)
				if not first then helloDelay = math.min(helloDelay * 2, 4000) end
			end
			if welcomed then
				boot.pollScripts()
				local mainOn = boot.mainRunning()
				if mainOn and not wasMainRunning then
					pcall(W.onWorldRestart)
					pcall(match.onWorldRestart)
				end
				wasMainRunning = mainOn
				W.setLive(account.ready and boot.inWorld() and (not W.dead() or W.arenaLife()) and not boot.loading(now / 1000))
			end
			stage = 'pump'
			pump(now)
			if relaunchAt and now > relaunchAt then relaunch() end
			if welcomed and (now - (net.heardAt or now) > 10000 or net:stalled(now, 20000)) then
				stage = 'reconnect'
				reconnect()
			end
			if welcomed and not relaunchAt then
				stage = 'boot'
				if not account.page then boot.step(now / 1000) end
				pcall(boot.applyClock)
				fixes.step(now)
				pcall(rules.step, now)
				local pingEvery = #pongs < 4 and 250 or 1000
				if now - lastPing > pingEvery or (W.pauseSent and not boot.menuOn()) then ping(now) end
				local dead = W.dead()
				if account.ready and account.hasRescue() then pcall(W.watchEscape,account.gear) end
				account.step(now,dead)
				local inWorld = account.ready and boot.inWorld()
				local loading = boot.loading(now / 1000)
				pcall(W.updateSpawnShield, now, inWorld, loading, dead)
				stage = 'state'
				local ok, err = pcall(state.step, now, inWorld, dead)
				if not ok then ui.log('мир: ' .. tostring(err)) end
				ok, err = pcall(match.step, now, inWorld, dead, loading, info.auto)
				if not ok then ui.log('матч: ' .. tostring(err)) end
				stage = 'world'
				-- The spawners run during the native fade and crew restore,
				-- before the profile is marked ready for movement.
				if account.pending or account.ready then
					pcall(W.spawnGate,now)
					if W.loadingLoot then W.applyTakenPickups() end
				end
				if inWorld and not match.inTransit(info.auto) then
					W.frame(now)
					pcall(names.step, W.players, W.ents)
				end
				ok, err = pcall(group.step, W.players, W.ents, inWorld and not loading and not dead, W.serverNow(),
					account.ready and account.hasRescue() and net)
				if not ok then ui.log('группа: ' .. tostring(err)) end
				ok, err = pcall(inv.step, now, inWorld and boot.inventoryReady() and not dead and not loading, W.ents,
					account.hasRescue() and not gunmenu.isOpen() and not boot.menuOn() and windowFocused())
				if not ok then ui.log('инвентарь: ' .. tostring(err)) end
			end
			stage = 'service'
			net:service()
			stage = 'draw'
			if not account.page and not boot.showroom() and (boot.loading(now / 1000) or account.pending) then pcall(ui.drawCurtain,account.roundWait) end
			if welcomed and not account.page then
				if boot.inWorld() then
					ui.helpVisible=boot.call('isHelpMessageBeingDisplayed')
					pcall(fixes.trimAudio)
					if not W.extractionState() then pcall(ui.drawTags, W.players, W.ents, W.serverNow(), info.mode) end
					pcall(seat.frame, info.map, windowFocused() and not ui.typing() and not boot.menuOn())
					local ok, err = pcall(group.drawSquad, W.players)
					if ok == false then ui.log('отряд: ' .. tostring(err)) end
					pcall(inv.draw)
					local shown,reason=pcall(gunmenu.draw)
					if not shown then gunmenu.close(); ui.log('Оружие: '..tostring(reason)) end
					pcall(tickSpec)
				end
				scripttext.flush()
				if now - statusAt > 500 then
					statusAt = now
					local ok, pct, tier = pcall(group.ownStatus)
					if ok and pct then
						local okS, sq = pcall(group.ownSquad)
						sq = (okS and sq) or {}
						local w = P.writer(8 + #sq * 12):u16(math.min(pct, 65535)):u8(tier):u8(#sq)
						for i = 1, #sq do
							w:str(sq[i][1], 8):u16(sq[i][2]):u8(sq[i][3])
						end
						net:send(P.STATUS, w:string())
					end
				end

			end
			if not account.page and not boot.showroom() then pcall(ui.drawChat) end
			local g=account.passengerAt
			account.passengerAt=nil
			if g and now-g<250 and welcomed and W.live and not account.page and boot.inWorld()
				and not ui.typing() and not ui.panelOpen() and not boot.menuOn() and windowFocused() then
				local ok, car, index = pcall(seat.enter, function(text) ui.say(text, 0xFFFFC060) end)
				if ok then W.passenger(car,index) else ui.log('G: ' .. tostring(car)) end
			end
		end
	end
end
