# NCHU Srun 校园网 OpenWrt 认证项目 —— 完整项目手册

> v0.2.1-2 已移除官网中继，升级前请看[官网直连与旧规则清理](15-v0.2.1-2-direct-dns.md)。

> 更新：2026-12-25（v0.2.1 稳定性修复；初版见 [首轮交付](12-v0.2.1-stability-fixes.md)，当前进度见 [修复验收](14-v0.2.1-repair-plan.md)）。原 2026-12-18 重构记录保留。新读者先看 [README.md](../README.md)、[package/README.md](../package/README.md) 与权威依据 [docs/09-windows-client-analysis-and-refactor.md](09-windows-client-analysis-and-refactor.md)。
>
> **历史说明**：本手册重构前的“16 位固定 token / 411 / 43 字节 / /etc/srun.offset”段落是旧模型的过时结论；旧版本可在 Git 历史中查看，不再作为实现依据。2026-12-18 前的阶段 1 真机记录仍有效，但只证明了旧模型/旧交互链路；新 account 模型用户现场反馈已正常使用；低位 counter 窗口、教师/其他身份等边界仍待专门复验。

## 1. 项目一句话

标准 **PPPoE + CHAP-MD5**，由 OpenWrt 的 pppd 2.4.8 完成；`/usr/sbin/pppd` 是本项目 shell wrapper，它按共享 `codec.sh` 从**原始账号 + 身份/realm + 单次本地时间采样**动态生成 S4 CHAP Name，再 `exec /usr/sbin/pppd.real ... user "$NAME" password "$PASSWORD"`。不是私有 PPPoE 协议，也不重写 PPPoE/CHAP 状态机。

```text
local = 原始账号本地部分（不含 @/#）
identity = student | teacher | other
realm = realm_override（非空优先）或 identity 映射
byte_sum = local 各字节和
encoded = local 每字节 +4 后两位小写 hex
counter = printf("%x", 本地当天秒数 + byte_sum)    # 不补零、不掩码
Name = "{S4}" + counter + 真实 CRLF + encoded + "@" + realm
长度 = 4 + len(counter) + 2 + 2*len(local字节) + 1 + len(realm)
```

- student→stu.nchu.edu.cn；teacher→nchu.edu.cn；other→tmp。
- 合成黄金向量：`20230001`+学生，01:02:03 → counter `1013`、encoded `3634363734343435`、42 字节；18:05:44 → `10000`、43 字节。不要拿任何真实账号做文档/测试。
- 时间固定 UTC+8（POSIX `CST-8`），一次 date 采样供 Name/日志/状态共用。
- account 仅接受安全可打印 ASCII 本地部分，拒绝空白、控制字符、非 ASCII、@、#。这是刻意收窄的输入契约。

## 2. 时间线（保留历史，已标识误判）

| 时间 | 阶段 | 结果/备注 |
|---|---|---|
| 2026-11-04 | 抓包 01–03 | 确认标准 PPPoE+CHAP-MD5、S4 用户名；当时对 token/411 的解释后来被更正 |
| 2026-11-21 | 抓包04 + Windows 测试 | 当时把 counter 归为“本地秒数+411”；仅为同账号晚间样本 |
| 2026-11-28 | Windows 成功包 | 实际 CHAP Success |
| 2026-11-30 | 路由器手动 pppd / Route A | wrapper 自动拨号成功（旧模型） |
| 2026-12-06 | 对时闸门/自愈/校园服务 | 无 RTC、IPv6-only 主站、DNS rebind 等工程处理 |
| 2026-12-13 | 阶段 1 LuCI+ipk | 三页、UCI schema、32 场景/170 断言、历史真机验收 |
| 2026-12-18 | account 模型重构（本轮） | 单 codec、account+identity、显式迁移、动态长度、466 断言离线通过；现场常规时段正常，低位窗口未复验 |

## 3. 现行架构与配置

```text
LuCI 三页（客户端 JS） ──fs.exec──► /usr/libexec/srun/*.sh
                                    ├ codec.sh（唯一编码）
                                    ├ apply/status/diag/dial/hangup/redial
                                    └ migrate.sh（--check/--confirm/--rollback）
UCI /etc/config/srun（唯一人工源，0600）
  ──apply.sh──► /etc/srun.account(0600) / .identity / .realm / enabled / manual
  ──wrapper──► codec 生成 Name ──exec pppd.real──► CHAP-MD5/IPCP/IPv6CP
```

### UCI 关键项

```uci
config srun 'main'
    option enabled '1'
    option account ''             # 原始账号本地部分，不是 token
    option identity 'student'     # student | teacher | other
    option realm_override ''      # 高级覆盖，可空
    option autodial '0'
    option wait_seconds '900'
    option require_time '1'
    option wan_iface 'wan'
```

- 不再有现行语义的 `token_file`、`counter_offset`、`verify_name_length`、旧 `realm`。
- `network.wan.username` 必须为空；`network.wan.password` 继续保存在 UCI，并可在同一个 LuCI 配置页的「宽带密码」栏更新（留空不修改、不回显旧值；保存同时提交 network）。
- v0.2.1 新增 /etc/srun.wan-iface、/etc/srun.log-file、/etc/srun/rebind-managed；自定义 WAN 仅支持 network 中 proto=pppoe 的接口，wrapper 按 ipparam 精确匹配；
- /etc/srun.account 与 /etc/config/srun 600；状态/诊断/日志只给长度、counter、identity、realm，不给完整账号、encoded 或完整 Name。
- 详细字段/接口见 [package/README.md](../package/README.md) §4–§6。

### 迁移（不可跳过）

安装新包时旧现场保持 `legacy_pending`：旧 wrapper 和旧 token/offset 原样不动，新代码不会让它变 unconfigured。用户确认后执行 `migrate.sh --confirm`（或 LuCI 弹框）。它先验证 16 位小写 hex -> 每字节 -4 -> 安全可打印账号 -> byte_sum==旧 offset，备份到 `/etc/srun/backups/<id>/`（0700）后切换；失败不改文件，旧 token/offset 不自动删除。`migrate.sh --rollback [id]` 可回滚；不自动拨号。详见 package README §5。

## 4. 运维与已知环境事实

- 路由器无 RTC：冷启动时间不准则 counter 错，`require_time=1` 先等对时；时间判定用固定 UTC+8 的完整日期/epoch 范围，不只是年份。软件范围检查不等于证明 NTP 已同步。
- 固件升级可能覆盖 `/usr/sbin/pppd`；`apply.sh --heal`/`init.d srun heal` 保持 wrapper 与 codec 的 /etc 持久副本。若 `pppd.real` 过期：**不要手工删除**；直接 `/etc/init.d/srun heal`（v0.2.1 会验证并归档为 `/usr/sbin/pppd.real.prev` 后重备；不可靠则拒绝）。路径是 `/usr/sbin/pppd.real` 不是 /etc。HEAL 不拨号。
- 宿舍网实测 `www.nchu.edu.cn` 有可用的校园网 IPv4 地址。保留校园 DNS 例外，移除官网中继。
- 校内域名解析到 10.1.x 时仍需 dnsmasq rebind 白名单。
- 已知ipk tar.gz 容器、LuCI/Windows 踩坑等见 [docs/06-pitfalls.md](06-pitfalls.md)、[docs/07](07-stage1-luci-app-delivery.md)。
- 不实现 IPoE/Portal v2 或客户端未调用的 UDP 心跳；C pppd 插件未实施，计划已更正见 [C-PPPD-PLUGIN-PLAN.md](C-PPPD-PLUGIN-PLAN.md)，旧提示词已撤回。

## 5. 文件与文档地图

- 入口：[README.md](../README.md)
- 安装/UCI/接口/迁移：[package/README.md](../package/README.md)
- 权威协议依据：[docs/09](09-windows-client-analysis-and-refactor.md)
- 实现：package/srun-core/files/usr/libexec/srun/ 的 codec/lib/apply/status/diag/dial/migrate 等；wrapper 在 [router/route-a/pppd-wrapper.sh](../router/route-a/pppd-wrapper.sh)
- 测试：[package/srun-core/test/README.md](../package/srun-core/test/README.md)
- 阶段1旧验收与新模型待办：[docs/07](07-stage1-luci-app-delivery.md)
- 历史抓包报告（顶部已标注更正）：[captures/README.md](../captures/README.md)
- 历史路线图：[docs/03](03-openwrt-roadmap.md)；历史初始方案：[docs/history/00-initial-plan.md](history/00-initial-plan.md)

## 6. 当前验证状态

**v0.2.0 历史离线实测**：主套件 39 场景/272 断言，codec 61、wrapper 39、migrate 94，合计 466 断言通过。**v0.2.1 离线测试见 [测试说明](../package/srun-core/test/README.md)。**未做真实拨号、未改 WAN/firewall/dnsmasq、未写路由器、未访问真实认证接口。

**已验证（现场反馈）**：新包装入、LuCI 配置、原账号迁移切换与常规时段拨号正常。**尚未验证**：01:01:25～18:05:24 的低位 counter（无补零/42 字节）窗口、教师/其他身份服务端接受度、正式回滚演练、冷启动/对时与固件升级后自愈等边界。旧阶段1真机成功只属于旧 token/offset 模型，不能替代这些验证。

## 7. 安全

- 不公开完整账号、旧 token、encoded、完整 CHAP Name、密码、pcap；不要上传 private/、pcap、.secrets、诊断原文。
- 新测试只用 docs/09 的合成账号/黄金向量；UCI/config 600、运行期 account 600、迁移备份 700。
- 只用于本人账号合法接入，不绕过计费、限速、配额或设备限制。
