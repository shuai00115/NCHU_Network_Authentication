# 抓包与分析（captures）

这个目录集中存放所有 pcapng 和分析报告，避免污染项目根目录。

> 所有 pcapng 都可能含 token、CHAP 信息或账号相关信息；不要公开上传。

---

## 1. 目录结构

~~~text
captures/
├── README.md
├── pcaps/
│   ├── 01-original-2026-11-04.pcapng
│   ├── 02-second-success-2026-11-04.pcapng
│   ├── 03-wrong-then-correct-2026-11-04.pcapng
│   ├── 04-fresh-2026-11-21.pcapng
│   ├── 05-windows-success-2026-11-28.pcapng
│   └── windows/
│       ├── 01-exact-stale-2026-11-21.pcapng
│       ├── 02-timeofday-success-2026-11-21.pcapng
│       └── 03-fixed-fail-2026-11-21.pcapng
├── reports/
│   ├── 01-initial-protocol-analysis.md
│   ├── 02-windows-validation.md
│   ├── 03-windows-success-2026-11-28.md
│   └── 04-windows-test-results.md
└── notes/
    └── windows-test-log.txt
~~~

---

## 2. 抓包文件对应关系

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

注意：

- <code>05-windows-success-2026-11-28.pcapng</code> 原来叫“认证失败.pcapng”，但分析结果是 **CHAP 成功**；
- 这是 Windows PC 的会话，不是路由器失败；
- 失败点在别处，不在 PPPoE/CHAP 层。

---

## 3. 关键分析结论

1. 链路是标准 PPPoE；
2. 认证是标准 CHAP-MD5；
3. CHAP Name 是 43 字节，含真实 CRLF；
4. 用户名格式：

~~~text
{S4}<counter:05x>\r\n<STATIC_TOKEN>@stu.nchu.edu.cn
~~~

5. counter 公式：

~~~text
counter = (本地 H*3600 + M*60 + S + 411) & 0xFFFFF
~~~

6. token 在多次抓包中固定；
7. 服务器会校验 counter：
   - 旧值/固定 00000 → E2531: User not found；
   - 当前时间 → Success；
8. 没有 VLAN、802.1X、Portal 或私有 PPP 协议。

---

## 4. 报告入口

- [01 初始协议分析](reports/01-initial-protocol-analysis.md)
- [02 Windows 验证与 counter 分析](reports/02-windows-validation.md)
- [03 Windows 11-28 成功包分析](reports/03-windows-success-2026-11-28.md)
- [04 Windows 测试结果汇总](reports/04-windows-test-results.md)

---

## 5. Wireshark 快速过滤

~~~text
pppoed || pppoes
ppp.protocol == 0xc021
ppp.protocol == 0xc223
ppp.protocol == 0x8021
ppp.protocol == 0x8057
eapol
vlan
~~~

CHAP Name 可能是两行，第二行是 token@realm；中间是真实 CRLF，不是显示换行。

---

## 6. 安全

- pcap 里含 token/CHAP 信息；
- 不要上传到公开仓库、论坛或聊天；
- 分享前先脱敏；
- 测试账号/密码不要写进抓包说明。
