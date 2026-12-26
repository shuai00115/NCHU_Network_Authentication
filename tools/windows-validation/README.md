# 南昌航空大学官网访问排查

1. 用 Windows 电脑连宿舍 OpenWrt，确认校园网已拨号，其他站点可以打开。先保持路由器、中继和 DNS 设置不变，记录浏览器访问 https://www.nchu.edu.cn/ 时的表现。
2. 双击 [Check-NCHU.cmd](Check-NCHU.cmd)，按 1 选择宿舍网络。按 2 可在手机热点上做对照。无需管理员权限。启动器仅对本次 PowerShell 进程指定执行策略，不永久更改系统设置。
3. 等待测试完成，查看 reports 目录下的 NCHU-Dorm-日期时间-进程号.txt。需要协助时提供报告和浏览器报错即可。报告含官网解析地址、目标 IP 和测试时间，可在分享前检查。

脚本 [Test-NchuWebsite.ps1](Test-NchuWebsite.ps1) 比较系统、网关和公共 DNS。宿舍模式额外询问插件默认的校园 DNS 候选 10.1.1.1。公共查询使用 Google DoH，不可用时尝试 223.5.5.5。查询超时不能证明没有 A 记录。

脚本通过 curl 分别测试自动选择、IPv4、IPv6 和指定官网 IPv4。指定地址时保留域名和证书校验，218.65.113.252 只作为热点实测的历史对照。脚本不会修改 hosts、登录路由器、读取拨号凭据或抓包。若系统路径返回私网地址，可能经过中继。若指定公网 IPv4 成功而系统 IPv4 失败，应优先检查本地解析与中继。测试不会检查路由器内部状态，也无法绕过 VPN 的系统级路由。

---

# Windows 自带 PPPoE 测试 S4 完整用户名

> **历史验证工具，已停止作为现行方案**：这里记录 2026-11-21 对旧抓包/旧 username 的 Windows 测试，使用过完整 Name/固定 token 和 counter 实验。其协议解释（固定 token、固定 411、固定 43）已被 [docs/09-windows-client-analysis-and-refactor.md](../../docs/09-windows-client-analysis-and-refactor.md) 更正；不得把其中步骤当作现在的用户名生成方法或继续收集真实账号。新模型请使用共享 codec。

> **2026-11-21 实测结果：** <code>timeofday</code> 当前 counter 登录成功；固定 <code>00000</code> 和旧 counter 失败（E2531: User not found）。服务器确实校验 counter。详见 [04-windows-test-results.md](../../captures/reports/04-windows-test-results.md)。

这个目录用来做两件事：

1. 用 Windows 自带 PPPoE 拨号，发送抓包里那个 **带 CRLF 的完整 CHAP Name**；
2. 用固定/当前的 5 位 counter，测试服务器是否校验 counter。

> 注意：CHAP Name、token、抓包都属于账号相关敏感信息。  
> 本目录下的 <code>.secrets/</code> 保存的是从抓包提取的完整用户名（Base64），不要上传、不要提交到 Git、测试完删除。

---

## 0. 准备

- 停止深澜客户端，确保它不会自动拨号或占用网卡。
- 用网线连接校园网墙口，禁用 Wi-Fi，避免走错网卡。
- 安装 Wireshark（含 Npcap）。
- 以管理员身份打开 PowerShell（不是必须，但抓包/网络操作更方便）。

---

## 1. 新建一个测试用宽带连接

不要改深澜客户端原来的连接，新建一个单独的：

1. 按 <code>Win + I</code> → 网络和 Internet → 拨号；
2. 点击“设置新连接” → “连接到 Internet” → 下一步；
3. 选择“宽带 (PPPoE)”；
4. 用户名随便填 <code>test</code>，密码随便填 <code>test</code>；
5. 连接名称填 <code>SrunTest</code>；
6. 不勾选“允许其他人使用此连接”；
7. 保存/关闭。

如果 Windows 11 找不到“拨号”，打开控制面板：

<code>控制面板 → 网络和 Internet → 网络和共享中心 → 设置新的连接或网络 → 连接到 Internet → 宽带 (PPPoE)</code>

确认条目存在：

~~~powershell
rasdial
~~~

输出里应能看到 <code>SrunTest</code>。

---

## 2. 从抓包提取完整 Name

在 <code>tools/windows-validation</code> 目录执行：

~~~powershell
python .\extract-name.py ..\..\captures\pcaps\02-second-success-2026-11-04.pcapng
~~~

它会：

- 优先选一个后面跟 CHAP Success 的 CHAP Response；没有 Success 时才取最后一个；
- 把**完整 Name（含 CRLF）**做 Base64，写入 <code>.secrets\name.b64</code>；
- 写入 <code>.secrets\name.meta.json</code>（只记录 counter/token 长度/hash，不记录 token）；
- 在屏幕上只打印脱敏摘要。

如果 <code>python</code> 不在 PATH，可以用 DSH 自带的 Python，或直接问我要路径。

也可以手动从 Wireshark 复制，但 CRLF 很容易丢，建议用脚本。

> **重要：不要用几天前抓包02 的 counter 直接做登录基线。**  
> counter 可能是时间窗口的一部分，旧值可能已经过期。正式测试前，请先用深澜客户端**重新登录一次**，抓一份当前的成功包，再对它运行 extractor。  
> 抓包02 只适合用来验证脚本和 Name 结构。

---

## 3. 开始抓包

1. Wireshark 选择**物理以太网卡**（不是“宽带连接”虚拟网卡）；
2. 捕获过滤器可填：

   ~~~text
   ether proto 0x8863 or ether proto 0x8864
   ~~~

3. 开始抓包；
4. 再运行下面的拨号脚本。

---

## 4. 基线测试：完整 Name + 当前 counter

抓包04 的 counter 是 <code>12288</code>（对应 20:39:36），现在已经过期。  
token 和 realm 已经固定，不需要再抓包；直接用已校准的 <code>timeofday</code> 模式生成当前 counter：

~~~powershell
.\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode timeofday
~~~

如果被脚本执行策略拦住：

~~~powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode timeofday
~~~

> 如果你桌面上的脚本还是旧版，可能不认识 <code>-Mode timeofday</code>，或者日志里仍然是 <code>mode: exact</code>。  
> 这时请直接使用工作区里的脚本，或把工作区的 <code>Test-SrunPppoe.ps1</code> 复制到桌面目录。

它会把 counter 替换为：

~~~text
(当前本地时:分:秒 + 411) & 0xFFFFF
~~~

这样不需要重新抓包，也不会用旧 counter。

如果你更想用“刚抓到的新鲜 counter”做严格基线，再走：

先用深澜客户端重新登录一次，抓一份**当前**的成功包，然后：

~~~powershell
python .\extract-name.py ..\..\captures\pcaps\05-new-fresh.pcapng
.\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode exact
~~~

Windows 如果提示“禁止运行脚本”，改用：

~~~powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode exact
~~~

脚本会：

- 读取 <code>.secrets\name.b64</code>；
- 原样保留 counter、token、realm 和真实 CRLF；
- 提示输入密码（不落盘、不打印）；
- 只拨号一次，不循环重试；
- 把结果写入 <code>test-log.txt</code>（不记录密码和完整 Name）。

> **如果只看到 `Password (hidden; not logged):`，说明脚本还在等你输入密码，并没有拨号。**  
> 密码输入不会回显；输入后回车，脚本才会显示 `Type YES to dial`。  
> 在输入 `YES` 之前，确保 Wireshark 已经开始抓包。

如果成功，说明：

- Windows 自带 PPPoE 能发送这个完整 Name；
- 这个新鲜 counter 被服务器接受；
- 可以继续做固定 counter 测试。

如果失败，先不要重复拨号，保存 Wireshark 抓包，看第 6 节。

### 4.1 可选：验证时间公式

抓包04 已经校准出 counter 公式：

~~~text
counter = (本地当天秒数 + 411) & 0xFFFFF
~~~

如果想验证这个公式，用：

~~~powershell
.\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode timeofday
~~~

它会把 counter 替换成当前时刻按上述公式算出的值。  
注意：基线测试应该用 fresh capture 的 <code>exact</code>，不要一上来用公式。


---

## 5. 测试 counter 是否被校验

### 5.0 counter 来源已确认

抓包04 是 2026-11-21 的新鲜成功包，counter 前缀是 <code>12288</code>（十进制 74376），而当天 20:32:45 的秒数是 73965：

~~~text
74376 - 73965 = 411
~~~

它既不是 uptime，也不是 Unix 时间低 20 位，而是：

~~~text
本地当天秒数 + 411
~~~

所以不需要再做“重启区分 uptime”的测试了；直接测服务器是否校验 counter 即可。

### 5.1 固定 counter

在基线成功的前提下，把 counter 固定成 <code>00000</code>：

~~~powershell
.\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode fixed -Counter 00000
~~~

只试一次。

结果判断：

- **成功**：服务器不校验 counter，路由器上可以随便生成，甚至不需要严格对时；
- **失败**：counter 会被校验/参与判断，需要继续看是“时间窗口”还是“格式/重放”。

### 5.2 旧 counter

如果还想确认“旧值是否能用”，可以用抓包01 的 counter：

~~~powershell
.\Test-SrunPppoe.ps1 -ConnectionName SrunTest -Mode fixed -Counter 14540
~~~

注意：这个值已经很旧，失败不一定说明 counter 被严格校验；只作为补充。

### 5.3 当前 counter + 错误密码（可选对照）

这一步会故意失败，用来确认“失败不是 Name 造成的”。如果不想增加失败次数，可以跳过。

---

## 6. 结果怎么看

### 6.1 抓包中 CHAP Response 的 Name

Wireshark 过滤器：

~~~text
ppp.protocol == 0xc223
~~~

选中 CHAP Response，展开：

<code>PPP CHAP → Response → Name</code>

- 如果 Name 里仍有**两行**（<code>{S4}xxxxx</code> 和 <code>16位hex@...</code>），说明 CRLF 被原样发送；
- 如果只剩第一行，或者 Name 被截断，说明 Windows RAS 把 CRLF 吃掉了；
- 如果根本没有 CHAP Response，说明 Windows 在 PPP 之前就拒绝了这个用户名，或 PPPoE 没建立。

### 6.2 CHAP Failure 消息

如果服务器返回 Failure，展开 CHAP Failure 的 Message：

- <code>E2901: ... Failed to get password from LDAP</code>：用户名/格式被接受，密码或 counter 不对；
- 其他错误：记录原文。

### 6.3 CHAP Failure E2531: User not found

如果 Name 是完整的 43 字节、含真实 CRLF，但服务器回：

~~~text
E2531: User not found.
~~~

说明服务器没有把这次 Name 映射到用户。常见原因是 **counter 已经过期**。  
先用 <code>-Mode timeofday</code> 发当前 counter 重试；不要继续用旧 counter。

### 6.4 rasdial 错误码

常见：

- <code>691</code>：用户名/密码/认证失败；
- <code>678</code>：PPPoE 服务器无应答；
- <code>720</code>：PPP 协商失败；
- <code>651/797</code>：网卡/连接设备问题。

错误码只是线索，最终以抓包里的 CHAP 交互为准。

---

## 7. 测试矩阵

| 测试 | 命令 | 目的 |
|---|---|---|
| A 当前时间 counter | <code>-Mode timeofday</code> | 验证完整 Name + 当前 counter |
| B 固定 00000 | <code>-Mode fixed -Counter 00000</code> | 判断 counter 是否被校验 |
| C 新鲜抓包 counter | <code>-Mode exact</code>（先对新抓包运行 extractor，可选） | 交叉验证时间公式 |
| D 旧 counter | <code>-Mode fixed -Counter 14540</code>（可选） | 判断是否检查新鲜度 |

顺序建议：A → B。A 不成功不要做 B，否则结果无法解释。

每次只拨一次，失败后等 10–30 秒，保存抓包，不要连续重试。

记录结果时可以用这个表：

| 测试 | 时间 | counter | rasdial 退出码 | CHAP Name 是否完整 | CHAP Failure | 结论 |
|---|---|---:|---:|---|---|---|
| A exact | | | | | | |
| B fixed 00000 | | | | | | |
| C timeofday（可选） | | | | | | |
| D 旧 counter（可选） | | | | | | |

---

## 8. 清理

- 测试完成后执行：

  ~~~powershell
  rasdial SrunTest /disconnect
  ~~~

- 删除 <code>.secrets</code> 和 <code>test-log.txt</code>；
- 不要公开分享 <code>name.b64</code> 或抓包；
- 重新启用深澜客户端前，确认测试连接已断开。

---

## 9. 如果 Windows 无法发送 CRLF

这是完全可能的结果。Windows RAS 可能把用户名里的控制字符规范化/截断。  
如果抓包显示 Name 被截断，Windows 自带 PPPoE 就无法作为最终验证手段；这时需要：

- 在 Linux/OpenWrt 上用 <code>pppd</code> + 一个很小的插件设置 <code>our_name</code>；
- 或者用一台 Linux 机器/虚拟机做同样的测试。

这种情况下，Windows 测试的结论是“Windows 客户端限制”，不是“服务器拒绝”。
