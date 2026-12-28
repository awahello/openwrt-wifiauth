#!/bin/sh
# ============================================================================
# wifiauth.sh —— OpenWrt 仿爱快「WiFi 认证」（captive portal）核心脚本
#
#   用法: wifiauth.sh start|stop|restart|status|reload
#
#   设计原则（用户要求：不能影响 OpenWrt 别的功能和网络）：
#     1. 只建自己的 nftables 表 `inet wifiauth`，绝不改 fw4 的表/规则；
#     2. 只匹配 iifname = lan_iface（默认 br-lan）的包，别的接口/VLAN 一点不碰；
#     3. 已认证/白名单设备用 `return` 把包还给 fw4 原规则（不 accept，免得绕过 fw4）；
#     4. stop 把 nft 表、dnsmasq/uhttpd 实例、临时文件全清 → 网络立刻恢复原样；
#     5. 不改 /etc/config/network、/etc/config/firewall、主 dnsmasq 配置；
#        劫持用 dnsmasq 是单独实例（<lan_ip>:<dns_port>），认证页是单独 uhttpd 实例（:portal_port）。
#
#   依赖：nftables(fw4) 的 nft 命令、dnsmasq、uhttpd、iproute2(ip)、busybox。
#   适用：OpenWrt 22.03+（fw4 / nftables）。21.02 及更早用 iptables，不适用。
# ============================================================================

WF_DIR=/usr/share/wifiauth
WF_TMP=/tmp/wifiauth
WF_PID_UHTTPD="$WF_TMP/uhttpd.pid"
WF_PID_DNS="$WF_TMP/dnsmasq.pid"
WF_PID_RC="$WF_TMP/ikrclink.pid"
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

# IP → MAC（从邻居表拿；客户端刚连上来发过包，一定有）
wf_mac_by_ip() {
	[ -n "$1" ] || return 1
	ip neigh show 2>/dev/null | awk -v ip="$1" '
		$1 == ip { for (i = 1; i <= NF; i++) if ($i == "lladdr") { print tolower($(i + 1)); exit } }'
}

# ---- nft 规则 ----
# 只建自己的表；prerouting 用 dstnat - 10（比 fw4 的 dstnat 早 10），forward 用 filter - 10
wf_gen_nft() {
	local iface="$1" dns_port="$2" portal_port="$3" tmo="$4"
	local auth_set
	if [ "$tmo" = "0" ]; then
		auth_set='	set auth {
		type ether_addr
	}'
	else
		auth_set="	set auth {
		type ether_addr
		flags timeout
		timeout ${tmo}s
	}"
	fi
	cat > "$WF_TMP/rules.nft" <<EOF
table inet wifiauth {
${auth_set}
	set bypass {
		type ether_addr
	}
	set allow_ip {
		type ipv4_addr
	}
	chain prerouting {
		type nat hook prerouting priority dstnat - 10; policy accept;
		iifname "$iface" ether saddr @auth return
		iifname "$iface" ether saddr @bypass return
		iifname "$iface" meta nfproto ipv4 ip daddr @allow_ip return
		meta nfproto ipv4 iifname "$iface" udp dport 53 redirect to :$dns_port
		meta nfproto ipv4 iifname "$iface" tcp dport 53 redirect to :$dns_port
		meta nfproto ipv4 iifname "$iface" tcp dport 80 redirect to :$portal_port
	}
	chain forward {
		type filter hook forward priority filter - 10; policy accept;
		iifname "$iface" ether saddr @auth return
		iifname "$iface" ether saddr @bypass return
		iifname "$iface" meta nfproto ipv4 ip daddr @allow_ip return
		iifname "$iface" meta nfproto ipv4 tcp dport 443 reject with tcp reset
		iifname "$iface" drop
	}
}
EOF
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

# 是否已认证（在 auth 集合里）
wf_is_auth() {
	[ -n "$1" ] || return 1
	nft list set inet wifiauth auth 2>/dev/null | tr ',' '\n' | grep -qi -- "$1"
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
	if [ -f "$WF_AUTHDB" ]; then
		grep -vi "^$mac|" "$WF_AUTHDB" > "$WF_AUTHDB.tmp" 2>/dev/null
		mv "$WF_AUTHDB.tmp" "$WF_AUTHDB" 2>/dev/null
	fi
	printf '%s|%s|%s|%s|%s|%s|%s\n' "$mac" "$ip" "$method" "$user" "$exp" "$hn" "$now" >> "$WF_AUTHDB"
}

# 从 authdb 删掉某 MAC 的记录（后台取消认证时用）
wf_auth_forget() {
	[ -n "$1" ] && [ -f "$WF_AUTHDB" ] || return 0
	grep -vi "^$1|" "$WF_AUTHDB" > "$WF_AUTHDB.tmp" 2>/dev/null
	mv "$WF_AUTHDB.tmp" "$WF_AUTHDB" 2>/dev/null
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

# restart 前把 auth 集合（MAC + 剩余有效期）存进 auth_cache → start 后恢复，改配置/上传图片不会把大家踢下线
wf_snapshot_auth() {
	nft list set inet wifiauth auth 2>/dev/null | tr ',' '\n' | awk '
	function exp2sec(s,   v) {
		v = 0
		if (match(s, /[0-9]+ms/)) { v += substr(s, RSTART, RLENGTH - 2) / 1000; s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
		if (match(s, /[0-9]+d/))  { v += substr(s, RSTART, RLENGTH - 1) * 86400; s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
		if (match(s, /[0-9]+h/))  { v += substr(s, RSTART, RLENGTH - 1) * 3600;  s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
		if (match(s, /[0-9]+m/))  { v += substr(s, RSTART, RLENGTH - 1) * 60;    s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
		if (match(s, /[0-9]+s/))  { v += substr(s, RSTART, RLENGTH - 1);         s = substr(s, 1, RSTART - 1) substr(s, RSTART + RLENGTH) }
		return int(v)
	}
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
	}' > "$WF_AUTH_CACHE.tmp" 2>/dev/null && mv "$WF_AUTH_CACHE.tmp" "$WF_AUTH_CACHE"
}

wf_restore_auth() {
	[ -s "$WF_AUTH_CACHE" ] || return 0
	while read -r mac secs; do
		[ -n "$mac" ] || continue
		case "$mac" in *:*:*:*) ;; *) continue ;; esac
		case "$secs" in ''|*[!0-9]*) secs=0 ;; esac
		if [ "$secs" -gt 0 ]; then
			nft add element inet wifiauth auth "{ $mac timeout ${secs}s }" 2>/dev/null
		else
			nft add element inet wifiauth auth "{ $mac }" 2>/dev/null
		fi
	done < "$WF_AUTH_CACHE"
	rm -f "$WF_AUTH_CACHE"
}

# 已认证还剩多少秒（永久认证返回空）
wf_auth_remaining() {
	[ -n "$1" ] || return 1
	nft list set inet wifiauth auth 2>/dev/null | tr ',' '\n' \
		| grep -i -- "$1" | sed -n 's/.*expires \([^}]*\).*/\1/p' | head -n1 | sed 's/[[:space:]]*$//'
}

# 按 pidfile 杀进程：先看 /proc/<pid>/cmdline 是不是我们要杀的那个，防止误杀
wf_kill_pidfile() {
	local f="$1" want="$2" pid
	[ -s "$f" ] || { rm -f "$f"; return 0; }
	pid="$(cat "$f" 2>/dev/null)"
	[ -n "$pid" ] || { rm -f "$f"; return 0; }
	if [ -r "/proc/$pid/cmdline" ] && tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "$want"; then
		kill "$pid" 2>/dev/null
		sleep 1
		kill -9 "$pid" 2>/dev/null
	fi
	rm -f "$f"
}

# 清掉自己的所有东西（nft 表 + 两个进程 + 爱快云保活进程 + 临时文件）
wf_cleanup() {
	nft delete table inet wifiauth 2>/dev/null
	wf_kill_pidfile "$WF_PID_UHTTPD" uhttpd
	wf_kill_pidfile "$WF_PID_DNS" dnsmasq
	wf_kill_pidfile "$WF_PID_RC" ikrclink
	rm -f "$WF_TMP/rules.nft" "$WF_TMP/dnsmasq.conf" "$WF_TMP/state"
}

# 把「公网 IP 白名单 + HTTP/HTTPS 域名白名单」解析成 IP，填进 allow_ip 集合
# （未认证客户端访问这些 IP 时：nat 不重定向、forward 不 drop 不 reject → 直接放行）
wf_sync_allow() {
	local ip d
	nft flush set inet wifiauth allow_ip 2>/dev/null
	for ip in $(wf_uci allow_ip); do
		nft add element inet wifiauth allow_ip "{ $ip }" 2>/dev/null
	done
	for d in $(wf_uci allow_domain) $(wf_uci allow_domain_https); do
		for ip in $(nslookup "$d" 2>/dev/null | awk -F': ' '/^Address/ {print $2}' | grep -E '^[0-9.]+$'); do
			nft add element inet wifiauth allow_ip "{ $ip }" 2>/dev/null
		done
	done
	# 关掉「苹果/安卓自动弹认证页」= 把系统联网检测的域名放进白名单（设备拿到正常响应，就不会弹页）
	if [ "$(wf_uci popup_apple)" = "0" ]; then
		for d in captive.apple.com www.apple.com; do
			for ip in $(nslookup "$d" 2>/dev/null | awk -F': ' '/^Address/ {print $2}' | grep -E '^[0-9.]+$'); do
				nft add element inet wifiauth allow_ip "{ $ip }" 2>/dev/null
			done
		done
	fi
	if [ "$(wf_uci popup_android)" = "0" ]; then
		for d in connectivitycheck.gstatic.com connectivitycheck.android.com; do
			for ip in $(nslookup "$d" 2>/dev/null | awk -F': ' '/^Address/ {print $2}' | grep -E '^[0-9.]+$'); do
				nft add element inet wifiauth allow_ip "{ $ip }" 2>/dev/null
			done
		done
	fi
}

# ---- start / stop ----
wf_start() {
	if [ "$(wf_uci enabled)" != "1" ]; then
		echo "wifiauth: 未启用（/etc/config/wifiauth 里 enabled=0）"
		return 0
	fi

	local iface portal_port dns_port tmo lan_ip m
	iface="$(wf_uci lan_iface)";        [ -n "$iface" ] || iface=br-lan
	portal_port="$(wf_uci portal_port)"; [ -n "$portal_port" ] || portal_port=18080
	dns_port="$(wf_uci dns_port)";      [ -n "$dns_port" ] || dns_port=15353
	tmo="$(wf_uci session_timeout)";    [ -n "$tmo" ] || tmo=3600

	mkdir -p "$WF_TMP"
	wf_cleanup   # 幂等：先把旧实例清掉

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

	# 1) nft 表（自己的表，不动 fw4）
	wf_gen_nft "$iface" "$dns_port" "$portal_port" "$tmo"
	nft -f "$WF_TMP/rules.nft" || { wf_log "ERROR: nft load failed"; echo "wifiauth: nft 规则加载失败"; return 1; }

	# 2) 白名单 MAC
	for m in $(wf_uci bypass_mac); do
		nft add element inet wifiauth bypass "{ $m }" 2>/dev/null
	done

	# 2.5) 免认证 IP / 域名白名单 → allow_ip 集合
	wf_sync_allow

	# 2.6) 恢复 restart 前快照下来的已认证设备（改配置 / 上传图片不会把在线设备踢下线）
	wf_restore_auth

	# 3) 劫持用 dnsmasq（只监听 lan_ip:dns_port，所有域名都答 lan_ip）
	cat > "$WF_TMP/dnsmasq.conf" <<EOF
no-resolv
no-hosts
bind-interfaces
listen-address=$lan_ip
port=$dns_port
address=/#/$lan_ip
cache-size=0
log-facility=/dev/null
EOF
	start-stop-daemon -S -q -b -m -p "$WF_PID_DNS" -x /usr/sbin/dnsmasq -- \
		--keep-in-foreground --conf-file="$WF_TMP/dnsmasq.conf" 2>/dev/null

	# 4) 认证页 uhttpd（单独实例，只绑 portal_port；404/403 全走 /cgi-bin/portal）
	start-stop-daemon -S -q -b -m -p "$WF_PID_UHTTPD" -x /usr/sbin/uhttpd -- \
		-f -p "0.0.0.0:$portal_port" -h "$WF_DIR/portal" -x /cgi-bin -E /cgi-bin/portal \
		-D -S -t 20 -T 20 -k 20 -n 8 -N 64 2>/dev/null

	# 5) 爱快云 rclink 保活：只有 认证模式=爱快云认证(ikuai) 且 已绑定爱快云 才起
	#    （让 爱快云 → 设备列表 显示「在线」；需要 lua(nixio) + curl + 客户端证书）
	if [ "$(wf_uci backend)" = "ikuai" ] && [ "$(wf_uci cloud_bound)" = "1" ] && [ -n "$(wf_uci cloud_gwid)" ]; then
		if [ -x /usr/bin/lua ] && [ -f "$WF_DIR/ikrclink.lua" ] && command -v curl >/dev/null 2>&1; then
			start-stop-daemon -S -q -b -m -p "$WF_PID_RC" -x /usr/bin/lua -- "$WF_DIR/ikrclink.lua" 2>/dev/null
			wf_log "rclink started"
		else
			wf_log "rclink skipped (need lua + curl + $WF_DIR/ikrclink.lua)"
		fi
	fi

	echo "$lan_ip $iface $portal_port $dns_port $tmo" > "$WF_TMP/state"
	wf_log "started iface=$iface ip=$lan_ip portal=$portal_port dns=$dns_port ttl=$tmo"
	echo "wifiauth: started (iface=$iface ip=$lan_ip portal=$portal_port dns=$dns_port ttl=$tmo)"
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
		echo "--- 已认证设备 ---"
		nft list set inet wifiauth auth 2>/dev/null | sed 's/.*elements = {//' | tr ',' '\n' | awk '{print $1}' | grep -E '^[0-9a-f:]+$'
		echo "--- 白名单 ---"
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
			stop)    wf_stop; rm -f "$WF_AUTH_CACHE" ;;
			restart|reload) wf_snapshot_auth; wf_stop; wf_start ;;
			status)  wf_status ;;
			*) echo "Usage: $0 {start|stop|restart|status}"; exit 1 ;;
		esac
		;;
esac
