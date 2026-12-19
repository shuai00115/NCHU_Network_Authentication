# NCHU Srun 校园网自动认证 · OpenWrt / LuCI

[![regression](https://github.com/shuai00115/NCHU_Network_Authentication/actions/workflows/tests.yml/badge.svg?branch=main)](https://github.com/shuai00115/NCHU_Network_Authentication/actions/workflows/tests.yml)

在 OpenWrt 路由器上自动完成 NCHU 校园网 Srun 的 PPPoE 拨号，并提供 LuCI 管理页面与 ipk 分发。

**个人项目 · 2026.11–2026.12**  
**验证环境：Redmi AX3000 · OpenWrt 21.02.7 · ipq50xx · pppd 2.4.8 · CHAP-MD5**

> 仅用于本人账号的合法接入，不绕过计费、限速、配额或设备限制。

> **AI 辅助说明**：本项目使用 AI 辅助编程（实现、协议分析整理与文档撰写）；功能结论以证据、回归测试和真机验证为准。

> **2026-12-18 协议模型更正（已应用到实现）**：此前把 CHAP Name 中的 16 位十六进制称为“固定 token”、把 411 当作常量，都是误判。[逆向分析与重构依据](docs/09-windows-client-analysis-and-refactor.md) 确认：它是 **原始账号本地部分** 派生的 encoded 值，byte_sum 也随账号改变，counter 不补零、不掩码，也不要求 43 字节。重构后的现行实现使用 account + identity + 共享 codec；旧文档里相关段落均已标注为历史记录。

## 项目亮点

- **协议分析**：抓包确认标准 **PPPoE + CHAP-MD5**；非标准点只有 CHAP Name，且它是按账号、身份、本地时间动态派生的。
- **单一编码器**：`/usr/libexec/srun/codec.sh` 是唯一实现；wrapper、状态、诊断、迁移和测试共用它，没有第二份公式。
- **可回滚迁移**：旧 token/offset 现场在用户明确确认前保持旧 wrapper 与旧文件不动；确认后先备份再切换，可用 `migrate.sh --rollback` 恢复。
- **长期运行**：保留 pppd wrapper、对时闸门和 wrapper 自愈；无 RTC 时不靠年份单一条件判断时间可信。
- **完整交付**：`srun-core` + `luci-app-srun`、状态/配置/诊断三页、14 项诊断、脱敏诊断包、Node.js ipk 打包器。
- **离线回归**：主套件 **39 场景 / 272 断言**，另有 codec 61、wrapper 39、迁移/回滚 94 断言；合计 **466 断言通过**（Windows BusyBox 离线环境实际运行）。用户现场反馈新 account 模型已安装、正常使用；低位 counter 窗口（01:01:25～18:05:24）等边界仍待专门复验。

### 开发时间线

| 时间 | 里程碑 |
|---|---|
| 2026-11-04 | 抓包确认 PPPoE + CHAP-MD5，发现旧解释中的 token 固定、counter 与时间相关 |
| 2026-11-21 | 校准 counter = 本地当天秒数 + 411（当时账户的 byte_sum，仅对该账号成立） |
| 2026-11-30 | 路由器 pppd wrapper 方案首次自动认证成功 |
| 2026-12-06 | 对时闸门、自愈和校园服务兼容 |
| 2026-12-13 | LuCI 三页、ipk 打包、32 场景 / 170 断言离线回归 |
| 2026-12-18 | 改为 account + identity 动态派生；单 codec、显式迁移、动态长度，更新回归为 466 断言 |

## 工作原理

```text
account = 原始账号的本地部分（不含 @realm）
identity = student | teacher | other
realm = realm_override（高级覆盖，可空）或 codec 按 identity 映射

byte_sum = account 各字节和
encoded  = account 每个字节 +4 后转两位小写十六进制
counter  = printf("%x", 本地当天秒数 + byte_sum)   # 不补零、不掩码
CHAP Name = "{S4}" + counter + 真实CRLF + encoded + "@" + realm
```

- 以 docs/09 §2.1 与 §2.5 为准。合成向量：`20230001@stu.nchu.edu.cn` 在 `01:02:03` → counter `1013`、encoded `3634363734343435`、42 字节；同账号 `18:05:44` → `10000`、43 字节。
- 身份映射（只由 codec 维护）：student → `stu.nchu.edu.cn`，teacher → `nchu.edu.cn`，other → `tmp`。
- 时间固定按校园时区 `Asia/Shanghai`（POSIX `CST-8`）单次采样；路由器全局时区不影响编码。
- 输入只接受安全可打印 ASCII 本地账号；拒绝空白、控制字符、非 ASCII、`@`、`#`。这是有意比 DLL 更严格的输入契约，不声称支持任意 Unicode/分隔符写法。
- 动态长度：`4 + len(counter) + 2 + 2*len(account字节) + 1 + len(realm)`。不再有 43 字节或固定 16 位 hex 的硬校验。

### 架构

```text
LuCI 状态 / 配置 / 诊断（客户端 JS）
          │ fs.exec
          ▼
  /usr/libexec/srun/*.sh
      ├─ status.sh / diag.sh  → 状态 JSON · 14 项检查 · 脱敏诊断包
      ├─ apply.sh             → UCI → /etc/srun.account | .identity | .realm | enabled | manual
      ├─ migrate.sh           → 旧 token/offset 的 --check / --confirm / --rollback
      ├─ dial.sh / hangup.sh  → ifup / ifdown wan
      ├─ codec.sh             → 唯一账号编码器（被 wrapper/lib/status/diag/测试调用）
      └─ relay.sh             → socat（TCP4→TCP6）+ dnsmasq address=
                    │
                    ▼
  /etc/init.d/srun ─→ 对时闸门 ─→ ifup wan ─→ /usr/sbin/pppd（wrapper）
                                                   │ codec 生成动态 Name
                                                   ▼
                                             /usr/sbin/pppd.real
                                             CHAP-MD5 · IPCP · IPv6CP
```

### 主要模块

| 模块 | 职责 |
|---|---|
| [pppd wrapper](router/route-a/pppd-wrapper.sh) | 以 `/usr/sbin/pppd` 安装；读 account/identity/realm 运行期快照并调用 codec；最后 `exec pppd.real ... user "$NAME" password "$PASSWORD"` |
| [srun-core](package/srun-core/files/) | UCI schema、`init.d`，以及 lib/status/apply/dial/hangup/relay/diag/codec/migrate 脚本 |
| [luci-app-srun](package/luci-app-srun/) | 状态、配置、诊断三页；输入原始账号/身份，动态显示 Name 长度；确认迁移不泄露完整账号或 encoded |
| [build-ipk.js](package/build-ipk.js) | 纯 Node.js 打包器；包含 codec/migrate，`/etc/config/srun` 权限 0600 |
| [回归测试](package/srun-core/test/README.md) | mock UCI/ifstatus/ip/date 等；主套件 + codec/wrapper/migrate 三个子套件，BusyBox sh 可跑 |

## 快速开始

### 环境

- 已验证环境：**Redmi AX3000 / OpenWrt 21.02.7 / ipq50xx / pppd 2.4.8**。
- 已验证路由器为 Redmi AX3000 / OpenWrt 21.02.7 / pppd 2.4.8；新模型需要本人的原始账号、身份类型与宽带密码。
- 打包只需 Node.js；路由器运行侧不需要 Node.js、Python 或 OpenWrt SDK。
- 完整 UCI 字段、接口与迁移步骤见 [package/README.md](package/README.md)。

### 1. 构建并安装 ipk

```powershell
node package/build-ipk.js
scp -O package/dist/srun-core_0.2.0-1_all.ipk package/dist/luci-app-srun_0.2.0-1_all.ipk root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'opkg install /tmp/srun-core_0.2.0-1_all.ipk /tmp/luci-app-srun_0.2.0-1_all.ipk'
```

生成 `package/dist/` 下的两个 0.2.0 ipk；路由器地址不是 `192.168.1.1` 时请替换。`scp -O` 用于兼容 OpenWrt dropbear 的旧 SCP 协议。

- `package/dist/` 里还可能留有旧的 `0.1.0` 包，**安装时请写完整 0.2.0 文件名，不要用 `*.ipk`**。
- 已装过同版本号的早期 0.2.0 构建时，重新上传后用 `opkg install --force-reinstall /tmp/srun-core_0.2.0-1_all.ipk /tmp/luci-app-srun_0.2.0-1_all.ipk`。不要先 `opkg remove`：旧包卸载会把原版 pppd 放回；最新版 `apply.sh --heal` 已能在 `legacy_pending` 下恢复旧 wrapper（若页面暂时显示 broken，可先看 [package/README.md](package/README.md) 的迁移/重装说明）。
- 安装后刷新 LuCI（必要时清浏览器缓存）：配置页有「原始账号 / 宽带密码 / 身份 / realm 覆盖」。密码留空=不修改、不回显；保存同时提交 `srun` 和 `network`，不会自动重拨。

### 2. LuCI 配置

打开 LuCI → **服务 → Srun 校园网认证 → 配置**，填写**原始账号的本地部分**、选择身份（学生/教师/其他）；高级场景才填 realm 覆盖。需要改宽带密码时，在同一页的「宽带密码」栏填写新密码（留空=不修改，已保存密码不回显）；保存会写入 UCI 的 `network.wan.password`。不用再输入 token，也没有手工 counter offset。保存后自己决定是否立即重拨——**保存本身不会自动重拨**。

- `network.wan.username` 必须为空（由 wrapper 注入），宽带密码在配置页填写后仍保存于 UCI 的 `network.wan.password`。
- `account` 存在 `/etc/config/srun`（0600）；apply 派生 0600 的 `/etc/srun.account`。状态、诊断、日志只显示长度/counter/identity/realm，不显示账号和 encoded。
- **已有旧配置**：安装新包后先保持原状（`legacy_pending`），配置页会显示确认框并调用 `migrate.sh --check`；只在点击「确认迁移并切换」并成功后才会备份、切换。旧 token/offset 不自动删除，`migrate.sh --rollback [备份ID]` 可以恢复。

### 3. 自检

```sh
/usr/libexec/srun/status.sh --text
/usr/libexec/srun/diag.sh --text
/etc/init.d/srun status
/usr/libexec/srun/migrate.sh --check
```

### 4. 回归测试

**本轮实测：主套件 39 场景 / 272 断言；codec 61、wrapper 39、migrate 94；合计 466 断言通过。**

```sh
WORK=./.tmp-test sh package/srun-core/test/run.sh
```

需要 BusyBox/sh；测试会先跑主场景，再运行 `test-codec.sh`、`test-wrapper.sh`、`test-migrate.sh`。覆盖说明见 [测试说明](package/srun-core/test/README.md)。

### 其他部署方式

- Windows 一键部署（直接放文件）：`powershell -ExecutionPolicy Bypass -File package\deploy.ps1 -Target root@192.168.1.1 -Part all -Check`
- 手工 `scp -O`、升级后恢复和回滚步骤见 [package/README.md](package/README.md) §3。
- `deploy.ps1` 直接覆盖文件，`opkg` 走包管理；**不要混用两种方式**。

## 仓库结构

```text
.
├── README.md
├── package/
│   ├── srun-core/             # 后端：UCI / init.d / codec/migrate 等脚本 / test
│   ├── luci-app-srun/         # 前端：3 个 LuCI 页面 + menu + ACL
│   ├── build-ipk.js           # Node.js ipk 打包器
│   └── deploy.ps1             # Windows 一键部署
├── router/
│   ├── route-a/               # pppd wrapper / 历史独立安装说明
│   ├── manual-test/           # 手动 pppd 验证（改调共享 codec）
│   ├── diagnostics/           # 一键诊断采集
│   └── v6relay/               # 早期 IPv4→IPv6 中继实现
├── captures/
│   ├── reports/               # 已脱敏抓包报告（历史观测；旧解释已更正）
│   └── ...                    # 原始 pcap 与笔记只在本地，已 gitignore
├── docs/                      # 设计、交付、排障与完整项目手册
└── tools/windows-validation/  # 历史 Windows 验证工具
```

## 验证与已知限制

- **现场验证状态**：用户现场已反馈安装、配置和新 account 模型正常使用；但**尚未在 01:01:25～18:05:24 的低位 counter 窗口专门复验**（该窗口才体现无补零/动态 42 字节），教师/其他身份也没有真实账号可测。重构前阶段 1 的旧模型现场验证记录见 [阶段 1 交付总结](docs/07-stage1-luci-app-delivery.md)，旧 32 场景/170 断言只是历史基线。
- **无 RTC**：正确时间仍是硬前提；`require_time=1` 会使用固定 UTC+8 的完整日期/epoch 范围闸门，时间同步前不拨号。软件不能替代真机 NTP 检查。
- **固件升级**：会覆盖 `/usr/sbin/pppd`；self-heal 还会同步 codec 的 /etc 持久副本。升级后仍建议 `rm -f /etc/srun/pppd.real && /etc/init.d/srun heal`。
- **IPoE / Portal v2**：不是本轮功能；客户端未调用的 UDP 3338 心跳不实现。
- **IPv6 中继**：`relay.sh apply` 需手动执行，不自动开机启动；80 端口可能和 uhttpd 冲突，推荐只用 443。
- **打包**：Makefile 没有用 SDK 验证；当前用 `node package/build-ipk.js`。
- 完整的踩坑与排错见 [docs/06-pitfalls.md](docs/06-pitfalls.md)。

## 文档

| 文档 | 内容 |
|---|---|
| [Windows 客户端逆向分析与重构建议](docs/09-windows-client-analysis-and-refactor.md) | 权威依据：真实账号编码、与旧实现的差异、边界和黄金向量 |
| [重构提示词](docs/10-refactor-prompt.md) | 本轮重构任务的原始提示词 |
| [rad_user_info 在线核验提示词](docs/11-rad-user-info-prompt.md) | 后续可选改动的需求草稿（尚未实施） |
| [package/README.md](package/README.md) | 安装 / UCI / 接口契约 / 旧配置迁移与回滚 |
| [docs/07-stage1-luci-app-delivery.md](docs/07-stage1-luci-app-delivery.md) | 阶段 1 交付与历史真机验收（旧模型结论仅作历史记录） |
| [docs/00-project-handbook.md](docs/00-project-handbook.md) | 项目手册（历史叙述与现行 state 会明确区分） |
| [docs/04-ipv6-only-site-fix.md](docs/04-ipv6-only-site-fix.md) | IPv6-only 校园主站与 socat 中继 |
| [docs/05-campus-services-troubleshooting.md](docs/05-campus-services-troubleshooting.md) | 校园服务 DNS 重绑定 / IPv6 问题排查 |
| [docs/06-pitfalls.md](docs/06-pitfalls.md) | 踩坑记录与排错方法论 |
| [captures/README.md](captures/README.md) | 抓包索引与脱敏说明（历史观测已更正） |
| [docs/03-openwrt-roadmap.md](docs/03-openwrt-roadmap.md) | 历史路线图（旧 token 模型仅历史记录） |
| [docs/08-stage2-c-plugin-prompt.md](docs/08-stage2-c-plugin-prompt.md) | 已撤回的旧 C 插件提示词说明（当前不要执行） |

## 安全

- 仓库不含真实账号、token、密码或原始抓包；文档/测试只使用合成账号与合成向量。
- `private/`、pcap 抓包、`.secrets/`、诊断日志、构建产物等已被 [.gitignore](.gitignore) 忽略；不要用 `git add -f` 或网页上传绕过。
- 不要公开完整账号、完整 CHAP Name、密码、encoded 或 pcap；`diag.sh --bundle` 会做二次脱敏，但外发前仍建议自己检查。
- 原始账号保存在 UCI（0600）和 `/etc/srun.account`（0600）；迁移备份目录为 0700。日志/状态/诊断不输出账号或 encoded。
- 仅用于本人账号合法接入；遵守学校网络使用规定。

## 许可证

本项目采用 [MIT License](LICENSE)。

---

<details>
<summary>English summary</summary>

An OpenWrt/LuCI toolkit for automatic NCHU Srun PPPoE authentication. Packet capture confirms standard PPPoE + CHAP-MD5. The S4 CHAP Name is derived dynamically by one shared codec from the original local account, identity/realm, and a single local-time sample: (byte_sum = ASCII byte sum of the account; encoded = each account byte +4 as lowercase hex; counter = %x(local seconds of day + byte_sum), with no padding or mask). The project provides an account/identity UCI schema, pppd wrapper, time gate, self-heal, three-page LuCI app, explicit reversible legacy-token migration, IPK packaging with Node.js, and an offline regression suite (39 main scenarios, 466 assertions across main + codec/wrapper/migrate suites in this refactor). Tested on Redmi AX3000 / OpenWrt 21.02.7; the user reports the new account model works in normal-time field use, while the low-counter window (01:01:25–18:05:24) and teacher/other identities still await dedicated on-device verification. For personal, legitimate campus network access only.

</details>
