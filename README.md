# NCHU Srun 校园网自动认证 · OpenWrt / LuCI

[![regression](https://github.com/shuai00115/NCHU_Network_Authentication/actions/workflows/tests.yml/badge.svg?branch=main)](https://github.com/shuai00115/NCHU_Network_Authentication/actions/workflows/tests.yml)

在 OpenWrt 路由器上自动完成 NCHU 校园网 Srun 的 PPPoE 拨号，并提供 LuCI 管理页面与 ipk 分发的完整方案。

**个人项目 · 2026.11–2026.12**  
**验证环境：Redmi AX3000 · OpenWrt 21.02.7 · ipq50xx · pppd 2.4.8 · CHAP-MD5**

> 仅用于本人账号的合法接入，不绕过计费、限速、配额或设备限制。

> **AI 辅助说明**：本项目在开发过程中使用了 AI 辅助编程（包括代码实现、协议分析整理与文档撰写）；功能结论以抓包证据、回归测试和真机验证为准。

## 项目亮点

- **协议分析**：抓包确认 Srun 使用标准 **PPPoE + CHAP-MD5**，不是私有协议。非标准点集中在 43 字节的 CHAP Name：真实 CRLF、5 位十六进制的本地时间 counter、固定的 16 位 token。
- **长期可用**：用 pppd wrapper 自动生成动态用户名；init.d 负责对时闸门、wrapper 自愈和拨号触发，解决无 RTC 冷启动 E2531、固件升级覆盖 `/usr/sbin/pppd` 等现场问题。
- **完整交付**：`srun-core` + `luci-app-srun` 两个 ipk、3 个 LuCI 页面（状态 / 配置 / 诊断）、14 项结构化诊断、7 个后端脚本，以及不依赖 OpenWrt SDK 的 Node.js ipk 打包器。
- **测试记录**：离线回归 **32 场景 / 170 断言**；真机验证记录与仍未验证的边界场景见 [阶段 1 交付总结](docs/07-stage1-luci-app-delivery.md)。

### 开发时间线

| 时间 | 里程碑 |
|---|---|
| 2026-11-04 | 抓包确认 PPPoE + CHAP-MD5，发现 token 固定且 counter 与时间相关 |
| 2026-11-21 | 校准 counter = 本地当天秒数 + 411 |
| 2026-11-30 | 路由器 pppd wrapper 方案首次自动认证成功 |
| 2026-12-06 | 完成对时闸门、自愈和校园服务兼容 |
| 2026-12-13 | LuCI 三页插件化、ipk 打包、32 场景回归测试 |

## 工作原理

抓包结论可以写成：

~~~text
标准 PPPoE + 标准 CHAP-MD5 + 一个特殊的 CHAP Name

CHAP Name = {S4}<counter:05x>\r\n<16 位 token>@stu.nchu.edu.cn
counter   = printf('%05x', 本地当天秒数 + 411)
~~~

几个实测结论：

- Name 中间是真实的 `0d 0a`（不是字面量），总长度 43 字节；
- counter 随本地时间变化：旧值或固定 `00000` 会返回 `E2531: User not found`；
- token 固定且敏感，仓库中只保留 `<TOKEN>` 占位符；
- wrapper 只负责生成 Name；CHAP-MD5、IPCP、IPv6CP 仍由标准 pppd 完成。

### 架构

~~~text
LuCI 状态 / 配置 / 诊断（客户端 JS）
          │ fs.exec
          ▼
  /usr/libexec/srun/*.sh
      ├─ status.sh / diag.sh  → 状态 JSON · 14 项检查 · 脱敏诊断包
      ├─ apply.sh             → /etc/srun.token | realm | offset | enabled | manual
      ├─ dial.sh / hangup.sh  → ifup / ifdown wan
      └─ relay.sh             → socat（TCP4→TCP6）+ dnsmasq address=
                    │
                    ▼
  /etc/init.d/srun ─→ 对时闸门 ─→ ifup wan ─→ pppd wrapper
                                                   │ 生成 43 字节 CHAP Name
                                                   ▼
                                             /usr/sbin/pppd.real
                                             CHAP-MD5 · IPCP · IPv6CP
~~~

### 主要模块

| 模块 | 职责 |
|---|---|
| [pppd wrapper](router/route-a/pppd-wrapper.sh) | 以 `/usr/sbin/pppd` 安装；读 `/etc/srun.*` 生成 CHAP Name，再从 UCI 读取密码并 `exec` `/usr/sbin/pppd.real` |
| [srun-core](package/srun-core/files/) | UCI schema、开机 `init.d`，以及 `lib` / `status` / `apply` / `dial` / `hangup` / `relay` / `diag` 7 个脚本 |
| [luci-app-srun](package/luci-app-srun/) | 状态、配置、诊断三页；token 只写不回显，状态判断全部在后端 Shell |
| [build-ipk.js](package/build-ipk.js) | 纯 Node.js 打包器，生成 `srun-core` / `luci-app-srun` 两个 ipk（OpenWrt 21.02 的 gzip tar 容器） |
| [回归测试](package/srun-core/test/README.md) | mock `uci` / `ifstatus` / `ip` 等命令，32 场景 / 170 断言，BusyBox `sh` 可跑 |
| [diag.sh](package/srun-core/files/usr/libexec/srun/diag.sh) | 14 项检查，`--text` 输出；`--bundle` 生成脱敏诊断包（不含 token 与完整 CHAP Name） |

## 快速开始

### 环境

- 已验证环境：**Redmi AX3000 / OpenWrt 21.02.7 / ipq50xx / pppd 2.4.8**；其他型号与固件未验证。
- 需要可 SSH 登录的路由器、可用的 PPPoE WAN，以及本人的 Srun token。
- 打包只需 Node.js；路由器运行侧不需要 Node.js、Python 或 OpenWrt SDK。
- 完整的 UCI 字段、前提和回滚步骤见 [package/README.md](package/README.md)。

### 1. 构建并安装 ipk

~~~powershell
node package/build-ipk.js
scp -O package/dist/*.ipk root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'opkg install /tmp/srun-core_*.ipk /tmp/luci-app-srun_*.ipk'
~~~

生成 `package/dist/` 下的两个 ipk；路由器地址不是 `192.168.1.1` 时请替换。`scp -O` 用于兼容 OpenWrt dropbear 的旧 SCP 协议。

### 2. LuCI 配置

打开 LuCI → **服务 → Srun 校园网认证 → 配置**，确认 token（16 位小写十六进制）、realm（默认 `stu.nchu.edu.cn`）与 counter_offset（默认 `411`）。保存后按提示决定是否重拨——**保存本身不会自动重拨**。

> `network.wan.username` 必须为空（由 wrapper 注入），`network.wan.password` 保留在 UCI；token 不写 UCI，只写 `/etc/srun.token`（权限 0600）。

### 3. 自检

~~~sh
/usr/libexec/srun/status.sh --text
/usr/libexec/srun/diag.sh --text
/etc/init.d/srun status
~~~

### 4. 回归测试

~~~sh
WORK=./.tmp-test sh package/srun-core/test/run.sh
~~~

需要 BusyBox；测试覆盖与用例清单见 [测试说明](package/srun-core/test/README.md)。

### 其他部署方式

- Windows 一键部署（直接放文件）：`powershell -ExecutionPolicy Bypass -File package\deploy.ps1 -Target root@192.168.1.1 -Part all -Check`
- 手工 `scp -O`、升级后恢复和回滚步骤见 [package/README.md](package/README.md) §3。
- `deploy.ps1` 直接覆盖文件，`opkg` 走包管理；**不要混用两种方式**。

## 仓库结构

~~~text
.
├── README.md                  # 公开版首页（本文件）
├── package/
│   ├── srun-core/             # 后端：UCI / init.d / 7 个脚本 / test
│   ├── luci-app-srun/         # 前端：3 个 LuCI 页面 + menu + ACL
│   ├── build-ipk.js           # Node.js ipk 打包器
│   └── deploy.ps1             # Windows 一键部署
├── router/
│   ├── route-a/               # pppd wrapper / 安装脚本（底层方案）
│   ├── manual-test/           # 手动 pppd 验证
│   ├── diagnostics/           # 一键诊断采集
│   └── v6relay/               # 早期 IPv4→IPv6 中继实现
├── captures/
│   ├── reports/               # 已脱敏的抓包分析报告
│   └── ...                    # 原始 pcap 与笔记只在本地，已 gitignore
├── docs/                      # 设计、交付、排障与完整项目手册
└── tools/windows-validation/  # Windows 历史验证工具
~~~

## 验证与已知限制

- 核心链路已在真机运行，并记录了 UI 三页、配置保存、中继与认证的验收；[阶段 1 交付总结](docs/07-stage1-luci-app-delivery.md) §6.2 仍列有 6 项待补测场景。
- 离线回归：32 场景 / 170 断言全过（BusyBox `sh`）。
- 已验证环境：Redmi AX3000 / OpenWrt 21.02.7 / pppd 2.4.8；换型号、换固件或换账号前请重新验证。
- **无 RTC**：冷启动时间未同步时 counter 会错；`init.d` 的 `require_time` 对时闸门默认最多等 15 分钟，时间同步前不拨号。
- **固件升级**：会覆盖 `/usr/sbin/pppd`，`pppd.real` 也可能过期。升级后执行 `rm -f /etc/srun/pppd.real && /etc/init.d/srun heal`。
- **跨午夜**：wrapper 当前直接 `printf %05x`，未做 `& 0xFFFFF` 掩码，跨午夜行为未实测。
- **IPv6 中继**：`relay.sh apply` 需手动执行，不自动开机启动；新增 IPv6-only 域名要手动加入；80 端口可能和 uhttpd 冲突，推荐只用 443。
- **打包**：Makefile 没有用 SDK 验证；当前用 `node package/build-ipk.js`。
- **阶段 2**：C pppd 插件（`srun-name.so`）只有设计，未实现；当前 Route A wrapper 已满足日常使用。
- 完整的踩坑记录与排错方法论见 [docs/06-pitfalls.md](docs/06-pitfalls.md)。

## 文档

| 文档 | 内容 |
|---|---|
| [package/README.md](package/README.md) | 安装 / UCI 配置 / 接口契约 / 升级与回滚 |
| [docs/07-stage1-luci-app-delivery.md](docs/07-stage1-luci-app-delivery.md) | 阶段 1 交付、接口、真机验证与运维 |
| [docs/04-ipv6-only-site-fix.md](docs/04-ipv6-only-site-fix.md) | IPv6-only 校园主站与 socat 中继 |
| [docs/05-campus-services-troubleshooting.md](docs/05-campus-services-troubleshooting.md) | 校园服务 DNS 重绑定 / IPv6 问题排查 |
| [docs/06-pitfalls.md](docs/06-pitfalls.md) | 踩坑记录与排错方法论 |
| [captures/README.md](captures/README.md) | 抓包索引与脱敏说明 |
| [docs/00-project-handbook.md](docs/00-project-handbook.md) | 完整项目手册（旧版 README，含时间线、详细设计与历史方案） |

## 安全

- 仓库不含真实 token、密码或原始抓包；文档中的账号标识、MAC、终端 IP、CHAP 原始字节已脱敏。
- `private/`、pcap 抓包、`.secrets/`、诊断日志、构建产物等已被 [.gitignore](.gitignore) 忽略；不要用 `git add -f` 或网页上传绕过。
- 不要公开 token、完整 CHAP Name、密码或 pcap；`diag.sh --bundle` 已做脱敏，但外发前仍建议自己检查。
- 仅用于本人账号合法接入；遵守学校网络使用规定。

## 许可证

本项目采用 [MIT License](LICENSE)。

---

<details>
<summary>English summary</summary>

An OpenWrt/LuCI toolkit for automatic NCHU Srun PPPoE authentication. Packet capture showed that login uses standard PPPoE + CHAP-MD5 with a 43-byte dynamic CHAP username: a time-based five-hex counter, a real CRLF, a 16-character token, and the realm. The project includes a pppd wrapper, an NTP time gate, a self-healing init script, a three-page LuCI app (status / config / diagnostics), IPv4→IPv6 relay support, ipk packaging with Node.js (no SDK), and a 32-scenario / 170-assertion offline regression suite. Tested on Redmi AX3000 with OpenWrt 21.02.7. Development note: AI-assisted programming was used for implementation, protocol-analysis notes and documentation; functional claims were checked against packet captures, regression tests and on-device validation. For personal, legitimate campus network access only.

</details>
