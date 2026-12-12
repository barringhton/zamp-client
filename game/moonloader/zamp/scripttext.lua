-- Script text lines (CTheScripts::IntroTextLines, 96 x 0x44 bytes) from Lua.
-- CTheScripts::Process clears every line before the scripts run, the HUD
-- draws them (0x58C080, all 96 slots, whichever have a GXT key) and only
-- then MoonLoader's scripts resume, so a line written from Lua is cleared
-- before anything draws it. A stub at the head of the draw appends the lines
-- Lua left in its buffer and empties the buffer; the draw runs twice a frame
-- (before and after the fade) and the second pass finds them in the queue.

local ffi = require 'ffi'
local bit = require 'bit'
local mem = require 'zamp.mem'
local fixes = require 'zamp.fixes'

local M = {}

M.SIZE, M.MAX = 0x44, 16
local DRAW, DRAW_HEAD = 0x58C080, {0x81, 0xEC, 0x90, 0x01, 0x00, 0x00}
local LINES, COUNT, LINE_MAX = 0xA913E8, 0xA44B68, 96
local STUB_HEAD = {0x60, 0x8B, 0x0D}
local DATA = 0x80

local pending, buffer
local count = 0

local function le32(t, v)
	for k = 0, 3 do t[#t + 1] = bit.band(bit.rshift(v, k * 8), 0xFF) end
end

local function emit(t, list)
	for _, b in ipairs(list) do t[#t + 1] = b end
end

local function stubCode(at)
	local t = {}
	emit(t, STUB_HEAD) le32(t, pending)            -- pushad; mov ecx, [pending]
	emit(t, {0x85, 0xC9, 0x74, 0})                  -- test ecx, ecx; jz done
	local jzDone = #t
	emit(t, {0x0F, 0xB7, 0x05}) le32(t, COUNT)     -- movzx eax, word [count]
	emit(t, {0x8D, 0x14, 0x08})                     -- lea edx, [eax+ecx]
	emit(t, {0x83, 0xFA, LINE_MAX, 0x77, 0})        -- cmp edx, 96; ja clear
	local jaClear = #t
	emit(t, {0x66, 0x89, 0x15}) le32(t, COUNT)     -- mov [count], dx
	emit(t, {0x6B, 0xF8, M.SIZE})                   -- imul edi, eax, 0x44
	emit(t, {0x81, 0xC7}) le32(t, LINES)           -- add edi, lines
	emit(t, {0xBE}) le32(t, buffer)                -- mov esi, buffer
	emit(t, {0x6B, 0xC9, M.SIZE})                   -- imul ecx, ecx, 0x44
	emit(t, {0xFC, 0xF3, 0xA4})                     -- cld; rep movsb
	t[jaClear] = #t - jaClear
	emit(t, {0xC7, 0x05}) le32(t, pending) le32(t, 0) -- mov dword [pending], 0
	t[jzDone] = #t - jzDone
	emit(t, {0x61})                                 -- popad
	emit(t, DRAW_HEAD)
	local r = bit.tobit(DRAW + #DRAW_HEAD - (at + #t + 5))
	t[#t + 1] = 0xE9 le32(t, r)
	return t
end

function M.install()
	if pending then return nil end
	if fixes.same(DRAW, {0xE9}) then
		local target = (DRAW + 5 + mem.i32(DRAW + 1)) % 4294967296
		if not fixes.same(target, STUB_HEAD) then return 'чужой хук' end
		pending = mem.u32(target + #STUB_HEAD)
		buffer = pending + 4
		return nil
	end
	if not fixes.same(DRAW, DRAW_HEAD) then return 'неизвестный код' end
	local g = ffi.C.VirtualAlloc(nil, DATA + 4 + M.SIZE * M.MAX, 0x3000, 0x40)
	if g == nil then return 'VirtualAlloc' end
	local at = tonumber(ffi.cast('uintptr_t', g))
	pending, buffer = at + DATA, at + DATA + 4
	mem.w32(pending, 0)
	for i, b in ipairs(stubCode(at)) do mem.w8(at + i - 1, b) end
	if not fixes.writeJmp(DRAW, at) then
		pending = nil
		return 'VirtualProtect'
	end
	return nil
end

-- A copy of the line at template for the next draw, to adjust in place.
function M.add(template)
	if not pending or count >= M.MAX then return nil end
	local e = buffer + count * M.SIZE
	ffi.copy(ffi.cast('void*', e), ffi.cast('const void*', template), M.SIZE)
	count = count + 1
	return e
end

-- Once a frame: hands the lines added since the last call to the next draw.
function M.flush()
	if pending then mem.w32(pending, count) end
	count = 0
end

return M