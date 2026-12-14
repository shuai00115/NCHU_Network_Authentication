# 阶段 1 交付总结（luci-app-srun / srun-core）

> 交接文档：新开对话时先读这一篇 + [C-PPPD-PLUGIN-PLAN.md](C-PPPD-PLUGIN-PLAN.md)。
> 阶段 1 对应 plan §3，**已完成并在真机验证到「日常可用」**。
> 阶段 2（C pppd 插件）**未做，且在当前使用方式下非必需** —— 见 §10。

---

## 0. 一句话结论

把「已跑通的生产 shell 方案」包装成了可分发的 OpenWrt 应用：LuCI 三页（状态 / 配置 / 诊断）
+ shell 后端（wrapper 自愈、对时闸门、拨号控制、IPv4→IPv6 中继、结构化诊断）。
**没有修改认证路径**，随时可回滚；离线回归 32 场景 / 170 条断言全过，真机验证通过。

---

## 1. 前提事实（来自 plan §0，别搞错）

| 事实 | 影响 |
|---|---|
| pppd 2.4.8 的 CHAP Name 来自全局数组 `user`，不是 `our_name` | 阶段 2 写插件时只能改 `user` |
| 本固件无 `ip6table_nat.ko`、无 nft、无 kmod-jool | 不要试图做 IPv6 NAT，沿用 socat 中继 |
| 路由器无 RTC | 必须保留对时闸门（否则冷启动必然 E2531） |
| `www.nchu.edu.cn` 只有 AAAA | 需要中继；且只能走 443（80 与路由器 uhttpd 冲突，见 §9） |
| 校内域名解析到 10.1.x | 需要 dnsmasq `rebind_domain` 白名单 |
| 固件升级会重置 `/usr` | 运行期文件放 `/etc`，开机自愈 |

---

## 2. 交付物清单

### 2.1 后端（srun-core）

| 文件 | 作用 |
|---|---|
| `etc/config/srun` | UCI schema（`main` + `compat` 两段） |
| `etc/uci-defaults/90_srun` | 补齐默认值 + 从旧部署零配置迁移（幂等，标记见 `/etc/srun/.uci-imported`） |
| `etc/init.d/srun` | 开机守护：读 UCI（`enabled`/`require_time`/`wait_seconds`/`autodial`/`wan_iface`），自愈 + 对时闸门 + 拨号时机；子命令 `status`/`heal`/`dial` |
| `usr/libexec/srun/lib.sh` | 公共层：读配置（UCI > `/etc/srun.*` > 默认）、token 校验、counter/Name 计算、JSON 拼装、日志脱敏、wrapper 状态、apply 差异、文件权限探测 |
| `usr/libexec/srun/status.sh` | 状态采集：JSON / `--text` / `--fast`，唯一的状态来源 |
| `usr/libexec/srun/apply.sh` | UCI → `/etc/srun.*`；`--commit`（先在路由器上 commit）`--heal`（重装 wrapper） |
| `usr/libexec/srun/dial.sh` | `ifup wan` + 前置闸门（已在线 / wrapper / token / 对时），6 秒没起来返回 `pending` |
| `usr/libexec/srun/hangup.sh` | `ifdown wan` + 等待会话消失 |
| `usr/libexec/srun/relay.sh` | 中继下发：别名 IP + 2 个端口 socat + dnsmasq `address=`；`apply`/`status`/`stop` |
| `usr/libexec/srun/diag.sh` | 14 项结构化检查（ok/warn/fail + 详情 + 建议）`--text` / `--bundle` |

### 2.2 前端（luci-app-srun）

| 文件 | 作用 |
|---|---|
| `view/srun/status.js` | 状态灯 + **counter 与本地时间并排** + WAN/IPv6/兼容项 + 日志 + 5 个按钮（立即拨号/断开/重拨/一键自愈/刷新），5 秒轮询 `--fast` |
| `view/srun/config.js` | 基本项 + 兼容项 + 中继域名列表；**token 只写不回显**（留空=不改，直写 0600，不落 uci） |
| `view/srun/diag.js` | 打开即跑诊断，四列表格 + 三色标签 + 汇总；可生成脱敏诊断包并显示路径 |
| `menu.d/luci-app-srun.json` | 服务 → Srun 校园网认证 → 状态 / 配置 / 诊断 |
| `rpcd/acl.d/luci-app-srun.json` | 只放行 `/usr/libexec/srun/*` 的 exec、`/etc/config/srun` 读写、`/etc/srun.token` 写 |

### 2.3 工具 / 测试

| 文件 | 作用 |
|---|---|
| `package/deploy.ps1` | Windows 一键部署：遍历 `srun-core/files/`" 整棵树 → `scp -O -r` 推到 `/tmp` → 远端 `install.sh`（cp + chmod + uci-defaults + rpcd 重载 + 清 LuCI 缓存）；共 17 个文件，2 次密码 |
| `test/run.sh` | 32 场景 / 170 断言回归（busybox 就能跑，路由器上也能跑） |
| `test/mocks.sh` | 用 shell 函数替换 `uci/ifstatus/ip/netstat/logread/nslookup/socat/ifup/ifdown/date` 等 |
| `test/run-action.sh` | 动作脚本在**独立进程**里跑（更贴近真机，也避开某些 sh 实现的怪问题） |
| `Makefile ×2` | 以后有 SDK 时打 ipk 用（**未验证**，见 §9） |

---

## 3. 架构与数据流

~~~text
LuCI 页面 (纯客户端 JS)
   │  fs.exec / fs.write
   ▼
/usr/libexec/srun/*.sh          ← 所有判断都在 shell 里
   │
   ├─ /etc/config/srun  ──apply.sh──►  /etc/srun.token|realm|offset|enabled|manual
   │                                          │
   │                                          ▼
   ├─ /etc/init.d/srun（开机）──► ifup wan ──► pppd(wrapper) 读 /etc/srun.*
   │                                            │ 生成 43 字节 CHAP Name
   │                                            ▼
   │                                        /usr/sbin/pppd.real
   ├─ relay.sh ──► socat(TCP4→TCP6) + dnsmasq address=/域名/别名IP
   └─ diag.sh  ──► 结构化检查 + collect-diag.sh 诊断包（脱敏）
~~~

### 3.1 保存链路（关键）

~~~text
config.js  form.Map.save()            # widget 自带 uci set（写进 rpcd 暂存区）
        → apply.sh --commit           # 路由器上 uci commit srun → 读配置 → 写 /etc/srun.*
        → 弹「保存成功」框            # 列出改动 + 警告 + 「立即重拨 / 稍后自己重拨」
~~~

**保存不会自动重拨**（这是需求）。重拨 = `hangup.sh` → 等 2 秒 → `dial.sh`。

### 3.2 状态机（`status.sh` 的 `state`，UI 状态灯唯一依据）

| 值 | 含义 |
|---|---|
| `connected` | WAN 已拿到 IPv4 |
| `dialing` | pending，或 60 秒内刚试过且会话未建立 |
| `unauth` | 就绪但没拨 |
| `time_wait` | 系统时间不可信且 `require_time=1` |
| `unconfigured` | token 缺失/非法 |
| `disabled` | `enabled=0` |
| `broken` | `/usr/sbin/pppd` 不是本项目的 wrapper |

---

## 4. UCI schema 与「生效位置」

### 4.1 `config srun main`

| 选项 | 默认 | 生效位置 |
|---|---|---|
| `enabled` | 1 | apply.sh 写/删 `/etc/srun.enabled`；init.d 也读它 |
| `token_file` | /etc/srun.token | wrapper 固定读默认路径（改了会告警） |
| `realm` | stu.nchu.edu.cn | apply.sh → `/etc/srun.realm` |
| `counter_offset` | 411 | apply.sh → `/etc/srun.offset`（0~961176，不能有前导零） |
| `autodial` | 0 | apply.sh 写/删 `/etc/srun.manual`；**init.d 读它决定开机是否拨号** |
| `wait_seconds` | 900 | **init.d 的对时等待上限** |
| `require_time` | 1 | **init.d 是否等对时**；dial.sh 的闸门 |
| `verify_name_length` | 1 | apply.sh 按 realm 长度反推 Name 是否 43 字节 |
| `log_file` | /tmp/srun-pppd.log | wrapper 固定写默认路径（改了会告警） |
| `wan_iface` | wan | status/dial/hangup/init.d |

### 4.2 `config compat compat`

| 选项 | 默认 | 生效位置 |
|---|---|---|
| `rebind_whitelist` | 1 | 诊断检查是否覆盖 realm（下发由 relay/rebind 流程负责） |
| `relay_enabled` | 1 | relay.sh |
| `relay_base_ip` | 192.168.1.53 | 第 i 个域名用 base+(i-1) |
| `relay_iface` | br-lan | 别名 IP 挂哪 |
| `relay_ports` | "80 443" | 见 §9 的 80 端口冲突 |
| `relay_resolver` | 10.1.1.1 | 解析 AAAA 用 |
| `relay_domain`（list） | www.nchu.edu.cn | relay.sh |

---

## 5. 脚本接口契约

所有脚本：**stdout 只能是 JSON 或纯文本，诊断信息走 stderr**；永不输出 token / 完整 CHAP Name。

| 脚本 | 参数 | 输出 |
|---|---|---|
| `status.sh` | `--fast` / `--text` | 单个 JSON 对象（含 `state`/`warnings` 等） |
| `apply.sh` | `--commit` / `--heal` | `{"ok","message","changed","warnings"}` |
| `dial.sh` | `--force` `--wait N` | 同上 + `pending`/`already` |
| `hangup.sh` | `--wait N` | 同上 + `already_down` |
| `relay.sh` | `apply` / `status` / `stop` | 同上 + `relay[]` |
| `diag.sh` | `--text` / `--bundle` | `{"ok","summary","checks[]","bundle?"}` |

退出码：0 = 采集/执行完成（即使结果为 fail/未成功，也通过 `ok` 字段表达）；1 = 环境缺失或致命错误；2 = 参数错误。

---

## 6. 真机验证记录（交接重点）

### 6.1 已验证

| 项 | 证据 |
|---|---|
| 零配置迁移 | 真机跑 `sh /etc/uci-defaults/90_srun`，`uci show srun` 值正确 |
| 状态页 / 配置页 / 保存链路 | 真机跑通（含 token 只写不回显、保存后弹重拨提示） |
| 诊断页 | 真机 13 ok / 0 warn / 1 fail（当时是 80 端口冲突，见 §9） |
| 中继 | 真机 `192.168.1.53:443` 在 LISTEN，HTTPS 站点可访问 |
| 认证本身 | wrapper 路径未改动，正常 |

### 6.2 **仍未做真机验证**（新对话接手时可作为验收清单）

1. 手动模式重启后只记日志不拨号（`/etc/init.d/srun restart` 后看 logread）
2. 自动模式（`autodial=1`）对时完成后自动拨号
3. 故意破坏 `/usr/sbin/pppd` 后开机自愈
4. 断网重连后状态页正确反映
5. 全新安装（无 `/etc/srun.*`）引导填 token 并认证
6. 固件升级后的 `pppd.real` 过期场景（见 §7）

### 6.3 踩过的坑（**别回退**，按性质分类）

**LuCI 机制类**

1. **`ui.changes.apply()` / `map.apply()` 不能用**：它会弹 LuCI 自己的「配置正在被应用」模态框，
   把我们的「需要重拨」提示盖掉。现在保存链路里完全没有它（改由 `apply.sh --commit`）。
2. **`render()` 必须原样 `return m.render();`**：曾经为了插一条横幅把它塞进自己建的容器里，
   而 `form.Map.render()` 的返回值不是 Node → 浏览器报
   `TypeError: Failed to execute 'appendChild' on 'Node'`。页面内提示一律用 `ui.showModal` / `ui.addNotification`。
3. **`uci/apply` RPC 在某些固件上回 `ubus code 5 (NO_DATA)`**：不要在浏览器里 commit，
   交给 `apply.sh --commit`（顺带消除「读到旧值」的竞态）。
4. **`uciname` datatype 不认连字符**：`relay_iface=br-lan` 被判非法，而 LuCI 有非法字段会**拒绝保存整个表单**。
   改用自定义 `ifaceName` 校验。

**shell / 生成脚本类**

5. **awk 程序里的 `$4` 不要过度转义成 `\$4`**：busybox awk 会报 `Unexpected token`，判定恒为 false
   （曾导致诊断误报「中继 0/2 端口在监听」）。
6. **拼 JSON 时不要在外层双引号里写字面引号**：`CHECKS="$X{"id":...}"` 会截断字符串，
   要用 `printf '{"id":%s}' "$(srun_json_str …)"`。
7. **`set -u` 不要用在状态类脚本上**：任何一项检查失败不该让整个状态页空白。
8. **json_scalar 用 awk 的 `index()` 取第一次出现**，不要用贪婪正则（会取到最后一个同名字段）。

**平台类**

9. OpenWrt 的 busybox `stat` 不一定有 `-c` → 用 `srun_file_mode`（stat → `ls -l` 回退）。
10. Windows/NTFS 上 busybox `chmod` 不生效、`stat` 恒返 664 → 测试里不要断言权限。
11. PowerShell 的管道会**转码二进制**（`tar -cf - | ssh` 必坏）；`scp` 不补执行位；
    该固件的 busybox **没有 base64 applet**。
12. Windows PowerShell 5.1 读**无 BOM 的 UTF-8 ps1** 会按 GBK 解码 → 语法全错（`deploy.ps1` 必须带 BOM）。
13. 同时跑两份回归会互相污染（共用 `WORK` 目录）→ 用唯一目录。
14. 动作脚本（apply/dial/relay/diag）在**独立进程**里跑测试，别在 case 宏里 source。
15. **ipk 容器格式**：OpenWrt 21.02.7 的 opkg 只认 `gzip(tar(./debian-binary, ./data.tar.gz, ./control.tar.gz))`，
    也就是**官方包解压后第一项是 `./debian-binary`**。传统 Debian 式 **ar 归档**会被判
16. **中继 80 被 uhttpd 占用 → 访问域名跳 LuCI**：uhttpd 默认绑 `0.0.0.0:80`，socat 绑不上
    `192.168.1.53:80`，于是 `http://<中继域名>` 落到路由器自己的 80 端口（`https://` 正常）。
    修法：`uci set uhttpd.main.listen_http="$(uci get network.lan.ipaddr):80"` + commit + restart，
    再 `relay.sh apply`。**只从 relay_ports 去掉 80 不解决问题。**
    `pkg_init_from_file: Malformed package file`。判断方法：`head -c2 x.ipk | od -An -tx1` 得到 `1f 8b` 才是对的。
    另外 `opkg info <文件名>` 在这个版本上对**任何** ipk 都无输出，不能用它判断包好坏。

---

## 7. 运维手册

### 7.1 部署

~~~powershell
# 全量（17 个文件，2 次密码，自动 chmod / 清缓存 / 重载 rpcd）
powershell -ExecutionPolicy Bypass -File package\deploy.ps1 -Target root@192.168.1.1 -Part all -Check
~~~

只改后端时用 `-Part core`；手工方式见 [package/README.md](../package/README.md) §3.2（注意
`etc/config/srun` 与 `90_srun` **没有 .sh 后缀**，别用 `*.sh` 通配符）。

### 7.1b 另一种安装方式：ipk（不需要 SDK）

~~~powershell
node package/build-ipk.js     # → package/dist/srun-core_0.1.0-1_all.ipk / luci-app-srun_0.1.0-1_all.ipk
~~~

ipk 本质是 ar + 两个 tar.gz，本包是 @@Architecture: all@@ 的纯脚本包，所以不用 SDK。
装/卸用 @@opkg install/uninstall@@，卸载时 prerm 会恢复原版 pppd。
**和 @@deploy.ps1@@ 不要混用**（包管理的文件清单会与实际不符）。

### 7.2 固件升级后必做（重要）

保留配置升级后：`/etc/srun/*` 还在、`/usr/sbin/pppd` 变成新版原版、但 `/etc/srun/pppd.real`
还是**升级前**的旧二进制（可能跑不起来 → 表现为 pppd 起不来）。

~~~sh
rm -f /etc/srun/pppd.real        # 删掉旧备份
/etc/init.d/srun heal            # 重新备份当前 pppd → 装回 wrapper
~~~

诊断页「原版 pppd」会实际跑 `pppd.real --version` 来预警这件事。

### 7.3 回滚（回到阶段 1 之前的纯 shell 方案）

~~~sh
rm -rf /usr/libexec/srun /etc/config/srun /etc/uci-defaults/90_srun
/etc/init.d/srun restart         # 旧 init.d 仍在（若已被替换，从 router/route-a/srun.init 恢复）
~~~

认证路径本来就只有 wrapper + `/etc/srun.*`，**没被改动过**。

### 7.4 常见故障对照

| 现象 | 原因 | 处理 |
|---|---|---|
| 菜单里没有 Srun | 推了前端但没重载 rpcd / 没清缓存 | `/etc/init.d/rpcd restart`；`rm -rf /tmp/luci-*cache*`；Ctrl+Shift+R |
| 页面按钮 403 | ACL 未生效 | 同上 |
| 保存后提示「配置没有变化」 | uci set 没落到暂存区 | 看 `uci show srun` 与 `uci changes srun` |
| `status.sh` 显示 `broken` | `/usr/sbin/pppd` 不是 wrapper | 状态页「一键自愈」或 `apply.sh --heal` |
| 认证一直失败、日志无 CHAP | token 非法 / 时间未同步 | 诊断页看 token 与时间两项 |
| 中继 80 不监听 | uhttpd 占 `0.0.0.0:80` | 见 §9，把 `relay_ports` 改成 `443` |

---


### 7.5 一页纸排障（下次出问题从这里开始）

**第 0 步：永远先跑诊断**（14 项检查，一眼看出坏在哪一层）

```sh
/usr/libexec/srun/diag.sh --text
/usr/libexec/srun/status.sh --text | head -12      # 看 state
logread | grep -E 'pppd|srun' | tail -40
```

**按症状分诊**

| 症状 | 最可能原因 | 一条命令确认 | 修法 |
|---|---|---|---|
| 访问校内站点**跳到 LuCI** | 中继 80 被 uhttpd 占 | `netstat -ltn \| grep ':80 '` | uhttpd 绑 LAN IP（§4.2 注）+ `relay.sh apply` |
| 校内站点 https 也打不开 | 中继没下发 / 域名没解析 | `nslookup www.nchu.edu.cn`、`relay.sh status` | `relay.sh apply` |
| 认证 **E2531** 反复失败 | 时间不准（无 RTC） | `date` 与手机比对 | 等 NTP 或 `ntpd -q -p 10.1.1.1`，停 1 分钟再拨 |
| pppd 每几秒重启、`Couldn't attach to PPP unit 0` | 多个触发源抢 WAN | `uci get network.wan.auto`、`uci get srun.main.autodial` | 只留一个（`wan.auto=0`） |
| `Timeout waiting for PADO packets` | 前面失败太多次，BRAS 暂时不响应 | 看前 5 分钟是否连打 | 停手 3~5 分钟 |
| 状态页 `broken` | `/usr/sbin/pppd` 不是 wrapper | `head -1 /usr/sbin/pppd` | 状态页「一键自愈」/ `apply.sh --heal` |
| 配置页保存后不生效 | 没 commit / 被非法字段拦住 | `uci changes srun` | 重新保存；看表单有没有红字 |
| `opkg ... Malformed package file` | 容器格式不对（必须 gzip+tar） | `head -c2 x.ipk \| od -An -tx1` → 要 `1f 8b` | `node package/build-ipk.js` 重打 |
| 菜单消失 / 按钮 403 | rpcd 没重载、LuCI 缓存 | — | `/etc/init.d/rpcd restart` + 删 `/tmp/luci-*cache*` |

**两条纪律**

1. **冷启动别急着拨号**：没有 RTC，开机时间必错；等 `date` 跟手机一致（状态页不再显示 `time_wait`）再拨。
2. **失败后别连点**：连续 E2531 会让 BRAS 暂时不响应（表现为 PADO timeout），停 3~5 分钟就好。

**要发给别人排查时，这三样够了**

```sh
/usr/libexec/srun/status.sh --text
/usr/libexec/srun/diag.sh --text
logread | grep -E 'pppd|srun' | tail -40
```

## 8. 测试

~~~sh
# 路由器上（busybox 就够，不需要 node/python）
scp -O -r package/srun-core/test root@192.168.1.1:/tmp/ && ssh root@192.168.1.1 'sh /tmp/test/run.sh'

# 开发机（需要 busybox；WORK 必须是唯一目录）
WORK=./tmp-test sh package/srun-core/test/run.sh
~~~

**当前：32 场景 / 170 断言全过**，覆盖 7 种状态、apply（下发/幂等/非法值/--heal/--commit）、
dial（已在线/成功/闸门/pending）、hangup、relay（下发/跳过无 AAAA/stop/未启用/缺 socat）、
diag（健康/三处故障/中继 ok/warn/fail 三档/--text/--bundle）。

---

## 9. 已知限制与遗留

1. **中继 80 端口与 uhttpd 冲突**（设计约束，不是 bug）：路由器 uhttpd 绑 `0.0.0.0:80`，
   socat 无法绑 `192.168.1.53:80`。**建议 `relay_ports='443'`**（HTTPS 够用）；
   诊断会把这种情况判为 **warn 并指认占用者**，而不是 fail。
   若确实要 http 访问校内站点，只能把 uhttpd 挪端口（会让 `http://192.168.1.1` 失效），不推荐。
2. **Makefile 未验证**（无 SDK）。打 ipk 前需要把 `router/route-a/pppd-wrapper.sh` 与
   `router/diagnostics/collect-diag.sh` 复制进 `files/usr/share/srun/`。
3. **诊断包只给路径**（用 scp 取回），没做浏览器下载。
4. **counter 掩码**（`& 0xFFFFF`）未加：UI 必须预测 wrapper 的真实行为，所以算法与
   `router/route-a/pppd-wrapper.sh` 逐字一致；掩码留给 P2 的「跨午夜策略」一起做。
5. `ipv6.nat66` 是三态 `active/idle/unsupported`（本固件恒为 unsupported），与 plan 示例的 "idle" 有偏差，已完成真机确认。
6. 真机验收还差 §6.2 的 6 项。

---

## 10. 阶段 2 是否要做？

**结论：除非你会升级固件 / 反复 `opkg upgrade ppp`，否则不必做。**

| | 现状（wrapper） | 阶段 2（C 插件） |
|---|---|---|
| 日常认证 | 已验证稳定 | 同样 |
| 固件升级后 | 靠开机自愈补回；但 `pppd.real` 可能过期（§7.2 两条命令） | 不用自愈，`/usr/sbin/pppd` 从没被改 |
| 失败模式 | 自愈失败 → 断网，删文件即回滚 | ABI 不匹配 → pppd 直接起不来，也要救 |
| 开发成本 | 0 | SDK + 与固件同版本 ppp 2.4.8 头文件 + ABI 核对 |

它省掉的只是「升级后的一次自愈动作」。真要做时，用
[08-stage2-c-plugin-prompt.md](08-stage2-c-plugin-prompt.md) 作为新对话的起点。
