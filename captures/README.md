# 抓包与分析（captures）

这个目录用于保存脱敏的抓包分析记录。原始 pcap/notes 已被 .gitignore 忽略，不能上传或提交；其中可能含账号、token 或 CHAP 信息。

> **2026-12-18 协议模型更正**：本目录的 01–04 报告是历史记录，写于逆向确认 Srun 账号编码器之前。它们把 16 位十六进制、固定 411 和 43 字节归为“固定的 token/协议常量/固定长度”；这些结论已被 [docs/09-windows-client-analysis-and-refactor.md](../docs/09-windows-client-analysis-and-refactor.md) 更正。旧抓包本身仍然有效，用于还原时间线；不要再照旧报告配置 token/offset。

## 1. 文件对应

| 文件 | 时间 | 内容 | 结果 |
|---|---|---|---|
| 01-original | 2026-11-04 | 最早完整流程 | Success |
| 02-second-success | 2026-11-04 | 第二次成功 | Success |
| 03-wrong-then-correct | 2026-11-04 | 先错密码、后正确 | Failure → Success |
| 04-fresh | 2026-11-21 | 17 天后新鲜成功 | Success |
| 05-windows-success | 2026-11-28 | Windows PC 成功 | Success |
| windows/01-exact-stale | 2026-11-21 | Windows exact 旧 counter | E2531 |
| windows/02-timeofday-success | 2026-11-21 | Windows 当前 counter | Success |
| windows/03-fixed-fail | 2026-11-21 | Windows 固定 00000 | E2531 |

注意：`05-windows-success-2026-11-28.pcapng` 原来叫“认证失败.pcapng”，但实际是 **CHAP 成功** 的 Windows 会话，不是路由器失败。

## 2. 现行协议结论（来自 docs/09，不再由旧 pcap 单独推导）

1. 标准 PPPoE + 标准 CHAP-MD5；不重写协议栈。
2. CHAP Name 由账号本地部分、身份 realm 和本地秒数动态派生：
   - `byte_sum = sum(account bytes)`
   - `encoded = 每个字节 +4 后的小写 hex`
   - `counter = printf("%x", 本地当天秒数 + byte_sum)`，不补零、不掩码
   - `Name = "{S4}" + counter + 真实CRLF + encoded + "@" + realm`
3. “16 位 hex”只是分析样本 8 位数字账号的编码结果，长度随账号、身份而变；“411”是该合成样本的 byte_sum，不是常量。
4. 旧抓包全部来自晚间且同一个账号，所以当时看似“token 固定、counter 五位、总长 43”。42/41 字节等早晨边界见 docs/09 §2.5 与 §4.3。
5. 旧现场只能用 `/usr/libexec/srun/migrate.sh --check/--confirm/--rollback` 显式迁移；未确认前旧 wrapper 原样保留。

## 3. 历史报告入口（注意顶部更正横幅）

- [01 初始协议分析](reports/01-initial-protocol-analysis.md)：当时尚未找到编码器，记录观察和猜想。
- [02 Windows 验证与 counter 分析](reports/02-windows-validation.md)：主要误判来源；仍保留数据测量。
- [03 Windows 11-28 成功包分析](reports/03-windows-success-2026-11-28.md)
- [04 Windows 测试结果汇总](reports/04-windows-test-results.md)

## 4. Wireshark 快速过滤

```text
pppoed || pppoes
ppp.protocol == 0xc021
ppp.protocol == 0xc223
ppp.protocol == 0x8021
ppp.protocol == 0x8057
eapol
vlan
```

CHAP Name 中可能有真实 CRLF；用 docs/09 的算法核对，不要从历史报告复制“模板”。

## 5. 安全

- pcap 里含账号、token/encoded 或 CHAP 原始信息；
- 不要上传到公开仓库、论坛或聊天；分享前先脱敏；
- 测试账号/密码不要写进抓包说明；新测试只用合成账号。
