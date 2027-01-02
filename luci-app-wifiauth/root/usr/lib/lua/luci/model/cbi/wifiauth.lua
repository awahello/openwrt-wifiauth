-- luci-app-wifiauth: 配置页（CBI，需要 luci-compat）
--
-- WiFi 认证设置页（纯本地认证）：
--   认证页外观 / 认证方式（密码·用户·试用·上网码·动态验证码 TOTP）/ 已认证设备 / 免认证 MAC（只认 MAC）
-- 设备免认证多选：view/wifiauth/picker.htm（点开弹窗勾选 → 保存后由 commit_handler 写进 bypass_mac）
-- 认证页图片（头像 / LOGO / 轮播图 / 背景图）：已取消自定义上传，固定使用内置带版权与官网的水印图片（见「认证页图片（固定内置）」）。
-- 动态验证码（TOTP）：密钥存 uci totp_secret（后台自动生成），本页展示 otpauth:// 链接和密钥、可重新生成。

local m, s, o

-- 读 wifiauth.main 下的 uci 值（列表值会以空格分隔返回）
local function uci_get(opt)
	local v = luci.sys.exec("uci -q get wifiauth.main." .. opt .. " 2>/dev/null | tr -d '\\n'")
	return v or ""
end

-- 读 uci 列表选项（返回数组；用游标 get_list，元素里带空格也不会被拆开）
local function cfg_list(opt)
	local out = {}
	local ok, v = pcall(function()
		local c = luci.model.uci.cursor()
		if not c then return nil end
		return c:get_list("wifiauth", "main", opt)
	end)
	if ok and type(v) == "table" then
		for _, x in ipairs(v) do out[#out + 1] = tostring(x) end
	end
	return out
end

-- UTF-8 安全截断（不把中文等多字节字符切成半个；maxb 是字节数）
local function utf8_clip(s, maxb)
	if #s <= maxb then return s end
	local i, n = 1, #s
	while i <= n do
		local b = s:byte(i)
		local len = 1
		if b >= 0xF0 then len = 4 elseif b >= 0xE0 then len = 3 elseif b >= 0xC0 then len = 2 end
		if i + len - 1 > maxb then break end
		i = i + len
	end
	return s:sub(1, i - 1)
end

-- 清理免认证备注：控制字符 → 空格、压缩连续空白、去首尾空白、限长（最多 120 字节 / 约 40 个汉字）
local function clean_note(s)
	s = tostring(s or "")
	s = s:gsub("%c", " ")
	s = s:gsub("%s+", " ")
	s = s:gsub("^ ", ""):gsub(" $", "")
	return utf8_clip(s, 120)
end

-- bypass_name 列表（每项 "mac=备注"）→ { [mac]=备注 }
local function notes_map(list)
	local map = {}
	for _, ent in ipairs(list or {}) do
		local m, n = tostring(ent):match("^([0-9a-fA-F:]+)=(.*)$")
		if m and n and n ~= "" then map[m:lower()] = n end
	end
	return map
end

-- 当前配置里的免认证备注（给页面显示用：读的是已落盘的 uci 配置）
local function bypass_notes()
	return notes_map(cfg_list("bypass_name"))
end

-- HTML 属性转义（预览图 URL / 文本）
local function attr(s)
	s = tostring(s or "")
	s = s:gsub("&", "&amp;"):gsub('"', "&quot;"):gsub("<", "&lt;"):gsub(">", "&gt;")
	return s
end

-- 支持的认证方式（和 portal CGI、wifiauth.config 保持同步；一键/倒计时/手机认证已删除）
local METHOD_LABEL = {
	["password"] = "密码认证", userpass = "用户认证", trial = "试用认证",
	voucher = "上网码认证", totp = "动态验证码"
}

-- 生成 32 位 base32（A-Z2-7）随机密钥（TOTP 用；和 wifiauth.sh 的 wf_totp_gen 同款）
local function gen_totp_secret()
	local s = luci.sys.exec("tr -dc 'A-Z2-7' < /dev/urandom 2>/dev/null | head -c 32")
	s = (s or ""):gsub("%s", "")
	if #s >= 16 then return s end
	return nil
end

-- 动态验证码（TOTP）信息块：密钥 + otpauth:// 链接 + 使用说明
local function totp_html()
	local sec = uci_get("totp_secret"):gsub("%s", "")
	local iss = uci_get("totp_issuer"):gsub("[^%w%._%-]", "")
	if iss == "" then iss = "wifiauth" end
	if sec == "" or not sec:match("^[A-Z2-7]+$") or #sec < 16 then
		return '<span class="wf-dim">尚未生成密钥：点「保存并应用」或启用服务后由后台自动生成。</span>'
	end
	local uri = "otpauth://totp/" .. iss .. ":wifi?secret=" .. sec .. "&issuer=" .. iss
		.. "&algorithm=SHA1&digits=6&period=30"
	return '<div class="wf-note">'
		.. '<div>用验证器 App（Google Authenticator / Microsoft Authenticator / 1Password 等）添加账号：</div>'
		.. '<div>· 手动输入密钥：<code style="user-select:all">' .. attr(sec) .. '</code></div>'
		.. '<div>· 或导入 otpauth 链接（点一下全选复制）：<br>'
		.. '<input type="text" readonly value="' .. attr(uri) .. '" onclick="this.select()" '
		.. 'style="width:100%;font-family:monospace;font-size:12px;padding:4px 6px;box-sizing:border-box"></div>'
		.. '<div class="wf-dim">认证页选「动态验证码」，输入 App 里显示的 6 位动态码（每 30 秒变一次，允许 ±30 秒误差）。</div>'
		.. '</div>'
end

-- 当前 LAN 设备列表（DHCP 租约 + ARP）: { {ip=, mac=, name=}, ... }
local function get_devices()
	local list = {}
	local out = luci.sys.exec("/usr/share/wifiauth/wf_devices.sh 2>/dev/null") or ""
	for line in out:gmatch("[^\n]+") do
		local ip, mac, name = line:match("^(%S+)%s+(%S+)%s*(.*)$")
		if ip and mac then
			list[#list + 1] = { ip = ip, mac = mac, name = name or "" }
		end
	end
	return list
end

-- 当前 LAN 接口的 IPv4（给「认证页预览」用）
local function lan_ip()
	local iface = uci_get("lan_iface")
	if iface == "" then iface = "br-lan" end
	local out = luci.sys.exec("ip -4 addr show dev " .. iface .. " 2>/dev/null | sed -n 's/^ *inet \\([0-9.]*\\)\\/.*/\\1/p' | head -n1")
	return (out or ""):gsub("%s+", "")
end

-- 认证页域名（固定值，后台只读不可改）：与 wifiauth.sh 的 WF_FIXED_PORTAL_HOST 保持一致
--   后台界面只显示、不提供输入框；提交表单时也强制写回这个值，防止旧配置或手动改 uci 后跑偏
local FIXED_PORTAL_HOST = "wifiauth.akkdiy.cn"
-- 认证成功后跳转地址（固定值，后台只读不可改）：与 wifiauth.sh 的 WF_FIXED_REDIRECT_URL 保持一致
local FIXED_REDIRECT_URL = "https://www.akkdiy.cn"
-- 开启插件（enabled=1）必须启用「密码认证（固定密码）password」，否则不允许开启：
--   防止全部认证方式失效（例如只启用 TOTP 或卡密）后管理员自己也无法认证上网、进不了后台。
--   认证方式 token / uci 选项名都是 password；密码留空或没设时用默认密码 admin（与 wifiauth.config、认证页 CGI 一致）
local REQUIRED_METHOD = "password"
local DEFAULT_PASS = "admin"
-- 保存时因「开启但没启用密码认证」被强制关闭的提示：写 /tmp 标记文件，页面下次以 GET 打开时显示一次并删除
local NOTICE_FILE = "/tmp/wifiauth_luci_notice"

-- 是否隐藏端口号（uci portal_port80=1）：认证页对外地址改用 80 端口 + 根路径（http://<域名>/，不带 :18080 也不带 /cgi-bin/portal）
local function port80_on()
	return uci_get("portal_port80") == "1"
end

-- 认证页对外地址（预览链接 / 认证页里的绝对地址）：域名固定用 FIXED_PORTAL_HOST（wifiauth.akkdiy.cn）；
-- portal_port80=1 时不带端口（走 80），否则带 :portal_port
local function portal_base()
	local host = FIXED_PORTAL_HOST
	if port80_on() then return "http://" .. host end
	local port = uci_get("portal_port")
	if port == "" then port = "18080" end
	return "http://" .. host .. ":" .. port
end

-- ============================================================================
-- 已认证设备列表（本地模拟）：nft 的 auth 集合（真实状态） + /tmp/wifiauth/authdb（方式/用户/主机名）
-- ============================================================================
local function nft_auth_list()
	local list, seen = {}, {}
	local out = luci.sys.exec("nft list set inet wifiauth auth 2>/dev/null") or ""
	for piece in out:gmatch("[^,]+") do
		local mac = piece:match("([0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F])")
		if mac then
			mac = mac:lower()
			local exp = piece:match("expires%s+([0-9a-zA-Z]+)")
			if not seen[mac] then
				seen[mac] = true
				list[#list + 1] = { mac = mac, exp = exp or "" }
			end
		end
	end
	return list
end

-- 三层（IP）已认证客户端：nft 的 auth_ip 集合（wg0 / tailscale0 这类没有 MAC 的隧道接口进来的设备）
local function nft_auth_ip_list()
	local list, seen = {}, {}
	local out = luci.sys.exec("nft list set inet wifiauth auth_ip 2>/dev/null") or ""
	local body = out:match("elements%s*=%s*{(.*)}") or ""
	for piece in body:gmatch("[^,]+") do
		local ip = piece:match("^%s*(%d+%.%d+%.%d+%.%d+)")
		if ip and not seen[ip] then
			seen[ip] = true
			list[#list + 1] = { ip = ip, exp = piece:match("expires%s+([0-9a-zA-Z]+)") or "" }
		end
	end
	return list
end

-- /tmp/wifiauth/authdb：mac|ip|方式|用户|过期时间戳(0=永久)|主机名|认证时间
--   （三层客户端的 key 是 "ip:<IP>"，见 portal CGI 的 wf_client_pass）
local function authdb()
	local db = {}
	local f = io.open("/tmp/wifiauth/authdb", "r")
	if not f then return db end
	for line in f:lines() do
		local mac, ip, method, user, exp, hn = line:match("^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)")
		if mac then
			db[mac:lower()] = { ip = ip, method = method, user = user, exp = tonumber(exp) or 0, host = hn }
		end
	end
	f:close()
	return db
end

-- DHCP 租约：mac → { ip, host }
local function leases()
	local t = {}
	local f = io.open("/tmp/dhcp.leases", "r")
	if not f then return t end
	for line in f:lines() do
		local _, mac, ip, hn = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
		if mac then
			t[mac:lower()] = { ip = ip, host = (hn ~= "*" and hn or "") }
		end
	end
	f:close()
	return t
end

local function authed_html()
	local list, iplist = nft_auth_list(), nft_auth_ip_list()
	if #list == 0 and #iplist == 0 then
		return '<span class="wf-dim">当前没有已认证的设备（认证页认证成功的设备会出现在这里，可取消认证 / 单独设置过期时间）</span>'
	end
	local db, ls = authdb(), leases()
	local method_label = METHOD_LABEL
	-- authdb 里一条记录的「认证方式 · 用户」显示文字
	local function who_label(d)
		local ml = method_label[d.method or ""] or (d.method or "")
		if d.user and d.user ~= "" then return (ml ~= "" and (ml .. " · ") or "") .. d.user end
		return ml ~= "" and ml or "-"
	end
	local h = '<table style="width:100%;border-collapse:collapse;font-size:13px">'
		.. '<tr style="text-align:left"><th>IP</th><th>MAC / 主机名</th><th>认证方式 / 用户</th><th>剩余有效期</th><th>操作</th></tr>'
	-- 二层（br-lan）已认证设备：按 MAC
	for _, e in ipairs(list) do
		local d = db[e.mac] or {}
		local l = ls[e.mac] or {}
		local ip = (d.ip and d.ip ~= "" and d.ip) or l.ip or "-"
		local host = (d.host and d.host ~= "" and d.host) or l.host or ""
		local who = who_label(d)
		local rem = (e.exp ~= "" and e.exp) or "永久"
		local san = e.mac:gsub(":", "-")
		local del_btn = '<button type="submit" class="btn cbi-button cbi-button-remove" name="cbid.wifiauth.main.auth_op" value="del|' .. e.mac
			.. '" onclick="return confirm(\'确定取消该设备的认证？取消后它需要重新打开认证页认证\')">取消认证</button>'
		local set_btn = '<input type="text" name="cbid.wifiauth.main.auth_min_' .. san .. '" placeholder="分钟" style="width:52px" inputmode="numeric"> '
			.. '<button type="submit" class="btn cbi-button" name="cbid.wifiauth.main.auth_op" value="set|' .. e.mac .. '">设置过期</button>'
		h = h .. '<tr>'
			.. '<td>' .. attr(ip) .. '</td>'
			.. '<td>' .. attr(e.mac) .. (host ~= "" and ('<div class="wf-dim">' .. attr(host) .. '</div>') or '') .. '</td>'
			.. '<td>' .. attr(who) .. '</td>'
			.. '<td>' .. attr(rem) .. '</td>'
			.. '<td>' .. del_btn .. ' ' .. set_btn .. '</td>'
			.. '</tr>'
	end
	-- 三层（IP）已认证设备：wg0 / tailscale0 这类隧道接口进来、没有 MAC 的客户端（authdb key = "ip:<IP>"）
	for _, e in ipairs(iplist) do
		local d = db["ip:" .. e.ip] or {}
		local who = who_label(d)
		local rem = (e.exp ~= "" and e.exp) or "永久"
		local san = "ip_" .. e.ip:gsub("%.", "-")
		local del_btn = '<button type="submit" class="btn cbi-button cbi-button-remove" name="cbid.wifiauth.main.auth_op" value="delip|' .. e.ip
			.. '" onclick="return confirm(\'确定取消该设备的认证？取消后它需要重新打开认证页认证\')">取消认证</button>'
		local set_btn = '<input type="text" name="cbid.wifiauth.main.auth_min_' .. san .. '" placeholder="分钟" style="width:52px" inputmode="numeric"> '
			.. '<button type="submit" class="btn cbi-button" name="cbid.wifiauth.main.auth_op" value="setip|' .. e.ip .. '">设置过期</button>'
		h = h .. '<tr>'
			.. '<td>' .. attr(e.ip) .. '</td>'
			.. '<td><span class="wf-dim">三层客户端（隧道）</span></td>'
			.. '<td>' .. attr(who) .. '</td>'
			.. '<td>' .. attr(rem) .. '</td>'
			.. '<td>' .. del_btn .. ' ' .. set_btn .. '</td>'
			.. '</tr>'
	end
	h = h .. '</table><div class="wf-dim" style="margin-top:6px">「设置过期」填分钟数（0 或留空 = 永久）；「取消认证」后该设备会被踢下线，下次打开网页会重新弹认证页。</div>'
	return h
end

-- 「免认证 MAC · 设备名称 / 备注」表：
--   每个免认证 MAC 一行：MAC | 当前识别到的设备（DHCP 租约/ARP 的主机名 + IP）| 可编辑备注（uci bypass_name）
--   备注输入框 name = cbid.wifiauth.main.bypass_note_<MAC 冒号换横线>，保存并应用时由 commit_handler 写入 bypass_name。
local function bypass_html()
	local macs = {}
	for mac in uci_get("bypass_mac"):gmatch("%x%x:%x%x:%x%x:%x%x:%x%x:%x%x") do
		macs[#macs + 1] = mac:lower()
	end
	if #macs == 0 then
		return '<span class="wf-dim">还没有免认证 MAC：在上面「免认证 MAC」里添加，或用「选择设备加入免认证」弹窗勾选。</span>'
	end
	-- 当前 LAN 设备（自己写一个 mac → device 映射，避免重复名/大小写问题）
	local devs = {}
	for _, d in ipairs(get_devices()) do
		local dm = tostring(d.mac or ""):lower()
		if dm ~= "" and not devs[dm] then
			devs[dm] = { ip = tostring(d.ip or ""), name = tostring(d.name or "") }
		end
	end
	local notes = bypass_notes()
	local h = '<table style="width:100%;border-collapse:collapse;font-size:13px">'
		.. '<tr style="text-align:left"><th>MAC</th><th>当前识别到的设备</th><th>备注 / 设备名称（可改，保存后生效）</th></tr>'
	for _, mac in ipairs(macs) do
		local d = devs[mac]
		local auto = "未识别（不在线，或设备没上报名称）"
		if d then
			local nm = (d.name ~= "" and d.name ~= "*") and d.name or ""
			local ip = d.ip
			if nm ~= "" and ip ~= "" then auto = nm .. "（" .. ip .. "）"
			elseif nm ~= "" then auto = nm
			elseif ip ~= "" then auto = "未命名设备（" .. ip .. "）" end
		end
		local san = mac:gsub(":", "-")
		local val = notes[mac] or ""
		local ph = (d and d.name ~= "" and d.name ~= "*" and d.name) or "如：客厅电视"
		h = h .. '<tr>'
			.. '<td style="font-family:monospace;white-space:nowrap">' .. attr(mac) .. '</td>'
			.. '<td>' .. attr(auto) .. '</td>'
			.. '<td><input type="text" name="cbid.wifiauth.main.bypass_note_' .. san .. '" value="' .. attr(val)
			.. '" placeholder="' .. attr(ph) .. '" maxlength="40" style="width:170px" autocomplete="off"></td>'
			.. '</tr>'
	end
	h = h .. '</table><div class="wf-dim" style="margin-top:6px">「备注」只用于后台辨认设备，不影响认证规则；留空保存 = 清除备注。改完点「保存并应用」生效。</div>'
	return h
end

-- 「上网码认证 · 卡密列表」表（手动生成 1 / 3 / 7 天）：
--   uci vouchers 每项格式 "上网码:天数"（老条目没有 :天数 按 1 天算；用过的卡密认证成功后 CGI 自动删）
--   「生成 X 天」「删除」按钮提交表单 → commit_handler 按 voucher_gen / voucher_del 处理并入盘（不用再点保存）
local function voucher_html()
	local list = cfg_list("vouchers")
	local gen = '<div style="margin-bottom:8px;display:flex;gap:8px;flex-wrap:wrap;align-items:center">'
		.. '<span>手动生成上网码：</span>'
	for _, d in ipairs({ 1, 3, 7 }) do
		gen = gen .. '<button type="submit" class="btn cbi-button cbi-button-add" name="cbid.wifiauth.main.voucher_gen" value="' .. d
			.. '">生成 ' .. d .. ' 天上网码</button>'
	end
	gen = gen .. '</div>'
	if #list == 0 then
		return gen .. '<span class="wf-dim">还没有上网码：点上面对应天数的按钮生成（有效期从认证成功开始算，1 天 = 24 小时）。</span>'
	end
	local h = gen .. '<table style="width:100%;border-collapse:collapse;font-size:13px">'
		.. '<tr style="text-align:left"><th>上网码（一次性）</th><th>有效期（从认证成功开始算）</th><th>操作</th></tr>'
	for _, ent in ipairs(list) do
		ent = tostring(ent)
		local code, days = ent:match("^([^:]+):([0-9]+)$")
		if not code then code, days = ent, "1" end
		local del = '<button type="submit" class="btn cbi-button cbi-button-remove" name="cbid.wifiauth.main.voucher_del" value="' .. attr(ent)
			.. '" onclick="return confirm(\'确定删除这个上网码？\')">删除</button>'
		h = h .. '<tr>'
			.. '<td style="font-family:monospace;white-space:nowrap;user-select:all">' .. attr(code) .. '</td>'
			.. '<td>' .. attr(days) .. ' 天</td>'
			.. '<td>' .. del .. '</td>'
			.. '</tr>'
	end
	h = h .. '</table><div class="wf-dim" style="margin-top:6px">上网码只能用一次：认证成功后自动从列表删除；点「生成」/「删除」会立即保存，不用再点「保存并应用」。</div>'
	return h
end

-- 已经免认证的 MAC 集合（弹窗里给这些设备打「已免认证」标记）
local bypassed = {}
for mac in uci_get("bypass_mac"):gmatch("%x%x:%x%x:%x%x:%x%x:%x%x:%x%x") do
	bypassed[mac:lower()] = true
end

-- 当前启用的认证方式（auth_methods 列表；老配置没有这个字段 → 默认密码认证；已删除的方式自动过滤掉）
-- 注意：uci 空值等于删字段，所以「一个都不启用」存的是特殊值 none
local cur_methods = uci_get("auth_methods")
if cur_methods == "none" then
	cur_methods = ""
elseif cur_methods == "" then
	cur_methods = "password"
else
	local kept = {}
	for tok in cur_methods:gmatch("%S+") do
		if METHOD_LABEL[tok] then kept[#kept + 1] = tok end
	end
	cur_methods = table.concat(kept, " ")
end

m = Map("wifiauth", translate("WiFi 认证"),
	translate("本地无线认证（captive portal）：没认证、也不在免认证 MAC 名单里的设备只能打开认证页（自动弹窗），不能用网；认证通过或免认证 MAC 才放行上网。只建自己的 nft 表，不动 fw4、不动 network、不动主 dnsmasq。"))

-- ========== 基本设置 ==========
s = m:section(TypedSection, "wifiauth", translate("基本设置"))
s.anonymous = true
s.addremove = false

o = s:option(Flag, "enabled", translate("启用"))
o.default = "0"
o.rmempty = false
o.description = translate("开启前必须启用下面的「密码认证（固定密码）」；否则保存时会自动关闭「启用」并提示（避免全部认证方式失效，导致无法登录后台）。")

-- 上次保存被强制关闭「启用」时的提示（警告条）：只在下一次 GET 打开页面时显示一次并删除标记文件
o = s:option(DummyValue, "_enable_notice", " ")
o.rawhtml = true
o.value = function()
	local method = ""
	pcall(function()
		method = (luci.http.getenv and luci.http.getenv("REQUEST_METHOD")) or os.getenv("REQUEST_METHOD") or ""
	end)
	if method ~= "GET" then return "" end
	local f = io.open(NOTICE_FILE, "r")
	if not f then return "" end
	local msg = f:read("*a") or ""
	f:close()
	os.remove(NOTICE_FILE)
	if msg == "" then return "" end
	return '<div class="alert-message warning" style="margin:4px 0;padding:8px 12px;line-height:1.6">' .. attr(msg) .. '</div>'
end

local ifaces = {}
for n in luci.sys.exec("ls /sys/class/net 2>/dev/null"):gmatch("%S+") do
	if n ~= "lo" then ifaces[#ifaces + 1] = n end
end

o = s:option(ListValue, "lan_iface", translate("LAN 接口（自动列出当前网卡）"))
o.default = "br-lan"
for _, n in ipairs(ifaces) do o:value(n) end
if #ifaces == 0 then o:value("br-lan") end
o.rmempty = false

-- 只对 LAN 接口生效（默认开）：只认证从 lan_iface（br-lan，含接在 LAN 上的 WiFi AP 客户端）进来的设备；
-- WireGuard / Tailscale 等隧道接口完全不拦截、不劫持 DNS、不写 nft 规则 → 走 VPN 访问内网设备和路由器后台（LuCI）不受影响
-- （rmempty=false：保存时始终显式写入 1/0，不会被 LuCI 当成默认值删掉）
o = s:option(Flag, "lan_only", translate("只对 LAN 接口生效（不影响 WG / Tailscale 访问内网）"),
	translate("勾选（默认）：wifiauth 只对 LAN 接口（上面的接口，默认 br-lan，含接在 LAN 上的 WiFi AP 客户端）的设备生效；WireGuard / Tailscale 等隧道接口不拦截、不劫持 DNS，走 VPN 访问内网设备、SSH 和路由器后台（LuCI）完全不受影响。取消勾选：把 wg* / tailscale* 隧道也纳入认证（按 IP 认证，见下面的「附加三层接口」）。"))
o.default = "1"
o.rmempty = false

-- 三层隧道接口（wg0 / tailscale0 …）：只有关掉「只对 LAN 接口生效」后才起作用；这类客户端没有 MAC，按 IP 认证
-- 留空 = 自动检测（有 IPv4 的 wg* / tailscale*，不选默认路由网卡）；none = 不处理任何隧道
o = s:option(Value, "lan_extra", translate("附加三层接口（WG / Tailscale 隧道，仅关闭「只对 LAN 接口生效」时有效）"),
	translate("仅当取消勾选上面的「只对 LAN 接口生效」时才生效。留空 = 自动（有 IPv4 的 wg* / tailscale*；wg 当 WAN 用时不会选它）；填接口名（空格分隔，如 wg0）只处理这些；填 none = 不处理隧道。"))
o.rmempty = true

o = s:option(Value, "portal_port", translate("认证页端口"))
o.default = "18080"
o.datatype = "port"
o.rmempty = false

-- 认证页域名：固定为 FIXED_PORTAL_HOST（wifiauth.akkdiy.cn），后台只读显示、不能修改
--   wifiauth.sh 启动时会在主 dnsmasq 加一条本地 A 记录 wifiauth.akkdiy.cn → <lan_ip>（已认证设备也能解析、能退出登录）；卸载时删掉
o = s:option(DummyValue, "portal_host", translate("认证页域名"))
o.rawhtml = true
o.value = function()
	return '<span style="font-weight:600">' .. attr(FIXED_PORTAL_HOST) .. '</span>'
		.. ' <span class="wf-dim">（固定域名，不可修改；未认证跳转、退出登录、认证页预览都用它，路由器自动把它解析到本机）</span>'
end

-- 隐藏端口号（可选）：认证页对外地址改用 80 端口 + 根路径 http://<域名>/
--   未认证设备：nft 把 80 端口重定向到 portal_port（URL 不变）；认证页 uhttpd 把 / 交给 CGI（-E /cgi-bin/portal）
--   已认证设备：主 uhttpd 的 /www/cgi-bin/portal 转发脚本给认证页 CGI（退出登录 / 预览用）；不改 LuCI 的 80 端口
--   页面里表单 action 用 /，站内图片用根路径 /wifiauth-img/...（不带端口）；页面、图片、表单全都走 80 端口，地址栏和页面源码都不显示端口号和 /cgi-bin/portal
o = s:option(Flag, "portal_port80", translate("隐藏端口号和路径（地址只显示 http://域名/）"),
	translate("勾选后认证页地址变成 http://wifiauth.akkdiy.cn/（不带 :端口号，也不带 /cgi-bin/portal）；页面、图片、继续上网/退出登录链接全部走 80 端口和根路径，地址栏始终只显示 http://wifiauth.akkdiy.cn/。不改动 LuCI 管理端口。勾选后已认证设备直接打开 http://wifiauth.akkdiy.cn/ 仍停在认证页（已认证 / 继续上网 / 退出登录，不再跳 LuCI）；管理员用 http://<路由器IP>/ 打开后台会自动跳到 /cgi-bin/luci/，不受影响；停用或卸载时自动恢复主 uhttpd 的 index_page。"))
o.default = "1"
o.rmempty = false

o = s:option(Value, "dns_port", translate("DNS 劫持端口"))
o.default = "15353"
o.datatype = "port"
o.rmempty = false

o = s:option(Value, "session_timeout", translate("兜底认证有效期（秒，0 = 永久）"),
	translate("只作兜底（未知方式 / 老配置）。各认证方式用各自的有效期：密码认证（默认 180 天）、用户认证（默认 1 天，可按账号单独设）、动态验证码（默认 0.5 天）、试用认证（默认 300 秒 = 5 分钟）、上网码（按卡密天数）"))
o.default = "3600"
o.datatype = "uinteger"
o.rmempty = false

-- ========== 认证页外观 ==========
s = m:section(TypedSection, "wifiauth", translate("认证页外观"))
s.anonymous = true
s.addremove = false

o = s:option(DummyValue, "_page_preview", translate("认证页预览"))
o.rawhtml = true
o.value = function()
	local base = portal_base()
	-- 可点击的预览地址：隐藏模式下用根路径 http://<域名>/（主 uhttpd 的 index_page 交给认证页 CGI，地址栏不出现 /cgi-bin/portal）；
	-- 非隐藏模式仍是 http://<域名>:<portal_port>/cgi-bin/portal
	local link = base .. "/cgi-bin/portal"
	if port80_on() then link = base .. "/" end
	-- 页面显示给用户看的认证页地址：隐藏模式下是 http://<域名>/
	local shown = link
	if port80_on() then shown = base .. "/" end
	return '<a href="' .. attr(link) .. '" target="_blank" rel="noopener">打开认证页预览 ↗</a>'
		.. ' <span class="wf-dim">' .. attr(shown) .. '（手机连上 WiFi 会自动弹出这个页面）</span>'
end

o = s:option(Value, "page_title", translate("页面标题（头像旁显示的名称）"))
o.default = "WiFi 认证"
o.rmempty = true

o = s:option(Value, "page_contact", translate("联系方式"))
o.placeholder = "www.akkdiy.cn"
o.rmempty = true

o = s:option(TextValue, "page_intro", translate("简介"))
o.rows = 3
o.rmempty = true

-- 头像 / LOGO / 轮播图 / 背景图已取消自定义：固定使用内置带版权与官网（© 2026 AWA · www.akkdiy.cn）的图片
o = s:option(DummyValue, "_brand_assets", translate("认证页图片（固定内置）"))
o.rawhtml = true
o.value = function()
	local function im(src, style)
		local url = "/wifiauth-img/" .. tostring(src):gsub("^/img/", "")
		return '<img src="' .. attr(url) .. '" alt="" style="' .. style
			.. ';object-fit:cover;vertical-align:middle;border:1px solid #e5e7eb;background:#f1f5f9">'
	end
	return '<div style="display:flex;gap:16px;align-items:flex-end;flex-wrap:wrap">'
		.. '<div>' .. im("/img/default-avatar.svg", "width:56px;height:56px;border-radius:50%") .. '<div class="wf-dim">头像</div></div>'
		.. '<div>' .. im("/img/default-carousel.svg", "width:150px;height:84px;border-radius:8px") .. '<div class="wf-dim">轮播图</div></div>'
		.. '<div>' .. im("/img/default-bg.svg", "width:57px;height:84px;border-radius:8px") .. '<div class="wf-dim">背景图</div></div>'
		.. '</div><div class="wf-dim">已取消自定义头像 / LOGO / 轮播图 / 背景图，统一使用上面这些内置图片（已加版权与官网 © 2026 AWA · www.akkdiy.cn），不能上传替换。</div>'
end

-- 认证成功后跳转地址：固定为 FIXED_REDIRECT_URL（https://www.akkdiy.cn），后台只读显示、不能修改
--   认证页「继续上网 →」/ 免认证设备点按钮都走同源 action=go，由 CGI 302 到该地址（CGI 只认 WF_FIXED_REDIRECT_URL）
o = s:option(DummyValue, "redirect_url", translate("认证成功后跳转至"))
o.rawhtml = true
o.value = function()
	return '<span style="font-weight:600">' .. attr(FIXED_REDIRECT_URL) .. '</span>'
		.. ' <span class="wf-dim">（固定地址，不可修改；认证成功后「继续上网 →」统一跳转到官网）</span>'
end

-- ========== 认证方式（全部本地判定） ==========
s = m:section(TypedSection, "wifiauth", translate("认证方式"))
s.anonymous = true
s.addremove = false

o = s:option(MultiValue, "auth_methods", translate("启用的认证方式（可多选，认证页按顺序出按钮）"))
o:value("password", translate("密码认证（固定密码）"))
o:value("userpass", translate("用户认证（账号 + 密码）"))
o:value("totp", translate("动态验证码认证（TOTP：验证器 App 的 6 位动态码）"))
o:value("trial", translate("试用认证（限时试用）"))
o:value("voucher", translate("上网码认证（一次性卡密）"))
o.default = cur_methods
o.rmempty = true
o.write = function(self, section, value) return true end
-- luci-compat(25.12) 下 uci:get 对 list 选项返回 table，mvalue.htm 的 imatch 只拿到第一个值 →
-- 这里直接返回 uci 命令行的空格分隔字符串（imatch 按空白切），保证多选回显正确
o.cfgvalue = function(self, section)
	local v = uci_get("auth_methods")
	if v ~= "" and v ~= "none" then return v end
	return cur_methods
end
o.description = translate("选中的方式都会出现在认证页「选择联网方式」里，用户自己点。一键认证 / 倒计时认证 / 手机认证已移除；动态验证码（TOTP）用验证器 App 里的 6 位动态码认证，密钥和 otpauth 链接见下面。开启插件（启用）时必须启用「密码认证（固定密码）」，取消它会被自动关闭「启用」。")

o = s:option(Value, "password", translate("密码认证 · 认证密码"))
o.password = true
o.rmempty = true
o.description = translate("开启插件必须启用「密码认证（固定密码）」。留空 = 使用默认密码 admin；启用后请尽快改成自己的密码。")

o = s:option(Value, "pass_timeout", translate("密码认证 · 认证有效期（秒）"),
	translate("用「密码认证（固定密码）」登录成功后放行多久；默认 15552000 秒 = 180 天；0 = 永久（直到退出登录或被管理员取消认证）。留空也按 180 天算"))
o.default = "15552000"
o.datatype = "uinteger"
o.rmempty = true

o = s:option(DynamicList, "users", translate("用户认证 · 账号列表（可在每行末尾单独设有效期）"),
	translate("每行一个「账号:密码」或「账号:密码:有效期」，例：admin:123456 或 vip:abcdef:30d。有效期可写 30d（天）、12h（小时）、30m（分钟）、纯数字（秒）、0 = 永久；不写有效期 = 用下面的默认有效期（1 天）。每个账号单独的设置优先"))
o.rmempty = true

o = s:option(Value, "userpass_timeout", translate("用户认证 · 默认有效期（秒）"),
	translate("账号行末尾没写有效期时用这个；默认 86400 秒 = 24 小时（1 天）；0 = 永久（直到退出登录或被管理员取消认证）。留空也按 1 天算"))
o.default = "86400"
o.datatype = "uinteger"
o.rmempty = true

o = s:option(Value, "trial_timeout", translate("试用认证 · 试用时长（秒）"))
o.default = "300"
o.description = translate("试用认证放行多久；默认 300 秒 = 5 分钟；0 = 永久")
o.datatype = "uinteger"
o.rmempty = true

o = s:option(Flag, "trial_once", translate("试用认证 · 每台设备只能试用一次"))
o.default = "1"
o.rmempty = false

o = s:option(DummyValue, "_voucher_list", translate("上网码认证 · 卡密列表（手动生成 1 / 3 / 7 天）"))
o.rawhtml = true
o.value = function() return voucher_html() end

o = s:option(Value, "totp_timeout", translate("动态验证码 · 认证有效期（秒）"),
	translate("用动态验证码（TOTP）登录成功后放行多久；默认 43200 秒 = 0.5 天（12 小时）；0 = 永久（直到退出登录或被管理员取消认证）。留空也按 0.5 天算"))
o.default = "43200"
o.datatype = "uinteger"
o.rmempty = true

o = s:option(Value, "totp_issuer", translate("动态验证码 · 验证器里显示的名称（issuer）"),
	translate("字母、数字和 . _ -，默认 wifiauth；改完保存后 otpauth 链接会跟着变"))
o.default = "wifiauth"
o.rmempty = true

o = s:option(DummyValue, "_totp_info", translate("动态验证码 · 当前密钥 / otpauth 链接"))
o.rawhtml = true
o.value = function() return totp_html() end

o = s:option(Flag, "totp_regen", translate("重新生成动态验证码密钥"),
	translate("勾选后点「保存并应用」：旧密钥立即作废，需在验证器 App 里重新添加新的密钥 / otpauth 链接"))
o.rmempty = true
o.write = function(self, section, value) return true end

-- ========== 已认证设备 ==========
-- 显示当前已认证的 IP / MAC / 认证方式 / 用户 / 剩余有效期；可「取消认证」（设备需重新认证）和「设置过期时间」
-- 注意：这些按钮会提交整个表单（= 保存），commit_handler 里按 auth_op 处理，且没改配置时不重启服务
s = m:section(TypedSection, "wifiauth", translate("已认证设备"))
s.anonymous = true
s.addremove = false

o = s:option(DummyValue, "_authed_list", translate("已认证设备（IP / MAC / 用户）"))
o.rawhtml = true
o.value = function() return authed_html() end

o = s:option(Flag, "ios_mac_inherit", translate("iPhone 私有地址轮换免重认证"),
	translate("iOS 18「轮换」私有无线局域网地址后 MAC 会变；开启后：新 MAC 的 DHCP 主机名如果和某个还在认证中的设备一样，自动把认证继承给新 MAC（沿用剩余有效期），iPhone 就不会一直弹认证页。关掉 = 换 MAC 就要重新认证。"))
o.default = "1"
o.rmempty = false

-- ========== 免认证设置（只看 MAC：免认证 MAC 白名单） ==========
s = m:section(TypedSection, "wifiauth", translate("免认证设置"))
s.anonymous = true
s.addremove = false

o = s:option(Value, "pick_devices", translate("选择设备加入免认证（弹窗多选）"))
o.description = translate("点「选择设备…」→ 弹窗里勾选（可多选）→ 确定 → 保存并应用：自动把它的 MAC 加进「免认证 MAC」。免认证只认 MAC，不再有 IP / 域名白名单。")
o.rmempty = true
o.template = "wifiauth/picker"
o.devices = get_devices()
o.bypassed = bypassed
-- 不存 uci：值只在表单里，保存时由 commit_handler 读出来写进 bypass_mac
o.write = function(self, section, value) return true end

o = s:option(DynamicList, "bypass_mac", translate("免认证 MAC"),
	translate("这些 MAC 不用认证直接上网（例：aa:bb:cc:dd:ee:ff）；不在列表里又没认证的设备只能看认证页，不能用网。设备名称 / 备注写在下面表格里"))

o = s:option(DummyValue, "_bypass_notes", translate("免认证 MAC · 设备名称 / 备注"))
o.rawhtml = true
o.value = function() return bypass_html() end

-- ========== 关于 / 版权归属 ==========
-- 作者 / 版权 / GitHub 地址（只显示，不写 uci）
s = m:section(TypedSection, "wifiauth", translate("关于 / 版权归属"))
s.anonymous = true
s.addremove = false

o = s:option(DummyValue, "_about", translate("作者 / 版权 / GitHub"))
o.rawhtml = true
o.value = function()
	return '<div class="wf-note">'
		.. '作者：<b>AWA</b>　·　版权：© 2026 AWA　·　官网：<a href="https://www.akkdiy.cn" target="_blank" rel="noopener">www.akkdiy.cn</a><br>'
		.. 'GitHub：<a href="https://github.com/awahello/openwrt-wifiauth" target="_blank" rel="noopener">github.com/awahello/openwrt-wifiauth</a><br>'
		.. '<span class="wf-dim">许可：PolyForm Noncommercial License 1.0.0（仅限个人学习、研究等非商业用途）</span>'
		.. '</div>'
end

-- 保存后（Save / Save & Apply 都会走到）：把弹窗选中的设备写进免认证 MAC；维护 TOTP 密钥；清理遗留配置；重启服务
-- ⚠ 为什么用 commit_handler 而不是 on_after_commit：
--    1) 新版 LuCI(25.12) 的 uci 是 rpcd 会话暂存（ubus），命令行 `uci` 看不到表单刚提交的值；
--       所以统一用 luci.model.uci（self.uci）读写（23.05/24.10 是 libuci 游标，同一套 API 也适用）。
--    2) CBI 跑完 on_after_commit 后会再 parse 一遍表单（Node.parse(self,true)），会把表单里的旧
--       bypass_mac 重新写回去；commit_handler 在这之后才跑，这时候改的才是最终值。
m.commit_handler = function(self, state)
	local uci = self.uci
	local function fv(name)
		local v = luci.http.formvalue("cbid.wifiauth.main." .. name)
		if type(v) == "table" then v = v[1] end
		return type(v) == "string" and v or ""
	end

	-- ⓪ 认证方式多选：显式写入（一个都没选时写 none；不能删掉字段，否则 CGI 会回退默认密码认证）
	local VALID_METHODS = { ["password"] = true, userpass = true, totp = true, trial = true, voucher = true }
	local am_raw = luci.http.formvalue("cbid.wifiauth.main.auth_methods")
	local am_list = {}
	if type(am_raw) == "table" then
		for _, v in ipairs(am_raw) do if VALID_METHODS[tostring(v)] then am_list[#am_list + 1] = tostring(v) end end
	elseif type(am_raw) == "string" then
		for v in am_raw:gmatch("%S+") do if VALID_METHODS[v] then am_list[#am_list + 1] = v end end
	end
	local has_required = false
	for _, v in ipairs(am_list) do if v == REQUIRED_METHOD then has_required = true end end
	if #am_list > 0 then
		uci:set_list("wifiauth", "main", "auth_methods", am_list)
	else
		-- uci 空值 = 删字段（CGI 会回退默认密码认证）→ 写特殊值 none 表示「真的一个都不启用」
		uci:set("wifiauth", "main", "auth_methods", "none")
	end

	-- ⓪.1 开启插件必须启用「密码认证（固定密码）password」（默认密码 admin），否则不允许开启：
	--      例如只启用 TOTP / 卡密、或一个认证方式都没选时，一旦验证器丢失 / 卡密用完，管理员自己也无法认证上网、无法登录后台。
	--      没启用密码认证就把 enabled 强制改回 0，并写临时提示让下次打开页面显示一次。
	local force_change = false
	local en_raw = fv("enabled")
	local uci_en = uci:get("wifiauth", "main", "enabled")
	local want_enabled = (en_raw == "1") or (uci_en == "1")
	if want_enabled and not has_required then
		uci:set("wifiauth", "main", "enabled", "0")
		force_change = true
		pcall(function()
			local f = io.open(NOTICE_FILE, "w")
			if f then
				f:write("已自动关闭「启用」：开启 WiFi 认证必须启用「密码认证（固定密码）」，否则所有认证方式可能都失效，导致无法登录后台。请勾选「密码认证（固定密码）」后再开启。")
				f:close()
			end
		end)
		luci.sys.call("logger -t wifiauth 'LuCI: refused to enable wifiauth without fixed-password auth'")
	end

	-- ⓪.2 固定密码留空 / 没设时写入默认密码 admin（与 wifiauth.config、认证页 CGI 的默认值一致）
	local cur_pw = uci:get("wifiauth", "main", REQUIRED_METHOD)
	if type(cur_pw) ~= "string" or cur_pw == "" then
		local new_pw = fv(REQUIRED_METHOD)
		if new_pw == "" then new_pw = DEFAULT_PASS end
		uci:set("wifiauth", "main", REQUIRED_METHOD, new_pw)
		force_change = true
	end

	-- ⓪.4 认证页域名：锁定为 FIXED_PORTAL_HOST（wifiauth.akkdiy.cn），后台只读不可改
	--      不管表单提交什么都强制写回固定域名（旧配置/手动改过 uci 的也一并纠正）；改了会触发重启同步 DNS 记录
	if uci_get("portal_host") ~= FIXED_PORTAL_HOST then
		uci:set("wifiauth", "main", "portal_host", FIXED_PORTAL_HOST)
	end

	-- ⓪.41 认证成功后跳转地址：锁定为 FIXED_REDIRECT_URL（https://www.akkdiy.cn），后台只读不可改，提交时强制写回
	if uci_get("redirect_url") ~= FIXED_REDIRECT_URL then
		uci:set("wifiauth", "main", "redirect_url", FIXED_REDIRECT_URL)
	end

	-- ⓪.5 头像 / LOGO / 轮播图 / 背景图已取消自定义：清掉旧配置里遗留的字段
	--      （认证页 CGI 固定使用内置带版权与官网的水印图片，不再读这些字段）
	for _, k in ipairs({ "avatar", "logo", "bg_image", "carousel", "clear_avatar", "clear_logo", "clear_bg", "clear_carousel" }) do
		pcall(function() uci:delete("wifiauth", "main", k) end)
	end

	-- ⓪.6 「已认证设备」列表里的操作：取消认证 / 设置过期时间
	--      二层（MAC）：auth_op = del|MAC / set|MAC，输入框 auth_min_<mac 冒号换横线>
	--      三层（IP，wg0/tailscale0 隧道客户端）：auth_op = delip|IP / setip|IP，输入框 auth_min_ip_<IP 点换横线>
	--      这些操作只动 nft 的 auth / auth_ip 集合 + authdb，不改配置 → 不触发重启（重启会把别的设备踢掉）
	local op = fv("auth_op")
	local op_kind, op_arg = op:match("^(%a+)|([0-9a-fA-F:.]+)$")
	if op_kind and op_arg then
		if (op_kind == "del" or op_kind == "set") and op_arg:match("^[0-9a-fA-F:]+$") then
			local mac = op_arg:lower()
			if op_kind == "del" then
				luci.sys.call(". /usr/share/wifiauth/wifiauth.sh; wf_del_auth '" .. mac .. "'; wf_auth_forget '" .. mac .. "'; wf_log 'LuCI deauth " .. mac .. "'")
			else
				local san = mac:gsub(":", "-")
				local mins = tonumber(fv("auth_min_" .. san)) or 0
				if mins < 0 then mins = 0 end
				if mins > 525600 then mins = 525600 end   -- 最多 1 年
				local secs = mins * 60
				local exp = (secs > 0) and (os.time() + secs) or 0
				luci.sys.call(". /usr/share/wifiauth/wifiauth.sh; wf_set_auth_ttl '" .. mac .. "' '" .. secs
					.. "'; wf_auth_set_exp '" .. mac .. "' '" .. exp .. "'; wf_log 'LuCI set ttl " .. mac .. " " .. secs .. "s'")
			end
		elseif (op_kind == "delip" or op_kind == "setip") and op_arg:match("^%d+%.%d+%.%d+%.%d+$") then
			local ip = op_arg
			if op_kind == "delip" then
				luci.sys.call(". /usr/share/wifiauth/wifiauth.sh; wf_del_auth_ip '" .. ip .. "'; wf_auth_forget 'ip:" .. ip .. "'; wf_log 'LuCI deauth ip " .. ip .. "'")
			else
				local san = "ip_" .. ip:gsub("%.", "-")
				local mins = tonumber(fv("auth_min_" .. san)) or 0
				if mins < 0 then mins = 0 end
				if mins > 525600 then mins = 525600 end
				local secs = mins * 60
				local exp = (secs > 0) and (os.time() + secs) or 0
				luci.sys.call(". /usr/share/wifiauth/wifiauth.sh; wf_set_auth_ip_ttl '" .. ip .. "' '" .. secs
					.. "'; wf_auth_set_exp 'ip:" .. ip .. "' '" .. exp .. "'; wf_log 'LuCI set ip ttl " .. ip .. " " .. secs .. "s'")
			end
		end
	end

	-- 记录「配置有没有真的变」：没变就不重启服务（点「取消认证 / 设置过期」时整个表单也会提交一遍）
	-- force_change：上面强制关闭「启用」/ 补写默认密码时也要重启（让服务按新配置停下或生效）
	local need_restart = self.changed or force_change

	-- ① 动态验证码（TOTP）密钥：
	--    - 勾了「重新生成」→ 生成新密钥覆盖旧密钥（旧密钥作废），需重启服务
	--    - 没勾但 uci 里没有/格式非法 → 自动生成一份补上（首次保存即得）
	--    - 勾选框本身不写 uci
	local cur_sec = uci:get("wifiauth", "main", "totp_secret") or ""
	if fv("totp_regen") == "1" then
		local ns = gen_totp_secret()
		if ns then
			uci:set("wifiauth", "main", "totp_secret", ns)
			need_restart = true
		end
	elseif not (type(cur_sec) == "string" and #cur_sec >= 16 and cur_sec:match("^[A-Z2-7]+$")) then
		local ns = gen_totp_secret()
		if ns then
			uci:set("wifiauth", "main", "totp_secret", ns)
			need_restart = true
		end
	end
	uci:delete("wifiauth", "main", "totp_regen")

	-- ② 设备弹窗多选：选中的 MAC → bypass_mac（去重，反复保存不会越加越多）；免认证只认 MAC
	--    note_map 是免认证 MAC 的备注表（bypass_name 列表，每项 "mac=备注"）；新勾选的设备还没备注时先用 DHCP 主机名记上
	local note_map = notes_map(uci:get_list("wifiauth", "main", "bypass_name"))
	local lmap = leases()
	local picks = fv("pick_devices"):lower()
	if picks ~= "" then
		local macs = uci:get_list("wifiauth", "main", "bypass_mac") or {}
		local have_mac = {}
		for _, m in ipairs(macs) do have_mac[tostring(m):lower()] = true end
		for mac in picks:gmatch("%x%x:%x%x:%x%x:%x%x:%x%x:%x%x") do
			if not have_mac[mac] then
				macs[#macs + 1] = mac
				have_mac[mac] = true
				local lh = (lmap[mac] and lmap[mac].host) or ""
				if lh ~= "" and (note_map[mac] or "") == "" then note_map[mac] = clean_note(lh) end
			end
		end
		uci:set_list("wifiauth", "main", "bypass_mac", macs)
	end

	-- ②.5 免认证 MAC 的设备名称 / 备注：表单输入框 bypass_note_<MAC 冒号换横线> → uci list bypass_name
	--      只保留还在 bypass_mac 里的 MAC 的备注（删掉的 MAC 备注一起清掉）；备注留空 = 清除
	local bmacs = uci:get_list("wifiauth", "main", "bypass_mac") or {}
	local final_macs, final_set = {}, {}
	for _, m in ipairs(bmacs) do
		local ml = tostring(m):lower()
		if ml:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") and not final_set[ml] then
			final_set[ml] = true
			final_macs[#final_macs + 1] = ml
		end
	end
	for _, ml in ipairs(final_macs) do
		local raw = luci.http.formvalue("cbid.wifiauth.main.bypass_note_" .. ml:gsub(":", "-"))
		if raw ~= nil then
			-- 表单里有这一行才更新；这轮刚新加的 MAC 还没有输入框 → 保留上面自动记下的备注
			local nv = clean_note(type(raw) == "table" and raw[1] or raw)
			if nv ~= "" then note_map[ml] = nv else note_map[ml] = nil end
		end
	end
	local nlist = {}
	for _, ml in ipairs(final_macs) do
		local nv = note_map[ml]
		if nv and nv ~= "" then nlist[#nlist + 1] = ml .. "=" .. clean_note(nv) end
	end
	if #nlist > 0 then
		uci:set_list("wifiauth", "main", "bypass_name", nlist)
	else
		pcall(function() uci:delete("wifiauth", "main", "bypass_name") end)
	end

	-- ②.6 上网码（一次性卡密）手动生成 / 删除：
	--      · voucher_gen = 1|3|7（点「生成 N 天上网码」按钮）→ 生成一个 8 位随机码（XXXX-XXXX，去掉易混淆的 I O 0 1），
	--        追加 "上网码:天数" 到 uci vouchers（认证成功后按天数放行，CGI 用完自动删）
	--      · voucher_del = 卡密条目（点「删除」按钮）→ 从 uci vouchers 删掉这一条
	--      卡密只在认证时由认证页 CGI 现读 uci，改完不用重启服务（④ 统一 commit 入盘）
	local vgen = fv("voucher_gen")
	if vgen == "1" or vgen == "3" or vgen == "7" then
		local days = tonumber(vgen)
		local list = uci:get_list("wifiauth", "main", "vouchers") or {}
		local have = {}
		for _, e in ipairs(list) do
			local c = tostring(e):match("^([^:]+)")
			if c then have[c] = true end
		end
		local alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
		local f = io.open("/dev/urandom", "rb")
		local code = nil
		for _ = 1, 20 do
			if not f then break end
			local raw = f:read(8)
			if not raw or #raw < 8 then break end
			local cs = {}
			for i = 1, 8 do
				local idx = (raw:byte(i) % #alphabet) + 1
				cs[#cs + 1] = alphabet:sub(idx, idx)
			end
			local s8 = table.concat(cs)
			local c = s8:sub(1, 4) .. "-" .. s8:sub(5, 8)
			if not have[c] then code = c; break end
		end
		if f then f:close() end
		if code then
			list[#list + 1] = code .. ":" .. tostring(days)
			uci:set_list("wifiauth", "main", "vouchers", list)
			luci.sys.call("logger -t wifiauth 'LuCI: voucher generated (" .. tostring(days) .. "d)'")
		end
	end
	local vdel = fv("voucher_del")
	if vdel ~= "" then
		local list = uci:get_list("wifiauth", "main", "vouchers") or {}
		local nl, hit = {}, false
		for _, e in ipairs(list) do
			if tostring(e) == vdel then hit = true else nl[#nl + 1] = tostring(e) end
		end
		if hit then
			if #nl > 0 then
				uci:set_list("wifiauth", "main", "vouchers", nl)
			else
				pcall(function() uci:delete("wifiauth", "main", "vouchers") end)
			end
		end
	end

	-- ③ 清理已删除功能的遗留 uci 键（旧云端认证 / 免认证 IP / 公网 IP 与域名白名单 / 弹窗开关 / 旧模式与旧认证方式参数）
	for _, k in ipairs({
		"backend", "cloud_gwid", "cloud_bound", "cloud_bind_code",
		"auth_mode", "countdown_sec", "phone_code",
		"bypass_ip", "allow_ip", "allow_domain", "allow_domain_https",
		"popup_apple", "popup_android",
	}) do
		pcall(function() uci:delete("wifiauth", "main", k) end)
	end

	-- ④ 把上面的改动落盘（25.12：提交 rpcd 会话里的 uci 暂存；23.05：libuci 游标 commit）
	uci:commit("wifiauth")

	-- ⑤ 只有配置真的变了才重启服务（enabled=0 时 restart 什么也不做；restart 会快照/恢复已认证设备）
	--    后台延迟 2 秒再执行：停用时 wifiauth.sh 会把主 uhttpd 的 index_page 恢复为 cgi-bin/luci 并重启主 uhttpd，
	--    如果同步执行，会直接把正在返回保存结果的这次 LuCI 请求连接掐断（浏览器报连接重置 / socket hang up）；
	--    延迟后先让保存响应发完，再重启服务（启用时 nft 规则原子替换，已认证设备在 120 秒快照内自动恢复，不掉线）
	if need_restart then
		luci.sys.call("(sleep 2; /etc/init.d/wifiauth restart >/dev/null 2>&1) </dev/null >/dev/null 2>&1 &")
	end
end

return m
