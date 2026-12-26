#!/bin/sh
# =============================================================================
# redial.sh -- 统一重拨（确认旧会话断开 -> 触发新连接 -> 确认新会话）
#
#   redial.sh                 # 完整流程（默认每阶段 5 秒，最多 30 秒）
#   redial.sh --wait 4        # 每阶段等待秒数（0..15）
#   redial.sh --phase down    # 只做“校验 + 断开 + 确认旧会话消失”（前端中间态）
#   redial.sh --phase up      # 只在旧会话确实不存在时发起连接，并等待确认
#
# 阶段化调用仍使用同一份后端逻辑与同一把互斥锁；前端先显示“正在断开”，
# 成功后再显示“正在连接”。如果旧会话没有消失，down 会失败且不会触发 up。
# 如果 down/up 之间又有其它操作建立了会话，up 返回 OLD_SESSION_PRESENT 而
# 不会把别人的会话误当成本次重拨成功，也不会再次 ifup。
#
# 失败均返回 ok=false 与明确 code：TIMEOUT / IFDOWN_FAILED / IFUP_FAILED /
# OLD_SESSION_PRESENT / WAIT_CONNECTION_TIMEOUT 等。成功只说明网络层
# PPPoE/IPv4 已就绪，不表示已向认证服务器确认在线。
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","changed":[],"warnings":[],"code":"DEPENDENCY_MISSING","status":"error"}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

PHASE=all
WAIT=5
while [ $# -gt 0 ]; do
	case "$1" in
		--wait) shift; WAIT=${1:-5} ;;
		--phase) shift; PHASE=${1:-all} ;;
		--phase=*) PHASE=${1#--phase=} ;;
		-h|--help) printf 'usage: redial.sh [--wait SECONDS] [--phase all|down|up]\n'; exit 0 ;;
		*)
			printf '{"ok":false,"message":%s,"changed":[],"warnings":[],"code":"CONFIG_INVALID","status":"error"}\n' "$(srun_json_str "unknown argument: $1")"
			exit 2
			;;
	esac
	shift
done
case "$PHASE" in all|down|up) : ;; *) printf '{"ok":false,"message":"--phase must be all|down|up","changed":[],"warnings":[],"code":"CONFIG_INVALID","status":"error"}\n'; exit 2 ;; esac
srun_is_num "$WAIT" || WAIT=5
[ "$WAIT" -gt 15 ] && WAIT=15

srun_lock_acquire
if [ $? -ne 0 ]; then
	srun_result 0 "另一个 srun 操作正在进行（互斥锁 $SRUN_LOCK_DIR）；请稍后重试" "" "" '"phase":"'"$PHASE"'"' LOCK_BUSY error
	exit 1
fi
trap 'srun_lock_release' 0
trap 'srun_lock_release; exit 1' 1 2 15

srun_cfg_load

emit() { # emit <ok:0|1> <code> <status> <message> <extra-json-pairs>
	local _ok _code _st _msg _extra _x
	_ok=$1; _code=$2; _st=$3; _msg=$4; _extra=${5:-}
	_x="\"phase\":$(srun_json_str "$PHASE")"
	[ -n "$_extra" ] && _x="$_x,$_extra"
	srun_result "$_ok" "$_msg" "" "" "$_x" "$_code" "$_st"
}

fail() { # fail <code> <message> [extra]
	srun_err "redial: $2"
	emit 0 "$1" error "$2" "${3:-}"
	exit 1
}

# 具备重新拨号条件才允许断开；验证失败时不能先断掉现有可用连接。
if ! srun_dial_prereq || ! srun_redial_ready; then
	fail "$SRUN_DIAL_GATE_CODE" "$SRUN_DIAL_GATE_MSG"
fi

# ---------------------------------------------------------------- down
do_down() {
	srun_checked_snapshot || fail WAN_UNCONFIRMED "无法确认目标 PPPoE 接口状态"
	if srun_wan_down; then
		srun_log "redial: 当前没有旧会话，直接连接"
		return 0
	fi
	[ "$SRUN_WAN_PPPOE_SESSION" = 1 ] || fail WAN_UNCONFIRMED "未确认目标 PPPoE 会话，未执行断开"
	srun_log "redial: 正在断开旧会话 $SRUN_CFG_WAN_IFACE"
	_ifrc=0
	if srun_have ifdown; then
		ifdown "$SRUN_CFG_WAN_IFACE" >/dev/null 2>&1; _ifrc=$?
		[ "$_ifrc" = 0 ] || fail IFDOWN_FAILED "断开失败：ifdown $SRUN_CFG_WAN_IFACE 退出码 $_ifrc（旧会话可能仍在线）" '"old_session_down":false'
	elif srun_have ubus; then
		ubus call "network.interface.$SRUN_CFG_WAN_IFACE" down >/dev/null 2>&1; _ifrc=$?
		[ "$_ifrc" = 0 ] || fail IFDOWN_FAILED "断开失败：ubus ... down 退出码 $_ifrc（旧会话可能仍在线）" '"old_session_down":false'
	else
		fail DEPENDENCY_MISSING "找不到 ifdown / ubus，无法断开旧会话" '"old_session_down":false'
	fi

	_i=0
	while [ "$_i" -lt "$WAIT" ]; do
		sleep 1
		_i=$((_i + 1))
		srun_checked_snapshot || fail WAN_UNCONFIRMED "无法确认目标 PPPoE 接口状态"
		if srun_wan_down; then
			srun_log "redial: 旧会话已确认断开（${_i}s）"
			REDIAL_DOWN_WAITED=$_i
			return 0
		fi
	done
	fail TIMEOUT "断开超时：${WAIT} 秒内旧会话仍未消失，不能继续拨号" '"old_session_down":false,"timeout_phase":"down"'
}

# ---------------------------------------------------------------- up
do_up() {
	# 这里必须再次确认没有旧会话；已在线的连接不能当作本次重拨的新结果。
	srun_checked_snapshot || fail WAN_UNCONFIRMED "无法确认目标 PPPoE 接口状态"
	if ! srun_wan_down; then
		fail OLD_SESSION_PRESENT "已有会话在线，未确认它属于本次新连接；为避免抢占 PPP unit，本次未再次 ifup" '"old_session_down":false'
	fi
	srun_log "redial: 正在连接新会话（$SRUN_CFG_WAN_IFACE）"
	_ifrc=0
	if srun_have ifup; then
		ifup "$SRUN_CFG_WAN_IFACE" >/dev/null 2>&1; _ifrc=$?
		[ "$_ifrc" = 0 ] || fail IFUP_FAILED "拨号失败：ifup $SRUN_CFG_WAN_IFACE 退出码 $_ifrc" '"pending":false'
	elif srun_have ubus; then
		ubus call "network.interface.$SRUN_CFG_WAN_IFACE" up >/dev/null 2>&1; _ifrc=$?
		[ "$_ifrc" = 0 ] || fail IFUP_FAILED "拨号失败：ubus ... up 退出码 $_ifrc" '"pending":false'
	else
		fail DEPENDENCY_MISSING "找不到 ifup / ubus，无法发起新连接" '"pending":false'
	fi

	_i=0
	while [ "$_i" -lt "$WAIT" ]; do
		sleep 1
		_i=$((_i + 1))
		srun_checked_snapshot || fail WAN_UNCONFIRMED "无法确认目标 PPPoE 接口状态"
		if [ "$SRUN_WAN_IPV4_OK" = 1 ] && [ "$SRUN_WAN_PPPOE_SESSION" = 1 ]; then
			srun_log "redial: 新连接已确认 IPv4 $SRUN_WAN_IPV4（${_i}s），认证状态未确认"
			REDIAL_UP_WAITED=$_i
			return 0
		fi
	done
	fail TIMEOUT "等待连接超时：已执行 ifup，但 ${WAIT} 秒内未确认新的 PPPoE 会话与 IPv4" '"pending":true,"timeout_phase":"up"'
}

DO_DOWN=0
DO_UP=0
case "$PHASE" in
	all) DO_DOWN=1; DO_UP=1 ;;
	down) DO_DOWN=1 ;;
	up) DO_UP=1 ;;
esac

# 只有 down 阶段：成功时返回明确的下阶段提示。
if [ "$PHASE" = down ]; then
	srun_checked_snapshot || fail WAN_UNCONFIRMED "无法确认目标 PPPoE 接口状态"
	if srun_wan_down; then
		emit 1 ALREADY_DOWN success "当前没有旧会话，无需断开，可以连接" '"old_session_down":true,"already_down":true'
		exit 0
	fi
	REDIAL_DOWN_WAITED=0
	do_down
	emit 1 DISCONNECTED success "旧会话已断开（等待 ${REDIAL_DOWN_WAITED:-0} 秒确认），可以连接新会话" '"old_session_down":true,"waited_s":'"${REDIAL_DOWN_WAITED:-0}"
	exit 0
fi

if [ "$DO_DOWN" = 1 ]; then
	do_down
fi

if [ "$PHASE" = all ]; then
	# 完整流程：先确认 down 的结果再连接；do_up 自己仍会再次验证。
	REDIAL_UP_WAITED=0
	do_up
	emit 1 REDIAL_SUCCESS success "重拨成功：旧会话已确认断开，新连接已取得 IPv4 $SRUN_WAN_IPV4；认证状态未确认" '"old_session_down":true,"pending":false'
else
	REDIAL_UP_WAITED=0
	do_up
	emit 1 CONNECTED success "新连接已取得 IPv4 $SRUN_WAN_IPV4（等待 ${REDIAL_UP_WAITED:-0} 秒确认）；认证状态未确认" '"old_session_down":true,"pending":false'
fi
exit 0
