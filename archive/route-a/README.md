# Route A：pppd wrapper（account 模型，已归档说明）

> **归档历史方案**：本目录只保留旧安装器、旧 init 与说明。正式 wrapper 源码已迁至 [package/srun-core/files/usr/share/srun/pppd-wrapper.sh](../../package/srun-core/files/usr/share/srun/pppd-wrapper.sh)，随 srun-core 包安装，不再依赖 `router/`。普通用户无需执行本目录任何脚本。
>
> 2026-12-18 重构后的说明。旧版本的“读取 token/offset、%05x、固定 43 字节”仅见历史文档与备份，不再有效。完整依据见 [Windows 客户端分析](../../docs/research/windows-client.md)。

适用：Redmi AX3000 / OpenWrt 21.02.7 / pppd 2.4.8。现行 wrapper 安装为 `/usr/sbin/pppd`（源码见 [package/srun-core/files/usr/share/srun/pppd-wrapper.sh](../../package/srun-core/files/usr/share/srun/pppd-wrapper.sh)）；原 pppd 在 `/usr/sbin/pppd.real`。本归档目录不保留 wrapper 副本。

## 1. 它做什么

wrapper 只处理本项目的 Srun PPPoE 调用：

```text
非 rp-pppoe.so 调用或 srun.enabled 不存在 → 原参数 exec pppd.real
否则：
  读 /etc/srun.account、/etc/srun.realm、/etc/srun.identity
  调用 /usr/libexec/srun/codec.sh：
     一次 date 采样（固定 UTC+8）
     byte_sum / encoded / counter = %x 不补零不掩码
     Name = {S4}<counter>CRLF<encoded>@<realm>
  动态长度校验（等于 codec 推导的 expected_len）
  记一行元数据日志到 /tmp/srun-pppd.log
  读取 network.wan.password
  exec pppd.real "$@" user "$NAME" password "$PASSWORD"
```

- 仍使用 `exec "$REAL" "$@" user "$NAME" password "$PASSWORD"`；不改写 PPPoE/CHAP-MD5，不用 `eval`。
- `network.wan.username` 必须为空；密码仍保留在 `network.wan.password`。
- 日志只写采样时间、counter、name_len、counter_len、identity、realm；无账号、encoded 或完整 Name。
- wrapper 不含旧 token/offset 分支。未迁移的旧现场继续用已安装的旧 wrapper，不要把这个新脚本手动盖上去。

## 2. 配置源与安装

唯一人工配置源是 UCI（见 [package/README.md](../../package/README.md) §4）：

```uci
option account '...'          # 原始账号本地部分，不是 token
option identity 'student'     # student | teacher | other
option realm_override ''      # 可选高级覆盖
```

`apply.sh` 把 `/etc/srun.account`、`/etc/srun.realm`、`/etc/srun.identity` 写成运行期快照；状态只显示派生长度/counter，不输出原始账号。安装新版本请用 `package/deploy.ps1` 或 `srun-core` ipk。

**原独立安装器已停用**：本目录 [install.sh](install.sh) 现在只会提示使用 srun-core 并以非零退出，不再写旧 offset/token 文件。原来的 [srun.init](srun.init) 只作历史文件保留；不要用于新安装。

## 3. 旧现场迁移（最重要）

安装新版 srun-core（或 deploy）**不会**自动替换线上旧 wrapper：

- 旧 `/etc/srun.token`、`/etc/srun.offset`、`/etc/srun.realm`、旧 `/usr/sbin/pppd`、旧 `/etc/srun/pppd-wrapper.sh` 保持原样；
- 90_srun/apply/init/dial 识别 legacy_pending，不把旧现场误判成 unconfigured，也不会因缺 account 拒绝旧路径拨号；
- 在 LuCI 配置页确认，或显式执行：
  ```sh
  /usr/libexec/srun/migrate.sh --check
  /usr/libexec/srun/migrate.sh --confirm
  ```
- 确认成功后备份旧文件到 `/etc/srun/backups/<id>/`，安装新 wrapper 与 codec，apply 写新运行期快照。旧 token/offset 不自动删除。
- 回滚：`/usr/libexec/srun/migrate.sh --rollback [备份ID]`，不自动重拨。更多细节与边界见 package/README。

## 4. 自愈与固件升级

`apply.sh --heal` / `/etc/init.d/srun heal` 会在非 legacy 状态检查并安装新版 wrapper；同时把共享 codec 保存到 `/etc/srun/codec.sh`（wrapper 找不到 /usr 路径时的 /etc 持久副本）。自愈会使用新版 source：

- `/etc/srun/pppd-wrapper.sh`
- `/etc/srun/codec.sh`
- `/usr/sbin/pppd`（由 apply/wrapper source 安装）

保留配置升级固件后，`/usr/sbin/pppd` 可能变成新原版，`/usr/sbin/pppd.real` 可能过期。**不要手工删除 pppd.real**；直接执行（v0.2.1 会验证原版与备份）：
```sh
/etc/init.d/srun heal
```
新版原版会重新备份，旧备份归档为 `/usr/sbin/pppd.real.prev`；无法确认时拒绝覆盖并提示人工检查。先确认当前不在 legacy_pending（账号未确认迁移时不要调用可能会误触网络的动作；自愈本身不拨号）。

接口匹配：wrapper 只处理 `ipparam` 等于 `/etc/srun.wan-iface` 的 PPPoE 调用，其它连接透传。启用需存在且 `proto=pppoe` 的 network 接口。默认配置 enabled=0。

## 5. 检查

```sh
date
cat /tmp/srun-pppd.log       # 只有元数据
logread | grep -i pppd
/usr/libexec/srun/status.sh --text
```

新模型的失败排查重点：

- `account/identity runtime files missing`：apply 未成功，或已有 account 配置却仍是旧 wrapper —— 本次先确认迁移/保存配置；
- `invalid account/identity configuration`：账号本地部分含非法字符、realm 不合法或身份未知；
- `system time is not plausible`：无 RTC 冷启动时间未就绪，等 NTP；`require_time=1` 会挡住 dial；
- `CHAP Name length check failed`：codec/配置异常，检查账号/身份/realm 与 codec 文件是否被篡改；
- 非 43 字节不是错误：凌晨 41/42、教师/其他身份更短都是合法的，以动态 expected_len 为准。

## 6. 安全

- 不公开账号、旧 token、encoded/完整 Name、密码或 pcap；
- `/etc/srun.account` 与 UCI 的账号相关文件应 0600，迁移备份目录 0700；
- 只用于本人账号合法接入，不绕过计费/限速/配额/设备限制。
