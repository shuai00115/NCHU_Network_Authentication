# v0.2.1-1 候选版本审查记录

审查对象为基于 a8cafc0 的第一轮未提交修改。下表的行号对应修复前的文件。后端脚本位于 package/srun-core/files/usr/libexec/srun，前端位于 package/luci-app-srun/htdocs/luci-static/resources/view/srun。

在 Windows BusyBox 上通过统一入口运行了 725 项断言（主测试 273、codec 61、wrapper 58、迁移 94、v021 239）。重新打包后两个 IPK 的文件内容和权限与原产物一致。以下八个额外场景使用独立临时目录、模拟的 UCI、接口与合成凭据。未连接路由器。

| 编号 | 级别 | 位置 | 触发条件与观察 |
| --- | --- | --- | --- |
| 1 | P0 | config.js 297、apply.sh 228/404 | 上游源码核对。网页保存到会话暂存区，Shell 直接提交默认暂存区。改接口同时改密码可能按旧接口写入。未真机复现。 |
| 2 | P0 | apply.sh 232 | 补测 1。存在 legacy 源和原版 pppd、缺失 pppd.real 时，自愈覆盖原版并返回成功。 |
| 3 | P0 | hangup.sh 46、status.js 149 | 补测 2。停用、无账号、DHCP 在线时，点击断开仍调用 ifdown。 |
| 4 | P1 | lib.sh 965、hangup.sh 55、redial.sh 78 | 补测 3、4。接口 up 但无 IPv4 时，断开和重拨都误报 ALREADY_DOWN。读取了未定义的 SRUN_WAN_INTERFACE_UP。 |
| 5 | P1 | apply.sh 163/350 | 补测 5。移除预建的 etc/srun 后首次保存无法写入 .account-mode。 |
| 6 | P1 | apply.sh 493/582、uninstall.sh | 补测 6。插件停用且白名单为空时，自愈添加 nchu.edu.cn。卸载未处理归属记录。 |
| 7 | P1 | lib.sh 977、status.sh 231 | 补测 7。配置为 PPPoE、实际协议仍为 DHCP、有 IPv4 时，拨号返回 ALREADY_ONLINE。 |
| 8 | P1 | lib.sh 616、redial.sh 71 | 补测 8。密码为空时重拨仍执行 ifdown，原有会话丢失。 |
| 9 | P2 | apply.sh 72–84 | 静态审查。终止信号直接清理快照，暂存文件移开后可能丢失，回滚涉及无关配置。 |
| 10 | P2 | diag.sh 109 | 静态审查。未接管时没有 pppd.real 属于正常情况，却会报告故障。 |
| 11 | P2 | package/build-ipk.js 116 | 静态审查。postinst 命令组内 exit 会提前退出整个脚本，无法回显日志。 |
| 12 | P2 | run.sh 119、test-migrate.sh 73、test-v021.sh 82 | 静态审查。创建模拟程序后缺少执行权限，Linux 的 -x 检查可能失败。 |

## 修复后的独立审查

独立审查针对第一轮修复后的工作区，又发现四项发布前需要处理的问题。以下按 P1 跟踪，修复结果见 [验收记录](repair-plan.md)。

| 编号 | 文件 | 风险 |
| --- | --- | --- |
| 13 | migrate.sh | 旧清单会整份回写 DHCP 和原版拨号程序，可能抹掉迁移后的用户修改或设备升级。 |
| 14 | lib.sh、redial.sh | netifd 拆除接口时可能已报告离线、清空设备名，而旧 PPP 设备仍然存在。 |
| 15 | apply.sh、lib.sh | 仅切换 UCI 的 -t 目录仍可能读取默认暂存区。在检查和提交之间出现的修改可能被一起提交。原模拟器未覆盖该时序。 |
| 16 | etc/config/srun、90_srun | 纯脚本首次改用安装包时，包内预置的关闭值会阻止初始化脚本继承旧启用标记。 |

## 上游依据

OpenWrt 21.02.7 [发行包索引](https://downloads.openwrt.org/releases/21.02.7/packages/arm_cortex-a7_neon-vfpv4/base/) 对应 rpcd 8d26a1ba。[rpcd 的 UCI 会话处理](https://github.com/openwrt/rpcd/blob/8d26a1ba3a175016b342cc5e25d340c08ae20eed/uci.c) 和 [目录定义](https://github.com/openwrt/rpcd/blob/8d26a1ba3a175016b342cc5e25d340c08ae20eed/include/rpcd/uci.h) 区分 /var/run/rpcd/uci-会话ID 和 /tmp/.uci。[LuCI 表单](https://github.com/openwrt/luci/blob/openwrt-21.02/modules/luci-base/htdocs/luci-static/resources/form.js) 通过数据模型保存。[目标版本 ppp.sh](https://github.com/openwrt/openwrt/blob/v21.02.7/package/network/services/ppp/files/ppp.sh) 传递 ipparam 和 rp-pppoe.so。

交付说明中的初版通过数仅代表上述测试范围。后续修复与验收见 [修复计划](repair-plan.md)。
