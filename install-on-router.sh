#!/bin/sh
# ============================================================================
# install-on-router.sh —— 在 OpenWrt 路由器上执行，把 wifiauth 装进系统（不走 opkg/apk）
#
#   用法（在电脑上）：
#     scp -O -r openwrt-wifiauth root@192.168.1.1:/tmp/
#     ssh root@192.168.1.1 'sh /tmp/openwrt-wifiauth/install-on-router.sh'
#
#   注意：不用 `install` 命令（OpenWrt 的 busybox 没有这个 applet），改用 cp + chmod。
# ============================================================================
set -e

SRC="$(cd "$(dirname "$0")" && pwd)"

echo "[1/4] 拷贝 wifiauth 文件..."
mkdir -p /usr/share/wifiauth/portal/cgi-bin
cp "$SRC/wifiauth/files/wifiauth.sh"           /usr/share/wifiauth/wifiauth.sh
cp "$SRC/wifiauth/files/wf_devices.sh"         /usr/share/wifiauth/wf_devices.sh
cp "$SRC/wifiauth/files/portal/cgi-bin/portal" /usr/share/wifiauth/portal/cgi-bin/portal
cp "$SRC/wifiauth/files/portal/portal.html"    /usr/share/wifiauth/portal/portal.html
cp "$SRC/wifiauth/files/portal/custom.html.example" /usr/share/wifiauth/portal/custom.html.example
mkdir -p /usr/share/wifiauth/portal/img
cp "$SRC/wifiauth/files/portal/img/"*.svg      /usr/share/wifiauth/portal/img/
cp "$SRC/wifiauth/files/wifiauth.init"         /etc/init.d/wifiauth
# 80 端口认证页入口（portal_port80=1 时主 uhttpd 的 /cgi-bin/portal → 认证页 CGI）
mkdir -p /www/cgi-bin
cp "$SRC/wifiauth/files/www-cgi-portal"        /www/cgi-bin/portal
# 插件数据随路由器系统备份（sysupgrade / LuCI 生成备份）
mkdir -p /lib/upgrade/keep.d
cp "$SRC/wifiauth/files/wifiauth.keep.d"       /lib/upgrade/keep.d/wifiauth
chmod 0755 /usr/share/wifiauth/wifiauth.sh /usr/share/wifiauth/wf_devices.sh /usr/share/wifiauth/portal/cgi-bin/portal /etc/init.d/wifiauth /www/cgi-bin/portal
chmod 0644 /usr/share/wifiauth/portal/portal.html /usr/share/wifiauth/portal/custom.html.example /usr/share/wifiauth/portal/img/*.svg /lib/upgrade/keep.d/wifiauth
# 清理旧版云端认证 / 云端模板残留文件
rm -f /usr/share/wifiauth/ikcloud.sh /usr/share/wifiauth/ikrclink.lua 2>/dev/null
rm -rf /usr/share/wifiauth/ikcloud /usr/share/wifiauth/portal/templates 2>/dev/null
# 旧版静态 index.html / default.html 删掉：访问 / 时交给 CGI 统一 302 跳认证页
rm -f /usr/share/wifiauth/portal/index.html /usr/share/wifiauth/portal/default.html 2>/dev/null

if [ -f /etc/config/wifiauth ]; then
	echo "  /etc/config/wifiauth 已存在 → 保留原配置"
else
	cp "$SRC/wifiauth/files/wifiauth.config" /etc/config/wifiauth
	chmod 0600 /etc/config/wifiauth
fi

echo "[2/4] 拷贝 LuCI 页面（Lua 版，需要 luci-compat）..."
mkdir -p /usr/lib/lua/luci/controller /usr/lib/lua/luci/model/cbi /usr/lib/lua/luci/view/wifiauth /usr/share/rpcd/acl.d
cp "$SRC/luci-app-wifiauth/root/usr/lib/lua/luci/controller/wifiauth.lua"    /usr/lib/lua/luci/controller/wifiauth.lua
cp "$SRC/luci-app-wifiauth/root/usr/lib/lua/luci/model/cbi/wifiauth.lua"     /usr/lib/lua/luci/model/cbi/wifiauth.lua
cp "$SRC/luci-app-wifiauth/root/usr/lib/lua/luci/view/wifiauth/picker.htm"   /usr/lib/lua/luci/view/wifiauth/picker.htm
cp "$SRC/luci-app-wifiauth/root/usr/share/rpcd/acl.d/luci-app-wifiauth.json" /usr/share/rpcd/acl.d/luci-app-wifiauth.json
rm -f /usr/lib/lua/luci/view/wifiauth/mode.htm 2>/dev/null
chmod 0644 /usr/lib/lua/luci/controller/wifiauth.lua /usr/lib/lua/luci/model/cbi/wifiauth.lua \
	/usr/lib/lua/luci/view/wifiauth/picker.htm \
	/usr/share/rpcd/acl.d/luci-app-wifiauth.json

echo "[3/4] 清 LuCI 缓存..."
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null

echo "[4/4] 启用服务（配置里 enabled 还是 0，所以不会真的生效）..."
/etc/init.d/wifiauth enable
/etc/init.d/wifiauth restart || true

echo
command -v openssl >/dev/null 2>&1 || echo "⚠ 没装 openssl：动态验证码（TOTP）校验要用它 → opkg install openssl-util / apk add openssl-util"
echo "装好了。去 LuCI → 服务 → WiFi 认证 里：勾启用、设密码、保存并应用。"
echo "（或命令行：uci set wifiauth.main.enabled=1; uci set wifiauth.main.password='xxx'; uci commit wifiauth; /etc/init.d/wifiauth restart）"
