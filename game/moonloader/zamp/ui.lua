-- Chat window, chat input and name tags over other players.

local ffi = require 'ffi'
local bit = require 'bit'
local mem = require 'zamp.mem'
local i18n = require 'zamp.i18n'

pcall(ffi.cdef, [[
void *ActivateKeyboardLayout(void *hkl, uint32_t flags);
void *GetKeyboardLayout(uint32_t idThread);
int OpenClipboard(void *hWnd);
int CloseClipboard(void);
int EmptyClipboard(void);
void *GetClipboardData(uint32_t format);
void *SetClipboardData(uint32_t format, void *hMem);
void *GlobalAlloc(uint32_t flags, size_t bytes);
void *GlobalLock(void *hMem);
int GlobalUnlock(void *hMem);
int SetCursorPos(int X, int Y);
int GetClientRect(void *hWnd, int32_t *rect);
int ClientToScreen(void *hWnd, int32_t *pt);
void *GetForegroundWindow(void);
]])
local user32 = ffi.load('user32')
local kernel32 = ffi.load('kernel32')
-- GTA SA 1.0 US C3dMarkers::PlaceMarker (0x725120, 15 __cdecl args = 0x3C):
-- type 0 = MARKER3D_ARROW (the native glowing 3D floating red/blue cone).
local placeMarker3D = ffi.cast(
	'void (__cdecl*)(uint32_t, uint16_t, float*, float, uint8_t, uint8_t, uint8_t, uint8_t, uint16_t, float, int16_t, float, float, float, uint8_t)',
	0x725120
)
local markerPos3D = ffi.new('float[3]')

local U = {}

local font, small, fontScaleH
local lines = {}
local typing, buf = false, ''
local caret, selAnchor = 0, nil
local dragging = false
local inputRect = nil -- {x, y, w, h, tx, prefixW, viewStart}
local logRect = nil   -- {x, y, w, h, lh, firstIdx, lastIdx}
local history, hpos = {}, 0
local scroll = 0
local MAX_LINES = 200
local VISIBLE_CLOSED = 10
local VISIBLE_OPEN = 15
local WM_MOUSEWHEEL = 0x020A
local WM_MOUSEMOVE = 0x0200

local function call(name, ...)
	local fn = _G[name]
	if type(fn) ~= 'function' then return nil end
	local ok, a, b, c = pcall(fn, ...)
	if ok then return a, b, c end
end

local function utf8char(cp)
	if cp < 128 then return string.char(cp) end
	if cp < 0x800 then
		return string.char(192 + math.floor(cp / 64), 128 + cp % 64)
	end
	return string.char(224 + math.floor(cp / 4096), 128 + math.floor(cp / 64) % 64, 128 + cp % 64)
end

-- The renderer takes cp1251; the wire carries UTF-8.
local CP1251 = {[0x2013] = 0x96, [0x2014] = 0x97, [0xAB] = 0xAB, [0xBB] = 0xBB, [0x2116] = 0xB9, [0x2026] = 0x85}
local function to1251(s)
	local out, i = {}, 1
	while i <= #s do
		local c = s:byte(i)
		local cp, n = c, 1
		if c >= 240 then
			cp, n = 63, 4
		elseif c >= 224 and i + 2 <= #s then
			cp = (c % 16) * 4096 + (s:byte(i + 1) % 64) * 64 + s:byte(i + 2) % 64
			n = 3
		elseif c >= 192 and i + 1 <= #s then
			cp = (c % 32) * 64 + s:byte(i + 1) % 64
			n = 2
		end
		i = i + n
		if cp < 128 then out[#out + 1] = string.char(cp)
		elseif cp >= 0x410 and cp <= 0x44F then out[#out + 1] = string.char(cp - 0x410 + 0xC0)
		elseif cp == 0x401 then out[#out + 1] = string.char(0xA8)
		elseif cp == 0x451 then out[#out + 1] = string.char(0xB8)
		elseif CP1251[cp] then out[#out + 1] = string.char(CP1251[cp])
		else out[#out + 1] = '?' end
	end
	return table.concat(out)
end
U.to1251 = to1251

local function argb(c) return c or 0xFFFFFFFF end

-- zamp-debug.log in the game root is UTF-8, append-only and flushed on every
-- warning/error/crash line so friends can send back clean crash/error logs.
local dbgFile, dbgPathStr
local function openDbg()
	if dbgFile ~= nil then return dbgFile end
	local root = getGameDirectory() .. '\\zamp-debug.log'
	dbgFile = io.open(root, 'a') or false
	dbgPathStr = root
	return dbgFile
end

local function isWarnOrErr(text)
	-- Routine informational messages stay out of zamp-debug.log; keep only
	-- session headers, warnings, errors, crashes, stalls, and guards.
	if text:find('^=== ZAMP start') then return true end
	if text:find('теперь моя', 1, true)
		or text:find('^читы:')
		or text:find('^сохранения:')
		or text:find('^замедление:')
		or text:find('^офис пропущен')
		or text:find('^общий мир:')
		or text:find('^в мире ')
		or text:find('^матч: перенос')
		or text:find('^лагерь %d+ враждебен')
		or text:find('^перезапуск в другом режиме')
		or text:find('^Подключено к ')
		or text:find('^Режим ')
		or text:find('^Инвентарь восстановлен') then
		return false
	end
	return true
end

local recentWarnings = {}
function U.log(text)
	text = tostring(text)
	if not isWarnOrErr(text) then return end
	if not text:find('^===') and not text:find('^игра закрывается:') then
		local key = text:gsub('0x%x+', '<address>'):sub(1,160)
		local now = os.time()
		local last = recentWarnings[key]
		if last and now-last.at < 60 then
			last.count = last.count+1
			return
		end
		if last and last.count>0 then text = text..' (suppressed: '..last.count..')' end
		for k,v in pairs(recentWarnings) do
			if now-v.at >= 120 then recentWarnings[k]=nil end
		end
		recentWarnings[key] = {at=now,count=0}
	end
	print(to1251(text))
	local df = openDbg()
	if df then
		df:write(os.date('%Y-%m-%d %H:%M:%S '), text, '\n')
		df:flush()
	end
end

function U.dbg(text)
	local df = openDbg()
	if df then
		df:write(os.date('%Y-%m-%d %H:%M:%S '), tostring(text), '\n')
		df:flush()
	end
end

function U.dbgPath()
	openDbg()
	return dbgPathStr or (getGameDirectory() .. '\\zamp-debug.log')
end

local function chatLayout()
	local sw, sh = call('getScreenResolution')
	sw, sh = sw or 1280, sh or 720
	local lh = sh >= 900 and 20 or (sh >= 650 and 18 or 15)
	local cx = 18
	local cy = math.max(54, math.floor(sh * 0.068))
	local cw = math.min(680, math.max(380, math.floor(sw * 0.42)))
	return sw, sh, cx, cy, cw, lh
end

local function maxScroll()
	local vis = typing and VISIBLE_OPEN or VISIBLE_CLOSED
	return math.max(0, #lines - vis)
end

local function clampScroll()
	local ms = maxScroll()
	if scroll < 0 then scroll = 0 elseif scroll > ms then scroll = ms end
end

local function pushLine1251(s1251, col)
	lines[#lines + 1] = {s1251, col}
	if #lines > MAX_LINES then
		table.remove(lines, 1)
	elseif scroll > 0 then
		scroll = scroll + 1
	end
	clampScroll()
end

local function wrapAndPush(raw1251, col)
	local _, _, _, _, cw = chatLayout()
	local maxW = cw - 30
	if not font or type(renderGetFontDrawTextLength) ~= 'function' then
		-- Fallback character wrap before fonts initialize
		local maxCh = 86
		local s = raw1251
		while #s > maxCh do
			local sp = s:sub(1, maxCh):match('^.*() ')
			local cut = (sp and sp > 24) and (sp - 1) or maxCh
			pushLine1251(s:sub(1, cut), col)
			s = s:sub(cut + 1):gsub('^%s+', '')
		end
		pushLine1251(s, col)
		return
	end
	local s = raw1251
	while #s > 0 do
		local tw = call('renderGetFontDrawTextLength', font, s) or 0
		if tw <= maxW then
			pushLine1251(s, col)
			return
		end
		-- Binary search longest fitting prefix, preferring a word boundary
		local lo, hi = 1, #s
		while lo < hi do
			local mid = math.floor((lo + hi + 1) / 2)
			local mw = call('renderGetFontDrawTextLength', font, s:sub(1, mid)) or 0
			if mw <= maxW then lo = mid else hi = mid - 1 end
		end
		local cut = math.max(1, lo)
		local sp = s:sub(1, cut):match('^.*() ')
		if sp and sp > math.floor(cut * 0.45) then cut = sp - 1 end
		pushLine1251(s:sub(1, cut), col)
		s = s:sub(cut + 1):gsub('^%s+', '')
	end
end

function U.say(text, color)
	local col = argb(color)
	text = tostring(text or '')
	for part in (text .. '\n'):gmatch('(.-)\n') do
		if part ~= '' then
			wrapAndPush(to1251(part), col)
		end
	end
end

function U.clear()
	for i = #lines, 1, -1 do lines[i] = nil end
	scroll = 0
end

function U.typing() return typing end

local function u8split(s)
	local t, i, n = {}, 1, #s
	while i <= n do
		local c = s:byte(i)
		local len = (c >= 240 and 4) or (c >= 224 and 3) or (c >= 192 and 2) or 1
		t[#t + 1] = s:sub(i, i + len - 1)
		i = i + len
	end
	return t
end

local function u8len(s)
	return #u8split(s)
end

local function u8sub(chars, a, b)
	if a > b then return '' end
	return table.concat(chars, '', math.max(1, a), math.min(#chars, b))
end

local function utf8ToUtf16(s)
	local out, i, n = {}, 1, #s
	while i <= n do
		local c = s:byte(i)
		local cp, len = c, 1
		if c >= 240 and i + 3 <= n then
			cp = ((c % 8) * 262144) + ((s:byte(i + 1) % 64) * 4096) + ((s:byte(i + 2) % 64) * 64) + (s:byte(i + 3) % 64)
			len = 4
		elseif c >= 224 and i + 2 <= n then
			cp = ((c % 16) * 4096) + ((s:byte(i + 1) % 64) * 64) + (s:byte(i + 2) % 64)
			len = 3
		elseif c >= 192 and i + 1 <= n then
			cp = ((c % 32) * 64) + (s:byte(i + 1) % 64)
			len = 2
		end
		i = i + len
		if cp <= 0xFFFF then out[#out + 1] = cp else out[#out + 1] = 63 end
	end
	out[#out + 1] = 0
	return out
end

local function clipSet(utf8Str)
	if not utf8Str or utf8Str == '' then return end
	local u16 = utf8ToUtf16(utf8Str)
	local bytes = #u16 * 2
	if user32.OpenClipboard(nil) == 0 then return end
	user32.EmptyClipboard()
	local hMem = kernel32.GlobalAlloc(0x0002, bytes)
	if hMem ~= nil then
		local ptr = kernel32.GlobalLock(hMem)
		if ptr ~= nil then
			local dst = ffi.cast('uint16_t*', ptr)
			for k = 1, #u16 do dst[k - 1] = u16[k] end
			kernel32.GlobalUnlock(hMem)
			user32.SetClipboardData(13, hMem)
		end
	end
	user32.CloseClipboard()
end

local function clipGet()
	if user32.OpenClipboard(nil) == 0 then return '' end
	local hMem = user32.GetClipboardData(13)
	local res = ''
	if hMem ~= nil then
		local ptr = kernel32.GlobalLock(hMem)
		if ptr ~= nil then
			local src = ffi.cast('uint16_t*', ptr)
			local out, k = {}, 0
			while k < 256 do
				local cp = src[k]
				if cp == 0 then break end
				if cp == 10 or cp == 13 then out[#out + 1] = ' '
				elseif cp >= 32 then out[#out + 1] = utf8char(cp) end
				k = k + 1
			end
			kernel32.GlobalUnlock(hMem)
			res = table.concat(out)
		end
	end
	user32.CloseClipboard()
	return res
end

local function from1251(s)
	local out = {}
	for i = 1, #s do
		local b = s:byte(i)
		if b < 128 then out[#out + 1] = string.char(b)
		elseif b >= 0xC0 then out[#out + 1] = utf8char(0x0410 + (b - 0xC0))
		elseif b == 0xA8 then out[#out + 1] = utf8char(0x0401)
		elseif b == 0xB8 then out[#out + 1] = utf8char(0x0451)
		elseif b == 0xB9 then out[#out + 1] = utf8char(0x2116)
		elseif b == 0x96 then out[#out + 1] = utf8char(0x2013)
		elseif b == 0x97 then out[#out + 1] = utf8char(0x2014)
		else out[#out + 1] = ' ' end
	end
	return table.concat(out)
end

local function clampCaret()
	local n = u8len(buf)
	if caret < 0 then caret = 0 elseif caret > n then caret = n end
	if selAnchor then
		if selAnchor < 0 then selAnchor = 0 elseif selAnchor > n then selAnchor = n end
		if selAnchor == caret then selAnchor = nil end
	end
end

local function selRange()
	clampCaret()
	if not selAnchor or selAnchor == caret then return nil, nil end
	if selAnchor < caret then return selAnchor, caret else return caret, selAnchor end
end

local function deleteSel()
	local a, b = selRange()
	if not a then return false end
	local ch = u8split(buf)
	buf = u8sub(ch, 1, a) .. u8sub(ch, b + 1, #ch)
	caret, selAnchor = a, nil
	return true
end

local function insertText(txt)
	if not txt or txt == '' then return end
	deleteSel()
	local ch = u8split(buf)
	local add = u8split(txt)
	local room = math.max(0, 180 - #ch)
	if room == 0 then return end
	local piece = u8sub(add, 1, room)
	buf = u8sub(ch, 1, caret) .. piece .. u8sub(ch, caret + 1, #ch)
	caret = caret + math.min(#add, room)
	selAnchor = nil
end

local function textWidth1251(s1251)
	if not font or s1251 == '' then return 0 end
	return call('renderGetFontDrawTextLength', font, s1251) or 0
end

local function hitTestInputX(mx)
	if not inputRect then return u8len(buf) end
	local relX = mx - inputRect.tx
	if relX <= 0 then return inputRect.viewStart end
	local ch = u8split(buf)
	local vs = inputRect.viewStart
	local best, bestD = vs, relX
	for i = vs + 1, #ch do
		local w = textWidth1251(to1251(u8sub(ch, vs + 1, i)))
		local d = math.abs(w - relX)
		if d <= bestD then best, bestD = i, d end
		if w > relX + 20 then break end
	end
	return best
end

local altDown, shiftDown, ctrlDown, langSwitched = false, false, false, false
local a3dOk, a3d = pcall(require, 'zamp.audio3d')
if not a3dOk then a3d = nil end

function U.holdCamera()
	-- Handled natively inside CCamera::Process (0x52B730) hook in zamp.dll
	-- so PCTempMouse/NewMouse/OldMouse are cleared BEFORE camera math runs (zero twitch).
end

function U.open()
	if a3d and a3d.setChatCamLock then pcall(a3d.setChatCamLock, 1) end
	typing, hpos, dragging = true, 0, false
	caret = u8len(buf)
	selAnchor = nil
	altDown, shiftDown, ctrlDown, langSwitched = false, false, false, false
	clampScroll()
	call('showCursor', true, true)
end

function U.close()
	if not typing then return end
	typing, scroll, dragging, selAnchor = false, 0, false, nil
	altDown, shiftDown, ctrlDown, langSwitched = false, false, false, false
	ffi.fill(ffi.cast('void*', 0xB73404), 0x3C, 0)
	if a3d and a3d.setChatCamLock then pcall(a3d.setChatCamLock, 0) end
	call('showCursor', false, false)
end

local function layoutTag()
	local ok, hkl = pcall(user32.GetKeyboardLayout, 0)
	if not ok or hkl == nil then return '' end
	local id = tonumber(ffi.cast('uintptr_t', hkl)) % 65536
	if id == 0x0419 then return '[RU] ' end
	if id == 0x0409 or id == 0x0809 then return '[EN] ' end
	if id == 0x0422 then return '[UA] ' end
	return ''
end

local function switchLayout()
	pcall(user32.ActivateKeyboardLayout, ffi.cast('void*', 1), 0)
end

local CP1251_TO_UNI = {[0xA8] = 0x0401, [0xB8] = 0x0451, [0xB9] = 0x2116, [0xAB] = 0x00AB, [0xBB] = 0x00BB, [0x96] = 0x2013, [0x97] = 0x2014, [0x85] = 0x2026}
local function charToUnicode(wparam)
	if wparam >= 0xC0 and wparam <= 0xFF then
		return 0x0410 + (wparam - 0xC0)
	end
	if wparam >= 0x80 and wparam <= 0xFF then
		return CP1251_TO_UNI[wparam]
	end
	return wparam
end

local function isShift(w, vk) return w == vk.VK_SHIFT or w == vk.VK_LSHIFT or w == vk.VK_RSHIFT end
local function isAlt(w, vk) return w == vk.VK_MENU or w == vk.VK_LMENU or w == vk.VK_RMENU end
local function isCtrl(w, vk) return w == vk.VK_CONTROL or w == vk.VK_LCONTROL or w == vk.VK_RCONTROL end

local function mouseXY(lparam)
	lparam = lparam or 0
	local mx = bit.band(lparam, 0xFFFF)
	local my = bit.rshift(bit.band(lparam, 0xFFFF0000), 16)
	if mx >= 32768 then mx = mx - 65536 end
	if my >= 32768 then my = my - 65536 end
	return mx, my
end

local function inRect(r, mx, my)
	return r and mx >= r.x and mx <= r.x + r.w and my >= r.y and my <= r.y + r.h
end

-- returns the line to send when Enter is pressed
function U.onWindowMessage(msg, wparam, lparam, wm, vk, allowOpen)
	if msg == wm.WM_KEYDOWN and wparam == vk.VK_F6 then
		if typing then
			U.close()
			consumeWindowMessage(true, false)
			return nil
		elseif allowOpen then
			U.open()
			consumeWindowMessage(true, false)
			return nil
		end
	elseif msg == wm.WM_KEYUP and wparam == vk.VK_F6 and typing then
		consumeWindowMessage(true, false)
		return nil
	end
	if not typing then return nil end
	if msg == (wm.WM_MOUSEWHEEL or WM_MOUSEWHEEL) then
		-- High 16 bits of wparam are signed wheel delta (+120 up, -120 down)
		local hi = bit.rshift(bit.band(wparam or 0, 0xFFFF0000), 16)
		if hi >= 32768 then hi = hi - 65536 end
		if hi > 0 then scroll = scroll + 3 elseif hi < 0 then scroll = scroll - 3 end
		clampScroll()
		consumeWindowMessage(true, false)
		return nil
	elseif msg == wm.WM_LBUTTONDOWN then
		local mx, my = mouseXY(lparam)
		if inRect(inputRect, mx, my) then
			local pos = hitTestInputX(mx)
			if shiftDown then
				if not selAnchor then selAnchor = caret end
				caret = pos
			else
				caret, selAnchor = pos, pos
			end
			dragging = true
		else
			dragging = false
		end
		consumeWindowMessage(true, false)
		return nil
	elseif msg == (wm.WM_MOUSEMOVE or WM_MOUSEMOVE) then
		if dragging and inputRect then
			local mx = mouseXY(lparam)
			caret = hitTestInputX(mx)
			if selAnchor == caret then selAnchor = nil end
			consumeWindowMessage(true, false)
		end
		return nil
	elseif msg == wm.WM_LBUTTONUP then
		if dragging then
			dragging = false
			if selAnchor == caret then selAnchor = nil end
		end
		consumeWindowMessage(true, false)
		return nil
	elseif msg == wm.WM_RBUTTONDOWN then
		local mx, my = mouseXY(lparam)
		if inRect(inputRect, mx, my) then
			local a, b = selRange()
			if a then
				local ch = u8split(buf)
				pcall(clipSet, u8sub(ch, a + 1, b))
			else
				local ok, pasted = pcall(clipGet)
				if ok and pasted and pasted ~= '' then insertText(pasted) end
			end
		elseif inRect(logRect, mx, my) then
			local row = math.floor((my - logRect.y) / logRect.lh)
			local idx = logRect.firstIdx + row
			if idx >= logRect.firstIdx and idx <= logRect.lastIdx and lines[idx] then
				pcall(clipSet, from1251(lines[idx][1]))
			end
		end
		consumeWindowMessage(true, false)
		return nil
	elseif msg == wm.WM_RBUTTONUP or msg == wm.WM_MBUTTONDOWN or msg == wm.WM_MBUTTONUP then
		consumeWindowMessage(true, false)
		return nil
	elseif msg == wm.WM_CHAR then
		if not ctrlDown and wparam >= 32 then
			local cp = charToUnicode(wparam)
			if cp then insertText(utf8char(cp)) end
		end
		consumeWindowMessage(true, false)
	elseif msg == wm.WM_KEYDOWN or msg == wm.WM_SYSKEYDOWN then
		if isShift(wparam, vk) then shiftDown = true
		elseif isAlt(wparam, vk) then altDown = true
		elseif isCtrl(wparam, vk) then ctrlDown = true end
		if ((altDown and shiftDown) or (ctrlDown and shiftDown)) and not langSwitched then
			langSwitched = true
			switchLayout()
			consumeWindowMessage(true, false)
			return nil
		end
		if isShift(wparam, vk) or isAlt(wparam, vk) or isCtrl(wparam, vk) or wparam == vk.VK_CAPITAL then
			if msg == wm.WM_SYSKEYDOWN then consumeWindowMessage(true, false) end
			return nil
		end
		-- Clipboard & select-all shortcuts: Ctrl+A / Ctrl+C / Ctrl+X / Ctrl+V
		if ctrlDown then
			if wparam == vk.VK_A then
				local n = u8len(buf)
				if n > 0 then selAnchor, caret = 0, n end
				consumeWindowMessage(true, false)
				return nil
			elseif wparam == vk.VK_C then
				local a, b = selRange()
				if a then
					pcall(clipSet, u8sub(u8split(buf), a + 1, b))
				elseif buf ~= '' then
					pcall(clipSet, buf)
				end
				consumeWindowMessage(true, false)
				return nil
			elseif wparam == vk.VK_X then
				local a, b = selRange()
				if a then
					pcall(clipSet, u8sub(u8split(buf), a + 1, b))
					deleteSel()
				elseif buf ~= '' then
					pcall(clipSet, buf)
					buf, caret, selAnchor = '', 0, nil
				end
				consumeWindowMessage(true, false)
				return nil
			elseif wparam == vk.VK_V then
				local ok, pasted = pcall(clipGet)
				if ok and pasted and pasted ~= '' then insertText(pasted) end
				consumeWindowMessage(true, false)
				return nil
			end
		end
		local out
		local ch = u8split(buf)
		local n = #ch
		clampCaret()
		if wparam == vk.VK_BACK then
			if not deleteSel() and caret > 0 then
				buf = u8sub(ch, 1, caret - 1) .. u8sub(ch, caret + 1, n)
				caret = caret - 1
			end
		elseif wparam == vk.VK_DELETE then
			if not deleteSel() and caret < n then
				buf = u8sub(ch, 1, caret) .. u8sub(ch, caret + 2, n)
			end
		elseif wparam == vk.VK_LEFT then
			if shiftDown then
				if not selAnchor then selAnchor = caret end
			else
				local a = selRange()
				if a then caret, selAnchor = a, nil; consumeWindowMessage(true, false); return nil end
				selAnchor = nil
			end
			if ctrlDown then
				while caret > 0 and ch[caret] == ' ' do caret = caret - 1 end
				while caret > 0 and ch[caret] ~= ' ' do caret = caret - 1 end
			elseif caret > 0 then
				caret = caret - 1
			end
			if selAnchor == caret then selAnchor = nil end
		elseif wparam == vk.VK_RIGHT then
			if shiftDown then
				if not selAnchor then selAnchor = caret end
			else
				local _, b = selRange()
				if b then caret, selAnchor = b, nil; consumeWindowMessage(true, false); return nil end
				selAnchor = nil
			end
			if ctrlDown then
				while caret < n and ch[caret + 1] ~= ' ' do caret = caret + 1 end
				while caret < n and ch[caret + 1] == ' ' do caret = caret + 1 end
			elseif caret < n then
				caret = caret + 1
			end
			if selAnchor == caret then selAnchor = nil end
		elseif wparam == vk.VK_HOME then
			if ctrlDown then
				scroll = maxScroll()
			else
				if shiftDown then
					if not selAnchor then selAnchor = caret end
				else
					selAnchor = nil
				end
				caret = 0
				if selAnchor == caret then selAnchor = nil end
			end
		elseif wparam == vk.VK_END then
			if ctrlDown then
				scroll = 0
			else
				if shiftDown then
					if not selAnchor then selAnchor = caret end
				else
					selAnchor = nil
				end
				caret = n
				if selAnchor == caret then selAnchor = nil end
			end
		elseif wparam == vk.VK_RETURN then
			out = buf
			buf, caret, selAnchor = '', 0, nil
			U.close()
			if out ~= '' then
				table.insert(history, 1, out)
				if #history > 30 then history[#history] = nil end
			end
		elseif wparam == vk.VK_ESCAPE then
			U.close()
		elseif wparam == vk.VK_PRIOR then
			scroll = scroll + 6
			clampScroll()
		elseif wparam == vk.VK_NEXT then
			scroll = scroll - 6
			clampScroll()
		elseif wparam == vk.VK_UP and #history > 0 then
			hpos = math.min(#history, hpos + 1)
			buf = history[hpos]
			caret, selAnchor = u8len(buf), nil
		elseif wparam == vk.VK_DOWN then
			hpos = math.max(0, hpos - 1)
			buf = hpos > 0 and history[hpos] or ''
			caret, selAnchor = u8len(buf), nil
		end
		consumeWindowMessage(true, false)
		return out
	elseif msg == wm.WM_KEYUP or msg == wm.WM_SYSKEYUP then
		if isShift(wparam, vk) then shiftDown = false
		elseif isAlt(wparam, vk) then altDown = false
		elseif isCtrl(wparam, vk) then ctrlDown = false end
		if not (shiftDown and (altDown or ctrlDown)) then langSwitched = false end
		consumeWindowMessage(true, false)
	end
	return nil
end

-- MoonLoader asserts if render functions run before its D3D hook has a
-- device; onD3DPresent sets U.ready once it does.
local function fonts()
	if not U.ready or type(renderCreateFont) ~= 'function' then return false end
	local _, sh = call('getScreenResolution')
	sh = sh or 720
	local bucket = sh >= 900 and 1080 or (sh >= 650 and 720 or 480)
	if font and fontScaleH == bucket then return true end
	if font then pcall(renderReleaseFont, font); font = nil end
	if small then pcall(renderReleaseFont, small); small = nil end
	local mainSz = bucket == 1080 and 11 or (bucket == 720 and 10 or 8)
	local smSz = bucket == 1080 and 9 or (bucket == 720 and 8 or 7)
	-- Segoe UI with BOLD | BORDER (flag 5): clean, modern spacing for Cyrillic & Latin
	local ok, f = pcall(renderCreateFont, 'Segoe UI', mainSz, 5)
	if ok then font = f end
	ok, f = pcall(renderCreateFont, 'Segoe UI', smSz, 5)
	if ok then small = f end
	fontScaleH = bucket
	return font ~= nil
end

local function shadow(f, text, x, y, color)
	call('renderFontDrawText', f, text, x + 1, y + 1, 0xCC000000)
	call('renderFontDrawText', f, text, x, y, color)
end

local function drawBorderBox(x, y, w, h, bg, border)
	call('renderDrawBox', x, y, w, h, bg)
	if border then
		call('renderDrawBox', x, y, w, 1, border)
		call('renderDrawBox', x, y + h - 1, w, 1, border)
		call('renderDrawBox', x, y, 1, h, border)
		call('renderDrawBox', x + w - 1, y, 1, h, border)
	end
end

function U.drawChat()
	if not fonts() then return end
	local _, _, cx, cy, cw, lh = chatLayout()
	local vis = typing and VISIBLE_OPEN or VISIBLE_CLOSED
	clampScroll()
	local total = #lines
	local lastIdx = math.max(0, total - scroll)
	local firstIdx = math.max(1, lastIdx - vis + 1)
	local padY = 6
	local boxH = vis * lh + padY * 2

	if typing then
		drawBorderBox(cx - 6, cy - padY, cw, boxH, 0xB80A0D12, 0x60788CA0)
		logRect = {x = cx - 6, y = cy, w = cw - 12, h = vis * lh, lh = lh, firstIdx = firstIdx, lastIdx = lastIdx}
		if total > vis then
			local trackX = cx - 6 + cw - 9
			local trackY = cy - padY + 4
			local trackH = boxH - 8
			call('renderDrawBox', trackX, trackY, 5, trackH, 0x38FFFFFF)
			local thumbH = math.max(18, math.floor(trackH * vis / total))
			local ms = total - vis
			local frac = ms > 0 and (1 - scroll / ms) or 1
			local thumbY = trackY + math.floor((trackH - thumbH) * frac)
			call('renderDrawBox', trackX, thumbY, 5, thumbH, 0xCC70B8FF)
		end
	else
		logRect = nil
		inputRect = nil
	end

	local y = cy
	for i = firstIdx, lastIdx do
		local l = lines[i]
		if l then shadow(font, l[1], cx + 2, y, l[2]) end
		y = y + lh
	end

	if typing then
		local iy = cy - padY + boxH + 4
		local ih = lh + 10
		drawBorderBox(cx - 6, iy, cw, ih, 0xD8080B10, 0xAA70B8FF)

		local prefix = to1251(layoutTag() .. '> ')
		local prefixW = textWidth1251(prefix)
		local textX = cx + 2 + prefixW
		local maxTextW = cw - prefixW - 18

		clampCaret()
		local ch = u8split(buf)
		local viewStart = 0
		-- Scroll input horizontally so the caret is always visible inside maxTextW
		while viewStart < caret and textWidth1251(to1251(u8sub(ch, viewStart + 1, caret))) > maxTextW do
			viewStart = viewStart + 1
		end
		local viewEnd = #ch
		while viewEnd > caret and textWidth1251(to1251(u8sub(ch, viewStart + 1, viewEnd))) > maxTextW do
			viewEnd = viewEnd - 1
		end
		inputRect = {x = cx - 6, y = iy, w = cw, h = ih, tx = textX, prefixW = prefixW, viewStart = viewStart}

		-- Draw prompt prefix
		call('renderFontDrawText', font, prefix, cx + 2, iy + 5, 0xFF90C0FF)

		-- Draw selection highlight behind selected characters
		local sa, sb = selRange()
		if sa and sb then
			local va = math.max(sa, viewStart)
			local vb = math.min(sb, viewEnd)
			if vb > va then
				local sx1 = textX + textWidth1251(to1251(u8sub(ch, viewStart + 1, va)))
				local sx2 = textX + textWidth1251(to1251(u8sub(ch, viewStart + 1, vb)))
				call('renderDrawBox', sx1, iy + 4, math.max(2, sx2 - sx1), lh + 2, 0xAA2B6CC4)
			end
		end

		-- Draw visible input text
		local visText = to1251(u8sub(ch, viewStart + 1, viewEnd))
		if visText ~= '' then
			call('renderFontDrawText', font, visText, textX, iy + 5, 0xFFFFFFB8)
		end

		-- Draw pixel-exact 2px vertical blinking caret right after the character at `caret`
		if math.floor(os.clock() * 2) % 2 == 0 then
			local caretX = textX + textWidth1251(to1251(u8sub(ch, viewStart + 1, caret)))
			call('renderDrawBox', caretX + 1, iy + 4, 2, lh + 2, 0xFFFFFFFF)
		end

		if small then
			local hintStr = scroll > 0
				and i18n.t('chat_scrolled', scroll)
				or i18n.t('chat_hint')
			shadow(small, to1251(hintStr), cx, iy + ih + 3, 0xFFB8C4D0)
		end
	end
end

local LOAD_KEYS = {'GAME50', 'GAME51', 'GAME52'}
function U.drawCurtain()
	-- Native Zombie Andreas loading screen (matches SIM_TXT: Font 2, 0.5x1.25, GAME50..52)
	call('useRenderCommands', true)
	call('drawRect', 320.0, 240.0, 640.0, 480.0, 0, 0, 0, 255)
	call('setTextFont', 2)
	call('setTextCentre', true)
	call('setTextColour', 180, 180, 180, 255)
	call('setTextScale', 0.5, 1.25)
	call('setTextEdge', 1, 0, 0, 0, 255)
	local idx = (math.floor(os.clock() * 2) % 3) + 1
	call('displayText', 320.0, 210.0, LOAD_KEYS[idx])
end

-- A line low in the middle of the screen.
function U.drawHint(text)
	if not fonts() then return end
	local w, h = call('getScreenResolution')
	if not w then return end
	text = to1251(text)
	local tw = call('renderGetFontDrawTextLength', font, text) or 100
	shadow(font, text, (w - tw) / 2, h * 0.78, 0xFFFFFFFF)
end

-- A list at the right of the screen: rows of {name, count}, the chosen one
-- highlighted, empty ones grey, and a hint under them.
function U.drawMenu(title, rows, sel, hint)
	if not fonts() or not small then return end
	local w, h = call('getScreenResolution')
	if not w then return end
	local t1251 = to1251(title)
	local h1251 = to1251(hint)
	local twTitle = call('renderGetFontDrawTextLength', font, t1251) or 260
	local twHint = call('renderGetFontDrawTextLength', small, h1251) or 260
	local bw, lh = math.min(math.floor(w * 0.45), math.max(320, twTitle + 28, twHint + 28)), 20
	local bh = 36 + #rows * lh + 26
	local x, y = w - bw - 26, math.max(60, math.floor((h - bh) * 0.48))
	drawBorderBox(x, y, bw, bh, 0xD40A0D12, 0x8070B8FF)
	shadow(font, t1251, x + 12, y + 8, 0xFFFFD060)
	for i, r in ipairs(rows) do
		local ry = y + 32 + (i - 1) * lh
		if i == sel then call('renderDrawBox', x + 4, ry - 2, bw - 8, lh, 0xAA2B6CC4) end
		local color = r[2] > 0 and 0xFFFFFFFF or 0xFF808080
		shadow(font, to1251(r[1]), x + 12, ry, color)
		local n = tostring(r[2])
		local tw = call('renderGetFontDrawTextLength', font, n) or 20
		shadow(font, n, x + bw - 14 - tw, ry, color)
	end
	shadow(small, h1251, x + 12, y + bh - 21, 0xFFB8C4D0)
end

function U.drawEvac(timeStr, inZone)
	if not timeStr or not inZone or not fonts() then return end
	local w, h = call('getScreenResolution')
	if not w then return end
	-- Native-style right-side countdown matching Zombie Andreas's INV53 timer
	-- ("Осталось времени   07:42") whenever the player enters the evacuation zone.
	local label = to1251(i18n.t('evac_left'))
	local val = to1251(timeStr)
	local y = math.floor(h * 0.24)
	local rx = math.floor(w * 0.945)
	local vw = call('renderGetFontDrawTextLength', font, val) or 40
	local lw = call('renderGetFontDrawTextLength', font, label) or 110
	shadow(font, label, rx - vw - lw - 24, y, 0xFFD8D8D8)
	shadow(font, val, rx - vw, y, 0xFFD8D8D8)
end

function U.drawStatus(text)
	if not fonts() or not small then return end
	local _, _, cx, cy = chatLayout()
	shadow(small, text, cx, cy - 26, 0xFFB8C4D0)
end

-- Name tag with health and armour bars over every other player within 100 m
-- that is in line of sight, like SA-MP.
function U.drawTags(players, ents, srvNow, mode)
	if not fonts() then return end
	if mem.u8(mem.MENU_ACTIVE) ~= 0 then return end
	local me = mem.playerPed()
	if me == 0 or mem.f32(me + mem.P_HEALTH) <= 0 then return end
	local mx, my, mz = mem.pos(me)
	if not mx or mx ~= mx or my ~= my or mz ~= mz then return end
	local myArea = mem.u8(0xB72914)
	local cx, cy, cz = call('getActiveCameraCoordinates')
	cx, cy, cz = cx or mx, cy or my, cz or mz
	if cx ~= cx or cy ~= cy or cz ~= cz then cx, cy, cz = mx, my, mz end
	for id, p in pairs(players) do
		local r = ents[id]
		if r and r.copy and r.samples and #r.samples > 0 then
			local s = r.samples[#r.samples]
			local rArea = (s and s.area) or 0
			if rArea == myArea then
				local x, y, z = s.x, s.y, s.z
				local ptrOk = r.ptr and r.ptr ~= 0 and r.made and r.kind == 1 and r.handle
					and mem.fromHandle(mem.PED_POOL, mem.PED_SIZE, r.handle) == r.ptr
				if ptrOk then
					if mem.u8(r.ptr + mem.E_AREA) ~= myArea then
						x = nil
					else
						x, y, z = mem.pos(r.ptr)
					end
				end
				if x and y and z and x == x and y == y and z == z then
					local dx, dy, dz = x - mx, y - my, z - mz
					local d2 = dx * dx + dy * dy + dz * dz
					-- convert3DCoordsToScreen also maps points behind the camera
					if d2 < 100 * 100 and call('isPointOnScreen', x, y, z + 1.2, 0.5) then
						local clear = call('isLineOfSightClear', cx, cy, cz, x, y, z + 1.0, true, false, false, true, false)
						local sx, sy = call('convert3DCoordsToScreen', x, y, z + 1.2)
						if clear ~= false and sx and sy and sx == sx and sy == sy
							and sx > 0 and sy > 0 and sx < 20000 and sy < 20000 then
							if p.afk then
								local sec = 0
								if srvNow and p.afkSince then
									local d = (srvNow - p.afkSince) % 4294967296
									if d < 2147483648 then sec = math.floor(d / 1000) end
								end
								local afkText = sec >= 60
									and to1251(i18n.t('afk_min', math.floor(sec / 60), sec % 60))
									or to1251(i18n.t('afk_sec', sec))
								local aw = call('renderGetFontDrawTextLength', small or font, afkText) or 40
								shadow(small or font, afkText, sx - aw / 2, sy - 20, 0xFFFFCC44)
							end
							local name = to1251(string.format('%s (%d)', p.nick or '?', id))
							local tw = call('renderGetFontDrawTextLength', font, name) or 60
							shadow(font, name, sx - tw / 2, sy - 6, p.color or 0xFFFFFFFF)
							local hp = math.max(0, math.min(100, s.hp or 0))
							call('renderDrawBox', sx - 26, sy + 10, 52, 6, 0xC0000000)
							call('renderDrawBox', sx - 25, sy + 11, 50 * hp / 100, 4, s.dead and 0xFF606060 or 0xFFC03030)
							local ar = math.max(0, math.min(100, s.ar or 0))
							if ar > 0 then
								call('renderDrawBox', sx - 26, sy + 17, 52, 6, 0xC0000000)
								call('renderDrawBox', sx - 25, sy + 18, 50 * ar / 100, 4, 0xFFD0D0D0)
							end
						end
					end
				end
			end
		end
	end
	-- Native 3D floating triangles via C3dMarkers::PlaceMarker (type 0):
	-- ONLY for entities that actually have a 3D marker in this mode (owner's blip has
	-- 3D flag 0x40, OR special infected in crazy/versus/hold where ZA natively shows them).
	-- Ordinary zombies/NPCs in survival/war/escape use minimap dots only, never 3D triangles.
	local base = mem.scmBase()
	local localInf = false
	if base ~= 0 and (mem.i32(base + 49192) == 1 or mem.i32(base + 49188) == 1) then
		local hasGun = false
		for sl = 2, 6 do
			if mem.i32(me + mem.P_WEAPONS + sl * mem.WEAPON_SIZE) > 0 then hasGun = true; break end
		end
		localInf = not hasGun
	end
	mode = type(mode) == 'string' and mode:lower() or ''
	local spec3DMode = mode:find('^crazy') ~= nil or mode:find('^versus') ~= nil or mode:find('^hold') ~= nil
	local placed = 0
	for id, r in pairs(ents) do
		if placed >= 28 then break end
		if id >= 1024 and r.copy and r.made and r.ptr and r.ptr ~= 0 then
			local isVeh = r.kind == 2
			local isPed = r.kind == 1
			if (isVeh and not r.exploded) or (isPed and not r.deadDone and not r.inCar and mem.pedInCar(r.ptr) == 0) then
				if mem.u8(r.ptr + mem.E_AREA) == myArea then
					local bc = r.blipCode or 0
					local colClass = bc % 16
					local has3D = bit.band(bc, 64) ~= 0
					local mr, mg, mb, sz, zOff, maxD
					if isVeh then
						if has3D then
							if colClass == 2 or colClass == 5 then
								mr, mg, mb, sz, zOff, maxD = 40, 145, 255, 1.6, 3.2, 180
							else
								mr, mg, mb, sz, zOff, maxD = 235, 30, 30, 1.8, 3.4, 180
							end
						end
					elseif isPed then
						local sp = (r.spawn and #r.spawn >= 5) and r.spawn:byte(5) or 0
						local isSpec = sp > 0
						if has3D or (isSpec and spec3DMode) then
							local pt = mem.u32(r.ptr + mem.P_TYPE)
							local isZmb = (pt == 23) or isSpec
							local isAlly = (colClass == 2 or colClass == 5 or pt == 26)
							if localInf then
								if isZmb then
									mr, mg, mb, sz, zOff, maxD = 40, 145, 255, 0.6, 1.35, 70
								else
									mr, mg, mb, sz, zOff, maxD = 235, 30, 30, 0.6, 1.35, 70
								end
							else
								if isAlly and not isZmb then
									mr, mg, mb, sz, zOff, maxD = 40, 145, 255, 0.55, 1.35, 60
								else
									mr, mg, mb, sz, zOff, maxD = 235, 30, 30, 0.6, 1.35, 70
								end
							end
						end
					end
					if mr then
						local x, y, z = mem.pos(r.ptr)
						if x and y and z and x == x and y == y and z == z then
							local dx, dy, dz = x - mx, y - my, z - mz
							if dx * dx + dy * dy + dz * dz < maxD * maxD then
								markerPos3D[0], markerPos3D[1], markerPos3D[2] = x, y, z + zOff
								pcall(placeMarker3D, 0x5A4D0000 + (id % 65536), 0, markerPos3D, sz, mr, mg, mb, 215, 1024, 0.1, 2, 0.0, 0.0, 0.0, 0)
								placed = placed + 1
							end
						end
					end
				end
			end
		end
	end
end

return U