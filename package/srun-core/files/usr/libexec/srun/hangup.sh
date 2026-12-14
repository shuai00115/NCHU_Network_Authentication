#!/bin/sh
# =============================================================================
# hangup.sh -- 断开 WAN（ifdown wan）并短暂等待会话消失
#
#   hangup.sh             # 常规断开
#   hangup.sh --wait 10   # 等待秒数（默认 6）
#
# 说明：network.wan.auto=0 时只有本项目的 init 脚本会在开机时拉起 WAN，
#       所以 ifdown 之后不会自动重拨（keepalive 是 pppd 内部链路重试，不受影响）。
#
# 输出：{"ok":bool,"message":str,"changed":[],"warnings":[],"pending":bool?}
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","changed":[],"warnings":[]}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

WAIT=6
while [ $# -gt 0 ]; do
	case "$1" in
		--wait) shift; WAIT=${1:-6} ;;
		-h|--help) printf 'usage: hangup.sh [--wait SECONDS]\n'; exit 0 ;;
		*)
			printf '{"ok":false,"message":%s,"changed":[],"warnings":[]}\n' "$(srun_json_str "unknown argument: $1")"
			exit 2
			;;
	esac
	shift
done
srun_is_num "$WAIT" || WAIT=6
[ "$WAIT" -gt 30 ] && WAIT=30

srun_cfg_load

fail() {
	srun_err "hangup: $1"
	srun_result 0 "$1"
	exit 1
}

srun_wan_snapshot "$SRUN_CFG_WAN_IFACE"
if [ "$SRUN_WAN_UP" != 1 ] && [ -z "$SRUN_WAN_IPV4" ]; then
	srun_result 1 "当前没有活动会话（${SRUN_WAN_DEV:-无设备}）" "" "" '"already_down":true'
	exit 0
fi

_was_ip="$SRUN_WAN_IPV4"
srun_log "hangup: 触发 ifdown $SRUN_CFG_WAN_IFACE"
if srun_have ifdown; then
	ifdown "$SRUN_CFG_WAN_IFACE" >/dev/null 2>&1
elif srun_have ubus; then
	ubus call "network.interface.$SRUN_CFG_WAN_IFACE" down >/dev/null 2>&1
else
	fail "找不到 ifdown / ubus，无法断开"
fi

_i=0
while [ "$_i" -lt "$WAIT" ]; do
	sleep 1
	_i=$((_i + 1))
	srun_wan_snapshot "$SRUN_CFG_WAN_IFACE"
	if [ "$SRUN_WAN_UP" != 1 ] && [ -z "$SRUN_WAN_IPV4" ]; then
		srun_log "hangup: 已断开（${_i}s）"
		srun_result 1 "已断开（原 IPv4 ${_was_ip}，${_i} 秒）" "" "" '"already_down":false'
		exit 0
	fi
done

srun_log "hangup: 已发送断开请求，${WAIT}s 内仍在线"
srun_result 1 "已发送断开请求，但 ${WAIT} 秒内会话仍在线（可能正在收尾）" "" "" '"pending":true'
exit 0
