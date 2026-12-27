# 阶段 1 交付总结与运维记录（含 2026-12-18 account 重构）

> **现行状态：2026-12-18 账号模型重构已完成 P0/P1；本文件中的“阶段 1 已验收”只指旧 token/offset 模型的真机历史。**
> 新模型以 [Windows 客户端分析](../../research/windows-client.md)、[README.md](../../../README.md)、[package/README.md](../../../package/README.md) 为准；旧协议结论不再有效。用户现场反馈新版已正常安装使用；低位 counter 窗口（01:01:25～18:05:24）及教师/其他身份等边界尚未专门复验。

## 1. 现阶段交付

- `srun-core`：新 UCI schema（account/identity/realm_override）、`90_srun`（不自动迁移旧现场）、`init.d`、`codec.sh`（唯一编码/身份映射/时间采样）、`migrate.sh`（check/confirm/rollback）、`lib/apply/status/diag/dial/hangup/relay`。
- `luci-app-srun`：配置页输入原始账号/宽带密码/身份/高级 realm 覆盖并显式确认迁移；状态页显示动态 Name 长度、counter 位数、账号长度；诊断页检查账号配置与动态长度；ACL 不再写旧 token 文件。
- 打包：`build-ipk.js` 生成 `srun-core_0.2.0-1_all.ipk` / `luci-app-srun_0.2.0-1_all.ipk`，包含 codec/migrate，`/etc/config/srun` 权限 600。`deploy.ps1` 同样包含 codec 并设置 600。
- 回归：主套件 39 场景/272 断言 + codec 61 + wrapper 39 + migrate 94 = 466 断言通过（Windows BusyBox 离线实测，2026-12-18）。Ubuntu CI 未在本轮复核。

## 2. 重构前的阶段 1（历史）

阶段 1 把旧版 Route A wrapper 包装成了 LuCI 三页 + UCI + ipk；旧模型用 `/etc/srun.token`、`/etc/srun.offset`、`/etc/srun.realm` 和 `%05x` 生成补零 counter，强制 43 字节。它曾在本人账号晚间旧模型上真机拨号成功，但那只是同一 8 位数字账号/学生 realm 的“碰巧可用”。

阶段 1 旧交付的其他内容仍可作为工程参考：对时闸门、wrapper 自愈、三页 UI 的交互约束、中继/rebind 独立功能、错误排查方法。旧 UCI 字段和旧测试数量（32 场景/170 断言）只属历史，不再是现行接口。

## 3. 架构（现行）

```text
LuCI 三页 → fs.exec → /usr/libexec/srun/*.sh
UCI /etc/config/srun ─apply.sh→ /etc/srun.account|realm|identity|enabled|manual
pppd wrapper → codec.sh（1 次 UTC+8 date 采样）→ {S4}<counter>CRLF<encoded>@<realm>
             → exec pppd.real "$@" user "$NAME" password "$PASSWORD"
init.d → 对时闸门 / wrapper+codec 自愈 / 拨号时机
```

* 动态长度由 codec 推导，不是固定 43；教师/其他身份、凌晨/上午分别可能是 30～44 字节等，以实际推导为准。
* 配置写入只发生在用户保存后的 `apply.sh --commit`，保存不自动重拨。
* 旧现场 `legacy_pending`：旧 wrapper/旧文件不动；确认迁移后才备份并切换。**未确认前旧路径仍可拨号**。
* 自愈把新版 wrapper 与 codec 放到 `/etc/srun/` 持久副本；不再有用旧 token 计算 Name 的新 wrapper 分支。

## 4. 旧阶段真机已验证（历史）/ 新模型待验证

### 4.1 历史已验证（旧 token 模型）

- 旧版 UCI、LuCI 三页、保存不自动重拨、中继 443、诊断页、零配置旧模型迁移；
- 旧 wrapper 在本人账号晚间成功；固定/旧 counter 失败说明服务器会校验 counter（当时结论仍可作服务器行为依据）。
- 当时 32/170 断言全过；旧 pcap 都来自同一账号晚间。

### 4.2 新模型：现场已用，仍待边界复验

1. 本人在安全时段、明确同意后做一次新模型真机拨号，记录本地时间、counter、实际/期望 Name 长度、identity/realm（不公开完整 Name）。
2. 旧配置 `migrate.sh --check → --confirm` 现场演练、`--rollback` 恢复演练；确认前旧路径持续可用。
3. 早上/凌晨短 counter（41/42）以及教师/other realm 的服务器接受度；离线只能验证公式。
4. LuCI 真实浏览器三页、迁移弹窗、ipk opkg 安装、固件升级后 codec 自愈。
5. 旧阶段仍列的 6 项待验证之外，本轮新增真机缺口如上；不要把旧真机成功套给新模型。

## 5. 仍有效的工程坑（别回退）

**LuCI**

- `render()` 必须原样 `return m.render()`，不要包容器；额外提示用 ui.showModal/addNotification。
- 保存链路 `form.Map.save()` → `apply.sh --commit`（路由器上 uci commit + 下发）。不要用浏览器 `uci.apply()`，部分固件 RPC 返回 ubus code5 NO_DATA；不要用 `ui.changes.apply()/map.apply()` 盖掉自己的重拨提示。
- `uciname` 不认连字符，接口名用自定义校验。
- 配置页加载只 `migrate.sh --check`，用户确认才 `--confirm`；不要自动迁移或自动重拨。

**shell / busybox**

- 状态类脚本不要 `set -u`；单项失败只降权 warning/空值。
- 拼 JSON 不要在双引号 shell 字符串里裸写 JSON 引号；用 printf 的 %s 参数 + `srun_json_str`。
- awk 的 $4 不要过度反斜杠转义；busybox stat 不一定有 -c，用 `srun_file_mode` 回退。
- 字节长度/字符校验必须 `LC_ALL=C`；账号、realm 的非法输入必须 fail closed。
- 不要维护第二份账号公式：所有调用 lib/status/diag/wrapper/测试都调用 codec.sh。
- 不把真实账号/token/encoded/完整 Name 写日志、状态、诊断或测试。

**平台 / 打包**

- Windows BusyBox 的 argv 跨进程边界会丢 CR（wrapper 的严格字节测试在 Windows 上做了 CR 归一，codec 全字节断言不变；Linux CI 应严格逐字节）。
- Windows/NTFS chmod 不生效；测试不强依赖权限位。PowerShell 5.1 UTF-8 无 BOM 会按 GBK；`deploy.ps1` 必须保留 BOM。
- PowerShell 管道会破坏二进制；`scp -O` 用于 dropbear。当前 ipk 必须是 tar.gz 容器（`head -c2` = 1f 8b），不是传统 ar。
- `WORK` 唯一，并发回归会互相污染。动作脚本用独立进程 run-action.sh。
- uhttpd 占 0.0.0.0:80 会让中继 HTTP 跳 LuCI；要么把 80 从访问路径移除/绑定 LAN IP，要么只用 443。属独立旧功能，未改。
- 固件升级后 `pppd.real` 可能是旧版；诊断会 `--version` 检查并提示重备。

## 6. 常用命令

```sh
/usr/libexec/srun/status.sh --text
/usr/libexec/srun/diag.sh --text
/etc/init.d/srun status
/etc/init.d/srun heal
/usr/libexec/srun/migrate.sh --check
/usr/libexec/srun/migrate.sh --confirm
/usr/libexec/srun/migrate.sh --rollback
```

部署/完整 UCI/接口契约见 [package/README.md](../../../package/README.md)；历史抓包记录顶部有更正横幅；历史路线图/旧 C 计划只作历史记录，不能照旧实现。
