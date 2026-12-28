#!/usr/bin/lua
-- ============================================================================
-- ikrclink.lua —— 爱快云 rclink 保活（让 爱快云 → 设备列表 显示「在线」）
--
--   由 wifiauth.sh 在 backend=ikuai 且 cloud_bound=1 时后台启动；stop 时杀掉。
--   协议从 iKuai Q3000 3.7.15 固件（ik_rc_client + librc_core.so）逆出来：
--     1) HTTPS POST https://as1.ikuai8.com:9443/routers/rc/<gwid>
--        （客户端证书 client.crt/client.key + 口令；body JSON）
--        → {errno:0, data:{token, rc_host, rc_port, rc_keepalive_intvl, ...}}
--     2) TCP 连 rc_host:rc_port，发 auth_req（msgtype=3，payload = protobuf
--        AuthReq{gwid(1,string), token(2,string), keepalive_intvl(3,int32)}）
--        → 收 auth_resp（msgtype=4，payload = AuthResp{gwid, token, code}），code=0 成功
--     3) 每 keepalive_intvl 秒发 keepalive（msgtype=1，payload "ping"）→ 收 msgtype=2 "pong"
--     4) 断了/失败 → 重新向 AS 要 token 再连（循环，失败退避 20s）
--
--   消息格式（大端）：u8 proto(0xa1) | u8 version(1) | u32 length | u32 stamp |
--                     u32 ssid | u8 msgtype | u8 encrytype | payload | u16 checksum
--     length = 18 + payload 长度；checksum = 前面所有字节求和 & 0xffff（大端）
--     msgtype：1=keepalive req  2=keepalive resp  3=auth req  4=auth resp
-- ============================================================================

local nixio = require("nixio")
local jsonc = require("luci.jsonc")

-- ===== 纯 Lua AES-256-CBC / SHA1 / EVP_BytesToKey（解/加密云端 ctrl 消息用） =====
local bit = require("nixio").bit
-- nixio.bit 的 lshift/bnot 是 52 位宽且 lshift 大移位会溢出 Lua double → 这里用纯算术做 32 位运算
local _band, _bxor = bit.band, bit.bxor
local M32 = 4294967296
local function band(a, b) return _band(a % M32, b % M32) end
local function bor(a, b) return (M32 - 1) - _band((M32 - 1) - a % M32, (M32 - 1) - b % M32) end
local function bxor(a, b) return _bxor(a % M32, b % M32) end
local function bnot(a) return (M32 - 1) - (a % M32) end
local function lshift(a, n)
	n = n % 32
	if n == 0 then return a % M32 end
	return ((a % M32) % (2 ^ (32 - n))) * (2 ^ n)
end
local function rshift(a, n) return math.floor((a % M32) / (2 ^ (n % 32))) end
local sbyte, srep, ssub, schar, sformat = string.byte, string.rep, string.sub, string.char, string.format
local concat = table.concat

local function be32(x)
	x = x % 4294967296
	return schar(math.floor(x / 16777216) % 256, math.floor(x / 65536) % 256, math.floor(x / 256) % 256, x % 256)
end

-- ---------- SHA1 ----------
local function sha1(msg)
	local h0, h1, h2, h3, h4 = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0
	local ml = #msg
	msg = msg .. "\128"
	while #msg % 64 ~= 56 do msg = msg .. "\0" end
	local bits = ml * 8
	msg = msg .. be32(math.floor(bits / 4294967296)) .. be32(bits % 4294967296)
	for i = 1, #msg, 64 do
		local w = {}
		for j = 0, 15 do
			local a, b, c, d = sbyte(msg, i + j * 4, i + j * 4 + 3)
			w[j] = ((a * 256 + b) * 256 + c) * 256 + d
		end
		for j = 16, 79 do
			local wx = bxor(bxor(w[j - 3], w[j - 8]), bxor(w[j - 14], w[j - 16]))
			w[j] = bor(lshift(wx, 1), rshift(wx, 31))
		end
		local a, b, c, d, e = h0, h1, h2, h3, h4
		for j = 0, 79 do
			local f, k
			if j < 20 then f = bor(band(b, c), band(bnot(b), d)); k = 0x5A827999
			elseif j < 40 then f = bxor(bxor(b, c), d); k = 0x6ED9EBA1
			elseif j < 60 then f = bor(bor(band(b, c), band(b, d)), band(c, d)); k = 0x8F1BBCDC
			else f = bxor(bxor(b, c), d); k = 0xCA62C1D6 end
			local t = (bor(lshift(a, 5), rshift(a, 27)) + f + e + k + w[j]) % 4294967296
			e = d; d = c; c = bor(lshift(b, 30), rshift(b, 2)); b = a; a = t
		end
		h0 = (h0 + a) % 4294967296; h1 = (h1 + b) % 4294967296; h2 = (h2 + c) % 4294967296
		h3 = (h3 + d) % 4294967296; h4 = (h4 + e) % 4294967296
	end
	return be32(h0) .. be32(h1) .. be32(h2) .. be32(h3) .. be32(h4)
end

-- EVP_BytesToKey(EVP_aes_256_cbc(), EVP_sha1(), NULL, key, #key, 5) → key32, iv16
local function evp_bytes_to_key(key, count)
	count = count or 5
	local d, acc = "", ""
	for _ = 1, count do
		d = sha1(d .. key)
		acc = acc .. d
	end
	return ssub(acc, 1, 32), ssub(acc, 33, 48)
end

-- ---------- AES ----------
local SBOX = {
	0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
	0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
	0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
	0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
	0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
	0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
	0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
	0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
	0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
	0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
	0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
	0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
	0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
	0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
	0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
	0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16,
}
local ISBOX = {}
for i = 1, 256 do ISBOX[SBOX[i] + 1] = i - 1 end
local RCON = {0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1b,0x36}

local function mul2(x) if x >= 128 then return bxor(lshift(x, 1) % 256, 0x1b) end return (x * 2) % 256 end
local function gmul(a, b)
	local p = 0
	while b > 0 do
		if b % 2 == 1 then p = bxor(p, a) end
		a = mul2(a); b = math.floor(b / 2)
	end
	return p
end

local function expand_key(key32)
	local w = {}
	for i = 0, 7 do
		local a, b, c, d = sbyte(key32, i * 4 + 1, i * 4 + 4)
		w[i] = ((a * 256 + b) * 256 + c) * 256 + d
	end
	for i = 8, 59 do
		local t = w[i - 1]
		if i % 8 == 0 then
			local b1, b2, b3, b4 = math.floor(t / 16777216) % 256, math.floor(t / 65536) % 256, math.floor(t / 256) % 256, t % 256
			t = ((SBOX[b2 + 1] * 256 + SBOX[b3 + 1]) * 256 + SBOX[b4 + 1]) * 256 + SBOX[b1 + 1]
			t = bxor(t, RCON[math.floor(i / 8)] * 16777216)
		elseif i % 8 == 4 then
			local b1, b2, b3, b4 = math.floor(t / 16777216) % 256, math.floor(t / 65536) % 256, math.floor(t / 256) % 256, t % 256
			t = ((SBOX[b1 + 1] * 256 + SBOX[b2 + 1]) * 256 + SBOX[b3 + 1]) * 256 + SBOX[b4 + 1]
		end
		w[i] = bxor(w[i - 8], t)
	end
	return w
end

local function add_rk(s, rk, r)
	for c = 0, 3 do
		local w = rk[r * 4 + c]
		s[c * 4 + 1] = bxor(s[c * 4 + 1], math.floor(w / 16777216) % 256)
		s[c * 4 + 2] = bxor(s[c * 4 + 2], math.floor(w / 65536) % 256)
		s[c * 4 + 3] = bxor(s[c * 4 + 3], math.floor(w / 256) % 256)
		s[c * 4 + 4] = bxor(s[c * 4 + 4], w % 256)
	end
end

local function enc_block(blk, rk)
	local s = {}
	for i = 1, 16 do s[i] = sbyte(blk, i) end
	add_rk(s, rk, 0)
	for r = 1, 14 do
		for i = 1, 16 do s[i] = SBOX[s[i] + 1] end
		-- ShiftRows
		local t = {}
		for c = 0, 3 do for rr = 0, 3 do t[rr + c * 4 + 1] = s[rr + ((c + rr) % 4) * 4 + 1] end end
		s = t
		if r < 14 then
			for c = 0, 3 do
				local i = c * 4
				local a0, a1, a2, a3 = s[i + 1], s[i + 2], s[i + 3], s[i + 4]
				s[i + 1] = bxor(bxor(mul2(a0), mul2(a1)), bxor(bxor(a1, a2), a3))
				s[i + 2] = bxor(bxor(a0, mul2(a1)), bxor(bxor(mul2(a2), a2), a3))
				s[i + 3] = bxor(bxor(a0, a1), bxor(bxor(mul2(a2), mul2(a3)), a3))
				s[i + 4] = bxor(bxor(mul2(a0), a0), bxor(bxor(a1, a2), mul2(a3)))
			end
		end
		add_rk(s, rk, r)
	end
	return schar(s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12], s[13], s[14], s[15], s[16])
end

local function dec_block(blk, rk)
	local s = {}
	for i = 1, 16 do s[i] = sbyte(blk, i) end
	add_rk(s, rk, 14)
	for r = 13, 0, -1 do
		-- InvShiftRows
		local t = {}
		for c = 0, 3 do for rr = 0, 3 do t[rr + c * 4 + 1] = s[rr + ((c - rr) % 4) * 4 + 1] end end
		s = t
		for i = 1, 16 do s[i] = ISBOX[s[i] + 1] end
		add_rk(s, rk, r)
		if r > 0 then
			for c = 0, 3 do
				local i = c * 4
				local a0, a1, a2, a3 = s[i + 1], s[i + 2], s[i + 3], s[i + 4]
				s[i + 1] = bxor(bxor(gmul(a0, 14), gmul(a1, 11)), bxor(gmul(a2, 13), gmul(a3, 9)))
				s[i + 2] = bxor(bxor(gmul(a0, 9), gmul(a1, 14)), bxor(gmul(a2, 11), gmul(a3, 13)))
				s[i + 3] = bxor(bxor(gmul(a0, 13), gmul(a1, 9)), bxor(gmul(a2, 14), gmul(a3, 11)))
				s[i + 4] = bxor(bxor(gmul(a0, 11), gmul(a1, 13)), bxor(gmul(a2, 9), gmul(a3, 14)))
			end
		end
	end
	return schar(s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12], s[13], s[14], s[15], s[16])
end

local function cbc_encrypt(key32, iv16, data)
	local rk = expand_key(key32)
	local pad = 16 - (#data % 16)
	data = data .. srep(schar(pad), pad)
	local out, prev = {}, { sbyte(iv16, 1, 16) }
	for i = 1, #data, 16 do
		local x = {}
		for j = 1, 16 do x[j] = bxor(sbyte(data, i + j - 1), prev[j]) end
		local e = enc_block(schar(x[1],x[2],x[3],x[4],x[5],x[6],x[7],x[8],x[9],x[10],x[11],x[12],x[13],x[14],x[15],x[16]), rk)
		out[#out + 1] = e
		prev = { sbyte(e, 1, 16) }
	end
	return concat(out)
end

local function cbc_decrypt(key32, iv16, data)
	local rk = expand_key(key32)
	local out, prev = {}, { sbyte(iv16, 1, 16) }
	for i = 1, #data - (#data % 16), 16 do
		local blk = ssub(data, i, i + 15)
		local d = dec_block(blk, rk)
		local x = {}
		for j = 1, 16 do x[j] = bxor(sbyte(d, j), prev[j]) end
		out[#out + 1] = schar(x[1],x[2],x[3],x[4],x[5],x[6],x[7],x[8],x[9],x[10],x[11],x[12],x[13],x[14],x[15],x[16])
		prev = { sbyte(blk, 1, 16) }
	end
	local s = concat(out)
	if #s == 0 then return s end
	local pad = sbyte(s, #s)
	if pad >= 1 and pad <= 16 then s = ssub(s, 1, #s - pad) end
	return s
end

-- ===== crypto end =====

local DIR        = "/usr/share/wifiauth"
local CERT       = DIR .. "/ikcloud/client.crt"
local KEY        = DIR .. "/ikcloud/client.key"
local PASS       = "kt6tappgV|go@PdVw<VD=s6qflyyz3uv"
local LOG        = "/tmp/wifiauth/ikrclink.log"
local AS_URL     = "https://as1.ikuai8.com:9443/routers/rc/"
local KA_DEFAULT = 30

local function log(fmt, ...)
	local f = io.open(LOG, "a")
	if f then
		f:write(os.date("%Y-%m-%d %H:%M:%S "), string.format(fmt, ...), "\n")
		f:close()
	end
end

local function sh(cmd)
	local p = io.popen(cmd .. " 2>/dev/null")
	if not p then return "" end
	local out = p:read("*a") or ""
	p:close()
	return out
end

local function uci_get(opt)
	return (sh("uci -q get wifiauth.main." .. opt):gsub("%s+$", ""))
end

-- 配置还允许跑吗？（enabled=1 且 backend=ikuai 且已绑定 且有 gwid）
local function should_run()
	return uci_get("enabled") == "1"
		and uci_get("backend") == "ikuai"
		and uci_get("cloud_bound") == "1"
		and uci_get("cloud_gwid") ~= ""
end

local function is_timeout(err)
	return err == nil or err == "timeout" or err == 11 or err == "11"
		or err == "Try again" or err == "Resource temporarily unavailable"
end

-- ---------- 字节工具（Lua 5.1 没有位运算） ----------
local function u32be(n)
	n = n % 4294967296
	return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
		math.floor(n / 256) % 256, n % 256)
end

local function u16be(n) return string.char(math.floor(n / 256) % 256, n % 256) end

local function varint(n)
	local t = {}
	while n > 127 do
		t[#t + 1] = string.char((n % 128) + 128)
		n = math.floor(n / 128)
	end
	t[#t + 1] = string.char(n)
	return table.concat(t)
end

local function pb_str(field, s) return string.char(field * 8 + 2) .. varint(#s) .. s end
local function pb_int(field, v) return string.char(field * 8) .. varint(v) end

-- 读 protobuf 里某个 varint 字段（field=3 → AuthResp.code）
local function pb_get_varint(payload, want)
	local i, n = 1, #payload
	while i <= n do
		local tag = payload:byte(i); i = i + 1
		local field, wt = math.floor(tag / 8), tag % 8
		if wt == 0 then
			local v, mul = 0, 1
			while i <= n do
				local b = payload:byte(i); i = i + 1
				v = v + (b % 128) * mul
				if b < 128 then break end
				mul = mul * 128
			end
			if field == want then return v end
		elseif wt == 2 then
			local len, mul = 0, 1
			while i <= n do
				local b = payload:byte(i); i = i + 1
				len = len + (b % 128) * mul
				if b < 128 then break end
				mul = mul * 128
			end
			i = i + len
		else
			return nil
		end
	end
	return nil
end

local function build_msg(msgtype, payload, ssid, enc)
	local body = string.char(0xa1, 1) .. u32be(18 + #payload) .. u32be(os.time() % 4294967296)
		.. u32be(ssid or 0) .. string.char(msgtype, enc or 0) .. payload
	local sum = 0
	for i = 1, #body do sum = (sum + body:byte(i)) % 65536 end
	return body .. u16be(sum)
end

-- 取 protobuf 里某个 bytes 字段（field=1 → RestCtrlReq.req / RestCtrlResp.resp）
local function pb_get_bytes(payload, want)
	local i, n = 1, #payload
	while i <= n do
		local tag = payload:byte(i); i = i + 1
		local field, wt = math.floor(tag / 8), tag % 8
		if wt == 2 then
			local len, mul = 0, 1
			while i <= n do
				local b = payload:byte(i); i = i + 1
				len = len + (b % 128) * mul
				if b < 128 then break end
				mul = mul * 128
			end
			if field == want then return payload:sub(i, i + len - 1) end
			i = i + len
		elseif wt == 0 then
			while i <= n do
				local b = payload:byte(i); i = i + 1
				if b < 128 then break end
			end
		else
			return nil
		end
	end
	return nil
end

-- ---------- AS：拿 token + rc 地址 ----------
--  ⚠ 爱快客户端证书是 RSA 1024 位：OpenSSL 3.x 的 curl 默认安全级别（2）会报
--    "ee key too small"（curl error 58）→ 用 --ciphers 'DEFAULT@SECLEVEL=0' 降级才收；
--    mbedtls 的 curl 不认这个参数 → 失败了一次再不带它试一遍。
local function as_access(gwid)
	local body = string.format(
		'{"basic_info":{"gwid":"%s","version":"3.7.15","arch":"x86_64","rc_ver":"1.0.2024091209"},"reason":"startup"}', gwid)
	local function curl(extra)
		-- OPENSSL_CONF：把 OpenSSL 的 system_default SECLEVEL 降到 0（SSL_CTX_new 时就生效，
		-- 比 --ciphers 早；curl 的 --ciphers 是在加载客户端证书之后才设的，对 1024 位密钥没用）
		local cmd = "OPENSSL_CONF='" .. DIR .. "/ikcloud/openssl.cnf' curl -sS -k --max-time 20 " .. extra
			.. " --cert '" .. CERT .. "' --key '" .. KEY
			.. "' --pass '" .. PASS .. "' -H 'Content-Type: application/json' --data '" .. body
			.. "' '" .. AS_URL .. gwid .. "' 2>&1"
		local p = io.popen(cmd)
		if not p then return "" end
		local out = p:read("*a") or ""
		p:close()
		return out
	end
	local out = curl("--ciphers 'DEFAULT@SECLEVEL=0'")
	local res = jsonc.parse(out or "")
	if type(res) == "table" and res.errno == 0 and type(res.data) == "table" then
		return res.data
	end
	local out2 = curl("")
	res = jsonc.parse(out2 or "")
	if type(res) == "table" and res.errno == 0 and type(res.data) == "table" then
		return res.data
	end
	return nil, (out2 ~= "" and out2 or out)
end

-- 从缓冲区切一条完整消息（不阻塞）
local function hex(s, maxn)
	local t = {}
	for i = 1, math.min(#s, maxn or 256) do t[#t + 1] = string.format("%02x", s:byte(i)) end
	return table.concat(t)
end

local function pop_msg(buf)
	if #buf >= 18 then
		local len = buf:byte(3) * 16777216 + buf:byte(4) * 65536 + buf:byte(5) * 256 + buf:byte(6)
		if len < 18 then return nil, nil, nil end
		if #buf >= len then
			local m = buf:sub(1, len)
			local ssid = m:byte(11) * 16777216 + m:byte(12) * 65536 + m:byte(13) * 256 + m:byte(14)
			return m:byte(15), m:sub(17, len - 2), buf:sub(len + 1), m:byte(16), ssid
		end
	end
	return nil, nil, buf
end

-- 读一条完整消息（阻塞，最多到 deadline）；返回 msgtype, payload, newbuf
local function recv_msg(sock, buf, deadline)
	while true do
		local mt, payload, nb = pop_msg(buf)
		if mt then return mt, payload, nb end
		if deadline and os.time() >= deadline then return nil, nil, "timeout" end
		local d, err = sock:recv(4096)
		if not d then
			if not is_timeout(err) then return nil, nil, err or "recv error" end
		elseif #d == 0 then
			return nil, nil, "closed"
		else
			buf = buf .. d
		end
	end
end

-- ---------- 一次完整会话：AS → TCP → auth → keepalive 循环 ----------
-- 返回值：true = 正常跑过（或跑了一段时间），false = 没连上（外层退避）
local function run_once(gwid)
	local d, raw = as_access(gwid)
	if not d then
		log("AS access failed: %s", tostring(raw):sub(1, 160):gsub("%s+", " "))
		return false
	end
	local host, port, token = d.rc_host, tonumber(d.rc_port), d.token
	local key = type(d.key) == "string" and d.key or ""
	local aes_k, aes_iv = nil, nil
	if key ~= "" then aes_k, aes_iv = evp_bytes_to_key(key, 5) end
	local ka = tonumber(d.rc_keepalive_intvl) or KA_DEFAULT
	if ka < 5 or ka > 300 then ka = KA_DEFAULT end
	if type(host) ~= "string" or not port or type(token) ~= "string" then
		log("AS response missing fields")
		return false
	end
	log("AS ok: rc=%s:%d keepalive=%d", host, port, ka)

	local sock = nixio.socket("inet", "stream")
	if not sock then log("socket() failed"); return false end
	sock:setopt("socket", "rcvtimeo", 5)
	sock:setopt("socket", "sndtimeo", 5)
	if not sock:connect(host, port) then
		log("tcp connect %s:%d failed", host, port)
		sock:close()
		return false
	end

	-- 1) auth
	sock:send(build_msg(3, pb_str(1, gwid) .. pb_str(2, token) .. pb_int(3, ka)))
	local buf, authed = "", false
	local deadline = os.time() + 10
	while os.time() < deadline do
		local mt, payload, nb = recv_msg(sock, buf, deadline)
		if not mt then log("auth recv failed: %s", tostring(nb)); break end
		buf = nb
		if mt == 4 then
			local code = pb_get_varint(payload, 3)
			if code == 0 then authed = true else log("auth rejected code=%s", tostring(code)) end
			break
		end
	end
	if not authed then sock:close(); return false end
	log("rclink auth ok (online)")

	-- 2) keepalive loop
	local next_ping = os.time() + ka
	local last_cfg_check = os.time()
	local started = os.time()
	while true do
		if os.time() >= next_ping then
			sock:send(build_msg(1, "ping"))
			next_ping = os.time() + ka
		end
		sock:setopt("socket", "rcvtimeo", 2)
		local d2, err = sock:recv(4096)
		if d2 and #d2 > 0 then
			buf = buf .. d2
			while true do
				local mt, payload, nb, enc, ssid = pop_msg(buf)
				if not mt then break end
				buf = nb
				if mt == 2 then
					-- pong，正常
				elseif mt == 5 then
					-- 云发来的 rest ctrl 请求（RestCtrlReq{1: bytes req}，req 一般是 HTTP 请求）
					-- 云端 30 秒内收不到 RestCtrlResp 就会发 session-end 把会话踢掉 → 一定要回
					-- enc ~= 0 时 payload 是 AES-256-CBC（EVP_BytesToKey(sha1,5,无盐) 派生 key/iv，密钥=AS 返回的 key）
					local plain = payload
					if enc ~= 0 and aes_k then
						local ok, p = pcall(cbc_decrypt, aes_k, aes_iv, payload)
						if ok and p then plain = p else log("ctrl decrypt failed") end
					end
					local req = pb_get_bytes(plain, 1) or plain
					local txt = tostring(req):gsub("[^%g ]", ".")
					log("ctrl req: enc=%s ssid=%s len=%d text=%s", tostring(enc), tostring(ssid), #req, txt:sub(1, 400))
					-- 回一个通用 HTTP 200 JSON（RestCtrlResp{1: bytes resp}），按请求的 enc 加密回去
					local rb = '{"errno":0,"code":0,"message":"ok","data":{}}'
					local http = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
						.. #rb .. "\r\nConnection: close\r\n\r\n" .. rb
					local rp = pb_str(1, http)
					if enc ~= 0 and aes_k then
						local ok, c = pcall(cbc_encrypt, aes_k, aes_iv, rp)
						if ok and c then rp = c end
					end
					sock:send(build_msg(6, rp, ssid, enc))
					log("ctrl resp sent (ssid=%s enc=%s)", tostring(ssid), tostring(enc))
				elseif mt == 6 then
					log("ctrl resp: len=%d", #(payload or ""))
				elseif mt == 7 or mt == 8 then
					log("cloud asked disconnect (type %d)", mt)
					sock:close(); return true
				end
			end
		elseif err and not is_timeout(err) then
			log("rclink recv error: %s", tostring(err))
			break
		end
		if os.time() - last_cfg_check >= 10 then
			last_cfg_check = os.time()
			if not should_run() then log("config changed, exit"); sock:close(); os.exit(0) end
		end
	end
	sock:close()
	log("rclink session ended (ran %ds)", os.time() - started)
	return true
end

-- ---------- main ----------
local gwid = uci_get("cloud_gwid")
if gwid == "" or not should_run() then
	log("not configured (gwid=%s), exit", gwid)
	os.exit(0)
end
log("start, gwid=%s", gwid)
while true do
	if not should_run() then log("config changed, exit"); break end
	local ok = run_once(gwid)
	gwid = uci_get("cloud_gwid")
	if gwid == "" then break end
	-- 失败/刚断开：退避一下，别把 AS 打太勤（AS 会 403 限流）
	if ok then nixio.nanosleep(3, 0) else nixio.nanosleep(20, 0) end
end
os.exit(0)
