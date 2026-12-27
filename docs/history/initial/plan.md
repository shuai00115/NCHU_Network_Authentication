# 深澜 Srun PPPoE 校园网 OpenWrt 认证插件方案

> 早期研究记录。文中包含已弃用的拨号示例，现行实现见[协议概要](../../research/srun-protocol.md)。

> **2026-12-18 再次更正**：本文是更早的初始方案存档；其中关于 `{SRUN2}`、账号逐字符 +4 以及后来补记的“16 位固定 token / 411 固定偏移”均不是现行协议结论。对 `SRunEncodeAccountV4D` 的逆向结论与准确算法见 [Windows 客户端分析](../../research/windows-client.md)。

> **2026-11-21 抓包更新：** 实际抓包显示当前 NCHU 认证使用标准 PPPoE + CHAP-MD5，但 CHAP 用户名是 `{S4}` 开头的特殊格式，**不是**本文早期假设的 `{SRUN2}` + 字符 +4。抓包02/03/04 与 Windows 实测进一步确认：16 位 token 固定，5 位 counter 是本地当天秒数 + 411（抓包04 校准）；服务器会校验 counter，固定值/旧值失败，当前值成功。因此路由器拨号前必须有正确本地时间（NTP/RTC），这是关键工程约束。请先看 [01-initial-protocol-analysis.md](../../research/captures/01-initial-protocol-analysis.md) 和 [02-windows-validation.md](../../research/captures/02-windows-validation.md)，再按报告结论调整方案。

> 场景：NCHU 有线校园网，Windows 深澜客户端以 PPPoE 拨号认证；目标是在 OpenWrt 路由器上完成认证并共享上网。
> 核心判断：**先验证“标准 PPPoE + 用户名编码”，不要一上来就写完整 PPPoE 协议栈。** 如果你们学校这版部署沿用同一套账号编码，那么只需要一个 LuCI 配置/账号编码插件；是否如此，用第 1 节的验证和抓包确认。

---

## 0. 结论先行

1. **“只有 Windows 客户端”不等于“私有协议”。** 公开项目 [NCHU-Srun-3K-PPPOE](https://github.com/logan996007/NCHU-Srun-3K-PPPOE) 的做法是：把账号做字符位移，拼成 <code>{SRUN2}...@stu.nchu.edu.cn</code>，然后直接调用 Windows 自带的 <code>rasdial</code> 宽带拨号；README 还称该算法移植到路由器（老毛子）后拨号成功。也就是说，它很可能就是**标准 PPPoE**，客户端只负责账号格式转换和界面。
2. 如果抓包中只有标准 PPPoE Discovery、LCP、PAP/CHAP、IPCP，没有厂商自定义报文，那么 OpenWrt 上直接用 <code>pppd + rp-pppoe.so</code> 即可，**不需要写 C 协议栈**；需要写的是一个 LuCI 小插件，负责账号编码、写入 UCI、显示状态。
3. 只有当抓包出现**厂商自定义 TLV、私有 PPP 协议号、额外心跳/保活报文**，或者标准 <code>pppd</code> 怎么调都认证失败时，才需要写 **C 语言的 pppd 插件**。
4. 所以现在除了抓包，还需要你提供“标准拨号验证结果、完整的成功/失败/空闲抓包、账号与网络事实、路由器信息”。下面给出完整清单。

---

## 1. 先做两个 10 分钟验证（比继续抓包更能决定路线）

### 1.1 用 Windows 自带 PPPoE 验证

在 Windows 里新建一个“宽带连接”，**先不填账号密码**。然后在本机 PowerShell 中执行下面的测试（把域名后缀换成你实际的）：

~~~powershell
$account  = Read-Host '学号/账号（不带 @ 后缀）'
$password = Read-Host '密码' -AsSecureString
$plain    = [Net.NetworkCredential]::new('', $password).Password

# 公开项目中的 NCHU 编码规则：每个字符的码点 +4，前面加 {SRUN2}
$encoded = '{SRUN2}' + (-join ($account.ToCharArray() | ForEach-Object {
    [char]([int][char]$_ + 4)
})) + '@stu.nchu.edu.cn'

Write-Host "编码后的用户名：$encoded"
rasdial '宽带连接' $encoded $plain
~~~

说明：

- 这只是**验证线索**，不是已证实的协议规范；<code>{SRUN2}</code>、<code>+4</code>、<code>@stu.nchu.edu.cn</code> 都可能随学校/运营商/客户端版本变化。
- 如果连接成功，基本可以确定：**底层是标准 PPPoE，账号需要编码，密码原样**。这时路由器方案会非常简单。
- 如果返回 <code>691</code>，优先检查账号编码、域名后缀、密码；返回 <code>678/651</code>，优先检查 VLAN、网线、PPPoE 服务器是否可达；返回 <code>720</code>，是 PPP 协商问题。
- 测试机上的命令行会短暂出现密码参数，公共电脑不要用。

### 1.2 在 OpenWrt 上用标准 pppd 验证

先备份现有 WAN 配置，再建一个测试接口（不要直接覆盖你正在用的 WAN）：

~~~sh
uci set network.srun_test=interface
uci set network.srun_test.proto='pppoe'
uci set network.srun_test.device='wan'
uci set network.srun_test.username='{SRUN2}...@stu.nchu.edu.cn'
uci set network.srun_test.password='你的密码'
uci set network.srun_test.ipv6='auto'
uci set network.srun_test.peerdns='1'
uci set network.srun_test.mtu='1492'
uci set network.srun_test.pppd_options='debug'
uci commit network
ifup srun_test
logread -f
~~~

或者用 <code>pppd</code> 手动调试（确保 netifd 没有同时占用 WAN）：

~~~sh
pppd plugin rp-pppoe.so nic-wan \
  user '{SRUN2}...@stu.nchu.edu.cn' password '你的密码' \
  noauth debug nodetach mtu 1492 mru 1492
~~~

判断：

- 能拿到 <code>ppp0</code> 的 IPv4、能 ping 外网，说明标准 PPPoE 路线成立，**直接做 LuCI 插件即可**。
- 卡在 LCP/CHAP/IPCP，保留完整 <code>pppd</code> debug 日志，再对照抓包看差在哪。
- 如果日志提示不支持的 CHAP/MS-CHAPv2 算法，先确认固件的 <code>pppd</code> 是否编译了对应模块，必要时换包或重编 <code>ppp</code>；这不等于私有协议。

---

## 2. 除了抓包，你还需要提供什么

### 2.1 账号与网络事实

| 项目 | 需要的内容 | 为什么需要 |
|---|---|---|
| 学校/校区/楼栋 | 例如 NCHU 某校区某栋 | 深澜按学校、校区甚至楼栋定制，不能跨校套用 |
| 运营商/账号类型 | 移动/电信/联通，学生/教师，宽带账号还是学号 | 决定域名后缀和认证域 |
| 完整账号格式 | 可脱敏，但要保留“字母/数字/后缀”的结构 | 判断 {SRUN2}、+4、@xxx 是否适用 |
| 密码是否原样 | 不需要发密码，只需说明是否与客户端输入一致 | 判断是否需要密码变换 |
| 认证层次 | 只有 PPPoE？还是 802.1X → PPPoE？还是有 Portal？ | 决定要不要先做 EAPOL |
| VLAN | 是否需要 802.1Q，VLAN ID 是多少 | 很多校园网 PPPoE 在特定 VLAN 内 |
| 绑定策略 | 是否绑 MAC、是否限制多设备/热点、是否限制并发 | 决定能否用路由器 NAT，以及是否需要 MAC 克隆 |
| IPv6 | 是否下发 IPv6，是否 IPv6-only | 决定 IPCP/IPv6CP 配置 |
| 学校政策 | 是否允许使用路由器，是否允许共享 | 合规前提，见 2.6 |

### 2.2 抓包文件（重点）

至少给下面 4 个文件，**原始 <code>.pcapng</code>，不要只发截图**：

| 文件 | 什么时候抓 | 目的 |
|---|---|---|
| success-coldboot.pcapng | 客户端启动前 10 秒开始，到联网成功后 60 秒 | 完整认证流程 |
| success-idle-15min.pcapng | 联网后空闲 15～30 分钟 | 看是否有私有心跳/保活 |
| fail-wrong-password.pcapng | 故意输错密码，点连接后 30 秒 | 看失败响应和错误码 |
| reconnect.pcapng | 手动断开再重连，或拔插网线 | 看重连、PADT、会话清理 |
| 可选 boot-before-pppoe.pcapng | 开机后、拨号前 | 看 DHCP/ARP/EAPOL/802.1X |

抓包技术要求：

- 在 **Windows 的物理以太网卡**上抓，不要在“宽带连接/PPP 虚拟适配器”上抓；后者看不到 PPPoE 和 VLAN。
- 抓包长度 <code>snaplen=65535</code>，保留完整帧；开始阶段不要加过滤器，避免漏掉 EAPOL、DHCP、ARP、VLAN。
- 最好同时记录：点击“连接”的准确时间、报错弹窗时间、拿到 IP 的时间、断线时间。
- 如果怀疑有 VLAN，Windows 网卡驱动可能把 802.1Q 标签剥掉；这时要在 OpenWrt 的 WAN 父接口或交换机镜像口再抓一份。
- 每个文件附一个 <code>info.md</code>：抓包点、网卡、MAC、VLAN、时间、客户端版本、账号（脱敏）、成功/失败、错误码。

Windows 抓包命令示例（管理员权限，安装 Npcap/Wireshark）：

~~~powershell
dumpcap -D
dumpcap -i 5 -s 65535 -w C:\capture\success-coldboot.pcapng
~~~

OpenWrt 侧抓包：

~~~sh
opkg update
opkg install tcpdump
tcpdump -i wan -n -s 0 -w /tmp/wan.pcap
# 抓完后用 scp 取回；/tmp 是内存，别抓太久
~~~

Wireshark 常用过滤器：

~~~text
eth.type == 0x8863 || eth.type == 0x8864     # PPPoE Discovery + Session
pppoed                                       # 只看 Discovery
pppoes                                       # 只看 Session
ppp.protocol == 0xc021                       # LCP
ppp.protocol == 0xc023                       # PAP
ppp.protocol == 0xc223                       # CHAP
ppp.protocol == 0x8021                       # IPCP
eapol                                        # 802.1X
vlan                                         # 看是否有 VLAN 标签
~~~

重点看：

- PPPoE Discovery 的 <code>Service-Name</code>、<code>AC-Name</code>、<code>Host-Uniq</code>、<code>Vendor-Specific</code> 标签。
- LCP 协商的 MRU、认证协议（PAP/CHAP/MS-CHAPv2）、magic number。
- **CHAP Response 里的 Name 字段就是客户端实际发送的 PPPoE 用户名**；把它和“账号 +4 编码”对比，就能验证编码规则。
- 如果是 PAP，用户名和密码可能是明文，分享前务必脱敏；如果是 CHAP，密码不在包中，但握手仍可能被离线分析。
- IPCP 下发的 IP、DNS、MTU；是否有 IPv6CP。
- 认证成功后有没有非标准报文、固定间隔的私有心跳。

### 2.3 客户端与 Windows 信息

- 客户端名称、版本号、安装包（如果方便提供）、安装目录里的配置文件/日志。
- Windows 版本、网卡型号、MAC 地址、驱动版本。
- 客户端是否安装了服务、虚拟网卡、NDIS 过滤驱动（<code>Get-Service</code>、<code>driverquery</code> 可看）。
- 客户端界面里的“运营商/接入方式/服务名”等选项截图（不要截密码）。
- 客户端自身的日志（如果有），以及 Windows 事件查看器里 <code>rasdial</code>/PPP 相关错误。
- 如果学校允许，提供客户端安装包有助于确认它是不是只是包装了系统 PPPoE；但**不要在违反 EULA 的前提下反编译**。

### 2.4 路由器信息

~~~sh
cat /etc/openwrt_release
uname -a
cat /proc/cpuinfo
df -h
free -m
ip -d link
uci show network
uci show firewall
opkg list-installed | grep -E 'ppp|luci|tcpdump'
dmesg | grep -i -E 'ppp|pppoe'
~~~

另外说明：

- 路由器型号、SoC/架构（ramips、ath79、ipq40xx、mt7621 等）、OpenWrt 版本。
- WAN 口是 <code>wan</code> 还是 <code>wan.100</code> 这样的 VLAN 子接口；是 DSA 还是旧 swconfig。
- 剩余闪存/内存；是否装了多拨、旁路由、Docker 等可能冲突的软件。
- 路由器是主路由还是 AP/旁路由；是否存在双层 NAT。

### 2.5 标准拨号测试结果

- Windows 自带 PPPoE 用编码用户名：成功/失败，错误码。
- OpenWrt 标准 pppd：成功/失败，完整 <code>logread</code>/<code>pppd</code> debug 日志。
- 如果失败，附上 <code>ip -d link show wan</code>、<code>uci show network</code>、<code>pppoe-discovery</code> 或 <code>tcpdump</code> 的输出。
- 这些信息比“再抓一次包”更能快速定位问题。

### 2.6 合规与安全

- 只使用**你本人的账号**，并先确认学校允许在路由器上使用/共享网络。
- 不要绕过计费、限速、配额、设备数限制，不要盗用他人账号。
- 公开项目里“解除热点分享限制”的部分可能违反校规，不建议照搬；本方案只解决“自己的账号在自己的路由器上正常拨号”。
- 抓包可能包含凭据：PAP 是明文密码，CHAP 也可能被离线分析。分享前脱敏，必要时改密码。
- 路由器上的密码是明文存储（UCI 默认 root 可读），不要暴露 LuCI 到公网，使用强密码。

---

## 3. 抓包判读与路线选择

| 抓包/现象 | 判断 | 对应方案 |
|---|---|---|
| 只有 0x8863/0x8864，LCP + PAP/CHAP + IPCP，无自定义标签 | 标准 PPPoE | <code>pppd + rp-pppoe.so</code>，只做账号编码/LuCI |
| CHAP Response 的 Name 与“账号 +4”一致 | 编码规则成立 | 用 ucode/JS 生成用户名即可 |
| 有 0x888e EAPOL，且发生在 PPPoE 之前 | 先 802.1X 再 PPPoE | wpa_supplicant（wired）+ PPPoE，两个阶段 |
| PADI 反复重发，没有 PADO | 二层不通/VLAN/AC 不回 | 查 VLAN、WAN 口、MAC、交换机 |
| PPPoE 成功但 IPCP 后立刻断 | 认证后检测/心跳/绑定 | 看私有报文、MAC、会话限制 |
| 有未知 PPP 协议号或固定间隔厂商报文 | 私有扩展 | 写 C pppd 插件或独立 daemon |
| 拿到的是 DHCP 地址，HTTP 跳转认证页 | Portal，不是 PPPoE | 用 Portal 协议客户端，不要套 PPPoE |
| 标准 pppd 在 CHAP 阶段失败，但用户名正确 | 密码变换/CHAP 算法/服务名不匹配 | 对照抓包，必要时插件 |

---

## 4. 推荐架构

### 4.1 路线 A：标准 PPPoE + LuCI 配置插件（最可能）

~~~text
LuCI (JS)
   │  rpcd / ucode
   ▼
UCI: /etc/config/srun  ──编码──►  UCI: /etc/config/network (wan)
                                      │
                                      ▼
                                  netifd
                                      │
                                      ▼
                         pppd + rp-pppoe.so
                                      │
                                      ▼
                         kernel pppoe/pppox → WAN 网卡
~~~

组成：

1. **luci-app-srun-pppoe**
   - 菜单：网络 → Srun PPPoE。
   - 输入：账号、密码、运营商/域名后缀、WAN 接口、VLAN、MTU、是否 IPv6。
   - 显示：连接状态、IPv4/IPv6、DNS、运行时长、最近错误、重连次数。
   - 按钮：连接/断开、重新拨号、查看日志（自动脱敏）。

2. **srun-pppoe 后端包**
   - <code>/etc/config/srun</code>：保存原始账号、域名后缀、接口选择。
   - <code>/usr/libexec/srun/encode.uc</code>：账号编码（见 6.1）。
   - <code>/etc/hotplug.d/iface/90-srun</code>：WAN up/down 时记录状态、触发必要动作。
   - 可选 <code>procd</code> 守护：只在标准 keepalive 不够时启用，避免和 netifd 抢着重拨。

3. **系统组件**
   - <code>ppp</code>、<code>ppp-mod-pppoe</code>、<code>kmod-pppoe</code>、<code>kmod-pppox</code>、<code>kmod-ppp</code>。
   - <code>netifd</code>、<code>firewall4</code>/<code>fw3</code>、<code>dnsmasq</code>。
   - LuCI 依赖：<code>luci-base</code>、<code>rpcd</code>、<code>ucode</code>（老固件可能用 Lua）。

工作流：

1. 用户在 LuCI 输入原始账号和密码。
2. 后端校验并编码用户名，写入 <code>network.wan.username</code>；密码只在用户填写时更新，避免空值覆盖。
3. <code>uci commit network</code>，<code>ubus call network reload</code> 或 <code>/etc/init.d/network reload</code>，再 <code>ifup wan</code>。
4. netifd 调 <code>pppd</code>，<code>pppd</code> 通过 <code>rp-pppoe.so</code> 完成 Discovery/LCP/CHAP/IPCP。
5. 状态页通过 <code>ubus call network.interface.wan status</code> 和 <code>logread</code> 展示结果。

优点：代码量小、稳定、随 OpenWrt 升级容易维护；PPPoE 的 LCP/CHAP/IPCP、MTU、IPv6、DNS、防火墙都由成熟组件处理。

### 4.2 路线 B：C 语言 pppd 插件（只有私有扩展才需要）

适用：标准 <code>pppd</code> 能发现/建立会话，但认证或保活需要厂商私有行为，例如：

- 自定义 LCP TLV 或 vendor-specific tag；
- 私有 PPP 协议号心跳；
- 特殊 CHAP/PAP 应答变换；
- 固定 <code>Service-Name</code>/<code>AC-Name</code>/<code>Host-Uniq</code> 行为，<code>pppd</code> 选项无法表达；先试 <code>rp_pppoe_service</code>/<code>rp_pppoe_ac</code> 选项，很多时候不必写插件。

做法：

- 写一个 <code>srun.so</code>，由 <code>pppd</code> 通过 <code>plugin srun.so</code> 加载。
- 用 pppd 插件 API 挂接 <code>pap_passwd_hook</code>、<code>chap_passwd_hook</code>、<code>chap_check_hook</code>、<code>ipcp_up_notifier</code>、<code>phasechange</code> 等回调。
- 私有心跳用 pppd 的 <code>timeout()</code>/<code>fsm_sdata()</code> 在 PPP 会话内发送。
- 必须用**目标固件同版本的 pppd 头文件/源码**编译，并声明 <code>char pppd_version[] = VERSION;</code>，否则 ABI 不匹配会崩溃。
- 如果私有帧在 PPPoE 之外（自定义 EtherType），<code>pppd</code> 无法直接发，需要 raw socket 协调，复杂度明显上升；这时再考虑独立 daemon。

优点：仍然复用 pppd 的会话管理、IPCP、IPv6、netifd 集成。
缺点：和 pppd 版本绑定，调试成本高。

### 4.3 路线 C：独立 PPPoE/PPP 协议栈（不推荐）

自己用 raw socket 实现 PADI/PADO/PADR/PADS、LCP、CHAP、IPCP、心跳、重连。语言可用 C/Go/Rust，但工作量和坑都很大：

- PPPoE 会话 ID、Host-Uniq、Service-Name 兼容；
- LCP 选项协商、MRU、magic number、认证协议；
- CHAP/MS-CHAPv2 状态机；
- IPCP/DNS/MTU；
- 与 netifd/防火墙/IPv6 的集成本身又是一套工程。

除非 pppd 完全无法扩展，否则不建议。多数“校园网插件”项目做到最后，都是 pppd 包装器，而不是完整协议栈。

---

## 5. 实现语言与选型

| 层次 | 推荐语言 | 原因 |
|---|---|---|
| LuCI 页面 | JavaScript（LuCI 客户端 JS） | OpenWrt 现代 LuCI 的标准做法，交互和表单方便 |
| 后端控制 | ucode（老固件可用 Lua） | OpenWrt 原生、体积小、能直接操作 UCI/ubus |
| 系统胶水 | POSIX shell | hotplug、ifup 钩子、日志采集足够 |
| 协议核心 | C | 可直接写 pppd 插件，体积小，ABI 可控 |
| 独立 daemon（备选） | Go | 静态编译、并发/定时器方便，适合快速原型；二进制约几 MB |
| 独立 daemon（备选） | Rust | 内存安全、解析严谨；OpenWrt 交叉编译链配置成本较高 |
| 不推荐 | Python/PyQt | 路由器 Flash/RAM 紧张，依赖重，启动慢；PyQt 只适合 Windows 端 |

**推荐组合：**

- 路线 A：**LuCI JS + ucode + shell**，零 C 代码。
- 路线 B：**LuCI JS + ucode + C pppd 插件**。
- 路线 C：**C 或 Go** 独立 daemon，但只作为最后手段。

构建方式：OpenWrt SDK，写 <code>Makefile</code>，用 <code>luci.mk</code> 打包 LuCI 应用；C 插件链接目标固件的 pppd 头文件；所有架构相关的二进制都交叉编译，不要直接把 x86 的 <code>.so</code> 丢进路由器。

## 6. 关键实现细节

### 6.1 用户名编码（历史线索，已被本次抓包否定）

> **不要直接使用下面的 `{SRUN2}` 规则。** 2026-11-04 的抓包显示当前 CHAP Name 是 `{S4}` 开头、含 CRLF 和 16 位十六进制的格式；下面代码只用于记录旧公开项目的思路。详见 [01-initial-protocol-analysis.md](../../research/captures/01-initial-protocol-analysis.md)。

公开 NCHU 旧项目的规则可以写成 ucode（仅适用于 ASCII 账号）：

~~~js
function encode_srun(account, realm) {
    let out = '{SRUN2}';
    for (let i = 0; i < length(account); i++)
        out += chr(ord(account, i) + 4);
    return out + '@' + realm;
}
~~~

注意：

- <code>+4</code> 不是加密，只是混淆；不要把它当安全机制。
- 账号里如果已经带 <code>@</code> 后缀，不要再拼一次。
- 结果可能包含 <code>{</code>、<code>|</code>、<code>:</code> 等字符，写入 UCI/命令时**必须正确引用**，不要用 <code>eval</code> 拼接 shell。
- 如果账号含中文或非 ASCII，<code>+4</code> 的语义不明确，必须先看抓包中的实际字节，不能想当然。
- 该公开仓库没有声明许可证，建议只把它当验证线索，自己按协议实现，不要整段复制。
- **更稳妥的做法**：如果抓包能看到 CHAP/PAP 的 Name 字段，直接把那个“实际发送的用户名”填进路由器，不必还原编码算法；算法变了也不影响。

### 6.2 UCI 配置示例

~~~uci
config srun 'main'
    option enabled '1'
    option interface 'wan'
    option account '2023xxxxxx'
    option realm 'stu.nchu.edu.cn'
    option encode '1'
    option auto_reconnect '1'
~~~

生成/更新的网络配置：

~~~uci
config interface 'wan'
    option proto 'pppoe'
    option device 'wan'
    option username '{SRUN2}...@stu.nchu.edu.cn'
    option password '......'
    option ipv6 'auto'
    option peerdns '1'
    option mtu '1492'
    option mru '1492'
~~~

如果 WAN 已存在，插件应**修改**现有 section，而不是新增一个同名 interface；修改前备份 <code>/etc/config/network</code>。

### 6.3 重连与保活

- 优先用 netifd/pppd 自带机制：<code>keepalive</code>、LCP echo（<code>lcp-echo-interval</code>/<code>lcp-echo-failure</code>，具体 UCI 名称以固件为准）。
- 不要写“每秒 ifup”的脚本，容易触发账号锁定或认证服务器限流。
- 建议退避：30s → 60s → 120s → 300s，上限 5 分钟；连续失败时在 LuCI 显示原因。
- 如果抓包证明有厂商私有心跳，才在 pppd 插件里做定时器；不要在 shell 里另起一个进程抢 PPP 会话。
- 记录最近 N 次错误，但日志中密码、完整用户名要脱敏。

### 6.4 安全

- LuCI 只给管理员访问；不要将 80/443 暴露到 WAN。
- UCI 中密码为明文，依赖 root 权限保护；不要备份到公开仓库。
- <code>pppd debug dump</code> 可能把 PAP 密码打进日志，生产环境关闭。
- 插件卸载/重置时清理密码和临时抓包。
- 不要在日志、崩溃报告、Git 提交里出现真实账号密码。

### 6.5 测试矩阵

| 场景 | 预期 |
|---|---|
| 冷启动 | 自动拨号，60 秒内拿到 IPv4 |
| 密码错误 | 明确报错，不无限重试 |
| 网线拔插 | 自动重连，退避合理 |
| PPPoE 服务器重启 | 会话恢复，IP/DNS 更新 |
| 空闲 30 分钟 | 不被踢下线；若有心跳，能复现 |
| IPv6 | 按学校支持情况拿到/不拿到地址，不阻塞 IPv4 |
| DNS | <code>peerdns</code> 生效，或静态 DNS 可用 |
| 多设备 NAT | 学校允许的前提下稳定 |
| 固件升级/保留配置 | 配置不丢，密码不丢 |
| 恢复出厂 | 不残留旧凭据 |

---

## 7. 建议的实施阶段

| 阶段 | 工作 | 完成标准 |
|---|---|---|
| 0 | Windows 内置 PPPoE + OpenWrt 标准 pppd 验证 | 明确“标准/私有”路线 |
| 1 | 抓包分析，确认用户名、认证协议、VLAN、心跳 | 写出一页协议结论 |
| 2 | 最小 shell 包：编码 + UCI + ifup | 路由器能拨号 |
| 3 | LuCI 页面、状态、日志脱敏 | 不输命令也能用 |
| 4 | 仅在需要时写 C pppd 插件 | 私有行为可复现 |
| 5 | 稳定性、安全、测试矩阵 | 冷启动/断线/重启均通过 |

粗略工作量：路线 A 约 1～3 天（熟悉 OpenWrt 的话），路线 B 约 1～2 周，路线 C 约 3～6 周；具体取决于抓包结论和固件环境。

### 7.1 建议的包结构

~~~text
openwrt-srun-pppoe/
├── Makefile
├── luasrc/                      # 老 LuCI 用 Lua 时
│   └── controller/srun.lua
├── htdocs/luci-static/resources/view/srun/
│   └── overview.js              # 新 LuCI 前端
├── ucode/
│   └── controller/srun.uc       # 新 LuCI 后端
├── root/
│   ├── etc/config/srun
│   ├── etc/uci-defaults/90-srun
│   ├── etc/hotplug.d/iface/90-srun
│   └── usr/libexec/srun/encode.uc
└── src/                         # 只有路线 B 才需要
    ├── Makefile
    └── srun-plugin.c
~~~

---

## 8. 你现在发我的“最小包”

- [ ] <code>success-coldboot.pcapng</code>（完整认证 + 联网后 60 秒）
- [ ] <code>success-idle-15min.pcapng</code>（看心跳）
- [ ] <code>fail-wrong-password.pcapng</code>
- [ ] <code>reconnect.pcapng</code>
- [ ] 填好的账号/网络信息表（2.1）
- [ ] Windows 内置 PPPoE 测试结果（成功/错误码）
- [ ] OpenWrt 标准 pppd 的完整 debug 日志
- [ ] 路由器型号/架构/OpenWrt 版本/<code>uci show network</code>
- [ ] 客户端名称/版本/日志（可选）
- [ ] 学校是否允许路由器/共享的确认

拿到这些后，先回答一个问题：**抓包里到底有没有非标准报文？**
如果没有，插件就是“账号编码 + LuCI + pppd 配置”，不需要写协议；如果有，再按私有报文的范围决定 pppd 插件还是独立 daemon。

---

## 9. 参考

- [NCHU-Srun-3K-PPPOE（第三方，未审计，仅作线索）](https://github.com/logan996007/NCHU-Srun-3K-PPPOE)
- [RFC 2516: PPP over Ethernet (PPPoE)](https://www.rfc-editor.org/rfc/rfc2516)
- [OpenWrt: PPPoE client configuration](https://openwrt.org/docs/guide-user/network/wan/wan_interface_protocols#protocol_pppoe)
- [OpenWrt: LuCI development](https://openwrt.org/docs/guide-developer/luci)
- [Wireshark: PPPoE display filters](https://www.wireshark.org/docs/dfref/p/pppoe.html)

> 最后提醒：校园网认证涉及学校网络管理规定。请只用于本人账号的合法接入，不要绕过计费、限速、配额或设备限制；如果学校不允许路由器共享，应停止该方案。
