# NCHU Srun 校园网 OpenWrt 认证项目 —— 完整项目手册

> 存档说明：这是公开版 README 之前的完整 README（已脱敏），保留开发时间线、详细设计、排障、历史方案与阶段 2 设计。新读者请先看 [公开版 README](../README.md)。

> 状态：**已成功工作并持久化**（2026-11-30 首次成功，2026-12-06 完成加固，2026-12-13 完成插件化 + ipk 打包）。  
> 环境：Redmi AX3000 / OpenWrt 21.02.7 / ipq50xx / pppd 2.4.8 / CHAP-MD5。  
> 当前方案：**Route A pppd wrapper** + <code>/etc/init.d/srun</code>（自愈 + 对时闸门 + 手动/自动拨号）  
> **+ luci-app-srun / srun-core 插件**（LuCI 状态 / 配置 / 诊断三页 + ipk 分发）。  
> 校园服务：IPv6-only 主站由 socat 中继兜底，校内 10.1.x 系统由 dnsmasq 白名单放行。  
> 阶段 2（C pppd 插件）：**非必需**，方案与提示词已备好，见 [阶段 2 提示词](08-stage2-c-plugin-prompt.md)。

---

## 0. 一句话结论

这不是私有 PPPoE 协议，而是：

~~~text
标准 PPPoE
  + 标准 CHAP-MD5
  + 一个带 CRLF 的 S4 用户名
  + IPCP / IPv6CP
~~~

用户名格式：

~~~text
{S4}<counter:05x>\r\n<STATIC_TOKEN>@stu.nchu.edu.cn
~~~

counter：

~~~text
counter = (本地 H*3600 + M*60 + S + 411) & 0xFFFFF
~~~

关键点：

- 16 位 token 固定；
- 服务器会校验 counter；
- 旧 counter / 固定 00000 会返回 E2531: User not found；
- 当前时间 counter 才能成功；
- Windows 自带 PPPoE 也能发送完整 CRLF Name，已实测。

---

## 0.1 项目时间线

| 时间 | 阶段 | 结果 |
|---|---|---|
| 2026-11-04 | 最初构思 + 抓包01/02/03 | 确认标准 PPPoE、CHAP-MD5、S4 用户名；发现 token 固定、counter 时间相关 |
| 2026-11-09 | 早期方案/工具 | 讨论 LuCI、pppd、账号编码；旧 {SRUN2}+4 假设被否定 |
| 2026-11-21 | 抓包04 + Windows 验证 | counter 校准为“本地时间 + 411”；Windows 能发完整 CRLF；fixed/旧值失败 |
| 2026-11-28 | Windows 成功包（文件名“认证失败”） | 实际 CHAP Success；证明账号/密码/token/counter 都正确 |
| 2026-11-30 | 路由器手动 pppd + Route A | 手动认证成功；Route A wrapper 自动拨号成功并上网 |
| 2026-12-01 | 项目整理 | captures/docs/router/tools/private 目录化；补充 README 和 C 插件方案 |
| 2026-12-06 | 持久化 + 校园服务打通 | 新增 <code>/etc/init.d/srun</code>（自愈/对时闸门/手动模式）；定位并解决主站 IPv6-only、校内系统 DNS 重绑定保护、客户端 IPv6 过滤驱动三个独立问题；输出 docs/04、05、06 |
| 2026-12-13 | 阶段 1：插件化 | LuCI 三页（状态/配置/诊断）+ shell 后端（status/apply/dial/hangup/relay/diag）；UCI schema + <code>90_srun</code> 零配置迁移；离线回归 32 场景 / 170 断言全过；真机验收通过 |
| 2026-12-13 | ipk 分发 | <code>package/build-ipk.js</code>（Node，不需要 SDK）打两个纯脚本包；真机 <code>opkg install</code> 成功 |
| 2026-12-13 | 三个环境坑 | 21.02.7 的 ipk 是 **tar.gz 容器**不是 ar；冷启动无 RTC → E2531 + 多触发源重试风暴；uhttpd 占 0.0.0.0:80 → 访问校内站点跳 LuCI |

## 0.2 从最初构想到落地

### 最初的三个假设

1. Windows 客户端可能用了私有 PPPoE 协议；
2. 可能需要自己写 PADI/PADO、LCP、CHAP；
3. 账号可能只是简单编码。

公开 NCHU 旧项目曾给出：

~~~text
{SRUN2} + 每个字符 +4 + @realm
~~~

实际抓包证明当前不是这样：

- 前缀是 <code>{S4}</code>；
- Name 中间有真实 CRLF；
- 还有 16 位固定 token；
- 不是简单字符位移。

### 关键转折

1. 抓包证明底层是标准 PPPoE + CHAP-MD5；
2. 抓包04 证明 counter 是本地时间 + 411；
3. Windows 测试证明服务器确实校验 counter；
4. 路由器手动 pppd 证明 pppd 2.4.8 能发送 CRLF Name；
5. Route A wrapper 把动态用户名自动化，最终成功上网。

### 走过的弯路/经验

- <code>ifdown wan</code> 会把 eth0 置为 admin down，pppd 会报 Network is down；
- 解决：pppd 前执行 <code>ip link set eth0 up</code>；
- BusyBox 可能没有 <code>stty</code>，密码输入要 fallback；
- 没有 RTC，时间不对时 counter 会错，认证会 E2531；
- 固定 counter 或旧 counter 都不可用；
- Windows 文件名“认证失败”的那份包，实际是成功包。

---

## 1. 已经验证的事情

### 1.1 协议

- PPPoE Discovery：PADI/PADO/PADR/PADS 正常；
- LCP：CHAP-MD5；
- CHAP：Name 43 字节，含真实 CRLF；
- Server Success：Welcome to use this device；
- IPCP：客户端 IP 10.31.x.x，BRAS 10.31.0.1，DNS 10.1.1.1；
- IPv6CP 正常；
- 没有发现 VLAN、802.1X 或 Portal。

### 1.2 Windows 侧

- Windows 自带 PPPoE 能原样发送 43 字节 Name；
- timeofday 当前 counter 成功；
- 固定 00000、21 分钟前旧 counter 均失败（E2531/691）。

### 1.3 路由器侧

- 手动 pppd 2.4.8 认证成功；
- CHAP Success，拿到 IP，IPv6CP 正常；
- 已用 Route A wrapper 自动生成用户名并通过认证；
- 路由器 MAC 被服务器接受。

---

## 2. 当前工作配置

### 2.1 网络

- WAN：eth0，proto=pppoe；
- network.wan.username 为空（必须为空，wrapper 注入）；
- network.wan.password 保存在 UCI；
- ipv6=auto，peerdns=1，keepalive=10 3，mtu=1492；
- network.wan6 已禁用，IPv6 交给 PPPoE；
- wwan 是手机热点，用于 NTP/备用上网；
- 局域网 192.168.1.1。

### 2.2 路由器的 Srun 文件

- /etc/srun.token：16 位 token，chmod 600；
- /etc/srun.realm：stu.nchu.edu.cn；
- /etc/srun.offset：411；
- /etc/srun.enabled：启用 wrapper 的标志；
- /usr/sbin/pppd：Route A wrapper；
- /usr/sbin/pppd.real：原 pppd 2.4.8；
- /etc/srun/pppd-wrapper.sh：wrapper 的持久化副本（/usr/sbin/pppd 被覆盖后可自愈）；
- /etc/init.d/srun：开机自愈 + 对时闸门 + 拨号控制（见 2.5）。

### 2.3 时间

- 路由器没有 RTC；
- 当前时间靠手机热点 wwan + NTP；
- 冷启动时如果时间未同步，counter 会错，认证会失败；
- 已加固：<code>/etc/init.d/srun</code> 会等系统时间同步到 2025 年之后再 <code>ifup wan</code>
  （配合 <code>network.wan.auto='0'</code>），最多等 15 分钟。

### 2.4 Route A 落地过程

1. 先把 WAN 改成 PPPoE，username 留空，password 留在 UCI；
2. 手动 pppd 验证：
   - <code>ifdown wan</code> 后 eth0 被置 down；
   - 加 <code>ip link set eth0 up</code> 后 PADI/PADO 正常；
   - CHAP Success，拿到 10.31.x.x；
3. 写 <code>pppd-wrapper.sh</code>：
   - 备份原 pppd 为 <code>/usr/sbin/pppd.real</code>；
   - wrapper 安装为 <code>/usr/sbin/pppd</code>；
   - 检测到 <code>rp-pppoe.so</code> 时，读取 token/realm/offset；
   - 用当前时间生成 43 字节 Name；
   - 从 UCI 读取 <code>network.wan.password</code>；
   - <code>exec pppd.real ... user "$NAME" password "$PASSWORD"</code>；
4. 配置 <code>wan6.disabled=1</code>，IPv6 交给 PPPoE；
5. <code>ifup wan</code>，CHAP Success，正常上网。

当前 Route A 文件：

- [router/route-a/README.md](../router/route-a/README.md)
- [router/route-a/pppd-wrapper.sh](../router/route-a/pppd-wrapper.sh)
- [router/route-a/install.sh](../router/route-a/install.sh)

关键设计：

- <code>network.wan.username</code> 必须为空，避免 ppp.sh 自己传 user/password；
- wrapper 追加 user/password 到 pppd 参数末尾；
- pppd 使用最后一个 user/password；
- 密码仍在 UCI，wrapper 读取；
- 原 pppd 负责 CHAP-MD5、IPCP、IPv6CP。

### 2.5 运行期加固与校园服务兼容（2026-12-06）

Route A 本身能拨号，但**重启/升级后会失效**，且**部分校内站点打不开**。已做如下加固：

#### 持久化（认证脚本不再依赖手工状态）

| 项目 | 手段 |
|---|---|
| wrapper 被固件升级覆盖 | <code>/etc/srun/pppd-wrapper.sh</code> 保留副本，<code>/etc/init.d/srun</code> 开机检查并自动重装 |
| 无 RTC 导致 E2531 | 同上脚本等时间同步到 2025 年后再拨号，最多等 15 分钟 |
| 拨号时机 | <code>network.wan.auto='0'</code>，由 init 脚本在对时完成后 <code>ifup wan</code> |

安装：把 <code>srun.init</code> 与 <code>pppd-wrapper.sh</code> 一起放进路由器的 <code>router/route-a/</code> 目录后执行 <code>sh install.sh</code>。

运维命令：

~~~sh
/etc/init.d/srun status     # 查看 wrapper / 时间 / 会话状态
/etc/init.d/srun heal       # 立即检查并修复 wrapper
/etc/init.d/srun restart    # 重新走一遍"对时 -> 拨号"
~~~

#### 校园服务兼容

| 站点 | 问题 | 解法 |
|---|---|---|
| www.nchu.edu.cn | 只有 AAAA，本固件无法做 IPv6 NAT | socat 中继（IPv4 → IPv6） |
| 教务 / OA / 门户 / SSO | 解析到 10.1.x 私网，被 dnsmasq 重绑定保护拦截 | <code>rebind_domain='nchu.edu.cn'</code> |
| PC 上双栈站点打不开 | 客户端过滤驱动破坏 IPv6 数据路径 | 关闭 LAN IPv6 分发（<code>ra='disabled'</code>） |

完整分析与证据见 [docs/05-campus-services-troubleshooting.md](05-campus-services-troubleshooting.md)，
IPv6-only 站点的专项分析见 [docs/04-ipv6-only-site-fix.md](04-ipv6-only-site-fix.md)。


### 2.6 插件化：luci-app-srun + srun-core（2026-12-13）

保留 Route A 不变，把整套方案做成了可分发的 OpenWrt 应用（交接文档见 [docs/07-stage1-luci-app-delivery.md](07-stage1-luci-app-delivery.md)）：

| 组件 | 内容 |
|---|---|
| 后端 `srun-core` | `etc/config/srun`（UCI schema）· `90_srun`（幂等迁移）· `init.d/srun`（读 UCI 的自愈 + 对时闸门 + 拨号时机）· `libexec/srun/` 下 7 个脚本：lib、status、apply、dial、hangup、relay、diag |
| 前端 `luci-app-srun` | 状态页 / 配置页 / 诊断页（纯客户端 JS，`fs.exec` 调脚本；所有状态判断在后端）· 菜单 `menu.d` · 权限 `rpcd/acl.d` |
| 打包 | `package/build-ipk.js`（Node，**不需要 SDK**）→ `package/dist/*.ipk`（`Architecture: all`，两个包） |

**四条链路**

| 链路 | 流程 |
|---|---|
| 保存 | `form.Map.save()` → `apply.sh --commit`（在路由器上 `uci commit` + 写 `/etc/srun.*`）→ 弹「保存成功」并询问是否重拨。**保存不自动重拨**；token 只写不回显、留空=不改、chmod 600、不落 UCI |
| 拨号 | 开机 `init.d`（`autodial=1`）或手动 `dial.sh` → 闸门（已在线 / wrapper / token / 对时）→ `ifup wan` → wrapper 生成 43 字节 Name |
| 中继 | `relay.sh apply`：别名 IP + socat（TCP4→TCP6）+ dnsmasq `address=`。**需要手动执行**，保存配置不会自动下发 |
| 诊断 | `diag.sh` 14 项检查（wrapper / token / Name 长度 / 时间 / UCI↔运行期 / WAN / rebind / 中继逐域名 / 开机自启 / 失败日志…）+ `--text` + `--bundle` 脱敏包 |

**状态机**（`status.sh` 的 `state`，状态灯唯一依据）：`connected` / `dialing` / `unauth` / `time_wait` /
`unconfigured` / `disabled` / `broken`。

**三种安装方式**（详解见 [package/README.md](../package/README.md) §3）

| 方式 | 用法 | 适合 |
|---|---|---|
| **ipk + opkg**（推荐长期） | `node package/build-ipk.js` → `scp -O package/dist/*.ipk root@192.168.1.1:/tmp/` → `opkg install …` | 正式使用、可回滚、可升级 |
| `deploy.ps1` | `powershell -ExecutionPolicy Bypass -File package\deploy.ps1 -Target root@192.168.1.1 -Part all -Check` | Windows 开发调试（17 个文件、2 次密码） |
| 手工 `scp -O` | 见 [package/README.md](../package/README.md) §3.2 | 应急 |

> ⚠️ **别混用**两种方式：opkg 记录文件清单，`deploy.ps1` 直接覆盖会让清单脱节。
> 另外 ipk 是 **tar.gz 容器**（`gzip(tar(./debian-binary, ./data.tar.gz, ./control.tar.gz))`），
> 不是 Debian 的 `ar`——21.02.7 的 opkg 只认前者（见 §6 第 13 条）。

**回归测试**（busybox 即可，路由器上也能跑）：`sh package/srun-core/test/run.sh` → 当前 **32 场景 / 170 断言**。

### 2.7 排障入口（再遇到问题先看这里）

~~~sh
/usr/libexec/srun/diag.sh --text        # 14 项检查，一眼看坏在哪层
/usr/libexec/srun/status.sh --text      # 状态机 state
/usr/libexec/srun/diag.sh --bundle      # 生成脱敏诊断包（打印路径）
~~~

完整分诊表见 [docs/07 §7.5 一页纸排障](07-stage1-luci-app-delivery.md)，常见坑见
[docs/06-pitfalls.md](06-pitfalls.md)。

---

## 3. 目录与文件地图

### 目录结构

~~~text
NCHU_Network_Authentication/
├── README.md
├── .gitignore
├── captures/
│   ├── README.md
│   ├── pcaps/
│   │   ├── 01-original-2026-11-04.pcapng
│   │   ├── 02-second-success-2026-11-04.pcapng
│   │   ├── 03-wrong-then-correct-2026-11-04.pcapng
│   │   ├── 04-fresh-2026-11-21.pcapng
│   │   ├── 05-windows-success-2026-11-28.pcapng
│   │   └── windows/
│   ├── reports/
│   │   ├── 01-initial-protocol-analysis.md
│   │   ├── 02-windows-validation.md
│   │   ├── 03-windows-success-2026-11-28.md
│   │   └── 04-windows-test-results.md
│   └── notes/
├── docs/
│   ├── C-PPPD-PLUGIN-PLAN.md
│   ├── 03-openwrt-roadmap.md
│   ├── 04-ipv6-only-site-fix.md
│   ├── 05-campus-services-troubleshooting.md
│   ├── 06-pitfalls.md
│   ├── 07-stage1-luci-app-delivery.md   # 阶段 1 交付总结 + 运维 + 一页纸排障
│   ├── 08-stage2-c-plugin-prompt.md     # 阶段 2（C 插件）提示词
│   └── history/00-initial-plan.md
├── package/                 # 阶段 1 插件：luci-app-srun + srun-core
│   ├── README.md            # 插件主文档（安装 / UCI / 接口 / 坑 / 升级须知）
│   ├── build-ipk.js         # 无 SDK 打包器（Node）→ dist/*.ipk
│   ├── deploy.ps1           # Windows 一键推送（scp -O + 远端安装）
│   ├── dist/                # 构建产物（已 .gitignore）
│   ├── luci-app-srun/       # 前端：htdocs（3 页 JS）+ root（menu.d / acl.d）+ Makefile
│   └── srun-core/           # 后端：files（UCI / init.d / 7 个脚本）+ test（32 场景 / 170 断言）+ Makefile
├── router/
│   ├── route-a/            # pppd wrapper + 持久化自愈（srun.init）
│   ├── manual-test/
│   ├── diagnostics/        # 一键诊断采集脚本
│   └── v6relay/            # IPv4 -> IPv6 中继自动配置
├── tools/
│   └── windows-validation/
└── private/        # 敏感，不要公开
~~~

### 当前工作实现（优先看）

- [插件主文档 package/README.md](../package/README.md) ← **日常安装 / 配置 / 升级看它**
- [阶段 1 交付总结（含运维与排障）](07-stage1-luci-app-delivery.md)
- [LuCI 前端](../package/luci-app-srun/htdocs/luci-static/resources/view/srun/)
- [后端脚本](../package/srun-core/files/usr/libexec/srun/)
- [回归测试](../package/srun-core/test/README.md)
- [Route A 说明](../router/route-a/README.md)（底层原理，仍然有效）
- [pppd wrapper](../router/route-a/pppd-wrapper.sh)
- [安装脚本](../router/route-a/install.sh)（旧方案，已被插件取代）
- [手动 pppd 验证](../router/manual-test/README.md)
- [手动测试脚本](../router/manual-test/manual-pppoe-test.sh)

### 协议与抓包分析

- [captures 索引](../captures/README.md)
- [01 初始协议分析](../captures/reports/01-initial-protocol-analysis.md)
- [02 Windows 验证与 counter](../captures/reports/02-windows-validation.md)
- [03 Windows 11-28 成功包分析](../captures/reports/03-windows-success-2026-11-28.md)
  - 文件名虽然叫“认证失败”，但报告结论是 CHAP 成功；这是 Windows PC 的会话，不是路由器失败。
- [04 Windows 测试结果汇总](../captures/reports/04-windows-test-results.md)

### Windows 验证工具（历史）

- [Windows 测试说明](../tools/windows-validation/README.md)
- [测试脚本](../tools/windows-validation/Test-SrunPppoe.ps1)
- [Name 提取器](../tools/windows-validation/extract-name.py)

### 抓包文件（captures/pcaps）

- captures/pcaps/01-original-2026-11-04.pcapng：最早完整流程；
- captures/pcaps/02-second-success-2026-11-04.pcapng：第二次成功；
- captures/pcaps/03-wrong-then-correct-2026-11-04.pcapng：错误密码→正确密码；
- captures/pcaps/04-fresh-2026-11-21.pcapng：2026-11-21 新鲜成功；
- captures/pcaps/05-windows-success-2026-11-28.pcapng：实际成功的 Windows 会话；
- captures/pcaps/windows/*.pcapng：Windows 测试抓包。

### 历史/初始方案

- [最早的 OpenWrt 总体方案（历史）](history/00-initial-plan.md)
- [OpenWrt 路线图](03-openwrt-roadmap.md)

### 文档与下一步

- [插件主文档](../package/README.md) ← **安装 / 配置 / 升级 / UCI 契约**
- [阶段 1 交付总结 + 运维 + 一页纸排障](07-stage1-luci-app-delivery.md)
- [阶段 2 提示词：C pppd 插件](08-stage2-c-plugin-prompt.md) ← 可选，非必需
- [插件方案：ipk + LuCI 图形化](C-PPPD-PLUGIN-PLAN.md)（阶段 1 已按它落地）
- [IPv6-only 站点专项分析](04-ipv6-only-site-fix.md)
- [校园服务兼容排查记录](05-campus-services-troubleshooting.md)
- [踩坑记录与排错方法论](06-pitfalls.md) ← **再遇到问题先看这个**

### 敏感文件（不要公开）

- private/CHAP-token.txt
- tools/windows-validation/.secrets/
- captures/pcaps/ 下所有 .pcapng
- captures/notes/
- /etc/srun.token（路由器上）

> 这些文件含 token/账号/抓包信息，不要上传到公开仓库、论坛或截图里。

---

## 4. 备份与恢复

路由器上的关键备份：

- /root/network.bak：切换到 PPPoE 前的网络配置；
- /usr/sbin/pppd.real：原 pppd；
- /etc/config/network 当前工作配置。

恢复 DHCP WAN：

~~~sh
mv /usr/sbin/pppd.real /usr/sbin/pppd
rm -f /etc/srun.enabled
cp /root/network.bak /etc/config/network
uci commit network
ifup wan
ifup wan6
~~~

恢复前确认：

~~~sh
ifstatus wan
ps | grep pppd
date
~~~

### 4.1 临时停止 / 重新连接

临时退出校园网：

~~~sh
ifdown wan
~~~

确认：

~~~sh
ifstatus wan
ps | grep pppd
ip addr show ppp0
~~~

下次连接前先确认时间：

~~~sh
date
ifup wan
~~~

不想重启自动连接：

~~~sh
uci set network.wan.auto='0'
uci commit network
ifdown wan
~~~

以后手动 <code>ifup wan</code> 即可。

---

## 5. 阶段 2（可选）：C pppd 插件

阶段 1 完成后，C 插件**不再是「下一步主线」**——Route A wrapper 已经稳定工作，而且多一份
「别把认证搞挂」的保险。只有你会频繁升级固件 / `opkg upgrade ppp` 时才值得做（升级后 wrapper
需要自愈，`pppd.real` 也可能过期）。

如果要做：

- 不替换 `/usr/sbin/pppd`，由 pppd 动态加载 `srun-name.so`；
- 插件在 `phasechange` 的 `PHASE_ESTABLISH` 时设置 pppd 的 `user` 全局变量（CHAP Name）；
- 其余 CHAP / IPCP / IPv6CP 继续由 pppd 处理；
- **硬前提**：需要与固件同版本（ppp 2.4.8）的 OpenWrt SDK 头和 ABI，否则 pppd 直接起不来。

详细方案：[docs/C-PPPD-PLUGIN-PLAN.md](C-PPPD-PLUGIN-PLAN.md)；
可直接粘贴给新对话的提示词：[docs/08-stage2-c-plugin-prompt.md](08-stage2-c-plugin-prompt.md)。

建议顺序：先保留当前 Route A 确保能上网 → 备份 pppd / network / UCI → 用同版本 SDK 编译 →
换回原 pppd + 装插件 → 验收 → 失败随时回滚 Route A。

---

## 6. 已知限制/风险

1. 没有 RTC：冷启动时间不对会 E2531；
2. 手机热点/NTP 必须在拨号前完成对时；
3. 固件升级可能覆盖 wrapper；
4. token 固定但敏感；换账号可能需要重新抓包；
5. 跨午夜 counter 是否回绕还没有实测；
6. 路由器 MAC 与 Windows 不同但已被接受；换设备/换网口仍需测试；
7. 学校政策：只用于本人账号合法接入，不绕过计费/限速/配额/设备限制；
8. 校级主站 www.nchu.edu.cn 只有 AAAA，本固件无法做 IPv6 NAT，靠 socat 中继兜底；
9. 校内业务系统（教务/OA/门户/SSO）解析到 10.1.x 私网，必须保留 dnsmasq 的 rebind_domain 白名单；
10. 深信服等客户端的 NDIS 过滤驱动会破坏 IPv6 数据路径，因此 LAN 侧 IPv6 分发已关闭；
11. socat 中继**不会开机自启**：需要手动 `relay.sh apply`（保存配置不会自动下发）；旧的 `router/v6relay` 是历史实现；
12. 新增 IPv6-only 校内站点时，需要手动加入中继列表（无法自动发现）；
13. **ipk 容器格式**：21.02.7 的 opkg 只认 `gzip(tar(./debian-binary, ./data.tar.gz, ./control.tar.gz))`，
    传统的 Debian `ar` 归档会报 `pkg_init_from_file: Malformed package file`。用 `head -c2 x.ipk | od -An -tx1`
    应看到 `1f 8b`；统一用 `package/build-ipk.js` 打包；
14. **中继 80 端口与 uhttpd 冲突**：uhttpd 默认绑 `0.0.0.0:80`，socat 绑不上 `192.168.1.53:80`，症状是访问
    `http://<中继域名>` **打开 LuCI**（`https://` 正常）。修法：把 uhttpd 只绑 LAN 网关
    （`uci set uhttpd.main.listen_http="$(uci get network.lan.ipaddr):80"` 后 restart），再 `relay.sh apply`。
    **只从 `relay_ports` 去掉 80 解决不了跳转**；
15. **冷启动 E2531 风暴**：无 RTC + 时间未同步时拨号 → E2531；此时不要叠加触发源——netifd 的
    `wan.auto=1` / keepalive、守护脚本、手动拨号同时来会抢 PPP unit（`Couldn't attach to PPP unit 0`），
    连打还会让 BRAS 暂时不回应 PADO。**只保留一个拨号触发源**（`network.wan.auto='0'`），失败后停 3~5 分钟；
16. **`Makefile` 未验证**（没有 SDK）；当前分发请用 `build-ipk.js`；
17. **固件升级后 `pppd.real` 可能过期**：`rm -f /etc/srun/pppd.real && /etc/init.d/srun heal`（诊断会实测 `pppd.real --version` 并提示）。

> 以上每一条的**现象、根因、正确做法、诊断命令**都登记在
> [docs/06-pitfalls.md](06-pitfalls.md)，排障前先翻它。

---

## 7. 安全

- 不要公开 token、CHAP Name、密码、pcap；
- 不要把 tools/windows-validation/.secrets、private/CHAP-token.txt 提交到 Git；
- 路由器密码和 UCI 配置仅 root 可读；
- 测试失败不要连续重试，避免账号限制；
- 插件里 token 只写不回显、留空=不改、`chmod 600`、**不落 UCI**；诊断包 `--bundle` 已做二次脱敏；
- `diag.sh --bundle` 生成的包仍建议先自己看一眼再外发。
