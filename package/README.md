# srun-core / luci-app-srun（v0.2.1-2）

> 本版移除了官网 IPv6 中继，保留原生 IPv6 状态与校园 DNS 例外。旧版用户请先看[升级与旧规则清理](../docs/guides/dns-migration.md)。

> 上一版修复与验收见 [修复与验收](../docs/history/v0.2.1/repair-plan.md)。初版说明见 [首轮交付记录](../docs/history/v0.2.1/implementation.md)
> 协议与重构依据：[Windows 客户端分析](../docs/research/windows-client.md)

## 1. 当前实现

`srun-core` 把 UCI 的原始账号本地部分 + 身份（可选 `realm_override`）通过唯一 `codec.sh` 动态生成 Srun CHAP Name；`pppd` wrapper 只按校园网目标接口匹配 `ipparam`，再把 `user`/`password` 追加给真正的 `/usr/sbin/pppd.real`。不重写 PPPoE/CHAP 状态机。

- 账号编码：`{S4} + %x(当天秒数+字节和) + CRLF + hex(每字节+4) + @realm`；`codec.sh` 唯一实现。
- 全新安装默认 `enabled=0`、`account=''`。未配置/未启用不安装/不修改 `/usr/sbin/pppd`，原 PPPoE 不受影响。
- wrapper 只处理 `ipparam == wan_iface` 且含 rp-pppoe 插件的调用；其它调用原样透传。`wan_iface` 必须是 `/etc/config/network` 中存在的 `proto=pppoe` 接口。
- 密码读 `network.<wan_iface>.password`；`network.<wan_iface>.username` 保持空。配置页密码留空=不修改、不回显。

## 2. 文件布局

```text
package/
├── build-ipk.js                    # Node.js ipk 打包器（当前发行方式）
├── deploy.ps1                      # 直接推文件（不混用 opkg）
├── srun-core/
│   ├── Makefile
│   ├── files/
│   │   ├── etc/config/srun         # UCI schema（0600）
│   │   ├── etc/uci-defaults/90_srun
│   │   ├── etc/init.d/srun
│   │   ├── usr/libexec/srun/
│   │   │   ├── codec.sh            # 唯一编码器
│   │   │   ├── lib.sh apply.sh status.sh diag.sh
│   │   │   ├── dial.sh hangup.sh redial.sh
│   │   │   ├── migrate.sh          # --check/--confirm/--rollback
│   │   │   └── uninstall.sh        # prerm 的安全 pppd 恢复
│   │   └── usr/share/srun/
│   │       ├── pppd-wrapper.sh     # 由 /usr/sbin/pppd 调用
│   │       └── collect-diag.sh     # 路由器诊断采集
│   └── test/                       # run.sh + 5 个子套件
└── luci-app-srun/
    ├── htdocs/luci-static/resources/view/srun/{config,status,diag}.js
    └── root/usr/share/{luci/menu.d,rpcd/acl.d}/luci-app-srun.json
```

`srun-core/files/` 是自包含的正式运行源码树；`build-ipk.js` 与 Makefile 均直接打包该目录，`pppd-wrapper.sh` 与 `collect-diag.sh` 自动安装到 `/usr/share/srun/`，不再存放在 `router/`，也不另存重复源码。`redial.sh` 与 `uninstall.sh` 也在其中，当前 IPK 已包含。

## 3. 安装 / 升级 / 卸载

### 构建与 opkg

```powershell
node package/build-ipk.js
# package/dist/srun-core_0.2.1-2_all.ipk
# package/dist/luci-app-srun_0.2.1-2_all.ipk
scp -O package/dist/srun-core_0.2.1-2_all.ipk package/dist/luci-app-srun_0.2.1-2_all.ipk root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'opkg install /tmp/srun-core_0.2.1-2_all.ipk /tmp/luci-app-srun_0.2.1-2_all.ipk'
```

- 这是 tar.gz 容器的 OpenWrt IPK（21.02 opkg 需要）；`debian-binary` + `control.tar.gz` + `data.tar.gz`。
- `srun-core` 的 `conffiles` 是 `/etc/config/srun`（0600）；`luci-app-srun` 无 conffiles。
- postinst 运行 `90_srun` + `apply.sh --heal` + `/etc/init.d/srun enable`，并检查关键返回码。全新或停用时不更换原版程序，不添加 DNS 条目。
- **从 0.2.0 升级**：`90_srun` 只补缺失字段，已有 `enabled`/`account`/`identity` 保留；仅在缺少开关值时初始化。纯旧脚本首次安装会继承旧启用标记。升级不调用 ifup/ifdown、不重启 WAN。`legacy_pending` 不自动迁移。
- 固件升级后：不要删除 `/usr/sbin/pppd.real`；直接 `/etc/init.d/srun heal`。新原版会经 `--version` 确认；旧备份（若也有效）归档为 `/usr/sbin/pppd.real.prev`，然后重新备份新版原版；无法可靠确认时拒绝覆盖并返回错误。原版备份路径是 **`/usr/sbin/pppd.real`**。
- prerm 只在 `opkg remove` 时执行 `uninstall.sh --restore-pppd`：仅当当前 pppd 是 wrapper 才恢复；先验证 `pppd.real` 非 wrapper、可执行且可运行。验证/恢复失败会以非零阻塞卸载，保留现场供人工检查。若 pppd 已是系统原版则不覆盖。
- 卸载保留 `/etc/config/srun`（opkg conffile），但恢复后删除 `/etc/srun.enabled`。v0.2.1 的 prerm 不再使用无校验的 `cp`。

### deploy.ps1（直接放文件）

```powershell
powershell -ExecutionPolicy Bypass -File package\deploy.ps1 -Target root@192.168.1.1 -Part all -Check
```

整棵树自动包含 `redial.sh`/`uninstall.sh`；.sh 755、`/etc/config/srun` 600（已存在默认保留）。不要混用 deploy 与 opkg。deploy 不自动拨号。

## 4. UCI schema 与运行期文件

`config srun 'main'` 常用项：

| 选项 | 默认 | 说明 |
|---|---|---|
| `enabled` | 0 | 全新默认 0；有效账号+接口才生效。0 时 wrapper 透传 |
| `account` | 空 | 原始本地账号部分；不含 @/#/realm |
| `identity` | student | student / teacher / other |
| `realm_override` | 空 | 高级覆盖；空=映射 |
| `autodial` | 0 | 1=启动时尝试拨号一次（不是持续重连） |
| `wait_seconds` | 900 | 等时间范围窗口上限 0..3600 秒 |
| `require_time` | 1 | 时间不通过完整日期/epoch 范围时禁止拨号；范围检查不是 NTP 证明 |
| `wan_iface` | wan | 必须是 network 中存在的 PPPoE 接口，wrapper 按 ipparam 精确匹配 |
| `log_file` | /tmp/srun-pppd.log | 由 `/etc/srun.log-file` 传给 wrapper |
| `compat.rebind_whitelist` | 1 | 只自动维护 nchu.edu.cn 的 dnsmasq rebind_domain；不关 rebinding 保护 |

运行期文件（apply 由 UCI 派生；全部原子写入、0600 除特别标注）：

- `/etc/srun.account` / `.identity` / `.realm`：账号/身份/有效 realm。
- **`/etc/srun.wan-iface`**：目标接口快照，wrapper 用它比较 `ipparam`。
- **`/etc/srun.log-file`**：wrapper 元数据日志路径。
- `/etc/srun.enabled` / `.manual`：有效启用标记 / 手动模式标记（manual 0644）。
- `/etc/srun/.account-mode`：账号模型标记。
- `/etc/srun/pppd-wrapper.sh`、`/etc/srun/codec.sh`（755）自愈持久副本。
- **`/etc/srun/rebind-managed`**：插件添加的 rebind_domain 条目清单（0600），关闭时只清这些。
- `/usr/sbin/pppd.real`（原版备份，755）；`/usr/sbin/pppd.real.prev`（升级归档）。

## 5. 旧配置迁移：显式确认，可回滚

1. 升级后旧 token/offset 现场保持原状（`legacy_pending`），旧 wrapper 仍工作；
2. `/usr/libexec/srun/migrate.sh --check` 只读；验证 16 位小写 hex、逐字节 -4 后的可打印 ASCII 与 byte_sum=old counter_offset；
3. 用户确认后 `migrate.sh --confirm`（或 LuCI 确认按钮）：备份旧 UCI/旧文件/旧 wrapper（0700 目录）后切换；失败自动恢复；
4. `migrate.sh --rollback [备份ID]` 恢复迁移涉及的字段、运行期文件和旧 wrapper，撤销插件新增的 DNS 条目。回滚不会覆盖整个 DHCP 文件或原版拨号程序。检测到拨号程序或备份已更新时停止。
5. 旧 token/offset 在确认后也不删除；`--check`/普通保存/postinst 不会自动 confirm。

迁移和 apply/heal 共用 BusyBox `mkdir` 互斥锁 `/tmp/srun.lock`（带 PID 过期回收），异常退出由 trap 清理。

## 6. 后端接口（命令行/JSON）

```text
/usr/libexec/srun/status.sh [--fast|--text]
/usr/libexec/srun/apply.sh [--commit|--heal|--form]
/usr/libexec/srun/dial.sh [--force] [--wait N]
/usr/libexec/srun/hangup.sh [--wait N]
/usr/libexec/srun/redial.sh [--wait N] [--phase all|down|up]
/usr/libexec/srun/diag.sh [--text|--bundle]
/usr/libexec/srun/migrate.sh --check|--confirm|--rollback [BACKUP_ID]
/usr/libexec/srun/uninstall.sh --restore-pppd
```

JSON 向后兼容：保留 `ok`、`message`、`changed`、`warnings`、`pending`/`already` 等；新增：

- 顶层 `code`：`OK`、`CONFIG_INVALID`、`DEPENDENCY_MISSING`、`IFACE_NOT_FOUND`、`IFACE_NOT_PPPOE`、`TIME_NOT_READY`、`WRAPPER_NOT_INSTALLED`、`UCI_COMMIT_FAILED`、`SYSTEM_ERROR`、`TIMEOUT`、`IFUP_FAILED`、`IFDOWN_FAILED`、`LOCK_BUSY`、`WAIT_CONNECTION`、`OLD_SESSION_PRESENT`、`PPPD_BACKUP_INVALID` 等；
- 顶层 `status`：`success` / `accepted` / `error`。
- `dial.sh` 已触发但 wait 内未建立：`ok:true,status:"accepted",pending:true,code:"WAIT_CONNECTION"`（不称成功）。
- `hangup.sh` 等待耗尽仍在线：`ok:false,status:"error",code:"TIMEOUT"`（不把请求已发送当成功）。
- `redial.sh` 两阶段；`--phase up` 若已有会话：`OLD_SESSION_PRESENT`，不重复 ifup。
- 命令行 --commit 继续处理默认 srun 暂存。网页专用 --form 接收固定字段，通过 uci -c 和 -t 在独立副本上使用临时包名。写回前核对原文件与默认暂存区。两种模式仅在明确提供新密码时更新所选 PPPoE 接口，密码留空保留原值。

status JSON 新增（0.2.1）：`state_code`、`setup_state`（unconfigured/invalid_config/configured_disabled/legacy_pending/core_broken/enabled）、`active`；`wan.interface_up/pppoe_session/ipv4_obtained/auth_confirmed(false)/iface_valid/iface_code/proto`；`time.basis`、`time.ntp_confirmed=false`；`compat.rebind_whitelist/rebind_candidate/rebind_managed`；`wrapper.real_valid/real_probe` 等。`connected` 的 state_text 是“IPv4 已获取，认证状态未确认”，不代表服务器认证通过。

## 7. LuCI 与 ACL

- 配置页使用 map.parse() 本地校验，禁止默认 write/remove 写入会话暂存。一次 fs.exec 发送 --form、接口、表单字段与可选密码。存在待处理的 srun 或 network 配置时先解决冲突并刷新页面。不要将会话目录与 /tmp/.uci 混用。
- 状态页：展示 setup_state/active、WAN 分层（接口/PPPoE/IPv4/认证未确认）、时间范围、DNS 白名单范围；重拨用 redial 两阶段并显示断开/连接/成功/断开失败/拨号失败/超时。
- ACL 不再给只读授权 `/usr/libexec/srun/*` exec：read.file 仅 `status.sh` 与 `diag.sh`；write.file 显式列出 apply/dial/hangup/redial/migrate 与 status/diag。移除无用 `network.interface.wan` ubus 授权、`/etc/config/srun` 直接读写、`/tmp/srun-pppd.log` 直接读取、file write ubus。UCI read/write 仍为 `srun` 与 `network`（配置页需要读 network 的接口/proto/密码存在性，写仅由后端密码事务做）。
- 改前端后：`/etc/init.d/rpcd restart`；清 `/tmp/luci-indexcache*` 等。

## 8. 安全与范围

- 所有真实账号/密码/pcap 不得进入仓库或测试；只使用合成数据。临时文件创建用 `umask 077`，敏感运行期文件 0600，迁移/事务目录 0700（Windows chmod 模拟，见测试说明）。
- DNS 白名单只允许 `nchu.edu.cn`，不信任任意 realm，不关闭 rebind_protection；停用和卸载只清理归属记录匹配的条目。应用时 DNS 失败会告警，卸载时清理失败应先解决冲突再重试。
- 不改变认证编码公式/时间计算/身份映射；不新增在线账号查询、C 插件、IPoE/Portal v2、UDP 心跳。
- **所有测试为离线 mock**；真实 Redmi AX3000/OpenWrt 21.02.7 的 v0.2.1 升级、自定义 WAN、真实重拨、DNS reload 与 ACL 仍待人工验收。

## 9. 离线回归

```sh
WORK=./.tmp-test sh package/srun-core/test/run.sh
```

统一入口在 Windows BusyBox 下通过 776 项断言。另有 Node.js 配置页测试，见 [测试说明](srun-core/test/README.md)。已确认真机安装成功和校园官网访问正常。Linux 权限、LuCI 完整操作流程和多接口拨号仍待专项验证。
