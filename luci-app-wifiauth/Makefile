include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-wifiauth
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

PKG_LICENSE:=PolyForm-Noncommercial-1.0.0

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-wifiauth
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=LuCI support for wifiauth (captive portal WiFi auth)
  DEPENDS:=+wifiauth +luci-compat
  PKGARCH:=all
endef

define Package/luci-app-wifiauth/description
  LuCI configuration page for the wifiauth captive portal package.
endef

define Build/Compile
endef

define Package/luci-app-wifiauth/install
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/controller
	$(INSTALL_DATA) ./root/usr/lib/lua/luci/controller/wifiauth.lua $(1)/usr/lib/lua/luci/controller/wifiauth.lua
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/model/cbi
	$(INSTALL_DATA) ./root/usr/lib/lua/luci/model/cbi/wifiauth.lua $(1)/usr/lib/lua/luci/model/cbi/wifiauth.lua
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/view/wifiauth
	$(INSTALL_DATA) ./root/usr/lib/lua/luci/view/wifiauth/picker.htm $(1)/usr/lib/lua/luci/view/wifiauth/picker.htm
	$(INSTALL_DATA) ./root/usr/lib/lua/luci/view/wifiauth/mode.htm $(1)/usr/lib/lua/luci/view/wifiauth/mode.htm
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./root/usr/share/rpcd/acl.d/luci-app-wifiauth.json $(1)/usr/share/rpcd/acl.d/luci-app-wifiauth.json
endef

$(eval $(call BuildPackage,luci-app-wifiauth))
