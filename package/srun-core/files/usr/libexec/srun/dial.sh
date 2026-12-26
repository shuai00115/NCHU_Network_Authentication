#!/bin/sh
# =============================================================================
# dial.sh -- 触发拨号（ifup <wan_iface>）并短暂等待会话/IPv4 建立
#
#   dial.sh             # 常规拨号：共享闸门（enabled/wrapper/账号/接口/时间）
#   dial.sh --force     # 跳过 enabled/账号/时间等闸门（排障用；接口仍必须有效）
#   dial.sh --wait 10   # 等待秒数（默认 6；上限 30，避免长时间阻塞 rpc）
#
# 输出：{"ok":bool,"message":str,"changed":[],"warnings":[],"code":str,
#        "status":"success|accepted|error", ... }
#   - 已在线：ok=true, code=ALREADY_ONLINE, already=true
#   - ifup 命令失败：ok=false, code=IFUP_FAILED
#   - 已触发但 wait 内未建立：ok=true, accepted=true, pending=true,
#     code=WAIT_CONNECTION（不误报“拨号成功”）
#   - “成功”只表示接口/IPv4 就绪，认证状态仍由服务器决定，本版本不查询。
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","changed":[],"warnings":[],"code":"DEPENDENCY_MISSING","status":"error"}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

FORCE=0
WAIT=6
while [ $# -gt 0 ]; do
	case "$1" in
		--force) FORCE=1 ;;
		--wait) shift; WAIT=${1:-6} ;;
		-h|--help) printf 'usage: dial.sh [--force] [--wait SECONDS]\n'; exit 0 ;;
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
	srun_err "dial: $1"
	srun_result 0 "$1" "" "" "" "${2:-OPERATION_FAILED}" error
	exit 1
}

# ------------------------------------------------------------------ 1. 闸门
if [ "$FORCE" != 1 ]; then
	if ! srun_dial_prereq; then
		fail "$SRUN_DIAL_GATE_MSG" "$SRUN_DIAL_GATE_CODE"
	fi
else
	if ! srun_iface_check "$SRUN_CFG_WAN_IFACE"; then
		fail "$SRUN_IFACE_CHECK_MSG" "$SRUN_IFACE_CHECK_CODE"
	fi
fi

# ------------------------------------------------------------------ 2. 已在线？
srun_checked_snapshot || fail "无法确认目标 PPPoE 接口状态" WAN_UNCONFIRMED
if [ "$SRUN_WAN_IPV4_OK" = 1 ] && [ "$SRUN_WAN_PPPOE_SESSION" = 1 ]; then
	srun_result 1 "已在线（IPv4 $SRUN_WAN_IPV4；认证状态未确认），无需重复拨号" "" "" '"already":true,"pending":false' ALREADY_ONLINE success
	exit 0
fi

# ------------------------------------------------------------------ 3. 拨号
if ! srun_wan_down; then
	srun_result 1 "接口已有会话或正在连接，未重复拨号" "" "" '"pending":true' WAIT_CONNECTION accepted
	exit 0
fi
srun_log "dial: 触发 ifup $SRUN_CFG_WAN_IFACE"
_ifrc=0
if srun_have ifup; then
	ifup "$SRUN_CFG_WAN_IFACE" >/dev/null 2>&1; _ifrc=$?
	if [ "$_ifrc" != 0 ]; then
		fail "ifup $SRUN_CFG_WAN_IFACE 执行失败（exit $_ifrc）：未确认发起拨号" IFUP_FAILED
	fi
elif srun_have ubus; then
	ubus call "network.interface.$SRUN_CFG_WAN_IFACE" up >/dev/null 2>&1; _ifrc=$?
	if [ "$_ifrc" != 0 ]; then
		fail "ubus network.interface.$SRUN_CFG_WAN_IFACE up 失败（exit $_ifrc）：未确认发起拨号" IFUP_FAILED
	fi
else
	fail "找不到 ifup / ubus，无法触发拨号" DEPENDENCY_MISSING
fi

# ------------------------------------------------------------------ 4. 等待并确认
_i=0
while [ "$_i" -lt "$WAIT" ]; do
	sleep 1
	_i=$((_i + 1))
	srun_checked_snapshot || fail "无法确认目标 PPPoE 接口状态" WAN_UNCONFIRMED
	if [ "$SRUN_WAN_IPV4_OK" = 1 ] && [ "$SRUN_WAN_PPPOE_SESSION" = 1 ]; then
		srun_log "dial: 已取得 IPv4 $SRUN_WAN_IPV4（${_i}s），认证状态未确认"
		srun_result 1 "拨号成功：IPv4 $SRUN_WAN_IPV4（${_i} 秒）；认证状态未确认" "" "" '"already":false,"pending":false' OK success
		exit 0
	fi
done

srun_log "dial: 已触发，${WAIT}s 内未确认 PPPoE 会话与 IPv4"
srun_result 1 "已触发拨号，等待连接：${WAIT} 秒内尚未确认 PPPoE 会话与 IPv4；状态页会刷新，若一直不成功请看 logread | grep -E 'pppd|srun'" "" "" '"already":false,"pending":true,"accepted":true' WAIT_CONNECTION accepted
exit 0
