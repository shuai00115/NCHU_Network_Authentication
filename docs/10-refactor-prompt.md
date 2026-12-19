# 新对话提示词：按真实 Srun V4 账号编码重构项目

> 用法：在本项目根目录新开一个对话，把下面「===== 提示词开始 =====」到「===== 提示词结束 =====」之间的内容整段粘贴过去。
> 这份提示词默认先让新对话给出方案和风险，经你确认后再改代码；如果你希望它直接实施，可把最后“工作方式”改为“先简述方案后直接实施，遇到真实网络验证/不可逆操作前停下询问”。
>
> 背景依据：[09-windows-client-analysis-and-refactor.md](09-windows-client-analysis-and-refactor.md)。

---

===== 提示词开始 =====

请在这个仓库里完成一轮有边界、可回滚的重构：**把 Srun CHAP 用户名从“固定 token + 固定 411 offset”改成“由原始账号和身份动态派生”**。先完整阅读：

- `docs/09-windows-client-analysis-and-refactor.md`（本次分析的权威文档，必须按它）
- `README.md`
- `package/README.md`
- `docs/07-stage1-luci-app-delivery.md`
- `docs/06-pitfalls.md`

仓库中较早的 README、抓包报告、项目手册和阶段 2 计划里仍留有“16 位固定 token / counter_offset=411 / 固定 43 字节”的旧结论，**这些内容已被 `docs/09-windows-client-analysis-and-refactor.md` 更正**。不要按旧结论继续设计；本次也要把仍然有效的旧文档同步改正确。

### 项目现状

- 项目在 `D:\Develop\code\NCHU_Network_Authentication`，是 OpenWrt 21.02.7 / Redmi AX3000 上的 NCHU Srun 校园网自动认证项目，包含 `srun-core`（shell 后端）、`luci-app-srun`（LuCI 三页）、pppd wrapper、ipk 打包和离线回归测试。
- 现有方案已经能在本人账号上真实拨号成功：标准 PPPoE + CHAP-MD5，由 `/usr/sbin/pppd.real` 完成；`/usr/sbin/pppd` 是本项目的 shell wrapper。
- 目前正常工作的前提是：某个账号对应的 `/etc/srun.token`、`/etc/srun.offset=411` 和 `stu.nchu.edu.cn` 已经在现场配置好。换账号、换身份（教师/其他）或改用无补零 counter 时，旧模型不成立。
- 路由器无 RTC；当前有对时闸门、wrapper 自愈、LuCI 状态/配置/诊断页和 32 场景/170 断言离线回归。真机网络已经可用，但不要在没有用户确认时断它的网或改 WAN。

### 已由逆向分析确认的事实（不要重新猜）

客户端的 `SrunClientEncryptAccount.dll` 导出 `SRunEncodeAccountV4D`，它生成的 CHAP Name 等价于：

```text
按第一个 '@'（没有则 '#'）把登录名分成 local 和 realm
byte_sum = local 每个字节的 ASCII/有符号字节和（普通数字账号就是字符码和）
encoded  = local 每个字节 +4 后转两位小写十六进制
counter  = printf("%x", 本地当天秒数 + byte_sum)   # 不补零、不 & 0xFFFFF
CHAP Name = "{S4}" + counter + CRLF + encoded + "@" + realm
```

- “16 位 token”其实只是 8 位数字账号加 4 后的 hex；账号长度不同，hex 长度就不同。
- 旧值 `411` 是该 8 位数字账号各字符 ASCII 码之和，不是协议常量。
- 客户端学生/教师/其他分别使用 `stu.nchu.edu.cn` / `nchu.edu.cn` / `tmp`。
- 对 8 位账号、`stu.nchu.edu.cn`，傍晚以后 counter 为 5 位时 Name 才是 43 字节；凌晨/上午可能只有 3～4 位 counter，Name 为 41/42 字节；教师/其他身份也不是 43 字节。
- 证据、边界行为和黄金测试向量都在 `docs/09-windows-client-analysis-and-refactor.md`。现有 pcap 全部来自晚间同一个账号，所以旧观测才看似“固定”。
- 不要重新逆向客户端，不要把客户端安装包、解包文件、DLL 或真实账号/token/完整 CHAP Name 加入仓库或贴进对话。

### 本次目标（P0 + P1，先做这些）

1. **改数据模型**：用原始 `account`（本地部分，不含 `@realm`）和身份类型/ realm 取代 `token_file`、`counter_offset`、`verify_name_length` 的旧语义。建议 `identity=student|teacher|other`，分别映射到上述三个 realm；允许高级 realm 覆盖。UCI 字段名可以按现有风格微调，但要保持单一配置来源。
2. **建立单一编码器**：把推导逻辑收口到一个共享模块（例如 `package/srun-core/files/usr/libexec/srun/codec.sh`），供 `router/route-a/pppd-wrapper.sh`、`lib.sh`、`status.sh`、`diag.sh` 和测试共同调用，禁止维护两份公式。要求 `LC_ALL=C`、输入校验、拒绝控制字符/空白/非法分隔符，时间要单次采样且可测试注入。
3. **修 wrapper**：去掉旧的 token/offset 读取、`%05x` 和 43 字节硬校验；按真实算法输出 `{S4}<counter>\r\n<encoded>@<realm>`；仍用 `exec pppd.real "$@" user "$NAME" password "$PASSWORD"`，不重写 PPPoE/CHAP，不破坏当前能拨号的路径和回滚能力。
4. **同步所有调用层**：`etc/config/srun`、`etc/uci-defaults/90_srun`、`apply.sh`、`status.sh`、`diag.sh`、`dial.sh`、LuCI 的 `config.js`/`status.js`/`diag.js` 和 ACL、`build-ipk.js`、`deploy.ps1`。UI 增加原始账号与身份选择，去掉 token 输入和手工 offset；状态/诊断显示动态期望长度与实际长度，不泄露完整账号或 encoded 值。
5. **兼容迁移**：已有现场可以保留旧配置作为过渡。实现一次迁移：旧 16 位 hex token 逐字节解码后 `-4` 恢复账号，验证可打印 ASCII 且 `sum(account)==旧 counter_offset`；只有成功且用户确认后才替换旧文件，失败要保留原状并报错。未迁移前不得让线上配置失效。
6. **重写测试**：现有 `0123456789abcdef` 假 token 夹具代表旧模型，不能只改文案。加入：
   - 合成账号 `20230001@stu.nchu.edu.cn` 的黄金向量（`01:02:03` → counter `1013`、encoded `3634363734343435`、总长度 42）；
   - 同账号跨越 `18:05:44` 后 counter 变 5 位、长度 43；
   - 00:00 边界、23:59:59→00:00:00、不同账号、student/teacher/other、旧 token 迁移、非法字符和错误 offset；
   - 更新后的全部 `srun-core` 离线回归必须通过；保留原有非认证功能（中继、rebind、拨号闸门、诊断等）的测试。
7. **同步文档**：README、package/README、项目手册、旧抓包分析、阶段 1 交付总结、`docs/C-PPPD-PLUGIN-PLAN.md`、`docs/08-stage2-c-plugin-prompt.md` 中错误或过时的协议结论。明确标注哪些是历史记录。尤其不要保留一份会教下一个人继续使用旧 token 模型的 C 插件提示词。

### 约束与边界

- 先读代码和文档再动，保留与本任务无关的用户改动；当前工作区应当只有本次新增的分析文档、提示词，以及 README 中的索引/更正提示（以 `git status` 为准）。
- 不安装/执行原 Windows 客户端，不访问真实认证接口，不进行真实拨号、断网、改 WAN/firewall/dnsmasq 或写路由器；这些必须另行征得用户确认并在用户本人账号上做。
- 不扩大范围到 IPv6 中继、DNS rebinding、luci 主题、打包容器格式等无关问题。
- 本轮不做 C pppd 插件，不实现 IPoE/Portal v2，不实现客户端已废弃的 UDP 心跳。可以记录后续建议。
- 不使用真实账号、真实 token、旧完整 CHAP Name、密码或抓包作测试夹具；只使用文档里的合成向量。
- 不提交 git commit/push；把改动留在工作区供用户 review。

### 工作方式

1. 先用只读方式检查当前实现、测试和文档引用，给出：文件级修改清单、目标 UCI schema、codec/wrapper 设计、迁移与回滚步骤、测试计划、风险。
2. 特别说明你如何证明新算法与 `docs/09-windows-client-analysis-and-refactor.md` 一致，以及如何避免把旧测试改绿但语义仍错。
3. 等用户确认方案后再实施；每完成一块就跑相应测试并报告真实结果。
4. 最后给出完整验收对照、尚未验证的项目（特别是真机验证）、以及建议的下一步。

===== 提示词结束 =====

---

## 最短可用版

如果不想贴长提示词，可以发这一句，但效果通常不如上面的完整版：

> 请先读 `docs/09-windows-client-analysis-and-refactor.md` 和仓库现有实现。这份文档更正了此前 Srun CHAP 用户名“固定 token + 411 + 43 字节”的误判。请先只读审查，按文档 P0/P1 给出把账号编码改为“原始账号动态派生”的完整重构方案、迁移步骤、测试计划和风险；我确认后再改代码。重点是 wrapper、lib/UCI/LuCI、离线测试和旧文档同步，不要先做 C 插件或 IPoE。
