# Srun 账号编码概要

插件复用 OpenWrt 的 PPPoE 和 CHAP-MD5 流程。拨号包装脚本调用[共享编码器](../../package/srun-core/files/usr/libexec/srun/codec.sh)生成本次使用的认证名称，再把参数交给系统拨号程序。

1. 读取原始账号的本地部分，根据身份选择 realm。
2. 计算账号的字节和，加上路由器本地时间当天已经过的秒数，得到十六进制 counter。它不补零。
3. 将账号各字节加 4 后编码为两位小写十六进制，按协议拼接前缀、counter、真实 CRLF、编码值和 realm。

因此账号变化会改变字节和，时间变化也可能改变名称长度。旧报告中的常数不适合作为其他账号的配置。请使用[合成向量](../../package/srun-core/test/test-codec.sh)验证，勿公开真实认证名称。

进一步阅读[Windows 客户端分析](windows-client.md)第 2 节和[项目架构](../development/architecture.md)。
