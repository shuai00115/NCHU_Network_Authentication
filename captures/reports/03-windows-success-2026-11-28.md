# 认证失败.pcapng 分析报告

> **历史记录 · 2026-12-18 协议解释更正**：本文是重构前对抓包/测试的原始记录，保留数据与实验过程作为历史证据。文中“16 位固定 token”“固定 411”“补零 5 位 counter / 固定 43 字节”等协议解释已被 [docs/09-windows-client-analysis-and-refactor.md](../../docs/09-windows-client-analysis-and-refactor.md) 更正：hex 是原始账号本地部分逐字节 +4 的编码，411 是该样本账号的 byte_sum，counter 是 `%x` 不补零，长度随账号/身份/时间变化。本文中的旧模板和配置建议**不得再照做**；现行实现见仓库 README/package README。

> 分析对象：<code>认证失败.pcapng</code>（140 KB，484 包，17.174 秒）
> 抓包时间：**2026-11-28 20:21:34.040 → 20:21:51.214**（本地）
> 结论先说：**这份抓包里没有认证失败。CHAP-MD5 认证成功，链路正常建立、正常上网；断开是客户端自己发起的。**
> 脱敏说明：CHAP 原始字节、MAC 与终端 IP 已替换为占位符。

---

## 0. 一句话结论

这份 pcap 是一次**成功**的 PPPoE 登录：

- PPPoE Discovery 正常（PADI → PADO → PADR → PADS，Session ID 374）；
- LCP 正常，认证方式 CHAP-MD5（<code>Auth=0xc223 alg=5</code>）；
- CHAP Response 的 Name 格式与 counter 都正确，服务器回 **CHAP Success：<code>Welcome to use this device.</code>**；
- IPCP 分配 <code>10.31.x.x</code>、DNS <code>10.1.1.1</code>，IPv6CP 也通了；
- 抓包期间真实访问了外网（<code>www.msftconnecttest.com</code> 返回 200、Steam <code>/204</code> 返回 204、DNS 正常）；
- 20:21:46.597 客户端主动发 LCP TermReq，随后 PADT，**是客户端自己断开的**，不是服务器踢线，也没有 CHAP Failure。

因此：**"认证失败"既没有发生在这 17 秒里，也没有发生在 PPPoE/CHAP 这一层。** 这份文件能证明的是"账号 + 密码 + token + counter 公式都没问题"，失败点不在这里。

---

## 1. 抓包与客户端身份

| 项目 | 值 |
|---|---|
| 文件 | 认证失败.pcapng，1 个 section、1 个接口（Ethernet，linktype 1） |
| 包数 / 时长 | 484 / 17.174 s |
| 客户端 MAC | <code>[已脱敏]</code> |
| BRAS MAC | <code>[已脱敏]</code> |
| AC-Name | <code>BRAS-CR16010-F</code> |
| PPPoE Session ID | 374 (0x0176) |
| 本机地址 | IPv4 <code>10.31.x.x</code>，IPv6 <code>240e:670:d01:1200:xxxx:xxxx:xxxx:xxxx</code> |

**客户端是 Windows 自带的 PPPoE，不是路由器。** 依据：

- LCP Identification 里出现 <code>MSRASV5.20</code>、<code>MSRAS-0-<HOST></code>（帧 12–14），这是 Windows RAS 专有报文；
- 客户端 LCP Magic 固定为 <code>0x39b75436</code>，与 11-04 / 11-21 的 Windows 抓包完全一致；
- 源 MAC 与 <code>抓包01/02/03/04</code> 中 Windows 客户端完全相同（地址已脱敏）。

> 如果你本来想抓"路由器拨号失败"，那这份抓错了：这里只有 PC 的会话，路由器（OpenWrt）的 PPPoE 流量不在里面。

---

## 2. 完整时间线

| 绝对时间 | 相对 | 帧 | 方向 | 事件 |
|---|---:|---:|---|---|
| 20:21:34.040 | 0.000 | 1 | 其他设备 | 802.3/SNAP 发现帧（与认证无关） |
| 20:21:36.851 | 2.811 | 2 | C → 广播 | PADI（Service-Name 空，Host-Uniq 标准） |
| 20:21:36.855 | 2.815 | 3 | BRAS → C | PADO，AC-Name <code>BRAS-CR16010-F</code> |
| 20:21:36.855 | 2.815 | 4 | C → BRAS | PADR |
| 20:21:36.858 | 2.818 | 5 | BRAS → C | PADS，Session ID **374** |
| 20:21:36.858 | 2.818 | 6 | BRAS → C | LCP ConfReq：MRU 1492、<code>Auth=CHAP(0xc223)/MD5</code>、Magic |
| 20:21:36.863 | 2.823 | 7 | C → BRAS | LCP ConfReq：MRU 1480、Magic <code>0x39b75436</code>、ACFC、FCS、Connect-Time |
| 20:21:36.864 | 2.824 | 8 | BRAS → C | LCP ConfRej：拒绝 ACFC / FCS / Connect-Time |
| 20:21:36.917 | 2.877 | 9–11 | 双向 | 重新协商并 ACK：MRU 1480 / 1492、Magic |
| 20:21:36.918 | 2.878 | 12–14 | C → BRAS | LCP Ident：<code>MSRASV5.20</code>、<code>MSRAS-0-<HOST></code> |
| 20:21:36.918 | 2.878 | 15 | BRAS → C | **CHAP Challenge** id=1，16 字节，Name <code>BRAS-CR16010-F</code> |
| 20:21:36.919 | 2.879 | 16 | C → BRAS | **CHAP Response** id=1，Name 43 字节（见第 3 节） |
| 20:21:38.888 | 4.847 | 18 | C → BRAS | CHAP Response 重传（同一 id、同一 MD5） |
| 20:21:39.029 | 4.989 | 19 | BRAS → C | **CHAP Success** id=1：<code>Welcome to use this device.</code> |
| 20:21:39.029 | 4.989 | 20–32 | 双向 | IPCP：<code>10.31.0.1</code> / <code>10.31.x.x</code> / DNS <code>10.1.1.1</code> |
| 20:21:39.029 | 4.989 | 21–26 | 双向 | IPv6CP 协商成功（Interface-ID 交换） |
| 20:21:39.763 | 5.723 | 131 | C → 网外 | NCSI：<code>GET /connecttest.txt</code> |
| 20:21:40.150 | 6.110 | 156 | 网外 → C | **200 OK**，"Microsoft Connect Test" |
| 20:21:41.260 | 7.220 | 234 | 网外 → C | Steam <code>GET /204</code> → **204 No Content** |
| 20:21:46.597 | 12.556 | 425 | C → BRAS | **LCP TermReq** id=9（客户端主动断开） |
| 20:21:46.597 | 12.557 | 426 | BRAS → C | LCP TermAck |
| 20:21:46.665 | 12.625 | 440 | C → BRAS | PADT（客户端） |
| 20:21:47.073 | 13.033 | 452 | BRAS → C | PADT（BRAS） |
| 20:21:51.214 | 17.174 | 484 | — | 抓包结束（之后只有 APIPA 的 mDNS/SSDP 噪音，没有再拨号） |

---

## 3. 认证字段核对：全部正确

CHAP Response（帧 16，Name 43 字节）：

~~~text
└{S4}┘ └11feb─┘ └CRLF┘ └────── <TOKEN> ──────┘ └──── @stu.nchu.edu.cn ────┘
~~~

（原始 CHAP Response 的 16 字节 MD5 与 Name 的 token 字段已删除，结构校验不受影响。）

| 项目 | 本次抓包 | 期望 / 历史 | 结论 |
|---|---|---|---|
| Name 长度 | 43 | 43 | ✔ |
| 真实 CRLF | <code>0d 0a</code> | 必须是真 CRLF | ✔ |
| 前缀 | <code>{S4}</code> | <code>{S4}</code> | ✔ |
| counter | <code>11feb</code> = 73707 | 当日秒数 + 411 | ✔ 见下 |
| token | <code><TOKEN></code> | 与 01/04 相同 | ✔ |
| 后缀 | <code>@stu.nchu.edu.cn</code> | 同 | ✔ |
| CHAP 结果 | **Success**（code 0x03） | Success | ✔ |

counter 验算：CHAP Response 于 20:21:36.919 发出，当天秒数 = 20×3600 + 21×60 + 36 = **73296**，
73296 + 411 = **73707** = <code>0x11feb</code>。与 11-21 校准出来的 <code>(H*3600+M*60+S+411) & 0xFFFFF</code> 完全吻合。

服务器返回的是 **Success**（<code>c223 03 01 00 1f</code> + "Welcome to use this device."），文案与 <code>抓包01</code>、<code>抓包04</code> 成功时一字不差。

Response → Success 间隔约 **2.11 s**，中间客户端在 2 s 超时后重传了一次（帧 18，内容完全相同）。这是服务器侧处理慢 + 正常重传，不是失败信号；<code>抓包01</code> 里同样有 1.91 s 的处理延迟。

---

## 4. 认证通过后链路确实可用

不是"认证过了但没网"：

- **DNS 正常**：<code>10.1.1.1</code> 对 <code>www.baidu.com</code>、<code>api.steampowered.com</code>、<code>media.st.dl.eccdnx.com</code>、<code>www.msftconnecttest.com</code> 都返回了正常应答（rcode=0）；
- **HTTP 出网正常**：<code>GET /connecttest.txt</code> 得到 <code>HTTP/1.1 200 OK</code> + "Microsoft Connect Test"，服务器 Date 为 12:21:40 GMT，与本地 20:21:40 对齐；
- **TLS 正常**：ClientHello 里可见 <code>api.steampowered.com</code>、<code>media.st.dl.eccdnx.com</code>、<code>www.baidu.com</code> 的 SNI；
- **IPv6 双栈**：IPv6CP 协商出 Interface-ID（已脱敏），拿到全球地址 <code>240e:670:d01:1200:…</code>，有 DHCPv6/MLD 流量。

抓包里另外只有两类无关噪音，都不涉及认证：

1. <code>169.254.x.x</code> 发出的 mDNS/SSDP/WS-Discovery（PC 网卡上的 APIPA 地址，Windows 常规行为）；
2. <code>10.1.x.x</code> 对 IGMP（224.0.0.22）回的 2 个 ICMP <code>protocol unreachable</code>，以及几个 RST。

---

## 5. 会话是怎么结束的：客户端自己断的

- 帧 425（20:21:46.597）客户端发 <code>LCP TermReq id=9</code>，负载里带 <code>0x39b75436</code>（Windows RAS 的 Magic）+ 其余私有字节；
- 帧 426（同一毫秒）BRAS 回 <code>TermAck</code>；
- 帧 440 客户端发 <code>PADT</code>，帧 452 BRAS 回 <code>PADT</code>。

这是标准的**客户端主动下线**流程（<code>rasdial /disconnect</code>、手点"断开"、或测试脚本收尾）。服务器没有发 TermReq、没有发 CHAP Failure、也没有静默停发。

> 对比：<code>抓包01</code> 结尾也是客户端发 TermReq + PADT，属于同一模式。

---

## 6. 那"认证失败"到底可能是什么

按可能性排序：

1. **失败发生在路由器（OpenWrt）这一侧，这份抓包看不到。**
   路由器 pppd 的 CHAP 失败只出现在 WAN 口。结合本项目 11-21 的实测，失败码的含义是：
   - <code>E2531: User not found.</code> → 服务器不认这个 Name：counter 过期/路由器时间不对、CRLF 丢失、Name 被截断；
   - <code>E2901: … Failed to get password from LDAP</code> → Name 解析正常，但密码错；
   - rasdial / pppd 报 691 ← 上面两种；
   - 629/651 之类 → 链路/端口问题，不是账号问题。
   本次 PC 用同样的 token + 当前 counter 登录成功，说明**账号、密码、token、counter 公式都没有问题**，问题只可能在路由器侧的 Name 生成或时间同步。

2. **失败发生在抓包窗口之外。**
   这份文件只覆盖 20:21:34–20:21:51（17 秒）。之前的失败尝试、20:21:47 之后的重拨都不在里面。抓完只看到 PC 的一次成功会话。

3. **把"连上后掉线"记成了"认证失败"。**
   如果是"连上几秒就断"，这次是客户端在 12.556 s 主动断开（TermReq/PADT），不是认证失败，也不是被踢。

4. 抓错了网卡/客户端：见第 1 节，这是 Windows PC 的会话。

---

## 7. 要定位真正的失败，需要这些材料

1. **路由器 WAN 口同一时段的抓包**（pppd 启动前后 30 秒），过滤：<code>pppoed or chap</code>；
2. **pppd 日志**（CHAP Failure 原文、E2531/E2901、<code>pppd[xxxx]: CHAP authentication failed</code>）；
3. 拨号瞬间路由器上的 <code>date</code>，以及插件算出的 counter——两者必须满足 <code>(当日秒数+411)&0xFFFFF == counter</code>；
4. 用 Wireshark 在路由器抓包里核对 CHAP Response 的 Name 是否 **43 字节**、是否含 **真实的 0d 0a**（不是字面 <code>\r\n</code> 四个字符）。

Wireshark 快速定位本次抓包：<code>chap || pppoe</code>；关键帧 15–19（CHAP 全过程）、20–32（IPCP）、425–452（断开）。

---

## 附：与历史抓包对比

| 抓包 | 时间 | counter | token | CHAP 结果 |
|---|---|---:|---|---|
| 抓包01 | 2026-11-04 23:00:53 | <code>14540</code> | <code><TOKEN></code> | Success |
| 抓包04（新鲜） | 2026-11-21 20:32:45 | <code>12288</code> | <code><TOKEN></code> | Success |
| 抓包03（错密码） | — | <code>14c5d</code> | <code><TOKEN></code> | Failure：E2901 |
| **认证失败.pcapng** | **2026-11-28 20:21:36** | **<code>11feb</code>（=73296+411）** | <code><TOKEN></code> | **Success** |

token、Name 结构、counter 公式四项都与历史上的成功案例一致；本次抓包唯一"新"的地方是 counter 又随时间往前走了，且它仍然被服务器接受。
