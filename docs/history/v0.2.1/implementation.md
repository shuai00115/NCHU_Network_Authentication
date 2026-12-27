# v0.2.1-1 首轮交付记录

> 本文记录首轮实现及其测试数据。后续审查发现 12 项问题，见 [审查记录](code-review.md) 和 [修复验收](repair-plan.md)。安装和配置以当前 [package/README](../../../package/README.md) 为准。

> 目标版本：0.2.1-1（基于 v0.2.0，2026-12-25）。
> 范围：只做稳定性修复、访问性与安全收紧，不重写认证算法/协议。所有测试为离线 mock。

## 1. 版本目标

修复 pppd 安装/备份风险、全新安装误接管原网络、自定义 WAN 不一致、UCI 提交与应用不一致、DNS 白名单开关空转、重拨未确认旧会话、错误状态不准确、权限/敏感信息风险与回归缺口。

## 2. 修复的问题与根本原因

| 问题 | 根本原因 |
|---|---|
| 备份失败仍可能进入替换流程 | apply 用 `cp ... && add_change` 后没有在失败时终止；`pppd.real` 未验证 |
| 全新安装/未配置会安装 wrapper；空账号状态可能显示 broken | 默认 `enabled=1`；postinst 无条件 `apply --heal`；state 先判 wrapper |
| 自定义 WAN 不完整 | 密码读取固定 `network.wan.password`；wrapper 用“含 rp-pppoe.so”就接管全部 PPPoE，未匹配目标接口 |
| 配置保存部分提交/误提交 | apply 先 `uci commit srun network` 再校验；`uci commit network` 会提交其它 LuCI 页面暂存修改；运行期文件直接写无回滚 |
| DNS 白名单开关不执行 | 只有 UI 字段与诊断提示，apply 没有维护 rebind_domain |
| 重拨假成功 | 前端 hangup→sleep→dial，未确认 down 成功；hangup 超时仍 ok=true；dial 把“等待中”当成功 |
| 错误码/状态不准确 | 忽略 ifup/ifdown 返回值；状态仅以 WAN up 判 connected（“已认证”）；时间文案把范围检查说成 NTP 同步 |
| 权限/敏感信息 | ACL 的 read 给整个 `/usr/libexec/srun/*` exec；直接读 config/log；密码写死 wan 且 uci.set 会混提交 |
| 并发 | 没有 apply/dial/migrate 互斥；同一时刻多个操作可改 pppd/运行期文件 |

## 3. 修改实现

### 3.1 pppd 安全安装（apply.sh + lib.sh）
- 只有 `enabled=1` 且账号/身份/realm/WAN 接口有效时才会安装/自愈 wrapper；未配置/停用是安全 no-op。旧 legacy 仍只恢复旧 wrapper，不装新版。
- `srun_pppd_probe`：文件存在/非空/可执行/不含 wrapper 标记/`--version` 成功且输出 pppd；任何一项不满足都拒绝覆盖。
- 原版当前有效 → 安全备份到同目录临时文件（`umask 077`）→ `cmp` → `chmod` → `mv`；备份失败立即终止。
- 已有 wrapper 必须验证 `/usr/sbin/pppd.real` 后才允许后续替换；禁止把 wrapper 当原版备份。
- 系统升级后：当前 pppd 为有效原版且与旧备份不同 → 旧备份归档 `/usr/sbin/pppd.real.prev`，重新备份当前原版。无法确认即返回 `PPPD_BACKUP_INVALID`/`PPPD_UNKNOWN` 并保持原样。
- 事务：校验 UCI 暂存值 → 创建快照（配置、运行期、wrapper、pppd、UCI stage）→ 同目录临时文件 → commit → mv → 校验；任何一步失败按快照恢复。临时文件/锁在退出时清理。
- 所有关键命令（uci/cp/mv/chmod/mkdir）检查退出码；服务恢复失败时返回错误，不留下半套状态。
- 互斥：BusyBox `mkdir` 锁 `/tmp/srun.lock` + owner PID + trap；死 PID 回收。migrate 调用 apply 使用 borrowed-lock，避免子 shell 误删父锁。

### 3.2 全新安装 / 状态区分
- 配置默认 `enabled='0'`；`90_srun` 对全新 UCI 默认 0，对旧 legacy 没有 UCI 值时沿用原 `/etc/srun.enabled` 文件状态，已有值永不覆盖。
- postinst 的关键步骤逐个检查返回码；失败打印日志尾部并让 opkg 失败。
- status 新增 `setup_state`：unconfigured / invalid_config / configured_disabled / legacy_pending / core_broken / enabled；先判断配置未生效，不再把无 wrapper 当 broken。`active` 仅有效启用时为 true。
- 停用/清空账号时 apply 删除 `/etc/srun.enabled` 并保留 pppd.real（wrapper 可按接口透传），因此停用后原 pppd 行为恢复。

### 3.3 自定义 WAN / 接口隔离
- 查阅 OpenWrt 21.02 分支 `package/network/services/ppp/files/ppp.sh` 的 `ppp_generic_setup`：pppd 参数带 `ipparam "$config"`（network 接口名）与 `ifname ppppname`；本实现用 `ipparam` 精确匹配。
- apply 校验 wan_iface 格式（字母/数字/下划线/连字符/点，首字符字母数字，≤32）且 `network.<iface>` 存在、`proto=pppoe`；仅在启用且账号有效时作为硬性要求，停用/清空时仍可安全保存。
- `/etc/srun.wan-iface` 快照；wrapper 只在含 rp-pppoe.so 且 ipparam 等于目标时接管，其它调用原样 exec pppd.real；ipparam 缺失/接口文件非法/缺失也透传。
- wrapper 密码读取 `network.<wan_iface>.password`。其它接口的 password 不读不写。
- collect-diag 通过 WAN_IFACE 传入目标接口，密码行脱敏兼容引号写法。

### 3.4 配置事务 / 两个 UCI 暂存
- 校验在 commit 前：account 格式/身份/realm/override/wait_seconds 0..3600/布尔开关/接口存在与 proto/依赖、codec 可生成、名称动态边界。
- 更正：带会话的 LuCI 与默认 Shell 不共享同一暂存区。后续修复采用独立的 --form 表单请求、私有配置副本和临时包名，取消了暂时移开用户 network 配置的做法。
- 运行期文件在 commit 前准备好；commit 后原子 mv；失败恢复快照（含 UCI 文件和 stage）。密码不进 argv/日志/JSON。密码留空不修改。
- 配置失败（校验/提交/写入）不覆盖旧有效配置，返回明确 code/message。

### 3.5 DNS 白名单
- 新 `srun_rebind_candidate`：只有 realm 为 `nchu.edu.cn` 或其子域时，目标才是官方根域 `nchu.edu.cn`；任意 realm_override 不自动信任。
- 开关开：仅在 rebind_domain 没有时 add_list；管理清单 `/etc/srun/rebind-managed` 只记录插件实际新增的条目；已有用户条目不动、不当成自己的。
- 开关关：只 del_list 清单里且仍存在的条目，然后删清单；用户其它条目保留。
- 操作 dhcp staging 采用隔离再恢复；只有列表实际改变才 `uci commit dhcp` 与 `/etc/init.d/dnsmasq reload`（未变化不 reload）。
- 任何 DNS add/commit/reload 失败只加入 warnings（apply 仍 ok=true），不把它当认证失败；状态/诊断显示 whitelist/candidate/managed 与说明。

### 3.6 重拨与错误码
- `redial.sh`：前置 gate 先校验（配置、wrapper、接口、时间等）→ 若旧会话存在则 ifdown → 等待接口 down 且无 IPv4 → 不存在才 ifup → 等 IPv4+PPPoE 会话。每阶段有上限（默认 5s，--wait 0..15）。超时/ifdown/ifup 失败均 ok=false。
- 独立 `--phase down` / `--phase up` 供 LuCI 分阶段显示“正在断开/正在连接”；up 再次确认无旧会话，已有会话返回 OLD_SESSION_PRESENT，不重复 ifup。默认 all 同锁内完成。
- `dial.sh` 使用共享 `srun_dial_prereq`；检查 ifup/ubus 退出码；等待窗口仅 accepted/pending，不假报成功；hangup 超时改 ok=false/TIMEOUT。`--force` 仍保留但不跳过接口有效性。
- 所有动作 JSON 新增 code/status；旧字段保留。状态机新增 `unconfirmed`：接口 up 但无 PPPoE 会话/无 IPv4 不叫 connected；connected 文本写“认证状态未确认”，`auth_confirmed=false`、`state_code=CONNECTED_UNVERIFIED`。
- 时间文案：require_time 是完整日期/epoch 范围闸门（不是 NTP 同步证明）；init 等待超时不再“仍然继续自动拨号”；autodial 仅启动时尝试一次；wrapper 仍 fail-closed。

### 3.7 权限 / 敏感信息
- ACL read.file 只允许 `status.sh`、`diag.sh`；write.file 显式列 apply/dial/hangup/redial/migrate/relay（以及 status/diag），不再用 `/usr/libexec/srun/*`。移除不必要 `network.interface.wan` ubus 授权、`/etc/config/srun` 直接 file read/write、`/tmp/srun-pppd.log` file read、file write ubus。
- 所有临时敏感文件 `umask 077` 创建；account/identity/realm/wan-iface/log-file/marker 0600；manual 0644；wrapper/codec 755；迁移和 TX 目录 0700；日志由 wrapper 子 shell 077 创建。
- 状态/诊断/apply 输出和错误不含账号/encoded/密码；日志脱敏函数保留；密码只经 JS 变量的 env 传 apply。
- 卸载 helper：验证 pppd.real 后原子恢复；坏备份/wrapper 备份拒绝并让 prerm 非零，防止卸载破坏唯一可用 pppd。

## 4. 涉及源码文件

- 后端：`package/srun-core/files/usr/libexec/srun/{lib,apply,dial,hangup,status,diag,migrate,codec,relay}.sh`，新增 `redial.sh`、`uninstall.sh`
- 配置/启动：`etc/config/srun`、`etc/uci-defaults/90_srun`、`etc/init.d/srun`
- wrapper：`router/route-a/pppd-wrapper.sh`（重构后位于 `package/srun-core/files/usr/share/srun/pppd-wrapper.sh`）
- 诊断：`router/diagnostics/collect-diag.sh`（重构后位于 `package/srun-core/files/usr/share/srun/collect-diag.sh`）
- LuCI：`config.js`、`status.js`、`diag.js`、`rpcd/acl.d/luci-app-srun.json`
- 构建/部署：`package/build-ipk.js`、`package/srun-core/Makefile`、`package/luci-app-srun/Makefile`（deploy.ps1 自动跟树，无旧版本号）
- 测试：`package/srun-core/test/{run.sh,mocks.sh,test-wrapper.sh,test-v021.sh}`（codec/migrate 原有保留）
- 文档：`README.md`、`package/README.md`、`package/srun-core/test/README.md`、本文件、以及 pppd.real 路径矛盾修正

## 5. 配置兼容性变化

- `enabled` 默认 1→0（仅全新安装/缺字段）；已有的 1 不因升级被覆盖。需要用户首次配置后手动启用。
- 新增运行期快照 `/etc/srun.wan-iface`、`/etc/srun.log-file`、`/etc/srun/rebind-managed`；自动迁移/旧现场不写新 wrapper。
- `wan_iface` 从“显示+部分使用”变成：必须存在且 proto=pppoe 才能启用；不再把任意接口视为可接管。
- 动作 JSON 增加 code/status；dial pending 保持 ok=true+pending；hangup 超时由 ok=true 改为 ok=false（按验收要求，不再假成功）；旧调用字段仍兼容。
- `connected` 文本由“已认证”改为“IPv4 已获取，认证状态未确认”；status 新增 state_code/setup_state/active/wan 分层字段等（不删旧字段）。
- `--commit`：仅 srun 无条件提交；network 只在 env 密码存在时只提交目标字段，其它暂存不提交。密码留空仍不修改。
- 旧 legacy 行为保持：不自动迁移、不确认前不动旧 wrapper/token/offset；migrate rollback 的备份清单加新运行期文件和 dhcp。
- 新增 init 命令 `redial`。`autodial=1` 仅启动一次。DNS 白名单只限 nchu.edu.cn。
- ACL 收紧：只读用户不能 exec apply/dial/hangup/redial/migrate/relay。

## 6. 安装、升级、卸载和回滚

### 升级安装（真机由用户执行，本环境未连接任何路由器）

```powershell
node package/build-ipk.js
scp -O package/dist/srun-core_0.2.1-1_all.ipk package/dist/luci-app-srun_0.2.1-1_all.ipk root@路由器:/tmp/
ssh root@路由器 'opkg install /tmp/srun-core_0.2.1-1_all.ipk /tmp/luci-app-srun_0.2.1-1_all.ipk'
```

- 从 0.2.0 直接 opkg 安装全名；不要先用 opkg remove。已有配置/启用保留，旧 legacy 等确认迁移。
- 安装不自动重拨/ifdown；如需让 init 新逻辑生效，`/etc/init.d/srun restart`（不主动断 WAN）；LuCI 必要时刷新/清缓存。升级前自行备份 `/etc/config/srun`、`/etc/srun*`、当前 `/usr/sbin/pppd*`。
- 固件升级后：`/etc/init.d/srun heal` 或状态页一键自愈；不删 `pppd.real`（路径是 /usr/sbin/pppd.real）。验证失败会保留原状并给提示。

### 卸载 / 回滚

```sh
opkg remove srun-core luci-app-srun
# prerm 验证 /usr/sbin/pppd.real 后原子恢复 pppd；失败会阻止卸载
/usr/libexec/srun/migrate.sh --rollback [BACKUP_ID]
```

- 旧模型回滚仍由 migrate 备份恢复；现在额外恢复 wan-iface/log-file/dns managed/dhcp 文件。
- 卸载恢复失败时不要手工 `cp`；先确认 ppp 包和 pppd.real 来源（可重装 ppp 再 heal/卸载）。
- 卸载保留 config conffile；不自动删除用户配置。

## 7. 自动化测试结果

**修改前实测基线（2026-12-25，Windows BusyBox）**：主套件 39 场景 / 272 断言；codec 61；wrapper 39；migrate 94；合计 466，全通过。

| 测试套件 | 修改前断言 | 修改后断言 | 通过 | 失败 |
|---|---:|---:|---:|---:|
| 主套件 run.sh | 272 | 273 | 273 | 0 |
| test-codec.sh | 61 | 61 | 61 | 0 |
| test-wrapper.sh | 39 | 58 | 58 | 0 |
| test-migrate.sh | 94 | 94 | 94 | 0 |
| test-v021.sh（新增） | 0 | 239 | 239 | 0 |
| 合计 | 466 | 725 | 725 | 0 |

- 新增套件覆盖 43 场景：默认停用/全新安装、自定义 WAN/密码、无效接口与字段、事务回滚（第二 commit/mv/chmod）、pppd 备份/自愈/升级/卸载、DNS 白名单全流程、redial 阶段与超时、错误码、状态诚实性/时间文案/脱敏、锁与死锁回收。
- final command: `WORK=... sh package/srun-core/test/run.sh`（统一入口）。统一入口已加入 test-v021.sh；本轮在 Windows 上受进程启动耗时影响，用 RUN_SUITES=0 重跑主套件 273/0，并分别实跑 codec 61/0、wrapper 58/0、migrate 94/0、v021 239/0；未在最后一轮用单进程完成全量统一入口。v021 首轮曾因 mock 未记录失败的 commit 调用而 238/1，修正 mock 后完整重跑 239/0。
- 真实通过断言数以本轮最终运行日志为准；总的结果见上表。
- 本机无 WSL/Docker，未执行 Ubuntu CI；Windows 下没有以实际 stat 验证 chmod 0600/0700，只验证 chmod 请求意图与临时清理（已有说明）。Linux 上权限断言仍需 CI/真机复核。

## 8. 仍存在的限制

- 无真机：没有在 Redmi AX3000/OpenWrt 21.02.7 上安装 0.2.1 IPK、重启、真实拨号、真实 DNS reload 或浏览器操作。
- 依赖 OpenWrt 21.02.7 的 `ipparam` 方案；其它版本可能不传，wrapper 会全部透传（安全但需真机确认）。
- 本版本不查询认证服务器，不提供流量/余额/在线核验；connected 只指网络层 IPv4。无 UDP 心跳、无 IPoE/Portal v2、无 C 插件重构。
- 只自动维护 nchu.edu.cn；其它 realm 手工。不关闭 rebind protection。
- `autodial` 非常驻重连；require_time 范围检查不能证明 NTP 已同步。
- IPv6 中继仍手动（relay.sh apply），80 端口可能与 uhttpd 冲突；未改架构。
- Windows 权限位不生效；POSIX 0600/0700 与 Linux CI 未本机验证。
- 未在真实 LuCI 以非 root 用户验证 ACL 细化。
- 备份 `pppd.real.prev` 只保留最近一份；不保证回滚到更早固件的 pppd。
- 其它未发现的系统升级/断电边界仍需人工复核；断电无法完全原子地同时替换多个文件，但失败路径有快照恢复。

## 9. 需要真机验证的项目（只列人工清单，未执行）

1. 升级前备份 `/etc/config/srun`、`/etc/srun*`、`/usr/sbin/pppd*`，记录当前版本/在线状态。
2. 从 v0.2.0 直接 opkg 升级 0.2.1 两个包：确认 enabled/账号/身份/realm 保留；确认未自动 ifdown/ifup/WAN 重启。
3. 打开 LuCI 三页：状态/配置/诊断正常，版本 0.2.1；未配置状态不是 broken；配置页只有有效 PPPoE 接口可启用。
4. 正常重拨：旧会话确实消失（ifstatus 无 up/l3_device/IPv4）后才新拨；成功显示认证未确认；离线时点重拨可发起；ifdown 失败不假成功。
5. 正常拨号/断开/重拨；重启路由器；autodial=1 只在启动时尝试一次，不持续断线重连。
6. 自定义 WAN（例如另建 proto=pppoe 接口）：确认仅该接口的 ipparam 被改 Name；另一个 PPPoE 连接拨号正常，不被改写；密码来自对应接口。
7. 开启 rebind_whitelist 保存：`uci show dhcp` 出现 nchu.edu.cn，已有条目保留；重复保存无重复、无重复 reload；关闭后只删本插件添加的；日志可确认 dnsmasq 重载。
8. 插件停用（enabled=0）：原 PPPoE 拨号恢复，不依赖插件；再启用+重拨确认。
9. 卸载：`opkg remove` 后 `/usr/sbin/pppd` 是原版、可运行、拨号恢复；人为损坏 pppd.real 时卸载应被阻塞而非覆盖。
10. 异常回滚：legacy `migrate --check/--confirm/--rollback`、取消/断电后重新上电确认配置完整；固件升级后 heal 归档旧备份并可正常拨号。
11. 非 root ACL：read-only 用户只能 status/diag，无 apply/dial/hangup/migrate/relay 权限；写用户保存密码仍不泄露/不回显。
12. 检查敏感文件权限 (config/account 600, 迁移备份 700)；日志/logrotate; dmesg 无密码。

## 10. 后续建议（放 v0.3.0，优先级）

- P1：真正的常驻断线重连/守护（受控、退避、与 netifd 单触发源）；可选在线核验接口研究（rad_user_info）先单独安全评审。
- P1：如果常驻守护，增加状态/告警与日志轮转，保留现有锁。
- P2：为 ipparam/接口识别增加更多 OpenWrt 版本兼容或明确版本检查；支持多目标接口前要有可靠参数。
- P2：在 OpenWrt SDK 与 Linux CI 上跑整套（含真实 stat），补真机 ACL/浏览器测试。
- P2：更细的 DNS 白名单管理 UI/幂等审计与冲突恢复；更好的系统升级备份链。
- 不扩大范围：C pppd 插件、认证协议改写、IPoE/Portal v2、UDP 心跳、重大 UI 重设计。
