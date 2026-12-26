#!/bin/sh
# =============================================================================
# uninstall.sh -- 卸载 srun-core 前安全恢复原版 pppd（由 prerm 调用）
#
#   uninstall.sh --restore-pppd
#
# 只有当前 /usr/sbin/pppd 确实是本项目 wrapper 时才恢复；并且先验证恢复来源
# /usr/sbin/pppd.real：非 wrapper、存在、可执行、--version 能运行。验证失败
# 返回非零且不覆盖，让 opkg 的 prerm 失败以阻止卸载时带走唯一可用的 pppd。
# 若 /usr/sbin/pppd 已经不是 wrapper（例如系统升级已换回新版原版），保持原样。
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s"}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

MODE=${1:-}
case "$MODE" in
	--restore-pppd) : ;;
	-h|--help) printf 'usage: uninstall.sh --restore-pppd\n'; exit 0 ;;
	*) printf '{"ok":false,"message":"usage: uninstall.sh --restore-pppd"}\n'; exit 2 ;;
esac

umask 077
srun_lock_acquire
if [ $? -ne 0 ]; then
	printf '{"ok":false,"message":%s}\n' "$(srun_json_str '另一个 srun 操作正在进行，未恢复 pppd；稍后重试卸载')"
	exit 1
fi
trap 'srun_lock_release' 0
trap 'srun_lock_release; exit 1' 1 2 15

cleanup_dns() {
	srun_sync_dns 0
	_rc=$?
	[ -z "$SRUN_DNS_WARNING" ] || srun_err "$SRUN_DNS_WARNING"
	[ "$_rc" = 0 ] || exit 1
}
srun_wrapper_state
if [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
	cleanup_dns
	printf '{"ok":true,"restored":false,"message":%s}\n' "$(srun_json_str "$SRUN_PPPD 不是本项目 wrapper（$SRUN_WRAPPER_HOW），保持原样")"
	exit 0
fi

if ! srun_pppd_probe "$SRUN_PPPD_REAL"; then
	srun_err "uninstall: 恢复来源不可用：$SRUN_PPPD_PROBE_MSG"
	printf '{"ok":false,"restored":false,"message":%s}\n' "$(srun_json_str "拒绝恢复：$SRUN_PPPD_REAL 不可用（$SRUN_PPPD_PROBE_MSG）；$SRUN_PPPD 保持不动，请人工检查 ppp 包")"
	exit 1
fi

cleanup_dns
if ! srun_atomic_copy "$SRUN_PPPD_REAL" "$SRUN_PPPD" 755; then
	printf '{"ok":false,"restored":false,"message":%s}\n' "$(srun_json_str "恢复 $SRUN_PPPD 失败（原子复制/校验）；请人工检查")"
	exit 1
fi

srun_wrapper_state
if [ "$SRUN_WRAPPER_INSTALLED" = 1 ]; then
	printf '{"ok":false,"restored":false,"message":%s}\n' "$(srun_json_str "恢复后 $SRUN_PPPD 仍被识别为 wrapper，恢复未成功")"
	exit 1
fi
if ! srun_pppd_probe "$SRUN_PPPD"; then
	printf '{"ok":false,"restored":true,"message":%s}\n' "$(srun_json_str "已恢复文件，但恢复后的 pppd 无法运行：$SRUN_PPPD_PROBE_MSG")"
	exit 1
fi

# 关闭运行期启用标记，避免旧 wrapper 残留逻辑（若存在）再接管。
rm -f "$SRUN_ENABLED_FILE" 2>/dev/null || {
	printf '{"ok":false,"restored":true,"message":%s}\n' "$(srun_json_str "pppd 已恢复，但删除 $SRUN_ENABLED_FILE 失败")"
	exit 1
}

printf '{"ok":true,"restored":true,"message":%s}\n' "$(srun_json_str "已安全恢复原版 pppd（已验证备份）；请重启或先重装 ppp 后确认拨号")"
exit 0
