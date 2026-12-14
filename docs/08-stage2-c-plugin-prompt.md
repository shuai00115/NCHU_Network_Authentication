# 阶段 2 提示词：C pppd 插件 srun-name.so

> 用法：新开一个对话，把下面「===== 提示词开始 =====」到「===== 提示词结束 =====」之间的内容
> 整段粘贴过去（第一行可以作为对话的开场白）。

---

===== 提示词开始 =====

仓库在当前项目根目录，请先读这三份文档再动手：

- docs/C-PPPD-PLUGIN-PLAN.md（§8 是本次任务的技术要点，§9 是迁移与回滚，§11 是验收清单）
- docs/07-stage1-luci-app-delivery.md（阶段 1 已完成什么、踩过哪些坑、现在的认证链路）
- docs/06-pitfalls.md（历史踩坑）

**当前状态**：阶段 1 已完成并在真机验证可用。认证目前靠「pppd wrapper」——
`/usr/sbin/pppd` 是本项目的 shell wrapper，它读 `/etc/srun.*` 拼出 43 字节 CHAP Name，
再 `exec /usr/sbin/pppd.real`；`/etc/init.d/srun` 负责开机自愈与对时闸门。
LuCI 有三页（状态/配置/诊断），后端在 `/usr/libexec/srun/`，回归测试 32 场景 / 170 断言全过。

**本次任务**：实现阶段 2 —— C 语言 pppd 插件 `srun-name.so`，让 pppd 在原版二进制里
设置 CHAP Name，从而**不再需要替换 `/usr/sbin/pppd`**。

### 环境（实测，别猜）

- OpenWrt 21.02.7，target `ipq50xx/arm`，`arm_cortex-a7_neon-vfpv4`，musl，kernel 5.4.164
- ppp `2.4.8.git-2020-10-03-3`（含 ppp-mod-pppoe），插件目录 `/usr/lib/pppd/2.4.8/`
- 路由器无 RTC；无 `ip6table_nat.ko`；**我没有 OpenWrt SDK**
- 开发机 Windows 11（OpenSSH 9.5，`scp` 需要 `-O` 才能连 dropbear；有 busybox、node）

### 硬约束（违反就会白忙）

1. pppd 2.4.8 的 CHAP Name 取全局数组 `user[MAXNAMELEN]`，**不是** `our_name`。
2. 插件必须声明 `char pppd_version[] = VERSION;`，否则 pppd 拒绝加载。
3. ppp.sh 可能在命令行传 `user <占位符>` 覆盖插件在 `plugin_init()` 里设的值 →
   用 `add_notifier(&phasechange, …)` 在 `PHASE_ESTABLISH` 时再写 `user`。
4. **不许破坏现有路径**：阶段 1 的 wrapper 与自愈必须保持可用，回滚 ≤ 2 条命令。
5. **token 不进日志**：只记 counter 与 Name 长度。
6. 认证算法以 `router/route-a/pppd-wrapper.sh` 为准**逐字对照**（`{S4}%05x\r\n<token>@<realm>`，43 字节）
<token>@<realm>`，43 字节）。

### 请先回答这四个问题，再写代码

1. **没有 SDK 怎么交叉编译？** 给我具体可执行的方案（含下载/校验步骤），例如：
   下载对应 SDK（musl + 能匹配的 gcc）／用 Docker 跑官方 openwrt SDK／其他。
   注意这是 QSDK 变种固件，`pppd_version` 与结构体布局都必须和固件里那份 ppp 一致。
2. **头文件从哪来、怎么核对一致？**（ppp-2.4.8 源码的 `include/pppd/*.h`）
3. 如果三选一都走不通，你**是否建议不做阶段 2**？请直接给结论和理由，不要硬上。
4. 你需要我提供什么（SDK 能否下载、是否有可折腾的测试机、能否短暂断网）？

### 交付物

- `package/srun-pppd-plugin/Makefile`（装到 `/usr/lib/pppd/2.4.8/srun-name.so`）
- `package/srun-pppd-plugin/src/srun-name.c`（中文注释，风格与现有脚本一致）
- 启用/回滚：扩展 `/usr/libexec/srun/apply.sh`，新增 `--plugin` / `--wrapper` 两种模式
- 诊断增强：`diag.sh` 增加「插件是否存在 / 能否被 pppd 加载 / 当前生效的是 wrapper 还是插件」
- 结果文档 `docs/08-stage2-result.md`

### 验收标准（每条都要给出证据，不接受"应该可以"）

1. `file` / `readelf -h` 证明产物架构与固件一致
2. pppd 加载插件（logread 里出现插件自己打的 info 日志）
3. 用 pppd debug 或抓包证明 **CHAP Name 恰好 43 字节、counter 随时间正确递增**
4. 重启 / 断网重连后仍能认证
5. **回滚到 wrapper 两条命令内完成，5 分钟内恢复认证**
6. 阶段 1 的 170 条断言仍然全过（`sh package/srun-core/test/run.sh`）

### 不要做的事

- 不要为了"看起来能用"去改网络/防火墙/dnsmasq 配置
- 不要在 ABI 未验证前把它设成默认路径
- 不要改认证算法，也不要顺手重构阶段 1 的脚本

### 工作方式

先给方案 + 风险评估（含"建议不做"这种结论），我确认后再写代码；每步都要可验证；
遇到需要我提供的信息直接问。

===== 提示词结束 =====
