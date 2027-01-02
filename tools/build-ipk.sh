#!/bin/bash
# ============================================================================
# build-ipk.sh —— 在电脑上（Git Bash / Linux / macOS）把仓库里的文件打成 OpenWrt ipk，输出到 dist/
#
#   用法：  bash tools/build-ipk.sh
#   产物：  dist/wifiauth_1.0.0-1_all.ipk
#           dist/luci-app-wifiauth_1.0.0-1_all.ipk
#
#   ipk 格式（OpenWrt 24.10 opkg 认的）：gzip( tar( debian-binary, control.tar.gz, data.tar.gz ) )
#   data.tar.gz 里的文件清单 / 权限 与 wifiauth/Makefile、luci-app-wifiauth/Makefile 的 install 段一致。
# ============================================================================
set -e
cd "$(dirname "$0")/.."
REPO="$(pwd)"
OUT="$REPO/dist"
VER=1.0.0-1
mkdir -p "$OUT"

S="$(mktemp -d)"
trap 'rm -rf "$S"' EXIT

TAR="tar --owner=0 --group=0 --numeric-owner"

# 拷一个文件并设权限：put <源> <目标> <权限>
put() {
	mkdir -p "$(dirname "$2")"
	cp "$1" "$2"
	chmod "$3" "$2"
}

# 把 data 目录打成一个 ipk：mk_ipk <名字> <data目录> <control目录>
#   ⚠ 外层 tar 里的两个成员必须叫 ./control.tar.gz 和 ./data.tar.gz（opkg 按名字找），不能带包名前缀
mk_ipk() {
	local name="$1" data="$2" ctl="$3"
	local o="$S/out-$name"
	mkdir -p "$o"
	$TAR -C "$ctl" -czf "$o/control.tar.gz" .
	$TAR -C "$data" -czf "$o/data.tar.gz" .
	printf '2.0\n' > "$o/debian-binary"
	$TAR -C "$o" -czf "$S/$name.ipk" ./debian-binary ./control.tar.gz ./data.tar.gz
	mv -f "$S/$name.ipk" "$OUT/${name}_${VER}_all.ipk"
	echo "built $OUT/${name}_${VER}_all.ipk"
}

# ============================================================================
# 1) wifiauth
# ============================================================================
W="$S/wifiauth"
D="$W/data"
put wifiauth/files/wifiauth.init                  "$D/etc/init.d/wifiauth"                            0755
put wifiauth/files/wifiauth.config                "$D/etc/config/wifiauth"                            0644
put wifiauth/files/wifiauth.sh                    "$D/usr/share/wifiauth/wifiauth.sh"                 0755
put wifiauth/files/wf_devices.sh                  "$D/usr/share/wifiauth/wf_devices.sh"               0755
put wifiauth/files/portal/portal.html             "$D/usr/share/wifiauth/portal/portal.html"          0644
put wifiauth/files/portal/custom.html.example     "$D/usr/share/wifiauth/portal/custom.html.example"  0644
put wifiauth/files/portal/cgi-bin/portal          "$D/usr/share/wifiauth/portal/cgi-bin/portal"       0755
put wifiauth/files/portal/img/default-avatar.svg   "$D/usr/share/wifiauth/portal/img/default-avatar.svg"   0644
put wifiauth/files/portal/img/default-bg.svg       "$D/usr/share/wifiauth/portal/img/default-bg.svg"       0644
put wifiauth/files/portal/img/default-carousel.svg "$D/usr/share/wifiauth/portal/img/default-carousel.svg" 0644
# 站内图片对外地址 /wifiauth-img/...（不带端口号）：认证页 uhttpd 读 portal/wifiauth-img，主 uhttpd 读 /www/wifiauth-img
for _img in default-avatar.svg default-bg.svg default-carousel.svg; do
	put "wifiauth/files/portal/img/$_img" "$D/usr/share/wifiauth/portal/wifiauth-img/$_img" 0644
	put "wifiauth/files/portal/img/$_img" "$D/www/wifiauth-img/$_img" 0644
done
# 80 端口认证页入口（portal_port80=1 时主 uhttpd 的 /cgi-bin/portal → 认证页 CGI）
put wifiauth/files/www-cgi-portal                 "$D/www/cgi-bin/portal"                             0755
# 插件数据随路由器系统备份（sysupgrade）：配置 + 上传的认证页图片 + 自定义模板
put wifiauth/files/wifiauth.keep.d                 "$D/lib/upgrade/keep.d/wifiauth"                    0644

C="$W/control"
mkdir -p "$C"
cat > "$C/control" <<'EOF'
Package: wifiauth
Version: 1.0.0-1
Depends: nftables, uhttpd, dnsmasq, openssl-util
Source: openwrt-wifiauth
SourceName: wifiauth
Maintainer: AWA <https://www.akkdiy.cn>
URL: https://github.com/awahello/openwrt-wifiauth
License: PolyForm-Noncommercial-1.0.0
Section: net
Architecture: all
Installed-Size: 60
Description: Local captive portal WiFi authentication for OpenWrt
 (auth page: password / user-pass / trial / voucher / TOTP dynamic code, MAC whitelist, nftables enforcement).
EOF
printf '/etc/config/wifiauth\n' > "$C/conffiles"
cat > "$C/postinst" <<'EOF'
#!/bin/sh
[ -n "$IPKG_INSTROOT" ] && exit 0
# 清理旧版云端认证 / 云端模板残留文件（升级安装时旧文件不会自动删）
rm -f /usr/share/wifiauth/ikcloud.sh /usr/share/wifiauth/ikrclink.lua 2>/dev/null
rm -rf /usr/share/wifiauth/ikcloud /usr/share/wifiauth/portal/templates 2>/dev/null
# 旧版静态 index.html / default.html（uhttpd 会把 / 直接静态返回它们，不经过 CGI 302）→ 删掉
rm -f /usr/share/wifiauth/portal/index.html /usr/share/wifiauth/portal/default.html 2>/dev/null
# 配置里有认证密码 / TOTP 密钥 → 只允许 root 读
chmod 0600 /etc/config/wifiauth 2>/dev/null
/etc/init.d/wifiauth enable 2>/dev/null
# 用 start 而不是 restart：升级时 prerm 已停服务并留了 120 秒内的已认证设备快照（auth_cache），
# start 会直接恢复（设备不用重新认证）；首次安装 enabled=0 时 start 什么也不做
/etc/init.d/wifiauth start 2>/dev/null
exit 0
EOF
cat > "$C/prerm" <<'EOF'
#!/bin/sh
if [ -z "$IPKG_INSTROOT" ]; then
	# 升级 / 卸载前：先把已认证设备快照到 /tmp/wifiauth/auth_cache（postinst 的 start 在 120 秒内会自动恢复，
	# 这样 opkg 升级 / 重装不用全屋设备重新认证），再停服务；最后清掉本插件加在主 dnsmasq 里的认证页域名解析
	if [ -f /usr/share/wifiauth/wifiauth.sh ]; then
		( . /usr/share/wifiauth/wifiauth.sh; wf_snapshot_auth; wf_stop; wf_dns_clear ) >/dev/null 2>&1
	else
		/etc/init.d/wifiauth stop 2>/dev/null
	fi
fi
exit 0
EOF
chmod 0755 "$C/postinst" "$C/prerm"
chmod 0644 "$C/control" "$C/conffiles"
mk_ipk wifiauth "$D" "$C"

# ============================================================================
# 2) luci-app-wifiauth
# ============================================================================
L="$S/luci-app-wifiauth"
D="$L/data"
LR="luci-app-wifiauth/root"
put "$LR/usr/lib/lua/luci/controller/wifiauth.lua"  "$D/usr/lib/lua/luci/controller/wifiauth.lua"   0644
put "$LR/usr/lib/lua/luci/model/cbi/wifiauth.lua"   "$D/usr/lib/lua/luci/model/cbi/wifiauth.lua"     0644
put "$LR/usr/lib/lua/luci/view/wifiauth/picker.htm" "$D/usr/lib/lua/luci/view/wifiauth/picker.htm"   0644
put "$LR/usr/share/rpcd/acl.d/luci-app-wifiauth.json" "$D/usr/share/rpcd/acl.d/luci-app-wifiauth.json" 0644

C="$L/control"
mkdir -p "$C"
cat > "$C/control" <<'EOF'
Package: luci-app-wifiauth
Version: 1.0.0-1
Depends: wifiauth, luci-compat
Source: openwrt-wifiauth
SourceName: luci-app-wifiauth
Maintainer: AWA <https://www.akkdiy.cn>
URL: https://github.com/awahello/openwrt-wifiauth
License: PolyForm-Noncommercial-1.0.0
Section: luci
Architecture: all
Installed-Size: 20
Description: LuCI configuration page for wifiauth
EOF
cat > "$C/postinst" <<'EOF'
#!/bin/sh
rm -f /usr/lib/lua/luci/view/wifiauth/mode.htm 2>/dev/null
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null
exit 0
EOF
chmod 0755 "$C/postinst"
chmod 0644 "$C/control"
mk_ipk luci-app-wifiauth "$D" "$C"
