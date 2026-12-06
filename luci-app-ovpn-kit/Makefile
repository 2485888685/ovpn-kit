#
# luci-app-ovpn-kit —— OpenVPN 自愈工具（LuCI 界面）
#
include $(TOPDIR)/rules.mk

LUCI_TITLE:=OpenVPN 自愈（诊断 / 修复 / 看门狗）
LUCI_DESCRIPTION:=图形化诊断并修复 OpenWrt 上 OpenVPN 客户端的常见故障，含 cron 看门狗自愈。
LUCI_DEPENDS:=+luci-base
LUCI_PKGARCH:=all

PKG_NAME:=luci-app-ovpn-kit
PKG_VERSION:=1.2.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT

include $(TOPDIR)/feeds/luci/luci.mk

# 引擎脚本随包安装，由 LuCI 页面通过 rpcd 调用
define Package/$(PKG_NAME)/install
	$(INSTALL_DIR) $(1)/usr/share/ovpn-kit
	$(INSTALL_BIN) ./root/usr/share/ovpn-kit/ovpn-kit.sh $(1)/usr/share/ovpn-kit/ovpn-kit.sh
endef

$(eval $(call BuildPackage,$(PKG_NAME)))
