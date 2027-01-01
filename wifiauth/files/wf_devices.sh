#!/bin/sh
# wf_devices.sh —— 列出当前 LAN 设备（给 LuCI「免认证」下拉选择用）
# 输出: IP MAC 名字
{
	[ -f /tmp/dhcp.leases ] && awk '{print $3, $2, ($4 == "*" ? "" : $4)}' /tmp/dhcp.leases
	ip neigh show 2>/dev/null | awk '/lladdr/ {print $1, $5, ""}'
} | awk '$1 ~ /^[0-9.]+$/ && $2 ~ /^[0-9a-fA-F:]+$/ && $2 != "00:00:00:00:00:00" {
	key = $1
	if (!(key in seen)) { seen[key] = 1; print $0 }
}' | sort -t. -k4,4n
