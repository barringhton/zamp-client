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
local VISIBLE_CLOSED = 7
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
	local lh = math.max(16,math.floor(sh/45))
	local cx = math.max(16,math.floor(sw*0.018))
	-- Leave GTA's top-left help box unobstructed, including during F6.
	local cy = math.max(40,math.floor(sh*(U.helpVisible and 0.275 or 0.072)))
	local cw = math.min(sw-2*cx,math.max(336,math.floor(sw*0.378)))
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
	lines[#lines + 1] = {s1251, col, os.clock()}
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
			if out ~= '' and not out:lower():match('^%s*/rcon%s+login') then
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
	local bucket = math.max(8,math.floor(sh/81))
	if font and fontScaleH == bucket then return true end
	if font then pcall(renderReleaseFont,font) end
	if small then pcall(renderReleaseFont,small) end
	font=call('renderCreateFont','Arial',bucket,5)
	small=call('renderCreateFont','Arial',math.max(7,math.floor(bucket*0.82)),5)
	fontScaleH = bucket
	return font ~= nil
end

local function shadow(f, text, x, y, color)
	call('renderFontDrawText', f, text, x + 1, y + 1, 0xCC000000)
	call('renderFontDrawText', f, text, x, y, color)
end

function U.panelOpen()
	local b=mem.scmBase()
	return b~=0 and (mem.i32(b+0xd154)==1 or mem.i32(b+0xe354)==1)
end

function U.drawChat()
	if not typing and U.panelOpen() then return end
	if not fonts() then return end
	local _, _, cx, cy, cw, lh = chatLayout()
	local vis = typing and VISIBLE_OPEN or VISIBLE_CLOSED
	clampScroll()
	local total = #lines
	local lastIdx = math.max(0, total - scroll)
	local firstIdx = math.max(1, lastIdx - vis + 1)
	local padY = 6
	local drawn = math.min(vis,math.max(1,lastIdx-firstIdx+1))
	local boxH = drawn * lh + padY * 2

	if typing then
		call('renderDrawBox',cx-6,cy-padY,cw,boxH,0xBB000000)
		logRect = {x = cx - 6, y = cy, w = cw - 12, h = drawn * lh, lh = lh, firstIdx = firstIdx, lastIdx = lastIdx}
		if total > vis then
			local trackX = cx - 6 + cw - 9
			local trackY = cy - padY + 4
			local trackH = boxH - 8
			call('renderDrawBox', trackX, trackY, 5, trackH, 0x38FFFFFF)
			local thumbH = math.max(18, math.floor(trackH * vis / total))
			local ms = total - vis
			local frac = ms > 0 and (1 - scroll / ms) or 1
			local thumbY = trackY + math.floor((trackH - thumbH) * frac)
			call('renderDrawBox', trackX, thumbY, 5, thumbH, 0xFFCEAD74)
		end
	else
		logRect = nil
		inputRect = nil
	end

	local now=os.clock()
	local y=cy
	U.chatBottom=0
	for i=firstIdx,lastIdx do
		local l=lines[i]
		local age=now-l[3]
		-- Let the game breathe between messages. F6 always opens the full history.
		if typing or U.pinned or age<13 then
			if typing or U.pinned or age<12 then
				shadow(font,l[1],cx+2,y,l[2])
			else
				local alpha=math.floor(255*(13-age))
				call('renderFontDrawText',font,l[1],cx+2,y,alpha*0x1000000+l[2]%0x1000000)
			end
			y=y+lh
			U.chatBottom=y
		end
	end

	if typing then
		local iy = cy - padY + boxH + 4
		local ih = lh + 10
		call('renderDrawBox',cx-6,iy,cw,ih,0xDC000000)

		local prefix = to1251(layoutTag() .. ' ')
		local prefixW = textWidth1251(prefix)
		local textX = cx + 2 + prefixW
		local maxTextW = cw - prefixW - 18

		clampCaret()
		local ch = u8split(buf)
		local prefixLogin = buf:lower():match('^(%s*/rcon%s+login%s+)')
		if prefixLogin then
			for i=#prefixLogin+1,#ch do ch[i]='*' end
		end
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
		call('renderFontDrawText', font, prefix, cx + 2, iy + 5, 0xFFF2C679)

		-- Draw selection highlight behind selected characters
		local sa, sb = selRange()
		if sa and sb then
			local va = math.max(sa, viewStart)
			local vb = math.min(sb, viewEnd)
			if vb > va then
				local sx1 = textX + textWidth1251(to1251(u8sub(ch, viewStart + 1, va)))
				local sx2 = textX + textWidth1251(to1251(u8sub(ch, viewStart + 1, vb)))
				call('renderDrawBox', sx1, iy + 4, math.max(2, sx2 - sx1), lh + 2, 0xDC88694E)
			end
		end

		-- Draw visible input text
		local visText = to1251(u8sub(ch, viewStart + 1, viewEnd))
		if visText ~= '' then
			call('renderFontDrawText', font, visText, textX, iy + 5, 0xFFFDF8EE)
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
			local hint=to1251(hintStr)
			if not typing or (call('renderGetFontDrawTextLength',small,hint) or 0) <= cw-18 then
				call('renderDrawBox',cx-6,iy+ih,cw,lh+1,0xBB000000)
				shadow(small,hint,cx+2,iy+ih+2,0xFFE9DBBC)
			end
		end
	end
end

local LOAD_KEYS = {'GAME50', 'GAME51', 'GAME52'}
local waitSeconds
function U.drawCurtain(seconds)
	-- Native Zombie Andreas loading screen (matches SIM_TXT: Font 2, 0.5x1.25, GAME50..52)
	call('useRenderCommands', true)
	call('drawRect', 320.0, 240.0, 640.0, 480.0, 0, 0, 0, 255)
	call('setTextFont', 2)
	call('setTextCentre', true)
	call('setTextColour', 180, 180, 180, 255)
	call('setTextScale', 0.5, 1.25)
	call('setTextEdge', 1, 0, 0, 0, 255)
	local idx = (math.floor(os.clock() * 2) % 3) + 1
	if seconds then
		if waitSeconds~=seconds then
			setGxtEntry('ZMPTURN',U.nativeText('Новый раунд через '..seconds..' с','New round in '..seconds..' s'))
			waitSeconds=seconds
		end
	else waitSeconds=nil end
	call('displayText',320.0,210.0,seconds and 'ZMPTURN' or LOAD_KEYS[idx])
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

U.pasteText = clipGet
U.charCount = u8len
function U.inputCharacter(key)
	local cp=charToUnicode(key)
	if cp and cp>=32 and cp~=127 and cp<=0xffff and (cp<0xd800 or cp>0xdfff) then return utf8char(cp) end
end
function U.trimCharacter(text)
	local chars=u8split(text)
	return u8sub(chars,1,#chars-1)
end
-- The Russian GTA font uses ZA's own FXT alphabet. Only fixed labels
-- and validated companion names use GXT. Passwords stay out of it.
-- The mod's debug alphabet (DBG46) uses its own font atlas, including
-- distinct uppercase T and Cyrillic Т. The font has no separate ё.
local glyph={
	['А']='A',['Б']=128,['В']=139,['Г']=130,['Д']=131,['Е']='E',['Ё']='E',['Ж']=132,['З']=136,
	['И']=133,['Й']=134,['К']='K',['Л']=135,['М']=150,['Н']=173,['О']='O',['П']=140,
	['Р']='P',['С']='C',['Т']=143,['У']='Y',['Ф']=129,['Х']='X',['Ц']=137,['Ч']=141,
	['Ш']=142,['Щ']=138,['Ъ']=144,['Ы']=145,['Ь']=146,['Э']=147,['Ю']=148,['Я']=149,
	['а']='a',['б']=151,['в']=162,['г']=153,['д']=154,['е']='e',['ё']='e',['ж']=155,['з']=159,
	['и']=156,['й']=157,['к']='k',['л']=158,['м']=175,['н']=174,['о']='o',['п']=163,
	['р']='p',['с']='c',['т']=166,['у']='y',['ф']=152,['х']='x',['ц']=160,['ч']=164,
	['ш']=165,['щ']=167,['ъ']=161,['ы']=168,['ь']=169,['э']=170,['ю']=171,['я']=172,
}
local function nativeText(ru,en)
	if i18n.get()=='en' then return en end
	return (ru:gsub('[\208\209][\128-\191]',function(ch)
		local v=glyph[ch]
		return type(v)=='number' and string.char(v) or v or '?'
	end))
end

U.nativeText=nativeText
function U.nameGlyph(ch)
	if not ch then return end
	if ch:match('^[a-zA-Z0-9_-]$') then return ch end
	if i18n.get()~='en' and glyph[ch] then return nativeText(ch) end
end
function U.companionName(s)
	setGxtEntry('ZEDITNM',nativeText('Имя напарника','Companion name')..'~n~~y~ '..s..'~w~_')
end
local calendarRU={'января','февраля','марта','апреля','мая','июня','июля','августа','сентября','октября','ноября','декабря'}
local calendarEN={'January','February','March','April','May','June','July','August','September','October','November','December'}
-- Use ZAMP's own keys so changing language does not replace ZA's FXT entries.
function U.inventoryLabels()
	setGxtEntry('ZMPBAG',nativeText('Рюкзак','Backpack'))
	for i=1,6 do
		local item=i18n.t('item_'..i)
		setGxtEntry('ZITEM'..i,nativeText(item,item))
	end
	setGxtEntry('ZFUEL',nativeText('Топливо','Fuel'))
	setGxtEntry('ZMPQTY','~1~')
	setGxtEntry('ZMPLTR',nativeText('~1~ ед.','~1~ units'))
	setGxtEntry('ZMPNONE',nativeText('н/д','N/A'))
	setGxtEntry('ZRETURN',nativeText('Вернитесь в зону спасения!','Return to the rescue zone!'))
	setGxtEntry('ZCALL',nativeText('Вызвать спасателей','Call for rescue'))
	setGxtEntry('ZDROP',nativeText('Вызвать груз','Request supplies'))
	setGxtEntry('ZBANDS',nativeText('Модуляция','Radio band'))
	setGxtEntry('ZFM',nativeText('Режим FM','FM radio'))
	setGxtEntry('ZAM',nativeText('Режим AM','AM radio'))
	setGxtEntry('ZSSB',nativeText('Режим SSB','SSB radio'))
	local move='~g~~k~~GO_FORWARD~~w~ / ~g~~k~~GO_BACK~~w~   '
	local pick='~n~~b~~k~~PED_SPRINT~~w~   '..nativeText('Выбрать','Select')..
		'~n~~y~~k~~VEHICLE_ENTER_EXIT~~w~   '..nativeText('Назад','Back')
	setGxtEntry('ZBANDHL',move..nativeText('Выбор модуляции','Radio band')..pick)
	setGxtEntry('ZFMHELP',move..nativeText('Выбор действия','Choose action')..pick)
end

function U.roundLabels(month)
	local m=month or mem.u8(0xB70155)
	local pick=nativeText('~g~W / S~w~   Персонаж~n~~r~Shift~w~   Сменить набор~n~~b~Пробел~w~   Выбрать~n~~p~ЛКМ~w~   Случайный выбор',
		'~g~W / S~w~   Character~n~~r~Shift~w~   Next set~n~~b~Space~w~   Select~n~~p~LMB~w~   Randomize')
	setGxtEntry('ZMYHELP',pick..nativeText('~n~~y~Enter~w~   Пропустить','~n~~y~Enter~w~   Skip'))
	setGxtEntry('ZTMHELP',pick)
	setGxtEntry('ZNAMEHL',nativeText('Введите имя напарника~n~~b~Пробел~w~   Подтвердить~n~~y~Enter~w~   Назад',
		'Enter a name~n~~b~Space~w~   Confirm~n~~y~Enter~w~   Back'))
	U.companionName('')
	local yes='~n~~b~~k~~CONVERSATION_YES~~w~  '
	local no='     ~r~~k~~CONVERSATION_NO~~w~  '
	setGxtEntry('ZANIM',nativeText('Стиль анимации~n~~b~ 1 ~w~ Обычный     ~r~ 2 ~w~ Мускулистый     ~y~ 3 ~w~ Толстый',
		'Animation style~n~~b~ 1 ~w~ Regular     ~r~ 2 ~w~ Muscular     ~y~ 3 ~w~ Heavy'))
	setGxtEntry('ZAREA',nativeText('Где начать игру?~n~~b~ 1 ~w~ Лос-Сантос     ~g~ 2 ~w~ Сан-Фиерро     ~r~ 3 ~w~ Лас-Вентурас~n~~y~ 4 ~w~ За городом     ~p~ 5 ~w~ Случайное место',
		'Starting location~n~~b~ 1 ~w~ Los Santos     ~g~ 2 ~w~ San Fierro     ~r~ 3 ~w~ Las Venturas~n~~y~ 4 ~w~ Countryside     ~p~ 5 ~w~ Random'))
	setGxtEntry('ZSIDE',nativeText('Кем начать игру?','Who do you want to play as?')..yes..nativeText('Выживший','Survivor')..no..nativeText('Отморозок','Thug'))
	local confirm=yes..nativeText('Да','Yes')..no..nativeText('Нет','No')
	setGxtEntry('ZCARHLP', '~g~~k~~GO_FORWARD~~w~ / ~g~~k~~GO_BACK~~w~   '..nativeText('Выбор слота','Select slot')..
		'~n~~b~~k~~PED_SPRINT~~w~   '..nativeText('Сохранить или забыть','Save or forget')..
		'~n~~y~~k~~VEHICLE_ENTER_EXIT~~w~   '..nativeText('Назад','Back'))
	setGxtEntry('ZCARHDR',nativeText('Меню транспорта','Vehicles'))
	setGxtEntry('ZCARSLO',nativeText('Выберите слот','Choose a slot'))
	setGxtEntry('ZEMPTY0',nativeText('СЛОТ ПУСТ','EMPTY SLOT'))
	setGxtEntry('ZCARBRK',nativeText('~r~Сначала почините машину.','~r~Repair the vehicle first.'))
	setGxtEntry('ZCARTYP',nativeText('~r~Этот вид транспорта нельзя сохранить.','~r~You cannot save this type of vehicle.'))
	setGxtEntry('ZCARKET',nativeText('~r~Эшер может сохранить только свой Keter.','~r~Asher can only save his Keter.'))
	setGxtEntry('ZCARONE',nativeText('Личный транспорт сохранён.','Vehicle saved.'))
	setGxtEntry('ZCARCLR',nativeText('Личный транспорт забыт.','Vehicle removed.'))
	setGxtEntry('ZCAROUT',nativeText('Машина из слота ~y~~1~~w~ забыта.','Removed vehicle from slot ~y~~1~~w~.'))
	setGxtEntry('ZCARDUP',nativeText('Эта машина уже сохранена в другом слоте.','This vehicle is already saved in another slot.'))
	setGxtEntry('ZCARSAV',nativeText('Машина сохранена в слоте ~y~ ~1~','Vehicle saved in slot ~y~ ~1~'))
	local forget=nativeText('Забыть машину?','Forget this vehicle?')
	local items=nativeText('Вещи вернутся в рюкзак.','Items will return to your backpack.')
	setGxtEntry('ZCARDEL',forget..'~n~'..items..nativeText(' Улучшения двигателя пропадут.',' Engine upgrades will be lost.')..confirm)
	setGxtEntry('ZCARDEB',forget..'~n~'..items..confirm)
	setGxtEntry('ZCARDEC',forget..confirm)
	setGxtEntry('ZSKINOK',nativeText('Выбрать этого персонажа?','Play as this character?')..confirm)
	setGxtEntry('ZNPCOK',nativeText('Взять напарника в команду?','Recruit this companion?')..confirm)
	setGxtEntry('ZCREWOK',nativeText('Выбрать напарников?','Choose your companions?')..confirm)
	setGxtEntry('ZCREWAD',nativeText('Закончить набор команды?','Finish assembling your team?')
		..yes..nativeText('Готово','Finish')..no..nativeText('Добавить','Add another'))
	local counter=nativeText('Персонаж','Character')..'  ~b~~1~~w~ / ~b~~1~'
	setGxtEntry('ZSKINNO',counter)
	setGxtEntry('ZSKINTP',counter..'~n~~r~'..nativeText('Для этой модели доступен только вид от третьего лица','Third-person view only for this model'))
	setGxtEntry('ZMPDATE',nativeText('~1~ '..(calendarRU[m] or ''),'~1~ '..(calendarEN[m] or '')))
	setGxtEntry('ZMEET',nativeText('Место встречи','Meeting point'))
	setGxtEntry('ZMEETH',nativeText('Передать группе метку с карты или свое место','Send your waypoint or current location to the group'))
end

function U.giveLabels(nick)
	local header = nativeText('Для ', 'To ') .. nick
	setGxtEntry('ZMPTO',header)
	local give='~b~~k~~CONVERSATION_YES~ / '
	setGxtEntry('ZMPGIVE',nativeText(
		'~g~W / S~w~   Выбор предмета~n~'..give..'Пробел~w~   Передать~n~~y~Enter~w~   Выход',
		'~g~W / S~w~   Select item~n~'..give..'Space~w~   Give~n~~y~Enter~w~   Exit'))
end

function U.dockLabel(key)
	U.boardKey=key
	local hint='~b~'..key..'~w~   '
	setGxtEntry('ZMPDOCK',hint..nativeText('Сесть в катер','Board the boat'))
end

local denials={
	{'Игрок ушел', 'Player left'}, {'Вы в разных группах', 'Not in your group'},
	{'Оба должны быть на ногах', 'Both players must be on foot'},
	{'Подойдите ближе', 'Move closer'}, {'Рюкзак обновляется', 'Updating inventory'},
	{'Нет канистры', 'No fuel can'}, {'У напарника уже есть канистра', 'Already has a can'},
	{'Не хватает предметов', 'Not enough items'}, {'У напарника уже есть рация', 'Already has a radio'},
	{'У напарника нет места в рюкзаке', 'Their backpack is full'},
}
function U.giveNotice(kind,reason)
	local why=denials[reason]
	local msg=kind==1 and nativeText('Предмет передан','Item sent')
		or why and nativeText(why[1],why[2])
		or kind==2 and nativeText('Передать не удалось','Transfer failed')
		or nativeText('Нет в рюкзаке','Item missing')
	call('printStringNow',msg,kind==1 and 1200 or 2200)
end

function U.placeLabels()
	setGxtEntry('ZMPHEAD',nativeText('Продолжить','Continue'))
	setGxtEntry('ZMPASK',nativeText('Где появиться?','Where to start?'))
	setGxtEntry('ZMPLAST',nativeText('Место выхода','Last location'))
	setGxtEntry('ZMPRAND',nativeText('Случайная точка','Random location'))
	setGxtEntry('ZMPHELP',nativeText('~g~W / S~w~   Выбор~n~~b~Enter~w~   Начать','~g~W / S~w~   Select~n~~b~Enter~w~   Start'))
end

local function width(f,s) return call('renderGetFontDrawTextLength',f,s) or 0 end
local function fit(f,s,space)
	if width(f,s)<=space then return s end
	while #s>0 and width(f,s..'...')>space do s=s:sub(1,-2) end
	return s..'...'
end
local function right(f,s,x,y,color)
	shadow(f,s,x-width(f,s),y,color)
end
local function box(x,y,w,h,c)
	call('renderDrawBox',math.floor(x),math.floor(y),math.ceil(w),math.ceil(h),c)
end

local loginFont,loginHint,heading,scale
local function panelFonts(w,h)
	local sz=math.max(8,math.min(32,math.floor(math.min(w/92,h/62))))
	if scale~=sz then
		for _,f in pairs({loginFont,loginHint,heading}) do pcall(renderReleaseFont,f) end
		scale=sz
		loginFont=call('renderCreateFont','Arial',sz,5)
		loginHint=call('renderCreateFont','Arial',math.max(8,math.floor(sz*0.80)),5)
		heading=call('renderCreateFont','Arial Black',math.floor(sz*1.48),4)
	end
	return loginFont or font,loginHint or small,heading or font,sz
end

function U.drawLogin(nick,signup,second,count,busy,err)
	if not fonts() then return end
	local w,h=call('getScreenResolution')
	if not h then return end
	local function t(ru,en) return to1251(i18n.get()=='en' and en or ru) end
	local f,sm,title,sz=panelFonts(w,h)
	local headingText=signup and t('РЕГИСТРАЦИЯ','REGISTER') or t('ВХОД','SIGN IN')
	local prompt=second and t('Повторите пароль','Repeat password') or
		signup and t('Придумайте пароль','Choose a password') or t('Пароль','Password')
	local action=second and t('Создать','Register') or signup and t('Далее','Next') or t('Войти','Sign in')
	local hints={{'Enter',action,0xFF92D576},{'Tab',signup and t('Ко входу','Sign in') or t('Регистрация','Register'),0xFF8CBEED},
		{'Esc',t('Выйти','Exit'),0xFFF08377}}
	local controls=0
	for _,v in ipairs(hints) do controls=controls+width(sm,v[1])+width(sm,v[2])+math.ceil(sz*0.45) end
	local pad=math.floor(sz*1.2)
	local bw=math.min(w-pad*2,math.max(sz*34,controls+pad*5))
	local x,y=math.floor((w-bw)/2),math.floor((h-sz*11.45-4)/2)
	local left,last=x+pad,x+bw-pad
	box(x,y,bw,sz*9,0xCE000000)
	shadow(title,headingText,left,y+math.floor(sz*0.38),0xFFE12F2B)
	right(f,fit(f,to1251(nick),bw-3*pad-width(title,headingText)),last,y+sz,0xFFF3EBDB)
	local fy=y+math.floor(sz*3.65)
	box(x,fy,bw,sz*2.9,0xDE665141)
	shadow(f,prompt,left,fy+math.floor(sz*0.63),0xFFFFF5DD)
	local gap=bw-3*pad-width(f,prompt)
	local mask=string.rep('*',math.min(count,math.floor((gap-sz)/math.max(1,width(f,'*')))))
	right(f,mask,last-5,fy+math.floor(sz*0.76),0xFFFFFFFF)
	if not busy and os.clock()%1<0.58 then box(last-2,fy+sz*0.65,2,sz*1.5,0xFFF6D690) end
	local note=busy and t('Проверяем...','Checking...') or err and to1251(err) or
		signup and t('От 10 до 96 символов','10 to 96 characters') or t('Впервые на сервере? Нажмите Tab','New here? Press Tab')
	shadow(sm,fit(sm,note,bw-2*pad-5*sz),left,y+sz*7,err and 0xFFFF8C80 or 0xFFF3ECDC)
	right(sm,layoutTag(),last,y+sz*7,0xFFDEBE80)
	local hy=y+sz*9+4
	box(x,hy,bw,sz*2.45,0xCE000000)
	local px=left
	for _,v in ipairs(hints) do
		shadow(sm,v[1],px,hy+math.floor(sz*0.55),v[3])
		px=px+width(sm,v[1])+math.ceil(sz*0.45)
		shadow(sm,v[2],px,hy+math.floor(sz*0.55),0xFFFFFFFF)
		px=px+width(sm,v[2])+math.floor((bw-2*pad-controls)/2)
	end
end

-- Use one measured footprint for AFK, name and bars. Hide the whole
-- tag at an edge or over native counters instead of cutting the name.
local function drawPlayerLabel(p,id,s,now,x,y,sw,sh,waves)
	local name=to1251(string.format('%s (%d)',p.nick or '?',id))
	local tw=width(font,name)
	local away,aw=nil,0
	if p.afk then
		local delta=now and p.afkSince and (now-p.afkSince)%4294967296 or 0
		local sec=delta<2147483648 and math.floor(delta/1000) or 0
		away=to1251(sec>=60 and i18n.t('afk_min',math.floor(sec/60),sec%60) or i18n.t('afk_sec',sec))
		aw=width(small or font,away)
	end
	local scale=math.max(0.8,sh/1080)
	local half=math.max(tw,aw,52*scale)/2+4
	local top=y-(away and 25 or 9)*scale
	local bottom=y+(s.ar and s.ar>0 and 28 or 21)*scale
	if x-half<0 or x+half>sw or top<3 or bottom>sh-3 then return end
	if x+half>sw*0.79 and top<sh*0.27 then return end
	if waves and x+half>sw*0.7 and top<sh*0.60 and bottom>sh*0.29 then return end
	if x-half<sw*0.16 and bottom>sh*0.70 then return end
	if x-half<sw*0.41 and (top<(U.chatBottom or 0) or U.helpVisible and top<sh*0.25) then return end
	if away then shadow(small or font,away,x-aw/2,y-23*scale,0xFFFFCC44) end
	shadow(font,name,x-tw/2,y-8*scale,p.color or 0xFFFFFFFF)
	local hp=math.max(0,math.min(100,s.hp or 0))
	local ar=math.max(0,math.min(100,s.ar or 0))
	local barY=y+13*scale
	local barW=math.floor(50*scale)
	local barH=math.max(3,math.floor(4*scale))
	local left=math.floor(x-barW/2)
	box(left-1,barY-1,barW+2,barH+2,0xCC000000)
	if hp>0 then box(left,barY,math.max(1,barW*hp/100),barH,0xFFC03030) end
	if ar>0 then
		box(left-1,barY+barH+2,barW+2,barH+2,0xCC000000)
		box(left,barY+barH+3,math.max(1,barW*ar/100),barH,0xFFD0D0D0)
	end
end

-- Name tag with health and armour bars over every other player within 100 m
-- that is in line of sight, like SA-MP.
function U.drawTags(players, ents, srvNow, mode)
	if U.panelOpen() or typing or not fonts() then return end
	local sw,sh=chatLayout()
	mode=type(mode)=='string' and mode:lower() or ''
	local waves=mode:find('^crazy') or mode:find('^versus') or mode:find('^hold')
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
			if rArea == myArea and not r.awaitCar and (r.made or s.seat==255) then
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
							drawPlayerLabel(p,id,s,srvNow,sx,sy,sw,sh,waves)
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
	local spec3DMode = waves ~= nil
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
