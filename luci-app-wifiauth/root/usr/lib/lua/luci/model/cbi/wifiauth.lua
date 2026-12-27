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

local m, s, o

-- 读 wifiauth.main 下的 uci 值（列表值会以空格分隔返回）
local function uci_get(opt)
	local v = luci.sys.exec("uci -q get wifiauth.main." .. opt .. " 2>/dev/null | tr -d '\\n'")
	return v or ""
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

-- 已经免认证的 MAC 集合（弹窗里给这些设备打「已免认证」标记）
local bypassed = {}
for mac in uci_get("bypass_mac"):gmatch("%x%x:%x%x:%x%x:%x%x:%x%x:%x%x") do
	bypassed[mac:lower()] = true
end

-- 当前认证模式（页面首次加载时给「按模式显隐」的初始 CSS 用）
local cur_backend = uci_get("backend")
if cur_backend == "" then cur_backend = "local" end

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

o = s:option(Value, "page_title", translate("页面标题"))
o.default = "WiFi 认证"
o.rmempty = true

o = s:option(Value, "page_contact", translate("联系方式"))
o.placeholder = "微信:Akk_NR"
o.rmempty = true

o = s:option(Value, "page_intro", translate("简介"))
o.rmempty = true

o = s:option(Value, "logo", translate("LOGO 图片"))
o.placeholder = "/img/logo.png"
o.description = translate("把图片放到 /usr/share/wifiauth/portal/img/logo.png，这里填 /img/logo.png；也可填外网 URL")
o.rmempty = true

o = s:option(DynamicList, "carousel", translate("轮播图"),
	translate("最多 5 张，每张填一个地址（/img/1.jpg 或外网 URL）"))
o.rmempty = true

o = s:option(Value, "redirect_url", translate("认证成功后跳转至"))
o.default = "https://www.baidu.com"
o.rmempty = true

-- ========== 本地模拟 · 认证方式（backend=local 才显示） ==========
s = m:section(TypedSection, "wifiauth", translate("本地模拟 · 认证方式"))
s.anonymous = true
s.addremove = false

o = s:option(ListValue, "auth_mode", translate("认证方式"))
o:value("password", translate("固定密码"))
o:value("click", translate("一键认证（点一下就行）"))
o:value("voucher", translate("卡密（一次性码）"))
o.default = "password"
o.rmempty = false

o = s:option(Value, "password", translate("认证密码"))
o.password = true
o.rmempty = true

o = s:option(DynamicList, "vouchers", translate("卡密列表"))
o.rmempty = true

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

o = s:option(DynamicList, "allow_ip", translate("公网 IP 白名单"),
	translate("这些 IP 不认证也能访问"))

o = s:option(DynamicList, "allow_domain", translate("域名白名单（HTTP）"),
	translate("不认证也能访问这些域名的 HTTP（每行一个域名，例：qq.com）"))

o = s:option(DynamicList, "allow_domain_https", translate("HTTPS 域名白名单"),
	translate("不认证也能访问这些域名的 HTTPS（每行一个域名，例：baidu.com）"))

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
	end

	-- ④ 把上面的改动落盘（25.12：提交 rpcd 会话里的 uci 暂存；23.05：libuci 游标 commit）
	uci:commit("wifiauth")

	-- ⑤ 重启服务让配置生效（enabled=0 时 restart 什么也不做）
	luci.sys.call("/etc/init.d/wifiauth restart >/dev/null 2>&1")
end

return m
