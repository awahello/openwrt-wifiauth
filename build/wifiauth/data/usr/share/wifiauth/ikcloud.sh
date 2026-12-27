#!/bin/sh
# ============================================================================
# ikcloud.sh —— 爱快云 设备绑定（接口从 iKuai Q3000 3.7.15 固件 register.sh 逆出来）
#
#   用法:
#     ikcloud.sh bind <绑定码>    用爱快云「添加设备」的绑定码绑定本机
#     ikcloud.sh status           看绑定状态
#     ikcloud.sh unbind           只清本地绑定状态（不去云上删设备）
#
#   接口: POST https://bm.ikuai8.com/bind2
#     type=bind&version=3.7.15&build_date=202409251748&sysbit=x64
#     &oemname=&developer=&enterprise=&gwid=<GWID>&account_code=<绑定码>
#     &encrypt=md5(gwid前9位 + 绑定码第10位起14位)
#     &comment=&firmware=IK-MT7981V1-Q3000&mac=<br-lan 的 MAC>
#   返回: {"status":0,"errmsg":["成功","sccuess"]}  = 成功
# ============================================================================

IK_HOST=bm.ikuai8.com
IK_PATH=bind2
IK_VER=3.7.15
IK_BUILD=202409251748
IK_FW=IK-MT7981V1-Q3000

wf_uci() { uci -q get "wifiauth.main.$1" 2>/dev/null; }

ik_status() {
	gwid="$(wf_uci cloud_gwid)"
	bound="$(wf_uci cloud_bound)"
	[ -n "$gwid" ] || gwid="(还没生成)"
	echo "gwid: $gwid"
	echo "bound: ${bound:-0}"
}

ik_bind() {
	code="$1"
	[ -n "$code" ] || { echo "用法: ikcloud.sh bind <绑定码>"; return 1; }

	gwid="$(wf_uci cloud_gwid)"
	if [ -z "$gwid" ]; then
		gwid="$(cat /proc/sys/kernel/random/uuid 2>/dev/null | tr -d '-')"
		[ -n "$gwid" ] || gwid="$(md5sum /proc/sys/kernel/random/uuid 2>/dev/null | cut -d' ' -f1)"
		uci set wifiauth.main.cloud_gwid="$gwid"
		uci commit wifiauth
	fi

	g9="$(echo "$gwid" | cut -c1-9)"
	c14="$(echo "$code" | cut -c11-24)"
	enc="$(printf '%s%s' "$g9" "$c14" | md5sum | cut -d' ' -f1)"

	mac="$(cat /sys/class/net/br-lan/address 2>/dev/null)"
	[ -n "$mac" ] || mac="$(cat /sys/class/net/eth0/address 2>/dev/null)"

	body="type=bind&version=$IK_VER&build_date=$IK_BUILD&sysbit=x64&oemname=&developer=&enterprise=&gwid=$gwid&account_code=$code&encrypt=$enc&comment=&firmware=$IK_FW&mac=$mac"

	res="$(wget -q -O - -T 20 --post-data="$body" "https://$IK_HOST/$IK_PATH" 2>/dev/null)"
	echo "gwid=$gwid"
	echo "resp=$res"

	case "$res" in
		*'"status":0'*)
			uci set wifiauth.main.cloud_bound='1'
			uci commit wifiauth
			echo "绑定成功"
			return 0 ;;
		*)
			uci set wifiauth.main.cloud_bound='0'
			uci commit wifiauth
			echo "绑定失败"
			return 1 ;;
	esac
}

ik_unbind() {
	uci -q delete wifiauth.main.cloud_bound
	uci commit wifiauth
	echo "已清本地绑定状态（云上的设备要去爱快云后台删）"
}

case "$1" in
	bind)   ik_bind "$2" ;;
	status) ik_status ;;
	unbind) ik_unbind ;;
	*) echo "用法: $0 {bind <绑定码>|status|unbind}"; exit 1 ;;
esac
