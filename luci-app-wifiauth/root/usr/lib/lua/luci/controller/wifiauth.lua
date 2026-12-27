-- luci-app-wifiauth: 菜单入口（LuCI → 服务 → WiFi 认证）
-- 依赖 luci-compat（Lua 版 LuCI 运行时）
module("luci.controller.wifiauth", package.seeall)

function index()
	if not nixio.fs.access("/etc/config/wifiauth") then
		return
	end

	local page = entry({"admin", "services", "wifiauth"}, cbi("wifiauth"), _("WiFi 认证"), 60)
	page.dependent = true
end
