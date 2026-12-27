# 历史归档（archive）

本目录保存已经退出的历史方案、旧脚本和旧说明，仅用于回顾与溯源。

- **不是当前插件**：这里的脚本、UCI 示例、init 文件和中继配置不会被 `package/build-ipk.js` 或 OpenWrt Makefile 打包，也不随插件安装。
- **普通用户无需执行**：安装、配置、升级与排错请从[项目入口](../README.md)、[package/ 正式源码](../package/README.md)和[安装指南](../docs/guides/installation.md)开始。当前插件入口是 `package/`。
- **旧 IPv6 中继已停用**：[v6relay](v6relay/README.md) 仅作历史资料；官网已验证可用 IPv4 直连，不要重新部署中继或 socat 转发。
- **历史命令可能不适用**：归档说明中的路径、包名、系统命令或网络参数可能已过时，部分脚本包含 `killall socat` 等会中断现网的操作，**不要直接在当前 OpenWrt 系统上运行**。

## 内容索引

| 目录 | 内容 | 状态 |
| --- | --- | --- |
| [manual-test/](manual-test/README.md) | 手工 PPPoE 验证脚本与说明 | 历史验证资料 |
| [route-a/](route-a/README.md) | 旧 Route A 安装器、旧 init 与 wrapper 说明（现行 wrapper 源码在 `package/srun-core/files/usr/share/srun/`） | 已归档，安装器停用 |
| [v6relay/](v6relay/README.md) | 旧 IPv6-only 站点 IPv4 代理工具与示例 | 已停用 |

历史文档与当前实现说明见 [docs/history/](../docs/history/README.md) 和 [docs/research/](../docs/research/)。
