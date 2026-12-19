# 抓包01–04 对比分析：S4 用户名结构还原

> **历史记录 · 2026-12-18 协议解释更正**：本文是重构前对抓包/测试的原始记录，保留数据与实验过程作为历史证据。文中“16 位固定 token”“固定 411”“补零 5 位 counter / 固定 43 字节”等协议解释已被 [docs/09-windows-client-analysis-and-refactor.md](../../docs/09-windows-client-analysis-and-refactor.md) 更正：hex 是原始账号本地部分逐字节 +4 的编码，411 是该样本账号的 byte_sum，counter 是 `%x` 不补零，长度随账号/身份/时间变化。本文中的旧模板和配置建议**不得再照做**；现行实现见仓库 README/package README。

> 分析对象：<code>抓包01/02/03.pcapng</code>、<code>抓包04-新鲜.pcapng</code>（2026-11-21 新鲜成功登录）  
> 结论：所有 CHAP Response 的 **16 位 token 完全一致**；5 位十六进制前缀是**本地时间（秒）+ 411**，不是账号、不是密码哈希，也不是 uptime。  
> 用户名可以写成：<code>{S4}&lt;(本地秒数+411)的5位hex&gt;\r\n&lt;固定token&gt;@stu.nchu.edu.cn</code>。

---

## 1. 抓包01–04 的 CHAP Name 对比

| 抓包 | 时间 | PPPoE Session | 5 位前缀 | 16 位 token | 结果 |
|---|---|---:|---|---|---|
| 抓包01 | 23:00:53 | 32223 | <code>14540</code> | 固定值 A | Success |
| 抓包02 | 23:29:51 | 32252 | <code>14c0a</code> | 固定值 A | Success |
| 抓包03 第一次 | 23:31:15 | 32254 | <code>14c5d</code> | 固定值 A | **Failure（密码错）** |
| 抓包03 第二次 | 23:31:30 | 32255 | <code>14c6d</code> | 固定值 A | Success |
| 抓包03 第二次重传 | 23:31:32 | 32255 | <code>14c6d</code> | 固定值 A | 同一 Response 重传，随后 Success |
| **抓包04（新鲜）** | **20:32:45** | **55653** | **<code>12288</code>** | **固定值 A** | **Success** |

关键点：

1. **16 位 token 在六次 CHAP Response 中完全相同**，包括错误密码那次和 17 天后的抓包04。
   - 说明它不是密码哈希，也不是每次随机会话号。
   - 它很可能是账号/设备相关的固定标识；具体值可从抓包 Frame 21 原样复制。
2. **5 位前缀每次都不同**，但它不是账号，也不是密码。
3. **错误密码时服务器返回了明确的 CHAP Failure**：
   <code>E2901: (Third party 1)Failed to get password from LDAP</code>
   这说明服务器已经正确解析了用户名，并去 LDAP 查了密码；失败原因是密码，不是用户名格式。

---

## 2. 5 位前缀 = 本地时间 + 411

把认证时刻和前缀值对齐：

| 抓包 | 认证时刻（本地） | 前缀（hex） | 十进制 | 与前一行的增量 |
|---|---|---:|---:|---:|
| 01 | 23:00:53 | <code>14540</code> | 83264 | — |
| 02 | 23:29:51 | <code>14c0a</code> | 85002 | 1738 |
| 03 失败 | 23:31:15 | <code>14c5d</code> | 85085 | 83 |
| 03 成功 | 23:31:30 | <code>14c6d</code> | 85101 | 16 |

对应的时间差：

- 01 → 02：实际约 1738 秒，计数器 +1738；
- 02 → 03 失败：实际约 83 秒，计数器 +83；
- 03 失败 → 03 成功：实际约 16 秒，计数器 +16。

**结论：它是“秒级时间计数器”的低 20 位，格式化成 5 位十六进制；不是账号，也不是密码哈希。最终校准见 2.1。**

> 2026-11-21 的抓包04 已把来源确定下来：它是**本地时间 + 411**，见 2.1。旧的两个候选已删除。

### 2.1 抓包04 校准：本地时间 + 411

抓包04 是 2026-11-21 20:32:45 的新鲜成功登录，CHAP Name 的前缀是 <code>12288</code>（十进制 74376），而当天时间 20:32:45 的秒数是 73965：

~~~text
74376 - 73965 = 411
~~~

结合 01/02/03：

| 抓包 | 认证时刻（本地） | 当天秒数 | 前缀十进制 | 差值 |
|---|---|---:|---:|---:|
| 01 | 23:00:53 | 82853 | 83264 | 411 |
| 02 | 23:29:51 | 84591 | 85002 | 411 |
| 03 失败 | 23:31:15 | 84675 | 85085 | 410 |
| 03 成功 | 23:31:30 | 84690 | 85101 | 411 |
| **04 新鲜** | **20:32:45** | **73965** | **74376** | **411** |

17 天后仍然是 411 秒，说明它不是 uptime，也不是 Unix 时间低 20 位，而是：

~~~text
counter = local_seconds_since_midnight + 411
~~~

也就是：

~~~text
counter = (hour*3600 + minute*60 + second + 411) & 0xFFFFF
~~~

之前拟合出的 <code>(unix_time + 392347) & 0xFFFFF</code> 只是 28 分钟窗口内的巧合；18 天后就不成立了。

#### 411 是什么

目前只能确定它是固定偏移，可能是客户端内置 salt、服务器时间偏移或协议常量。  
实现时先把它记为可配置的 <code>counter_offset = 411</code>；换账号/换客户端后如果不匹配，再重新抓包校准。

#### 跨午夜

目前没有抓到 00:00 附近的包，所以还不能 100% 确定跨午夜是：

~~~text
(local_seconds_since_midnight + 411) % 86400
~~~

还是简单地继续加 411。这两种在白天完全一样，只在 23:59–00:07 附近有区别。

### 2.2 Windows 实测确认

2026-11-21 用 Windows 自带 PPPoE 实测：

| 测试 | counter | 结果 |
|---|---:|---|
| 旧值 exact | 12288（20:39:36） | E2531: User not found. / 691 |
| 当前值 timeofday | 12c1d（76829） | Success / 691 消失，IPCP 成功 |
| 固定值 fixed | 00000 | E2531: User not found. / 691 |

结论：

- Windows 能原样发送 43 字节、含 CRLF 的 Name；
- 服务器**确实校验 counter**；
- 旧值（21 分钟前）失败；
- 当前本地时间 + 411 成功；
- 固定 00000 失败。

因此路由器必须使用当前时间生成 counter，不能使用固定用户名。

---

## 3. 错误密码抓包说明了什么

<code>抓包03</code> 包含两个 PPPoE 会话：

### 第一次：错误密码

- Session 32254，前缀 <code>14c5d</code>；
- CHAP Response 后约 32ms，服务器返回 Failure：
  <code>E2901: (Third party 1)Failed to get password from LDAP</code>
- 服务器随后又发了一个 Challenge id=2，但客户端直接 PADT 结束会话。

这说明：

- 服务器**认出了用户名**，并尝试从 LDAP 取密码；
- 失败是密码错误，不是 <code>{S4}</code> 格式错误，也不是 token/counter 格式错误；
- 因此这个 Name 结构是服务器接受的。

### 第二次：正确密码

- 新 Session 32255，前缀变成 <code>14c6d</code>；
- 同样的 token；
- CHAP Response 在 22.952s 发出，24.905s 又重传了一次，Name 完全一样；
- 服务器在 25.006s 返回 Success。

重传说明：

- 客户端/Windows RAS 在等待服务器响应时重发了同一个 CHAP Response；
- 服务器接受了这个**约 2 秒前**的 counter，说明它至少允许短时间内的陈旧值；
- 后来的 Windows 实测中，固定 <code>00000</code> 返回 E2531，证明 counter 不能任意填；服务器允许的陈旧窗口至少有几秒。

---

## 4. 用户名结构

现在可以把 CHAP Name 写成模板：

~~~text
{S4}<counter:05x>\r\n<STATIC_TOKEN>@stu.nchu.edu.cn
~~~

其中：

- <code>{S4}</code>：固定前缀；
- <code>counter</code>：5 位小写十六进制，当前时间/运行时长；
- <code>STATIC_TOKEN</code>：16 位小写十六进制，三次抓包固定不变；
- <code>\r\n</code>：真实 CRLF；
- 后缀：<code>@stu.nchu.edu.cn</code>。

你的账号 <code>2404****</code> 并没有直接出现在这个字符串里，说明 **token 很可能承载了账号/设备的映射**。好在 token 是固定的，你这个账号可以直接复制使用。

---

## 5. 对 OpenWrt 实现的影响

### 5.1 不需要写 PPPoE 协议栈

认证仍然是：

~~~text
标准 PPPoE + 标准 CHAP-MD5 + 标准 IPCP/IPv6CP
~~~

唯一需要定制的是 CHAP Name 的构造。

### 5.2 需要“生成用户名”而不是“固定用户名”

因为 counter 会变，不能像普通 PPPoE 那样只在 UCI 里写一个静态 username。需要：

1. 每次连接/重连时生成：
   <code>{S4}%05x\r\n&lt;token&gt;@stu.nchu.edu.cn</code>
2. 让 pppd 用这个字符串作为 CHAP Name。

两种实现：

- **如果 pppd 能通过配置文件携带 CRLF**：直接用脚本生成选项文件；
- **更稳妥**：写一个很小的 C pppd 插件，在 <code>plugin_init()</code> 里设置 <code>our_name</code>，pppd 继续负责 CHAP-MD5。插件只需要几十行，不是协议栈。

### 5.3 counter 的生成方式

按抓包04 校准后的公式：

~~~text
counter = (local_hour*3600 + local_minute*60 + local_second + 411) & 0xFFFFF
~~~

如果服务器只把 counter 当会话标识、完全不校验，也可以退化成：
- 当前本地时间低 20 位；
- 甚至固定值（不推荐，可能触发重放/异常检测）。

如果服务器校验时间窗口，路由器必须在拨号前有正确的系统时间（RTC 或 NTP）。OpenWrt 冷启动时常常还没有时间，这是需要特别注意的工程问题。

### 5.4 token 的存储

- token 是固定的 16 位十六进制，不是密码；
- 但仍属于账号标识，建议存在 UCI 中并限制权限；
- 不要写进公开仓库、日志或截图；
- 插件应支持“从抓包/电话簿导入 token”，而不是硬编码。

---

## 6. 下一步需要你提供/验证什么

> Windows 下的完整操作步骤和测试脚本见 [../../tools/windows-validation/README.md](../../tools/windows-validation/README.md)。

### P0：Windows 侧验证（已完成）

1. **counter 来源已确定**：<code>(本地当天秒数 + 411)</code>。
2. **Windows 能发送完整 Name**：43 字节，含真实 CRLF。
3. **服务器确实校验 counter**：
   - 旧值 12288 → E2531: User not found. / 691；
   - 当前值 12c1d → Success / IPCP 成功；
   - 固定 00000 → E2531: User not found. / 691。
4. **结论**：路由器必须使用当前时间生成 counter，且拨号前必须有正确本地时间。

### P1：实现前需要

5. **路由器标准 pppd 测试**
   - 路由器型号、OpenWrt 版本、pppd 版本；
   - 用插件/配置发送完整 Name；
   - 抓路由器 WAN 包，对比 CHAP Name 是否与 Windows 一致；
   - 记录 CHAP 阶段日志。

6. **同一账号在另一台设备上的抓包**（可选）
   - 判断 token 是账号固定还是设备固定；
   - 如果 token 随设备变化，路由器可能需要模拟设备指纹，风险更高。

7. **另一个账号的抓包**（可选，需本人同意）
   - 判断 token 是否跟账号走，是否能推导；
   - 如果 token 每个账号不同且无法推导，插件只能“一号一 token”。

8. **空闲 15–30 分钟抓包**
   - 确认认证后是否有 LCP Echo/私有心跳；
   - 当前抓包只有 24–30 秒，不能证明没有心跳。

9. **rasphone.pbk 的 UserName 结构**
   - 看客户端是否把完整 Name 存进电话簿；
   - 可帮助确认 counter 是否每次登录前更新。

### P2：合规

10. 学校是否允许在路由器上使用/共享校园网；
11. 运营商（中国电信）是否对多次登录/多设备有限制；
12. 是否接受“标准 pppd + 小插件”的方案。

---

## 7. 建议的实现路线

1. **LuCI + ucode**：保存账号、token、realm、counter 模式；
2. **一个小型 C pppd 插件**：构造 <code>our_name</code>，交给 pppd 做 CHAP-MD5；
3. **标准 netifd/pppd**：PPPoE、IPCP、IPv6CP 全部复用；
4. **状态页**：显示连接状态、IP/DNS、最近错误、counter 模式；
5. **测试**：Windows 与路由器同时抓包，对比 CHAP Name 和服务器响应。

不需要写 PADI/PADO、LCP、CHAP 状态机。

---

## 8. 安全提醒

- 16 位 token 和 CHAP Name 是账号相关标识，不要公开；
- 这份 pcap 含 CHAP 挑战/响应和 token，不要上传到公开论坛；
- 不要发送密码、<code>rasphone.pbk</code> 的 Password 字段；
- 只用于本人账号的合法接入；不要绕过计费、限速、配额或设备限制。

---

## 9. 一句话总结

**已经基本还原：<code>{S4}&lt;(本地当天秒数+411)的5位hex&gt;\r\n&lt;固定的16位token&gt;@stu.nchu.edu.cn</code>。**  
接下来只需确认服务器是否校验 counter，以及 Windows 能否原样发送 CRLF；然后就可以用“标准 pppd + 小插件”实现，不需要重写 PPPoE。
