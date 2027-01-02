#!/bin/sh
# ============================================================================
# wifiauth.sh —— OpenWrt 本地 WiFi 认证（captive portal）核心脚本
#
#   用法: wifiauth.sh start|stop|restart|status|reload|totp|totp-new
#         （totp 打印动态验证码 otpauth:// 链接；totp-new 重新生成密钥并打印）
#
#   设计原则（用户要求：不能影响 OpenWrt 别的功能和网络）：
#     1. 只建自己的 nftables 表 `inet wifiauth`，绝不改 fw4 的表/规则；
#     2. 默认「只对 LAN 接口生效」（lan_only=1）：nft 规则只匹配 iifname = lan_iface（默认 br-lan，含接在 LAN 上的
#        WiFi AP 客户端）；WireGuard / Tailscale 等隧道接口一条规则都不写、不拦截、不劫持 DNS → 走 VPN 访问内网设备 /
#        路由器后台（LuCI）完全不受影响。只有把 lan_only 设为 0 时才把附加三层接口（lan_extra，如 wg0 / tailscale0）
#        纳入认证（这些接口没有 MAC，按 ip saddr 用 auth_ip 集合匹配）；别的接口/VLAN 一点不碰；
#     3. 已认证（MAC 在 auth / 三层 IP 在 auth_ip）或免认证 MAC（bypass 集合）用 `return`
#        把包还给 fw4 原规则（不 accept，免得绕过 fw4）；其余**一律**只能看认证页、不能用网；
#     4. stop 把 nft 表、dnsmasq/uhttpd 实例、临时文件全清 → 网络立刻恢复原样；
#     5. 不改 /etc/config/network、/etc/config/firewall；
#        劫持用 dnsmasq 是单独实例（<lan_ip>:<dns_port>），认证页是单独 uhttpd 实例（:portal_port）；
#        主 dnsmasq 只在设置了认证页域名（portal_host）时加一条本地 A 记录（dhcp.@dnsmasq[0].address），
#        让已认证设备也能解析该域名（卸载时删掉；stop 不停用这条解析，避免每次重启都 reload 主 dnsmasq）。
#
#   认证方式（全部本地判定）：密码 / 用户认证 / 试用 / 上网码 / 动态验证码（TOTP）。
#   动态验证码的密钥由后台生成（uci totp_secret，工具函数 wf_totp_*），验证用 openssl HMAC-SHA1。
#
#   依赖：nftables(fw4) 的 nft 命令、dnsmasq、uhttpd、iproute2(ip)、busybox、openssl-util（TOTP 校验）。
#   适用：OpenWrt 22.03+（fw4 / nftables）。21.02 及更早用 iptables，不适用。
# ============================================================================

WF_DIR=/usr/share/wifiauth
WF_TMP=/tmp/wifiauth
WF_PID_UHTTPD="$WF_TMP/uhttpd.pid"
WF_PID_DNS="$WF_TMP/dnsmasq.pid"
WF_LOG="$WF_TMP/wifiauth.log"
WF_AUTHDB="$WF_TMP/authdb"          # 已认证设备记录：mac|ip|方式|用户|过期时间戳(0=永久)|主机名|认证时间
WF_AUTH_CACHE="$WF_TMP/auth_cache"  # restart 前把 auth 集合快照存这里，start 后恢复（改配置不掉线）

# ---- 小工具 ----
wf_uci() { uci -q get "wifiauth.main.$1" 2>/dev/null; }

wf_log() {
	mkdir -p "$WF_TMP" 2>/dev/null
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$WF_LOG" 2>/dev/null
}

# 取接口的 IPv4 地址
wf_lan_ip() {
	ip -4 addr show dev "$1" 2>/dev/null | sed -n 's/^ *inet \([0-9.]*\)\/.*/\1/p' | head -n1
}

# ---- 认证页域名（固定为 wifiauth.akkdiy.cn，后台不可修改）----
# 认证页域名锁定为下面这个值：后台界面只读显示、不提供修改；即使有人手动改 uci portal_host 也不生效
# （本脚本的本地 DNS 记录、认证页 CGI 的地址生成都只认这个常量，想换域名改这一处即可）。
WF_FIXED_PORTAL_HOST="wifiauth.akkdiy.cn"
# 认证成功后跳转地址：锁定为下面这个值（后台只读不可改；认证页「继续上网 →」/ 免认证设备的 action=go 都 302 到这里）
# 即使有人手动改 uci redirect_url 也不生效；想换地址改这一处即可（LuCI 的 FIXED_REDIRECT_URL 同步改）。
WF_FIXED_REDIRECT_URL="https://www.akkdiy.cn"
# 规范化域名：小写、去空白；必须是合法域名（含点、至少一个字母、每段不以 - 开头结尾）；不合法返回空
wf_norm_host() {
	local h
	h="$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -d ' \t\r\n')"
	[ -n "$h" ] && [ "${#h}" -le 253 ] || return 0
	printf '%s' "$h" | grep -qE '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' || return 0
	case "$h" in *[a-z]*) ;; *) return 0 ;; esac   # 至少一个字母（排除 IPv4）
	printf '%s' "$h"
}

# 让主 dnsmasq 把认证页域名解析到本机（主要给已认证设备用；未认证设备的 DNS 已被本插件私有 dnsmasq 劫持，所有域名都答 lan_ip）
#   做法：在主 dnsmasq 配置里维护一条本地 A 记录 `address=/<portal_host>/<lan_ip>`（uci dhcp.@dnsmasq[0].address），
#   自己加的那条记在 uci wifiauth.main.portal_dns_entry → 改域名 / 清空域名时能删掉旧条目；
#   只有真的变了才提交 dhcp 配置并 reload 主 dnsmasq（约 1 秒，不重启网络）。
#   这样认证通过后点「退出登录」或重新打开 http://<域名>:<端口>/ 也能解析到路由器（否则会解析到公网记录）。

# 主 dnsmasq 是否在监听（默认 53 端口；本插件自己的劫持 dnsmasq 监听的是 15353，不算）
#   注意：主 dnsmasq 同时负责全屋 DHCP + DNS，它挂了会「连上 WiFi 也拿不到 IP / 不弹认证页 / 全屋断网」
wf_dnsmasq_alive() {
	local port
	port="$(uci -q get dhcp.@dnsmasq[0].port 2>/dev/null)"
	case "$port" in ''|*[!0-9]*) port=53 ;; esac
	netstat -lntu 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}\$"
}

# 让主 dnsmasq 重新加载配置：reload 后确认它还在监听，没起来就兜底 restart / start
#   实测遇到过 reload 后主 dnsmasq 进入 crash loop 停掉（procd: in a crash loop）→ 全屋 DNS/DHCP 全断；
#   这里自动救回并写日志，保证插件改 dnsmasq 配置不会把家里网络搞断。
wf_dnsmasq_reload() {
	local i=0
	[ -x /etc/init.d/dnsmasq ] || return 0
	/etc/init.d/dnsmasq reload >/dev/null 2>&1
	# 等最多 ~3 秒看主 dnsmasq 是否正常监听（reload 是异步的）
	while [ "$i" -lt 3 ]; do
		wf_dnsmasq_alive && return 0
		sleep 1
		i=$((i + 1))
	done
	wf_log "WARN: main dnsmasq not listening after reload, restarting"
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	sleep 1
	if ! wf_dnsmasq_alive; then
		/etc/init.d/dnsmasq start >/dev/null 2>&1
		sleep 1
	fi
	if wf_dnsmasq_alive; then
		wf_log "main dnsmasq recovered after restart"
	else
		wf_log "ERROR: main dnsmasq still not listening"
	fi
	return 0
}

wf_dns_sync() {
	local lan_ip="$1" host want prev cur changed=0
	host="$(wf_norm_host "$WF_FIXED_PORTAL_HOST")"
	want=""
	[ -n "$host" ] && [ -n "$lan_ip" ] && want="/$host/$lan_ip"
	prev="$(wf_uci portal_dns_entry)"
	cur="$(uci -q get dhcp.@dnsmasq[0].address 2>/dev/null)"
	if [ "$prev" = "$want" ]; then
		# 没有变化：确认条目还在（防止被手动删掉）→ 还在就直接返回，不 reload
		if [ -z "$want" ]; then return 0; fi
		case " $cur " in *" $want "*) return 0 ;; esac
	fi
	# 删旧条目
	if [ -n "$prev" ] && [ "$prev" != "$want" ]; then
		uci -q del_list "dhcp.@dnsmasq[0].address=$prev" && changed=1
	fi
	# 加新条目（已经在就不重复加）
	if [ -n "$want" ]; then
		case " $cur " in
			*" $want "*) ;;
			*) uci -q add_list "dhcp.@dnsmasq[0].address=$want" && changed=1 ;;
		esac
	fi
	[ "$changed" = "1" ] && uci -q commit dhcp
	if [ -n "$want" ]; then
		uci -q set "wifiauth.main.portal_dns_entry=$want"
	else
		uci -q delete wifiauth.main.portal_dns_entry 2>/dev/null
	fi
	uci -q commit wifiauth 2>/dev/null
	if [ "$changed" = "1" ]; then
		wf_dnsmasq_reload
		wf_log "portal host dns: [$prev] -> [$want] (main dnsmasq reloaded)"
	fi
	return 0
}

# 清掉本插件在主 dnsmasq 里加的那条解析记录（卸载时用）
wf_dns_clear() {
	local prev
	prev="$(wf_uci portal_dns_entry)"
	[ -n "$prev" ] || return 0
	uci -q del_list "dhcp.@dnsmasq[0].address=$prev" && uci -q commit dhcp
	uci -q delete wifiauth.main.portal_dns_entry 2>/dev/null
	uci -q commit wifiauth 2>/dev/null
	wf_dnsmasq_reload
	wf_log "portal host dns cleared: $prev"
	return 0
}

# ---- 主 uhttpd 根路径（/）入口 index_page 管理（portal_port80=1 时用）----
# 把 /etc/config/uhttpd 的 uhttpd.main.index_page 改成 cgi-bin/portal（/www/cgi-bin/portal → 认证页 CGI）：
#   已认证设备打开 http://wifiauth.akkdiy.cn/ 仍显示认证页（✅ 已认证 / 继续上网 → / 退出登录），不再跳到 /cgi-bin/luci/；
#   管理员用 IP 打开 http://<路由器IP>/ 时由认证页 CGI 302 回 /cgi-bin/luci/（LuCI 后台访问不受影响）。
#   原值记在 uci wifiauth.main.portal_uhttpd_index_prev（portal_uhttpd_index_set=1 表示是插件改的），
#   停用 / stop / 卸载时 wf_uhttpd_index_restore 恢复原值；只有值真的变了才提交 uhttpd 配置并重启主 uhttpd。
wf_uhttpd_index_apply() {
	local cur
	[ -f /etc/config/uhttpd ] || return 0
	cur="$(uci -q get uhttpd.main.index_page 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"
	if [ "$cur" = "cgi-bin/portal" ]; then
		# 已经是目标值（例如手动设过 / 上次异常退出）：补记原值，保证停用或卸载时能恢复
		if [ "$(wf_uci portal_uhttpd_index_set)" != "1" ]; then
			uci -q set "wifiauth.main.portal_uhttpd_index_prev=cgi-bin/luci"
			uci -q set "wifiauth.main.portal_uhttpd_index_set=1"
			uci -q commit wifiauth
		fi
		return 0
	fi
	if [ "$(wf_uci portal_uhttpd_index_set)" != "1" ]; then
		uci -q set "wifiauth.main.portal_uhttpd_index_prev=$cur"
		uci -q set "wifiauth.main.portal_uhttpd_index_set=1"
		uci -q commit wifiauth
	fi
	uci -q delete uhttpd.main.index_page
	uci -q set "uhttpd.main.index_page=cgi-bin/portal"
	uci -q commit uhttpd
	/etc/init.d/uhttpd restart >/dev/null 2>&1
	wf_log "uhttpd index_page -> cgi-bin/portal (was [$cur])"
	return 0
}
wf_uhttpd_index_restore() {
	local cur prev
	[ "$(wf_uci portal_uhttpd_index_set)" = "1" ] || return 0
	cur="$(uci -q get uhttpd.main.index_page 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"
	prev="$(wf_uci portal_uhttpd_index_prev)"
	[ -n "$prev" ] || prev="cgi-bin/luci"
	# 只有现在还是插件改的值才恢复，避免覆盖用户后来手动改的设置
	if [ "$cur" = "cgi-bin/portal" ] && [ -f /etc/config/uhttpd ]; then
		uci -q delete uhttpd.main.index_page
		uci -q set "uhttpd.main.index_page=$prev"
		uci -q commit uhttpd
		/etc/init.d/uhttpd restart >/dev/null 2>&1
		wf_log "uhttpd index_page restored -> $prev"
	fi
	uci -q delete wifiauth.main.portal_uhttpd_index_prev
	uci -q delete wifiauth.main.portal_uhttpd_index_set
	uci -q commit wifiauth
	return 0
}

# ---- 隐藏端口号（uci portal_port80=1）----
# 在 LuCI（主 uhttpd，80 端口）的 cgi-bin 下放一个转发脚本 /www/cgi-bin/portal → 认证页 CGI。
#   用途：已认证设备访问 http://<域名或IP>/cgi-bin/portal（不带端口）或根路径 /（index_page）时由主 uhttpd 执行（nft 对已认证设备不再重定向 80）；
#   未认证设备的 80 端口仍被 nft redirect 到 :portal_port，走认证页 uhttpd，不经过这个文件。
#   安装包已带这个文件；这里兜底一次（sysupgrade 重置 /www 或被误删时自动补回）；不是本插件的同名文件不覆盖。
# 站内图片同步：认证页 HTML 里图片一律用根路径 /wifiauth-img/...（不带端口号，页面和图片都走 80 端口）。
#   未认证设备：80 端口被 nft redirect 到认证页 uhttpd（home=$WF_DIR/portal）→ 读 portal/wifiauth-img/...；
#   已认证设备：走主 uhttpd（home=/www）→ 读 /www/wifiauth-img/...（认证成功页 / 认证页预览用）。
#   两处各放一份内置 SVG（1~2KB）；先放临时文件再 mv，避免同步瞬间读到半个文件。
wf_port80_assets_sync() {
	local src="$WF_DIR/portal/img" d f n
	[ -d "$src" ] || return 0
	for d in "$WF_DIR/portal/wifiauth-img" /www/wifiauth-img; do
		[ -d "$d" ] || mkdir -p "$d" 2>/dev/null || continue
		for f in "$src"/*.svg; do
			[ -f "$f" ] || continue
			n="${f##*/}"
			cp -f "$f" "$d/.$n.tmp" 2>/dev/null && mv -f "$d/.$n.tmp" "$d/$n" 2>/dev/null
			chmod 0644 "$d/$n" 2>/dev/null
		done
	done
	return 0
}

wf_port80_sync() {
	# 不管是否隐藏端口都同步一份站内图片（非隐藏模式页面在 :portal_port 上也要读 portal/wifiauth-img/...）
	wf_port80_assets_sync
	if [ "$(wf_uci portal_port80)" != "1" ]; then
		wf_uhttpd_index_restore
		return 0
	fi
	wf_uhttpd_index_apply
	local f="/www/cgi-bin/portal"
	[ -d /www ] || return 0
	if [ -f "$f" ] && grep -q 'wifiauth' "$f" 2>/dev/null; then
		[ -x "$f" ] || chmod 0755 "$f" 2>/dev/null
		return 0
	fi
	if [ -e "$f" ]; then
		wf_log "WARN: $f exists and is not wifiauth wrapper, skip"
		return 0
	fi
	mkdir -p /www/cgi-bin 2>/dev/null
	cat > "$f" <<'EOF'
#!/bin/sh
# wifiauth: 80 端口认证页入口（主 uhttpd 的 /cgi-bin/portal 转发到认证页 CGI；由安装包安装，wf_port80_sync 可兜底重建）
exec /usr/share/wifiauth/portal/cgi-bin/portal "$@"
EOF
	chmod 0755 "$f" 2>/dev/null
	wf_log "portal port80 wrapper ensured: $f"
	return 0
}

# 取「附加 LAN 侧三层接口」列表（WireGuard / Tailscale 这类没有 MAC 的隧道接口，一行一个）
#   为什么需要：客户端如果自己走 VPN 隧道连到路由器（例如管理用的 wg0），包是从 wg0 进来的，
#   不是 br-lan —— 只匹配 br-lan 的话这些包会直接进 LuCI / 主 dnsmasq，开了认证看到的反而是
#   OpenWrt 登录页（如 192.168.1.1）而不是认证页。
#   ⚠ 默认「只对 LAN 接口生效」（uci lan_only，只有明确写 0 才关闭）：
#     隧道接口（wg0 / tailscale0 …）不进 extra → nft 不给它们写任何规则、不劫持 DNS、不拦 443 →
#     走 VPN 访问内网设备 / 路由器后台（LuCI）完全不受影响；认证页 CGI 也把「源 IP 不在 LAN 网段」的客户端当无需认证处理。
#   lan_only=0 时才会用到 uci wifiauth.main.lan_extra（把隧道接口也纳入认证）：
#     · 写了接口名（空格分隔，如 "wg0 tailscale0"）→ 就用这些
#     · 写了 "none" → 不处理任何隧道（只认证 lan_iface 二层接口）
#     · 没写（空）→ 自动：/sys/class/net 里的 wg* / tailscale*，且
#         - 不是 lan_iface（$1）
#         - 不是默认路由所在网卡（wg 被拿来当 WAN 的情况，绝对不能劫持）
#         - 有 IPv4 地址
# 是否只对 LAN 接口生效（默认是：uci lan_only 没写或为 1 → 是；只有明确写 0 才把隧道接口纳入认证）
wf_lan_only() {
	[ "$(wf_uci lan_only)" != "0" ]
}
wf_extra_ifaces() {
	local lanif="$1" v x def
	wf_lan_only && return 0
	v="$(wf_uci lan_extra)"
	if [ "$v" = "none" ]; then return 0; fi
	if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
	def="$(ip route show default 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)"
	for x in $(ls /sys/class/net 2>/dev/null); do
		case "$x" in wg*|tailscale*) ;; *) continue ;; esac
		[ "$x" = "$lanif" ] && continue
		[ "$x" = "$def" ] && continue
		[ -n "$(wf_lan_ip "$x")" ] || continue
		echo "$x"
	done
}

# IP → MAC（先查邻居表；邻居表查不到再退回 DHCP 租约，保证刚认证的请求第一时间能按 MAC 放行）
wf_mac_by_ip() {
	[ -n "$1" ] || return 1
	local m
	m="$(ip neigh show 2>/dev/null | awk -v ip="$1" '
		$1 == ip { for (i = 1; i <= NF; i++) if ($i == "lladdr") { print tolower($(i + 1)); exit } }')"
	[ -n "$m" ] || m="$(awk -v ip="$1" 'tolower($3) == tolower(ip) { print tolower($2); exit }' /tmp/dhcp.leases 2>/dev/null)"
	[ -n "$m" ] && printf '%s' "$m"
}

# ---- 动态验证码（TOTP，RFC 6238：HMAC-SHA1 / 6 位 / 30 秒；兼容 Google Authenticator 等）----
# 密钥存 uci wifiauth.main.totp_secret（base32，字符表 A-Z2-7，32 位 = 160 bit，由后台生成）；
# 验证器 App 扫/导入 otpauth://totp/<issuer>:wifi?secret=...&issuer=<issuer>&algorithm=SHA1&digits=6&period=30
# 依赖 openssl 命令（OpenWrt 包 openssl-util）算 HMAC-SHA1；没装 openssl 时 wf_totp_verify 直接返回失败。
wf_totp_secret() { wf_uci totp_secret; }

# 生成新的随机密钥并写入 uci（输出现有/新密钥）
wf_totp_gen() {
	local s
	s="$(tr -dc 'A-Z2-7' < /dev/urandom 2>/dev/null | head -c 32)"
	[ "${#s}" -eq 32 ] || return 1
	uci -q set "wifiauth.main.totp_secret=$s" || return 1
	uci -q commit wifiauth
	printf '%s' "$s"
}

# 取密钥；还没有（或格式不对）就自动生成一个
wf_totp_ensure() {
	local s
	s="$(wf_totp_secret | tr -d ' \r\n')"
	case "$s" in
		''|*[!A-Z2-7]*) s="" ;;
	esac
	[ "${#s}" -ge 16 ] || s="$(wf_totp_gen)" || return 1
	printf '%s' "$s"
}

# 验证器里显示的发行方名称（只留字母数字和 . _ -，防注入 otpauth URI）
wf_totp_issuer() {
	local v
	v="$(wf_uci totp_issuer | tr -cd 'A-Za-z0-9._-')"
	[ -n "$v" ] || v="wifiauth"
	printf '%s' "$v"
}

# 拼 otpauth:// 链接（密钥没生成时返回失败）
wf_totp_uri() {
	local sec iss
	sec="$(wf_totp_secret | tr -d ' \r\n')"
	case "$sec" in ''|*[!A-Z2-7]*) return 1 ;; esac
	iss="$(wf_totp_issuer)"
	printf 'otpauth://totp/%s:wifi?secret=%s&issuer=%s&algorithm=SHA1&digits=6&period=30' "$iss" "$sec" "$iss"
}

# base32（A-Z2-7）→ 十六进制字符串（awk 实现，不依赖 base32 命令）
wf_base32_to_hex() {
	printf '%s' "$1" | awk '
	BEGIN { up = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567" }
	{
		s = toupper($0); buf = 0; bits = 0; hex = ""
		for (i = 1; i <= length(s); i++) {
			c = substr(s, i, 1)
			v = index(up, c) - 1
			if (v < 0) exit 1
			buf = buf * 32 + v; bits += 5
			while (bits >= 8) {
				bits -= 8
				byte = int(buf / (2 ^ bits))
				buf = buf - byte * (2 ^ bits)
				hex = hex sprintf("%02x", byte)
			}
		}
		printf "%s", hex
	}'
}

# 算某个时间片（step = unix时间/30）的 6 位动态码：wf_totp_code_at <base32密钥> <step>
wf_totp_code_at() {
	local sec="$1" step="$2" keyhex b0 b1 b2 b3 digest
	command -v openssl >/dev/null 2>&1 || return 1
	keyhex="$(wf_base32_to_hex "$sec")" || return 1
	[ -n "$keyhex" ] || return 1
	b0=$(( (step >> 24) & 255 )); b1=$(( (step >> 16) & 255 ))
	b2=$(( (step >> 8) & 255 ));  b3=$(( step & 255 ))
	# 消息 = 8 字节大端计数（前 4 字节恒 0）→ openssl HMAC-SHA1（hexkey 传二进制密钥）
	digest="$( { printf '\000\000\000\000'
		printf "\\$(printf '%03o' "$b0")\\$(printf '%03o' "$b1")\\$(printf '%03o' "$b2")\\$(printf '%03o' "$b3")"
	} | openssl dgst -sha1 -mac HMAC -macopt "hexkey:$keyhex" 2>/dev/null | sed 's/.*= *//' | tr -d ' \r\n' )"
	[ -n "$digest" ] || return 1
	# 动态截断（RFC 4226 §5.3）→ 6 位十进制
	printf '%s' "$digest" | awk '
	function h2d(c) { return index("0123456789abcdef", c) - 1 }
	{
		h = tolower($0); nb = 0
		if (length(h) != 40) exit 1
		for (i = 1; i <= 40; i += 2) { b[nb] = h2d(substr(h, i, 1)) * 16 + h2d(substr(h, i + 1, 1)); nb++ }
		off = b[nb - 1] % 16
		code = (b[off] % 128) * 16777216 + b[off + 1] * 65536 + b[off + 2] * 256 + b[off + 3]
		printf "%06d", code % 1000000
	}'
}

# 校验动态验证码（允许前后各 1 个时间片 = 时钟差 ±30 秒）：wf_totp_verify <6位码>
wf_totp_verify() {
	local code="$1" sec now step d c
	case "$code" in [0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) return 1 ;; esac
	command -v openssl >/dev/null 2>&1 || return 1
	sec="$(wf_totp_secret | tr -d ' \r\n')"
	case "$sec" in ''|*[!A-Z2-7]*) return 1 ;; esac
	now="$(date +%s)"
	step=$(( now / 30 ))
	for d in -1 0 1; do
		c="$(wf_totp_code_at "$sec" $(( step + d )) 2>/dev/null)"
		[ -n "$c" ] && [ "$code" = "$c" ] && return 0
	done
	return 1
}

# ---- nft 规则 ----
# 只建自己的表；三条链，按优先级从早到晚：
#   1) early（filter hook prerouting priority raw - 10 = -310）：未认证流量的「总闸」，比 OpenClash 的
#      mangle TPROXY(-150)、nat REDIRECT(-100) 和我们要用的 dstnat(-110) 都早 —— 未认证的 br-lan/隧道
#      客户端只放行 DHCP、DNS(53)、HTTP(80)、认证页端口，其余全部丢弃（443 回 tcp reset）。
#      为什么需要它：OpenClash 的 iptables nat PREROUTING 会把未认证客户端去外网的 TCP(443 等) REDIRECT
#      到本机 mihomo(7892) —— 包进了 INPUT 不再走 forward，本表 forward 里的「443 reject / drop」拦不住，
#      实测未认证客户端能直接打开 https://example.com。加了这个前置链，未认证流量根本到不了 OpenClash。
#      已认证 / 免认证 MAC（bypass）的流量在 early 里直接 return，后面 OpenClash 照常工作。
#   2) prerouting（nat hook priority dstnat - 10 = -110）：DNS 53 → dns_port、HTTP 80 → portal_port 劫持。
#   3) forward（filter hook priority filter - 10 = -10）：兜底拦截（正常已被 early 拦掉，留作双保险）。
#   lan_iface（二层，有 MAC）：按 ether saddr 查 auth / bypass 集合（免认证以 MAC 为准）
#   extra 里的三层接口（wg0 / tailscale0，没有 MAC）：按 ip saddr 查 auth_ip 集合（只处理 IPv4；
#     三层客户端没有 MAC 没法免认证，只能认证后按 IP 放行）
#   ⚠ 默认 lan_only=1 → extra 为空：只生成 lan_iface（br-lan）的规则，wg0 等隧道接口一条规则都不写
#     （WG 客户端访问内网 / 路由器后台 / DNS 全部走 OpenWrt 原规则，不受 wifiauth 影响）
wf_gen_nft() {
	local iface="$1" dns_port="$2" portal_port="$3" tmo="$4" extra="$5" lan_ip="$6"
	local auth_set ip_auth_set x pre_l3 fwd_l3 early_l3
	# auth / auth_ip 集合：只开 flags timeout（允许元素按元素单独设超时），**不写集合级默认 timeout**。
	#   为什么：写了默认 timeout 后，ttl=0（永久）的元素 `add element { mac }` 不带 timeout 会继承默认值 → 变成会过期
	#   （例如「0 = 永久」的账号 / LuCI 设过期为 0 实际只放行 session_timeout）。不写默认值：带 timeout 的元素按时过期，
	#   不带 timeout 的元素 = 永久。所有写入路径（wf_add_auth / wf_set_auth_ttl / 快照恢复）都显式处理 ttl=0。
	auth_set='	set auth {
		type ether_addr
		flags timeout
	}'
	ip_auth_set='	set auth_ip {
		type ipv4_addr
		flags timeout
	}'
	# 三层接口的规则（每个接口一段，追加到 br-lan 那组规则后面）
	#   DNS 用 dnat 到 $lan_ip:$dns_port（不能用 redirect：redirect 会把目的地址改成「进来那个接口的地址」
	#   —— wg0 的地址在隧道网段里（如 192.168.10.1），而认证用的 dnsmasq 只监听 lan_ip:15353 → 会 Connection refused）
	pre_l3=""
	fwd_l3=""
	early_l3=""
	for x in $extra; do
		pre_l3="$pre_l3
		meta nfproto ipv4 iifname \"$x\" ip saddr @auth_ip return
		meta nfproto ipv4 iifname \"$x\" udp dport 53 dnat ip to $lan_ip:$dns_port
		meta nfproto ipv4 iifname \"$x\" tcp dport 53 dnat ip to $lan_ip:$dns_port
		meta nfproto ipv4 iifname \"$x\" tcp dport 80 redirect to :$portal_port"
		fwd_l3="$fwd_l3
		meta nfproto ipv4 iifname \"$x\" ip saddr @auth_ip return
		meta nfproto ipv4 iifname \"$x\" tcp dport 443 reject with tcp reset
		meta nfproto ipv4 iifname \"$x\" drop"
		early_l3="$early_l3
		meta nfproto ipv4 iifname \"$x\" ip saddr @auth_ip return
		meta nfproto ipv4 iifname \"$x\" udp dport 53 return
		meta nfproto ipv4 iifname \"$x\" tcp dport 53 return
		meta nfproto ipv4 iifname \"$x\" tcp dport 80 return
		meta nfproto ipv4 iifname \"$x\" ip daddr $lan_ip tcp dport $portal_port return
		meta nfproto ipv4 iifname \"$x\" ip daddr $lan_ip udp dport $dns_port return
		meta nfproto ipv4 iifname \"$x\" ip daddr $lan_ip tcp dport $dns_port return
		meta nfproto ipv4 iifname \"$x\" tcp dport 443 reject with tcp reset
		iifname \"$x\" drop"
	done
	# 原子替换整个表：add table（不存在就建）+ delete table（存在就删）+ 重新定义 + 下面 wf_gen_nft_elements 追加的
	# add element（免认证 / 快照恢复的已认证）。整份文件由一次 `nft -f` 在同一事务里生效 —— 重启/改配置期间旧规则
	# 一直有效到新规则提交，不会出现「表被删了、新表还没建」的空窗（以前重启那 1~2 秒未认证设备能直接上网）。
	cat > "$WF_TMP/rules.nft" <<EOF
add table inet wifiauth
delete table inet wifiauth
table inet wifiauth {
${auth_set}
${ip_auth_set}
	set bypass {
		type ether_addr
	}
	chain early {
		type filter hook prerouting priority raw - 10; policy accept;
		iifname "$iface" ether saddr @auth return
		iifname "$iface" ether saddr @bypass return
		iifname "$iface" meta nfproto ipv4 ip saddr @auth_ip return
		iifname "$iface" meta nfproto ipv4 ip daddr 255.255.255.255 udp dport 67 return
		iifname "$iface" meta nfproto ipv4 ip daddr $lan_ip udp dport 67 return
		iifname "$iface" meta nfproto ipv4 udp dport 53 return
		iifname "$iface" meta nfproto ipv4 tcp dport 53 return
		iifname "$iface" meta nfproto ipv4 tcp dport 80 return
		iifname "$iface" meta nfproto ipv4 ip daddr $lan_ip tcp dport $portal_port return
		iifname "$iface" meta nfproto ipv4 ip daddr $lan_ip udp dport $dns_port return
		iifname "$iface" meta nfproto ipv4 ip daddr $lan_ip tcp dport $dns_port return
		iifname "$iface" meta l4proto ipv6-icmp return
		iifname "$iface" meta nfproto ipv6 udp dport { 546, 547 } return
		iifname "$iface" meta nfproto ipv4 tcp dport 443 reject with tcp reset
		iifname "$iface" drop${early_l3}
	}
	chain prerouting {
		type nat hook prerouting priority dstnat - 10; policy accept;
		iifname "$iface" ether saddr @auth return
		iifname "$iface" ether saddr @bypass return
		iifname "$iface" meta nfproto ipv4 ip saddr @auth_ip return
		meta nfproto ipv4 iifname "$iface" udp dport 53 redirect to :$dns_port
		meta nfproto ipv4 iifname "$iface" tcp dport 53 redirect to :$dns_port
		meta nfproto ipv4 iifname "$iface" tcp dport 80 redirect to :$portal_port${pre_l3}
	}
	chain forward {
		type filter hook forward priority filter - 10; policy accept;
		iifname "$iface" ether saddr @auth return
		iifname "$iface" ether saddr @bypass return
		iifname "$iface" meta nfproto ipv4 ip saddr @auth_ip return
		iifname "$iface" meta nfproto ipv4 tcp dport 443 reject with tcp reset
		iifname "$iface" drop${fwd_l3}
	}
}
EOF
}

# 往 rules.nft 追加 add element：免认证 MAC（uci bypass_mac）+ restart 前快照的已认证设备（$WF_AUTH_CACHE）
#   和表定义一起进同一个 nft -f 事务 → 原子生效；集合只有 flags timeout（没有默认 timeout）：
#   快照里有时长的元素带 timeout，永久设备（秒=0）不带 timeout → 永不过期。
wf_gen_nft_elements() {
	local tmo="$1" m mac secs extra
	# 免认证：只认合法 MAC（br-lan 二层设备）；三层隧道客户端没有 MAC，只能认证后按 IP 放行
	for m in $(wf_uci bypass_mac); do
		mac="$(printf '%s' "$m" | tr 'A-F' 'a-f')"
		case "$mac" in
			[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f])
				echo "add element inet wifiauth bypass { $mac }" >> "$WF_TMP/rules.nft" ;;
		esac
	done
	[ -s "$WF_AUTH_CACHE" ] || return 0
	# 只恢复「新鲜」的快照（<=120 秒）：restart / opkg 升级（prerm 先快照 → postinst 再启动，间隔几秒）会恢复已认证设备；
	# 很久以前的残留快照不恢复，避免把早该过期的设备又放进来
	local cts now
	cts="$(cat "$WF_AUTH_CACHE.ts" 2>/dev/null)"
	now="$(date +%s)"
	case "$cts" in ''|*[!0-9]*) return 0 ;; esac
	[ $((now - cts)) -le 120 ] || return 0
	# 快照格式：一行一个 —— "<mac> <秒>" 或 "ip <地址> <秒>"（秒=0 表示永久）
	while read -r mac secs extra; do
		[ -n "$mac" ] || continue
		if [ "$mac" = "ip" ]; then
			case "$secs" in ''|*[!0-9.]*) continue ;; esac
			case "$extra" in ''|*[!0-9]*) extra=0 ;; esac
			if [ "$tmo" != "0" ] && [ "$extra" -gt 0 ]; then
				echo "add element inet wifiauth auth_ip { $secs timeout ${extra}s }" >> "$WF_TMP/rules.nft"
			else
				echo "add element inet wifiauth auth_ip { $secs }" >> "$WF_TMP/rules.nft"
			fi
			continue
		fi
		case "$mac" in *:*:*:*) ;; *) continue ;; esac
		case "$secs" in ''|*[!0-9]*) secs=0 ;; esac
		if [ "$tmo" != "0" ] && [ "$secs" -gt 0 ]; then
			echo "add element inet wifiauth auth { $mac timeout ${secs}s }" >> "$WF_TMP/rules.nft"
		else
			echo "add element inet wifiauth auth { $mac }" >> "$WF_TMP/rules.nft"
		fi
	done < "$WF_AUTH_CACHE"
	return 0
}

wf_add_auth() {
	local mac="$1" ttl="${2:-}"
	[ -n "$mac" ] || return 1
	[ -n "$ttl" ] || ttl="$(wf_uci session_timeout)"
	[ -n "$ttl" ] || ttl=3600
	if [ "$ttl" = "0" ]; then
		nft add element inet wifiauth auth "{ $mac }" 2>/dev/null
	else
		nft add element inet wifiauth auth "{ $mac timeout ${ttl}s }" 2>/dev/null
	fi
}

wf_del_auth() {
	[ -n "$1" ] || return 1
	nft delete element inet wifiauth auth "{ $1 }" 2>/dev/null
}

# 是否已认证（在 auth 集合里；按元素第一字段精确比，避免子串误判）
wf_is_auth() {
	[ -n "$1" ] || return 1
	nft list set inet wifiauth auth 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' \
		| awk '{print tolower($1)}' | grep -qxF -- "$(printf '%s' "$1" | tr 'A-F' 'a-f')"
}

# 是否免认证设备（在 bypass 集合里；免认证设备等同已放行，认证页/继续上网/状态查询都按已通过处理）
wf_is_bypass() {
	[ -n "$1" ] || return 1
	nft list set inet wifiauth bypass 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' \
		| awk '{print tolower($1)}' | grep -qxF -- "$(printf '%s' "$1" | tr 'A-F' 'a-f')"
}

# 重设某 MAC 的认证有效期（秒；0 = 永久）：先删再按新 timeout 加回去
wf_set_auth_ttl() {
	local mac="$1" ttl="${2:-0}"
	[ -n "$mac" ] || return 1
	nft delete element inet wifiauth auth "{ $mac }" 2>/dev/null
	if [ "$ttl" = "0" ]; then
		nft add element inet wifiauth auth "{ $mac }" 2>/dev/null
	else
		nft add element inet wifiauth auth "{ $mac timeout ${ttl}s }" 2>/dev/null
	fi
}

# ---- 三层（IP）认证：给没有 MAC 的客户端用（wg0 / tailscale0 这类隧道进来的设备）----
wf_add_auth_ip() {
	local ip="$1" ttl="${2:-}"
	[ -n "$ip" ] || return 1
	[ -n "$ttl" ] || ttl="$(wf_uci session_timeout)"
	[ -n "$ttl" ] || ttl=3600
	if [ "$ttl" = "0" ]; then
		nft add element inet wifiauth auth_ip "{ $ip }" 2>/dev/null
	else
		nft add element inet wifiauth auth_ip "{ $ip timeout ${ttl}s }" 2>/dev/null
	fi
}

wf_del_auth_ip() {
	[ -n "$1" ] || return 1
	nft delete element inet wifiauth auth_ip "{ $1 }" 2>/dev/null
}

# 是否已认证（IP 在 auth_ip 集合里；取每行第一个字段精确比，免得 192.168.10.2 误命中 192.168.10.20）
wf_is_auth_ip() {
	[ -n "$1" ] || return 1
	nft list set inet wifiauth auth_ip 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' \
		| awk '{print $1}' | grep -qxF -- "$1"
}

# 重设某 IP 的认证有效期（秒；0 = 永久）
wf_set_auth_ip_ttl() {
	local ip="$1" ttl="${2:-0}"
	[ -n "$ip" ] || return 1
	nft delete element inet wifiauth auth_ip "{ $ip }" 2>/dev/null
	if [ "$ttl" = "0" ]; then
		nft add element inet wifiauth auth_ip "{ $ip }" 2>/dev/null
	else
		nft add element inet wifiauth auth_ip "{ $ip timeout ${ttl}s }" 2>/dev/null
	fi
}

# 已认证还剩多少秒（三层 IP；永久认证返回空）
wf_auth_remaining_ip() {
	[ -n "$1" ] || return 1
	nft list set inet wifiauth auth_ip 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' \
		| awk -v ip="$1" '$1 == ip' | sed -n 's/.*expires \([^}]*\).*/\1/p' | head -n1 | sed 's/[[:space:]]*$//'
}

# DHCP 租约里的主机名（/tmp/dhcp.leases：到期时间 MAC IP 主机名 客户端ID）
wf_lease_hostname() {
	[ -n "$1" ] || return 0
	awk -v m="$(printf '%s' "$1" | tr 'A-F' 'a-f')" 'tolower($2) == m && $4 != "*" { print $4; exit }' /tmp/dhcp.leases 2>/dev/null
}

# MAC → IP（先查 DHCP 租约，再查邻居表）
wf_ip_by_mac() {
	local ip m
	m="$(printf '%s' "$1" | tr 'A-F' 'a-f')"
	ip="$(awk -v m="$m" 'tolower($2) == m { print $3; exit }' /tmp/dhcp.leases 2>/dev/null)"
	if [ -z "$ip" ]; then
		ip="$(ip neigh show 2>/dev/null | awk -v m="$m" 'tolower($5) == m { print $1; exit }')"
	fi
	printf '%s' "$ip"
}

# 从 authdb 按第一字段精确删一条（key = mac 或 ip:<地址>；不用 grep 正则，避免 IP 里的点当通配符误删别的记录）
wf_authdb_del() {
	[ -n "$1" ] && [ -f "$WF_AUTHDB" ] || return 0
	awk -F'|' -v k="$1" 'tolower($1) != tolower(k)' "$WF_AUTHDB" > "$WF_AUTHDB.tmp" 2>/dev/null && mv "$WF_AUTHDB.tmp" "$WF_AUTHDB" 2>/dev/null
}

# 记一条已认证设备信息（LuCI 的「已认证设备」列表用；同一个 MAC 只留最新一条）
wf_auth_record() {
	local mac="$1" ip="$2" method="$3" user="$4" ttl="$5"
	local now exp hn
	[ -n "$mac" ] || return 0
	mkdir -p "$WF_TMP" 2>/dev/null
	now="$(date +%s)"
	case "$ttl" in ''|*[!0-9]*) ttl=0 ;; esac
	if [ "$ttl" = "0" ]; then exp=0; else exp=$((now + ttl)); fi
	[ -n "$ip" ] || ip="$(wf_ip_by_mac "$mac")"
	hn="$(wf_lease_hostname "$mac")"
	wf_authdb_del "$mac"
	printf '%s|%s|%s|%s|%s|%s|%s\n' "$mac" "$ip" "$method" "$user" "$exp" "$hn" "$now" >> "$WF_AUTHDB"
}

# 从 authdb 删掉某 MAC / ip:<地址> 的记录（后台取消认证时用）
wf_auth_forget() {
	wf_authdb_del "$1"
}

# 改 authdb 里某 MAC 的过期时间戳（0 = 永久）
wf_auth_set_exp() {
	[ -n "$1" ] && [ -f "$WF_AUTHDB" ] || return 0
	awk -F'|' -v m="$1" -v e="$2" 'BEGIN { OFS = "|" } tolower($1) == tolower(m) { $5 = e } { print }' \
		"$WF_AUTHDB" > "$WF_AUTHDB.tmp" 2>/dev/null && mv "$WF_AUTHDB.tmp" "$WF_AUTHDB"
}

# iPhone「私有无线局域网地址」轮换（iOS 18 每两周换一次 MAC）后免重新认证：
#   新 MAC 的 DHCP 主机名跟某个「还在认证中的」老 MAC 一样 → 把认证继承给新 MAC（沿用剩余有效期），
#   老 MAC 从 auth 集合里删掉。开关：wifiauth.main.ios_mac_inherit（默认 1，=0 关）
wf_try_inherit_auth() {
	local mac="$1" ip="$2" hn old oip omethod ouser oexp ohn ots ttl now
	[ -n "$mac" ] && [ "$(wf_uci ios_mac_inherit)" != "0" ] || return 1
	[ -f "$WF_AUTHDB" ] || return 1
	hn="$(wf_lease_hostname "$mac")"
	[ -n "$hn" ] || return 1
	now="$(date +%s)"
	while IFS='|' read -r old oip omethod ouser oexp ohn ots; do
		[ -n "$old" ] || continue
		[ "$old" != "$mac" ] || continue
		[ "$ohn" = "$hn" ] || continue
		wf_is_auth "$old" || continue
		ttl=0
		case "$oexp" in ''|0|*[!0-9]*) ttl=0 ;; *) ttl=$((oexp - now)); [ "$ttl" -ge 1 ] || continue ;; esac
		wf_add_auth "$mac" "$ttl"
		wf_del_auth "$old"
		wf_auth_forget "$old"
		wf_auth_record "$mac" "$ip" "$omethod" "$ouser" "$ttl"
		wf_log "auth inherited $old -> $mac (hostname=$hn ttl=$ttl)"
		return 0
	done < "$WF_AUTHDB"
	return 1
}

# awk 用：nft 的 "59m59s" / "1h2m" / "2d" 这类时长 → 秒
WF_AWK_EXP2SEC='
function exp2sec(s,   v) {
	v = 0
	if (match(s, /[0-9]+ms/)) { v += substr(s, RSTART, RLENGTH - 2) / 1000; s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
	if (match(s, /[0-9]+d/))  { v += substr(s, RSTART, RLENGTH - 1) * 86400; s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
	if (match(s, /[0-9]+h/))  { v += substr(s, RSTART, RLENGTH - 1) * 3600;  s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
	if (match(s, /[0-9]+m/))  { v += substr(s, RSTART, RLENGTH - 1) * 60;    s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
	if (match(s, /[0-9]+s/))  { v += substr(s, RSTART, RLENGTH - 1);         s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
	return int(v)
}'

# restart 前把 auth / auth_ip 集合（MAC·IP + 剩余有效期）存进 auth_cache → start 后恢复，改配置/上传图片不会把大家踢下线
#   缓存格式：一行一个 —— "<mac> <秒>" 或 "ip <地址> <秒>"（秒=0 表示永久）
wf_snapshot_auth() {
	{
		# 二层：auth 集合（ether_addr）
		nft list set inet wifiauth auth 2>/dev/null | tr ',' '\n' | awk "$WF_AWK_EXP2SEC"'
		{
			# 一行一个元素（tr "," "\n" 切过）：找 MAC + 后面的 expires 时长
			if (!match($0, /[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]/)) next
			mac = substr($0, RSTART, RLENGTH)
			rest = substr($0, RSTART + RLENGTH)
			if (match(rest, /expires[ \t]+[0-9]+[a-z]+/)) {
				et = substr(rest, RSTART + 8, RLENGTH - 8)
				gsub(/[ \t]/, "", et)
				sec = exp2sec(et)
				if (sec >= 1) print mac " " sec
			} else {
				print mac " 0"
			}
		}'
		# 三层：auth_ip 集合（ipv4_addr）→ "ip <地址> <秒>"
		nft list set inet wifiauth auth_ip 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' | awk "$WF_AWK_EXP2SEC"'
		{
			if (!match($0, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) next
			ip = substr($0, RSTART, RLENGTH)
			rest = substr($0, RSTART + RLENGTH)
			if (match(rest, /expires[ \t]+[0-9]+[a-z]+/)) {
				et = substr(rest, RSTART + 8, RLENGTH - 8)
				gsub(/[ \t]/, "", et)
				sec = exp2sec(et)
				if (sec >= 1) print "ip " ip " " sec
			} else {
				print "ip " ip " 0"
			}
		}'
	} > "$WF_AUTH_CACHE.tmp" 2>/dev/null && mv "$WF_AUTH_CACHE.tmp" "$WF_AUTH_CACHE"
	[ -s "$WF_AUTH_CACHE" ] && date +%s > "$WF_AUTH_CACHE.ts" 2>/dev/null
}

# 已认证还剩多少（永久认证返回空；按元素第一字段精确匹配 MAC）
wf_auth_remaining() {
	[ -n "$1" ] || return 1
	nft list set inet wifiauth auth 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' \
		| awk -v m="$(printf '%s' "$1" | tr 'A-F' 'a-f')" 'tolower($1) == m' \
		| sed -n 's/.*expires \([^}]*\).*/\1/p' | head -n1 | sed 's/[[:space:]]*$//'
}

# 按 pidfile 杀进程：先看 /proc/<pid>/cmdline 是不是我们要杀的那个，防止误杀
wf_kill_pidfile() {
	local f="$1" want="$2" pid i
	[ -s "$f" ] || { rm -f "$f"; return 0; }
	pid="$(cat "$f" 2>/dev/null)"
	[ -n "$pid" ] || { rm -f "$f"; return 0; }
	if [ -r "/proc/$pid/cmdline" ] && tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "$want"; then
		kill "$pid" 2>/dev/null
		# 等它自己退出：OpenWrt 的 busybox sleep 不支持小数（sleep 0.1 会报 invalid number），
		# 这里用短忙等轮询（最多约 800 次 ≈ 30ms，uhttpd/dnsmasq 收到 SIGTERM 通常几毫秒内就退出），
		# 还活着就 kill -9 再短等一下 —— 比固定 sleep 1 快得多，重启/保存配置几乎无感
		i=0
		while [ "$i" -lt 800 ] && [ -d "/proc/$pid" ]; do i=$((i + 1)); done
		if [ -d "/proc/$pid" ]; then
			kill -9 "$pid" 2>/dev/null
			i=0
			while [ "$i" -lt 300 ] && [ -d "/proc/$pid" ]; do i=$((i + 1)); done
		fi
	fi
	rm -f "$f"
}

# 只停自己的进程 + 清临时文件，不动 nft 表（start/restart 用：新规则整批原子替换，旧规则生效到新规则提交为止）
wf_cleanup_procs() {
	wf_kill_pidfile "$WF_PID_UHTTPD" uhttpd
	wf_kill_pidfile "$WF_PID_DNS" dnsmasq
	rm -f "$WF_TMP/rules.nft" "$WF_TMP/dnsmasq.conf" "$WF_TMP/state"
}

# 清掉自己的所有东西（nft 表 + 两个进程 + 临时文件；stop / 停用 / 卸载时用）
#   同时把主 uhttpd 的 index_page 恢复原值（portal_port80=1 时插件改过它）
wf_cleanup() {
	nft delete table inet wifiauth 2>/dev/null
	wf_cleanup_procs
	wf_uhttpd_index_restore
}

# ---- start / stop ----
wf_start() {
	if [ "$(wf_uci enabled)" != "1" ]; then
		# 停用状态：如果还有残留实例（比如刚在 LuCI 关掉「启用」后保存），把它们清干净
		if nft list table inet wifiauth >/dev/null 2>&1 || [ -s "$WF_PID_UHTTPD" ] || [ -s "$WF_PID_DNS" ]; then wf_cleanup; else wf_uhttpd_index_restore; fi
		rm -f "$WF_AUTH_CACHE" "$WF_AUTH_CACHE.ts"
		echo "wifiauth: 未启用（/etc/config/wifiauth 里 enabled=0）"
		return 0
	fi

	# 开启插件必须启用「密码认证（固定密码）password」（默认密码 admin），否则拒绝启动：
	#   防止认证方式配错（例如只启用 TOTP / 卡密，或全部取消）后管理员自己也无法认证、无法登录后台。
	#   LuCI 保存时也会强制关闭「启用」并提示；这里兜底手动改 uci 的情况。
	#   老配置没有 auth_methods 字段 = 默认密码认证（与认证页 CGI 一致），不算缺失。
	local methods
	methods="$(wf_uci auth_methods)"
	[ -n "$methods" ] || methods="password"
	case " $methods " in
		*" password "*) ;;
		*)
			wf_log "ERROR: auth_methods missing password (fixed-password auth is required when enabled)"
			wf_cleanup
			rm -f "$WF_AUTH_CACHE" "$WF_AUTH_CACHE.ts"
			echo "wifiauth: 开启插件必须启用「密码认证（固定密码）」，请到 LuCI 勾选后再开启"
			return 1
			;;
	esac
	if [ -z "$(wf_uci password)" ]; then
		wf_log "WARN: password is empty, default admin will be used"
	fi

	local iface portal_port dns_port tmo lan_ip m extra
	iface="$(wf_uci lan_iface)";        [ -n "$iface" ] || iface=br-lan
	portal_port="$(wf_uci portal_port)"; [ -n "$portal_port" ] || portal_port=18080
	dns_port="$(wf_uci dns_port)";      [ -n "$dns_port" ] || dns_port=15353
	tmo="$(wf_uci session_timeout)";    [ -n "$tmo" ] || tmo=3600
	# 附加的三层接口（wg0 / tailscale0 …），空格分隔成一行
	# 默认 lan_only=1（只对 LAN 接口生效）→ wf_extra_ifaces 直接返回空，隧道接口不写任何 nft 规则（不影响 WG 访问内网）
	extra="$(wf_extra_ifaces "$iface" | tr '\n' ' ' | sed 's/^ *//; s/ *$//')"

	mkdir -p "$WF_TMP"
	wf_cleanup_procs   # 只停旧进程；nft 表留到下面原子替换（重启期间未认证流量不会短暂放行）
	wf_totp_ensure >/dev/null 2>&1 || wf_log "WARN: totp secret generate failed"

	# 端口占用检查（8080 这种常用端口可能被别的程序占了 → uhttpd 起不来）
	if netstat -lnt 2>/dev/null | grep -qE "[:.]${portal_port}[[:space:]]"; then
		wf_log "ERROR: portal_port $portal_port busy"
		echo "wifiauth: 认证页端口 $portal_port 已被占用，请在 LuCI 里换一个（如 18080）"
		return 1
	fi
	if netstat -lntu 2>/dev/null | grep -qE "[:.]${dns_port}[[:space:]]"; then
		wf_log "ERROR: dns_port $dns_port busy"
		echo "wifiauth: dns_port $dns_port 已被占用，请改一个（如 15353）"
		return 1
	fi

	command -v nft >/dev/null 2>&1 || { wf_log "ERROR: nft not found"; echo "wifiauth: 找不到 nft 命令"; return 1; }
	[ -x /usr/sbin/dnsmasq ] || { wf_log "ERROR: dnsmasq not found"; echo "wifiauth: 找不到 /usr/sbin/dnsmasq"; return 1; }
	[ -x /usr/sbin/uhttpd ]  || { wf_log "ERROR: uhttpd not found";  echo "wifiauth: 找不到 /usr/sbin/uhttpd"; return 1; }

	lan_ip="$(wf_lan_ip "$iface")"
	if [ -z "$lan_ip" ]; then
		wf_log "ERROR: no ipv4 on $iface"
		echo "wifiauth: 接口 $iface 没有 IPv4 地址"
		return 1
	fi

	# 0) 认证页域名解析（域名固定为 WF_FIXED_PORTAL_HOST）：主 dnsmasq 加本地 A 记录（已认证设备也能解析）
	wf_dns_sync "$lan_ip"

	# 0.5) 隐藏端口号：确保主 uhttpd 80 端口的 /cgi-bin/portal 转发脚本存在（portal_port80=1 时）
	wf_port80_sync

	# 1) nft 表（自己的表，不动 fw4）：表定义 + 免认证 MAC + restart 快照恢复的已认证设备写进同一份文件，
	#    一次 `nft -f` 原子生效 —— 重启/保存配置期间旧规则一直有效到新规则提交，没有空窗
	wf_gen_nft "$iface" "$dns_port" "$portal_port" "$tmo" "$extra" "$lan_ip"
	wf_gen_nft_elements "$tmo"
	nft -f "$WF_TMP/rules.nft" || { wf_log "ERROR: nft load failed"; echo "wifiauth: nft 规则加载失败"; return 1; }
	rm -f "$WF_AUTH_CACHE" "$WF_AUTH_CACHE.ts"

	# 3) 劫持用 dnsmasq（只监听 lan_ip:dns_port，所有域名都答 lan_ip）
	#    local=/#/：其他查询类型（尤其是 AAAA）回 NODATA，不能回 REFUSED —— dnsmasq 2.91 在 no-resolv 下对 AAAA
	#    默认回 REFUSED，musl/curl、手机解析器会把 AAAA 的 REFUSED 当成整次解析失败 → 域名打不开、认证页弹不出来。
	#    （filter-AAAA 只过滤上游应答，对本地 address= 生成的应答无效，实测仍 REFUSED）
	cat > "$WF_TMP/dnsmasq.conf" <<EOF
no-resolv
no-hosts
bind-interfaces
listen-address=$lan_ip
port=$dns_port
address=/#/$lan_ip
local=/#/
# TTL=0：劫持应答不让设备缓存（认证通过后立刻按正常 DNS 重新解析；配合认证页「继续上网」走 action=go 同源跳转）
local-ttl=0
cache-size=0
log-facility=/dev/null
EOF
	start-stop-daemon -S -q -b -m -p "$WF_PID_DNS" -x /usr/sbin/dnsmasq -- \
		--keep-in-foreground --conf-file="$WF_TMP/dnsmasq.conf" 2>/dev/null

	# 4) 认证页 uhttpd（单独实例，只绑 portal_port；404/403 全走 /cgi-bin/portal）
	start-stop-daemon -S -q -b -m -p "$WF_PID_UHTTPD" -x /usr/sbin/uhttpd -- \
		-f -p "0.0.0.0:$portal_port" -h "$WF_DIR/portal" -x /cgi-bin -E /cgi-bin/portal \
		-D -S -t 20 -T 20 -k 20 -n 8 -N 64 2>/dev/null

	echo "$lan_ip $iface $portal_port $dns_port $tmo" > "$WF_TMP/state"
	[ -n "$extra" ] && echo "extra_ifaces=$extra" >> "$WF_TMP/state"
	wf_log "started iface=$iface ip=$lan_ip portal=$portal_port dns=$dns_port ttl=$tmo extra=[$extra] lan_only=$(wf_lan_only && echo 1 || echo 0)"
	echo "wifiauth: started (iface=$iface ip=$lan_ip portal=$portal_port dns=$dns_port ttl=$tmo${extra:+ extra=[$extra]})"
	return 0
}

wf_stop() {
	wf_cleanup
	wf_log "stopped"
	echo "wifiauth: stopped"
	return 0
}

wf_status() {
	if nft list table inet wifiauth >/dev/null 2>&1; then
		echo "state: running"
		echo "--- state ---"
		cat "$WF_TMP/state" 2>/dev/null
		echo "--- 已认证设备（二层 MAC） ---"
		nft list set inet wifiauth auth 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' | awk '{print $1}' | grep -E '^[0-9a-f:]+$'
		echo "--- 已认证设备（三层 IP） ---"
		nft list set inet wifiauth auth_ip 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' | awk '{print $1}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
		echo "--- 白名单（二层 MAC） ---"
		nft list set inet wifiauth bypass 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' | awk '{print $1}' | grep -E '^[0-9a-f:]+$'
	else
		echo "state: stopped"
	fi
}

# ---- 入口 ----
# 只有「直接执行 wifiauth.sh」时才跑；被 CGI source 时 $0 是别的脚本，跳过
case "$0" in
	*wifiauth.sh)
		case "$1" in
			start)   wf_start ;;
			stop)    wf_stop; rm -f "$WF_AUTH_CACHE" "$WF_AUTH_CACHE.ts" ;;
			restart|reload) wf_snapshot_auth; wf_start ;;
			status)  wf_status ;;
			totp)     wf_totp_ensure >/dev/null 2>&1; wf_totp_uri; echo ;;
			totp-new) wf_totp_gen >/dev/null 2>&1 || { echo "wifiauth: 生成动态验证码密钥失败" >&2; exit 1; }; wf_totp_uri; echo ;;
			*) echo "Usage: $0 {start|stop|restart|status|totp|totp-new}"; exit 1 ;;
		esac
		;;
esac
