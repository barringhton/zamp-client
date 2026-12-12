-- Guards for engine crashes seen in multiplayer games.

local ffi = require 'ffi'
local bit = require 'bit'
local mem = require 'zamp.mem'
local log = require('zamp.ui').log

pcall(ffi.cdef, [[
void *VirtualAlloc(void *addr, size_t size, uint32_t type, uint32_t protect);
int VirtualProtect(void *addr, size_t size, uint32_t protect, uint32_t *old);
typedef long (__stdcall *ZCrashFilter)(void *ep);
void *SetUnhandledExceptionFilter(ZCrashFilter fn);
void *AddVectoredExceptionHandler(uint32_t first, ZCrashFilter fn);
uint32_t RemoveVectoredExceptionHandler(void *handle);
int GetModuleHandleExA(uint32_t flags, const void *addr, void **outMod);
uint32_t GetModuleFileNameA(void *mod, char *buf, uint32_t size);
]])

local M = {}

local function bytes(a, n)
	local t = {}
	for i = 0, n - 1 do t[#t + 1] = mem.u8(a + i) end
	return t
end

local function same(a, list)
	for i, b in ipairs(list) do
		if mem.u8(a + i - 1) ~= b then return false end
	end
	return true
end

local function rel(from, to) return bit.tobit(to - (from + 5)) end

local function jmpBytes(t, at, to)
	local r = rel(at, to)
	t[#t + 1] = 0xE9
	for k = 0, 3 do t[#t + 1] = bit.band(bit.rshift(r, k * 8), 0xFF) end
end

local function writeJmp(at, to)
	local old = ffi.new('uint32_t[1]')
	if ffi.C.VirtualProtect(ffi.cast('void*', at), 5, 0x40, old) == 0 then return false end
	local t = {}
	jmpBytes(t, at, to)
	for i, b in ipairs(t) do mem.w8(at + i - 1, b) end
	ffi.C.VirtualProtect(ffi.cast('void*', at), 5, old[0], old)
	return true
end

M.same, M.writeJmp = same, writeJmp

-- CPed::PlayFootSteps (0x5E57F0) reads the anim id of the clump's first
-- association with no null check. A ped whose associations all blended out
-- crashes there; return through the function's own epilogue instead.
local FOOT_AT, FOOT_BACK, FOOT_EXIT = 0x5E5815, 0x5E581B, 0x5E5EBA
local GUARD_HEAD = {0x85, 0xC0, 0x74, 0x0B}

local function guardFootSteps()
	if not same(FOOT_AT - 5, {0xE8}) or not same(FOOT_BACK, {0x83, 0xC4, 0x04})
		or not same(FOOT_EXIT, {0x8B, 0x4C, 0x24, 0x50, 0x5F, 0x5E}) then
		return 'неизвестный код'
	end
	local cont
	if same(FOOT_AT, {0xE9}) then
		local target = bit.tobit(FOOT_AT + 5 + mem.i32(FOOT_AT + 1))
		if target < 0 then target = target + 4294967296 end
		if same(target, GUARD_HEAD) then return nil end
		cont = target
	elseif not same(FOOT_AT, {0x0F, 0xBF, 0x48, 0x2C, 0x33, 0xFF}) then
		return 'неизвестный код ' .. table.concat(bytes(FOOT_AT, 6), ' ')
	end
	local g = ffi.C.VirtualAlloc(nil, 32, 0x3000, 0x40)
	if g == nil then return 'VirtualAlloc' end
	local at = tonumber(ffi.cast('uintptr_t', g))
	local t = {0x85, 0xC0, 0x74, 0x0B}
	if cont then
		jmpBytes(t, at + 4, cont)
		for _ = 1, 6 do t[#t + 1] = 0x90 end
	else
		for _, b in ipairs({0x0F, 0xBF, 0x48, 0x2C, 0x33, 0xFF}) do t[#t + 1] = b end
		jmpBytes(t, at + 10, FOOT_BACK)
	end
	t[#t + 1], t[#t + 2], t[#t + 3] = 0x83, 0xC4, 0x04
	jmpBytes(t, at + 18, FOOT_EXIT)
	for i, b in ipairs(t) do mem.w8(at + i - 1, b) end
	if not writeJmp(FOOT_AT, at) then return 'VirtualProtect' end
	return nil
end

-- CAESoundManager::Service (0x4F0000) wraps a looping sound past its end
-- with idiv by the sound's length (0x4F02D3). A looping sound whose buffer is
-- empty (length 0) divides by zero: seen when an NPC fired back in a camp.
-- End such a sound the way it ends one with no loop point.
local LOOP_AT, LOOP_DIV, LOOP_DONE = 0x4F02C1, 0x4F02CC, 0x4F02DA
local LOOP_ORIG = {0x66, 0x83, 0xFD, 0xFF, 0x75, 0x05, 0x66, 0x89, 0x2F, 0xEB, 0x0E}
local LOOP_HEAD = {0x66, 0x83, 0xFD, 0xFF, 0x74, 0x0A, 0x66, 0x85, 0xDB}

local function guardSoundLoop()
	if same(LOOP_AT, {0xE9}) then
		local target = bit.tobit(LOOP_AT + 5 + mem.i32(LOOP_AT + 1))
		if target < 0 then target = target + 4294967296 end
		if same(target, LOOP_HEAD) then return nil end
		return 'чужой переход'
	end
	if not same(LOOP_AT, LOOP_ORIG) then
		return 'неизвестный код ' .. table.concat(bytes(LOOP_AT, 11), ' ')
	end
	local g = ffi.C.VirtualAlloc(nil, 32, 0x3000, 0x40)
	if g == nil then return 'VirtualAlloc' end
	local at = tonumber(ffi.cast('uintptr_t', g))
	-- cmp bp,-1; je done; test bx,bx; jle done; jmp div; done: mov word [edi],-1; jmp out
	local t = {}
	for _, b in ipairs(LOOP_HEAD) do t[#t + 1] = b end
	t[#t + 1], t[#t + 2] = 0x7E, 0x05
	jmpBytes(t, at + 11, LOOP_DIV)
	for _, b in ipairs({0x66, 0xC7, 0x07, 0xFF, 0xFF}) do t[#t + 1] = b end
	jmpBytes(t, at + 21, LOOP_DONE)
	for i, b in ipairs(t) do mem.w8(at + i - 1, b) end
	if not writeJmp(LOOP_AT, at) then return 'VirtualProtect' end
	return nil
end

-- Fatal native crash logger: writes exception code, faulting module+offset,
-- access address, x86 registers, and current ZAMP context to
-- multiplayer\zamp-debug.log before Windows terminates the process.
local crashCb, prevFilter, vehHandle, crashCtxFn
local crashLogged = false
local modBuf = ffi.new('char[260]')
local modOut = ffi.new('void*[1]')
local FATAL_CODES = {
	[0xC0000005] = true, [0xC0000094] = true, [0xC000001D] = true,
	[0xC00000FD] = true, [0xC000008C] = true, [0xC0000096] = true,
}

local function moduleAt(addr)
	if addr == 0 then return '0x0' end
	modOut[0] = nil
	if ffi.C.GetModuleHandleExA(6, ffi.cast('const void*', addr), modOut) ~= 0 and modOut[0] ~= nil then
		local base = tonumber(ffi.cast('uintptr_t', modOut[0]))
		local n = ffi.C.GetModuleFileNameA(modOut[0], modBuf, 260)
		local name = n > 0 and ffi.string(modBuf, n):match('[^\\]+$') or '?'
		return string.format('%s+0x%X (0x%08X)', name, addr - base, addr)
	end
	return string.format('0x%08X', addr)
end

function M.installCrashLog(ctxFn)
	crashCtxFn = ctxFn
	if crashCb then return end
	local ui = require('zamp.ui')
	crashCb = ffi.cast('ZCrashFilter', function(ep)
		pcall(function()
			local epPtr = tonumber(ffi.cast('uintptr_t', ep))
			local rec = mem.u32(epPtr)
			local code = rec ~= 0 and mem.u32(rec) or 0
			if not FATAL_CODES[code] or crashLogged then return end
			crashLogged = true
			local ctx = mem.u32(epPtr + 4)
			local addr = mem.u32(rec + 0x0C)
			local extra = ''
			if code == 0xC0000005 and mem.u32(rec + 0x10) >= 2 then
				local rw = mem.u32(rec + 0x14) == 0 and 'read' or (mem.u32(rec + 0x14) == 1 and 'write' or 'exec')
				extra = string.format(' (%s 0x%08X)', rw, mem.u32(rec + 0x18))
			end
			local regs = ''
			if ctx ~= 0 then
				regs = string.format(' EAX=%08X EBX=%08X ECX=%08X EDX=%08X ESI=%08X EDI=%08X EBP=%08X ESP=%08X',
					mem.u32(ctx + 0xB0), mem.u32(ctx + 0xA4), mem.u32(ctx + 0xAC), mem.u32(ctx + 0xA8),
					mem.u32(ctx + 0xA0), mem.u32(ctx + 0x9C), mem.u32(ctx + 0xB4), mem.u32(ctx + 0xC4))
			end
			local info = crashCtxFn and select(2, pcall(crashCtxFn)) or ''
			ui.dbg(string.format('=== CRASH 0x%08X at %s%s ===', code, moduleAt(addr), extra))
			if regs ~= '' then ui.dbg('REGS:' .. regs) end
			if info and info ~= '' then ui.dbg('CTX: ' .. tostring(info)) end
		end)
		return 0 -- EXCEPTION_CONTINUE_SEARCH
	end)
	prevFilter = ffi.C.SetUnhandledExceptionFilter(crashCb)
end

function M.clear()
	if crashCb then
		pcall(function()
			ffi.C.SetUnhandledExceptionFilter(ffi.cast('ZCrashFilter', prevFilter))
		end)
		crashCb:free()
		crashCb, prevFilter, vehHandle = nil, nil, nil
	end
end

-- Master-volume-independent CAESoundManager budget for heavy combat (crazy/hold/war).
-- NEVER uses an absolute dB cutoff on m_fFinalVolume (+0x60) because lowering GTA SA's
-- in-game SFX slider shifts m_fFinalVolume down to -75..-90 dB even for loud nearby
-- explosions and rockets. Uses strictly relative ranking per noisy bank:
--   - Bank 4 explosions (4:1..4:4): keep 14 loudest (3-4 full 4-layer booms)
--   - Bank 4 fire loops (4:0):      keep 6 loudest (prevents 180-slot pool saturation)
--   - Leaves 27+ of 47 HW channels permanently free for rockets (b5:68), guns (b5),
--     helicopters (b18), vehicles and footsteps without ever killing quiet-slider SFX.
local SND_MGR = 0xB62CB0
local bExpl, bFire = {}, {}

local function pushCap(list, n, s, key)
	n = n + 1
	local e = list[n]
	if e then e.s, e.k = s, key else list[n] = {s = s, k = key} end
	return n
end

local function trimKeepHigh(list, n, maxKeep)
	if n <= maxKeep then return end
	for i = n + 1, #list do list[i] = nil end
	table.sort(list, function(a, b) return a.k > b.k end)
	for i = maxKeep + 1, n do
		local s = list[i].s
		mem.w16(s + 0x5C, 0xFFFF)
		mem.wf32(s + 0x14, -100.0)
		mem.wf32(s + 0x60, -100.0)
	end
end

function M.trimAudio()
	local pp = mem.playerPed()
	local ne, nf = 0, 0
	for i = 0, 299 do
		local s = SND_MGR + 4 + i * 0x74
		if mem.u16(s + 0x5A) ~= 0 then
			local bk = mem.i16(s)
			if bk == 4 then
				local started = mem.i16(s + 0x5E)
				local pt = mem.i16(s + 0x5C)
				local fv = mem.f32(s + 0x60)
				if started ~= 0 or fv ~= -100.0 then
					local ent = mem.u32(s + 8)
					if ent == 0 or ent ~= pp then
						if mem.i16(s + 2) == 0 then
							nf = pushCap(bFire, nf, s, fv)
						elseif pt >= 0 then
							ne = pushCap(bExpl, ne, s, fv)
						end
					end
				end
			end
		end
	end
	trimKeepHigh(bExpl, ne, 14)
	trimKeepHigh(bFire, nf, 6)
end

function M.install()
	local ok, err = pcall(guardFootSteps)
	if not ok or err then log('защита PlayFootSteps не стоит: ' .. tostring(err)) end
	ok, err = pcall(guardSoundLoop)
	if not ok or err then log('защита звуков не стоит: ' .. tostring(err)) end
end

-- The guard keeps the game alive; a ped left without associations still
-- stands in its bind pose until it gets the idle stance back.
local scanAt, bare, seen = 0, {}, {}

local function restoreIdle(_, _, ped)
	if mem.hasAnims(ped) then
		bare[ped] = nil
		return
	end
	local clump = mem.u32(ped + mem.E_CLUMP)
	if clump == 0 then return end
	mem.blendAnimation(clump, 0, 3, 1000.0)
	seen[ped] = true
	if not bare[ped] then
		bare[ped] = true
		log(string.format('пед %X (модель %d) остался без анимаций', ped, mem.model(ped)))
	end
end

function M.step(now)
	if now - scanAt < 500 then return end
	scanAt = now
	for k in pairs(seen) do seen[k] = nil end
	pcall(mem.each, mem.PED_POOL, mem.PED_SIZE, restoreIdle)
	for ped in pairs(bare) do
		if not seen[ped] then bare[ped] = nil end
	end
end

return M