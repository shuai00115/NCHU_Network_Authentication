# luci-app-srun / srun-core —— 阶段 1 交付

> 对应 [docs/C-PPPD-PLUGIN-PLAN.md](../docs/C-PPPD-PLUGIN-PLAN.md) §3「阶段 1」。
> 目标：**不需要 SDK**，把文件放进路由器就能验证；不改变现有认证路径，随时可回滚。
> 交接材料：[阶段 1 交付总结 / 真机验收记录 / 运维手册](../docs/07-stage1-luci-app-delivery.md)；阶段 2（C pppd 插件）提示词见 [docs/08-stage2-c-plugin-prompt.md](../docs/08-stage2-c-plugin-prompt.md)。

## 1. 本轮交付了什么

| 交付物 | 状态 |
|---|---|
| 包目录结构（srun-core + luci-app-srun + Makefile） | ✅ 本轮 |
| UCI schema `/etc/config/srun` + 零配置迁移 `/etc/uci-defaults/90_srun` | ✅ 本轮 |
| `lib.sh`（公共函数：读配置 / 校验 token / 算 counter / 拼 JSON / 脱敏） | ✅ 本轮 |
| `status.sh`（状态采集，JSON + 人读两种输出） | ✅ 本轮 |
| 回归测试（32 个场景、170 条断言，跑在 busybox 上） | ✅ |
| `deploy.ps1`（Windows 一键推文件：`scp -O` + 远端安装脚本，自动 LF / chmod） | ✅ |
| `apply.sh`（UCI → `/etc/srun.*`、按需修 wrapper、`--heal` 一键自愈） | ✅ |
| `dial.sh` / `hangup.sh`（拨号 / 断开，带前置闸门） | ✅ |
| LuCI 状态页 `view/srun/status.js` | ✅ |
| LuCI 配置页 `view/srun/config.js` | ✅ |
| `relay.sh`（中继下发：socat + dnsmasq `address=`） | ✅ |
| `diag.sh` + 诊断页 `view/srun/diag.js` | ✅ |
| `etc/init.d/srun` 改读 UCI | ✅ |

**阶段 1 的后端已经完整**：配置页保存 → `apply.sh --commit`（在路由器上 commit + 下发）→ `/etc/srun.*`；
开机脚本也改成读 UCI，所以 `enabled` / `require_time` / `wait_seconds` / `autodial` / `wan_iface` **真的生效**。
按需求**保存不会自动重拨**，只弹窗询问要不要立刻重拨；中继由 `relay.sh` 与诊断页管理。

## 2. 目录结构

```text
package/
├── README.md                                  # 本文件
├── deploy.ps1                                 # ✅ Windows 直接放文件部署
│
├── srun-core/                                 # ✅ 后端（阶段 1 就要装）
│   ├── Makefile                               # ✅ 以后有 SDK 时打 ipk
│   ├── files/
│   │   ├── etc/
│   │   │   ├── config/srun                    # ✅ UCI schema
│   │   │   ├── uci-defaults/90_srun           # ✅ 默认值 + 旧部署迁移
│   │   │   └── init.d/srun                    # ✅ 读 UCI 的守护脚本
│   │   └── usr/
│   │       ├── libexec/srun/
│   │       │   ├── lib.sh                     # ✅ 公共函数
│   │       │   ├── status.sh                  # ✅ 状态采集
│   │       │   ├── apply.sh                   # ✅ UCI -> /etc/srun.*（--heal 一键自愈）
│   │       │   ├── dial.sh / hangup.sh        # ✅ 拨号 / 断开
│   │       │   ├── relay.sh                   # ✅ 中继下发（socat + dnsmasq）
│   │       │   └── diag.sh                    # ✅ 结构化诊断 + 诊断包
│   │       └── share/srun/                    # ⬜ pppd-wrapper.sh / collect-diag.sh
│   │                                          #    由 deploy.ps1 推送；打 ipk 前复制进 files/
│   └── test/                                  # ✅ 回归测试
│       ├── run.sh  mocks.sh  run-action.sh  README.md
│
└── luci-app-srun/                             # ✅ 前端
    ├── Makefile
    ├── htdocs/luci-static/resources/view/srun/  # ✅ status.js / config.js / diag.js
    └── root/usr/share/
        ├── luci/menu.d/luci-app-srun.json     # ✅ 菜单（状态/配置/诊断）
        └── rpcd/acl.d/luci-app-srun.json      # ✅ ACL（fs.exec 白名单）
```

> `pppd-wrapper.sh` 与 `collect-diag.sh` **不在 package 树里存第二份**，避免两份漂移：
> `deploy.ps1` 直接从 [router/route-a/pppd-wrapper.sh](../router/route-a/pppd-wrapper.sh) 推
> `/usr/share/srun/`；打 ipk 时再复制进 `files/`（Makefile 里有注释）。

## 3. 直接放文件验证（没有 SDK）

### 3.1 推荐：deploy.ps1（一条命令，两次密码）

```powershell
powershell -ExecutionPolicy Bypass -File package\deploy.ps1 -Target root@192.168.1.1 -Check
```

它做三件事：

1. 本地把 `srun-core/files/` 整棵树规范成 LF，放进 `%TEMP%\srun-deploy-<时间戳>\`（新加脚本不用改部署脚本）；
2. `scp -O -r` 把该目录推到 `/tmp/`（一次密码）；
3. `ssh` 执行目录里的 `install.sh`：`cp` 到位、`chmod` 755、跑 `90_srun`、`-Check` 时再打状态（一次密码）。

`-DryRun` 不连路由器，只生成暂存目录 + 安装脚本并打印出来，可手工复制执行。

**为什么必须是 `scp -O`**：OpenSSH 9 起 `scp` 默认走 SFTP，而 OpenWrt 的 dropbear 只支持老的 scp 协议。
`deploy.ps1` 先试 `-O`，本机不支持才回退默认协议。

**为什么不用 base64 / tar 管道**（这两条实测都失败）：

| 试过的做法 | 现象 | 原因 |
|---|---|---|
| `ssh + base64` | `路由器缺少 base64 applet` | 该固件 busybox 没编译 base64 applet |
| `tar -cf - . \| ssh ... "tar -xf -"` | `tar: invalid tar magic` | PowerShell 把管道当文本处理，二进制流被转码 |
| tar 的正确写法 |  | 必须 `cmd /c "tar -cf - . \| ssh ..."`，让 CMD 做管道 |

### 3.2 手动方式（scp -O）

> ⚠️ **别只传 `*.sh`**：`/etc/config/srun` 与 `/etc/uci-defaults/90_srun` **没有 `.sh` 后缀**，
> 用 `scp .../usr/libexec/srun/*.sh` 会漏掉它们，于是出现 `uci: Entry not found`
> 和 `can't open '/etc/uci-defaults/90_srun'`。

```powershell
# 4 条命令 / 3 次密码（最后一条合并 chmod + 初始化 + 状态）
scp -O package\srun-core\files\etc\config\srun          root@192.168.1.1:/etc/config/srun
scp -O package\srun-core\files\etc\uci-defaults\90_srun root@192.168.1.1:/etc/uci-defaults/90_srun
scp -O package\srun-core\files\usr\libexec\srun\lib.sh package\srun-core\files\usr\libexec\srun\status.sh root@192.168.1.1:/usr/libexec/srun/
ssh root@192.168.1.1 "chmod 755 /usr/libexec/srun/*.sh /etc/uci-defaults/90_srun; sh /etc/uci-defaults/90_srun; /usr/libexec/srun/status.sh --text"
```

`scp` 不会替 Windows 源文件补执行位（源文件本来就没有），**必须单独 `chmod 755`**，
否则会看到 `status.sh: Permission denied`。

### 3.3 常见报错对照

| 报错 | 原因 | 处理 |
|---|---|---|
| `can't open '/etc/uci-defaults/90_srun'` | 该文件无 `.sh` 后缀，被 `*.sh` 通配符漏掉 | 按 3.2 单独传 |
| `uci: Entry not found` | `/etc/config/srun` 没传，或 `90_srun` 没跑 | 传 `etc/config/srun` 后再跑 `90_srun` |
| `Permission denied` | 缺执行位 | `chmod 755` |
| `tar: invalid tar magic` | PowerShell 管道破坏二进制 | 用 `scp -O`，或在 `cmd /c` 里跑 tar |
| `路由器缺少 base64 applet` | 固件 busybox 没编 base64 | 用本版 `deploy.ps1`（已改 scp） |

### 3.4 验证 + 回滚

```sh
sh /etc/uci-defaults/90_srun         # 幂等；补齐配置 + 从 /etc/srun.* 迁移
uci show srun                        # 看配置（不要 cat token）
ls -l /usr/libexec/srun/             # 应为 -rwxr-xr-x
/usr/libexec/srun/status.sh --text   # 人读状态（不需要 LuCI）
/usr/libexec/srun/status.sh | head   # JSON，给下一步的前端用
```

回滚：删掉 `/usr/libexec/srun`、`/etc/uci-defaults/90_srun`、`/etc/config/srun` 即可。
认证路径（`/usr/sbin/pppd` wrapper + `/etc/srun.*` + `/etc/init.d/srun`）完全没被改动。

### 3.5 固件升级后要做什么（重要）

保留配置升级固件时：

| 升级后 | 状态 |
|---|---|
| `/etc/srun/*`、`/etc/config/srun` | 保留 ✔ |
| `/usr/sbin/pppd` | 被新固件替换成**新版原版 pppd** |
| `/etc/srun/pppd.real` | 还是**升级前**的旧二进制 ⚠️ |

第一次开机会自愈：把新版原版 pppd 覆盖成 wrapper。但 wrapper 转发到的
`/etc/srun/pppd.real` 仍是旧版本 —— 如果新旧系统库不兼容，它就跑不起来，
表现就是「pppd 起不来、一直拨不上」。

所以**升级后建议手动做一次**（几秒钟）：

```sh
rm -f /etc/srun/pppd.real        # 删掉升级前的旧备份
/etc/init.d/srun heal            # 重新备份当前 pppd → 装回 wrapper
```

诊断页的「原版 pppd」一项会主动提示这件事：正常显示
`pppd version 2.4.8`，失效时变黄并给出上面这两条命令。

> 这也是阶段 2（C pppd 插件）唯一能真正省掉的运维动作：
> 插件不碰 `/usr/sbin/pppd`，所以升级后不需要自愈、也不会有 `pppd.real` 过期的问题。

### 3.6 打成 ipk 安装（不需要 SDK）

ipk 只是「ar 归档 + 两个 tar.gz」，本包是全脚本的 @@Architecture: all@@，**不需要交叉编译/SDK**：

~~~powershell
node package/build-ipk.js          # 生成 package/dist/*.ipk 并自带结构校验
~~~

~~~text
package/dist/srun-core_0.1.0-1_all.ipk        # 后端 + 配置 + init.d（12 个文件，含 postinst/prerm）
package/dist/luci-app-srun_0.1.0-1_all.ipk    # 三页前端 + 菜单 + ACL（5 个文件）
~~~

安装 / 卸载：

~~~sh
scp -O package/dist/*.ipk root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'opkg install /tmp/srun-core_0.1.0-1_all.ipk /tmp/luci-app-srun_0.1.0-1_all.ipk'

opkg remove luci-app-srun srun-core      # prerm 会把原版 pppd 放回去
~~~

包里的脚本行为：

| 文件 | 作用 |
|---|---|
| @@conffiles@@ | 只有 @@/etc/config/srun@@（升级时保留用户配置） |
| @@postinst@@（core） | 跑 @@90_srun@@ → @@apply.sh --heal@@（装 wrapper，**不拨号**）→ @@/etc/init.d/srun enable@@ |
| @@prerm@@（core） | **只在 remove 时**把 @@/usr/sbin/pppd.real@@ 放回 @@/usr/sbin/pppd@@，并停用服务 |
| @@postinst@@（luci） | @@/etc/init.d/rpcd restart@@ + 清 LuCI 缓存 |

> ⚠️ **别混用**：@@deploy.ps1@@ 是"直接放文件"，opkg 是"包管理"。
> 已经用 ps1 装过的机器再 opkg install，文件会被覆盖但 opkg 的文件清单对不上旧文件；
> 想长期用包管理，建议 @@opkg remove@@ 后重新 @@opkg install@@，之后只用 opkg 升级。

**这条路和阶段 2 无关**：阶段 2 的 C 插件才需要 SDK（要交叉编译 @@.so@@）；
阶段 1 纯脚本包用 @@build-ipk.js@@ 就够了。

## 4. UCI schema（`/etc/config/srun`）

### 4.1 `config srun main`

| 选项 | 类型 | 默认 | 范围 | 说明 |
|---|---|---|---|---|
| `enabled` | bool | `1` | 0/1 | 总开关；等价于 `/etc/srun.enabled` 是否存在 |
| `token_file` | string | `/etc/srun.token` | 路径 | token 文件；**wrapper 目前固定读 `/etc/srun.token`** |
| `realm` | string | `stu.nchu.edu.cn` | 域名 | CHAP Name 的 `@realm` 部分 |
| `counter_offset` | int | `411` | 0~961176 | 加在当天秒数上；**不能写前导零**（ash 按八进制解析） |
| `autodial` | bool | `0` | 0/1 | 1=对时后自动拨号；0=手动（等价于 `/etc/srun.manual` 存在） |
| `wait_seconds` | int | `900` | 0~3600 | 等对时的上限 |
| `require_time` | bool | `1` | 0/1 | 时间未就绪是否禁止拨号（防 E2531） |
| `verify_name_length` | bool | `1` | 0/1 | 强制 Name 长度 = 43（28 + len(realm)） |
| `log_file` | string | `/tmp/srun-pppd.log` | 路径 | wrapper 的拨号记录（只含时间/counter/name_len） |
| `wan_iface` | string | `wan` | 接口名 | **扩展项**：PPPoE 所在的 network 接口 |

### 4.2 `config compat compat`

| 选项 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `rebind_whitelist` | bool | `1` | 自动把 realm 后缀写进 dnsmasq `rebind_domain` |
| `relay_enabled` | bool | `1` | IPv4->IPv6 中继开关 |
| `relay_base_ip` | string | `192.168.1.53` | 中继地址块基址；第 i 个域名用 `base+(i-1)` |
| `relay_iface` | string | `br-lan` | **扩展项**：中继绑定地址挂哪个接口 |
| `relay_ports` | string | `80 443` | **扩展项**：中继监听端口 |
| `relay_resolver` | string | `10.1.1.1` | **扩展项**：解析 AAAA 用的校内 DNS |
| `relay_domain` | list | `www.nchu.edu.cn` | 只有 AAAA 没有 A 的站点，可多行 |

> ⚠️ **`relay_ports` 里的 80 会被 uhttpd 抢走**：uhttpd 默认监听 `0.0.0.0:80`，socat 无法绑定
> `192.168.1.53:80`。**症状**：浏览器访问 `http://<中继域名>` 会打开 LuCI（请求落到路由器自己的
> 80 端口上），而 `https://` 正常。**修法**：把 uhttpd 只绑 LAN 网关，让出 80 后重新下发：
>
> ~~~sh
> uci set uhttpd.main.listen_http="$(uci get network.lan.ipaddr):80"
> uci set uhttpd.main.listen_https="$(uci get network.lan.ipaddr):443"
> uci commit uhttpd && /etc/init.d/uhttpd restart
> /usr/libexec/srun/relay.sh apply
> ~~~
>
> 注意：**只把 80 从 `relay_ports` 去掉，并不会消除「跳路由器」**——域名仍解析到中继地址，
> 而该地址的 80 仍由 uhttpd 应答。诊断会给 warn 并指认占用者。

### 4.3 迁移规则（`90_srun`）

首次执行时**只补齐、不覆盖**，并从旧文件迁移：

| 旧文件 | 去向 | 规则 |
|---|---|---|
| `/etc/srun.realm` | `main.realm` | 仅当 UCI 仍是出厂值时导入 |
| `/etc/srun.offset` | `main.counter_offset` | 仅当 UCI 仍是出厂值、且是整数 |
| `/etc/srun.enabled` | `main.enabled` | 文件存在 = 1 |
| `/etc/srun.manual` | `main.autodial` | 存在 = 0（手动），否则 1 |
| `/etc/v6relay.domains` | `compat.relay_domain` | 与出厂那条**合并去重** |
| `/etc/srun.token` | 不动 | 只 `chmod 600` |
| `network.v6relay.ipaddr` | `compat.relay_base_ip` | 补齐基址 |

迁移只做一次，标记文件 `/etc/srun/.uci-imported`；
`network` / `dhcp` 只读、只提示，绝不修改。

## 5. `status.sh` 输出契约

```
status.sh              # JSON（含中继 AAAA 解析）
status.sh --fast       # 跳过网络探测（页面轮询用）
status.sh --text       # 人读摘要（SSH 验证用）
```

- stdout：**只有一个 JSON 对象**；诊断信息只写 stderr
- 退出码：`0` 采集完成（即使 `state=broken` 也返回 0，问题放 `warnings`）；`1` 缺 lib.sh；`2` 参数错
- 永不输出 token / password：token 只校验，只报长度、文件权限、失败原因

### 5.1 状态机 `state`

| 值 | 含义 | 判定 |
|---|---|---|
| `connected` | 已认证 | WAN 已拿到 IPv4 |
| `dialing` | 拨号中 | `ifstatus pending`，或 60 秒内刚试过且会话未建立 |
| `unauth` | 未认证 | 就绪但没拨 |
| `time_wait` | 等待对时 | 系统时间不可信且 `require_time=1` |
| `unconfigured` | 未配置 | token 缺失 / 非法 |
| `disabled` | 已停用 | `enabled=0` |
| `broken` | 异常 | `/usr/sbin/pppd` 不是 wrapper（不会改写 Name） |

### 5.2 字段

plan §6 要求的字段全部保留，另外补了 UI 需要的：

| 组 | 字段 |
|---|---|
| 顶层 | `ok` `version` `ts` `epoch` `uptime_s` `state` `state_text` `state_reason` `enabled` `dial_mode` `warnings[]` |
| `apply` | `needed` `reasons[]` —— UCI 与运行期文件是否有差异（= 要不要跑 apply.sh） |
| `config` | `source`(uci/legacy/defaults) `realm` `counter_offset` `autodial` `require_time` `wait_seconds` `verify_name_length` `token_file` `log_file` `wan_iface` |
| `wrapper` | `installed` `how`(marker/identical/plain/overwritten/missing) `real_exists` `real_path` `source_exists` `source_path` `mode` `manual_flag` `enabled_file` `pppd_plugin_version` |
| `time` | `now` `epoch` `ok` `year` `ntp_running` `counter_expected` `last_attempt_age_s` `skew_hint` |
| `auth` | `counter` `name_len` `expected_len` `name_len_ok` `token_ok` `token_len` `token_mode` `token_reason` `last_attempt` `last_counter` `last_name_len` `counter_delta_s` |
| `wan` | `iface` `up` `pending` `l3dev` `ipv4` `peer` `dns` `uptime` `uptime_h` |
| `ipv6` | `wan_gua` `lan_ra` `lan_dhcpv6` `nat66` `nat66_detail` `forwarding` |
| `compat` | `rebind_domain` `rebind_protection` `rebind_localhost` `rebind_ok` `relay_enabled` `relay_base_ip` `relay_iface` `relay_ports` `relay_resolver` `relay[]` |
| `compat.relay[]` | `domain` `ip`(dnsmasq 实际覆盖) `expected_ip`(按基址推算) `ip_present` `listening` `listeners` `ports` `target`(AAAA) |
| `logs` | `recent[]`(logread 里 srun 相关 5 条) `pppd_tail[]`(拨号记录 3 条) —— **全部经脱敏** |

### 5.3 真实输出示例

（取自本仓库回归测试的 `connected` 用例；临时路径已按真机规范成 `/etc`、`/tmp`）

```json
{
  "ok": true,
  "version": "0.1.0",
  "ts": "2026-12-06 15:35:27 马来西亚半岛标准时间",
  "epoch": 1796542528,
  "uptime_s": null,
  "state": "connected",
  "state_text": "已连接（已认证）",
  "state_reason": "WAN 已有 IPv4 10.31.0.79",
  "enabled": true,
  "dial_mode": "manual",
  "apply": {
    "needed": false,
    "reasons": []
  },
  "config": {
    "source": "uci",
    "realm": "stu.nchu.edu.cn",
    "counter_offset": "411",
    "autodial": false,
    "require_time": true,
    "wait_seconds": 900,
    "verify_name_length": true,
    "token_file": "/etc/srun.token",
    "log_file": "/tmp/srun-pppd.log",
    "wan_iface": "wan"
  },
  "wrapper": {
    "installed": true,
    "how": "marker",
    "real_exists": true,
    "real_path": "/usr/sbin/pppd.real",
    "source_exists": true,
    "source_path": "/etc/srun/pppd-wrapper.sh",
    "mode": "manual",
    "manual_flag": true,
    "enabled_file": true,
    "pppd_plugin_version": ""
  },
  "time": {
    "now": "2026-12-06 15:35:27 马来西亚半岛标准时间",
    "epoch": 1796542528,
    "ok": true,
    "year": 2026,
    "ntp_running": true,
    "counter_expected": "0dcdb",
    "last_attempt_age_s": 2,
    "skew_hint": ""
  },
  "auth": {
    "counter": "0dcdb",
    "name_len": 43,
    "expected_len": 43,
    "name_len_ok": true,
    "token_ok": true,
    "token_len": 16,
    "token_mode": "664",
    "token_reason": "",
    "last_attempt": "2026-12-06 15:44:31",
    "last_counter": "0dcbb",
    "last_name_len": 43,
    "counter_delta_s": 0
  },
  "wan": {
    "iface": "wan",
    "up": true,
    "pending": false,
    "l3dev": "pppoe-wan",
    "ipv4": "10.31.0.79",
    "peer": "10.31.0.1",
    "dns": "10.1.1.1",
    "uptime": 914,
    "uptime_h": "00:15:14"
  },
  "ipv6": {
    "wan_gua": "240e:670:d01:1200:abcd:1234:5678:9abc",
    "lan_ra": "disabled",
    "lan_dhcpv6": "disabled",
    "nat66": "unsupported",
    "nat66_detail": "固件无 ip6table_nat.ko：IPv4->IPv6 只能走 socat 中继，不要在这里开 NAT66",
    "forwarding": null
  },
  "compat": {
    "rebind_domain": "nchu.edu.cn",
    "rebind_protection": true,
    "rebind_localhost": true,
    "rebind_ok": true,
    "relay_enabled": false,
    "relay_base_ip": "192.168.1.53",
    "relay_iface": "br-lan",
    "relay_ports": "80 443",
    "relay_resolver": "10.1.1.1",
    "relay": []
  },
  "logs": {
    "recent": [
      "Sat Dec  6 15:44:33 2026 user.notice srun: 已触发 ifup wan"
    ],
    "pppd_tail": [
      "2026-12-06 15:44:31 counter=0dcdb name_len=43"
    ]
  },
  "warnings": []
}
```

### 5.4 `--text` 长这样

```text
Srun 校园网认证 status.sh 0.1.0
  采集时间   2026-12-06 15:44:33 CST
  总状态     已连接（已认证） [connected]
             WAN 已有 IPv4 10.31.0.79

-- 认证 --
  当前 counter 0dcdb（= 55820 s + offset 411）
  Name 长度  43（期望 43）OK
  token      OK（16 字节，权限 600）
  上次拨号   2026-12-06 15:44:31 counter=0dcdb name_len=43（2s 前）
```

## 6. LuCI 前端（状态页 / 配置页 / 诊断页）

两个页面都是**纯客户端 JS**（`/www/luci-static/resources/view/srun/*.js`），
通过 `fs.exec` 调后端脚本，不依赖 ucode/lua 控制器 —— 你机器上
`/www/luci-static/resources/view` 里已经有 `bootstrap firewall network opkg.js status`，
说明这套视图体系可用。

### 6.1 状态页 `status.js`

- 状态灯 + 中文状态（7 态，颜色按 `state` 映射）；
- **counter 与本地时间并排**（counter 是时间派生量，最容易排错）；
- Name 长度 / realm / token 状态 / 拨号模式 / wrapper 状态 / apply 差异；
- WAN（IPv4、对端、DNS、在线时长）、IPv6（GUA、RA、NAT66）、兼容项（rebind、中继逐条）；
- 最近 5 条日志、警告列表；
- 5 个按钮：**立即拨号、断开、重拨、一键自愈、刷新**；
- 每 5 秒用 `status.sh --fast` 轮询（跳过中继 AAAA 解析），数据没变就不重建 DOM；
  手动「刷新」走全量。

按钮全部走 `dial.sh` / `hangup.sh` / `apply.sh --heal`，
失败原因（wrapper 缺失、token 非法、时间未就绪）直接显示在通知里。

### 6.2 配置页 `config.js`

基本项：启用、token、realm、counter_offset、自动/手动拨号、等对时上限、
require_time、verify_name_length、WAN 接口名；
兼容项：rebind 白名单、中继开关、基址、接口、端口、resolver、域名列表（DynamicList）。

**token 只写不回显**：

- 输入框 `type=password`，`cfgvalue` 恒返回空串，值永远不显示；
- 留空 = 不修改（`write` 直接 resolve，不碰文件）；
- 非空则校验 `^[0-9a-f]{16}$`，用 `fs.write('/etc/srun.token', v + '\n', 0600)` 直写；
- 不写进 uci（`/etc/config/srun` 里不会留一份 token）；
- `apply.sh` 会再确保一次 `chmod 600`。

**保存流程**（按你的要求：不自动重拨）：

```text
保存  ──►  form.Map.save()      写 widgets 的值
      ──►  apply.sh --commit    路由器上 uci commit srun + 下发到 /etc/srun.*
                                （不依赖浏览器端 uci apply；不重拨、不重启服务）
      ──►  弹「保存成功」框：改动清单 + 警告 + 两个按钮
            ├─ 「稍后自己重拨」→ 关闭（稍后到「状态」页点「重拨」等效）
            └─ 「立即重拨」    → hangup.sh --wait 4 → 等 2s → dial.sh --wait 5（结果用通知给出）
```

「保存」和「保存并应用」都走这条链路（只保存不 commit 的话 `apply.sh` 读到的还是旧值，
会出现「保存了却没生效」的假象）。

> **两个已经踩过的坑，别回退：**
>
> 1. 不要用 `ui.changes.apply()` / `map.apply()` 提交配置：它会弹 LuCI 自己的
>    「配置正在被应用」模态框，把「需要重拨」的提示框盖掉，用户来不及点。
>    现在直接调 `uci.apply()`（rpcd 的 uci apply），没有任何 UI 副作用。
> 2. **`render()` 必须原样 `return m.render();`**。曾经为了在表单上方插一条横幅，
>    在 `render()` 里包一层容器再 append `m.render()` 的返回值 —— 该返回值不保证是
>    Node（这个 LuCI 版本里就不是），浏览器直接报
>    `TypeError: Failed to execute 'appendChild' on 'Node': parameter 1 is not of type 'Node'`。
>    页面内的额外提示请用 `ui.showModal` / `ui.addNotification`，不要动 `render()` 的返回值。
> 3. 不要在浏览器里调 `uci.apply()` 提交 srun：这个固件上 rpcd 的 `uci/apply`
>    会回 `ubus code 5 (NO_DATA)`（报错形如
>    `RPC call to uci/apply failed with ubus code 5: 未收到数据`）。
>    现在前端只负责 `uci set`（widget 自带），**commit 由 `apply.sh --commit` 在路由器上做**，
>    这样 commit 与「读配置 -> 下发」在同一进程同一时刻完成，也不会出现读到旧值。

### 6.3 部署前端时两个必做动作

```sh
/etc/init.d/rpcd restart                              # 否则 acl.d 不生效，fs.exec / fs.write 会 403
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache*    # 否则新菜单/页面不出现
```

`deploy.ps1 -Part all` 会自动做这两件事。

> 本轮没有 `diag.js`，所以 `menu.d` 里暂时不注册「诊断」菜单项，避免点进去是空白页。

### 6.4 诊断页 `diag.js`

打开就跑一次 `diag.sh`（也可手动「运行检查」），表格四列：**结果 / 检查项 / 详情 / 建议**，
结果用 ok(绿) / warn(黄) / fail(红) 三色标签，顶部是汇总计数。

「运行检查并生成诊断包」会调 `diag.sh --bundle`：在路由器上执行
`/usr/share/srun/collect-diag.sh`（沿用 [router/diagnostics/collect-diag.sh](../router/diagnostics/collect-diag.sh)），
然后**再做一次脱敏**（token → `<token>`，`{S4}…` → `{S4}<redacted>`），最后显示路径，
用 `scp root@<路由器>:<路径> .` 取回。

检查项覆盖：wrapper 完整性、原版 pppd、token、Name 长度、系统时间、UCI↔运行期一致性、
WAN 会话、dnsmasq 重绑定、校内 DNS 的 AAAA、IPv6 NAT 说明、socat、每个中继域名的监听、
开机自启、最近的失败日志。

### 6.5 前端能用的后端接口

| 路径 | 参数 | 输出 |
|---|---|---|
| `/usr/libexec/srun/status.sh` | `--fast` / `--text` | 单个 JSON 对象 |
| `/usr/libexec/srun/apply.sh` | `--commit` / `--heal` | `{ok,message,changed[],warnings[]}` |
| `/usr/libexec/srun/dial.sh` | `--force` `--wait N` | `{ok,message,...,pending?,already?}` |
| `/usr/libexec/srun/hangup.sh` | `--wait N` | `{ok,message,...,already_down?}` |
| `/usr/libexec/srun/relay.sh` | `apply`(默认) / `status` / `stop` | `{ok,message,changed[],warnings[],relay[]}` |
| `/usr/libexec/srun/diag.sh` | `--text` / `--bundle` | `{ok,summary{},checks[],bundle?}` |

## 7. 与 plan 的三处偏差（请确认）

1. **counter 不加 `& 0xFFFFF` 掩码**。plan §5/§8.3 里写了掩码，但生产
   [router/route-a/pppd-wrapper.sh](../router/route-a/pppd-wrapper.sh) 实际是
   `printf '%05x' $((SOD + OFFSET))`。UI 必须**预测 wrapper 的真实行为**，
   否则会掩盖「offset 过大导致 Name 变成 45 字节」的故障。
   现在改成：算法与 wrapper 逐字一致 + `counter_offset` 范围校验（0~961176）。
   掩码可以作为 P2 的「counter 跨午夜策略」开关一起做。

2. **`ipv6.nat66` 是三态而不是 `"idle"`**：`active` / `idle` / `unsupported`。
   本固件无 `ip6table_nat.ko`，会如实报 `unsupported`（plan 示例里的 `idle` 表达不出
   「这台机器根本做不到」），并用 `nat66_detail` 说明原因。

3. **`relay_base_ip` 是地址块基址**：第 i 个域名占 `base+(i-1)`。
   只有一个域名时就是 plan 示例里的 `192.168.1.53`；多个域名时会连续占用
   `.53 .54 .55...`，**必须确认避开 DHCP 池**（`dhcp.lan.limit`）。

## 8. 安全

- token 只在 `srun_token_check` 里读一进内存，**不出现在任何输出/日志里**；
  `status.sh` 只报长度、文件权限、失败原因。
- 日志统一过 `srun_redact`：token 替换成 `<token>`，`{S4}...` 替换成 `{S4}<redacted>`
  （安全要求 5：只记长度与 counter）。
- `apply.sh`（下一步）会在写 token 后强制 `chmod 600`；`90_srun` 已经会对已有 token 做 chmod。
- ACL 只放行 `/usr/libexec/srun/*` 的 `exec` 与 `/etc/config/srun` 的读写，不给 root shell。

## 9. 测试

```sh
# 在路由器上（busybox 就够，不需要 node/python）
scp -O -r package/srun-core/test root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'sh /tmp/test/run.sh'

# 开发机（有 busybox 即可；/tmp 不可写时指定 WORK）
WORK=./tmp-test sh package/srun-core/test/run.sh
```

本轮结果：**170 条断言全过**（32 个场景）。除了 status.sh 的 10 个状态场景，
还覆盖了 `apply.sh`（下发/幂等/非法值不落盘/--heal 备份原版 pppd）、
`dial.sh`（已在线/成功/require_time 拦截/wrapper 缺失/pending）、
`hangup.sh`（成功/本来就无会话）、`relay.sh`（下发/跳过无 AAAA/stop 清理/未启用/缺 socat）、
`diag.sh`（健康无 fail / 能定位 wrapper+token+WAN 三处故障 / --text / --bundle 缺文件）。
每个 status 场景都验证
「输出是 JSON、且不含 token 原文」。细节见 [test/README.md](srun-core/test/README.md)。

另外 `90_srun` 的迁移逻辑单独验证过：realm/offset/enabled/autodial 迁移、
relay 域名合并去重（出厂的 `www.nchu.edu.cn` 不会被覆盖）、
`network.v6relay.ipaddr` 继承、二次执行幂等。

## 10. 下一步

阶段 1（LuCI + shell 后端）**已经完整**：状态 / 配置 / 诊断三页、wrapper 自愈、对时闸门、
拨号控制、中继下发、开机脚本读 UCI、170 条回归断言。

剩下的是阶段 2（可选）：

1. `srun-name.so` C 插件替代 wrapper —— 需要 **OpenWrt SDK + 与固件同版本的 ppp 2.4.8 头文件**，
   ABI 必须匹配（`pppd_version[] = VERSION`）；风险是 pppd 起不来，所以保留 wrapper 一键回滚；
2. counter 跨午夜策略可配置化（`& 0xFFFFF` vs `% 86400`）；
3. 认证历史 / 失败统计。

