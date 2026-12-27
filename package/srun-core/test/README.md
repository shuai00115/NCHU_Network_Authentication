# srun-core 回归测试（v0.2.1）

完全离线：不需要真机、LuCI、SDK 或真实校园网。`mocks.sh` 用 Shell 函数替换 uci/ifstatus/ip/netstat/logread/nslookup/date/pgrep/ifup/ifdown 及 cp/mv/chmod/mkdir；动作脚本在独立进程（`run-action.sh`）里 source 运行。只使用合成账号 `20230001`、`20230002`、`abc123` 与合成密码，不读取 private/或真实配置。

## 运行

```sh
node package/srun-core/test/test-luci.js
node package/srun-core/test/test-ipk.js
WORK=./.tmp-test sh package/srun-core/test/run.sh
KEEP=1 WORK=./.tmp-test sh package/srun-core/test/run.sh   # 保留夹具
```

test-ipk.js 将打包器和两个包的发行源码复制到独立目录构建，逐字节核对核心包内的 pppd-wrapper.sh 和 collect-diag.sh，检查两个包均无中继代码，并提取核心包的 postinst。用本地替身核对正常安装、镜像构建和三个失败点的执行顺序、退出状态与日志。测试使用 Node.js 18 或更高版本及 tar，在 Windows 上调用 BusyBox。测试结束后清理本次临时目录，保留已有安装包。

Windows 上 /tmp 不可写或权限位不生效时，必须给唯一可写的 `WORK`。统一入口依次运行：

| 套件 | 断言数 | 内容 |
|---|---:|---|
| 主套件（run.sh） | 245 | 状态、配置、拨号、诊断、旧版设置兼容与官网 DNS 覆盖提醒 |
| test-codec.sh | 61 | 共享编码器字面向量、边界、固定时区、拒绝非法输入 |
| test-wrapper.sh | 58 | argv/精确字节、单次 date、接口 ipparam 隔离、自定义接口密码、fail-closed |
| test-migrate.sh | 109 | 旧 token 检查、确认、回滚、错误输入、legacy 保护 |
| **test-v021.sh** | **303 / 52 场景** | v0.2.1 安全安装/事务/DNS/重拨/状态/锁/脱敏 |
| 合计 | **776** | 仅统计离线测试 |

Windows BusyBox 统一入口通过 776 项断言。另运行 node package/srun-core/test/test-luci.js 验证表单参数和处理结果。Linux 执行权限及真实 LuCI、rpcd、netifd 行为仍需集成验证。

repair-cases.sh 由 test-v021.sh 加载，新增 9 组、64 项断言。使用 REPAIR_ONLY=1 WORK=./.tmp-repair sh package/srun-core/test/test-v021.sh 可单独运行。模拟 UCI 区分临时包和原包，文件切换时更新字段，并能在提交期间注入其他写入，用于核对隔离、字段归属与失败恢复。模拟器不能替代 libuci 对文件与回滚的实际处理。

## v021 专项（test-v021.sh，52 场景）

- **安装/自愈**：全新安装默认停用且不碰原 pppd、备份 copy 失败、wrapper 安装失败、原版 pppd 缺失/不可执行、备份损坏/备份是 wrapper、自愈幂等、系统升级旧备份归档 `.prev`。
- **配置**：自定义 WAN + 密码写所选接口、WAN 不存在/非 pppoe/非法名字、停用、无效 identity、wait_seconds 超范围、realm_override 非法、srun commit 失败（原套件）、network 第二提交失败、成功提交后 mv 失败的事务回滚并重试、chmod 失败、密码留空不提交 network、权限请求 600 的 chmod 断言、临时文件清理。
- **DNS 白名单**：添加 nchu.edu.cn、重复保存不重复、不重复 reload/commit、已有用户条目保留、关闭只删插件记录、非法/非校园 realm 不改白名单、commit dhcp 失败仍 ok+warning 且不写管理记录。
- **拨号/重拨**：在线重拨、离线重拨、ifdown 失败、ifdown 超时仍在线（不报成功）、ifup 失败、新连接等待超时、--phase down/up 两阶段与重复 up 拒绝、dial ifup 失败、hangup ifdown 失败、hangup 超时、锁占用 LOCK_BUSY、死 PID 锁回收。
- **状态/安全**：WAN up 但无 l3dev（unconfirmed）、会话已起但无 IPv4、connected 仍显示“认证状态未确认”、`auth_confirmed=false`、`require_time` 提示、status/diag/apply 输出无账号/encoded/密码/{S4}。

## 测试钩子（仅测试环境）

- `SRUN_CODEC_TEST_NOW`/`SRUN_CODEC_TEST_EPOCH`：注入时间（生产不设置，走一次 date）。
- `SRUN_TEST_FORCE_NOEXEC=<path>`：Windows 上 chmod 后 `-x` 恒真，用于测试 srun_pppd_probe 的“不可执行”分支；Linux 会用实际权限位。生产不设置。
- `SRUN_NEW_PASSWORD`：模拟配置页通过 `fs.exec` 的 env 传密码给 apply；不进入 argv/日志/JSON。
- mock 失败注入：`mock/uci-commit-fail[-config]`、`mock/fail-cp|mv|chmod|mkdir`（文件里写匹配子串）。`mock/uci-commit-fail` 的调用日志先写入再失败。
- `SRUN_LOCK_WAIT=0` 用于快速锁测试；`mock/log-chmod` 写入时记录 chmod 意图（因为 Windows 文件权限位不可信）。

## 说明 / 未验证

- Windows BusyBox 的 argv 跨进程边界会丢 CR：wrapper 测试只在 Windows 对捕获 argv 的 CR 归一并减长度；codec 精确字节断言仍严格。Linux CI 保持严格逐字节。
- Windows 的 chmod 不生效（stat 仍可能 664），所以**没有**用真实 stat 断言 0600/0700；只断言代码请求的 chmod 模式与临时文件清理。实际权限位由 Ubuntu CI/真机验证。IPK 的 tar header 模式另由构建校验。
- 覆盖为 mock 行为，不等于真实 netifd/pppd/局域网/认证服务器或 LuCI 浏览器验证；这些未在本次环境执行，见 [修复与验收清单](../../../docs/history/v0.2.1/repair-plan.md)。
