# 手动 PPPoE 一次性验证（重构后，已归档）

> **归档历史方案**：本目录的手动脚本和说明仅作历史验证资料，不是现行插件组件，也不在正式 IPK 中。正式 wrapper 已迁至 [package/srun-core/files/usr/share/srun/pppd-wrapper.sh](../../package/srun-core/files/usr/share/srun/pppd-wrapper.sh)。普通用户不要执行本目录脚本。
>
> 2026-12-18：原来的 token/offset/manual Name 教程已被更正；手动脚本也改为调用共享 `/usr/libexec/srun/codec.sh`。不要再用旧文档中的 16 位 token、411、%05x、43 字节步骤。

**警告**：手动脚本会 `ifdown wan/wan6`、停 pppd、临时拨号再尝试恢复；会中断现网。只在用户明确同意、LAN/串口登录可控时使用，不要在没有备份或远程网络登录的会话里运行。本轮交付没有执行它。

## 前置

1. 已通过 srun-core 的 UCI 配置了 account/identity，并 `apply.sh` 生成运行期文件：
   - `/etc/srun.account`（0600）
   - `/etc/srun.realm`
   - `/etc/srun.identity`
2. 当前不是旧 `legacy_pending` 未确认现场；迁移需先显式确认。
3. 路由器时间已通过 NTP 校准；无 RTC 时先等时间闸门。
4. pppd 2.4.8、rp-pppoe 插件、`/usr/libexec/srun/codec.sh` 在位。

## 用法

在路由器上经 LAN/串口：
```sh
sh /tmp/manual-pppoe-test.sh
```

脚本只调 codec；它显示当前采样时间、counter 和动态 Name 长度（不要求 43），不会打印完整 Name/账号。之后它会询问密码并中断 WAN 做一次前台 pppd 尝试。环境覆盖仅用于测试/排障：`SRUN_CODEC`、`ACCOUNT_FILE`、`REALM_FILE`、`WAN_DEV`、`PPPD`、`PLUGIN`。不要修改脚本去复制旧公式。

## 相关

- 现行 wrapper 与迁移说明：[package/README.md](../../package/README.md)；归档的 Route A 说明：[../route-a/README.md](../route-a/README.md)
- 协议依据：[Windows 客户端分析](../../docs/research/windows-client.md)
- 正式状态检查（不中断 WAN）：`/usr/libexec/srun/status.sh --text`
