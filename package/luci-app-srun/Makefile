# luci-app-srun：LuCI 前端（阶段 1）
#
# 依赖 luci feed（luci.mk）。没有 SDK 时不要用这个 Makefile，
# 直接把 htdocs/ 与 root/ 两棵树拷到路由器即可（见 package/README.md）。
include $(TOPDIR)/rules.mk

PKG_VERSION:=0.2.1
PKG_RELEASE:=2

LUCI_TITLE:=LuCI app for Srun (NCHU) campus network authentication
LUCI_DESCRIPTION:=状态 / 配置 / 诊断三个页面，后端调用 /usr/libexec/srun/*.sh
LUCI_DEPENDS:=+luci-base +srun-core
LUCI_PKGARCH:=all

include $(TOPDIR)/feeds/luci/luci.mk

$(eval $(call BuildPackage,luci-app-srun))
