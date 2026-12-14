# srun-core：Srun（NCHU）校园网认证的后端（wrapper 自愈 + 对时闸门 + 状态采集）
#
# 注意：本文件是「以后有 SDK 时打 ipk」用的；当前阶段直接放文件验证，
#       见 package/README.md 的部署章节。
include $(TOPDIR)/rules.mk

PKG_NAME:=srun-core
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-2.0
PKG_MAINTAINER:=NCHU Network Authentication contributors

include $(INCLUDE_DIR)/package.mk

define Package/srun-core
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Srun (NCHU) campus network PPPoE authentication core
  DEPENDS:=+ppp +ppp-mod-pppoe
  PKGARCH:=all
endef

define Package/srun-core/description
 Srun/NCHU 校园网 PPPoE 认证的后端：pppd wrapper、开机自愈、对时闸门、
 拨号控制、状态采集（JSON）与诊断。与 luci-app-srun 前端配套。
 不替换认证逻辑，只把已经在生产验证过的 shell 方案包化。
endef

define Package/srun-core/conffiles
/etc/config/srun
endef

define Package/srun-core/install
	$(INSTALL_DIR) $(1)/
	$(CP) ./files/* $(1)/
endef

# 打 ipk 前需要把这些现有资产复制进 files/（避免仓库里存两份而漂移）：
#   cp ../../../router/route-a/pppd-wrapper.sh   files/usr/share/srun/pppd-wrapper.sh
#   cp ../../../router/diagnostics/collect-diag.sh files/usr/share/srun/collect-diag.sh
#   cp ../../../router/route-a/srun.init          files/etc/init.d/srun

$(eval $(call BuildPackage,srun-core))
