# openwrt-wifiauth —— 仿爱快「WiFi 认证」的 OpenWrt 插件

> 目标：像爱快的「认证计费 → WiFi 认证」那样，**未认证设备只能打开认证页，认证通过才放行上网**。
> 附带条件（用户要求）：**不能影响 OpenWrt 其它功能和网络**。

```
wifiauth/               ← 后端包（init 脚本 + 核心 shell + 认证页 CGI）
luci-app-wifiauth/      ← LuCI 配置页（LuCI → 服务 → WiFi 认证）
install-on-router.sh    ← 在路由器上直接装（不走 opkg）
uninstall-on-router.sh  ← 卸干净
```

---

## 1. 它干了什么（对照爱快）

| 爱快 | 本插件 |
|---|---|
| 认证计费 → WiFi 认证 | `wifiauth` 服务（`/etc/init.d/wifiauth`） |
| 未认证只弹认证页 | nft 劫持 DNS(53) + HTTP(80) → 本地认证页；HTTPS(443) 直接 RST；其余转发全 drop |
| 认证方式：账号密码 | `auth_mode=password`（一个共享密码） |
| 一键认证 | `auth_mode=click`（点一下按钮就过） |
| 优惠券 / 上网码 | `auth_mode=voucher`（一次性卡密，用完自动从列表删） |
| 认证有效期 | `session_timeout`（秒；0 = 永久） |
| 免认证 MAC 白名单 | `bypass_mac`（nft bypass 集合） |
| 认证用户列表 | `wifiauth.sh status` / `nft list set inet wifiauth auth` |
| 认证后跳转网址 | `redirect_url` |

**没做的**（爱快那些靠云/公众号的）：微信连 WiFi、手机号短信、钉钉/企业微信、优惠券计费、云平台。
这些要外部认证服务器，本插件留的是「本地认证」这一路。

## 2. 工作原理

```
客户端(未认证, MAC 不在 auth 集合)
   │  ① DNS 查询(任意服务器:53) ──nft redirect──▶ 本机 dnsmasq 实例 (lan_ip:15353) → 任何域名都答 lan_ip
   │  ② HTTP(任意 IP:80)       ──nft redirect──▶ 本机 uhttpd 实例 (:18080) → 404 → /cgi-bin/portal 认证页
   │  ③ HTTPS(443)             ──nft reject──▶ RST
   │  ④ 其它转发流量            ──nft drop──▶ 丢弃
   ▼
认证页（CGI）→ 输密码/卡密 → 校验通过 → nft add element inet wifiauth auth { MAC timeout 3600s }
   ▼
该 MAC 在 auth 集合里 → nft 规则里 `return` → 交回 fw4 原规则 → 正常上网
   ▼
到期后 nft 集合元素自动过期消失 → 又回到未认证
```

**三层（L3）隧道客户端**（WireGuard / Tailscale 对端，`lan_extra` 里的接口，如 `wg0`）没有 MAC：
同一个流程，但按 **源 IP** 匹配 `auth_ip` / `bypass_ip` 集合；认证页认证成功后写 `nft add element inet wifiauth auth_ip { IP timeout 3600s }`。
（不处理这些接口的话，走隧道连到路由器的客户端会绕过认证，直接看到 `192.168.1.1` 的 LuCI 登录页，而不是认证页。）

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
4. 认证页是**单独的 uhttpd 实例**（`:18080`），不碰 LuCI 的 uhttpd（80/443）；劫持 DNS 是**单独的 dnsmasq 实例**（`lan_ip:15353`），不改主 dnsmasq 配置。
5. 不修改 `/etc/config/network`、`/etc/config/firewall`、`/etc/config/dhcp`。
6. 优先级：filter `raw - 10`（early）、nat `dstnat - 10`（prerouting）、filter `filter - 10`（forward）→ 都在 fw4 / OpenClash 的链之前跑，但只做自己的事。
7. **stop 即恢复**：`/etc/init.d/wifiauth stop` 会 `nft delete table inet wifiauth` + 杀掉两个独立进程 → 网络立刻回到没装过的样子。
8. 默认 `enabled=0`：装完不启用，什么都不做。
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
（或命令行：`uci set wifiauth.main.enabled=1; uci set wifiauth.main.password='你的密码'; uci commit wifiauth; /etc/init.d/wifiauth restart`）

### 方法 B：编译 ipk（有 OpenWrt SDK 的话）

```sh
# 把 wifiauth/ 和 luci-app-wifiauth/ 拷进 SDK 的 package/ 目录
cp -r wifiauth luci-app-wifiauth  $SDK/package/
cd $SDK && make defconfig && make package/wifiauth/compile V=s && make package/luci-app-wifiauth/compile V=s
# 产物在 $SDK/bin/packages/<arch>/base/ 或 .../luci/
opkg install wifiauth_*.ipk luci-app-wifiauth_*.ipk
```

依赖：`nftables`、`uhttpd`、`dnsmasq`（OpenWrt 默认都有）、`luci-compat`（LuCI 用）。

## 5. 配置项（`/etc/config/wifiauth`）

| 项 | 默认 | 说明 |
|---|---|---|
| `enabled` | 0 | 总开关 |
| `lan_iface` | br-lan | 只对这个接口进来的客户端生效 |
| `lan_extra` | （空=自动） | 附加的三层接口（WireGuard / Tailscale 这类没有 MAC 的隧道，空格分隔如 `wg0 tailscale0`）。这些接口进来的客户端按 **IP** 认证（`auth_ip` / `bypass_ip` 集合）。空 = 自动检测有 IPv4 的 `wg*` / `tailscale*`（不会选默认路由所在网卡）；`none` = 不处理任何隧道 |
| `portal_port` | 18080 | 认证页端口（单独 uhttpd 实例；被占用了 start 会报错） |
| `dns_port` | 15353 | 劫持 DNS 的端口（单独 dnsmasq 实例，只监听 lan_ip） |
| `session_timeout` | 3600 | 认证有效期（秒）；0 = 永久 |
| `backend` | local | 认证模式：`local` 本地模拟 / `ikuai` 爱快云认证 |
| `auth_methods` | 列表 | （本地模拟）启用的认证方式（可多选）：`password` 密码 / `userpass` 用户 / `click` 一键 / `trial` 试用 / `countdown` 倒计时 / `phone` 手机 / `voucher` 上网码；空/没这个字段 = 回退老 `auth_mode`；`none` = 一个都不启用 |
| `auth_mode` | password | 老字段（兼容）：`password` / `click` / `voucher` |
| `password` | （空） | （本地模拟）密码认证的密码 |
| `users` | 列表 | （本地模拟）用户认证账号，每项 `账号:密码` |
| `vouchers` | 列表 | （本地模拟）上网码认证的卡密（一次性） |
| `trial_timeout` / `trial_once` | 1800 / 1 | （本地模拟）试用时长（秒）/ 每台设备是否只能试用一次 |
| `countdown_sec` | 10 | （本地模拟）倒计时认证的倒计时秒数（结束自动认证） |
| `phone_code` | （空） | （本地模拟）手机认证固定验证码（空 = 只校验手机号格式） |
| `page_title` / `page_contact` / `page_intro` | — | （本地模拟）认证页文字：标题 / 联系方式 / 简介 |
| `avatar` / `logo` / `bg_image` / `carousel` | （空） | （本地模拟）头像 / LOGO / 背景图 / 轮播图（`/img/xxx` 或 URL；空 = 用内置默认图 `/img/default-*.svg`；LuCI 可直接上传覆盖） |
| `ios_mac_inherit` | 1 | （本地模拟）iPhone 私有地址「轮换」后免重认证（按 DHCP 主机名继承认证） |
| `redirect_url` | https://www.baidu.com | （本地模拟）认证成功后页面跳转 |
| `popup_apple` / `popup_android` | 1 | （本地模拟）连上 WiFi 是否自动弹认证页 |
| `cloud_gwid` | （空） | （爱快云认证）设备 GWID，绑定时自动生成 |
| `cloud_bound` | 0 | （爱快云认证）是否已绑定爱快云 |
| `bypass_mac` | 列表 | 免认证 MAC（两种模式通用） |
| `bypass_ip` | 列表 | 免认证 IP（三层客户端：从 `lan_extra` 隧道进来的设备，例 `192.168.10.2`） |
| `allow_ip` / `allow_domain` / `allow_domain_https` | 列表 | 免认证 IP / 域名白名单（两种模式通用） |

## 6. 验证 / 排错

```sh
/etc/init.d/wifiauth status         # 或 wifiauth.sh status
nft list table inet wifiauth        # 看规则
cat /tmp/wifiauth/wifiauth.log      # 日志
nft list set inet wifiauth auth     # 已认证的 MAC + 剩余时间
netstat -lntup | grep -E '18080|15353'   # 两个独立实例在听
```

- 手机连 WiFi → 应自动弹出认证页（或浏览器打开任意 http 网址会跳过来）。
- 认证成功 → 立刻能上网；`nft list set inet wifiauth auth` 里能看到你的 MAC。
- 想退出认证：认证成功页上的「退出登录」，或 `wifiauth.sh` 没有 logout 子命令 → 用
  `nft delete element inet wifiauth auth '{ AA:BB:CC:DD:EE:FF }'`。

**排错**
- 认证页打不开：看 `netstat -lntup | grep 18080`；看 `/tmp/wifiauth/wifiauth.log`。
- 弹不出自动认证页：安卓/iOS 的联网检测走的是 http，会被 302 到认证页；如果系统用 HTTPS 检测会失败但仍会提示"需登录"。
- 想换端口：改 `portal_port` / `dns_port` 后 restart。
- 没装 `luci-compat`（24.10 之后）→ LuCI 页面看不到，但 CLI/uci 照常能用。

## 7. 已知限制

- 只支持 **fw4（nftables）** 的 OpenWrt（22.03+）。21.02 及更早是 iptables，不适用。
- 按 **接口**（br-lan + `lan_extra` 里的三层隧道）生效，不是按 SSID。多 SSID 要按 SSID 认证，需要把 SSID 分到不同网桥/VLAN 再改 `lan_iface`。
- 三层隧道客户端（WireGuard / Tailscale）没有 MAC，**按 IP 认证**（`auth_ip` 集合，同一个 IP 下的所有设备共用一次认证）；IP 由隧道对端分配（如 WireGuard 的 AllowedIPs）。
- 不做微信连 WiFi / 短信认证（要外部认证服务器，见 openNDS 的 FAS 方案）。
- 认证状态存在 nft 集合里，**路由器重启后清空**（要重新认证）。
- 未认证客户端 IPv6 也会被 drop（`iifname` + `drop` 不分 v4/v6）。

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
| `{{REDIRECT}}` | 认证后跳转网址（`redirect_url`） |
| `{{MODE}}` | 认证方式：password / click / voucher |
| `{{STATE}}` | guest（未认证）/ authed（已认证） |
| `{{AVATAR}}` / `{{BG}}` | 头像 / 页面背景图地址（没设就是内置默认图） |
| `{{LOGO}}` / `{{CAROUSEL}}` / `{{INTRO}}` / `{{CONTACT}}` | LOGO / 轮播图 / 简介 / 联系方式（HTML 片段，没设就空） |
| `{{METHODS}}` | 认证方式按钮 + 表单（按 `auth_methods` 生成，仿爱快认证模板的彩色圆角按钮） |

**硬性要求**：表单必须 `method="post" action="/cgi-bin/portal"`；密码/卡密输入框 `name="pass"`；
退出登录链接要在模板里写**绝对地址** `http://<lan_ip>:<portal_port>/cgi-bin/portal?action=logout`（`<lan_ip>` 即路由器 LAN IP，
如 `192.168.1.1`，端口即 `portal_port`，默认 `18080`）。不能写相对路径 `/cgi-bin/portal?action=logout`：
认证通过后劫持已撤销，页面若还停在原网址（如 `http://example.com/cgi-bin/portal`），相对路径会被浏览器解析到
`http://example.com/cgi-bin/portal`，退出登录就失效了。用 `{{AUTHED}}` 占位符的模板无需关心，CGI 已自动生成绝对地址。

### 方式 B：改默认页

- 默认认证页模板：`/usr/share/wifiauth/portal/default.html`（仿爱快认证模板样式：轮播图 + 头像/名称/联系方式 +
  简介 +「选择联网方式」+ 彩色按钮）。改完直接生效；想保留默认页就复制成 `custom.html` 再改。
- 内置默认图：`/usr/share/wifiauth/portal/img/default-{avatar,bg,carousel}.svg`
- 0 秒跳转页：`/usr/share/wifiauth/portal/index.html`（只是 meta refresh 到 `/cgi-bin/portal`）
- 标题用 `uci wifiauth.main.page_title`（LuCI → WiFi 认证 → 页面标题）

---

## 10. LuCI 后台（认证模式 + 按模式显示设置）

LuCI → 服务 → WiFi 认证。页面按「认证模式」自动切换显示：

| 区块 | 什么时候显示 | 选项 |
|---|---|---|
| 基本设置 | 两种模式都显示 | enabled、lan_iface（自动列网卡）、lan_extra（附加三层接口）、portal_port、dns_port、session_timeout |
| 认证模式 | 两种模式都显示 | `backend`：本地模拟 / 爱快云认证 |
| 本地模拟 · 认证页外观 | 仅本地模拟 | 认证页预览链接、page_title、page_contact、page_intro、**头像/LOGO/背景图/轮播图（可上传覆盖 + 恢复默认）**、redirect_url |
| 本地模拟 · 认证方式 | 仅本地模拟 | auth_methods（多选：密码 / 用户 / 一键 / 试用 / 倒计时 / 手机 / 上网码）+ 各方式参数（密码、users、trial_timeout/trial_once、countdown_sec、phone_code、vouchers） |
| 本地模拟 · 已认证设备 | 仅本地模拟 | 已认证设备表（IP / MAC / 主机名 / 认证方式 / 用户 / 剩余有效期，含三层 IP 客户端）+「取消认证」「设置过期（分钟）」+ ios_mac_inherit 开关 |
| 本地模拟 · 终端展示 | 仅本地模拟 | popup_apple、popup_android（关掉 = 该设备连上 WiFi 不自动弹认证页） |
| 爱快云认证 | 仅爱快云认证 | 绑定状态、GWID、绑定码、认证方式说明（去爱快云后台设）、认证模板状态 |
| 免认证设置 | 两种模式都显示 | 选择设备加入免认证（弹窗多选）、bypass_mac、bypass_ip（三层客户端免认证 IP）、allow_ip、allow_domain、allow_domain_https |

**「选择设备加入免认证」**：点「选择设备…」→ 弹出当前 LAN 设备列表（DHCP 租约 + ARP，IP / MAC / 名字）→
搜索、勾选（可多选）、全选 / 清空 → 确定 → 保存并应用：自动把它的 MAC 加进 `bypass_mac`、IP 加进 `allow_ip`
（已经存在的不会重复加）。已经在免认证列表里的设备会带「已免认证」标记。

说明：
- **切模式不丢配置**：显隐是按 class 隐藏（行还在表单里，值照常提交），没用 CBI 的 `depends`
  （`depends` 会把行从 DOM 删掉 → 保存时字段不提交 → `rmempty` 的字段被 uci 删掉）。
- **logo / carousel**：填地址（图片放 `/usr/share/wifiauth/portal/img/`，填 `/img/logo.png`；或填外网 URL）。
- **allow_ip**：直接进 nft 的 `allow_ip` 集合 → 未认证访问这些 IP：nat 不重定向、forward 不 drop → 直接放行。
- **allow_domain / allow_domain_https**：服务 start 时用 nslookup 解析成 IP 塞进 `allow_ip` 集合（重启服务刷新）。
- **popup_apple=0** → 把 captive.apple.com 等系统检测域名加进 allow_ip（设备拿到正常响应就不弹页）；**popup_android=0** → connectivitycheck.gstatic.com 等。
- **图片上传**：头像 / LOGO / 背景图 / 轮播图都是 LuCI 里的文件选择控件（FileUpload → LuCI 自带 `/cgi-bin/cgi-upload` 传到
  `/etc/luci-uploads/`）→ 点「保存并应用」时 `commit_handler` 校验（jpg/png/gif/webp，按文件头认、≤2MB）→ 拷到
  `/usr/share/wifiauth/portal/img/<槽位>-<时间>.<ext>`，uci 里存 `/img/xxx`；「恢复默认 / 清空」勾上保存就回内置默认图。
- **已认证设备**（本地模拟）：列表来自 nft 的 `auth`（MAC）+ `auth_ip`（三层 IP）集合（真实状态）+ `/tmp/wifiauth/authdb`（IP / 方式 / 用户 / 主机名；三层客户端的 key 是 `ip:<IP>`）。
  「取消认证」= `nft delete element ... auth { MAC }` → 设备立刻被踢下线，下次打开网页重新弹认证页；
  「设置过期」= 重设该 MAC 的 timeout（填分钟数，0/留空 = 永久）。这两个操作**不重启服务**（只改 nft 集合）。
  `restart` 前会把 auth 集合快照到 `/tmp/wifiauth/auth_cache`、start 后恢复 → 改配置 / 上传图片不会把已认证设备全踢下线。
- **iPhone 私有地址轮换**（`ios_mac_inherit`，默认开）：iOS 18「轮换」私有无线局域网地址后 MAC 会变 →
  新 MAC 的 DHCP 主机名如果和某个还在认证中的设备一样，自动把认证继承给新 MAC（沿用剩余有效期，老 MAC 删掉）；
  若新 MAC 的第一条请求是苹果/安卓的「有没有门户」探测，直接回 `Success` / `204` → 系统不弹认证页。
- 没做的：无流量超时（idle timeout）、微信连 WiFi / QQ / 微博 / 短信这类要第三方平台密钥的 OAuth 认证（本地模拟做不了，用爱快云认证）。

---

## 11. 认证模式：`backend` = local（本地模拟）| ikuai（爱快云认证）

`uci set wifiauth.main.backend=local|ikuai`（LuCI → WiFi 认证 → 认证模式）

| backend | 行为 | LuCI 里显示 |
|---|---|---|
| **local**（默认） | 插件自己模拟：插件自带认证页（`default.html` 仿爱快模板样式 / `custom.html` 模板），`POST /cgi-bin/portal`（`method=…`），支持密码 / 用户 / 一键 / 试用 / 倒计时 / 手机 / 上网码（可多选，页面出彩色按钮）；后台可看已认证设备、取消认证、单独设过期；iPhone 换 MAC 免重认证 | 本地模拟的 4 块（外观 / 认证方式 / 已认证设备 / 终端展示） |
| **ikuai** | 爱快云认证：iKuai 兼容后端，未认证 302 到 `/templates/custom/index.html?timestamp=&gwid=&user_ip=&mac=&router_ver=&firmware=`；认证走 `/Action/webauth-up?type=…`（3 固定密码 md5(密码+ip+mac) / md5(密码+"nullnull")、7/14 一键、11 试用、2 优惠券 username、1 账号密码）；结果 302 `/templates/custom/end.html?res=success|fail&status=…&errmsg=…&timestamp=…` | 只显示爱快云认证（绑定状态 / GWID / 绑定码 / 认证方式说明 / 认证模板） |

**爱快云认证（ikuai）**：
- 认证方式**不在插件里设** —— 去爱快云后台 → WiFi 认证 里设（微信连 WiFi / 手机号短信 / 一键 / 账号密码…）。
- 插件里只做两件事：**绑定**（爱快云「添加设备」的绑定码 → 保存并应用 → 调 `ikcloud.sh bind` → `cloud_bound=1`）
  和**用云端下发的认证模板渲染认证页**（`webauth.zip` 解出来的 `templates/custom/*.html` 放进
  `/usr/share/wifiauth/portal/templates/custom/`；插件自带一套 iKuai 风格模板 `{index,password,end}.html`）。
- 安全：`password` 没设（空）时，type=3 / type=1 一律判定失败（不会让 md5(""+ip+mac) 这种算得出来的值直接过）。

> 说明：ikuai 模式目前是「爱快云设备绑定 + iKuai 认证模板协议（本地判定）」——
> 微信连 WiFi / 短信这类**云端判定**还没接通，模板里的固定密码 / 一键 / 试用由插件本地兼容判定。

**爱快云「在线」保活（rclink）**：`backend=ikuai` 且 `cloud_bound=1` 时，`wifiauth.sh start` 会在后台起
`ikrclink.lua`（`/usr/share/wifiauth/ikrclink.lua`），让 爱快云 → 设备列表 显示**在线**：

1. 用爱快客户端证书（`/usr/share/wifiauth/ikcloud/client.crt` + `client.key`）HTTPS POST
   `https://as1.ikuai8.com:9443/routers/rc/<gwid>` → 拿 `token / rc_host / rc_port / rc_keepalive_intvl`；
2. TCP 连 `rc_host:rc_port`，发 `auth_req`（msgtype=3，protobuf `AuthReq{gwid, token, keepalive_intvl}`）→ 收 `auth_resp`（code=0 成功）；
3. 每 `keepalive_intvl`（30s）发 `keepalive`（msgtype=1，"ping"）→ 收 `pong`（msgtype=2）；
4. 断了/失败自动重连（重新向 AS 要 token，失败退避 20s）。

依赖：`curl`（向 AS 发请求）、`lua`（luci-compat 带的 lua5.1）、`nixio`（luci-lib-nixio）。
日志：`/tmp/wifiauth/ikrclink.log`；LuCI「绑定状态」里会多一行「云连接：在线 / 未连接」。
（`backend=local` 或没绑定时不会起这个进程；`/etc/init.d/wifiauth stop` 会把它一起停掉。）

**为什么 LuCI 用 `commit_handler` 而不是 `on_after_commit`**（给改代码的人）：
- 新版 LuCI（25.12）的 uci 是 rpcd 会话暂存（ubus），命令行 `uci` 看不到表单刚提交的值 → 统一走 `luci.model.uci`（`self.uci`）。
- CBI 跑完 `on_after_commit` 后会再 parse 一遍表单，把表单里的旧 `bypass_mac` / `allow_ip` 写回去 →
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

本项目采用 [PolyForm Noncommercial License 1.0.0](./LICENSE)（非商业许可，**禁止商用**）：仅限个人学习、研究等非商业用途；商业授权请联系作者。
