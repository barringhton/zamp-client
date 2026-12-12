-- While the chat line is open the typed letters must not reach the game.
-- Window messages are already held back, but Zombie Andreas's scripts poll
-- keys through CLEO (0AB0) and the ASI plugins through GetAsyncKeyState and
-- GetKeyState, which never see them. Every module's import of those two is
-- pointed at a stub that reports "up" while the chat is open. MoonLoader and
-- Lua keep the real ones.

local ffi = require 'ffi'
local bit = require 'bit'
local mem = require 'zamp.mem'
local log = require('zamp.ui').log

for _, decl in ipairs({
	'void *VirtualAlloc(void *addr, size_t size, uint32_t type, uint32_t protect);',
	'int VirtualProtect(void *addr, size_t size, uint32_t protect, uint32_t *old);',
	'void *GetModuleHandleA(const char *name);',
	'void *GetProcAddress(void *mod, const char *name);',
	'void *GetCurrentProcess(void);',
	'int K32EnumProcessModules(void *proc, void **mods, uint32_t cb, uint32_t *needed);',
	'uint32_t K32GetModuleBaseNameA(void *proc, void *mod, char *name, uint32_t size);',
}) do pcall(ffi.cdef, decl) end

local M = {}

local KEEP = { ['moonloader.asi'] = true, ['lua51.dll'] = true }
local FLAG = 0      -- stub block: flag byte, then the real addresses
local STUB = 16     -- one 32-byte stub per function
-- GTA SA 1.0 US CPad::NewKeyState / OldKeyState (CKeyboardState, 0x270 bytes)
-- plus NewMouseControllerState / OldMouseControllerState & Pads[0].DisablePlayerControls
local NEW_KEY_STATE = 0xB72F20
local OLD_KEY_STATE = 0xB73190
local KEY_STATE_SIZE = 0x270
local NEW_MOUSE = 0xB73418
local OLD_MOUSE = 0xB7342C
local MOUSE_SIZE = 0x14
local PAD0_NEW = 0xB73458
local PAD0_OLD = 0xB73488
local PAD_STATE_SIZE = 0x30
local PAD0_DISABLE = 0xB73566
local CHAT_LOCK_BIT = 0x0080
local VK_RETURN, VK_ESCAPE, VK_F6 = 0x0D, 0x1B, 0x75

local block, real = nil, {}
local origAsync = nil
local scanAt = 0
local wasTyping = false
local releaseAt = 0

local function addr(p) return tonumber(ffi.cast('uintptr_t', p)) end

local function u32bytes(t, v)
	for k = 0, 3 do t[#t + 1] = bit.band(bit.rshift(v, k * 8), 0xFF) end
end

local function build()
	local user32 = ffi.C.GetModuleHandleA('user32.dll')
	if user32 == nil then return 'нет user32' end
	local g = ffi.C.VirtualAlloc(nil, 128, 0x3000, 0x40)
	if g == nil then return 'VirtualAlloc' end
	block = addr(g)
	mem.w8(block + FLAG, 0)
	for i, name in ipairs({'GetAsyncKeyState', 'GetKeyState'}) do
		local fn = ffi.C.GetProcAddress(user32, name)
		if fn == nil then return 'нет ' .. name end
		if name == 'GetAsyncKeyState' then
			origAsync = ffi.cast('short (__stdcall*)(int)', fn)
		end
		local orig = block + 4 * i
		mem.w32(orig, addr(fn))
		local at = block + STUB * i * 2
		-- cmp byte [flag],0; jne +6; jmp [orig]; xor eax,eax; ret 4
		local t = {0x80, 0x3D}
		u32bytes(t, block + FLAG)
		t[#t + 1], t[#t + 2], t[#t + 3] = 0x00, 0x75, 0x06
		t[#t + 1], t[#t + 2] = 0xFF, 0x25
		u32bytes(t, orig)
		for _, b in ipairs({0x31, 0xC0, 0xC2, 0x04, 0x00}) do t[#t + 1] = b end
		for k, b in ipairs(t) do mem.w8(at + k - 1, b) end
		real[addr(fn)] = at
	end
	return nil
end

local function patchModule(base)
	if mem.u16(base) ~= 0x5A4D then return 0 end
	local nt = base + mem.u32(base + 0x3C)
	if mem.u32(nt) ~= 0x4550 or mem.u16(nt + 0x18) ~= 0x10B then return 0 end
	local rva, size = mem.u32(nt + 0x80), mem.u32(nt + 0x84)
	if rva == 0 or size == 0 then return 0 end
	local n, old = 0, ffi.new('uint32_t[1]')
	local desc = base + rva
	for _ = 1, 512 do
		local first = mem.u32(desc + 16)
		if mem.u32(desc + 12) == 0 or first == 0 then break end
		local slot = base + first
		for _ = 1, 4096 do
			local v = mem.u32(slot)
			if v == 0 then break end
			local to = real[v]
			if to then
				if ffi.C.VirtualProtect(ffi.cast('void*', slot), 4, 0x04, old) ~= 0 then
					mem.w32(slot, to)
					ffi.C.VirtualProtect(ffi.cast('void*', slot), 4, old[0], old)
					n = n + 1
				end
			end
			slot = slot + 4
		end
		desc = desc + 20
	end
	return n
end

local function scan()
	local proc = ffi.C.GetCurrentProcess()
	local mods = ffi.new('void*[1024]')
	local need = ffi.new('uint32_t[1]')
	if ffi.C.K32EnumProcessModules(proc, mods, ffi.sizeof(mods), need) == 0 then return 0 end
	local count = math.min(1024, math.floor(need[0] / ffi.sizeof('void*')))
	local name = ffi.new('char[260]')
	local total = 0
	for i = 0, count - 1 do
		local len = ffi.C.K32GetModuleBaseNameA(proc, mods[i], name, 260)
		local nm = len > 0 and ffi.string(name, len):lower() or ''
		if not KEEP[nm] then
			local ok, n = pcall(patchModule, addr(mods[i]))
			if ok then total = total + n end
		end
	end
	return total
end

function M.install()
	local ok, err = pcall(build)
	if not ok or err then
		block = nil
		log('клавиши при чате не отделены: ' .. tostring(err))
		return
	end
	local ok2, n = pcall(scan)
	if not ok2 then log('клавиши при чате: ' .. tostring(n)) end
end

local function clearKeyStates(both)
	ffi.fill(ffi.cast('void*', NEW_KEY_STATE), KEY_STATE_SIZE, 0)
	ffi.fill(ffi.cast('void*', 0xB73404), 0x3C, 0)
	ffi.fill(ffi.cast('void*', PAD0_NEW), PAD_STATE_SIZE, 0)
	if both then
		ffi.fill(ffi.cast('void*', OLD_KEY_STATE), KEY_STATE_SIZE, 0)
		ffi.fill(ffi.cast('void*', PAD0_OLD), PAD_STATE_SIZE, 0)
	end
end

-- Do NOT touch CPad::DisablePlayerControls (0xB73566): GTA SA's follow-ped camera
-- shifts vertical pitch whenever DisablePlayerControls != 0, causing a visible
-- downward jerk for 6 frames after closing chat. Clearing key/mouse/pad states +
-- showCursor(true, true) + native CCamera::Process hook blocks all controls cleanly.
local function setPadLock(_)
end

-- Drain the OS "pressed since last call" latch (bit 0x0001) on GetAsyncKeyState
-- so keys typed during chat do not fire into CLEO/ASI plugins once unlocked.
local function flushAsyncKeys()
	if not origAsync then return end
	for vk = 1, 254 do
		origAsync(vk)
	end
end

local function closeKeysDown()
	if not origAsync then return false end
	return bit.band(origAsync(VK_RETURN), 0x8000) ~= 0
		or bit.band(origAsync(VK_ESCAPE), 0x8000) ~= 0
		or bit.band(origAsync(VK_F6), 0x8000) ~= 0
end

-- Modules loaded later (CLEO plugins, scripts' DLLs) get their imports
-- pointed too.
function M.step(now, typing)
	if typing then
		if block then mem.w8(block + FLAG, 1) end
		setPadLock(true)
		clearKeyStates(true)
		wasTyping = true
		releaseAt = 0
	else
		if wasTyping then
			wasTyping = false
			releaseAt = now + 180
			flushAsyncKeys()
			clearKeyStates(true)
		end
		if releaseAt > 0 then
			if block then mem.w8(block + FLAG, 1) end
			setPadLock(true)
			clearKeyStates(true)
			local done = now >= releaseAt and (not closeKeysDown() or now >= releaseAt + 300)
			if done then
				flushAsyncKeys()
				clearKeyStates(true)
				releaseAt = 0
				if block then mem.w8(block + FLAG, 0) end
				setPadLock(false)
			end
		else
			if block then mem.w8(block + FLAG, 0) end
			setPadLock(false)
		end
	end
	if block and now - scanAt > 5000 then
		scanAt = now
		pcall(scan)
	end
end

return M