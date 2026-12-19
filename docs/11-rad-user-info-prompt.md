# 新对话提示词：为项目增加 rad_user_info 在线核验

> 用法：在项目根目录新开对话，把「===== 提示词开始 =====」和「===== 提示词结束 =====」之间整段复制过去。
> 背景见 [09-windows-client-analysis-and-refactor.md](09-windows-client-analysis-and-refactor.md) 的 §3.3 和 §7 的 P2。

---

===== 提示词开始 =====

请在这个仓库里为 OpenWrt/LuCI 的 Srun 项目增加**可选的 `rad_user_info` 服务端在线核验**。先阅读 `docs/09-windows-client-analysis-and-refactor.md`、`README.md`、`package/README.md`、`package/srun-core/files/usr/libexec/srun/status.sh`、`lib.sh`、`diag.sh` 和 `package/luci-app-srun/htdocs/luci-static/resources/view/srun/status.js`。

### 背景

之前逆向的 Windows 官方客户端拨上 PPPoE 后会请求：

```text
GET http://10.1.88.4/cgi-bin/rad_user_info
```

客户端把响应里的 `error == "ok"` 当作“服务端确认在线”，并从响应读取 `user_name`、`wallet_balance`、`sum_bytes`、`sum_seconds`、`products_name`、`billing_name`、`products_id`、`real_name`、`domain` 等字段。

当前路由器项目只用 `ifstatus` 和 IPv4 地址判断 `connected`，没有调用这个接口。本次只补这一项**只读在线核验**，不要重新改账号编码、CHAP、pppd wrapper、迁移或拨号流程。仓库当前有尚未提交的 P0/P1 重构改动（account + identity + 共享 codec），必须保留，不要回退或覆盖。

### 必须满足的设计

1. 在核心脚本中增加一个可复用的查询函数（放 `lib.sh` 或独立 `rad_info.sh` 均可），使用路由器现有工具发起一次 HTTP GET；优先使用 OpenWrt 自带的 `uclient-fetch`/`wget`/BusyBox wget，不新增 curl/jq 依赖。超时控制在约 2～3 秒，单次尝试，无重试循环。
2. 请求不需要账号、密码或 token，仅依赖当前 PPPoE 会话的源地址；不要向接口发送密码，不要改成 POST，也不要实现登录/注销接口。
3. 安全降级：
   - 只在 WAN 已连接且有 IPv4 时查询；未联网时返回 `checked:false / available:false` 及原因，不发起请求。
   - HTTP 失败、超时、无 wget、响应不是 JSON 都只能算“未知/不可达”，**不能把本地的 `state=connected` 改成离线或 broken**。
   - 响应能解析且 `error == "ok"` → 服务端 `online:true`；有明确 `error` 且不是 `ok`（如 `not_online_error`）→ `online:false`，并在状态里保留该错误码。
   - 解析响应时防止值里的引号、换行等破坏 JSON；继续使用现有 JSON 转义助手，不 eval 服务器返回值。
4. 探测只放在**全量** `status.sh`（以及可选的 `diag.sh`）里；`status.sh --fast` 必须完全不发网络请求，因为 LuCI 每 5 秒轮询用的是 `--fast`。手动「刷新」走全量状态可以触发一次探测。
5. 在 `status.sh` 的 JSON 里增加结构化的服务端信息块（名称可按现有风格定，但要有 checked/online/error/reachable 及解析到的流量、时长、余额、产品等字段，缺字段用 null），并同步 `status.sh --text` 的服务端小节；如果加进 `diag.sh`，要按现有 `chk` 结构加一项“服务端在线核验”，无 WAN 时跳过或 warn，不能拖慢其他诊断。
6. 在 LuCI `status.js` 展示服务端核验结果（例如“服务端确认在线 / 服务端不可达 / 服务端返回未在线”及流量、时长、余额、产品），所有判断仍由后端给出；不要把探测放到浏览器端，也不要每 5 秒调用。
7. 隐私：`user_name` 若要展示须脱敏（或默认不展示），不要写入 log、不要放进诊断包原始值；测试和文档不得出现真实账号或响应样本。
8. 增加离线测试：在 `mocks.sh` 里 mock HTTP 工具和响应 fixture，至少覆盖：
   - `error:"ok"` 且包含流量/时长/产品字段；
   - 非 ok 的明确错误码；
   - 超时/非零退出/非 JSON；
   - `--fast` 绝对不调用 mock HTTP 工具（可用哨兵文件验证）；
   - WAN down 不探测；
   - 响应字段含引号/换行时 JSON 仍合法；
   - 服务端失败不会改变本地 `connected` 状态。
   同时更新原有回归，`sh package/srun-core/test/run.sh` 必须全绿。
9. 同步 `package/README.md` 中状态 JSON/字段、诊断项数量和测试数（若数量变了）；README 或 docs/09 里可把该项从 P2 标记为已实现，但不要改掉旧协议结论。

### 边界

- 本轮不改认证账号编码/pppd wrapper，不实现 `srun_portal_message`、`srun_portal_log`、自助服务 SSO、IPoE/Portal v2、UDP 心跳或 C 插件。
- 不真正访问 `10.1.88.4`、不拨号、不断网、不改 WAN/firewall/dnsmasq、不写路由器。先用 mock 完成离线验收；任何真机验证必须另行得到我的明确同意。
- 工作区有未提交改动，不要 commit/push，不要重置其他文件；只改与本次任务相关的文件。

### 工作方式

先只读检查，给出简短方案（新增字段/函数、涉及文件、如何保证 `--fast` 零请求、测试用例和风险），等我确认后再实施。完成后报告实际测试输出、改动文件，以及哪些真机行为仍未验证。

===== 提示词结束 =====

---

## 最短版

> 请先读 `docs/11-rad-user-info-prompt.md`，按其中要求为现有项目增加可选的 `GET http://10.1.88.4/cgi-bin/rad_user_info` 只读在线核验：仅全量 `status.sh`/诊断触发、`--fast` 零网络请求、失败不影响本地 connected、补 mock 测试和 LuCI 状态展示，先给方案我确认后再改。不要改账号编码、拨号或其他接口。
