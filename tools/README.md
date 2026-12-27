# 工具导航

Windows 用户请保留整个工具子目录，启动器会从同一目录加载配套脚本。先用第一项检查电脑侧的连接。官网访问正常且没有旧规则时，可以跳过迁移。

| 任务 | Windows 入口 | 对路由器的影响 |
| --- | --- | --- |
| 对比宿舍网络和手机热点 | [Check-NCHU.cmd](diagnostics/Check-NCHU.cmd) | 只测试 DNS 与 HTTPS，无需 SSH |
| 检查 DNS 重绑定保护 | [Check-DNS-Rebind.cmd](diagnostics/Check-DNS-Rebind.cmd) | 通过 SSH 启动临时测试进程，保留系统 DNS 配置 |
| 临时绕过旧官网中继 | [Check-Relay-Trial.cmd](migration/Check-Relay-Trial.cmd) | 短暂重载 DNS，默认测试结束后尝试恢复 |
| 永久移除已验证的旧覆盖 | [Remove-Old-Relay.cmd](migration/Remove-Old-Relay.cmd) | 先验证并备份，再写入 DHCP 配置，仅在限时测试通过后使用 |

## 使用前

- [诊断说明](diagnostics/README.md)解释宿舍与热点结果、DNS 对照组以及常见误判。
- [中继测试说明](migration/README.md)给出恢复方法。永久清理前请阅读[升级指南](../docs/guides/dns-migration.md)。SSH 启动器默认连接自己的 `root@192.168.1.1`，不符合现场时请勿直接确认。
- [Windows PPPoE 历史验证](windows-validation/README.md)仅供协议研究。插件内的[路由器诊断采集说明](diagnostics/router-collection.md)介绍正式 `collect-diag.sh`（随 srun-core 安装在 `/usr/share/srun/collect-diag.sh`）。

## 本地报告

新版官网检测报告写入 `diagnostics/reports/`。其他启动器把 `.log` 写到各自所在目录。旧报告仍在 `windows-validation/reports/` 或 `router/diagnostics/`（后者由 Git 忽略）。新旧报告均由 Git 忽略，分享前请检查个人信息和内网地址。
