#!/bin/sh
# uninstall-on-router.sh —— 在 OpenWrt 路由器上把 wifiauth 卸干净（在路由器上执行）
#   stop 会删掉 inet wifiauth 的 nft 表 + 两个进程，网络立刻恢复原样
set -e

[ -x /etc/init.d/wifiauth ] && /etc/init.d/wifiauth stop || true
[ -x /etc/init.d/wifiauth ] && /etc/init.d/wifiauth disable || true
# 清掉插件在主 dnsmasq 里加的认证页域名解析（只删自己加的那条）
[ -f /usr/share/wifiauth/wifiauth.sh ] && ( . /usr/share/wifiauth/wifiauth.sh; wf_dns_clear ) >/dev/null 2>&1 || true

rm -f /www/cgi-bin/portal
rm -f /etc/init.d/wifiauth
rm -f /etc/config/wifiauth
rm -rf /usr/share/wifiauth
rm -f /lib/upgrade/keep.d/wifiauth
rm -f /usr/lib/lua/luci/controller/wifiauth.lua
rm -f /usr/lib/lua/luci/model/cbi/wifiauth.lua
rm -rf /usr/lib/lua/luci/view/wifiauth
rm -f /usr/share/rpcd/acl.d/luci-app-wifiauth.json
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null
rm -rf /tmp/wifiauth

# 兜底：万一 nft 表还在，删掉
nft delete table inet wifiauth 2>/dev/null || true

echo "wifiauth 已卸载，nft 表已删，网络恢复原样。"
