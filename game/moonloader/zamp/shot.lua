-- Development screenshot: copy the D3D9 back buffer to a BMP right before
-- Present, so it works while the window is covered or unfocused.

local ffi = require 'ffi'

ffi.cdef[[
typedef struct { uint32_t Format, Type, Usage, Pool, MultiSampleType, MultiSampleQuality, Width, Height; } ZD3DSURFACE_DESC;
typedef struct { int Pitch; void* pBits; } ZD3DLOCKED_RECT;
]]

local M = {}

local RW_D3D_DEVICE = 0xC97C28

local function vt(obj, i, sig)
	local vtbl = ffi.cast('void***', obj)[0]
	return ffi.cast(sig, vtbl[i])
end

local function release(obj)
	if obj ~= nil then vt(obj, 2, 'unsigned long (__stdcall*)(void*)')(obj) end
end

function M.capture(path)
	local dev = ffi.cast('void**', RW_D3D_DEVICE)[0]
	if dev == nil then return false, 'no device' end
	local bb = ffi.new('void*[1]')
	if vt(dev, 18, 'long (__stdcall*)(void*, unsigned, unsigned, int, void**)')(dev, 0, 0, 0, bb) < 0 then
		return false, 'GetBackBuffer'
	end
	local desc = ffi.new('ZD3DSURFACE_DESC')
	vt(bb[0], 12, 'long (__stdcall*)(void*, ZD3DSURFACE_DESC*)')(bb[0], desc)
	local w, h = desc.Width, desc.Height
	local src = bb[0]
	local rt = ffi.new('void*[1]')
	if desc.MultiSampleType ~= 0 then
		if vt(dev, 28, 'long (__stdcall*)(void*, unsigned, unsigned, uint32_t, uint32_t, uint32_t, int, void**, void*)')(dev, w, h, desc.Format, 0, 0, 0, rt, nil) < 0 then
			release(bb[0])
			return false, 'CreateRenderTarget'
		end
		vt(dev, 34, 'long (__stdcall*)(void*, void*, void*, void*, void*, int)')(dev, src, nil, rt[0], nil, 0)
		src = rt[0]
	end
	local sys = ffi.new('void*[1]')
	local ok, err = false, 'GetRenderTargetData'
	if vt(dev, 36, 'long (__stdcall*)(void*, unsigned, unsigned, uint32_t, uint32_t, void**, void*)')(dev, w, h, desc.Format, 2, sys, nil) >= 0 then
		if vt(dev, 32, 'long (__stdcall*)(void*, void*, void*)')(dev, src, sys[0]) >= 0 then
			local lr = ffi.new('ZD3DLOCKED_RECT')
			if vt(sys[0], 13, 'long (__stdcall*)(void*, ZD3DLOCKED_RECT*, void*, uint32_t)')(sys[0], lr, nil, 0x10) >= 0 then
				local f = io.open(path, 'wb')
				if f then
					local size = w * h * 4
					local hdr = ffi.new('uint8_t[54]')
					local function put(at, v, n)
						for i = 0, n - 1 do hdr[at + i] = math.floor(v / 2 ^ (8 * i)) % 256 end
					end
					hdr[0], hdr[1] = 66, 77
					put(2, 54 + size, 4); put(10, 54, 4); put(14, 40, 4)
					put(18, w, 4); put(22, 2 ^ 32 - h, 4)
					put(26, 1, 2); put(28, 32, 2); put(34, size, 4)
					f:write(ffi.string(hdr, 54))
					local bits = ffi.cast('uint8_t*', lr.pBits)
					for y = 0, h - 1 do f:write(ffi.string(bits + y * lr.Pitch, w * 4)) end
					f:close()
					ok, err = true, nil
				end
				vt(sys[0], 14, 'long (__stdcall*)(void*)')(sys[0])
			end
		end
		release(sys[0])
	end
	if rt[0] ~= nil then release(rt[0]) end
	release(bb[0])
	return ok, err
end

return M