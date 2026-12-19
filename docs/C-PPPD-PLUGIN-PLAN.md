# Srun C pppd 插件方案（未实施 · 已按 account 模型更正）

> **状态（2026-12-18）**：原计划中的 C pppd 插件 `srun-name.so` **没有实施，也不是本轮 P0/P1 的交付**。本文件曾基于旧 token/offset/%05x/43 字节模型给出 UCI、C 骨架和验收项；该协议模型已被 [docs/09-windows-client-analysis-and-refactor.md](09-windows-client-analysis-and-refactor.md) 更正。旧代码骨架不可复制使用，已从本文件移除。
>
> 现行生产路径是 `srun-core` + shared `codec.sh` + pppd wrapper。本文只记录后续评估插件时需要遵守的约束；真正动手前还要让用户单独确认任务范围。

## 1. 现阶段结论

- 不重写 PPPoE、LCP、CHAP-MD5、IPCP/IPv6CP；继续用 OpenWrt 的 pppd/ppp-mod-pppoe。
- 不改变 pppd 2.4.8 的 `user`/全局用户名路径，不回到 `our_name` 的错误说法（旧 docs/03 中那一处已被更正）。
- wrapper 自愈、对时闸门、状态/配置/诊断三页、显式迁移/回滚已经满足日常使用。C 插件的潜在收益仍是：不替换 `/usr/sbin/pppd`，固件升级后少一次修复；代价是 ABI 风险。
- 本轮不做 C 插件、不实现 IPoE/Portal v2、不实现客户端未调用的 UDP 心跳。

## 2. 当前要保留的状态模型

UCI 的唯一人工来源与运行期文件见 [package/README.md](../package/README.md)：

```uci
config srun 'main'
    option account '...'          # 原始本地账号（不是 token）
    option identity 'student'     # student | teacher | other
    option realm_override ''      # 可选高级覆盖
    option enabled '1'
    option autodial '0'
    option wait_seconds '900'
    option require_time '1'
    option wan_iface 'wan'
```

- `apply.sh` 生成 `/etc/srun.account`（0600）、`/etc/srun.realm`、`/etc/srun.identity`；不再有作为输入的 token/offset。
- 旧现场 `legacy_pending` 在用户确认前保持旧 wrapper/旧文件；`migrate.sh --check/--confirm/--rollback` 负责切换和回滚。
- 完整 S4 格式与边界见 docs/09 §2；编码函数只在 `package/srun-core/files/usr/libexec/srun/codec.sh`。

## 3. 如果以后实施：必须满足的接口/算法约束

1. 输入来自 account + identity（可选 realm_override），而不是抓包得到的静态用户名/旧 token；要兼容迁移后的现行 UCI。
2. CHAP Name 与 docs/09 及共享 codec 等义：byte_sum=local 字节和；encoded=每字节 +4 两位小写 hex；counter=`printf("%x", sod+byte_sum)` 不补零、不掩码；真实 CRLF；realm 映射 student→stu.nchu.edu.cn、teacher→nchu.edu.cn、other→tmp；动态长度、不硬编码 43。
3. **单一实现原则**：C 插件若未来落地，也不能在代码里再放一份无主公式。优先方案是调用同一个已部署编码器/明确抽取的共享合同并要求一致性向量测试；若不得不由 C/共享库实现，必须先定义机读向量并让 shell codec 与插件共用向量，删除重复推导入口。不得把旧 `token/offset` 分支留作 fallback。
4. 时间必须一次本地采样（固定 Asia/Shanghai / UTC+8）；测试应可注入；非法时间 fail closed。输入白名单与当前 codec 一致：安全可打印 ASCII 本地账号、拒绝空白/控制字符/@/#/非 ASCII。
5. pppd 2.4.8 CHAP Name 路径是全局 `user[MAXNAMELEN]`（不是 `our_name`）；选项解析可能覆盖，需 verified phasechange 通知器或等价时序。必须声明 `pppd_version[] = VERSION` 并核对 ABI；在 ABI 未验证前不能设默认路径。
6. 保留 wrapper 作为可回滚方案：安装/启停不能破坏现有 `/etc/srun.*`、旧 wrapper 源、`pppd.real` 备份；回滚 ≤ 2 条命令；绝不能在用户未确认时断网或改 WAN/firewall/dnsmasq。

## 4. 安全要求（现行已实施）

- 完整账号、encoded、完整 CHAP Name、密码永不进日志或 UI 状态/诊断；运行期 account 和 UCI 文件 0600。
- 状态/诊断只显示 counter、动态长度、identity/realm；bundle 再经 `srun_redact`。
- ACL 只放行 `/usr/libexec/srun/*` exec 与 srun UCI 读写；不再写 `/etc/srun.token`，不直接开放 `/etc/srun.account`。
- 服务端真实接受度是单独风险：离线与算法一致不等于校园网服务器已接受无补零 counter/教师/其他身份。

## 5. 若未来做 C 插件的最低验收清单

- [ ] 重新经用户确认 P0/P1 已完成且有真机新模型成功证据；不把旧模型成功当作新模型 C 插件的证据。
- [ ] 产物架构/ABI 与固件 pppd 2.4.8 一致；`pppd_version[] = VERSION`；有加载日志。
- [ ] 用 docs/09 合成向量逐字节验证正确：01:02:03 → 42 字节；18:05:44 → 43 字节；teacher/other 也正确；不要用任何真实账号。
- [ ] 单次时间采样、固定 UTC+8、输入校验与现行 codec 相同；有 C 与 shell codec 的差分向量。
- [ ] 不读取旧 token/offset；迁移/回滚路径保持。
- [ ] 旧 wrapper 可立即恢复，回滚后现有 466 条离线断言仍通过（以届时实际数为准）；在另一台测试设备或明确同意前不改主路由器。
- [ ] 不改变 IPv6 中继、DNS rebinding、打包容器等无关模块。

## 6. 回滚设计（未来若实施）

保留阶段 1 的 wrapper、`/etc/srun/pppd-wrapper.sh`、`/etc/srun/codec.sh` 和 `/usr/sbin/pppd.real`；卸载/回滚插件只需恢复 wrapper 安装与 pppd 选项，并重启 srun 的受控流程。当前旧配置迁移回滚仍用 `migrate.sh --rollback`，与未来插件回滚是两件事。

## 7. 参考资料

- [协议权威依据](09-windows-client-analysis-and-refactor.md)
- [现行安装、UCI、迁移与回滚](../package/README.md)
- [pppd wrapper 说明](../router/route-a/README.md)
- [踩坑记录](06-pitfalls.md)
- [阶段 1 历史真机验收](07-stage1-luci-app-delivery.md)
