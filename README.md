# NCHU Srun 校园网自动认证 · OpenWrt / LuCI

[![regression](https://github.com/shuai00115/NCHU_Network_Authentication/actions/workflows/tests.yml/badge.svg?branch=main)](https://github.com/shuai00115/NCHU_Network_Authentication/actions/workflows/tests.yml)

在 OpenWrt 路由器上完成 NCHU 校园网 Srun 的 PPPoE 自动认证，并提供 LuCI 状态/配置/诊断页与 IPK 分发。

**当前版本 0.2.1-2（移除官网 IPv6 中继）**

> 旧版用户升级前请看[官网直连与旧规则清理](docs/15-v0.2.1-2-direct-dns.md)。若官网仍解析到 `192.168.1.53`，仅安装新包无法恢复直连。

**目标环境：Redmi AX3000 · OpenWrt 21.02.7 · ipq50xx · pppd 2.4.8 · CHAP-MD5**

已在宿舍路由器上完成安装，确认校园官网可以正常打开。多接口拨号和卸载恢复仍待专项验证，详见 [v0.2.1 更新说明](docs/16-v0.2.0-to-v0.2.1-changelog.md)。

> 仅用于本人账号的合法接入，不绕过计费、限速、配额或设备限制。
> 本项目使用 AI 辅助编程；结论以源码、离线回归和实际证据为准。

## v0.2.1 重点

- **全新安装默认停用**（`enabled=0`）：未填写有效账号并启用前，不安装/修改 `/usr/sbin/pppd`，原 PPPoE 不受影响。
- **pppd 安装/备份/自愈安全化**：验证原版可执行、非 wrapper、`--version` 可运行；备份失败不替换；同目录临时文件+完整性校验+原子替换；失败回滚；系统升级后的新版原厂 pppd 会先把旧备份归档为 `pppd.real.prev` 再重新备份。
- **自定义 WAN**：`wan_iface` 必须存在于 `/etc/config/network` 且 `proto=pppoe`。wrapper 按 OpenWrt 21.02 ppp.sh 传入的 `ipparam <network 接口>` 精确匹配，只接管目标接口；密码从所选 `network.<iface>.password` 读取。
- **配置保存**。LuCI 本地校验后将本次字段和密码一起交给 apply.sh --form。后端校验独立的 UCI 配置副本，复核原文件和暂存区后逐个切换文件。失败时尝试从快照恢复。保存不会自动重拨；`--commit` 不再无条件提交 `network` 的其他暂存修改。
- **DNS 白名单开关生效**：只自动维护校园官方域 `nchu.edu.cn`（不信任任意 realm），只删除插件记录为自建的条目；配置未变不 reload dnsmasq；DNS 失败仅告警。
- **可靠重拨**：新增 `redial.sh`：确认接口离线且旧 PPP 设备消失后才发起新连接；支持离线重拨、超时/失败错误码、互斥锁；LuCI 显示“正在断开 → 正在连接 → 结果”。
- **状态诚实**：区分接口 up / PPPoE 会话 / IPv4 获取 / 认证未确认，不再仅凭 WAN up 宣称已认证；`require_time` 是完整日期/epoch 范围检查，不等于已确认 NTP。
- **ACL 收紧**：只读权限只能 exec `status.sh`/`diag.sh`；apply/dial/hangup/redial/migrate 仅在写权限；移除无用的 `network.interface.wan` ubus 授权和直接文件读取。

0.2.1-1 的修复背景见 [审查记录](docs/13-v0.2.1-code-review.md) 和 [修复与真机验收清单](docs/14-v0.2.1-repair-plan.md)。第一轮交付记录见 [docs/12-v0.2.1-stability-fixes.md](docs/12-v0.2.1-stability-fixes.md)。

## 认证名称（未变更）

`codec.sh` 仍是唯一实现；本轮不修改认证算法、时间规则、身份映射或已通过的协议参数。

```text
account  = 原始账号的本地部分（不含 @realm）
identity = student | teacher | other
realm    = realm_override（高级覆盖，可空）或 codec 按 identity 映射

byte_sum = account 各字节和
encoded  = account 每个字节 +4 后转两位小写十六进制
counter  = printf("%x", 本地当天秒数 + byte_sum)   # 不补零、不掩码
CHAP Name = "{S4}" + counter + 真实CRLF + encoded + "@" + realm
```

- student → `stu.nchu.edu.cn`，teacher → `nchu.edu.cn`，other → `tmp`。
- 时间固定按校园时区 `Asia/Shanghai`（POSIX `CST-8`）单次采样。
- 输入只接受安全可打印 ASCII 本地账号，拒绝空白、控制字符、非 ASCII、`@`、`#`；动态长度按公式计算，不固定 43 字节。
- 合成向量：`20230001@stu.nchu.edu.cn` 在 `01:02:03` → counter `1013`、encoded `3634363734343435`、42 字节；`18:05:44` → `10000`、43 字节。
- 本轮明确不引入 rad_user_info 在线查询；状态页显示的 connected 仅表示网络层已就绪（认证状态未确认）。

## 架构

```text
LuCI 状态 / 配置 / 诊断（客户端 JS）
          │ fs.exec（只读可执行 status/diag）
          ▼
  /usr/libexec/srun/*.sh
      ├─ status.sh / diag.sh  → 状态 JSON · 结构化检查 · 脱敏诊断包
      ├─ apply.sh             → 校验 UCI → 提交 → 原子运行期文件 / wrapper / DNS 白名单
      ├─ migrate.sh           → 旧 token/offset 的 --check / --confirm / --rollback
      ├─ dial.sh / hangup.sh / redial.sh → 目标接口的 ifup / ifdown / 两阶段重拨
      └─ codec.sh             → 唯一账号编码器
                    │
                    ▼
  /etc/init.d/srun → 启动闸门 → ifup <wan_iface> → /usr/sbin/pppd（wrapper）
                                                    │ ipparam == /etc/srun.wan-iface
                                                    ▼
                                             /usr/sbin/pppd.real
                                             CHAP-MD5 · IPCP · IPv6CP
```

## 安装与升级

### 构建

```powershell
node package/build-ipk.js
# 输出：
#   package/dist/srun-core_0.2.1-2_all.ipk
#   package/dist/luci-app-srun_0.2.1-2_all.ipk
```

不需要 OpenWrt SDK；打包只需 Node.js。路由器运行端不需要 Node/Python。安装时请写完整版本文件名（`package/dist/` 可能留有旧版 0.1/0.2 包）。

### opkg 安装/升级（不自动部署）

```powershell
scp -O package/dist/srun-core_0.2.1-2_all.ipk package/dist/luci-app-srun_0.2.1-2_all.ipk root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'opkg install /tmp/srun-core_0.2.1-2_all.ipk /tmp/luci-app-srun_0.2.1-2_all.ipk'
```

- **从 v0.2.0 升级**：`90_srun` 只补缺失默认值；已有 `enabled`、账号、身份、realm 保留。新默认 `enabled=0` 只作用于全新安装，不会停用老用户。
- 安装会初始化默认值并同步配置。未启用时不安装 wrapper，也不新增 DNS 白名单。若已有插件自建的条目，停用、清空账号或卸载时会尝试清理。
- 升级不会自动重启 WAN、不会调用 ifup/ifdown。要让新的 init 行为生效可手动 `/etc/init.d/srun restart`（不主动 ifdown）；保存配置也不会自动重拨。
- 旧 `legacy_pending` 现场保持旧 wrapper 和旧文件，必须用户显式执行 `migrate.sh --confirm`；`--check` 与 `--rollback [备份ID]` 仍可用。`--rollback` 恢复相关字段和运行文件，只清理插件新增的 DNS 条目。拨号程序或原版备份已更新时会停止回滚。
- 固件升级后 `/usr/sbin/pppd` 可能变成新原版。旧版“`rm -f ...pppd.real` 再 heal”的建议已撤销：现在直接 `/etc/init.d/srun heal`；它会验证新旧程序与备份，旧备份归档为 `/usr/sbin/pppd.real.prev`，无法确认则拒绝覆盖。
- 原版 pppd 的实际路径是 **`/usr/sbin/pppd.real`**（不是 `/etc/srun/pppd.real`）。

### 首次配置

打开 LuCI → **服务 → Srun 校园网认证 → 配置**：

1. 填账号本地部分、选择身份，填宽带密码（留空=不修改，不回显）。
2. 选择 WAN 接口：必须已存在于 `/etc/config/network` 且 `proto=pppoe`，默认 `wan`；不支持自动接管其它 PPP/PPPoE/VPN 接口。
3. **启用开关并保存**。如果 LuCI 或命令行中仍有未提交的 srun、network 改动，请先核对并处理，再刷新配置页。保存先校验再提交；成功后仍需手动「立即重拨」或点状态页「拨号」才影响当前会话。全新安装默认关闭。
4. 宽带密码写入 `network.<wan_iface>.password`（已选接口，不再是硬编码 wan）。`network.<wan_iface>.username` 保持为空（wrapper 在末尾注入 user/password）。
5. `require_time=1`：系统时间必须通过完整日期+epoch 范围；它是前提检查，不是 NTP 已同步的证明。`autodial=1` 只在服务启动时尝试一次，不是持续断线重连服务。

### 自定义 WAN 支持范围

- 仅支持 OpenWrt 21.02.7 的 ppp.sh 会传入的 `ipparam <network接口名>` 精确匹配方案；这是查阅上游 21.02 分支 `ppp_generic_setup` 后采用的方案，不假设不存在的参数。
- wrapper 对没有匹配 ipparam、没有 rp-pppoe 插件、接口快照缺失/非法的调用一律原样 `exec /usr/sbin/pppd.real`。因此其它 PPP/PPPoE/VPN 连接不被改写。
- 其它 OpenWrt 版本若 pppd 不传 `ipparam`，wrapper 将全部透传（不会误接管）；需真机复核后再使用。
- 界面与 apply 会在启用时校验接口存在且为 pppoe；停止/清空账号时允许保存并安全透传，以便先恢复原网络。

## 关键运行期文件与 UCI

`/etc/config/srun`（0600）是唯一人工配置源。`enabled` 默认 0；`account` 空是未配置；`enabled=1` 但账号/接口无效不会被当成 core_broken，而是 unconfigured/invalid_config。`apply.sh` 派生：

| 文件 | 权限 | 说明 |
|---|---:|---|
| `/etc/srun.account` / `.identity` / `.realm` | 0600 | 账号/身份/有效 realm 快照 |
| `/etc/srun.wan-iface` | 0600 | 目标 network 接口快照（wrapper 用） |
| `/etc/srun.log-file` | 0600 | wrapper 元数据日志路径 |
| `/etc/srun.enabled` / `.manual` | 0600 / 0644 | 仅有效启用时有 enabled；autodial=0 时有 manual |
| `/etc/srun/pppd-wrapper.sh` / `codec.sh` | 0755 | 自愈持久副本 |
| `/etc/srun/rebind-managed` | 0600 | 插件添加到 rebind_domain 的条目清单（关闭时只删这些） |
| `/usr/sbin/pppd.real` | 0755 | 验证过的原版 pppd 备份 |
| `/usr/sbin/pppd.real.prev` | 0755 | 系统升级时归档的上一份备份 |

操作结果 JSON 在原有字段后新增 `code`（如 `OK`、`CONFIG_INVALID`、`IFACE_NOT_FOUND`、`IFACE_NOT_PPPOE`、`TIME_NOT_READY`、`IFUP_FAILED`、`IFDOWN_FAILED`、`TIMEOUT`、`LOCK_BUSY`）与 `status`（`success|accepted|error`）。`dial.sh` 的“已触发但等待超时”仍是 `ok:true,pending:true,status:accepted`；`hangup`/redial 等待旧会话消失失败则 `ok:false,code:TIMEOUT`。

## 重拨与 DNS 白名单

- `redial.sh --wait N`：完整重拨；`--phase down` 只做校验+断开+等待；`--phase up` 只做“旧会话必须不存在”+ifup+等待 IPv4。两阶段都重新验证；旧会话未消失不继续；不会把已有会话当作本次成功。前后端都有互斥，后端锁在 `SRUN_TMP/srun.lock`（BusyBox `mkdir` 锁，带过期 PID 回收）。
- 仅在认证已启用、账号有效、白名单已勾选且认证域属于 nchu.edu.cn 时自动添加该域。用户已有条目保留。有待处理的 dhcp 暂存时先解决冲突，再执行自愈。
- `rebind_whitelist` 不是通用白名单工具，不会关闭 `rebind_protection`，也不接受任意 realm。

## 自检

```sh
/usr/libexec/srun/status.sh --text
/usr/libexec/srun/diag.sh --text
/etc/init.d/srun status
/etc/init.d/srun heal
/etc/init.d/srun redial
/usr/libexec/srun/migrate.sh --check
```

## 回归测试

```sh
WORK=./.tmp-test sh package/srun-core/test/run.sh
```

Windows BusyBox 统一入口已跑通 776 项离线断言。另用 node package/srun-core/test/test-luci.js 核对配置页字段、重复点击与冲突处理。模拟环境和真机待验证项见 [测试说明](package/srun-core/test/README.md)。

## 已知限制（v0.2.1）

- 未在真实 Redmi AX3000 上执行本轮安装/重拨/升级；所有结论来自离线 mock 回归和静态源码检查。
- 认证状态未确认：本版本不查询认证服务器，页面只显示接口/PPPoE/IPv4 网络层结果，`connected` 不是“认证已通过”的断言。
- `autodial=1` 是启动时一次尝试，不是常驻断线重连；无 RTC 时仍需时间闸门；范围检查不等于 NTP 同步证明。
- 自定义 WAN 依赖 OpenWrt 21.02 `ipparam`，其它系统可能全部透传；只支持单个选定的 PPPoE 接口。
- DNS 自动白名单仅 `nchu.edu.cn`；其它 realm 需手工确认维护。
- 保留原生 IPv6 状态和校园域名 DNS 例外。诊断页会提示官网静态 DNS 覆盖。
- Makefile 仍未用 OpenWrt SDK 验证；发行构建以 `node package/build-ipk.js` 为准。根文件 ACL 收紧需在真实 LuCI 以非 root 账户验证。
- 旧版 0.2.0 历史真机结果不能替代 v0.2.1 真机验证；待验证清单见新文档。

## 文档与安全

- [官网直连与旧规则清理](docs/15-v0.2.1-2-direct-dns.md) — 0.2.1-2 升级步骤
- [docs/12-v0.2.1-stability-fixes.md](docs/12-v0.2.1-stability-fixes.md) — 本轮根因/实现/测试/真机清单
- [package/README.md](package/README.md) — UCI/接口契约/迁移/卸载
- [package/srun-core/test/README.md](package/srun-core/test/README.md) — 测试指南
- [docs/09-windows-client-analysis-and-refactor.md](docs/09-windows-client-analysis-and-refactor.md) — 账号编码权威依据（历史协议结论已更正）
- [docs/06-pitfalls.md](docs/06-pitfalls.md) — 排错方法论
- [docs/00-project-handbook.md](docs/00-project-handbook.md) — 项目手册（历史章节保留）

- 仓库不含真实账号、token、密码或原始抓包；测试只用合成数据。`private/`、pcap、`.secrets/`、诊断原文等已被 .gitignore 忽略；不要上传或提交。
- 原始账号在 UCI（0600）、运行期 account（0600）；迁移备份目录 0700；状态 JSON/诊断/日志不输出账号、encoded、完整 Name 或密码。
- 仅用于本人账号合法接入，遵守学校网络使用规定。

## 许可证

[MIT License](LICENSE)
