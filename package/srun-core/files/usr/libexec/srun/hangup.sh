#!/bin/sh
# =============================================================================
# hangup.sh -- 断开指定的 WAN 接口（ifdown <wan_iface>）并确认旧会话消失
#
#   hangup.sh             # 常规断开
#   hangup.sh --wait 10   # 等待秒数（默认 6，上限 30）
#
# 语义（v0.2.1）：
#   * 已无活动会话 -> ok=true, ALREADY_DOWN（幂等）
#   * ifdown 执行失败 -> ok=false, IFDOWN_FAILED
#   * 等到接口 down 且无 IPv4 -> ok=true, DISCONNECTED
#   * 等待耗尽仍在线 -> ok=false, TIMEOUT（不能把“请求已发送”当 success）
# 仍保留 --wait；不重拨、不重启 WAN。
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","changed":[],"warnings":[],"code":"DEPENDENCY_MISSING","status":"error"}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

WAIT=6
while [ $# -gt 0 ]; do
	case "$1" in
		--wait) shift; WAIT=${1:-6} ;;
		-h|--help) printf 'usage: hangup.sh [--wait SECONDS]\n'; exit 0 ;;
		*)
			printf '{"ok":false,"message":%s,"changed":[],"warnings":[],"code":"CONFIG_INVALID","status":"error"}\n' "$(srun_json_str "unknown argument: $1")"
			exit 2
			;;
	esac
	shift
done
srun_is_num "$WAIT" || WAIT=6
[ "$WAIT" -gt 30 ] && WAIT=30

srun_lock_acquire
if [ $? -ne 0 ]; then
	srun_result 0 "另一个 srun 操作正在进行（互斥锁 $SRUN_LOCK_DIR）；请稍后重试" "" "" "" LOCK_BUSY error
	exit 1
fi
trap 'srun_lock_release' 0
trap 'srun_lock_release; exit 1' 1 2 15

srun_cfg_load

fail() {
	srun_err "hangup: $1"
	srun_result 0 "$1" "" "" "" "${2:-OPERATION_FAILED}" error
	exit 1
}

srun_target_ready || fail "$SRUN_DIAL_GATE_MSG" "$SRUN_DIAL_GATE_CODE"
srun_checked_snapshot || fail "无法确认目标 PPPoE 接口状态" WAN_UNCONFIRMED
if srun_wan_down; then
	srun_result 1 "当前没有活动会话（${SRUN_WAN_DEV:-无设备}）" "" "" '"already_down":true,"pending":false' ALREADY_DOWN success
	exit 0
fi

[ "$SRUN_WAN_PPPOE_SESSION" = 1 ] || fail "未确认目标 PPPoE 会话，未执行断开" WAN_UNCONFIRMED
_was_ip=$SRUN_WAN_IPV4
srun_log "hangup: 触发 ifdown $SRUN_CFG_WAN_IFACE"
_ifrc=0
if srun_have ifdown; then
	ifdown "$SRUN_CFG_WAN_IFACE" >/dev/null 2>&1; _ifrc=$?
	if [ "$_ifrc" != 0 ]; then
		fail "ifdown $SRUN_CFG_WAN_IFACE 执行失败（exit $_ifrc）：旧会话可能仍在线" IFDOWN_FAILED
	fi
elif srun_have ubus; then
	ubus call "network.interface.$SRUN_CFG_WAN_IFACE" down >/dev/null 2>&1; _ifrc=$?
	if [ "$_ifrc" != 0 ]; then
		fail "ubus network.interface.$SRUN_CFG_WAN_IFACE down 失败（exit $_ifrc）：旧会话可能仍在线" IFDOWN_FAILED
	fi
else
	fail "找不到 ifdown / ubus，无法断开" DEPENDENCY_MISSING
fi

_i=0
while [ "$_i" -lt "$WAIT" ]; do
	sleep 1
	_i=$((_i + 1))
	srun_checked_snapshot || fail "无法确认目标 PPPoE 接口状态" WAN_UNCONFIRMED
	if srun_wan_down; then
		srun_log "hangup: 已断开（${_i}s）"
		srun_result 1 "已断开（原 IPv4 ${_was_ip:-—}，${_i} 秒）" "" "" '"already_down":false,"pending":false' DISCONNECTED success
		exit 0
	fi
done

srun_log "hangup: 已发送断开请求，${WAIT}s 内会话仍在线"
srun_result 0 "断开超时：已发送 ifdown 请求，但 ${WAIT} 秒后会话仍在线（可能尚未收尾，不能确认已断开）" "" "" '"already_down":false,"pending":true' TIMEOUT error
exit 1
