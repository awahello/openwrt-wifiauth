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
put wifiauth/files/ikcloud.sh                     "$D/usr/share/wifiauth/ikcloud.sh"                  0755
put wifiauth/files/wf_devices.sh                  "$D/usr/share/wifiauth/wf_devices.sh"               0755
put wifiauth/files/ikrclink.lua                   "$D/usr/share/wifiauth/ikrclink.lua"                0755
put wifiauth/files/ikcloud/client.crt             "$D/usr/share/wifiauth/ikcloud/client.crt"          0644
put wifiauth/files/ikcloud/client.key             "$D/usr/share/wifiauth/ikcloud/client.key"          0644
put wifiauth/files/ikcloud/openssl.cnf            "$D/usr/share/wifiauth/ikcloud/openssl.cnf"         0644
put wifiauth/files/portal/index.html              "$D/usr/share/wifiauth/portal/index.html"           0644
put wifiauth/files/portal/default.html            "$D/usr/share/wifiauth/portal/default.html"         0644
put wifiauth/files/portal/custom.html.example     "$D/usr/share/wifiauth/portal/custom.html.example"  0644
put wifiauth/files/portal/cgi-bin/portal          "$D/usr/share/wifiauth/portal/cgi-bin/portal"       0755
put wifiauth/files/portal/img/default-avatar.svg   "$D/usr/share/wifiauth/portal/img/default-avatar.svg"   0644
put wifiauth/files/portal/img/default-bg.svg       "$D/usr/share/wifiauth/portal/img/default-bg.svg"       0644
put wifiauth/files/portal/img/default-carousel.svg "$D/usr/share/wifiauth/portal/img/default-carousel.svg" 0644
put "wifiauth/files/portal/templates/custom/index.html"    "$D/usr/share/wifiauth/portal/templates/custom/index.html"    0644
put "wifiauth/files/portal/templates/custom/password.html" "$D/usr/share/wifiauth/portal/templates/custom/password.html" 0644
put "wifiauth/files/portal/templates/custom/end.html"      "$D/usr/share/wifiauth/portal/templates/custom/end.html"      0644

C="$W/control"
mkdir -p "$C"
cat > "$C/control" <<'EOF'
Package: wifiauth
Version: 1.0.0-1
Depends: nftables, uhttpd, dnsmasq, curl
Source: openwrt-wifiauth
SourceName: wifiauth
License: PolyForm-Noncommercial-1.0.0
Section: net
Architecture: all
Installed-Size: 60
Description: OpenWrt iKuai-style captive portal WiFi authentication
 (local auth page + iKuai-compatible webauth backend + iKuai cloud bind + rclink keepalive).
EOF
printf '/etc/config/wifiauth\n' > "$C/conffiles"
cat > "$C/postinst" <<'EOF'
#!/bin/sh
[ -n "$IPKG_INSTROOT" ] && exit 0
/etc/init.d/wifiauth enable 2>/dev/null
/etc/init.d/wifiauth restart 2>/dev/null
exit 0
EOF
cat > "$C/prerm" <<'EOF'
#!/bin/sh
[ -n "$IPKG_INSTROOT" ] || /etc/init.d/wifiauth stop 2>/dev/null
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
put "$LR/usr/lib/lua/luci/view/wifiauth/mode.htm"   "$D/usr/lib/lua/luci/view/wifiauth/mode.htm"     0644
put "$LR/usr/share/rpcd/acl.d/luci-app-wifiauth.json" "$D/usr/share/rpcd/acl.d/luci-app-wifiauth.json" 0644

C="$L/control"
mkdir -p "$C"
cat > "$C/control" <<'EOF'
Package: luci-app-wifiauth
Version: 1.0.0-1
Depends: wifiauth, luci-compat
Source: openwrt-wifiauth
SourceName: luci-app-wifiauth
License: PolyForm-Noncommercial-1.0.0
Section: luci
Architecture: all
Installed-Size: 20
Description: LuCI configuration page for wifiauth
EOF
cat > "$C/postinst" <<'EOF'
#!/bin/sh
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null
exit 0
EOF
chmod 0755 "$C/postinst"
chmod 0644 "$C/control"
mk_ipk luci-app-wifiauth "$D" "$C"
