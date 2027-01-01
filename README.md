# openwrt-wifiauth —— OpenWrt 本地 WiFi 认证（Captive Portal）插件

> 作者：**AWA** · 版权：© 2026 AWA · 官网：<https://www.akkdiy.cn> · GitHub：<https://github.com/awahello/openwrt-wifiauth>
> 目标：**未认证设备只能打开认证页，认证通过才放行上网**。
> 附带条件（用户要求）：**不能影响 OpenWrt 其它功能和网络**。

```
wifiauth/               ← 后端包（init 脚本 + 核心 shell + 认证页 CGI）
luci-app-wifiauth/      ← LuCI 配置页（LuCI → 服务 → WiFi 认证）
install-on-router.sh    ← 在路由器上直接装（不走 opkg）
uninstall-on-router.sh  ← 卸干净
```

---

## 1. 它干了什么

> 默认（也只支持）**本地认证模式**：纯本地校验，不需要任何云端 / 外部认证服务器。

| 功能 | 实现 |
|---|---|
| 认证服务 | `wifiauth` 服务（`/etc/init.d/wifiauth`） |
| 未认证只弹认证页、不能用网 | nft 劫持 DNS(53) + HTTP(80) → 本地认证页（系统联网检测直接返回认证页 → 自动弹窗）；HTTPS(443) 直接 RST；其余转发全 drop |
| 放行条件 | 只有 **已认证设备**（MAC 在 `auth` 集合，或三层隧道 IP 在 `auth_ip` 集合）和 **免认证 MAC**（`bypass_mac` → nft `bypass` 集合）能上网 |
| 密码认证 | `auth_methods` 里的 `password`（一个共享密码）；**开启插件必须启用它**，默认密码 `admin` |
| 必须启用密码认证（防锁死） | 开启插件（`enabled=1`）必须启用「密码认证（固定密码）」`password`（默认密码 `admin`），否则不允许开启：LuCI 保存时强制关闭「启用」并提示，`wifiauth.sh` 启动时拒绝启动（避免只开 TOTP / 卡密等导致全部认证方式失效、无法登录后台） |
| 用户认证 | `auth_methods` 里的 `userpass`（账号 + 密码）；**默认认证有效期 24 小时**（`userpass_timeout`，默认 86400 秒，0 = 永久） |
| 动态验证码认证（TOTP） | `auth_methods` 里的 `totp`：后台生成密钥 + `otpauth://totp/...` 链接，门户里输验证器 App 的 6 位动态码 |
| 试用认证 | `auth_methods` 里的 `trial`（限时 / 每台一次） |
| 上网码认证 | `auth_methods` 里的 `voucher`（一次性卡密，用完自动从列表删） |
| 认证有效期 | `session_timeout`（秒；0 = 永久）；用户认证单独用 `userpass_timeout`（默认 86400 = 24 小时） |
| 免认证白名单（只认 MAC） | `bypass_mac`（nft `bypass` 集合）；设备名称/备注存 `bypass_name`（LuCI 里看/改，只做识别用） |
| 认证用户列表 | `wifiauth.sh status` / `nft list set inet wifiauth auth` |
| 认证后跳转网址（固定） | `redirect_url` 固定为 `https://www.akkdiy.cn`（后台只读显示，不可修改；认证成功后「继续上网 →」/ 免认证设备统一 302 到官网） |
| 认证页域名（隐藏 IP，固定） | 固定为 `wifiauth.akkdiy.cn`（后台只读显示，不可修改；要换域名需改 `wifiauth.sh` 的 `WF_FIXED_PORTAL_HOST` 与 `wifiauth.lua` 的 `FIXED_PORTAL_HOST`）：未认证跳转 / 退出登录 / 认证页预览都用 `http://wifiauth.akkdiy.cn:<portal_port>`，路由器自动在主 dnsmasq 加本地解析（已认证设备也能打开） |
| 隐藏端口号和路径 | `portal_port80=1`（可选）：认证页对外地址改用 80 端口 + 根路径 → `http://<portal_host 或 lan_ip>/`（地址栏不显示 `:18080`，也不显示 `/cgi-bin/portal`）；页面里图片自动走 `http://<host>:<portal_port>/img/...`；不改 LuCI 的 80 端口 |
| 认证页图片（固定内置） | 头像 / 轮播图 / 背景图固定用内置带版权与官网水印的 SVG（`© 2026 AWA · www.akkdiy.cn`），不显示 LOGO；**已取消自定义头像 / LOGO / 轮播图 / 背景图**（旧 uci 字段忽略） |
| 随路由器备份 | 插件后台数据通过 `/lib/upgrade/keep.d/wifiauth` 纳入 OpenWrt 系统备份（LuCI「系统 → 备份/升级 → 生成备份」/ `sysupgrade -b`）：`/etc/config/wifiauth`（密码、账号、卡密、TOTP 密钥、免认证 MAC 与备注、认证页域名、端口设置等全部配置） |

**已删除**：旧版云端认证与云端模板（`ikcloud.sh`、`ikrclink.lua`、`backend` / GWID / 绑定码等旧字段）、免认证 IP（`bypass_ip`）、公网 IP / 域名白名单（`allow_ip` / `allow_domain` / `allow_domain_https`）、弹窗开关（`popup_apple` / `popup_android`）、一键认证（click）、倒计时认证（countdown）、手机认证（phone）。

## 2. 工作原理

```
客户端(未认证, MAC 不在 auth 集合且不在 bypass 集合)
   │  ① DNS 查询(任意服务器:53) ──nft redirect──▶ 本机 dnsmasq 实例 (lan_ip:15353) → 任何域名都答 lan_ip
   │  ② HTTP(任意 IP:80)       ──nft redirect──▶ 本机 uhttpd 实例 (:18080) → 404 → /cgi-bin/portal 认证页
   │     （系统联网检测 http://captive.apple.com/hotspot-detect.html 等也返回认证页 → 手机自动弹窗）
   │  ③ HTTPS(443)             ──nft reject──▶ RST
   │  ④ 其它转发流量            ──nft drop──▶ 丢弃
   ▼
认证页（CGI）→ 输密码 / 卡密 / 6 位动态码 → 校验通过 → nft add element inet wifiauth auth { MAC timeout 3600s }
   ▼
该 MAC 在 auth 集合里 → nft 规则里 `return` → 交回 fw4 原规则 → 正常上网
   ▼
到期后 nft 集合元素自动过期消失 → 又回到未认证
```

**三层（L3）隧道客户端**（WireGuard / Tailscale 对端，`lan_extra` 里的接口，如 `wg0`）没有 MAC：
同一个流程，但按 **源 IP** 匹配 `auth_ip` 集合；认证页认证成功后写 `nft add element inet wifiauth auth_ip { IP timeout 3600s }`。
（不处理这些接口的话，走隧道连到路由器的客户端会绕过认证，直接看到 `192.168.1.1` 的 LuCI 登录页，而不是认证页。
免认证只认 MAC，隧道客户端不能免认证，只能认证或走 `auth_ip`。）

**nft 表 `inet wifiauth` 的三条链**（只做自己的事，其余包一律 `return`）：

| 链 | 挂载点 | 作用 |
|---|---|---|
| `early` | `filter prerouting priority raw - 10`（最早，在 OpenClash / mihomo 的 mangle TPROXY、nat REDIRECT 之前） | 已认证/白名单 `return`；未认证只放行 DHCP / DNS(53) / HTTP(80) / 认证页端口 / ICMPv6 / DHCPv6，其余 IPv4 `tcp dport 443 reject`（回 RST）+ `drop`，IPv6（除 ICMPv6、DHCPv6）直接 `drop` |
| `prerouting` | `nat prerouting priority dstnat - 10` | DNS 53 → 本机 dnsmasq（`<lan_ip>:<dns_port>`）；HTTP 80 → 本机 uhttpd（`<lan_ip>:<portal_port>`） |
| `forward` | `filter forward priority filter - 10` | 兜底（非本地转发流量：443 RST、其余丢弃） |

- 为什么 `early` 要放在 `raw - 10`：OpenClash（fake-ip 模式）会在 mangle/nat 里把未认证客户端的 TCP 443 也 REDIRECT/TPROXY 到 mihomo（7892/7895），包根本到不了后面的规则，结果 HTTPS 没被拦反而能通（或看到 LuCI）。放到最前面先拦掉，已认证设备则 `return` 继续交给 OpenClash，行为和装插件前完全一样。
- DNS 劫持用的私有 dnsmasq 配置带 `local=/#/`：A 查询答 `lan_ip`，AAAA 查询答 NODATA（空）。不这样做的话 `no-resolv` 会对 AAAA 回 REFUSED，musl/curl 以及部分手机系统会直接判定「域名解析失败」，认证页都打不开。

## 3. 为什么「不影响 OpenWrt 别的功能和网络」

1. **只建自己的 nft 表 `inet wifiauth`**，绝不改 `inet fw4` 的表/规则；fw4 reload 也不会动它。
2. 所有规则都带 `iifname "<lan_iface>"`（默认 `br-lan`）或 `iifname "<lan_extra 里的接口>"`（默认只有 wg* / tailscale* 这类有 IPv4 的隧道，且不会选默认路由所在网卡）→ 只影响从 LAN 口 / 配置的隧道进来的包，WAN、其它 VLAN、其它接口一点不碰。
3. 已认证 / 白名单设备用 **`return`**（不是 accept）→ 包继续走 fw4 原本的规则，**不会绕过防火墙**。
4. 认证页是**单独的 uhttpd 实例**（`:18080`），不碰 LuCI 的 uhttpd（80/443）；劫持 DNS 是**单独的 dnsmasq 实例**（`lan_ip:15353`）。主 dnsmasq 只在设置了认证页域名 `portal_host` 时加一条本地 A 记录 `address=/<域名>/<lan_ip>`（`dhcp.@dnsmasq[0].address`，记在 `portal_dns_entry`，仅改动时 reload 一次约 1 秒；清空域名/卸载会删掉）。开了 `portal_port80=1` 时只在主 uhttpd 的 `/www/cgi-bin/portal` 放一个 5 行转发脚本（→ 认证页 CGI），给**已认证设备**从 80 端口打开认证页 / 退出登录用；未认证设备的 80 端口仍由 nft 重定向到 `:portal_port`，不改 LuCI 的监听端口。
5. 不修改 `/etc/config/network`、`/etc/config/firewall`；`/etc/config/dhcp` 只多一条上面说的认证页域名解析记录（没设 `portal_host` 就完全不碰）。
6. 优先级：filter `raw - 10`（early）、nat `dstnat - 10`（prerouting）、filter `filter - 10`（forward）→ 都在 fw4 / OpenClash 的链之前跑，但只做自己的事。
7. **stop 即恢复**：`/etc/init.d/wifiauth stop` 会 `nft delete table inet wifiauth` + 杀掉两个独立进程 → 网络立刻回到没装过的样子（认证页域名的本地解析记录保留，免得每次重启都 reload 主 dnsmasq；清空域名或卸载时删除）。
8. 默认 `enabled=0`：装完不启用，什么都不做。开启（`enabled=1`）必须启用「密码认证（固定密码）」`password`（默认密码 `admin`），否则不允许开启（LuCI 强制关回 0；`wifiauth.sh` 拒绝启动）。
9. `uninstall-on-router.sh` 把文件全删干净，不留残余。

## 4. 安装

### 方法 A：直接拷（最快，不用 SDK）

```sh
# 电脑上（把整个目录 scp 到路由器 /tmp）
scp -r openwrt-wifiauth root@192.168.1.1:/tmp/

# 路由器上
ssh root@192.168.1.1 'sh /tmp/openwrt-wifiauth/install-on-router.sh'
```

然后 **LuCI → 服务 → WiFi 认证**：勾「启用」、设「认证密码」、保存并应用。
（⚠ 开启插件必须启用「密码认证（固定密码）」`password`，默认密码 `admin`；没启用密码认证时保存会被强制关闭「启用」并提示。首次启用后请尽快把默认密码改成自己的密码。默认配置已带 `list auth_methods 'password'`、`option password 'admin'`。）
（或命令行：`uci set wifiauth.main.enabled=1; uci set wifiauth.main.password='你的密码'; uci set wifiauth.main.auth_methods='password'; uci commit wifiauth; /etc/init.d/wifiauth restart`）

### 方法 B：编译 ipk（有 OpenWrt SDK 的话）

```sh
# 把 wifiauth/ 和 luci-app-wifiauth/ 拷进 SDK 的 package/ 目录
cp -r wifiauth luci-app-wifiauth  $SDK/package/
cd $SDK && make defconfig && make package/wifiauth/compile V=s && make package/luci-app-wifiauth/compile V=s
# 产物在 $SDK/bin/packages/<arch>/base/ 或 .../luci/
opkg install wifiauth_*.ipk luci-app-wifiauth_*.ipk
```

依赖：`nftables`、`uhttpd`、`dnsmasq`（OpenWrt 默认都有）、`openssl-util`（TOTP 动态验证码校验用）、`luci-compat`（LuCI 用）。

## 5. 配置项（`/etc/config/wifiauth`）

| 项 | 默认 | 说明 |
|---|---|---|
| `enabled` | 0 | 总开关；**开启（1）必须同时启用 `auth_methods` 里的 `password`（密码认证·固定密码）**，否则不允许开启：LuCI 保存时强制改回 0 并提示，`wifiauth.sh start` 拒绝启动 |
| `lan_iface` | br-lan | 只对这个接口进来的客户端生效 |
| `lan_extra` | （空=自动） | 附加的三层接口（WireGuard / Tailscale 这类没有 MAC 的隧道，空格分隔如 `wg0 tailscale0`）。这些接口进来的客户端按 **IP** 认证（`auth_ip` 集合）。空 = 自动检测有 IPv4 的 `wg*` / `tailscale*`（不会选默认路由所在网卡）；`none` = 不处理任何隧道 |
| `portal_port` | 18080 | 认证页端口（单独 uhttpd 实例；被占用了 start 会报错） |
| `portal_host` | `wifiauth.akkdiy.cn` | 认证页域名（**固定，后台只读不可改**；运行时只认 `WF_FIXED_PORTAL_HOST`，手动改 uci 也不生效）。未认证 302 / 退出登录 / 认证页预览都用 `http://wifiauth.akkdiy.cn:<portal_port>`（地址栏显示域名不显示 IP）；服务启动时自动在主 dnsmasq 加本地 A 记录 `wifiauth.akkdiy.cn → <lan_ip>`（写进 `dhcp.@dnsmasq[0].address`，已认证设备也能解析），卸载时删掉 |
| `portal_dns_entry` | （自动） | 内部状态：本插件在主 dnsmasq 里加的那条解析记录（如 `/wifiauth.akkdiy.cn/192.168.1.1`），用于换域名 / 清空 / 卸载时精确删除；不用手改 |
| `portal_port80` | 0 | 隐藏端口号和路径：`1` = 认证页对外地址改用 80 端口 + 根路径 `http://wifiauth.akkdiy.cn/`（不带 `:portal_port`，也不带 `/cgi-bin/portal`）。未认证设备 80 仍被 nft 重定向到 `portal_port`，认证页 uhttpd 的 `-E /cgi-bin/portal` 把 `/` 交给 CGI（表单提交到 `/`）；已认证设备退出登录 / 预览走主 uhttpd 的 `/www/cgi-bin/portal` 转发脚本（退出后 302 回 `/`）；页面里的 `/img/...` 自动改成 `http://wifiauth.akkdiy.cn:<portal_port>/img/...`；不改 LuCI 的 80 端口 |
| `dns_port` | 15353 | 劫持 DNS 的端口（单独 dnsmasq 实例，只监听 lan_ip） |
| `session_timeout` | 3600 | 认证有效期（秒）；0 = 永久（密码 / 动态验证码 / 上网码等方式用） |
| `auth_methods` | 列表（默认 `password`） | 启用的认证方式（可多选）：`password` 密码 / `userpass` 用户 / `totp` 动态验证码 / `trial` 试用 / `voucher` 上网码；没这个字段 = 密码认证；`none` = 一个都不启用。**开启插件时必须包含 `password`（密码认证·固定密码）**，否则不允许开启 |
| `password` | `admin` | 密码认证（固定密码）的密码；留空 / 没设时按默认 `admin` 处理（开启插件必须启用密码认证；首次启用后请尽快改成自己的密码） |
| `users` | 列表 | 用户认证账号，每项 `账号:密码` |
| `userpass_timeout` | 86400 | 用户认证（`userpass`）的认证有效期（秒）；**默认 86400 = 24 小时**；0 = 永久；没写或留空也按 24 小时算 |
| `vouchers` | 列表 | 上网码认证的卡密（一次性） |
| `trial_timeout` / `trial_once` | 1800 / 1 | 试用时长（秒）/ 每台设备是否只能试用一次 |
| `totp_secret` | （后台自动生成） | 动态验证码（TOTP）密钥：32 位 base32（A-Z2-7）；LuCI 可重新生成；`wifiauth.sh totp` 输出 `otpauth://` 链接 |
| `totp_issuer` | wifiauth | 验证器 App 里显示的名称（`otpauth://totp/<issuer>:wifi?...`） |
| `page_title` / `page_contact` / `page_intro` | — | 认证页文字：标题 / 联系方式 / 简介 |
| `avatar` / `logo` / `bg_image` / `carousel` | （已停用） | 已取消自定义头像 / LOGO / 轮播图 / 背景图：认证页固定用内置带版权与官网水印的图片（`/img/default-avatar.svg`、`/img/default-carousel.svg`、`/img/default-bg.svg`），不显示 LOGO；旧配置里残留的这些字段会被忽略，LuCI 保存时清掉 |
| `ios_mac_inherit` | 1 | iPhone 私有地址「轮换」后免重认证（按 DHCP 主机名继承认证） |
| `redirect_url` | `https://www.akkdiy.cn` | 认证成功后跳转地址（**固定，后台只读不可改**；运行时只认 `WF_FIXED_REDIRECT_URL`，手动改 uci 也不生效）。认证页「继续上网 →」/ 免认证设备点按钮走同源 `?action=go`，由 CGI 302 到该地址 |
| `bypass_mac` | 列表 | 免认证 MAC（唯一免认证方式；不在这里又没认证的设备只能看认证页） |
| `bypass_name` | 列表 | 免认证 MAC 的备注 / 设备名称，每项 `mac=备注`（只给 LuCI 后台辨认设备用，`wifiauth.sh` 不读、不影响认证；LuCI 里「免认证 MAC · 设备名称 / 备注」表格可看当前识别到的设备名并编辑） |

## 6. 验证 / 排错

```sh
/etc/init.d/wifiauth status         # 或 wifiauth.sh status
nft list table inet wifiauth        # 看规则
cat /tmp/wifiauth/wifiauth.log      # 日志
nft list set inet wifiauth auth     # 已认证的 MAC + 剩余时间
netstat -lntup | grep -E '18080|15353'   # 两个独立实例在听
```

- 手机连 WiFi → 应自动弹出认证页（或浏览器打开任意 http 网址会 302 跳转到认证页 `http://<lan_ip>:<portal_port>/cgi-bin/portal`；配了 `portal_host` 则跳 `http://<portal_host>:<portal_port>/cgi-bin/portal`）。
- 配了认证页域名后：未认证设备/已认证设备都应能解析该域名到路由器 LAN IP（`nslookup <portal_host> <lan_ip>` → 路由器 IP；`grep address= /var/etc/dnsmasq.conf.*` 能看到 `/域名/路由器IP`）；认证页地址栏、退出登录链接都显示域名。
- 开了「隐藏端口号和路径（`portal_port80=1`）」后：未认证 302 的 `Location` 是 `http://<portal_host 或 lan_ip>/`（**不带端口、不带路径**）；认证页表单 `action="/"`，源码里图片地址是 `http://<host>:<portal_port>/img/...`；已认证设备打开 `http://<portal_host>/cgi-bin/portal` 也能看到认证页/退出登录（`curl -i http://<portal_host>/cgi-bin/portal` 200，主 uhttpd 转发脚本）；`ls -l /www/cgi-bin/portal` 是可执行的转发脚本；点退出登录后 302 回 `http://<portal_host>/`。没设 `portal_host` 时只是地址里不带端口/路径、仍显示路由器 IP。
- 插件数据进系统备份：`sysupgrade -l | grep -E 'wifiauth|portal'` 应列出 `/etc/config/wifiauth`。
- 认证成功 → 立刻能上网；`nft list set inet wifiauth auth` 里能看到你的 MAC。
- 想退出认证：认证成功页上的「退出登录」，或 `wifiauth.sh` 没有 logout 子命令 → 用
  `nft delete element inet wifiauth auth '{ AA:BB:CC:DD:EE:FF }'`。
- 退出登录或被管理员「取消认证」后立刻失效（同时删 nft 集合和 authdb 记录）：再访问任何 http 网址都会 302 回认证页，必须重新认证才能上网。
- 默认认证页底部有「iPhone 老要重新认证？」折叠小贴士：设置 → 无线局域网 → 该网络 (i) → 私有无线局域网地址改成「固定」（或关闭）。

**排错**
- 认证页打不开：看 `netstat -lntup | grep 18080`；看 `/tmp/wifiauth/wifiauth.log`。
- 弹不出自动认证页：安卓/iOS 的联网检测走的是 http，会被 302 到认证页；如果系统用 HTTPS 检测会失败但仍会提示"需登录"。
- 想换端口：改 `portal_port` / `dns_port` 后 restart。
- 没装 `luci-compat`（24.10 之后）→ LuCI 页面看不到，但 CLI/uci 照常能用。

## 7. 已知限制

- 只支持 **fw4（nftables）** 的 OpenWrt（22.03+）。21.02 及更早是 iptables，不适用。
- 按 **接口**（br-lan + `lan_extra` 里的三层隧道）生效，不是按 SSID。多 SSID 要按 SSID 认证，需要把 SSID 分到不同网桥/VLAN 再改 `lan_iface`。
- 三层隧道客户端（WireGuard / Tailscale）没有 MAC，**按 IP 认证**（`auth_ip` 集合，同一个 IP 下的所有设备共用一次认证）；IP 由隧道对端分配（如 WireGuard 的 AllowedIPs）。
- 不做微信连 WiFi / 短信认证（要外部认证服务器）；只保留本地认证。
- 免认证只认 MAC（`bypass_mac`），没有免认证 IP / 域名白名单；三层隧道客户端只能认证。
- 认证状态存在 nft 集合里，**路由器重启后清空**（要重新认证）。
- 未认证客户端 IPv6 也会被 drop（`iifname` + `drop` 不分 v4/v6）。
- 认证页域名（`portal_host`）：默认地址是 `http://<域名>:<portal_port>/cgi-bin/portal`（带端口号和路径）；勾选「隐藏端口号和路径（`portal_port80=1`）」后变成 `http://<域名>/`（80 端口，不带端口、不带 `/cgi-bin/portal`）。80 端口本来就是 OpenWrt 后台 LuCI 的 uhttpd：只多了一个 `/www/cgi-bin/portal` 转发脚本，不改 LuCI 监听；未认证设备的 80 被 nft 重定向到 `:portal_port`（认证页 uhttpd 把 `/` 交给 CGI），已认证设备退出登录走主 uhttpd 的转发脚本（退出后 302 回 `/`）。已认证设备直接打开 `http://<域名>/` 仍停在认证页（✅ 已认证 / 继续上网 → / 退出登录），不再跳 LuCI：`portal_port80=1` 时 wifiauth.sh 会把主 uhttpd 的 `uhttpd.main.index_page` 临时改成 `cgi-bin/portal`（原值记在 uci `portal_uhttpd_index_prev`，停用/停止/卸载自动恢复）；管理员用 IP 打开 `http://<路由器IP>/` 时由 CGI 302 到 `/cgi-bin/luci/`，LuCI 后台访问不受影响。「继续上网 →」实际指向认证页自己的 `cgi-bin/portal?action=go`：认证成功后由 CGI 再 302 到 `redirect_url`（跳转目标经 `safe_url` 校验，只允许 http/https/站内路径），认证前页面里不出现外部域名，避免设备在未认证时被劫持 DNS 解析/缓存过该域名导致点开打不开；未认证访问 `action=go` 会 302 回认证页。私有 dnsmasq 的劫持应答 TTL=0（`local-ttl=0`），认证通过后立刻按正常 DNS 重新解析。HTTPS 没有受信任证书，无法做认证页（仍是 RST）。设备如果开了 DoH / 私有 DNS（不走路由器 DNS），可能解析到公网记录而不是路由器，此时把该域名的公网 A 记录也改成路由器 LAN IP，或让设备使用路由器 DNS。另外 `.akkdiy.cn` 泛域名公网解析是 `127.0.0.1`，所以 `portal_host` 用 `*.akkdiy.cn` 时已认证设备必须靠路由器主 dnsmasq 的本地 A 记录（本插件自动维护）——设备绕过路由器 DNS 时请把公网 A 记录改成路由器 LAN IP。

## 8. 卸载

```sh
ssh root@192.168.1.1 'sh /tmp/openwrt-wifiauth/uninstall-on-router.sh'
```
（stop 已删 nft 表；脚本再删文件 + 禁用服务）

---

## 9. 自定义认证页

### 方式 A（推荐）：放一个 `custom.html` 模板

```sh
cp /usr/share/wifiauth/portal/custom.html.example /usr/share/wifiauth/portal/custom.html
# 然后编辑 custom.html，随便改 HTML/CSS
```

只要 `/usr/share/wifiauth/portal/custom.html` 存在且非空，CGI 就渲染它（不再用自带默认页）；删掉就回默认页。
模板里可用的占位符（CGI 会替换）：

| 占位符 | 含义 |
|---|---|
| `{{TITLE}}` | 标题（`uci wifiauth.main.page_title`，LuCI「认证页标题」） |
| `{{MAC}}` / `{{IP}}` | 客户端 MAC / IP |
| `{{MSG}}` | 提示条 HTML（认证成功/失败/已退出…，可能为空） |
| `{{FORM}}` | 认证表单 HTML（未认证时：输入框+按钮；已认证时为空） |
| `{{AUTHED}}` | 已认证块（提示 + 继续上网 + 退出登录；未认证时为空） |
| `{{REMAIN}}` | 剩余有效期文字，如「有效期还剩 59m59s」 |
| `{{REDIRECT}}` | 认证后跳转网址（固定 `https://www.akkdiy.cn`） |
| `{{MODE}}` | 第一个启用的认证方式：password / userpass / totp / voucher / trial |
| `{{STATE}}` | guest（未认证）/ authed（已认证） |
| `{{AVATAR}}` / `{{BG}}` | 头像 / 页面背景图地址（固定为内置带版权与官网水印的 `default-avatar.svg` / `default-bg.svg`） |
| `{{LOGO}}` / `{{CAROUSEL}}` / `{{INTRO}}` / `{{CONTACT}}` | LOGO（已固定为空）/ 轮播图（固定为内置带水印 `default-carousel.svg` 的 HTML 片段）/ 简介 / 联系方式 |
| `{{METHODS}}` | 认证方式按钮 + 表单（按 `auth_methods` 生成，彩色圆角按钮） |

**硬性要求**：表单必须 `method="post" action="/cgi-bin/portal"`；密码/卡密输入框 `name="pass"`；
退出登录链接要在模板里写**绝对地址** `http://<lan_ip>:<portal_port>/cgi-bin/portal?action=logout`（`<lan_ip>` 即路由器 LAN IP，
如 `192.168.1.1`，端口即 `portal_port`，默认 `18080`；配了 `portal_host` 时用 `http://<portal_host>:<portal_port>/cgi-bin/portal?action=logout`）。不能写相对路径 `/cgi-bin/portal?action=logout`：
认证通过后劫持已撤销，页面若还停在原网址（如 `http://example.com/cgi-bin/portal`），相对路径会被浏览器解析到
`http://example.com/cgi-bin/portal`，退出登录就失效了。用 `{{AUTHED}}` 占位符的模板无需关心，CGI 已自动生成绝对地址。

### 方式 B：改默认页

- 默认认证页模板：`/usr/share/wifiauth/portal/portal.html`（轮播图 + 头像/名称/联系方式 +
  简介 +「选择联网方式」+ 彩色按钮）。改完直接生效；想保留默认页就复制成 `custom.html` 再改。
- 内置默认图（固定使用，已取消自定义上传）：`/usr/share/wifiauth/portal/img/default-{avatar,bg,carousel}.svg`，三张图都带版权与官网水印 `© 2026 AWA · www.akkdiy.cn`；认证页不显示 LOGO。
- 未认证时访问 `/`（含任何网站的首页）也由 CGI 302 跳到认证页（默认模板已改名 `portal.html`，旧版静态 `index.html` / `default.html` 已删除——uhttpd 会把 `/` 自动映射到 index.html / default.html 并直接静态返回，绕开 CGI 导致不跳转）
- 标题用 `uci wifiauth.main.page_title`（LuCI → WiFi 认证 → 页面标题）

---

## 10. LuCI 后台

LuCI → 服务 → WiFi 认证。只有本地认证一种模式，页面区块：

| 区块 | 选项 |
|---|---|
| 基本设置 | enabled、lan_iface（自动列网卡）、lan_extra（附加三层接口）、portal_port、**portal_host（认证页域名，固定 wifiauth.akkdiy.cn，只读不可改）**、**portal_port80（隐藏端口号，用 80 端口访问认证页）**、dns_port、session_timeout |
| 认证页外观 | 认证页预览链接、page_title、page_contact（提示 `www.akkdiy.cn`）、page_intro、**认证页图片（固定内置：带版权与官网水印的头像 / 轮播图 / 背景图，只读预览，已取消自定义上传）**、**redirect_url（认证成功后跳转至，固定 https://www.akkdiy.cn，只读不可改）** |
| 认证方式 | auth_methods（多选：密码 / 用户 / 动态验证码 / 试用 / 上网码；**开启插件必须启用「密码认证（固定密码）」，否则保存时强制关闭「启用」并提示**）+ 各方式参数（密码，默认 `admin`、users、**userpass_timeout（用户认证有效期，默认 86400 = 24 小时）**、trial_timeout/trial_once、vouchers）+ **动态验证码（TOTP）**：显示当前密钥与 `otpauth://` 链接、totp_issuer、勾选重新生成密钥 |
| 已认证设备 | 已认证设备表（IP / MAC / 主机名 / 认证方式 / 用户 / 剩余有效期，含三层 IP 客户端）+「取消认证」「设置过期（分钟）」+ ios_mac_inherit 开关 |
| 免认证设置 | 选择设备加入免认证（弹窗多选）、bypass_mac、**免认证 MAC · 设备名称 / 备注**（每个 MAC 显示当前识别到的设备名/IP，可填备注，保存到 `bypass_name`） |
| 关于 / 版权归属 | 作者 AWA、© 2026 AWA、官网 www.akkdiy.cn、GitHub 仓库链接、许可说明（只显示，不写配置） |

**「选择设备加入免认证」**：点「选择设备…」→ 弹出当前 LAN 设备列表（DHCP 租约 + ARP，IP / MAC / 名字）→
搜索、勾选（可多选）、全选 / 清空 → 确定 → 保存并应用：自动把它的 MAC 加进 `bypass_mac`
（已经存在的不会重复加）。已经在免认证列表里的设备会带「已免认证」标记。免认证只认 MAC，没有 IP / 域名白名单。

说明：
- **认证页图片（固定内置）**：头像 / 轮播图 / 背景图一律使用内置 SVG（`/usr/share/wifiauth/portal/img/default-{avatar,carousel,bg}.svg`，都带 `© 2026 AWA · www.akkdiy.cn` 水印），LOGO 不显示；**已取消头像 / LOGO / 轮播图 / 背景图的自定义上传**，LuCI 只读预览这三张内置图，旧配置里的 `avatar` / `logo` / `bg_image` / `carousel` 字段不再生效（保存时自动清掉）。
- **已认证设备**：列表来自 nft 的 `auth`（MAC）+ `auth_ip`（三层 IP）集合（真实状态）+ `/tmp/wifiauth/authdb`（IP / 方式 / 用户 / 主机名；三层客户端的 key 是 `ip:<IP>`）。
  「取消认证」= `nft delete element ... auth { MAC }` + 删 authdb 记录 → 设备立刻被踢下线，再访问任何 http 网址都会 302 回认证页，必须重新认证；
  「设置过期」= 重设该 MAC 的 timeout（填分钟数，0/留空 = 永久）。这两个操作**不重启服务**（只改 nft 集合）。
  `restart` 会先把当前 auth/auth_ip 集合快照到 `/tmp/wifiauth/auth_cache`，再把「表定义 + 免认证 MAC + 快照设备」写进同一份 nft 规则文件、一次 `nft -f` 原子替换（旧规则一直生效到新规则提交，没有空窗）；随后只重启自己的 uhttpd / dnsmasq 两个进程 → 改配置期间已认证设备不断线、未认证设备也不会被短暂放行。
- **iPhone 私有地址轮换**（`ios_mac_inherit`，默认开）：iOS 18「轮换」私有无线局域网地址后 MAC 会变 →
  新 MAC 的 DHCP 主机名如果和某个还在认证中的设备一样，自动把认证继承给新 MAC（沿用剩余有效期，老 MAC 删掉）；
  若新 MAC 的第一条请求是苹果/安卓的「有没有门户」探测，直接回 `Success` / `204` → 系统不弹认证页。
- **免认证 MAC 的设备名称 / 备注**：`bypass_name` 列表每项 `mac=备注`；LuCI「免认证 MAC · 设备名称 / 备注」表格实时显示每个免认证 MAC 当前在 DHCP 租约 / ARP 里的设备名和 IP，旁边的备注框可改（留空保存 = 清掉备注），保存后只保留还在 `bypass_mac` 里的 MAC。用「选择设备加入免认证」弹窗新勾选的设备会自动把当前 DHCP 主机名记成备注。备注只用于后台辨认，不影响防火墙规则。
- **iPhone 小贴士**：默认认证页底部有可折叠卡片「iPhone 老要重新认证？」，里面三步图文：设置 → 无线局域网 → 该网络 `(i)` → 私有无线局域网地址改成「固定」（或关闭）。
- **认证成功后跳转至（固定 https://www.akkdiy.cn）**：「基本设置 → 认证成功后跳转至」只读显示 `https://www.akkdiy.cn`，没有输入框、不能修改（提交时强制写回该值；认证页 CGI 只认 `WF_FIXED_REDIRECT_URL`，手动改 uci `redirect_url` 也不生效）。认证成功页的「继续上网 →」和免认证设备的按钮走同源 `/cgi-bin/portal?action=go`，已认证时 302 到 `https://www.akkdiy.cn`（no-store）。
- **认证页域名（固定 wifiauth.akkdiy.cn）**：「基本设置 → 认证页域名」只读显示 `wifiauth.akkdiy.cn`，没有输入框、不能修改（提交时强制写回该值；认证页 CGI 和 `wf_dns_sync` 只认 `WF_FIXED_PORTAL_HOST`，手动改 uci 也不生效）。认证页跳转地址是 `http://wifiauth.akkdiy.cn:<portal_port>/cgi-bin/portal`（勾选隐藏端口后是 `http://wifiauth.akkdiy.cn/`）——Windows 地址栏、iPhone 门户标题都显示域名，不再显示路由器 IP。原理：未认证设备的 DNS 被私有 dnsmasq 劫持（所有域名都答路由器 IP）；已认证设备由 `wifiauth.sh` 在主 dnsmasq 配置里加一条 `address=/wifiauth.akkdiy.cn/<lan_ip>` 本地解析（`dhcp.@dnsmasq[0].address`，只加这一条，改动才 reload 主 dnsmasq 约 1 秒；卸载会删掉）。
- **隐藏端口号和路径（portal_port80）**：再勾选「隐藏端口号和路径（地址只显示 http://域名/）」后，认证页地址变成 `http://wifiauth.akkdiy.cn/`（不带 `:18080`，也不带 `/cgi-bin/portal`）。实现：① 未认证设备的 80 端口本来就被 nft 重定向到 `:portal_port`，URL 不变，认证页 uhttpd 的 `-E /cgi-bin/portal` 把根路径 `/` 交给 CGI，表单 `action="/"`；② 已认证设备 80 端口直达主 uhttpd，`/www/cgi-bin/portal` 转发脚本（`exec /usr/share/wifiauth/portal/cgi-bin/portal`，服务启动时缺失会自动补回）负责退出登录（链接仍是 `/cgi-bin/portal?action=logout`，退出后 302 回 `/`）和 LuCI 预览；③ 页面里的 `/img/...` 自动改成 `http://wifiauth.akkdiy.cn:18080/img/...`（浏览器直接向认证页 uhttpd 取图，地址栏始终不显示端口）。LuCI 的 80 端口监听不改。④ `portal_port80=1` 时 wifiauth.sh 还会把 `/etc/config/uhttpd` 的 `uhttpd.main.index_page` 临时改成 `cgi-bin/portal`（原值记在 uci `wifiauth.main.portal_uhttpd_index_prev`/`portal_uhttpd_index_set`，停用/停止/卸载自动改回并重启主 uhttpd）：已认证设备直接打开 `http://wifiauth.akkdiy.cn/` 仍停在认证页（✅ 已认证 / 继续上网 → / 退出登录），不再跳 `/cgi-bin/luci/`；管理员用 IP 打开 `http://<路由器IP>/` 时由 CGI 302 回 `/cgi-bin/luci/`，LuCI 后台访问不受影响。
- **随路由器备份**：`/lib/upgrade/keep.d/wifiauth` 列出插件后台数据 `/etc/config/wifiauth`（认证密码、账号、卡密、TOTP 密钥、免认证 MAC 与备注、认证页域名、隐藏端口开关、页面文字等全部配置），LuCI「系统 → 备份/升级 → 生成备份」/ `sysupgrade -b` 会一起打包，恢复备份 / 刷机保留配置后自动还原。认证页图片已取消自定义（随安装包提供），不再需要备份图片；已认证设备名单在 `/tmp` 属于临时状态，不备份。
- 未认证设备访问任何 http 网址 / 路由器 LuCI / 系统联网探测地址，CGI 都会 302 跳转到 `http://wifiauth.akkdiy.cn<:portal_port>/cgi-bin/portal`（开了 `portal_port80` 则跳到 `http://wifiauth.akkdiy.cn/`；认证页本身不跳转，避免死循环）；退出登录或被「取消认证」后同样立刻恢复这种拦截（取消认证/退出登录立即删 nft auth 元素，下一个请求就 302 回认证页，HTTPS 立即被 RST）。
- **免认证设备视同已认证**：`bypass_mac` 里的设备打开认证页显示「✅ 免认证设备，可以上网了」+「继续上网 →」（没有退出登录按钮），`?action=go` 直接 302 到 `redirect_url`，`?action=status` 返回 1。
- **认证状态轮询（action=status）**：认证成功页每 3 秒（以及标签页重新可见/获得焦点时）请求同源 `/cgi-bin/portal?action=status`（返回 1=已认证/免认证，0=未认证，no-store）；管理员取消认证、退出登录、到期或移出免认证后，页面最多 3 秒自动刷新回认证页。
- 保存时 `commit_handler` 会顺手清理旧版遗留的 uci 键（`backend`、`cloud_*`、`auth_mode`、`countdown_sec`、`phone_code`、`bypass_ip`、`allow_*`、`popup_*`，以及已取消自定义的 `avatar`、`logo`、`bg_image`、`carousel`、`clear_*`）。
- 没做的：无流量超时（idle timeout）、微信连 WiFi / QQ / 微博 / 短信这类要第三方平台密钥的 OAuth 认证。

---

## 11. 认证方式：本地认证（密码 / 用户 / 动态验证码 / 试用 / 上网码）

`auth_methods` 是列表（可多选，认证页按 `pass userpass trial voucher totp` 里的顺序出按钮，哪个勾了出哪个）：`uci add_list wifiauth.main.auth_methods=totp`（或 LuCI → 认证方式 里勾）。**开启插件（`enabled=1`）必须启用「密码认证（固定密码）」`password`（默认密码 `admin`），否则不允许开启**（LuCI 保存时强制关闭并提示，`wifiauth.sh` 启动拒绝，避免只开 TOTP / 卡密等导致全部认证方式失效、无法登录后台）。

| 方式 | 值 | 说明 |
|---|---|---|
| 密码认证 | `password` | 门户里输 `password`（共享密码），比对 `uci wifiauth.main.password` |
| 用户认证 | `userpass` | 门户里输账号 + 密码，比对 `users` 列表（`账号:密码`）；**认证有效期默认 24 小时**（`userpass_timeout`，默认 86400 秒，0 = 永久） |
| 动态验证码 | `totp` | 门户里输 **6 位动态码**，用验证器 App（Google Authenticator 等）生成。密钥 `totp_secret`（32 位 base32，后台自动生成，LuCI 可重新生成），链接 `otpauth://totp/<issuer>:wifi?secret=<secret>&issuer=<issuer>&algorithm=SHA1&digits=6&period=30`。算法 RFC 6238：HMAC-SHA1（`openssl dgst -sha1 -mac HMAC`），30 秒一步，允许 ±1 步（±30 秒）误差；同一设备 10 分钟内连续错 8 次会暂时拒试（限流），错误提示「动态验证码不正确或已过期」 |
| 试用认证 | `trial` | 限时试用（`trial_timeout` 秒），`trial_once=1` 时每台设备只能试用一次 |
| 上网码认证 | `voucher` | 一次性卡密（`vouchers` 列表），用完自动删 |

- 认证接口：`POST /cgi-bin/portal`，表单 `method=<方式>&pass=<值>`（TOTP 的 `pass` 是 6 位数字；`userpass` 另有 `username=<账号>`）。成功后写 nft `auth` 集合（`timeout session_timeout`；`userpass` 用 `userpass_timeout`，默认 86400 秒 = 24 小时；`trial` 用 `trial_timeout`）并记入 `/tmp/wifiauth/authdb`。
- 命令行查看 / 重置 TOTP：`wifiauth.sh totp` 输出当前 `otpauth://` 链接（没密钥会自动生成）；`wifiauth.sh totp-new` 重新生成密钥并输出新链接。
- 依赖：`openssl`（TOTP HMAC 计算；OpenWrt 包 `openssl-util`，24.10 默认自带 `/usr/bin/openssl`）。
- 已删除：一键认证（click）、倒计时认证（countdown）、手机认证（phone）；旧版 `auth_mode` / `backend` / 云端相关字段不再使用（保存时自动清理）。
- 安全：密码认证输入不能为空；`password` 留空 / 没设时按默认密码 `admin` 处理（开启插件必须启用密码认证，启用后请尽快改掉默认密码）；TOTP 校验只接受 6 位数字，密钥只在 LuCI（已登录管理员）里显示。

**为什么 LuCI 用 `commit_handler` 而不是 `on_after_commit`**（给改代码的人）：
- 新版 LuCI（25.12）的 uci 是 rpcd 会话暂存（ubus），命令行 `uci` 看不到表单刚提交的值 → 统一走 `luci.model.uci`（`self.uci`）。
- CBI 跑完 `on_after_commit` 后会再 parse 一遍表单，把表单里的旧 `bypass_mac` 写回去 →
  所以在 `commit_handler`（re-parse 之后）里做合并，才是最终值。

---

## 12. 安装包（ipk）

`dist/` 里有直接能装的 ipk（`Architecture: all`，ARM / x86_64 通用）：

```
dist/wifiauth_1.0.0-1_all.ipk
dist/luci-app-wifiauth_1.0.0-1_all.ipk
```

```sh
opkg install wifiauth_1.0.0-1_all.ipk luci-app-wifiauth_1.0.0-1_all.ipk
```

> ipk 是 opkg 的 tar.gz 格式（OpenWrt 23.05 / 24.10 等，官方同款）。OpenWrt 25.12+ 用 apk 的话，用 `install-on-router.sh` 直接拷文件即可（或自己用 SDK 编 apk）。
> 装完 LuCI → 服务 → WiFi 认证（需要 luci-compat）。

## 13. 许可

- 作者：**AWA** · 版权：© 2026 AWA · 官网：<https://www.akkdiy.cn> · GitHub：<https://github.com/awahello/openwrt-wifiauth>
- 本项目采用 [PolyForm Noncommercial License 1.0.0](./LICENSE)（非商业许可，**禁止商用**）：仅限个人学习、研究等非商业用途；商业授权请联系作者。
- 插件里也标注了作者 / 版权 / GitHub：LuCI 后台「关于 / 版权归属」区块、默认认证页页脚、ipk 包信息。
