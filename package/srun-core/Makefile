# srun-core：Srun（NCHU）校园网认证的后端（wrapper 自愈 + 对时闸门 + 状态采集）
#
# 注意：本文件是「以后有 SDK 时打 ipk」用的；当前阶段直接放文件验证，
#       见 package/README.md 的部署章节。
include $(TOPDIR)/rules.mk

PKG_NAME:=srun-core
PKG_VERSION:=0.2.1
PKG_RELEASE:=2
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
	$(INSTALL_DIR) $(1)/etc/config $(1)/etc/init.d $(1)/etc/uci-defaults
	$(INSTALL_CONF) ./files/etc/config/srun $(1)/etc/config/srun
	$(INSTALL_BIN) ./files/etc/init.d/srun $(1)/etc/init.d/srun
	$(INSTALL_BIN) ./files/etc/uci-defaults/90_srun $(1)/etc/uci-defaults/90_srun
	$(INSTALL_DIR) $(1)/usr/libexec/srun $(1)/usr/share/srun
	$(INSTALL_BIN) ./files/usr/libexec/srun/*.sh $(1)/usr/libexec/srun/
	$(INSTALL_BIN) ./files/usr/share/srun/pppd-wrapper.sh ./files/usr/share/srun/collect-diag.sh $(1)/usr/share/srun/
endef

# 与离线打包器共用 files/，使用安装宏指定权限，避免依赖 Git 检出时的执行位。

$(eval $(call BuildPackage,srun-core))
