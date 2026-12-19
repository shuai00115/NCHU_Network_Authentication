# 抓包01.pcapng 分析报告

> **历史记录 · 2026-12-18 协议解释更正**：本文是重构前对抓包/测试的原始记录，保留数据与实验过程作为历史证据。文中“16 位固定 token”“固定 411”“补零 5 位 counter / 固定 43 字节”等协议解释已被 [docs/09-windows-client-analysis-and-refactor.md](../../docs/09-windows-client-analysis-and-refactor.md) 更正：hex 是原始账号本地部分逐字节 +4 的编码，411 是该样本账号的 byte_sum，counter 是 `%x` 不补零，长度随账号/身份/时间变化。本文中的旧模板和配置建议**不得再照做**；现行实现见仓库 README/package README。

> 分析对象：<code>抓包01.pcapng</code>（Windows 端一次完整有线认证）  
> 后续更新：抓包02/03 已确认 16 位 token 固定、5 位 counter 随时间变化，详见 [02-windows-validation.md](02-windows-validation.md)。
> 分析结论：**标准 PPPoE + CHAP-MD5 + IPCP/IPv6CP，没有发现 VLAN、802.1X、Portal 或私有 PPP 协议；唯一非标准点是 CHAP 用户名格式。** 这比预想的好：不需要自己写 PPPoE 协议栈，最多需要一个很小的 pppd 插件来处理用户名。

---

## 1. 结论摘要

1. **链路是标准 PPPoE**：PADI → PADO → PADR → PADS，随后 LCP、CHAP、IPCP、IPv6CP，最后 LCP TermReq/PADT 正常断开。
2. **认证是标准 CHAP-MD5**（LCP 中 <code>Auth=CHAP/alg=0x05</code>），不是私有 CHAP，也不是 PAP。
3. **地址由 IPCP 下发**：客户端 IPv4 为 <code>10.31.x.x</code>，BRAS 为 <code>10.31.0.1</code>，DNS 为 <code>10.1.1.1</code>；同时协商了 IPv6CP，后续有 IPv6 流量。
4. **PPPoE 认证只使用标准协议**：未发现 VLAN 标签、EAPOL/802.1X、HTTP Portal，也没有用于认证的自定义 EtherType 或私有 PPP 协议号。Windows 网卡有可能剥离 VLAN 标签，最终以路由器 WAN 口实测为准。
5. **唯一异常**：CHAP Response 的 Name 不是普通用户名，而是：
   <code>{S4}&lt;5位数字&gt;\r\n&lt;16位十六进制&gt;@stu.nchu.edu.cn</code>
   这与之前公开项目里的 <code>{SRUN2}</code> + 每个字符 +4 完全不同。**旧算法不能直接套用。**
6. 服务器随后返回 CHAP Success，说明这个 Name 至少没有导致认证失败；但服务器是完整解析它，还是只取了其中一部分，仍需验证。需要更多抓包来判断 5 位数字和 16 位十六进制串各自代表什么、是否每次登录都变化。

---

## 2. 抓包概况

| 项目 | 值 |
|---|---|
| 抓包时长 | 36.77 秒 |
| 总包数 | 685 |
| PPPoE 会话持续时间 | 约 4.706s 到 29.228s，约 24.5 秒 |
| 抓包点 | Windows 物理以太网卡（客户端侧） |
| 客户端 MAC | 已脱敏（见抓包） |
| BRAS MAC | 已脱敏（见抓包） |
| PPPoE AC-Name | <code>BRAS-CR16010-F</code> |
| PPPoE Session ID | 32223（0x7ddf） |
| Service-Name | 空 |
| VLAN | 未发现 |
| 802.1X/EAPOL | 未发现 |
| Portal/HTTP 重定向 | 未发现 |

抓包中还混有 LLDP、802.3 LLC、局域网 IPv4 广播/组播等无关流量；下面只分析 PPPoE 相关帧。

---

## 3. 认证时间线

| 相对时间 | 帧号 | 方向 | 事件 |
|---:|---:|---|---|
| 4.702s | 7 | Client → Broadcast | PADI，Service-Name 为空，Host-Uniq 标准 |
| 4.703s | 8 | BRAS → Client | PADO，AC-Name <code>BRAS-CR16010-F</code> |
| 4.703s | 9 | Client → BRAS | PADR |
| 4.706s | 10 | BRAS → Client | PADS，分配 Session ID 32223 |
| 4.707s | 11 | BRAS → Client | LCP ConfReq：MRU 1492，Auth=CHAP-MD5，Magic |
| 4.711s | 12 | Client → BRAS | LCP ConfReq：MRU 1480，Magic，ACFC，option 8/13 |
| 4.712s | 13 | BRAS → Client | LCP ConfRej，拒绝 option 8/13 |
| 4.759s | 14–16 | 双向 | LCP 重新协商并 ACK：MRU 1480/Magic |
| 4.760s | 17–19 | Client → BRAS | Windows RAS 的 LCP Identification：<code>MSRASV5.20</code>、<code>MSRAS-0-&lt;hostname&gt;</code>、16 字节二进制 |
| 4.760s | 20 | BRAS → Client | CHAP Challenge id=1，16 字节挑战值，Name=<code>BRAS-CR16010-F</code> |
| 4.760s | 21 | Client → BRAS | CHAP Response id=1，16 字节 MD5 响应，Name=<code>{S4}...</code> |
| 6.674s | 24 | BRAS → Client | CHAP Success id=1，消息 <code>Welcome to use this device.</code> |
| 6.674s | 25–31 | 双向 | IPCP + IPv6CP 开始协商 |
| 6.684s | 34–37 | 双向 | IPCP 下发 IPv4 <code>10.31.x.x</code>、DNS <code>10.1.1.1</code>，客户端 ACK |
| 6.685s 起 | 38+ | 双向 | IPv4/IPv6 数据开始（DNS、MLD、DHCPv6、SSDP 等） |
| 29.193s | 644–645 | 双向 | Client 发 LCP TermReq，BRAS 回 TermAck |
| 29.228s | 651 | Client → BRAS | PADT，主动结束会话 |
| 29.645s | 664 | BRAS → Client | PADT |

从 PADI 到 IPCP 完成约 **1.98 秒**；其中 CHAP Response 到 Success 约 **1.91 秒**，像是服务器侧做了一次设备/账号处理，但仅凭时间不能确定。

---

## 4. 协议细节

### 4.1 PPPoE Discovery

- PADI/PADO/PADR/PADS/PADT 均为标准 RFC 2516 流程。
- Service-Name 为空；AC-Name 为 <code>BRAS-CR16010-F</code>。
- 未发现 Vendor-Specific 标签；Host-Uniq 是标准随机值。
- 这说明 OpenWrt 的 <code>rp-pppoe.so</code> 可以正常发现 BRAS，不需要自定义 Discovery。

### 4.2 LCP

- BRAS 请求：MRU **1492**，Auth **CHAP/MD5**（算法 0x05），Magic Number。
- Windows 请求：MRU **1480**，Magic Number，ACFC，option 8（FCS Alternatives），option 13。
- BRAS 拒绝 option 8/13；客户端 MRU 1480 被服务器 ACK，服务器 MRU 1492 也被客户端 ACK；未启用 ACFC/PFC。
- 结论：标准 LCP；<code>pppd</code> 默认支持 CHAP-MD5。MRU 1492 应该也能用，必要时可设 1480。

### 4.3 CHAP

- 标准 CHAP-MD5：Challenge 16 字节，Response 16 字节。
- 服务器 Name：<code>BRAS-CR16010-F</code>。
- 客户端 Name（关键）：
  <code>{S4}&lt;5位数字&gt;\r\n&lt;16位十六进制&gt;@stu.nchu.edu.cn</code>
- 该 Name 长度为 **43 字节**，其中包含真实的 CRLF（<code>0d 0a</code>），不是 Wireshark 显示换行。
- 服务器返回 Success，说明这个 Name 至少没有导致失败；它可能被完整解析，也可能只取了其中一部分，需要进一步验证。
- 旧公开项目的 <code>{SRUN2}+4</code> 规则与这里不匹配：前缀不同，且本地部分包含 CRLF 和额外十六进制串。

### 4.4 IPCP / IPv6CP

- BRAS 的 IPCP ConfReq：IP <code>10.31.0.1</code>。
- 客户端初始请求 0.0.0.0 + DNS 0.0.0.0；BRAS NAK 为：
  - 客户端 IP：<code>10.31.x.x</code>
  - DNS：<code>10.1.1.1</code>
- 客户端接受后 BRAS ACK。
- BRAS 拒绝 NBNS（option 130/132），客户端不再请求。
- IPv6CP 正常协商：双方交换 Interface Identifier，随后出现 IPv6 的 MLD/DHCPv6 等流量，链路是双栈的。

### 4.5 数据与断开

- IPv4 数据：DNS 到 <code>10.1.1.1</code>、SSDP、ICMP 等。
- IPv6 数据：MLD、DHCPv6、SSDP 等，说明 IPv6 已实际工作。
- 29.193s 客户端发 LCP TermReq，BRAS TermAck；随后客户端发 PADT，BRAS 也发 PADT。**这是客户端主动断开，不是服务器踢线**（如果你当时没有主动断开，需要说明）。
- 24.5 秒的会话中没有看到 LCP Echo/私有心跳；需要更长的空闲抓包才能确认保活机制。

---

## 5. 关键发现：CHAP Name 不是普通用户名

抓包中 Frame 21 的 CHAP Name 结构如下（真实值不在此展开）：

~~~text
{S4}<5位数字>\r\n<16位十六进制>@stu.nchu.edu.cn
~~~

它可能是以下几种情况之一：

1. **5 位数字是账号/宽带账号**，16 位十六进制是设备/会话令牌；
2. **5 位数字是客户端生成的会话号**，真正的账号编码在十六进制串里；
3. **十六进制串是密码相关哈希/挑战令牌**；
4. **这是 Srun 4（S4）客户端的特殊“用户名 + 附加信息”格式**，服务器按多行解析。

仅凭这一份抓包无法区分。需要对比：

- 同一账号第二次登录时，5 位数字和 16 位十六进制是否变化；
- 输错密码时，它们是否变化；
- 换一个账号时，它们是否变化；
- 客户端电话簿（<code>rasphone.pbk</code>）里保存的 UserName 是什么格式。

### 5.1 对 OpenWrt 的影响

- **好消息**：底层是标准 PPPoE + CHAP-MD5，不需要写完整协议栈。
- **坏消息**：如果服务器要求 CHAP Name 必须原样包含 CRLF 和令牌，普通 UCI 的 <code>username</code> 可能无法正确携带；需要在 pppd 层设置 <code>our_name</code>，或者写一个很小的 C pppd 插件。
- 如果服务器只取 CRLF 前的部分，或者令牌可以固定，那么只需把 Name 写进配置，甚至不需要插件。
- 需要先确认 Name 的哪些部分会变化，再决定是“配置”还是“插件”。

### 5.2 Windows 专有 LCP Identification

Windows 在 CHAP 前发了 3 个 LCP Identification：

- <code>MSRASV5.20</code>
- <code>MSRAS-0-&lt;hostname&gt;</code>
- 一个 16 字节二进制值

这是 Windows RAS 的行为，标准 <code>pppd</code> 不会发送。服务器没有明确回应，认证仍然成功，所以**大概率不是必需**；但它可能是设备指纹的一部分。如果标准 pppd 用正确 Name 仍然失败，这是首要怀疑点，可以用插件补发。

### 5.3 设备绑定/共享限制风险

- CHAP Name 含额外令牌，LCP Identification 含主机名/二进制值，Success 消息是 <code>Welcome to use this device.</code>。
- 这些现象**不能证明**服务器绑定了设备，但提示可能存在设备/终端识别。
- 如果学校限制路由器/共享，不要试图伪造令牌或绕过检测；先确认学校政策。若只是 MAC 绑定，可在允许范围内做 MAC 克隆测试。

---

## 6. 下一步需要你提供什么

### P0：先给这几项，才能决定实现路线

1. **客户端电话簿里的 UserName**
   - 路径通常是：
     - <code>%APPDATA%\Microsoft\Network\Connections\Pbk\rasphone.pbk</code>
     - 或 <code>C:\ProgramData\Microsoft\Network\Connections\Pbk\rasphone.pbk</code>
   - 找到“宽带连接”段落里的 <code>UserName=</code>，把**结构**发我（账号可打码，保留 <code>{S4}</code>、换行、十六进制串、<code>@</code> 后缀的形态）。
   - 不要发 <code>Password=</code> 或任何密码字段。

2. **同一账号第二次成功登录的抓包**
   - 重点看 Frame 21 的 CHAP Name：5 位数字和 16 位十六进制是否变化。
   - 这能判断它们是账号、设备令牌还是每次随机会话号。

3. **一次错误密码的抓包**
   - 看服务器是否回 CHAP Failure，以及 Name 是否变化。
   - 这能判断十六进制串是否与密码相关。

4. **回答两个问题**
   - 这个 5 位数字是不是你的账号/学号的一部分？你的宽带账号大概是什么格式（几位数字/字母）？
   - 29.193s 的断开是你主动点的，还是客户端自己断的？

5. **Windows 自带 PPPoE 的测试结果**
   - 用抓包里那个**完整 Name**（保留 CRLF 和十六进制）测试一次，记录成功/错误码。
   - 不要连续试很多变体，避免账号被锁；一次不成功就先停。

### P1：确定路线后再给

6. **另一个账号的成功抓包**（同学/室友，需本人同意）
   - 对比 5 位数字和十六进制串，判断哪些字段跟账号走、哪些跟设备/会话走。

7. **OpenWrt 标准 pppd 的 debug 日志**
   - 路由器型号、OpenWrt 版本、<code>pppd</code>/<code>ppp-mod-pppoe</code> 版本。
   - <code>uci show network</code>、<code>logread</code>、<code>pppd</code> debug 输出。
   - 如果 pppd 不支持把 CRLF 放进 username，日志会显示实际发送的 CHAP Name，便于对比。

8. **空闲 15–30 分钟的抓包**
   - 当前会话只有 24.5 秒，没有看到 LCP Echo/私有心跳。
   - 需要确认认证后是否有周期性保活、是否会被服务器踢下线。

9. **客户端信息**
   - 客户端名称/版本、是否官方客户端、安装包或日志。
   - 如果是第三方客户端，请说明；其用户名构造逻辑可能不同。

### P2：合规与实施信息

10. 学校是否允许在路由器上使用/共享校园网；若不允许，方案应停止。
11. 路由器型号/架构/闪存/内存/WAN 口/VLAN 情况。
12. 是否接受“标准 pppd + 小插件”的方案，还是必须做成完整 LuCI 插件。

---

## 7. 建议的验证顺序

### 第一步：确认 Name 是否可固定

在同一账号、同一密码下连续登录两次，比较 CHAP Name：

- **两次完全一样**：Name 是静态的，可以直接复制；路由器只需原样发送。
- **5 位数字一样，十六进制变**：十六进制是会话/时间令牌，需要找生成规则。
- **两者都变**：可能是动态令牌，需要客户端算法或插件。
- **输错密码时十六进制也变**：可能与密码相关，不能只复制。

### 第二步：Windows 自带 PPPoE 测试

用完整 Name 测试一次（PowerShell 示例，密码在本地输入，不要发给我）：

~~~powershell
$name = "{S4}<5位数字>" + [char]13 + [char]10 + "<16位十六进制>@stu.nchu.edu.cn"
$pass = Read-Host "密码" -AsSecureString
$plain = [Net.NetworkCredential]::new('', $pass).Password
rasdial "宽带连接" $name $plain
~~~

如果成功，说明服务器接受静态 Name；如果返回 <code>691</code>，说明 Name/密码不匹配，需要继续分析令牌。

### 第三步：OpenWrt 标准 pppd

先用完整 Name 配置一个测试接口，开 <code>debug</code>：

~~~sh
uci set network.srun_test=interface
uci set network.srun_test.proto='pppoe'
uci set network.srun_test.device='wan'
uci set network.srun_test.username='完整 Name（含 CRLF）'
uci set network.srun_test.password='密码'
uci set network.srun_test.ipv6='auto'
uci set network.srun_test.peerdns='1'
uci set network.srun_test.mtu='1492'
uci set network.srun_test.pppd_options='debug'
uci commit network
ifup srun_test
logread -f
~~~

如果 UCI 无法保存 CRLF，或者 pppd 发送的 Name 被截断，就需要：

- 用 pppd 的 <code>user</code> 配置文件方式测试；或
- 写一个很小的 C pppd 插件，在 <code>plugin_init()</code> 中把 <code>our_name</code> 设为完整字符串；
- 如果服务器还要求 LCP Identification，再在插件里补发。

### 第四步：路由器侧抓包对比

在 OpenWrt 上抓 <code>pppoe</code> 流量，对比：

- CHAP Name 是否与 Windows 完全一致；
- LCP 选项是否被服务器接受；
- 是否在 CHAP 阶段失败；
- 是否有额外心跳需求。

---

## 8. Wireshark 快速定位

~~~text
pppoed || pppoes                 # 只看 PPPoE
ppp.protocol == 0xc223           # CHAP
frame.number == 21               # 本次 CHAP Response
ppp.protocol == 0xc021           # LCP
ppp.protocol == 0x8021           # IPCP
ppp.protocol == 0x8057           # IPv6CP
~~~

查看 CHAP Name：选中 Frame 21 → PPP CHAP → Response → Name；如果显示成两行，那是 Name 里真实的 CRLF。

---

## 9. 安全与隐私

- CHAP Name 是明文传输的，可能包含账号/设备标识；这份 pcap 不要公开上传。
- 抓包中还有 CHAP 挑战/响应；虽然密码不在包中，仍建议脱敏后再分享。
- 不要发送密码、<code>rasphone.pbk</code> 的 Password 字段、客户端凭据文件。
- 如果曾经把 pcap 发给别人，建议改一次密码。
- 只用于本人账号的合法接入；不要绕过计费、限速、配额或设备限制。

---

## 10. 一句话总结

**这不是“私有 PPPoE 协议”，而是“标准 PPPoE + 标准 CHAP-MD5 + 一个特殊的 S4 用户名”。**  
下一步最关键的不是继续写代码，而是确认这个特殊用户名里哪些部分会变化：再抓一次成功登录、一次错误密码，最好再看一眼 <code>rasphone.pbk</code> 的 UserName。
