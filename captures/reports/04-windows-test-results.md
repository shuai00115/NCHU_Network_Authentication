# Windows PPPoE 测试结果（2026-11-21 21:00 / 最终 21:18）

> **历史记录 · 2026-12-18 协议解释更正**：本文是重构前对抓包/测试的原始记录，保留数据与实验过程作为历史证据。文中“16 位固定 token”“固定 411”“补零 5 位 counter / 固定 43 字节”等协议解释已被 [docs/09-windows-client-analysis-and-refactor.md](../../docs/09-windows-client-analysis-and-refactor.md) 更正：hex 是原始账号本地部分逐字节 +4 的编码，411 是该样本账号的 byte_sum，counter 是 `%x` 不补零，长度随账号/身份/时间变化。本文中的旧模板和配置建议**不得再照做**；现行实现见仓库 README/package README。

> **最终结果（2026-11-21 21:18）：** 后续测试已完成：<code>timeofday</code> 当前 counter 登录成功，固定 <code>00000</code> 失败。  
> 结论：服务器**确实校验 counter**；Windows 能发送完整 CRLF Name；路由器必须使用“当前本地时间 + 411”。

## 0. 最终结果

| 测试 | 时间 | counter | CHAP 结果 | rasdial | IPCP |
|---|---|---|---:|---:|---|
| exact（旧值） | 21:00:51 | <code>12288</code> | **E2531: User not found.** | 691 | 未进入 |
| **timeofday（当前值）** | **21:13:39** | **<code>12c1d</code>（76829）** | **Success** | **0** | **成功，IP 10.31.x.x / DNS 10.1.1.1** |
| fixed | 21:18:47 | <code>00000</code> | **E2531: User not found.** | 691 | 未进入 |

### 结论

1. **Windows 自带 PPPoE 完全可用**：CHAP Name 长度 43，含真实 CRLF；不需要怀疑 Windows 截断。
2. **服务器校验 counter**：固定 <code>00000</code> 被拒绝；当前 <code>12c1d</code> 成功。
3. **counter 公式得到验证**：21:13:39 的当天秒数是 76419，<code>76419 + 411 = 76830</code>，实际 <code>12c1d = 76829</code>，误差 1 秒。
4. **旧 counter 会失败**：12288 在 21 分钟后再用，返回 E2531。
5. 所以路由器不能只保存一个固定用户名；每次拨号必须重新生成当前 counter。

### 对路由器的硬性要求

~~~text
counter = (本地 H*3600 + M*60 + S + 411) & 0xFFFFF
CHAP Name = "{S4}" + counter(5位hex) + CRLF + STATIC_TOKEN + "@stu.nchu.edu.cn"
~~~

并且 **拨号前必须有正确的本地时间**。  
如果 OpenWrt 冷启动没有 RTC/NTP，时间不对，counter 会被判为无效，认证会返回 E2531/691。这是比 PPPoE 协议本身更关键的工程问题。

> 下面的“下一步”是 21:00 时的计划；现在已完成，当前进入路由器阶段，见 [03-openwrt-roadmap.md](../../docs/03-openwrt-roadmap.md)。

---

## 输入

- <code>..\..\captures\notes\windows-test-log.txt</code>
- <code>..\..\captures\pcaps\windows\01-exact-stale-2026-11-21.pcapng</code>
- <code>..\..\captures\notes\windows-test-console.txt</code>（历史控制台输出）
- <code>..\..\captures\pcaps\04-fresh-2026-11-21.pcapng</code>

## 结果

| 项目 | 结果 |
|---|---|
| 连接名 | SrunTest |
| 脚本模式 | **exact** |
| counter | 12288（来自抓包04，20:39:36） |
| 实际尝试时间 | 21:00:51 |
| PPPoE Discovery | PADI/PADO/PADR/PADS 正常 |
| LCP | 正常，CHAP-MD5 |
| CHAP Name | **完整 43 字节，含真实 CRLF** |
| 服务器响应 | **CHAP Failure：E2531: User not found.** |
| rasdial | 退出码 691 |
| IPCP | 没有进入，未联网 |

> 抓包文件名虽然叫 <code>win-timeofday.pcapng</code>，但日志和抓包内容都表明这次实际是 <code>exact</code>，发送的是旧 counter 12288。

## 关键判断

### 1. Windows 自带 PPPoE 能发送完整 Name

抓包里的 CHAP Response Name：

- 长度 43；
- 含 <code>0d 0a</code>；
- 前缀 <code>{S4}12288</code>；
- 后缀 <code>@stu.nchu.edu.cn</code>。

这说明 **Windows RAS 没有截断 CRLF**，之前的担心可以排除。  
Windows 自带 PPPoE 可以作为测试客户端。

### 2. 这次用的是旧 counter

脚本日志明确写着：

~~~text
"mode":"exact","counter":"12288"
~~~

12288 对应 20:39:36，而实际拨号是 21:00:51，**已经过了约 21 分钟**。

服务器返回的是：

~~~text
E2531: User not found.
~~~

这和错误密码的 <code>E2901: Failed to get password from LDAP</code> 不同：

- E2901 说明服务器找到了用户，但密码不对；
- E2531 说明服务器没有把这次 Name 映射到用户。

最可能的解释是：**counter 是时间敏感的，旧 counter 被当作无效/过期会话**。  
也就是说，用户名不是“固定字符串”，每次登录必须用当前时间生成。

### 3. 这次结果还不能证明 counter 不被校验

因为 counter 本身已经过期，失败原因无法区分：

- counter 过期；
- token/会话状态；
- 其他服务器侧原因。

必须先换当前 counter 再测一次。

## 下一步

### 第一步：用 timeofday 当前 counter 重试

不要再用 <code>exact</code> 的 12288。

~~~powershell
cd "<repo>\tools\windows-validation"
powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode timeofday
~~~

先 dry-run 确认模式正确：

~~~powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode timeofday -DryRun
~~~

输出里必须看到：

~~~text
mode            : timeofday
name length     : 43
CRLF preserved  : True
~~~

如果看到的是 <code>mode: exact</code>，说明你运行的是旧脚本；请用工作区更新后的脚本，或把它复制到桌面目录。

### 第二步：拨号时观察

1. 先开 Wireshark（物理以太网卡）；
2. 运行 timeofday 脚本；
3. 输入密码（不回显），回车；
4. 输入大写 <code>YES</code>；
5. 脚本应在拨号前打印：

~~~text
counter at dial time: xxxxx
~~~

6. 保存新的抓包，例如 <code>win-timeofday-current.pcapng</code>。

### 第三步：结果判断

- **成功**：说明当前 counter 有效，Windows 方案成立；接着测固定 <code>00000</code>：

  ~~~powershell
  .\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode fixed -Counter 00000
  ~~~

  - 固定值成功：服务器不校验 counter；
  - 固定值失败：服务器校验 counter，路由器必须用“本地时间 + 411”生成，并且拨号前要有准确时间。

- **仍然 E2531 / 691**：
  - 检查抓包里的 Name 是否仍是完整 43 字节、含 CRLF；
  - 检查 counter 是否等于当前本地时间 + 411；
  - 如果都正确但仍 E2531，就需要考虑 token/设备/会话状态，下一步再分析。

## 对路由器实现的影响

如果 timeofday 成功、固定 00000 失败，那么路由器必须：

1. 在拨号前拿到正确的本地时间；
2. 计算 <code>(H*3600 + M*60 + S + 411) & 0xFFFFF</code>；
3. 用这个值构造 CHAP Name；
4. 再交给 pppd 做 CHAP-MD5。

这意味着 OpenWrt 冷启动时如果没有 RTC/NTP，可能无法认证；需要考虑 fake-hwclock、NTP 或从其他来源取时。这个结论要等 timeofday/fixed 测试确认。

## 需要回传

- 新的 <code>test-log.txt</code>（应出现 mode timeofday）；
- <code>win-timeofday-current.pcapng</code>；
- rasdial 退出码；
- 如果成功，再回传 fixed 测试结果；
- CHAP Failure 原文（如果失败）。

> pcap 含 token，不要公开上传；不要发送密码。测试完删除 <code>.secrets</code> 和 <code>test-log.txt</code>。
