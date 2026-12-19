#!/bin/sh
# =============================================================================
# dial.sh -- 触发拨号（ifup wan）并短暂等待会话建立
#
#   dial.sh             # 常规拨号：所有前置闸门都会检查
#   dial.sh --force     # 跳过 require_time / enabled 的闸门（排障用）
#   dial.sh --wait 10   # 等待秒数（默认 6；不要设太大，rpcd 的 exec 不适合长阻塞）
#
# 前置检查（失败就什么都不做，直接返回原因）：
#   1) 已在线          -> 不重复拨号
#   2) enabled=0       -> wrapper 不会改写 Name，拨了也白拨
#   3) wrapper 未安装  -> 先点「一键自愈」
#   4) 原始账号/身份不可用 -> 先填账号和身份（旧 token/offset 现场仍走旧路径，不阻拦）
#   5) 时间不可信      -> 会 E2531，等对时或关掉 require_time
#
# 输出：{"ok":bool,"message":str,"changed":[],"warnings":[],"pending":bool?}
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","changed":[],"warnings":[]}\n' "$SRUN_LIB"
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
	srun_err "dial: $1"
	srun_result 0 "$1"
	exit 1
}

# ---------------------------------------------------------------- 1. 已在线？
srun_wan_snapshot "$SRUN_CFG_WAN_IFACE"
if [ "$SRUN_WAN_UP" = 1 ] && [ -n "$SRUN_WAN_IPV4" ]; then
	srun_result 1 "已在线（IPv4 $SRUN_WAN_IPV4），无需重复拨号" "" "" '"already":true'
	exit 0
fi

# ---------------------------------------------------------------- 2. 前置闸门
if [ "$FORCE" != 1 ]; then
	[ "$SRUN_CFG_ENABLED" = 1 ] ||
		fail "srun 已停用（enabled=0）：wrapper 不会改写 Name，拨号必然失败"

	srun_wrapper_state
	[ "$SRUN_WRAPPER_INSTALLED" = 1 ] ||
		fail "pppd wrapper 未安装（$SRUN_WRAPPER_HOW）：先点「一键自愈」"

	if [ "$SRUN_CFG_MODE" = account ]; then
		[ "$SRUN_WRAPPER_HOW" = legacy-marker ] && fail "pppd 仍是旧 token 模型的 wrapper：先执行一键自愈以切换到账号编码器"
		srun_auth_describe || fail "原始账号/身份配置不可用：$SRUN_AUTH_REASON"
	elif [ "$SRUN_CFG_MODE" = legacy ]; then
		# 未迁移的旧现场：这里的 Name 由已安装的旧 wrapper 生成，新代码不复制旧公式。
		[ -f "$SRUN_TOKEN_FILE_LEGACY" ] || fail "旧 token 文件缺失，无法以旧配置拨号；请先确认迁移或配置账号"
	else
		fail "原始账号尚未配置：请到「配置」页填写账号和身份，或确认迁移旧配置"
	fi

	if [ "$SRUN_CFG_REQUIRE_TIME" = 1 ] && ! srun_time_ok; then
		fail "系统时间未通过完整日期/epoch 可信范围（year=$(srun_year)）：require_time=1 已拦截拨号（会 E2531），先等 NTP 或在配置页关闭该开关"
	fi
fi

# ---------------------------------------------------------------- 3. 拨号
srun_log "dial: 触发 ifup $SRUN_CFG_WAN_IFACE"
if srun_have ifup; then
	ifup "$SRUN_CFG_WAN_IFACE" >/dev/null 2>&1
elif srun_have ubus; then
	ubus call "network.interface.$SRUN_CFG_WAN_IFACE" up >/dev/null 2>&1
else
	fail "找不到 ifup / ubus，无法触发拨号"
fi

# ---------------------------------------------------------------- 4. 短暂等待
_i=0
while [ "$_i" -lt "$WAIT" ]; do
	sleep 1
	_i=$((_i + 1))
	srun_wan_snapshot "$SRUN_CFG_WAN_IFACE"
	if [ "$SRUN_WAN_UP" = 1 ] && [ -n "$SRUN_WAN_IPV4" ]; then
		srun_log "dial: 成功，IPv4 $SRUN_WAN_IPV4（${_i}s）"
		srun_result 1 "拨号成功：IPv4 $SRUN_WAN_IPV4（${_i} 秒）" "" "" '"already":false'
		exit 0
	fi
done

srun_log "dial: 已触发，${WAIT}s 内未建立会话"
srun_result 1 "已触发拨号，但 ${WAIT} 秒内会话未建立；状态页会自动刷新，若一直不成功请看 logread | grep -E 'pppd|srun'" "" "" '"pending":true'
exit 0
