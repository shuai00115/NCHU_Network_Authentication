# srun-core 回归测试（account 模型重构版）

不需要真机、不需要 LuCI、不需要 SDK。`mocks.sh` 用 shell 函数替换 `uci / ifstatus / ip / netstat / logread / nslookup / date / pgrep` 等；动作脚本在独立进程里 source 运行。测试只使用合成账号 `20230001`、`20230002`、`abc123` 与 docs/09 的向量，不使用真实账号/token/完整 CHAP Name/密码/抓包。

## 运行

```sh
WORK=./.tmp-test sh package/srun-core/test/run.sh
KEEP=1 WORK=./.tmp-test sh package/srun-core/test/run.sh   # 保留夹具便于排查
```

Windows 上 /tmp 不可写时必须给唯一且可写的 `WORK`。`run.sh` 会依次运行主套件以及：
- `test-codec.sh`：共享编码器的字面向量与边界；
- `test-wrapper.sh`：wrapper 到 pppd.real 的参数/字节契约；
- `test-migrate.sh`：旧 token 检查、确认、回滚、错误输入和 legacy 保护。

**本轮实测（2026-12-18，Windows BusyBox）**：主套件 39 场景 / 272 断言；codec 61、wrapper 39、migrate 94；共 **466 断言通过**（子测试各自报告通过数）。Ubuntu CI 的 `sh` 尚未在本轮复核。

## 主套件场景（39）

| 组 | 场景 |
|---|---|
| 状态机 | connected、unauth、time_wait、noaccount、broken、disabled、dialing |
| 中继/显示 | relay、textmode、skew |
| 动态账号模型 | dusk43（18:05:44 的 10000/43 字节）、teacher_early（38）、other_early（30）、override_realm（44）、other_account（abc123）、invalid_account、legacy_pending |
| apply/commit | apply_sync、apply_invalid、apply_heal、apply_commit、apply_commit_fail |
| dial/hangup | dial_online、dial_ok、dial_gate_time、dial_gate_wrapper、dial_pending、hangup_ok、hangup_idle |
| relay.sh | relay_apply、relay_skip、relay_disabled、relay_nosocat |
| 诊断 | diag_ok、diag_findings、diag_text、diag_relay_port80、diag_relay_ok、diag_relay_dead |

原有非认证行为（中继、rebind、拨号闸门、hangup、诊断）的覆盖保留；认证夹具全部重建，不再把 `0123456789abcdef` 当 token，也不再硬编码 411/43/16 位。

## 关键断言

- `20230001@stu.nchu.edu.cn` + `01:02:03`：byte_sum=392、counter=`1013`、encoded=`3634363734343435`、总长 42；`test-codec.sh` 对完整 Name 做 hex 逐字节比较，包含真实 0d0a、无尾随换行。
- 18:05:43 → `ffff`/42，18:05:44 → `10000`/43；00:00:00 → `188`/41；00:59:59 → `f97`/41；23:59:59 → `15307`/43 → 00:00:00 → `188`；超过 0xFFFFF 的 counter helper 输入不会被掩码；不同账号/不同 Account 长度的 encoded/counter/name_len 一起变化；teacher/other/override 不使用 43 常量。
- 拒绝非法字符：空账号、空格、tab/控制、中文/非 ASCII、@、#、非法 realm、未知 identity、非法时分秒。
- 时间：`SRUN_CODEC_TEST_NOW` 注入为 `2026-12-18 01:02:03`；检查 UTC+8 固定（宿主机 TZ=UTC 时仍是 CST-8）与不合理旧时间拒绝。wrapper 测试用会计数的假 date，证明一次拨号只采样一次。
- 泄漏检查：状态/诊断 JSON 及 wrapper 日志不含完整账号、encoded、未脱敏 {S4} 名；relay 场景的旧式完整 Name 日志会被压成 {S4}<redacted>。
- wrapper 实际调用：假 pppd.real 捕获最终 argv（user 在密码前，NAME 是精确合成向量）；非 PPPoE 与 disabled 原样透传；非法账号/过旧时间 fail-closed；旧 token/offset 文件在盘上也不影响新路径。
- 迁移：有效旧 token/offset -> --check 只读（零文件变化、无备份）、--confirm 备份并切换、--rollback 逐项恢复旧 UCI/运行期文件/旧 wrapper/codec 清理；错 offset、大写/短/解码非法字符 token、非数字 offset 全部拒绝且不改状态；未确认时 dial 仍可走旧路径，90_srun 不自动迁移也不动旧文件。
- 所有状态场景保持 JSON 边界、不含账号/encoded/{S4} 未脱敏名。

## 目录

- `run.sh`：主套件 + 子套件入口
- `test-codec.sh`：codec 字面向量/边界测试
- `test-wrapper.sh`：wrapper 集成测试（假 pppd.real/date/uci）
- `test-migrate.sh`：迁移、确认、回滚、legacy 兼容
- `mocks.sh`：可写 UCI/日期/网络 mock（仅测试）
- `run-action.sh`：在独立进程 source 动作脚本

## 平台说明

Windows BusyBox 的 argv 跨进程边界会丢失 CR；`test-wrapper.sh` 仅在该平台对捕获的 argv 做 CR 归一（codec 全字节断言不受影响），Linux/Ubuntu 上应保持严格逐字节；若 CI 发现不一致，以 docs/09 §2.5 的向量为准。Windows/NTFS 上 chmod 不生效，所以测试不依赖权限位断言；真机必须执行 apply/deploy 的 0600 逻辑。
