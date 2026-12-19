# srun-core / luci-app-srun（account 模型重构版）

> 协议与重构依据：[docs/09-windows-client-analysis-and-refactor.md](../docs/09-windows-client-analysis-and-refactor.md)。
> 真机验收历史：[docs/07-stage1-luci-app-delivery.md](../docs/07-stage1-luci-app-delivery.md)（旧 token 模型的记录；用户现场已反馈新 account 模型正常使用）。
> 项目总览：[README.md](../README.md)。

## 1. 当前实现一句话

`srun-core` 把 UCI 中的**原始账号本地部分 + 身份（可选 realm 覆盖）**通过唯一的 `codec.sh` 动态派生 Srun CHAP Name；wrapper 继续只做 `exec pppd.real "$@" user "$NAME" password "$PASSWORD"`，PPPoE/CHAP-MD5 仍由原版 pppd 完成。

```text
account = 原始本地部分（不含 @/#/realm）
identity = student | teacher | other
realm = realm_override（非空优先）或 codec 按 identity 映射
byte_sum = account 各字节和
encoded = account 每个字节 +4 后转两位小写 hex
counter = printf("%x", 本地当天秒数 + byte_sum)   # 不补零、不掩码
CHAP Name = "{S4}" + counter + 真实 CRLF + encoded + "@" + realm
```

- student → `stu.nchu.edu.cn`；teacher → `nchu.edu.cn`；other → `tmp`。
- 时区固定为校园时区 UTC+8（POSIX `CST-8`），一次 `date` 采样供 Name、日志、状态共用。
- 输入仅允许安全可打印 ASCII 本地账号；拒绝空白、控制字符、非 ASCII、`@`、`#`。非 ASCII 输入被明确拒绝，不支持任意 DLL 输入语法。
- 动态长度公式：`4 + len(counter) + 2 + 2*len(account字节) + 1 + len(realm)`。例如合成向量 `20230001` 在 01:02:03 为 42 字节，18:05:44 为 43 字节；教师/其他身份长度也不同。

## 2. 文件布局

```text
package/
├── README.md
├── deploy.ps1                         # 直接把 srun-core/files 与 router 资产推上路由器
├── build-ipk.js                       # Node.js ipk 打包器（当前发行方式）
├── srun-core/
│   ├── Makefile
│   ├── files/
│   │   ├── etc/config/srun             # 新 UCI schema（0600）
│   │   ├── etc/uci-defaults/90_srun    # 只补默认值；不自动迁旧 token
│   │   ├── etc/init.d/srun             # 对时闸门、apply/heal、拨号
│   │   └── usr/libexec/srun/
│   │       ├── codec.sh                # 唯一编码器 / realm 映射 / 时间采样
│   │       ├── migrate.sh              # --check / --confirm / --rollback
│   │       ├── lib.sh apply.sh status.sh diag.sh dial.sh hangup.sh relay.sh
│   └── test/                           # run.sh + codec/wrapper/migrate 子套件
└── luci-app-srun/
    ├── htdocs/luci-static/resources/view/srun/{config,status,diag}.js
    └── root/usr/share/{luci/menu.d,rpcd/acl.d}/luci-app-srun.json
```

`router/route-a/pppd-wrapper.sh` 和 `router/diagnostics/collect-diag.sh` 由 `build-ipk.js`/`deploy.ps1` 引用为 `/usr/share/srun/...`，不另存重复源码。

## 3. 安装 / 升级

### 3.1 build-ipk（推荐长期）

```powershell
node package/build-ipk.js
scp -O package/dist/*.ipk root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'opkg install /tmp/srun-core_*.ipk /tmp/luci-app-srun_*.ipk'
```

当前版本 0.2.0-1。`srun-core` 会包含 codec/migrate；`/etc/config/srun` 的 tar 权限是 0600，没有旧的 token ACL 写权限。
`postinst` 会执行 `90_srun` 与受保护的 `apply.sh --heal`——如果是未确认迁移的旧现场，`apply` 只报告 legacy_pending，不覆盖旧 wrapper。

### 3.2 deploy.ps1（直接放文件，适合开发机）

```powershell
powershell -ExecutionPolicy Bypass -File package\deploy.ps1 -Target root@192.168.1.1 -Part all -Check
```

它会按整棵树推送并自动包含 `codec.sh`、`migrate.sh`；`.sh` 为 755、`/etc/config/srun` 为 600。已有配置文件默认保留（`-Force` 先备份为 .bak），部署不自动重拨、不修改 WAN。
**不要混用 deploy.ps1 与 opkg**：文件清单会脱节。升级固件保留配置后，`/usr/sbin/pppd` 会变成新版原版 pppd、`/etc/srun/pppd.real` 可能过期；必要时执行：
```sh
rm -f /etc/srun/pppd.real
/etc/init.d/srun heal
```

## 4. UCI schema（`/etc/config/srun`）

`config srun 'main'`：

| 选项 | 默认 | 说明 |
|---|---|---|
| `enabled` | 1 | 日开关。0 时 wrapper 不改写 Name |
| `account` | 空 | **原始账号本地部分**；不含 @/#/realm。属可识别个人信息 |
| `identity` | `student` | `student` / `teacher` / `other` |
| `realm_override` | 空 | 高级覆盖；空=按 identity 映射，非空优先 |
| `autodial` | 0 | 1=对时后自动拨号；0=手动 |
| `wait_seconds` | 900 | 等对时上限（秒） |
| `require_time` | 1 | 时间未通过可信闸门时禁止拨号 |
| `wan_iface` | `wan` | PPPoE 所在 network 接口 |
| `log_file` | `/tmp/srun-pppd.log` | wrapper 日志位置；当前 wrapper 固定 /tmp 默认路径（改它会告警） |

`config compat 'compat'` 仍包含 `rebind_whitelist`、`relay_enabled`、`relay_base_ip`、`relay_iface`、`relay_ports`、`relay_resolver`、`relay_domain` 等，内容未变。
当前默认 schema **不包含** `token_file`、`counter_offset`、`verify_name_length`、旧 `realm`。它们是旧模型字段：升级后现场里未确认迁移的原值会被保留，确认迁移后备份并删除。

### 运行期文件（apply.sh 由 UCI 派生）

| 文件 | 权限 | 说明 |
|---|---|---|
| `/etc/config/srun` | 0600 | 唯一人工配置源，**含原始账号** |
| `/etc/srun.account` | 0600 | UCI account 的快照；不属于输出字段 |
| `/etc/srun.identity` | 0600 | 身份 |
| `/etc/srun.realm` | 0600 | 已解析的有效 realm（含 override） |
| `/etc/srun.enabled` / `manual` | 标记 | 与旧版本相同的 presence 标记 |
| `/etc/srun/.account-mode` | 标记 | 迁移完成/新模型启用后的持久标记，防止旧文件残留被误判为待迁移 |
| `/etc/srun/pppd-wrapper.sh`、`codec.sh` | 755 | /etc 持久副本，用于自愈 |

`account` 属于可识别个人信息：状态 JSON、诊断、日志、错误提示均不得输出完整账号、encoded 或完整 Name。需要脱敏时使用长度、counter、identity、realm。

## 5. 旧配置迁移：先保持旧路径，确认后才切换

新 wrapper **不读取**旧 token/offset，也不含 `%05x` 或 43 字节分支。因此升级时如果现场是旧模型：
1. 新包只装辅助脚本/包文件，**不覆盖** `/usr/sbin/pppd`、`/etc/srun/pppd-wrapper.sh`、旧 token/offset；旧 wrapper 继续生效，旧拨号闸门也继续放行。
2. `90_srun` 不自动迁旧字段（只补缺失的新默认值）；旧的 `.uci-imported` 不被当作“account 已迁移”。
3. 显式两步迁移：
   ```sh
   /usr/libexec/srun/migrate.sh --check     # 只读；旧 token -> 16 位小写 hex -> 每字节 -4 -> 8 字节账号
                                            # 验证全部是安全可打印 ASCII、byte_sum == 旧 counter_offset
   /usr/libexec/srun/migrate.sh --confirm   # 重新校验、备份、切换；必须用户主动确认
   /usr/libexec/srun/migrate.sh --rollback [备份ID]  # 不传 ID 用 latest；不自动拨号
   ```
   也可在 LuCI 配置页弹出的确认框点「确认迁移并切换」（同样调用该命令）。`--check`/普通保存/postinst/init 都不会自动确认。
4. 重装/卸载升级后旧包 `prerm` 可能把原版 pppd 放回 `/usr/sbin/pppd`；新版 `apply.sh --heal` 会在 legacy_pending 下从 `/etc/srun/pppd-wrapper.sh` 恢复旧 wrapper（不会装新 wrapper），避免页面误报 broken。
5. 确认前不写任何文件或备份。确认后先在 `/etc/srun/backups/<id>/`（0700）备份旧 UCI、token、offset、realm、旧 wrapper/installed pppd 等，再用 `uci set/delete` 把旧字段转换为 account/identity/realm_override 并调用 apply。失败会从备份恢复。
5. 旧 `/etc/srun.token`、`/etc/srun.offset` **确认后也不自动删除**，仍作为回滚/核对依据；等用户在一次真机验证成功后手工清理备份。备份内仍有旧敏感资料，不要外传。
6. 回滚恢复旧 UCI、运行期文件、旧 wrapper 源/已安装 wrapper；状态回到 `model=legacy, legacy_pending=true`。需要新模型再次拨号成功后才会达到最终验收。

迁移拒绝：token 不是 16 位小写 hex、解码后含非 ASCII/空白/控制字符/分隔符、byte_sum 不等于旧 offset、offset 非十进制整数、旧 UCI 与旧运行期文件冲突等 → 返回失败且原状保留。

## 6. 后端接口

```text
/usr/libexec/srun/status.sh [--fast|--text]   # 单个 JSON / 可读文本，唯一状态来源
/usr/libexec/srun/apply.sh [--commit|--heal]  # UCI -> 运行期文件；不重拨
/usr/libexec/srun/dial.sh [--force] [--wait N]
/usr/libexec/srun/hangup.sh [--wait N]
/usr/libexec/srun/relay.sh apply|status|stop
/usr/libexec/srun/diag.sh [--text|--bundle]
/usr/libexec/srun/migrate.sh --check|--confirm|--rollback [BACKUP_ID]
```

### status JSON 主要字段（0.2.0）

- 顶层：`state`、`state_text`、`state_reason`、`enabled`、`dial_mode`、`model`（`account|legacy|unconfigured`）、`apply {needed,reasons}`、`warnings[]`。
- `config`：`source`、`mode`、`identity`、`realm`、`realm_override`、`account_configured`、`account_len`、`legacy_pending`、`autodial`、`require_time`、`wait_seconds`、`log_file`、`wan_iface`。
- `auth`：`ok`、`reason`、`counter`、`counter_hex_len`、`name_len`（codec 实际组装出的字节数）、`expected_len`（动态公式）、`name_len_ok`、`encoded_len`、`last_attempt`、`last_counter`、`last_name_len`、`counter_delta_s`。**没有** token 相关字段，也不含完整账号/encoded。
- `wrapper` 的 `how`：`marker`（新版 codec wrapper）、`legacy-marker`（旧 wrapper 仍在）、`identical`、`plain`、`overwritten`、`missing` 等；account 模式下 `legacy-marker` 会被判问题，legacy 模式属正常。
- `time` 使用固定 UTC+8、单次采样；`srun_time_ok` 检查完整日期/epoch 范围（`SRUN_CODEC_MIN_YEAR`/`SRUN_CODEC_MIN_EPOCH`），不只是年份。`time.ok` 只代表范围可信，不证明已 NTP 同步。
- 其余 `wrapper/time/wan/ipv6/compat/logs` 的中继、rebind 诊断与旧版结构保持，UI 已同步。

### 状态机

`connected` / `dialing` / `unauth` / `time_wait` / `unconfigured` / `disabled` / `broken`。`legacy_pending` 不会落入 `unconfigured`；它继续按旧链路判 connected/unauth/time_wait/dialing。新的 account 模式下账号/身份无效才是 `unconfigured`。

### 日志

wrapper 每行只记：
```text
2026-12-18 01:02:03 CST counter=1013 name_len=42 counter_len=4 identity=student realm=stu.nchu.edu.cn
```
状态只读这个元数据；脱敏函数不再依赖旧 token 变量，并按 {S4} 记录截断/续行遮盖，不输出完整账号、encoded 或 Name。

## 7. LuCI

- **配置页**：[原始账号（本地部分）] [宽带密码] [身份（学生/教师/其他）] [realm 覆盖（高级，可留空）]，不再有 token 输入、counter offset、强制 43 字节选项。宽带密码留空=不修改，已保存值不回显；填写后通过 LuCI `uci.set('network','wan','password',...)` 写入，`apply.sh --commit` 会同时提交 `srun` 和 `network`。页面需要 `network` UCI 的 read/write ACL（已添加）。JS 只做明显的输入形状校验；权威校验在 codec/apply。旧现场加载时只运行 `migrate.sh --check`，用户点确认才调 `--confirm`。
- **状态页**：模型、身份/realm、账号已配置（只显示长度）、实际/动态期望 Name 长度、counter 位数、encoded 长度、最后拨号元数据；不显示完整账号或 encoded。
- **诊断页**：账号配置（替代旧 token 检查）、动态长度、wrapper 新旧、时间、apply、WAN/rebind/中继等；`--bundle` 再调用 `srun_redact`。
- 保存流程保持重要约束：`form.Map.save()` → `apply.sh --commit`（路由器上 commit srun + network 并下发）；保存本身不自动拨号，弹框询问才重拨。**不要**用 `ui.changes.apply()/map.apply()/uci.apply()`，也不要改 `render()` 的 `return m.render()`（详见 docs/06 的 LuCI 坑）。ACL 仍只允许 `/usr/libexec/srun/*` exec 和 srun UCI 读写；已移除 `/etc/srun.token` 写权限，不直接暴露 `/etc/srun.account`。
- 改完前端后：`/etc/init.d/rpcd restart` 并清 `/tmp/luci-indexcache*`、`/tmp/luci-modulecache*`。

## 8. 安全与范围

- 不要提交真实账号、旧 token、完整 CHAP Name、密码或 pcap；测试只用 docs/09 的合成账号/向量。
- UCI 和运行期 account 文件必须 0600；备份目录 0700；更改权限靠 apply/deploy/build 的安装逻辑。
- 不重写 PPPoE、CHAP-MD5；不实现 IPoE/Portal v2、已废弃 UDP 心跳、C pppd 插件或 IPv6 中继改造。
- 无 RTC 对时仍是工程前提；自动化只做状态检测与闸门，不能保证离线时间正确。
- 本轮实现由 AI 离线完成，未直接操作路由器；用户现场反馈新模型常规时段正常。无补零 counter 的低位窗口（01:01:25～18:05:24）和教师/其他 realm 的服务器接受度仍需用户本人账号另做一次安全验证。

## 9. 回归测试

```sh
WORK=./.tmp-test sh package/srun-core/test/run.sh
```

本轮实际结果（Windows BusyBox 离线环境）：主套件 **39 场景 / 272 断言**；`test-codec.sh` 61、`test-wrapper.sh` 39、`test-migrate.sh` 85，**合计 466 断言通过**。
覆盖点：黄金向量逐字节（真实 0d0a/42 字节）、18:05:44 的 4→5 位边界、00:00/跨午夜/无掩码、不同账号/长度、student/teacher/other/override、非法输入、时间注入/固定时区；wrapper 实际 argv、一次 date 采样、透传/disabled/fail-closed；旧 token 检查/确认/回滚/错误 offset/大写/长度/非法字符、legacy 现场 dial 与 90_srun 保护；原中继/rebind/apply/heal/dial/hangup/diag 场景保留。详见 [test/README.md](srun-core/test/README.md)。

注：Windows BusyBox 的 argv 跨进程边界会丢失 CR；`test-wrapper.sh` 只在该平台对 argv 比较做 CR 归一，codec 的精确字节断言始终严格。Linux CI 应保持严格逐字节。
