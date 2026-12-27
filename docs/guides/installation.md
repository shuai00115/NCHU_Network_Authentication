# 安装和升级

本文适用于使用 opkg 的 OpenWrt，项目验证环境为 Redmi AX3000、OpenWrt 21.02.7。安装前请在 LuCI 备份路由器配置，妥善保管含账号信息的备份。旧版官网仍指向 `192.168.1.53` 时，先看[旧规则清理](dns-migration.md)。

## 安装两个包

准备同一版本的核心包和 LuCI 包。若本地没有 IPK，先按[构建指南](../development/build.md)生成。可在 LuCI 的软件包管理页面依次上传核心包和界面包，或在项目根目录执行以下 PowerShell 命令。请替换实际路由器地址。

```powershell
scp -O package/dist/srun-core_0.2.1-2_all.ipk package/dist/luci-app-srun_0.2.1-2_all.ipk root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'opkg install /tmp/srun-core_0.2.1-2_all.ipk /tmp/luci-app-srun_0.2.1-2_all.ipk'
```

## 安装后检查

刷新 LuCI，打开「服务 → Srun 校园网认证」。全新安装默认关闭，请继续[首次配置](configuration.md)。从 0.2.0 升级会保留已有的启用状态和账号，安装过程不会主动重拨。

若状态显示 `legacy_pending`，说明仍在使用更早的账号格式。请按[旧配置迁移说明](../../package/README.md)第 5 节先检查再确认。该操作与官网 DNS 清理相互独立。
