#!/bin/sh
# =============================================================================
# status.sh -- srun 状态采集（LuCI 后端唯一的状态来源）
#
# 用法：
#   status.sh                 # 输出 JSON（默认；含中继 AAAA 解析）
#   status.sh --fast          # 跳过网络探测（页面轮询用，快）
#   status.sh --text          # 人类可读摘要（SSH 直接验证用，没有 LuCI 也能排查）
#   status.sh --fast --text
#
# 约定（docs/09-windows-client-analysis-and-refactor.md §6）：
#   - stdout 只有一个 JSON 对象（--text 时是纯文本）；诊断信息只写 stderr
#   - 退出码：0 = 采集完成（即使 state=broken 也返回 0，问题放 warnings）
#             1 = 运行环境缺失（lib.sh 不存在）；2 = 参数错误
#   - 永不输出完整账号 / encoded / password / 完整 CHAP Name
#   - 长度由 codec 动态推导：4 + len(counter) + 2 + 2*len(local) + 1 + len(realm)
#
# 状态机 state（UI 状态灯的唯一依据）：
#   connected     已认证：WAN 已拿到 IPv4
#   dialing       拨号中：ifstatus pending，或 60 秒内刚尝试过而会话还没建立
#   unauth        未认证：就绪，等待拨号
#   time_wait     等待对时：系统时间不可信，require_time 拦截拨号
#   unconfigured  未配置：原始账号/身份缺失或非法（legacy_pending 不落入此状态）
#   disabled      已停用
#   broken        异常：wrapper 缺失/被覆盖，pppd 不会改写 Name
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '[srun] status.sh: missing %s\n' "$SRUN_LIB" >&2
	exit 1
fi
. "$SRUN_LIB"

FAST=0
TEXT=0
for _arg in "$@"; do
	case "$_arg" in
		--fast) FAST=1 ;;
		--text) TEXT=1 ;;
		-h|--help)
			printf '%s\n' "usage: status.sh [--fast] [--text]"
			exit 0
			;;
		*)
			printf 'status.sh: unknown argument: %s\n' "$_arg" >&2
			exit 2
			;;
	esac
done

NL='
'
W_TXT=""
W_JSON=""
R_JSON=""
R_TXT=""
L_TXT=""
P_TXT=""
LG_JSON=""
PL_JSON=""

add_warn() {
	W_TXT="$W_TXT$NL$1"
	W_JSON="$W_JSON${W_JSON:+,}$(srun_json_str "$1")"
}
add_relay_json() { R_JSON="$R_JSON${R_JSON:+,}$1"; }
add_relay_txt()  { R_TXT="$R_TXT$NL$1"; }
# 日志一律先 srun_redact 再上屏 / 进 JSON（安全要求 5）
add_log_json() {
	_r=$(srun_redact "$1")
	LG_JSON="$LG_JSON${LG_JSON:+,}$(srun_json_str "$_r")"
	L_TXT="$L_TXT$NL$_r"
}
add_plog_json() {
	_r=$(srun_redact "$1")
	PL_JSON="$PL_JSON${PL_JSON:+,}$(srun_json_str "$_r")"
	P_TXT="$P_TXT$NL$_r"
}

# ============================ 1. 元信息 / 配置 ===============================
srun_cfg_load

srun_time_sample
NOW_TS=$(srun_now_ts)
EPOCH=$(srun_epoch)
NOW_SOD=$(srun_sod)
PROC_UPTIME=$(cut -d. -f1 /proc/uptime 2>/dev/null)

# ============================ 2. wrapper =====================================
srun_wrapper_state
WRAPPER_INSTALLED=$SRUN_WRAPPER_INSTALLED
WRAPPER_HOW=$SRUN_WRAPPER_HOW
WRAPPER_SRC=$(srun_wrapper_src)
WRAPPER_SRC_EXISTS=0
[ -n "$WRAPPER_SRC" ] && WRAPPER_SRC_EXISTS=1
REAL_EXISTS=0
[ -e "$SRUN_PPPD_REAL" ] && REAL_EXISTS=1
MANUAL_FLAG=0
[ -f "$SRUN_MANUAL_FILE" ] && MANUAL_FLAG=1
ENABLED_FILE=0
[ -f "$SRUN_ENABLED_FILE" ] && ENABLED_FILE=1
PLUGIN_VER=$(srun_pppd_plugin_ver)

# ============================ 3. 时间 =======================================
srun_time_sample
TIME_OK=0
srun_time_ok_current && TIME_OK=1
YEAR=$(srun_year)
NOW_DATE=${SRUN_CODEC_NOW_DATE:-}
NTP_RUNNING=0
pgrep -f ntpd >/dev/null 2>&1 && NTP_RUNNING=1
SKEW_HINT=""

# ============================ 4. 认证（account）=============================
ACCOUNT_CONFIGURED=0
[ "$SRUN_CFG_MODE" = account ] && ACCOUNT_CONFIGURED=1
ACCOUNT_LEN=${#SRUN_CFG_ACCOUNT}
AUTH_OK=0
AUTH_REASON=""
COUNTER=""
COUNTER_LEN=""
ENCODED_LEN=""
NAME_LEN=""
EXPECTED_LEN=""
NAME_LEN_OK=0
if srun_auth_describe; then
	AUTH_OK=1
	COUNTER=$SRUN_AUTH_COUNTER
	COUNTER_LEN=$SRUN_AUTH_COUNTER_LEN
	ENCODED_LEN=$SRUN_AUTH_ENCODED_LEN
	NAME_LEN=$SRUN_AUTH_NAME_LEN
	EXPECTED_LEN=$SRUN_AUTH_EXPECTED_LEN
	[ "$NAME_LEN" = "$EXPECTED_LEN" ] && NAME_LEN_OK=1
else
	AUTH_REASON=$SRUN_AUTH_REASON
	if [ "$SRUN_CFG_MODE" = legacy ]; then
		AUTH_REASON="旧 token/offset 现场待确认迁移；当前仍由旧 wrapper 工作"
	elif [ "$SRUN_CFG_MODE" = unconfigured ]; then
		AUTH_REASON="原始账号尚未配置"
	fi
fi

LAST_ATTEMPT=""
LAST_COUNTER=""
LAST_NAME_LEN=""
LAST_SOD=""
LAST_HAS_IDENTITY=0
COUNTER_DELTA=""
DIAL_AGE=""

# /tmp/srun-pppd.log 每行：
#   2026-12-06 14:55:01 CST counter=1013 name_len=42 counter_len=4 identity=student realm=stu.nchu.edu.cn
# 只含派生元数据，不含 Name 本身。
if [ -r "$SRUN_CFG_LOG_FILE" ]; then
	_last_line=$(tail -n 1 "$SRUN_CFG_LOG_FILE" 2>/dev/null)
	if [ -n "$_last_line" ]; then
		LAST_ATTEMPT=$(printf '%s' "$_last_line" | awk '{print $1" "$2}')
		LAST_COUNTER=$(printf '%s' "$_last_line" | tr ' ' '\n' | sed -n 's/^counter=//p' | head -n 1)
		LAST_NAME_LEN=$(printf '%s' "$_last_line" | tr ' ' '\n' | sed -n 's/^name_len=//p' | head -n 1)
		case "$_last_line" in *' identity='*) LAST_HAS_IDENTITY=1 ;; esac
	fi
fi

if [ -n "$LAST_ATTEMPT" ] && [ -n "$LAST_COUNTER" ]; then
	LAST_HMS=${LAST_ATTEMPT#* }
	LAST_SOD=$(srun_sod_from_hms "$LAST_HMS")
	if [ "${LAST_ATTEMPT%% *}" = "$NOW_DATE" ] && srun_is_num "$LAST_SOD"; then
		DIAL_AGE=$(( NOW_SOD - LAST_SOD ))
		[ "$DIAL_AGE" -lt 0 ] && DIAL_AGE=$(( DIAL_AGE + 86400 ))
	fi
	# 只有新模型的日志才包含 identity=；旧日志不拿来与当前账号重算比较。
	if [ "$SRUN_CFG_MODE" = account ] && [ "$LAST_HAS_IDENTITY" = 1 ] && srun_is_num "$LAST_SOD"; then
		_lh=${LAST_HMS%%:*}; _lr=${LAST_HMS#*:}; _lm=${_lr%%:*}; _ls=${_lr#*:}
		_ldesc=$(srun_codec_describe "$SRUN_CFG_ACCOUNT" "$SRUN_CFG_REALM" "$_lh" "$_lm" "$_ls" 2>/dev/null) || _ldesc=""
		if [ -n "$_ldesc" ]; then
			set -- $_ldesc
			_exp=$2; _exp_len=$5
			if [ -n "$LAST_NAME_LEN" ] && [ "$_exp_len" != "$LAST_NAME_LEN" ]; then
				SKEW_HINT="上次拨号 name_len=$LAST_NAME_LEN，按当前账号/身份重算应为 $_exp_len：换过账号/身份或日志来自旧配置"
				add_warn "$SKEW_HINT"
			else
				case "$LAST_COUNTER" in
					*[!0-9a-f]*| '') : ;;
					*)
						COUNTER_DELTA=$(( 0x$LAST_COUNTER - 0x$_exp ))
						if [ "$COUNTER_DELTA" -ge 3 ] || [ "$COUNTER_DELTA" -le -3 ]; then
							if [ "$COUNTER_DELTA" -gt 120 ] || [ "$COUNTER_DELTA" -lt -120 ]; then
								SKEW_HINT="上次拨号 counter=$LAST_COUNTER，按当前账号/身份应为 $_exp（偏差 ${COUNTER_DELTA}s）：改过配置或拨号后系统时间被校正过"
								add_warn "$SKEW_HINT"
							else
								SKEW_HINT="上次拨号 counter=$LAST_COUNTER，应为 $_exp（偏差 ${COUNTER_DELTA}s，<2 分钟）"
							fi
						fi
						;;
				esac
			fi
		fi
	fi
fi

# ============================ 5. WAN ========================================
WAN_IFACE=$SRUN_CFG_WAN_IFACE
L3_JSON=$(ifstatus "$WAN_IFACE" 2>/dev/null)
WAN_UP_RAW=$(printf '%s' "$L3_JSON" | srun_json_scalar up)
WAN_PENDING=$(printf '%s' "$L3_JSON" | srun_json_scalar pending)
WAN_L3DEV=$(printf '%s' "$L3_JSON" | srun_json_scalar l3_device)
WAN_UPTIME=$(printf '%s' "$L3_JSON" | srun_json_scalar uptime)
WAN_DNS=$(printf '%s' "$L3_JSON" | srun_json_scalar dns-server)

WAN_IPV4=""
WAN_PEER=""
if [ -n "$WAN_L3DEV" ]; then
	_inet=$(srun_ip_addrs4 "$WAN_L3DEV" | awk '/inet /{print; exit}')
	if [ -n "$_inet" ]; then
		WAN_IPV4=$(printf '%s' "$_inet" | awk '{print $2}' | cut -d/ -f1)
		WAN_PEER=$(printf '%s' "$_inet" | awk '{for (i=1;i<=NF;i++) if ($i=="peer") print $(i+1)}' | cut -d/ -f1)
	fi
fi
if [ -z "$WAN_DNS" ]; then
	WAN_DNS=$(awk '/^nameserver/ {print $2}' /tmp/resolv.conf.d/resolv.conf.auto 2>/dev/null | grep -v '^127\.' | head -n 1)
fi
WAN_UP=0
[ "$WAN_UP_RAW" = "true" ] && WAN_UP=1
[ -n "$WAN_IPV4" ] && WAN_UP=1
WAN_UPTIME_H=""
if srun_is_num "$WAN_UPTIME"; then
	WAN_UPTIME_H=$(printf '%02d:%02d:%02d' \
		$(( WAN_UPTIME / 3600 )) $(( (WAN_UPTIME % 3600) / 60 )) $(( WAN_UPTIME % 60 )))
fi

# ============================ 6. IPv6 =======================================
WAN_GUA=""
if [ -n "$WAN_L3DEV" ]; then
	WAN_GUA=$(srun_ip_addrs6 "$WAN_L3DEV" | grep ' scope global' | awk '{print $2}' | cut -d/ -f1 | head -n 1)
fi
LAN_RA=$(srun_dhcp_lan_get ra)
[ -n "$LAN_RA" ] || LAN_RA="unset"
LAN_DHCPV6=$(srun_dhcp_lan_get dhcpv6)
[ -n "$LAN_DHCPV6" ] || LAN_DHCPV6="unset"
V6_FORWARDING=$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null)
NAT66=unsupported
NAT66_DETAIL="固件无 ip6table_nat.ko：IPv4->IPv6 只能走 socat 中继，不要在这里开 NAT66"
if grep -qw nat /proc/net/ip6_tables_names 2>/dev/null; then
	_nat_rules=$(ip6tables-save -t nat 2>/dev/null | grep -c '^-A ')
	if [ "${_nat_rules:-0}" -gt 0 ] 2>/dev/null; then
		NAT66=active
		NAT66_DETAIL="${_nat_rules} 条 NAT66 规则"
	else
		NAT66=idle
		NAT66_DETAIL="nat 表已注册但没有任何规则"
	fi
fi

# ============================ 7. 兼容项（rebind / 中继）=====================
REBIND_DOMAIN=$(srun_dhcp_get rebind_domain)
REBIND_PROT=$(srun_dhcp_get rebind_protection)
[ -n "$REBIND_PROT" ] || REBIND_PROT=1
REBIND_LOCAL=$(srun_dhcp_get rebind_localhost)
[ -n "$REBIND_LOCAL" ] || REBIND_LOCAL=0
REBIND_OK=0
for _t in $REBIND_DOMAIN; do
	case "$SRUN_CFG_REALM" in
		"$_t"|*".$_t") REBIND_OK=1 ;;
	esac
done
if [ "$REBIND_PROT" = 1 ] && [ "$REBIND_OK" != 1 ]; then
	add_warn "dnsmasq rebind_protection=1 但 $SRUN_CFG_REALM 不在 rebind_domain（${REBIND_DOMAIN:-空}）里：校内域名会被 DNS 重绑定保护拦掉"
fi

RELAY_ENABLED=$(srun_bool01 "$(srun_compat_get relay_enabled 1)")
RELAY_BASE_IP=$(srun_compat_get relay_base_ip "")
RELAY_IFACE=$(srun_compat_get relay_iface br-lan)
RELAY_PORTS=$(srun_compat_get relay_ports "80 443")
RELAY_RESOLVER=$(srun_compat_get relay_resolver 10.1.1.1)
RELAY_DOMAINS=$(srun_uci_list compat relay_domain)
DNSMASQ_ADDR=$(srun_dhcp_get address)

NETSTAT_LT=""
if srun_have netstat; then
	NETSTAT_LT=$(netstat -ltn 2>/dev/null)
fi
RELAY_IPADDRS=""
if [ -n "$RELAY_IFACE" ]; then
	RELAY_IPADDRS=$(srun_ip_addrs4 "$RELAY_IFACE")
fi

if [ "$RELAY_ENABLED" = 1 ] && ! srun_have socat; then
	add_warn "relay_enabled=1 但 socat 未安装（opkg install socat）"
fi

_ri=0
while IFS= read -r _rd; do
	[ -n "$_rd" ] || continue
	_ri=$(( _ri + 1 ))
	_rip=""
	for _e in $DNSMASQ_ADDR; do
		_e2=${_e#/}
		if [ "${_e2%%/*}" = "$_rd" ]; then
			_rip=${_e2#*/}
			break
		fi
	done
	_ripx=""
	[ -n "$RELAY_BASE_IP" ] && _ripx=$(srun_ip_add "$RELAY_BASE_IP" $(( _ri - 1 )))
	_ip_present=0
	if [ -n "$_rip" ]; then
		printf '%s\n' "$RELAY_IPADDRS" | grep -q " $_rip/" && _ip_present=1
	fi
	_listen=0
	_ports_total=0
	if [ -n "$_rip" ]; then
		for _p in $RELAY_PORTS; do
			_ports_total=$(( _ports_total + 1 ))
			_hit=$(printf '%s\n' "$NETSTAT_LT" | awk -v a="$_rip:$_p" '$4 == a {print "y"; exit}')
			[ -n "$_hit" ] && _listen=$(( _listen + 1 ))
		done
	fi
	_target=""
	if [ "$FAST" -eq 0 ] && [ "$RELAY_ENABLED" = 1 ] && [ -n "$_rd" ]; then
		_target=$(srun_resolve6 "$_rd" "$RELAY_RESOLVER")
	fi

	if [ "$RELAY_ENABLED" = 1 ]; then
		if [ -z "$_rip" ]; then
			add_warn "中继未应用：dnsmasq 没有 /$_rd/ 的 address 覆盖（应指向 ${_ripx:-<未配置 relay_base_ip>}）"
		elif [ "$_ip_present" != 1 ]; then
			add_warn "中继 IP $_rip 未配置在 $RELAY_IFACE 上：$_rd 会解析到不可达地址"
		elif [ "$_listen" -lt "$_ports_total" ]; then
			add_warn "中继未监听：$_rd -> $_rip 只有 $_listen/$_ports_total 个端口在 LISTEN（socat 未运行？）"
		elif [ "$FAST" -eq 0 ] && [ -z "$_target" ]; then
			add_warn "中继目标解析失败：$RELAY_RESOLVER 没给 $_rd 返回 AAAA"
		fi
	fi

	add_relay_json "$(printf '{"domain":%s,"ip":%s,"expected_ip":%s,"ip_present":%s,"listening":%s,"listeners":%s,"ports":%s,"target":%s}' \
		"$(srun_json_str "$_rd")" \
		"$(srun_json_str "$_rip")" \
		"$(srun_json_str "$_ripx")" \
		"$(srun_json_bool "$_ip_present")" \
		"$(srun_json_bool "$([ "$_listen" -gt 0 ] && echo 1 || echo 0)")" \
		"$(srun_json_num "$_listen")" \
		"$(srun_json_num "$_ports_total")" \
		"$(srun_json_str "$_target")")"
	add_relay_txt "  $_rd -> ${_rip:-(未应用)} 监听 $_listen/$_ports_total  目标 ${_target:-未解析}"
done <<EOF
$RELAY_DOMAINS
EOF

# ============================ 8. 日志（脱敏）================================
if srun_have logread; then
	while IFS= read -r _l; do
		[ -n "$_l" ] && add_log_json "$_l"
	done <<EOF
$(logread 2>/dev/null | grep -i srun | tail -n 5)
EOF
fi
if [ -r "$SRUN_CFG_LOG_FILE" ]; then
	while IFS= read -r _l; do
		[ -n "$_l" ] && add_plog_json "$_l"
	done <<EOF
$(tail -n 3 "$SRUN_CFG_LOG_FILE" 2>/dev/null)
EOF
fi

# ============================ 9. 静态校验 ===================================
while IFS= read -r _w; do
	[ -n "$_w" ] || continue
	add_warn "$_w"
done <<EOF
$(srun_validate)
EOF

APPLY_JSON=""
APPLY_NEEDED=0
while IFS= read -r _w; do
	[ -n "$_w" ] || continue
	APPLY_NEEDED=1
	APPLY_JSON="$APPLY_JSON${APPLY_JSON:+,}$(srun_json_str "$_w")"
done <<EOF
$(srun_apply_reasons)
EOF

# ============================ 10. 状态机 ====================================
STATE=unauth
STATE_TEXT="未认证"
STATE_REASON=""
if [ "$WRAPPER_INSTALLED" != 1 ]; then
	STATE=broken
	STATE_TEXT="异常：pppd 不是本项目 wrapper"
	STATE_REASON="${WRAPPER_HOW}（/usr/sbin/pppd）"
elif [ "$SRUN_CFG_ENABLED" != 1 ]; then
	STATE=disabled
	STATE_TEXT="已停用"
	STATE_REASON="UCI enabled=0"
elif [ "$SRUN_CFG_MODE" != legacy ] && { [ "$SRUN_CFG_MODE" != account ] || [ "$AUTH_OK" != 1 ]; }; then
	STATE=unconfigured
	STATE_TEXT="未配置：原始账号/身份不可用"
	STATE_REASON="$AUTH_REASON"
elif [ "$WAN_UP" = 1 ]; then
	STATE=connected
	STATE_TEXT="已连接（已认证）"
	STATE_REASON="WAN 已有 IPv4 $WAN_IPV4"
elif [ "$SRUN_CFG_REQUIRE_TIME" = 1 ] && [ "$TIME_OK" != 1 ]; then
	STATE=time_wait
	STATE_TEXT="等待对时"
	STATE_REASON="系统时间不可信（year=$YEAR），require_time=1 拦截拨号"
elif srun_is_num "$DIAL_AGE" && [ "$DIAL_AGE" -le 60 ]; then
	STATE=dialing
	STATE_TEXT="拨号中"
	STATE_REASON="${DIAL_AGE}s 前刚尝试拨号，会话尚未建立"
else
	STATE=unauth
	STATE_TEXT="未认证"
	if [ "$SRUN_CFG_AUTODIAL" = 1 ]; then
		STATE_REASON="自动拨号已启用但 WAN 未建立；查看 dmesg/logread 里 pppd 的失败原因"
	else
		STATE_REASON="手动模式：等待「立即拨号」或 ifup $WAN_IFACE"
	fi
fi

if [ "$SRUN_CFG_AUTODIAL" = 1 ]; then DIAL_MODE=auto; else DIAL_MODE=manual; fi

# ============================ 11. 输出 ======================================
if [ "$TEXT" = 1 ]; then
	printf 'Srun 校园网认证 status.sh %s\n' "$SRUN_VER"
	printf '  %-10s %s\n' "采集时间" "$NOW_TS"
	printf '  %-10s %s [%s]\n' "总状态" "$STATE_TEXT" "$STATE"
	[ -n "$STATE_REASON" ] && printf '  %-10s %s\n' "" "$STATE_REASON"
	printf '\n-- 开关 --\n'
	printf '  %-10s %s\n' "总开关" "$([ "$SRUN_CFG_ENABLED" = 1 ] && echo 已启用 || echo 已停用)（来源：$SRUN_CFG_SOURCE）"
	printf '  %-10s %s\n' "拨号模式" "$DIAL_MODE（autodial=$SRUN_CFG_AUTODIAL，$SRUN_MANUAL_FILE $([ "$MANUAL_FLAG" = 1 ] && echo 存在 || echo 不存在)）"
	printf '  %-10s %s\n' "wrapper" "$([ "$WRAPPER_INSTALLED" = 1 ] && echo 在位 || echo 缺失)（$WRAPPER_HOW）"
	printf '  %-10s %s\n' "pppd.real" "$([ "$REAL_EXISTS" = 1 ] && echo 存在 || echo 缺失)"
	printf '  %-10s %s\n' "apply 差异" "$([ "$APPLY_NEEDED" = 1 ] && echo "$APPLY_NEEDED 项（需要 apply.sh）" || echo 无)"
	printf '\n-- 时间 --\n'
	printf '  %-10s %s\n' "本地时间" "$NOW_TS（开机 ${PROC_UPTIME:-?}s）"
	printf '  %-10s %s\n' "时间可信" "$([ "$TIME_OK" = 1 ] && echo 是 || echo 否)（year=$YEAR）"
	printf '  %-10s %s\n' "NTP 进程" "$([ "$NTP_RUNNING" = 1 ] && echo 运行中 || echo 未运行)"
	[ -n "$SKEW_HINT" ] && printf '  %-10s %s\n' "counter 校验" "$SKEW_HINT"
	printf '\n-- 认证 --\n'
	if [ "$AUTH_OK" = 1 ]; then
		printf '  %-10s %s\n' "当前 counter" "$COUNTER（hex 长度 $COUNTER_LEN）"
		printf '  %-10s %s\n' "Name 长度" "$NAME_LEN（期望 $EXPECTED_LEN）OK"
		printf '  %-10s %s\n' "encoded 长度" "$ENCODED_LEN（内容不显示）"
		printf '  %-10s %s\n' "账号" "已配置：${ACCOUNT_LEN} 字节（内容不显示）"
	elif [ "$SRUN_CFG_MODE" = legacy ]; then
		printf '  %-10s %s\n' "模型" "旧 token/offset 现场待确认迁移（当前仍由旧 wrapper 工作）"
	else
		printf '  %-10s %s\n' "账号编码" "不可用：$AUTH_REASON"
	fi
	printf '  %-10s %s\n' "identity" "$SRUN_CFG_IDENTITY"
	printf '  %-10s %s%s\n' "realm" "$SRUN_CFG_REALM" "$([ -n "$SRUN_CFG_REALM_OVERRIDE" ] && echo '（override）')"
	if [ -n "$LAST_ATTEMPT" ]; then
		printf '  %-10s %s counter=%s name_len=%s%s\n' "上次拨号" "$LAST_ATTEMPT" "${LAST_COUNTER:-?}" "${LAST_NAME_LEN:-?}" \
			"$([ -n "$DIAL_AGE" ] && echo "（${DIAL_AGE}s 前）")"
	else
		printf '  %-10s %s\n' "上次拨号" "无记录（$SRUN_CFG_LOG_FILE）"
	fi
	printf '\n-- WAN --\n'
	printf '  %-10s %s\n' "接口" "$WAN_IFACE -> ${WAN_L3DEV:-?}  $([ "$WAN_UP" = 1 ] && echo up || echo down)$([ "$WAN_PENDING" = true ] && echo "（pending）")"
	printf '  %-10s %s\n' "IPv4" "${WAN_IPV4:-—}"
	printf '  %-10s %s\n' "对端" "${WAN_PEER:-—}"
	printf '  %-10s %s\n' "DNS" "${WAN_DNS:-—}"
	printf '  %-10s %s\n' "在线时长" "${WAN_UPTIME_H:-—}（${WAN_UPTIME:-?}s）"
	printf '\n-- IPv6 --\n'
	printf '  %-10s %s\n' "WAN GUA" "${WAN_GUA:-—}"
	printf '  %-10s %s\n' "LAN RA" "$LAN_RA / dhcpv6=$LAN_DHCPV6"
	printf '  %-10s %s\n' "NAT66" "$NAT66（$NAT66_DETAIL）"
	printf '  %-10s %s\n' "forwarding" "${V6_FORWARDING:-?}"
	printf '\n-- 兼容项 --\n'
	printf '  %-10s %s\n' "rebind" "${REBIND_DOMAIN:-<空>}（protection=$REBIND_PROT，覆盖 realm=$([ "$REBIND_OK" = 1 ] && echo 是 || echo 否)）"
	printf '  %-10s %s\n' "中继" "$([ "$RELAY_ENABLED" = 1 ] && echo 启用 || echo 停用) base=${RELAY_BASE_IP:-<空>} iface=$RELAY_IFACE ports=$RELAY_PORTS resolver=$RELAY_RESOLVER"
	if [ -n "$R_TXT" ]; then
		printf '%s\n' "$R_TXT"
	else
		printf '  %s\n' "（没有配置 relay_domain）"
	fi
	printf '\n-- 最近日志 --\n'
	if [ -n "$L_TXT" ]; then
		printf '%s\n' "$L_TXT" | grep . | sed -e 's/^/  /'
	else
		printf '  %s\n' "（logread 里没有 srun 记录）"
	fi
	if [ -n "$P_TXT" ]; then
		printf '  -- 拨号日志 %s --\n' "$SRUN_CFG_LOG_FILE"
		printf '%s\n' "$P_TXT" | grep . | sed -e 's/^/  /'
	fi
	printf '\n-- 警告（%s）--\n' "$(printf '%s' "$W_TXT" | grep -c . )"
	if [ -n "$W_TXT" ]; then
		printf '%s\n' "$W_TXT" | grep . | sed -e 's/^/  [!] /'
	else
		printf '  %s\n' "无"
	fi
	exit 0
fi

cat <<EOF
{
  "ok": true,
  "version": "$SRUN_VER",
  "ts": $(srun_json_str "$NOW_TS"),
  "epoch": $(srun_json_num "$EPOCH"),
  "uptime_s": $(srun_json_num "$PROC_UPTIME"),
  "state": $(srun_json_str "$STATE"),
  "state_text": $(srun_json_str "$STATE_TEXT"),
  "state_reason": $(srun_json_str "$STATE_REASON"),
  "enabled": $(srun_json_bool "$SRUN_CFG_ENABLED"),
  "dial_mode": $(srun_json_str "$DIAL_MODE"),
  "model": $(srun_json_str "$SRUN_CFG_MODE"),
  "apply": {
    "needed": $(srun_json_bool "$APPLY_NEEDED"),
    "reasons": [ $APPLY_JSON ]
  },
  "config": {
    "source": $(srun_json_str "$SRUN_CFG_SOURCE"),
    "mode": $(srun_json_str "$SRUN_CFG_MODE"),
    "identity": $(srun_json_str "$SRUN_CFG_IDENTITY"),
    "realm": $(srun_json_str "$SRUN_CFG_REALM"),
    "realm_override": $(srun_json_str "$SRUN_CFG_REALM_OVERRIDE"),
    "account_configured": $(srun_json_bool "$ACCOUNT_CONFIGURED"),
    "account_len": $(srun_json_num "$ACCOUNT_LEN"),
    "legacy_pending": $(srun_json_bool "$SRUN_CFG_LEGACY_PENDING"),
    "autodial": $(srun_json_bool "$SRUN_CFG_AUTODIAL"),
    "require_time": $(srun_json_bool "$SRUN_CFG_REQUIRE_TIME"),
    "wait_seconds": $(srun_json_num "$SRUN_CFG_WAIT_SECONDS"),
    "log_file": $(srun_json_str "$SRUN_CFG_LOG_FILE"),
    "wan_iface": $(srun_json_str "$WAN_IFACE")
  },
  "wrapper": {
    "installed": $(srun_json_bool "$WRAPPER_INSTALLED"),
    "how": $(srun_json_str "$WRAPPER_HOW"),
    "real_exists": $(srun_json_bool "$REAL_EXISTS"),
    "real_path": $(srun_json_str "$SRUN_PPPD_REAL"),
    "source_exists": $(srun_json_bool "$WRAPPER_SRC_EXISTS"),
    "source_path": $(srun_json_str "${WRAPPER_SRC:-}"),
    "mode": $(srun_json_str "$DIAL_MODE"),
    "manual_flag": $(srun_json_bool "$MANUAL_FLAG"),
    "enabled_file": $(srun_json_bool "$ENABLED_FILE"),
    "pppd_plugin_version": $(srun_json_str "${PLUGIN_VER:-}")
  },
  "time": {
    "now": $(srun_json_str "$NOW_TS"),
    "epoch": $(srun_json_num "$EPOCH"),
    "ok": $(srun_json_bool "$TIME_OK"),
    "year": $(srun_json_num "$YEAR"),
    "ntp_running": $(srun_json_bool "$NTP_RUNNING"),
    "counter_expected": $(srun_json_str "$COUNTER"),
    "last_attempt_age_s": $(srun_json_num "$DIAL_AGE"),
    "skew_hint": $(srun_json_str "$SKEW_HINT")
  },
  "auth": {
    "ok": $(srun_json_bool "$AUTH_OK"),
    "reason": $(srun_json_str "$AUTH_REASON"),
    "counter": $(srun_json_str "$COUNTER"),
    "counter_hex_len": $(srun_json_num "$COUNTER_LEN"),
    "name_len": $(srun_json_num "$NAME_LEN"),
    "expected_len": $(srun_json_num "$EXPECTED_LEN"),
    "name_len_ok": $(srun_json_bool "$NAME_LEN_OK"),
    "encoded_len": $(srun_json_num "$ENCODED_LEN"),
    "last_attempt": $(srun_json_str "$LAST_ATTEMPT"),
    "last_counter": $(srun_json_str "$LAST_COUNTER"),
    "last_name_len": $(srun_json_num "$LAST_NAME_LEN"),
    "counter_delta_s": $(srun_json_num "$COUNTER_DELTA")
  },
  "wan": {
    "iface": $(srun_json_str "$WAN_IFACE"),
    "up": $(srun_json_bool "$WAN_UP"),
    "pending": $(srun_json_bool "$([ "$WAN_PENDING" = true ] && echo 1 || echo 0)"),
    "l3dev": $(srun_json_str "$WAN_L3DEV"),
    "ipv4": $(srun_json_str "$WAN_IPV4"),
    "peer": $(srun_json_str "$WAN_PEER"),
    "dns": $(srun_json_str "$WAN_DNS"),
    "uptime": $(srun_json_num "$WAN_UPTIME"),
    "uptime_h": $(srun_json_str "$WAN_UPTIME_H")
  },
  "ipv6": {
    "wan_gua": $(srun_json_str "$WAN_GUA"),
    "lan_ra": $(srun_json_str "$LAN_RA"),
    "lan_dhcpv6": $(srun_json_str "$LAN_DHCPV6"),
    "nat66": $(srun_json_str "$NAT66"),
    "nat66_detail": $(srun_json_str "$NAT66_DETAIL"),
    "forwarding": $(srun_json_num "$V6_FORWARDING")
  },
  "compat": {
    "rebind_domain": $(srun_json_str "$REBIND_DOMAIN"),
    "rebind_protection": $(srun_json_bool "$REBIND_PROT"),
    "rebind_localhost": $(srun_json_bool "$REBIND_LOCAL"),
    "rebind_ok": $(srun_json_bool "$REBIND_OK"),
    "relay_enabled": $(srun_json_bool "$RELAY_ENABLED"),
    "relay_base_ip": $(srun_json_str "$RELAY_BASE_IP"),
    "relay_iface": $(srun_json_str "$RELAY_IFACE"),
    "relay_ports": $(srun_json_str "$RELAY_PORTS"),
    "relay_resolver": $(srun_json_str "$RELAY_RESOLVER"),
    "relay": [ $R_JSON ]
  },
  "logs": {
    "recent": [ $LG_JSON ],
    "pppd_tail": [ $PL_JSON ]
  },
  "warnings": [ $W_JSON ]
}
EOF
exit 0
