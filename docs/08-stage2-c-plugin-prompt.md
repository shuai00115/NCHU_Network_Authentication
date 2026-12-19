# 阶段 2 提示词（已撤回，不可执行）

> **2026-12-18：原《阶段 2 提示词：C pppd 插件 srun-name.so》已整篇撤回。**
>
> 原提示词要求实现者以旧 wrapper 为“认证算法逐字基准”，并硬性验收“CHAP Name 恰好 43 字节”、读取 `/etc/srun.token` / `counter_offset`。这些都已由 [Windows 客户端逆向分析与重构建议](09-windows-client-analysis-and-refactor.md) 与本次 account 模型重构否定；保留原文会诱导下一位实现者重新引入错误算法，因此不再提供可直接粘贴的旧提示词。

## 当前状态

- 本轮只完成了 P0/P1 的账号模型/共享 codec/迁移/离线验证；**没有做 C pppd 插件**，也不建议在真机新模型验收前开始。
- 现行实现是 `srun-core` 的 shared `codec.sh` + pppd wrapper。C 插件若未来要做，必须先按 [C 插件方案（已更正）](C-PPPD-PLUGIN-PLAN.md) 重新评估；不得复用旧 token/offset/补零/43 字节假设。
- 未来需要提示词时，必须重新阅读 docs/09、package/README.md 与现有 codec，并使用合成向量验证；不要恢复本页的旧提示词。

## 下一步更安全的方向

1. 由用户在本人账号上安排一次安全时段，对 account 模型做一次真机拨号验收（记录 counter、实际 Name 长度、identity/realm，不公开完整 Name）、旧配置迁移演练与回滚演练。
2. 只有在需要降低固件升级维护成本、且用户另行确认后，才评估 C 插件、SDK/ABI 与独立回滚；不要把它混入本轮重构。
