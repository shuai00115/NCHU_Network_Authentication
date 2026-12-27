#!/bin/sh
# =============================================================================
# 历史独立安装器 -- 已停用
#
# 旧版 Route A 安装器会创建 /etc/srun.offset=411 并假设 16 位 token，这是
# 2026-12-18 前的错误模型。现在安装/升级请使用 srun-core：
#   package/deploy.ps1 或 package/build-ipk.js / opkg
# 未确认迁移的旧现场由 srun-core 的 legacy_pending 保持原旧 wrapper 不变；
# 确认迁移执行 /usr/libexec/srun/migrate.sh --confirm。
# 本脚本不能安全地替用户决定 account/identity，故不再修改任何文件。
# =============================================================================
echo "archive/route-a/install.sh 已停用：请用 package/deploy.ps1 或 srun-core ipk 安装。" >&2
echo "已有旧现场：先安装新包，再运行 /usr/libexec/srun/migrate.sh --check 查看候选。" >&2
exit 1
