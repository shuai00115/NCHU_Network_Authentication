# srun-core：Srun（NCHU）校园网认证的后端（wrapper 自愈 + 对时闸门 + 状态采集）
#
# 注意：本文件是「以后有 SDK 时打 ipk」用的；当前阶段直接放文件验证，
#       见 package/README.md 的部署章节。
include $(TOPDIR)/rules.mk

PKG_NAME:=srun-core
PKG_VERSION:=0.2.0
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
 Srun/NCHU 校园网 PPPoE 认证的后端：共享账号 codec、pppd wrapper、
 可确认迁移/回滚、开机自愈、对时闸门、拨号控制、状态采集与诊断。
 与 luci-app-srun 前端配套；不替换 PPPoE/CHAP 状态机。
endef

define Package/srun-core/conffiles
/etc/config/srun
endef

define Package/srun-core/install
	$(INSTALL_DIR) $(1)/
	$(CP) ./files/* $(1)/
endef

# 当前离线发行以 package/build-ipk.js 为准（它会从 router/ 引入 wrapper 与 collect-diag）。
# files/ 已含 codec.sh、migrate.sh 和当前 init.d/srun。

$(eval $(call BuildPackage,srun-core))
