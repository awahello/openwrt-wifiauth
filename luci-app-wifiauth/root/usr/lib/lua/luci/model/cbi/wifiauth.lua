-- luci-app-wifiauth: 配置页（CBI）
-- 仿爱快「认证模板 / 配置认证页」：认证页外观、认证方式、免认证、终端展示、超时

local m, s, o

-- 当前 LAN 设备列表（dhcp leases + arp）: { {ip=, mac=, name=}, ... }
local function get_devices()
	local list = {}
	local out = luci.sys.exec("/usr/share/wifiauth/wf_devices.sh 2>/dev/null")
	for line in out:gmatch("[^\n]+") do
		local ip, mac, name = line:match("^(%S+)%s+(%S+)%s*(.*)$")
		if ip and mac then
			list[#list + 1] = { ip = ip, mac = mac, name = name or "" }
		end
	end
	return list
end

m = Map("wifiauth", translate("WiFi 认证"),
	translate("仿爱快的无线认证（captive portal）：没认证的设备只能打开认证页，认证通过后放行上网。只建自己的 nft 表，不动 fw4、不动 network、不动主 dnsmasq。"))

-- ========== 基本设置 ==========
s = m:section(TypedSection, "wifiauth", translate("基本设置"))
s.anonymous = true
s.addremove = false

o = s:option(Flag, "enabled", translate("启用"))
o.default = "0"
o.rmempty = false

o = s:option(Value, "lan_iface", translate("LAN 接口"))
o.default = "br-lan"
o.rmempty = false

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

-- ========== 认证后端 ==========
s = m:section(TypedSection, "wifiauth", translate("认证后端"))
s.anonymous = true
s.addremove = false

o = s:option(ListValue, "backend", translate("认证后端"))
o:value("local", translate("本地模拟（插件自己的认证页）"))
o:value("ikuai", translate("爱快云（iKuai 兼容：用 templates/custom/ 里的爱快模板 + /Action/webauth-up 协议）"))
o.default = "local"
o.rmempty = false

-- ========== 认证页外观（对应爱快「认证模板」） ==========
s = m:section(TypedSection, "wifiauth", translate("认证页外观"))
s.anonymous = true
s.addremove = false

o = s:option(Value, "page_title", translate("页面标题"))
o.default = "WiFi 认证"
o.rmempty = true
o:depends("backend", "local")

o = s:option(Value, "page_contact", translate("联系方式"))
o.placeholder = "微信:Akk_NR"
o.rmempty = true
o:depends("backend", "local")

o = s:option(Value, "page_intro", translate("简介"))
o.rmempty = true
o:depends("backend", "local")

o = s:option(Value, "logo", translate("LOGO 图片"))
o.placeholder = "/img/logo.png"
o.description = translate("把图片放到 /usr/share/wifiauth/portal/img/logo.png，这里填 /img/logo.png；也可填外网 URL")
o.rmempty = true
o:depends("backend", "local")

o = s:option(DynamicList, "carousel", translate("轮播图"),
	translate("最多 5 张，每张填一个地址（/img/1.jpg 或外网 URL）"))
o.rmempty = true
o:depends("backend", "local")

o = s:option(Value, "redirect_url", translate("认证成功后跳转至"))
o.default = "https://www.baidu.com"
o.rmempty = true
o:depends("backend", "local")

-- ========== 认证方式 ==========
s = m:section(TypedSection, "wifiauth", translate("认证方式"))
s.anonymous = true
s.addremove = false

o = s:option(ListValue, "auth_mode", translate("认证方式"))
o:value("password", translate("固定密码"))
o:value("click", translate("一键认证（点一下就行）"))
o:value("voucher", translate("卡密（一次性码）"))
o.default = "password"
o.rmempty = false

o = s:option(Value, "password", translate("认证密码"))
o:depends("auth_mode", "password")
o.password = true
o.rmempty = true

o = s:option(DynamicList, "vouchers", translate("卡密列表"))
o:depends("auth_mode", "voucher")

-- ========== 免认证设置 ==========
s = m:section(TypedSection, "wifiauth", translate("免认证设置"))
s.anonymous = true
s.addremove = false

o = s:option(DynamicList, "bypass_mac", translate("免认证 MAC"),
	translate("这些 MAC 不用认证直接上网（例：aa:bb:cc:dd:ee:ff）"))

o = s:option(DynamicList, "allow_ip", translate("公网 IP 白名单"),
	translate("这些 IP 不认证也能访问"))

local devs = get_devices()

o = s:option(ListValue, "pick_bypass_mac", translate("选择设备加入免认证"),
	translate("从当前 LAN 设备里点选 → 保存并应用 → 自动加入上面的「免认证 MAC」"))
o:value("", translate("-- 不选 --"))
for _, d in ipairs(devs) do
	o:value(d.mac, d.ip .. "  " .. d.mac .. "  " .. d.name)
end
o.rmempty = true

o = s:option(ListValue, "pick_allow_ip", translate("选择设备加入 IP 白名单"),
	translate("从当前 LAN 设备里点选 → 保存并应用 → 自动加入上面的「公网 IP 白名单」"))
o:value("", translate("-- 不选 --"))
for _, d in ipairs(devs) do
	o:value(d.ip, d.ip .. "  " .. d.mac .. "  " .. d.name)
end
o.rmempty = true

o = s:option(DynamicList, "allow_domain", translate("域名白名单（HTTP）"),
	translate("不认证也能访问这些域名的 HTTP（每行一个域名，例：qq.com）"))

o = s:option(DynamicList, "allow_domain_https", translate("HTTPS 域名白名单"),
	translate("不认证也能访问这些域名的 HTTPS（每行一个域名，例：baidu.com）"))

-- ========== 终端展示设置 ==========
s = m:section(TypedSection, "wifiauth", translate("终端展示设置"))
s.anonymous = true
s.addremove = false

o = s:option(Flag, "popup_apple", translate("苹果 Portal 页面弹出"),
	translate("关掉 = 苹果设备连上 WiFi 不自动弹认证页"))
o.default = "1"
o.rmempty = false
o:depends("backend", "local")

o = s:option(Flag, "popup_android", translate("安卓 Portal 页面弹出"),
	translate("关掉 = 安卓设备连上 WiFi 不自动弹认证页"))
o.default = "1"
o.rmempty = false
o:depends("backend", "local")

-- ========== 爱快云绑定 ==========
s = m:section(TypedSection, "wifiauth", translate("爱快云绑定"))
s.anonymous = true
s.addremove = false

o = s:option(Value, "cloud_gwid", translate("GWID"))
o.rmempty = true
o.description = translate("设备唯一标识（绑定后自动生成）")
o:depends("backend", "ikuai")

o = s:option(Value, "cloud_bind_code", translate("绑定码"))
o.rmempty = true
o.description = translate("爱快云 → 项目 → 添加设备 里复制的绑定码，粘这里 → 保存并应用 会自动绑定")
o:depends("backend", "ikuai")

o = s:option(Flag, "cloud_bound", translate("已绑定爱快云"))
o.rmempty = true
o:depends("backend", "ikuai")

m.on_after_commit = function(self)
	local pm = luci.sys.exec("uci -q get wifiauth.main.pick_bypass_mac 2>/dev/null | tr -d ' \\n'")
	if pm and pm:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") then
		luci.sys.call("uci -q add_list wifiauth.main.bypass_mac='" .. pm .. "'; uci -q delete wifiauth.main.pick_bypass_mac; uci commit wifiauth")
	end
	local pi = luci.sys.exec("uci -q get wifiauth.main.pick_allow_ip 2>/dev/null | tr -d ' \\n'")
	if pi and pi:match("^%d+%.%d+%.%d+%.%d+$") then
		luci.sys.call("uci -q add_list wifiauth.main.allow_ip='" .. pi .. "'; uci -q delete wifiauth.main.pick_allow_ip; uci commit wifiauth")
	end
	luci.sys.call("/etc/init.d/wifiauth restart >/dev/null 2>&1")
	local code = luci.sys.exec("uci -q get wifiauth.main.cloud_bind_code 2>/dev/null | tr -d ' \\n'")
	code = code and code:gsub("[^0-9a-fA-F]", "") or ""
	if #code >= 16 then
		luci.sys.call("/usr/share/wifiauth/ikcloud.sh bind '" .. code .. "' >/tmp/wifiauth/ikcloud.log 2>&1")
		luci.sys.call("uci -q delete wifiauth.main.cloud_bind_code; uci commit wifiauth")
	end
end

return m
