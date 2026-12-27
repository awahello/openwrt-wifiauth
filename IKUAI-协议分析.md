# iKuai WiFi 认证（webauth）协议分析 —— 从 Q3000 3.7.15 固件里逆出来的

来源：`D:\vm\ikuai-fw\hw\rootfs\usr\openresty\lua\webauth\{index,release,web_post,hostinfo}.lua`
（Q3000 3.7.15 硬件固件：header+deflate JSON → tar → SquashFS → 可解；x86 img 的 rootfs 是加密的）

## 1. 组件

- **openresty** 监听 **689 (HTTP) / 700 (HTTPS)**，vhost 域名 **portal.ikuai8-wifi.com**（DNS 被 iKuai 劫持到路由器自己）
- lua：`index.lua`（入口/重定向/手机检测响应）、`release.lua`（认证）、`web_post.lua`（logout / webradius）、`hostinfo.lua`
- 模板：`/usr/ikuai/webauth/templates/{default,custom}/`；custom 来自 `/etc/mnt/template/webauth.zip`（爱快云下发）→ 解到 `/tmp/iktmp/webauth/custom`
- `/etc/release`：`PORTAL=portal.ikuai8-wifi.com`、`GWID`、`VERSION`、`FIRMWARENAME`
- 配置：`/tmp/iktmp/webauth/auth_mode.json`（IKCONFIG：passwd、popups、popups_ios、popups_android、authip_mode、ipgroup、api_switch、api_url、api_radius、各认证方式开关…）

## 2. 未认证客户端访问任意 URL → index.lua

- iOS（UA 含 `CaptiveNetworkSupport`）：
  - 没开认证 / 不在认证范围 → 200 `Success`
  - `popups==0 || popups_ios==0 || 已认证` → 200 Success
  - `/hotspot-detect.html` 特判（timeout=0），否则 20 秒内重复请求 → 200
  - 否则 302 → 模板页
- 安卓（URI 以 `/generate_204` 或 `/rsp204`）：
  - 没开认证 / 不在范围 → 204
  - `popups==0 || popups_android==0 || 已认证` → 204
  - `connect.rom.miui.com` → 302
  - 否则 302 → 模板页
- 其它 → 302 到模板页：

```
https://portal.ikuai8-wifi.com/templates/<custom|default>/index.html
    ?timestamp=<ts>&gwid=<GWID>&user_ip=<ip>&mac=<mac>&router_ver=<VERSION>&firmware=<FIRMWARENAME>
```

- `api_switch==1`（第三方认证 API）→ 换成 `api_url?<参数>`；
  `api_radius==1` → 参数 base64 编码：`ikver=1&ikenc=<base64>&refer=`

## 3. 认证提交：`GET /Action/webauth-up?type=<webid>&action=release&...`

`type` = 认证方式编号：

| type | 方式 | 提交参数 | 备注 |
|---|---|---|---|
| 1 | 用户密码 | `username`, `password`, `action=release` | 查 pppuser 表 |
| 2 | 优惠券 | `username`(券码), `action=release` | 查 coupon 表 |
| 3 | 固定密码 | `password`, `action=release` | **`password = md5(固定密码 + ip + mac)` 或 `md5(固定密码 + "nullnull")`** |
| 4 | 手机号短信 | | |
| 5/6 | QQ / 微博 | | |
| 7 | 一键认证（nopasswd） | 无 | 直接过 |
| 8/12 | 微信连 WiFi | | 走爱快云 |
| 11 | 免费试用 | | |
| 13 | RADIUS | | |
| 14 | 一键认证（倒计时 banner） | | |
| 15/16/17/18 | facebook / 红包 / twitter / google | | |
| 19 | 酒店 | | |
| 20 | 自定义 | | |
| 21 | 开放平台 openapi | `username` | `https://open.ikuai8.com/api/v3/private?gwid=..&username=..&ip_addr=..&mac=..&timestamp=..&token=md5(timestamp+key)` |

模板页（密码页等）：`/templates/custom/{user,password,coupon}.html?<原 query>`

## 4. 认证结果

- 成功/失败都 302 到：

```
/templates/custom/end.html?res=success|fail&status=<errmsg码>&errmsg=<文字>&timestamp=<ts>   （+ 原 query 参数）
```

- 错误码：10000 成功、10001 服务未开、10004 账号密码错、10015 固定密码错、10009 试用过期、10010 券已用 …
- 成功时执行：`/etc/ppp/webauth-release from_nginx userid=.. username=.. mac=.. ip_addr=.. webid=.. …` → iKuai 内部把该 MAC 加进已认证表放行

## 5. 其它端点

- `/logout` → web_post.lua
- `/webradius` → RADIUS 对接（api_radius）
- `/get_host_info`

## 6. 给 OpenWrt 插件的「打通」做法

1. 我们的 portal 实现同样三个约定：
   - 未认证 GET → 302 `/templates/custom/index.html?timestamp=&gwid=&user_ip=&mac=&router_ver=&firmware=`
   - `/Action/webauth-up?type=…` → 支持 type 3（md5 公式同款）、7/14、11、2、1
   - 结果 302 `/templates/custom/end.html?res=…&status=…&errmsg=…&timestamp=…`
2. 把爱快云下发的模板（webauth.zip → templates/custom/ 的 index.html / password.html / end.html …）丢进
   `/usr/share/wifiauth/portal/templates/custom/`，即可直接用爱快的认证页。
3. 我们的 `auth_mode` ↔ type 对应：password→3，click→7，voucher→2，试用→11
