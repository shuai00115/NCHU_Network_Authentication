# srun-core 回归测试（32 个场景 / 170 条断言）

不需要真机、不需要 LuCI、不需要 SDK：`mocks.sh` 用 shell 函数把
`uci / ifstatus / ip / netstat / logread / nslookup / date / pgrep` 换成固定夹具，
然后在同一个 shell 里 source `status.sh`。

## 在路由器上跑（最贴近真实环境）

```sh
scp -O -r package/srun-core/test root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'sh /tmp/test/run.sh'
```

## 在开发机上跑（需要 busybox）

```sh
WORK=./tmp-test sh package/srun-core/test/run.sh     # /tmp 不可写时
KEEP=1 WORK=./tmp-test sh package/srun-core/test/run.sh   # 保留夹具便于排查
```

## 覆盖范围

| 用例 | 断言要点 |
|---|---|
| connected | state/wan(ipv4,peer,dns,uptime)/ipv6 GUA/name_len=43/apply 无差异 |
| unauth | WAN 未建立 + 自动拨号模式 |
| time_wait | year=1970（无 RTC）时拦截拨号 |
| notoken | token 缺失 → unconfigured |
| broken | /usr/sbin/pppd 是原版 pppd → 提示一键自愈 |
| disabled | enabled=0 → disabled |
| dialing | 刚尝试过但会话未建立 |
| relay | dnsmasq 覆盖 + socat 2/2 监听 + AAAA 目标 |
| skew | 拨号日志 counter 与时间推算不一致 → skew_hint |
| textmode | `--text` 人读输出 |
| apply_sync | UCI→`/etc/srun.*` 下发正确、不重拨、幂等 |
| apply_invalid | offset 非法时一个文件都不写 |
| apply_heal | `--heal` 备份原版 pppd 并装回 wrapper |
| dial_online | 已在线不重复拨号（不调用 ifup） |
| dial_ok | 拨号成功（ifup 被调用，会话建立） |
| dial_gate_time | require_time 拦截（year=1970） |
| dial_gate_wrapper | wrapper 缺失时拒绝并提示一键自愈 |
| dial_pending | 已触发但会话未建立 → `pending:true`（不能当失败） |
| hangup_ok | 断开成功 |
| hangup_idle | 本来就没会话 |
| apply_commit | `apply.sh --commit` 先 commit 再下发 |
| apply_commit_fail | commit 失败要报错且不写运行期文件 |
| relay_apply | 两个域名 → .53/.54、4 个 socat、dnsmasq 覆盖 |
| relay_skip | 解析不到 AAAA 的域名跳过并告警 |
| relay_disabled | 未启用时清理并返回 ok |
| relay_nosocat | socat 未装时明确报错 |
| diag_ok | 健康状态 fail=0 |
| diag_findings | 能定位 wrapper/token/WAN 三处故障 |
| diag_text | --text 人读输出 + --bundle 缺文件时优雅报错 |
| diag_relay_ok | 中继 2/2 端口在监听 → ok（覆盖 netstat/awk 判定） |
| diag_relay_port80 | 80 被 uhttpd 占用 → warn 并指认占用者 |
| diag_relay_dead | 一个端口都没监听 → fail |

每个 status 用例都会检查：输出必须以 `{` 开头、以 `}` 结尾，且**整份输出不含 token 原文**。

> 动作脚本（apply/dial/hangup）的 JSON 是单行，断言用 `^{"ok":` 校验。
> Windows/NTFS 上 busybox `chmod` 不生效（`stat` 恒返回 664），所以 apply 的幂等断言
> 不检查「changed 为空」，而是检查 realm/offset/manual/enabled 没有被重复写。真机上不会这样。
