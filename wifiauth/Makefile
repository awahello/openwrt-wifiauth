include $(TOPDIR)/rules.mk

PKG_NAME:=wifiauth
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

PKG_LICENSE:=PolyForm-Noncommercial-1.0.0

include $(INCLUDE_DIR)/package.mk

define Package/wifiauth
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Local captive portal WiFi authentication (nftables + TOTP)
  DEPENDS:=+nftables +uhttpd +dnsmasq +openssl-util
  PKGARCH:=all
endef

define Package/wifiauth/description
  Local captive portal WiFi authentication for OpenWrt:
  password / user-pass / trial / voucher / TOTP dynamic code auth page,
  MAC whitelist, nftables enforcement (no network until authenticated).
  Only creates its own nftables table (inet wifiauth); does not modify fw4 rules,
  network config or the main dnsmasq instance. Stop/uninstall restores everything.
endef

define Build/Compile
endef

define Package/wifiauth/conffiles
/etc/config/wifiauth
endef

define Package/wifiauth/install
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN)  ./files/wifiauth.init $(1)/etc/init.d/wifiauth
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/wifiauth.config $(1)/etc/config/wifiauth
	$(INSTALL_DIR) $(1)/usr/share/wifiauth/portal/cgi-bin
	$(INSTALL_BIN)  ./files/wifiauth.sh $(1)/usr/share/wifiauth/wifiauth.sh
	$(INSTALL_BIN)  ./files/wf_devices.sh $(1)/usr/share/wifiauth/wf_devices.sh
	$(INSTALL_DATA) ./files/portal/index.html $(1)/usr/share/wifiauth/portal/index.html
	$(INSTALL_DATA) ./files/portal/default.html $(1)/usr/share/wifiauth/portal/default.html
	$(INSTALL_DATA) ./files/portal/custom.html.example $(1)/usr/share/wifiauth/portal/custom.html.example
	$(INSTALL_DIR) $(1)/usr/share/wifiauth/portal/img
	$(INSTALL_DATA) ./files/portal/img/default-avatar.svg $(1)/usr/share/wifiauth/portal/img/default-avatar.svg
	$(INSTALL_DATA) ./files/portal/img/default-bg.svg $(1)/usr/share/wifiauth/portal/img/default-bg.svg
	$(INSTALL_DATA) ./files/portal/img/default-carousel.svg $(1)/usr/share/wifiauth/portal/img/default-carousel.svg
	$(INSTALL_BIN)  ./files/portal/cgi-bin/portal $(1)/usr/share/wifiauth/portal/cgi-bin/portal
endef

$(eval $(call BuildPackage,wifiauth))
