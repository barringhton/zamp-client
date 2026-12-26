-- Non-blocking UDP socket plus the session layer from server/reliable.go:
-- transport acks, and reliable messages delivered once and in order.

local ffi = require 'ffi'
local bit = require 'bit'
local P = require 'zamp.proto'

ffi.cdef[[
typedef unsigned short ZWORD;
typedef uintptr_t ZSOCKET;
typedef struct { ZWORD wVersion; ZWORD wHighVersion; char d[257]; char s[129]; unsigned short iMaxSockets; unsigned short iMaxUdpDg; char* vendor; } ZWSADATA;
typedef struct { short sin_family; unsigned short sin_port; unsigned long sin_addr; char sin_zero[8]; } zsockaddr_in;
typedef struct { char* h_name; char** h_aliases; short h_addrtype; short h_length; char** h_addr_list; } zhostent;
int WSAStartup(ZWORD, ZWSADATA*);
ZSOCKET socket(int, int, int);
int sendto(ZSOCKET, const char*, int, int, const zsockaddr_in*, int);
int recvfrom(ZSOCKET, char*, int, int, zsockaddr_in*, int*);
int closesocket(ZSOCKET);
int ioctlsocket(ZSOCKET, long, unsigned long*);
int bind(ZSOCKET, const zsockaddr_in*, int);
unsigned long inet_addr(const char*);
zhostent* gethostbyname(const char*);
int setsockopt(ZSOCKET, int, int, const char*, int);
]]

local ws = ffi.load('ws2_32')
local started = false

local function resolve(host)
	local addr = ws.inet_addr(host)
	if addr ~= 0xFFFFFFFF then return addr end
	local ent = ws.gethostbyname(host)
	if ent == nil or ent.h_addr_list[0] == nil then return nil end
	return ffi.cast('unsigned long*', ent.h_addr_list[0])[0]
end

local function htons(n)
	return bit.bor(bit.lshift(bit.band(n, 0xFF), 8), bit.rshift(n, 8))
end

local function delta(a, b)
	local d = (a - b) % 65536
	if d >= 32768 then d = d - 65536 end
	return d
end

local RESEND_MIN_MS, RESEND_MAX_MS, RESEND_BUDGET = 120, 600, 48
local MAX_HELD_AHEAD = 2048

local Net = {}
Net.__index = Net

function Net.open(host, port, clock)
	if not started then
		local data = ffi.new('ZWSADATA')
		if ws.WSAStartup(0x0202, data) ~= 0 then return nil, 'winsock' end
		started = true
	end
	local ip = resolve(host)
	if not ip then return nil, 'dns ' .. tostring(host) end
	local sock = ws.socket(2, 2, 17)
	if sock == nil or tonumber(sock) == 0xFFFFFFFF or tonumber(sock) == -1 then return nil, 'socket' end
	local nb = ffi.new('unsigned long[1]', 1)
	ws.ioctlsocket(sock, ffi.cast('long', -2147195266), nb)
	local size = ffi.new('int[1]', 1048576)
	ws.setsockopt(sock, 0xFFFF, 0x1002, ffi.cast('const char*', size), 4)
	local localAddr = ffi.new('zsockaddr_in')
	localAddr.sin_family = 2
	ws.bind(sock, localAddr, ffi.sizeof(localAddr))
	local to = ffi.new('zsockaddr_in')
	to.sin_family = 2
	to.sin_port = htons(port)
	to.sin_addr = ip
	return setmetatable({
		sock = sock, to = to, clock = clock,
		localSeq = 0, remoteSeq = 0, recvBits = 0, have = false,
		outR = 0, pending = {}, sentR = {}, nPending = 0,
		inR = 0, held = {},
		needAck = false, lastSend = 0, rttMs = 0,
		hdr = P.writer(16), body = P.writer(1400),
		buf = ffi.new('char[2048]'), from = ffi.new('zsockaddr_in'), flen = ffi.new('int[1]'),
		sentBytes = 0, recvBytes = 0,
	}, Net)
end

function Net:setRtt(ms)
	if type(ms) == 'number' and ms >= 0 and ms == ms then
		self.rttMs = ms
	end
end

function Net:close()
	if self.sock then ws.closesocket(self.sock) end
	self.sock = nil
end

function Net:frame(typ, body, lateSeq)
	if not self.sock then return end
	local h = self.hdr:reset()
	h:u16(P.MAGIC):u8(P.VERSION):u8(typ):u16(self.localSeq):u16(lateSeq or self.remoteSeq):u32(lateSeq and 1 or self.recvBits)
	local pkt = h:string() .. body
	self.localSeq = (self.localSeq + 1) % 65536
	self.lastSend = self.clock()
	if not lateSeq then
		self.needAck = false
		self.heard = 0
	end
	ws.sendto(self.sock, pkt, #pkt, 0, self.to, ffi.sizeof(self.to))
	self.sentBytes = self.sentBytes + #pkt + 28
end

-- send: payload is a Lua string.
function Net:send(typ, payload)
	self.sentR[self.localSeq] = nil
	self:frame(typ, payload or '')
end

function Net:sendReliable(typ, payload)
	local r = self.outR
	self.outR = (r + 1) % 65536
	local body = string.char(r % 256, math.floor(r / 256)) .. (payload or '')
	local now = self.clock()
	self.pending[r] = {typ = typ, body = body, sentAt = now, firstAt = now}
	self.nPending = self.nPending + 1
	self.sentR[self.localSeq] = r
	self:frame(bit.bor(typ, P.REL), body)
end

function Net:applyAck(ack, bits)
	for i = 0, 31 do
		if bit.band(bits, bit.lshift(1, i)) ~= 0 then
			local seq = (ack - i) % 65536
			local r = self.sentR[seq]
			if r then
				self.sentR[seq] = nil
				if self.pending[r] then
					self.pending[r] = nil
					self.nPending = self.nPending - 1
				end
			end
		end
	end
end

function Net:observe(seq)
	if not self.have then
		self.have, self.remoteSeq, self.recvBits = true, seq, 1
		return true
	end
	local d = delta(seq, self.remoteSeq)
	if d > 0 then
		if d >= 32 then
			self.recvBits = 1
		else
			self.recvBits = bit.bor(bit.lshift(self.recvBits, d), 1)
		end
		self.remoteSeq = seq
		return true
	end
	if d == 0 or d <= -32 then return false end
	local mask = bit.lshift(1, -d)
	if bit.band(self.recvBits, mask) ~= 0 then return false end
	self.recvBits = bit.bor(self.recvBits, mask)
	return true
end

-- service resends overdue reliable messages (oldest first) and acks what we got.
function Net:service()
	local now = self.clock()
	local resendMs = math.max(RESEND_MIN_MS, math.min(RESEND_MAX_MS, (self.rttMs or 0) * 2 + 40))
	local due = {}
	for r, m in pairs(self.pending) do
		if now - m.sentAt >= resendMs or
			(m.typ==P.HIT and m.firstAt==m.sentAt and now-m.sentAt>=RESEND_MIN_MS) then
			due[#due + 1] = r
		end
	end
	if #due > 1 then
		local pending = self.pending
		table.sort(due, function(a, b)
			local ma, mb = pending[a], pending[b]
			if ma.firstAt ~= mb.firstAt then return ma.firstAt < mb.firstAt end
			return delta(a, b) < 0
		end)
	end
	local budget = RESEND_BUDGET
	for i = 1, #due do
		local r = due[i]
		local m = self.pending[r]
		if m then
			m.sentAt = now
			self.sentR[self.localSeq] = r
			self:frame(bit.bor(m.typ, P.REL), m.body)
			budget = budget - 1
			if budget <= 0 then break end
		end
	end
	if self.needAck then
		self.sentR[self.localSeq] = nil
		self:frame(P.ACK, '')
	end
	if now - (self.prunedAt or 0) > 2000 then
		self.prunedAt = now
		for seq, r in pairs(self.sentR) do
			if not self.pending[r] then self.sentR[seq] = nil end
		end
	end
end

-- A reliable message waiting longer than limit means the server stopped
-- taking them; only a new session recovers.
function Net:stalled(now, limit)
	for _, m in pairs(self.pending) do
		if now - m.firstAt > limit then return true end
	end
	return false
end

-- poll returns a list of {type, payload} ready for the game.
function Net:poll(out)
	out = out or {}
	if not self.sock then return out end
	local from, flen = self.from, self.flen
	for _ = 1, 256 do
		flen[0] = ffi.sizeof(from)
		local n = tonumber(ws.recvfrom(self.sock, self.buf, 2048, 0, from, flen))
		if not n or n <= 0 then break end
		self.recvBytes = self.recvBytes + n + 28
		if n >= P.HDR then
			local b = ffi.cast('uint8_t*', self.buf)
			local magic = b[0] + b[1] * 256
			if magic == P.MAGIC then
				self.heardAt = self.clock()
				local typ = b[3]
				local seq = b[4] + b[5] * 256
				local ack = b[6] + b[7] * 256
				local bits = ffi.cast('uint32_t*', b + 8)[0]
				if bits~=0 and (not self.ackSeq or delta(ack,self.ackSeq)>0) then
					if self.ackAt and self.heardAt-self.ackAt>1300 then
						self.rideRecoverUntil=self.heardAt+420
					end
					self.ackAt,self.ackSeq=self.heardAt,ack
				end
				self:applyAck(ack, bits)
				local payload = ffi.string(b + P.HDR, n - P.HDR)
				if typ == P.KICK or (b[2] ~= P.VERSION and typ ~= P.KICK) then
					self:observe(seq)
					if typ == P.KICK then out[#out + 1] = {P.KICK, payload} end
				elseif bit.band(typ, P.REL) == 0 then
					local fresh = self:observe(seq)
					if fresh and typ ~= P.ACK then out[#out + 1] = {typ, payload} end
				elseif #payload >= 2 then
					local r = payload:byte(1) + payload:byte(2) * 256
					local t = bit.band(typ, 0x7F)
					local d = delta(r, self.inR)
					if d > MAX_HELD_AHEAD and not self.held[r] then
						-- Leave seq unobserved so the server keeps resending once the gap drains.
					else
						if self.have and delta(seq,self.remoteSeq)<=-32 then
							-- SYNC bursts can overtake a reliable BIND, NEW or HIT.
							-- Acknowledge it outside the 32-packet window without
							-- rewinding the latest sequence or losing pending ACKs.
							self.sentR[self.localSeq]=nil
							self:frame(P.ACK,'',seq)
						else
							self:observe(seq)
							self.needAck = true
						end
						if d == 0 then
							out[#out + 1] = {t, payload:sub(3), true}
							self.inR = (self.inR + 1) % 65536
							while self.held[self.inR] do
								local msg=self.held[self.inR]
								if msg~=true then out[#out + 1] = msg end
								self.held[self.inR] = nil
								self.inR = (self.inR + 1) % 65536
							end
						elseif d > 0 and not self.held[r] then
							local body=payload:sub(3)
							if t==P.HIT and self.readyHit and self.readyHit(body) then
								-- Consumed, but retain the slot until the gap closes.
								-- A retry carries the same reliable sequence.
								self.held[r]=true
								out[#out+1]={t,body,true}
							else
								self.held[r] = {t, body, true}
							end
						end
					end
				else
					self:observe(seq)
					self.needAck = true
				end
				-- An ack covers the last 32 datagrams; a burst longer than that
				-- would leave the oldest unacked and resent forever.
				self.heard = (self.heard or 0) + 1
				if self.heard >= 16 then
					self.sentR[self.localSeq] = nil
					self:frame(P.ACK, '')
				end
			end
		end
	end
	return out
end

return Net
