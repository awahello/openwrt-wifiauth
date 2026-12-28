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

local function build_msg(msgtype, payload, ssid)
	local body = string.char(0xa1, 1) .. u32be(18 + #payload) .. u32be(os.time() % 4294967296)
		.. u32be(ssid or 0) .. string.char(msgtype, 0) .. payload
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
					local req = pb_get_bytes(payload, 1) or payload
					local txt = tostring(req):gsub("[^%g ]", ".")
					log("ctrl req: enc=%s ssid=%s len=%d text=%s", tostring(enc), tostring(ssid), #req, txt:sub(1, 300))
					if enc == 0 then
						-- 回一个通用 HTTP 200 JSON（RestCtrlResp{1: bytes resp}）
						local rb = '{"errno":0,"code":0,"message":"ok","data":{}}'
						local http = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
							.. #rb .. "\r\nConnection: close\r\n\r\n" .. rb
						sock:send(build_msg(6, pb_str(1, http), ssid))
						log("ctrl resp sent (ssid=%s)", tostring(ssid))
					else
						log("ctrl req encrypted (enc=%s), not answered", tostring(enc))
					end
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
