-- luci-app-wifiauth: 配置页（CBI，需要 luci-compat）
--
-- 仿爱快「WiFi 认证」设置页。两种认证模式（backend）：
--   local  本地模拟：插件自带认证页（认证页外观 / 认证方式 / 终端展示 都在本页设置）
--   ikuai  爱快云认证：设备绑定爱快云；认证方式和认证页模板在爱快云后台设置，本页只填绑定信息
--
-- 显示逻辑：view/wifiauth/mode.htm（按 backend 给行/整块 section 加 wf-off class 隐藏；
--   不删 DOM → 隐藏的字段照常提交，切换模式不会把配置清空）。
--   注意：不能用 CBI 的 depends —— depends 会把不匹配的行从 DOM 里删掉，保存时字段不提交，
--   rmempty 的字段会被 uci 删掉（切一次模式丢一堆配置）。
-- 设备免认证多选：view/wifiauth/picker.htm（点开弹窗勾选 → 保存后由 commit_handler 写进 bypass_mac / allow_ip）
-- 认证页图片（头像 / LOGO / 背景图 / 轮播图）：FileUpload 上传到 /etc/luci-uploads（LuCI 自带 cgi-upload），
--   保存时由 commit_handler 校验（文件头 + ≤2MB）后拷进 /usr/share/wifiauth/portal/img/，uci 里存 /img/xxx 路径。

local m, s, o

-- 读 wifiauth.main 下的 uci 值（列表值会以空格分隔返回）
local function uci_get(opt)
	local v = luci.sys.exec("uci -q get wifiauth.main." .. opt .. " 2>/dev/null | tr -d '\\n'")
	return v or ""
end

-- HTML 属性转义（预览图 URL / 文本）
local function attr(s)
	s = tostring(s or "")
	s = s:gsub("&", "&amp;"):gsub('"', "&quot;"):gsub("<", "&lt;"):gsub(">", "&gt;")
	return s
end

-- 爱快云 rclink 保活进程（ikrclink.lua）在不在跑 → 爱快云「在线」状态
local function rclink_alive()
	local f = io.open("/tmp/wifiauth/ikrclink.pid", "r")
	if not f then return false end
	local pid = (f:read("*l") or ""):gsub("%D", ""); f:close()
	if pid == "" then return false end
	local cf = io.open("/proc/" .. pid .. "/cmdline", "r")
	if not cf then return false end
	local cmd = cf:read("*a") or ""; cf:close()
	return cmd:find("ikrclink", 1, true) ~= nil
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

-- 认证页的访问地址（预览链接 / 预览缩略图用；认证页 uhttpd 监听 0.0.0.0:<portal_port>）
local function portal_base()
	local ip = lan_ip()
	if ip == "" then ip = "192.168.1.1" end
	local port = uci_get("portal_port")
	if port == "" then port = "18080" end
	return "http://" .. ip .. ":" .. port
end

-- 当前图片预览（uci 里存的是 /img/xxx 或 http(s)://...；空 = 用内置默认）
local function img_preview(opt, defimg, style)
	local v = uci_get(opt)
	local custom = (v ~= "")
	local src = custom and v or defimg
	if src == "" then return '<span class="wf-dim">未设置（可上传图片或填 URL）</span>' end
	local url = src
	if src:sub(1, 1) == "/" then url = portal_base() .. src end
	local tag = '<img src="' .. attr(url) .. '" style="' .. style
		.. ';object-fit:cover;vertical-align:middle;border:1px solid #e5e7eb;background:#f1f5f9"'
		.. ' onerror="this.style.display=\'none\'">'
	return tag .. ' <span class="wf-dim">' .. (custom and ('当前：' .. attr(v)) or '当前：内置默认') .. '</span>'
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
	local method_label = {
		["password"] = "密码认证", userpass = "用户认证", click = "一键认证",
		trial = "试用认证", countdown = "倒计时认证", phone = "手机认证", voucher = "上网码认证", ikuai = "爱快兼容"
	}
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

-- 已经免认证的 MAC 集合（弹窗里给这些设备打「已免认证」标记）
local bypassed = {}
for mac in uci_get("bypass_mac"):gmatch("%x%x:%x%x:%x%x:%x%x:%x%x:%x%x") do
	bypassed[mac:lower()] = true
end

-- 当前认证模式（页面首次加载时给「按模式显隐」的初始 CSS 用）
local cur_backend = uci_get("backend")
if cur_backend == "" then cur_backend = "local" end

-- 当前启用的认证方式（新字段 auth_methods；老配置没有这个字段 → 用旧 auth_mode 推）
-- 注意：uci 空值等于删字段，所以「一个都不启用」存的是特殊值 none
local cur_methods = uci_get("auth_methods")
if cur_methods == "none" then
	cur_methods = ""
elseif cur_methods == "" and luci.sys.exec("uci -q show wifiauth.main.auth_methods >/dev/null 2>&1 && echo y") ~= "y" then
	local am = uci_get("auth_mode")
	if am == "click" then cur_methods = "click"
	elseif am == "voucher" then cur_methods = "voucher"
	else cur_methods = "password" end
end

m = Map("wifiauth", translate("WiFi 认证"),
	translate("仿爱快的无线认证（captive portal）：没认证的设备只能打开认证页，认证通过后放行上网。只建自己的 nft 表，不动 fw4、不动 network、不动主 dnsmasq。"))

-- ========== 基本设置（两种模式通用） ==========
s = m:section(TypedSection, "wifiauth", translate("基本设置"))
s.anonymous = true
s.addremove = false

o = s:option(Flag, "enabled", translate("启用"))
o.default = "0"
o.rmempty = false

local ifaces = {}
for n in luci.sys.exec("ls /sys/class/net 2>/dev/null"):gmatch("%S+") do
	if n ~= "lo" then ifaces[#ifaces + 1] = n end
end

o = s:option(ListValue, "lan_iface", translate("LAN 接口（自动列出当前网卡）"))
o.default = "br-lan"
for _, n in ipairs(ifaces) do o:value(n) end
if #ifaces == 0 then o:value("br-lan") end
o.rmempty = false

-- 三层隧道接口（wg0 / tailscale0 …）：这类客户端没有 MAC，按 IP 认证
-- 留空 = 自动检测（有 IPv4 的 wg* / tailscale*，不选默认路由网卡）；none = 不处理任何隧道
o = s:option(Value, "lan_extra", translate("附加三层接口（WG / Tailscale 隧道）"),
	translate("留空 = 自动（有 IPv4 的 wg* / tailscale*；wg 当 WAN 用时不会选它）；填接口名（空格分隔，如 wg0）只处理这些；填 none = 不处理隧道。不填的后果：走隧道连到路由器的客户端（如 WireGuard 对端）绕过认证，直接看到 OpenWrt 登录页。"))
o.rmempty = true

o = s:option(Value, "portal_port", translate("认证页端口"))
o.default = "18080"
o.datatype = "port"
o.rmempty = false

o = s:option(Value, "dns_port", translate("DNS 劫持端口"))
o.default = "15353"
o.datatype = "port"
o.rmempty = false

o = s:option(Value, "session_timeout", translate("认证有效期（秒，0 = 永久）"))
o.default = "3600"
o.datatype = "uinteger"
o.rmempty = false

-- ========== 认证模式（本地模拟 / 爱快云认证） ==========
s = m:section(TypedSection, "wifiauth", translate("认证模式"))
s.anonymous = true
s.addremove = false

o = s:option(ListValue, "backend", translate("认证模式"))
o:value("local", translate("本地模拟（插件自带认证页，下面设置认证方式和外观）"))
o:value("ikuai", translate("爱快云认证（绑定爱快云，认证方式在爱快云后台设置）"))
o.default = "local"
o.rmempty = false
o.description = translate("选「本地模拟」→ 只显示本地认证页外观 / 认证方式 / 终端展示；选「爱快云认证」→ 只显示爱快云绑定和云端认证说明（认证方式去爱快云后台设置）。")

-- 纯前端显隐脚本（view/wifiauth/mode.htm），不存 uci
o = s:option(DummyValue, "_wf_mode", nil)
o.template = "wifiauth/mode"
o.wf_backend = cur_backend

-- ========== 本地模拟 · 认证页外观（backend=local 才显示） ==========
s = m:section(TypedSection, "wifiauth", translate("本地模拟 · 认证页外观"))
s.anonymous = true
s.addremove = false

o = s:option(DummyValue, "_page_preview", translate("认证页预览"))
o.rawhtml = true
o.value = function()
	local base = portal_base()
	return '<a href="' .. attr(base) .. '/" target="_blank" rel="noopener">打开认证页预览 ↗</a>'
		.. ' <span class="wf-dim">' .. attr(base) .. '/（手机连上 WiFi 会自动弹出这个页面）</span>'
end

o = s:option(Value, "page_title", translate("页面标题（头像旁显示的名称）"))
o.default = "WiFi 认证"
o.rmempty = true

o = s:option(Value, "page_contact", translate("联系方式"))
o.placeholder = "微信:Akk_NR"
o.rmempty = true

o = s:option(TextValue, "page_intro", translate("简介"))
o.rows = 3
o.rmempty = true

o = s:option(DummyValue, "_avatar_cur", translate("头像（当前）"))
o.rawhtml = true
o.value = function() return img_preview("avatar", "/img/default-avatar.svg", "width:48px;height:48px;border-radius:50%") end

o = s:option(FileUpload, "upload_avatar", translate("上传头像（覆盖当前头像）"))
o.root_directory = "/etc/luci-uploads"
o.description = translate("支持 jpg / png / gif / webp，≤ 2MB；选好文件后点「保存并应用」生效")
o.rmempty = true
o.write = function(self, section, value) return true end

o = s:option(Flag, "clear_avatar", translate("恢复默认头像"))
o.rmempty = true

o = s:option(DummyValue, "_logo_cur", translate("LOGO（当前）"))
o.rawhtml = true
o.value = function() return img_preview("logo", "", "height:40px;max-width:160px") end

o = s:option(FileUpload, "upload_logo", translate("上传 LOGO（覆盖当前 LOGO）"))
o.root_directory = "/etc/luci-uploads"
o.description = translate("支持 jpg / png / gif / webp，≤ 2MB；选好文件后点「保存并应用」生效")
o.rmempty = true
o.write = function(self, section, value) return true end

o = s:option(Flag, "clear_logo", translate("清除 LOGO"))
o.rmempty = true

o = s:option(DummyValue, "_bg_cur", translate("背景图（当前）"))
o.rawhtml = true
o.value = function() return img_preview("bg_image", "/img/default-bg.svg", "width:72px;height:110px;border-radius:8px") end

o = s:option(FileUpload, "upload_bg", translate("上传背景图（覆盖当前背景图）"))
o.root_directory = "/etc/luci-uploads"
o.description = translate("支持 jpg / png / gif / webp，≤ 2MB；建议竖图（如 750×1334）；选好文件后点「保存并应用」生效")
o.rmempty = true
o.write = function(self, section, value) return true end

o = s:option(Flag, "clear_bg", translate("恢复默认背景图"))
o.rmempty = true

o = s:option(DynamicList, "carousel", translate("轮播图（当前列表）"),
	translate("最多 5 张；每张一个地址（/img/xxx 或外网 URL），可点后面的删除按钮删掉；留空 = 用内置默认图"))
o.rmempty = true

o = s:option(FileUpload, "upload_carousel", translate("上传轮播图（追加到列表）"))
o.root_directory = "/etc/luci-uploads"
o.description = translate("支持 jpg / png / gif / webp，≤ 2MB；每上传一张追加到轮播图列表（超过 5 张自动丢最早的）；选好文件后点「保存并应用」生效")
o.rmempty = true
o.write = function(self, section, value) return true end

o = s:option(Flag, "clear_carousel", translate("清空轮播图（回到默认图）"))
o.rmempty = true

o = s:option(Value, "redirect_url", translate("认证成功后跳转至"))
o.default = "https://www.baidu.com"
o.rmempty = true

-- ========== 本地模拟 · 认证方式（backend=local 才显示） ==========
s = m:section(TypedSection, "wifiauth", translate("本地模拟 · 认证方式"))
s.anonymous = true
s.addremove = false

o = s:option(MultiValue, "auth_methods", translate("启用的认证方式（可多选，认证页按顺序出按钮）"))
o:value("password", translate("密码认证（固定密码）"))
o:value("userpass", translate("用户认证（账号 + 密码）"))
o:value("click", translate("一键认证（点一下就行）"))
o:value("trial", translate("试用认证（限时试用）"))
o:value("countdown", translate("倒计时认证（倒计时结束自动认证）"))
o:value("phone", translate("手机认证（手机号 + 可选验证码）"))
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
o.description = translate("选中的方式都会出现在认证页「选择联网方式」里，用户自己点。微信 / QQ / 微博这类 OAuth 认证需要第三方平台密钥，本地模拟做不了，要用请选「爱快云认证」。")

o = s:option(Value, "password", translate("密码认证 · 认证密码"))
o.password = true
o.rmempty = true

o = s:option(DynamicList, "users", translate("用户认证 · 账号列表"),
	translate("每行一个「账号:密码」，例：admin:123456"))
o.rmempty = true

o = s:option(Value, "trial_timeout", translate("试用认证 · 试用时长（秒）"))
o.default = "1800"
o.datatype = "uinteger"
o.rmempty = true

o = s:option(Flag, "trial_once", translate("试用认证 · 每台设备只能试用一次"))
o.default = "1"
o.rmempty = false

o = s:option(Value, "countdown_sec", translate("倒计时认证 · 倒计时秒数"))
o.default = "10"
o.datatype = "uinteger"
o.rmempty = true

o = s:option(Value, "phone_code", translate("手机认证 · 固定验证码"),
	translate("留空 = 只校验手机号格式；填了 = 必须输对这个验证码（本地没有短信网关）"))
o.rmempty = true

o = s:option(DynamicList, "vouchers", translate("上网码认证 · 卡密列表"),
	translate("一张只能用一次，用完自动删"))
o.rmempty = true

-- ========== 本地模拟 · 已认证设备（backend=local 才显示） ==========
-- 显示当前已认证的 IP / MAC / 认证方式 / 用户 / 剩余有效期；可「取消认证」（设备需重新认证）和「设置过期时间」
-- 注意：这些按钮会提交整个表单（= 保存），commit_handler 里按 auth_op 处理，且没改配置时不重启服务
s = m:section(TypedSection, "wifiauth", translate("本地模拟 · 已认证设备"))
s.anonymous = true
s.addremove = false

o = s:option(DummyValue, "_authed_list", translate("已认证设备（IP / MAC / 用户）"))
o.rawhtml = true
o.value = function() return authed_html() end

o = s:option(Flag, "ios_mac_inherit", translate("iPhone 私有地址轮换免重认证"),
	translate("iOS 18「轮换」私有无线局域网地址后 MAC 会变；开启后：新 MAC 的 DHCP 主机名如果和某个还在认证中的设备一样，自动把认证继承给新 MAC（沿用剩余有效期），iPhone 就不会一直弹认证页。关掉 = 换 MAC 就要重新认证。"))
o.default = "1"
o.rmempty = false

-- ========== 本地模拟 · 终端展示（backend=local 才显示） ==========
s = m:section(TypedSection, "wifiauth", translate("本地模拟 · 终端展示"))
s.anonymous = true
s.addremove = false

o = s:option(Flag, "popup_apple", translate("苹果 Portal 页面弹出"),
	translate("关掉 = 苹果设备连上 WiFi 不自动弹认证页"))
o.default = "1"
o.rmempty = false

o = s:option(Flag, "popup_android", translate("安卓 Portal 页面弹出"),
	translate("关掉 = 安卓设备连上 WiFi 不自动弹认证页"))
o.default = "1"
o.rmempty = false

-- ========== 爱快云认证（backend=ikuai 才显示） ==========
-- 认证方式不在这里设：去爱快云后台 → WiFi 认证 里设；这里只管绑定 + 看模板
s = m:section(TypedSection, "wifiauth", translate("爱快云认证"))
s.anonymous = true
s.addremove = false

o = s:option(DummyValue, "_cloud_status", translate("绑定状态"))
o.rawhtml = true
o.value = function()
	local gwid = uci_get("cloud_gwid"):gsub("[^%w]", "")
	if uci_get("cloud_bound") == "1" then
		local link = rclink_alive()
			and '<span class="wf-tag wf-tag-ok">在线</span> <span class="wf-dim">云连接保活中（rclink）</span>'
			or '<span class="wf-tag wf-tag-warn">未连接</span> <span class="wf-dim">保存并应用 / 重启 wifiauth 后自动连（需要 curl）</span>'
		return '<span class="wf-tag wf-tag-ok">✅ 已绑定爱快云</span>'
			.. (gwid ~= "" and ('<div class="wf-dim">GWID：' .. gwid .. '</div>') or "")
			.. '<div class="wf-dim">云连接：' .. link .. '</div>'
	end
	return '<span class="wf-tag wf-tag-warn">未绑定</span> <span class="wf-dim">把爱快云「添加设备」里的绑定码填到下面「绑定码」→ 保存并应用</span>'
end

o = s:option(Value, "cloud_gwid", translate("GWID"))
o.rmempty = true
o.placeholder = "留空 = 绑定时自动生成"
o.description = translate("设备唯一标识（32 位 hex）。留空的话绑定时自动生成并保存。")
-- 不交给 CBI 直接写 uci：留空时 CBI 会把自动生成的 GWID 删掉；统一在 commit_handler 里处理
o.write = function(self, section, value) return true end

o = s:option(Value, "cloud_bind_code", translate("绑定码"))
o.rmempty = true
o.description = translate("爱快云 → 项目 → 添加设备 里复制的绑定码，粘这里 → 保存并应用 会自动绑定（绑定完自动清空这一格）")
-- 不存 uci：只在 commit_handler 里读表单值去绑定
o.write = function(self, section, value) return true end

o = s:option(DummyValue, "_cloud_note", translate("认证方式"))
o.rawhtml = true
o.value = function()
	return '<div class="wf-note">'
		.. '<b>认证方式在爱快云后台设置</b>（微信连 WiFi / 手机号短信 / 一键认证 / 账号密码 / 优惠券…），本插件不在本地设置认证方式。'
		.. '<ol>'
		.. '<li>爱快云后台 → 项目 → 添加设备 → 复制绑定码 → 填到上面「绑定码」→ 保存并应用（自动绑定）。</li>'
		.. '<li>爱快云后台 → WiFi 认证：设置认证方式、认证页模板。</li>'
		.. '<li>云端下发的认证模板（webauth.zip 里的 templates/custom/*.html）解压到 <code>/usr/share/wifiauth/portal/templates/custom/</code>，插件直接用它渲染认证页。</li>'
		.. '</ol>'
		.. '<div class="wf-dim">当前已对接：爱快云设备绑定 + iKuai 认证模板协议（/Action/webauth-up）。微信连 WiFi / 短信这类云端判定还没接通，模板里的固定密码 / 一键 / 试用由插件本地兼容判定。</div>'
		.. '<a href="https://yun.ikuai8.com/" target="_blank" rel="noopener">打开爱快云后台 ↗</a>'
		.. '</div>'
end

o = s:option(DummyValue, "_cloud_tpl", translate("认证模板"))
o.rawhtml = true
o.value = function()
	local n = tonumber(luci.sys.exec("ls -1 /usr/share/wifiauth/portal/templates/custom/ 2>/dev/null | wc -l")) or 0
	if n <= 0 then
		return '<span class="wf-tag wf-tag-warn">未安装</span> <span class="wf-dim">把 webauth.zip 里的 templates/custom/*.html 解压到 /usr/share/wifiauth/portal/templates/custom/</span>'
	end
	return '<span class="wf-tag wf-tag-ok">已安装 ' .. n .. ' 个模板文件</span> <span class="wf-dim">/usr/share/wifiauth/portal/templates/custom/</span>'
end

-- ========== 免认证设置（两种模式通用：本地 nft 白名单） ==========
s = m:section(TypedSection, "wifiauth", translate("免认证设置"))
s.anonymous = true
s.addremove = false

o = s:option(Value, "pick_devices", translate("选择设备加入免认证（弹窗多选）"))
o.description = translate("点「选择设备…」→ 弹窗里勾选（可多选）→ 确定 → 保存并应用：自动把它的 MAC 加进「免认证 MAC」、IP 加进「公网 IP 白名单」")
o.rmempty = true
o.template = "wifiauth/picker"
o.devices = get_devices()
o.bypassed = bypassed
-- 不存 uci：值只在表单里，保存时由 commit_handler 读出来写进 bypass_mac / allow_ip
o.write = function(self, section, value) return true end

o = s:option(DynamicList, "bypass_mac", translate("免认证 MAC"),
	translate("这些 MAC 不用认证直接上网（例：aa:bb:cc:dd:ee:ff）"))

o = s:option(DynamicList, "bypass_ip", translate("免认证 IP（三层客户端）"),
	translate("这些 IP 从隧道（wg0 / tailscale0）进来时不用认证、直接放行（例：192.168.10.2，WireGuard 对端）；br-lan 上的设备还是按 MAC 免认证"))
o.datatype = "ip4addr"
o.rmempty = true

o = s:option(DynamicList, "allow_ip", translate("公网 IP 白名单"),
	translate("这些 IP 不认证也能访问"))

o = s:option(DynamicList, "allow_domain", translate("域名白名单（HTTP）"),
	translate("不认证也能访问这些域名的 HTTP（每行一个域名，例：qq.com）"))

o = s:option(DynamicList, "allow_domain_https", translate("HTTPS 域名白名单"),
	translate("不认证也能访问这些域名的 HTTPS（每行一个域名，例：baidu.com）"))

-- ============================================================================
-- 认证页图片上传的小工具（commit_handler 用）
-- ============================================================================
local IMG_DIR = "/usr/share/wifiauth/portal/img"

local function fsize(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local sz = f:seek("end")
	f:close()
	return sz
end

-- 按文件头认图片类型（只收 jpg/png/gif/webp；不收 svg/html，防 XSS）
local function sniff_img(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local h = f:read(16) or ""
	f:close()
	if h:sub(1, 3) == "\255\216\255" then return "jpg" end
	if h:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
	if h:sub(1, 6) == "GIF87a" or h:sub(1, 6) == "GIF89a" then return "gif" end
	if h:sub(1, 4) == "RIFF" and h:sub(9, 12) == "WEBP" then return "webp" end
	return nil
end

local function copy_file(src, dst)
	local fi = io.open(src, "rb")
	if not fi then return false end
	local data = fi:read("*a")
	fi:close()
	if not data or #data == 0 then return false end
	local fo = io.open(dst, "wb")
	if not fo then return false end
	local ok = fo:write(data)
	fo:close()
	return ok and true or false
end

-- 保存后（Save / Save & Apply 都会走到）：把弹窗选中的设备写进白名单；处理爱快云绑定；重启服务
-- ⚠ 为什么用 commit_handler 而不是 on_after_commit：
--    1) 新版 LuCI(25.12) 的 uci 是 rpcd 会话暂存（ubus），命令行 `uci` 看不到表单刚提交的值；
--       所以统一用 luci.model.uci（self.uci）读写（23.05/24.10 是 libuci 游标，同一套 API 也适用）。
--    2) CBI 跑完 on_after_commit 后会再 parse 一遍表单（Node.parse(self,true)），会把表单里的旧
--       bypass_mac / allow_ip 重新写回去；commit_handler 在这之后才跑，这时候改的才是最终值。
m.commit_handler = function(self, state)
	local uci = self.uci
	local function fv(name)
		local v = luci.http.formvalue("cbid.wifiauth.main." .. name)
		if type(v) == "table" then v = v[1] end
		return type(v) == "string" and v or ""
	end

	-- ⓪ 认证方式多选：显式写入（一个都没选时写空串 → 认证页显示「没启用任何认证方式」，
	--    不能删掉字段，否则 CGI 会回退到老 auth_mode 又冒出认证方式）
	local VALID_METHODS = { ["password"] = true, userpass = true, click = true, trial = true, countdown = true, phone = true, voucher = true }
	local am_raw = luci.http.formvalue("cbid.wifiauth.main.auth_methods")
	local am_list = {}
	if type(am_raw) == "table" then
		for _, v in ipairs(am_raw) do if VALID_METHODS[tostring(v)] then am_list[#am_list + 1] = tostring(v) end end
	elseif type(am_raw) == "string" then
		for v in am_raw:gmatch("%S+") do if VALID_METHODS[v] then am_list[#am_list + 1] = v end end
	end
	if #am_list > 0 then
		uci:set_list("wifiauth", "main", "auth_methods", am_list)
	else
		-- uci 空值 = 删字段（CGI 会回退老 auth_mode）→ 写特殊值 none 表示「真的一个都不启用」
		uci:set("wifiauth", "main", "auth_methods", "none")
	end

	-- ⓪.5 认证页图片上传（FileUpload 的临时文件在 /etc/luci-uploads/ 下）：
	--      校验大小（≤2MB）+ 文件头 → 拷到 /usr/share/wifiauth/portal/img/<slot>-<时间>.<ext>
	--      同一槽位旧文件删掉；uci 里存 /img/<name>
	local function do_upload(field, slot)
		local p = fv(field)
		if p == "" or p:sub(1, 1) ~= "/" or p:find("%.%.", 1, true) then return nil end
		local sz = fsize(p)
		if not sz or sz <= 0 or sz > 2 * 1024 * 1024 then os.remove(p); return nil end
		local ext = sniff_img(p)
		if not ext then os.remove(p); return nil end
		luci.sys.call("mkdir -p " .. IMG_DIR .. " 2>/dev/null")
		luci.sys.call("rm -f " .. IMG_DIR .. "/" .. slot .. "-* 2>/dev/null")
		local name = slot .. "-" .. tostring(os.time()) .. "." .. ext
		local dst = IMG_DIR .. "/" .. name
		local ok = copy_file(p, dst)
		os.remove(p)
		if not ok then return nil end
		luci.sys.call("chmod 0644 " .. dst .. " 2>/dev/null")
		return "/img/" .. name
	end

	local up
	up = do_upload("upload_avatar", "avatar")
	if up then uci:set("wifiauth", "main", "avatar", up) end
	if fv("clear_avatar") == "1" then uci:delete("wifiauth", "main", "avatar") end

	up = do_upload("upload_logo", "logo")
	if up then uci:set("wifiauth", "main", "logo", up) end
	if fv("clear_logo") == "1" then uci:delete("wifiauth", "main", "logo") end

	up = do_upload("upload_bg", "bg")
	if up then uci:set("wifiauth", "main", "bg_image", up) end
	if fv("clear_bg") == "1" then uci:delete("wifiauth", "main", "bg_image") end

	up = do_upload("upload_carousel", "carousel")
	if up then
		local list = uci:get_list("wifiauth", "main", "carousel") or {}
		while #list >= 5 do table.remove(list, 1) end
		list[#list + 1] = up
		uci:set_list("wifiauth", "main", "carousel", list)
	end
	if fv("clear_carousel") == "1" then uci:delete("wifiauth", "main", "carousel") end

	-- 清除标志位（别在 uci 里留下 clear_* 垃圾字段）
	for _, k in ipairs({ "clear_avatar", "clear_logo", "clear_bg", "clear_carousel" }) do
		uci:delete("wifiauth", "main", k)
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
	local need_restart = self.changed

	-- ① GWID：表单里填了就存；留空不动（绑定时 ikcloud.sh 会自动生成）
	local gwid = fv("cloud_gwid"):gsub("[^0-9a-fA-F]", ""):lower()
	if #gwid >= 16 then uci:set("wifiauth", "main", "cloud_gwid", gwid) end

	-- ② 设备弹窗多选：选中的 MAC → bypass_mac；对应 IP → allow_ip（去重，反复保存不会越加越多）
	local picks = fv("pick_devices"):lower()
	if picks ~= "" then
		local macs = uci:get_list("wifiauth", "main", "bypass_mac") or {}
		local ips  = uci:get_list("wifiauth", "main", "allow_ip") or {}
		local have_mac, have_ip = {}, {}
		for _, m in ipairs(macs) do have_mac[tostring(m):lower()] = true end
		for _, i in ipairs(ips) do have_ip[tostring(i)] = true end
		-- 当前 LAN 设备表：MAC → IP（wf_devices.sh 输出：IP MAC 名字）
		local mac2ip = {}
		for line in (luci.sys.exec("/usr/share/wifiauth/wf_devices.sh 2>/dev/null") or ""):gmatch("[^\n]+") do
			local ip, mac = line:match("^(%S+)%s+(%S+)")
			if ip and mac then mac2ip[mac:lower()] = ip end
		end
		for mac in picks:gmatch("%x%x:%x%x:%x%x:%x%x:%x%x:%x%x") do
			if not have_mac[mac] then
				macs[#macs + 1] = mac
				have_mac[mac] = true
			end
			local ip = mac2ip[mac]
			if ip and ip:match("^%d+%.%d+%.%d+%.%d+$") and not have_ip[ip] then
				ips[#ips + 1] = ip
				have_ip[ip] = true
			end
		end
		uci:set_list("wifiauth", "main", "bypass_mac", macs)
		uci:set_list("wifiauth", "main", "allow_ip", ips)
	end

	-- ③ 爱快云绑定：填了绑定码（≥16 位 hex）→ 先把表单值落盘（ikcloud.sh 用命令行 uci，才看得到 GWID）
	--    → 调 ikcloud.sh bind → 把绑定结果写回会话（免得后面的提交把它冲掉）
	local code = fv("cloud_bind_code"):gsub("[^0-9a-fA-F]", "")
	if #code >= 16 then
		uci:commit("wifiauth")
		luci.sys.call("mkdir -p /tmp/wifiauth; /usr/share/wifiauth/ikcloud.sh bind '" .. code .. "' >/tmp/wifiauth/ikcloud.log 2>&1")
		local bound = luci.sys.exec("uci -q get wifiauth.main.cloud_bound 2>/dev/null | tr -d '\\n'")
		uci:set("wifiauth", "main", "cloud_bound", (bound == "1") and "1" or "0")
		need_restart = true
	end

	-- ④ 把上面的改动落盘（25.12：提交 rpcd 会话里的 uci 暂存；23.05：libuci 游标 commit）
	uci:commit("wifiauth")

	-- ⑤ 只有配置真的变了才重启服务（enabled=0 时 restart 什么也不做；restart 会快照/恢复已认证设备）
	if need_restart then
		luci.sys.call("/etc/init.d/wifiauth restart >/dev/null 2>&1")
	end
end

return m
