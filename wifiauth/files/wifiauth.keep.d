# wifiauth 插件后台数据 —— 随 OpenWrt 系统备份（LuCI「系统 → 备份/升级 → 生成备份」/ sysupgrade -b）一起备份，
# 刷机 / 恢复配置后自动还原（安装到 /lib/upgrade/keep.d/wifiauth）。
#   /etc/config/wifiauth   插件全部配置与数据：认证密码、用户账号、卡密、TOTP 密钥、免认证 MAC 与备注、
#                          认证页域名 portal_host、隐藏端口 portal_port80、页面标题/联系方式/简介/跳转网址…
# 说明：头像 / LOGO / 轮播图 / 背景图已取消自定义（固定用内置带版权与官网的水印图片，随安装包提供），不用备份；
#      已认证设备名单 / 试用记录在 /tmp/wifiauth（临时状态），不备份；
#      认证页域名所需的本地 DNS 解析记录在 /etc/config/dhcp（已随 /etc/config/ 备份），服务启动时也会自动补齐。
/etc/config/wifiauth
