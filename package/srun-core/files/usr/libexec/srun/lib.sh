#!/bin/sh
# =============================================================================
# lib.sh -- srun 后端公共函数库（srun-core 的唯一实现点）
#
# 被 status.sh / apply.sh / dial.sh / hangup.sh / diag.sh / relay.sh source。
#
# 设计约束（依据 docs/C-PPPD-PLUGIN-PLAN.md 与生产实测）：
#   1) 只依赖 busybox + OpenWrt 基础工具；不依赖 jq / python / lua / curl。
#   2) 任何函数都不输出 token / password；日志只出现 counter 与长度。
#   3) 配置读取优先级：UCI > /etc/srun.* 旧文件 > 内置默认值。
#      既保证「已有生产配置升级零配置迁移」，也让脚本在 uci-defaults 执行前可用。
#   4) 不用 set -e / set -u：单项检查失败只能降级为 warning
#      （router/diagnostics/collect-diag.sh 曾被 set -u 直接打断）。
#   5) 所有内部命令都带 2>/dev/null 且只通过 $(...) 取值，
#      保证内部输出不会漏进调用者 stdout（status.sh 的 stdout 必须是纯 JSON）。
#
# 版本：0.1.0（阶段 1）
# =============================================================================

SRUN_VER=0.1.0
SRUN_UCI_NAME=srun

# ---- 路径常量（可用环境变量覆盖：仅用于离线测试与打包适配）------------------
SRUN_ETC=${SRUN_ETC:-/etc}
SRUN_TMP=${SRUN_TMP:-/tmp}
SRUN_UCI_FILE=${SRUN_UCI_FILE:-$SRUN_ETC/config/srun}
SRUN_PPPD=${SRUN_PPPD:-/usr/sbin/pppd}
SRUN_PPPD_REAL=${SRUN_PPPD_REAL:-/usr/sbin/pppd.real}
SRUN_PPPD_PLUGIN_DIR=${SRUN_PPPD_PLUGIN_DIR:-/usr/lib/pppd}
SRUN_WRAPPER_SRC_MAIN=${SRUN_WRAPPER_SRC_MAIN:-$SRUN_ETC/srun/pppd-wrapper.sh}
SRUN_WRAPPER_SRC_PKG=${SRUN_WRAPPER_SRC_PKG:-/usr/share/srun/pppd-wrapper.sh}
SRUN_INITD=${SRUN_INITD:-/etc/init.d/srun}
SRUN_V6RELAY_DOMAINS=${SRUN_V6RELAY_DOMAINS:-$SRUN_ETC/v6relay.domains}

[ -n "${SRUN_WRAPPER_MARKER:-}" ] || SRUN_WRAPPER_MARKER="Route A: pppd wrapper"

SRUN_ENABLED_FILE=$SRUN_ETC/srun.enabled
SRUN_MANUAL_FILE=$SRUN_ETC/srun.manual
SRUN_REALM_FILE=$SRUN_ETC/srun.realm
SRUN_OFFSET_FILE=$SRUN_ETC/srun.offset
SRUN_TOKEN_FILE_LEGACY=$SRUN_ETC/srun.token

# ---- 默认值（必须与 /etc/config/srun 保持一致）-----------------------------
SRUN_DEF_ENABLED=1
SRUN_DEF_TOKEN_FILE=$SRUN_ETC/srun.token
SRUN_DEF_REALM=stu.nchu.edu.cn
SRUN_DEF_OFFSET=411
SRUN_DEF_AUTODIAL=0
SRUN_DEF_WAIT_SECONDS=900
SRUN_DEF_REQUIRE_TIME=1
SRUN_DEF_VERIFY_NAME_LENGTH=1
SRUN_DEF_LOG_FILE=$SRUN_TMP/srun-pppd.log
SRUN_DEF_WAN_IFACE=wan
SRUN_MIN_YEAR=2025

# CHAP Name = "{S4}" + counter(5) + CRLF(2) + token(16) + "@" + realm
# 固定部分 4+5+2+16+1 = 28 字节；realm=stu.nchu.edu.cn(15) => Name 共 43 字节
SRUN_NAME_FIXED_LEN=28
SRUN_NAME_EXPECTED_LEN=43

# ---- 配置快照（srun_cfg_load 填充；这里先给默认，单独 source 也能用）-------
SRUN_CFG_UCI=0
SRUN_CFG_SOURCE=defaults
SRUN_CFG_ENABLED=$SRUN_DEF_ENABLED
SRUN_CFG_TOKEN_FILE=$SRUN_DEF_TOKEN_FILE
SRUN_CFG_REALM=$SRUN_DEF_REALM
SRUN_CFG_OFFSET_RAW=$SRUN_DEF_OFFSET
SRUN_CFG_AUTODIAL=$SRUN_DEF_AUTODIAL
SRUN_CFG_WAIT_SECONDS=$SRUN_DEF_WAIT_SECONDS
SRUN_CFG_REQUIRE_TIME=$SRUN_DEF_REQUIRE_TIME
SRUN_CFG_VERIFY_NAME_LENGTH=$SRUN_DEF_VERIFY_NAME_LENGTH
SRUN_CFG_LOG_FILE=$SRUN_DEF_LOG_FILE
SRUN_CFG_WAN_IFACE=$SRUN_DEF_WAN_IFACE

# token 校验结果（srun_token_check 填充）；SRUN_TOKEN_VALUE 只用于日志脱敏，绝不上屏
SRUN_TOKEN_OK=0
SRUN_TOKEN_LEN=0
SRUN_TOKEN_MODE=""
SRUN_TOKEN_REASON=""
SRUN_TOKEN_VALUE=""

# wrapper 检查结果（srun_wrapper_state 填充）
SRUN_WRAPPER_INSTALLED=0
SRUN_WRAPPER_HOW=none

# =============================================================================
# 基础工具
# =============================================================================
srun_have() { command -v "$1" >/dev/null 2>&1; }

srun_log() { logger -t srun -p user.notice -- "$*" >/dev/null 2>&1; }
srun_err() {
	logger -t srun -p user.err -- "$*" >/dev/null 2>&1
	printf '[srun] %s\n' "$*" >&2
}

srun_bool01() {
	case "${1:-}" in
		1|true|yes|on) printf '1' ;;
		*) printf '0' ;;
	esac
}

srun_is_num() {
	case "${1:-}" in
		''|*[!0-9]*) return 1 ;;
		*) return 0 ;;
	esac
}

# 去掉行尾空白与换行（用于读配置文件）
srun_trim() {
	printf '%s' "${1:-}" | tr -d '\r\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# 去掉前导零：ash 的算术会把 0411 当八进制，必须显式十进制化
srun_strip_zero() {
	local _sz
	_sz=${1:-0}
	while : ; do
		case "$_sz" in
			0?*) _sz=${_sz#0} ;;
			*) break ;;
		esac
	done
	[ -n "$_sz" ] || _sz=0
	printf '%s' "$_sz"
}

# =============================================================================
# JSON 输出助手
# =============================================================================
# 字符串转义：去掉换行/制表（JSON 字符串里不允许裸换行），再转义反斜杠与双引号
srun_json_escape() {
	printf '%s' "${1:-}" | tr -d '\r\n\t' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}
srun_json_str() { printf '"%s"' "$(srun_json_escape "${1:-}")"; }
srun_json_bool() {
	case "${1:-}" in
		1|true|yes|on) printf 'true' ;;
		*) printf 'false' ;;
	esac
}
srun_json_num() {
	case "${1:-}" in
		''|*[!0-9]*) printf 'null' ;;
		*) printf '%s' "$1" ;;
	esac
}

# srun_json_scalar <key> ：从 stdin 读 JSON，取第一个 "key": 的值
#   - 字符串 -> 不含引号的原文
#   - 数组   -> 第一个元素
#   - true/false/数字 -> 原样
# 用 index() 而非正则匹配，避免贪婪匹配取到最后一个同名字段。
srun_json_scalar() {
	awk -v key="$1" '
		{ buf = buf " " $0 }
		END {
			res = ""
			k = "\"" key "\":"
			i = index(buf, k)
			if (i > 0) {
				s = substr(buf, i + length(k))
				sub(/^[ \t]+/, "", s)
				c = substr(s, 1, 1)
				if (c == "\"") {
					s = substr(s, 2); sub(/".*$/, "", s); res = s
				} else if (c == "[") {
					s = substr(s, 2); sub(/^[ \t]+/, "", s); c = substr(s, 1, 1)
					if (c == "\"") { s = substr(s, 2); sub(/".*$/, "", s); res = s }
				} else {
					sub(/[,}].*$/, "", s)
					sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s)
					res = s
				}
			}
			print res
		}'
}

# =============================================================================
# 脱敏（安全要求 5：日志里不出现完整 CHAP Name / token）
# =============================================================================
srun_redact() {
	local _t _in
	_in=${1:-}
	_t=${SRUN_TOKEN_VALUE:-}
	if [ -n "$_t" ]; then
		printf '%s' "$_in" | sed -e "s/$_t/<token>/g" -e 's/{S4}[^[:space:]]*/{S4}<redacted>/g'
	else
		printf '%s' "$_in" | sed -e 's/{S4}[^[:space:]]*/{S4}<redacted>/g'
	fi
}

# =============================================================================
# UCI 读取
# =============================================================================
# srun_uci_get <section> <option>
srun_uci_get() {
	srun_have uci || { printf ''; return 1; }
	uci -q get "$SRUN_UCI_NAME.$1.$2" 2>/dev/null
}
# srun_uci_list <section> <option>：每个元素一行
srun_uci_list() {
	srun_have uci || return 1
	uci -q get "$SRUN_UCI_NAME.$1.$2" 2>/dev/null | tr ' ' '\n'
}
# srun_cfg <option> <default>
srun_cfg() {
	local _v
	_v=$(srun_uci_get main "$1")
	[ -n "$_v" ] || _v=$2
	printf '%s' "$_v"
}
srun_compat_get() {
	local _v
	_v=$(srun_uci_get compat "$1")
	[ -n "$_v" ] || _v=$2
	printf '%s' "$_v"
}
# dhcp.@dnsmasq[0].<option>
srun_dhcp_get() { uci -q get "dhcp.@dnsmasq[0].$1" 2>/dev/null; }
# dhcp.lan.<option>
srun_dhcp_lan_get() { uci -q get "dhcp.lan.$1" 2>/dev/null; }

# =============================================================================
# 配置快照
# =============================================================================
srun_runtime_get() { srun_trim "$(cat "$1" 2>/dev/null)"; }

# 是否存在任何旧部署痕迹（/etc/srun.*）
srun_legacy_present() {
	local _f
	for _f in "$SRUN_ENABLED_FILE" "$SRUN_MANUAL_FILE" "$SRUN_REALM_FILE" "$SRUN_OFFSET_FILE" "$SRUN_TOKEN_FILE_LEGACY"; do
		[ -e "$_f" ] && return 0
	done
	return 1
}

srun_cfg_load() {
	local _v

	SRUN_CFG_UCI=0
	SRUN_CFG_SOURCE=defaults
	if [ -f "$SRUN_UCI_FILE" ] && srun_have uci && uci -q get "$SRUN_UCI_NAME.main" >/dev/null 2>&1; then
		SRUN_CFG_UCI=1
		SRUN_CFG_SOURCE=uci
	elif srun_legacy_present; then
		SRUN_CFG_SOURCE=legacy
	fi

	# enabled：UCI 优先；纯旧部署则按 /etc/srun.enabled 文件
	if [ "$SRUN_CFG_UCI" = 1 ]; then
		SRUN_CFG_ENABLED=$(srun_bool01 "$(srun_cfg enabled "$SRUN_DEF_ENABLED")")
	else
		if [ -f "$SRUN_ENABLED_FILE" ]; then SRUN_CFG_ENABLED=1; else SRUN_CFG_ENABLED=0; fi
	fi

	# token_file（wrapper 固定读 /etc/srun.token，自定义路径由 apply.sh 同步）
	SRUN_CFG_TOKEN_FILE=$(srun_cfg token_file "$SRUN_DEF_TOKEN_FILE")

	# realm：UCI > /etc/srun.realm > 默认
	if [ "$SRUN_CFG_UCI" = 1 ]; then
		_v=$(srun_uci_get main realm)
	else
		_v=$(srun_runtime_get "$SRUN_REALM_FILE")
	fi
	[ -n "$_v" ] || _v=$SRUN_DEF_REALM
	SRUN_CFG_REALM=$(srun_trim "$_v")

	# counter_offset：UCI > /etc/srun.offset > 默认（保留原始文本，前导零要能报出来）
	if [ "$SRUN_CFG_UCI" = 1 ]; then
		_v=$(srun_uci_get main counter_offset)
	else
		_v=$(srun_runtime_get "$SRUN_OFFSET_FILE")
	fi
	[ -n "$_v" ] || _v=$SRUN_DEF_OFFSET
	SRUN_CFG_OFFSET_RAW=$(srun_trim "$_v")

	# autodial：UCI 优先；旧部署由 /etc/srun.manual 反推（存在=手动）
	if [ "$SRUN_CFG_UCI" = 1 ]; then
		SRUN_CFG_AUTODIAL=$(srun_bool01 "$(srun_cfg autodial "$SRUN_DEF_AUTODIAL")")
	elif [ -f "$SRUN_MANUAL_FILE" ]; then
		SRUN_CFG_AUTODIAL=0
	else
		SRUN_CFG_AUTODIAL=$(srun_bool01 "$SRUN_DEF_AUTODIAL")
	fi

	SRUN_CFG_REQUIRE_TIME=$(srun_bool01 "$(srun_cfg require_time "$SRUN_DEF_REQUIRE_TIME")")
	SRUN_CFG_VERIFY_NAME_LENGTH=$(srun_bool01 "$(srun_cfg verify_name_length "$SRUN_DEF_VERIFY_NAME_LENGTH")")
	SRUN_CFG_WAIT_SECONDS=$(srun_cfg wait_seconds "$SRUN_DEF_WAIT_SECONDS")
	SRUN_CFG_LOG_FILE=$(srun_cfg log_file "$SRUN_DEF_LOG_FILE")
	SRUN_CFG_WAN_IFACE=$(srun_cfg wan_iface "$SRUN_DEF_WAN_IFACE")

	srun_is_num "$SRUN_CFG_WAIT_SECONDS" || SRUN_CFG_WAIT_SECONDS=$SRUN_DEF_WAIT_SECONDS
	return 0
}

# =============================================================================
# token（只校验，绝不输出内容）
# =============================================================================
srun_token_check() {
	local _p _t _n _m
	SRUN_TOKEN_OK=0
	SRUN_TOKEN_LEN=0
	SRUN_TOKEN_REASON=""
	SRUN_TOKEN_VALUE=""
	SRUN_TOKEN_MODE=""
	_p=$SRUN_CFG_TOKEN_FILE
	[ -n "$_p" ] || _p=$SRUN_DEF_TOKEN_FILE

	if [ ! -f "$_p" ]; then
		SRUN_TOKEN_REASON="token 文件不存在：$_p"
		return 1
	fi
	_m=$(srun_file_mode "$_p")
	[ -n "$_m" ] && SRUN_TOKEN_MODE=$_m

	_t=$(srun_trim "$(cat "$_p" 2>/dev/null)")
	_n=${#_t}
	SRUN_TOKEN_LEN=$_n
	if [ "$_n" -eq 0 ]; then
		SRUN_TOKEN_REASON="token 为空：$_p"
		return 1
	fi
	case "$_t" in
		*[!0-9a-f]*)
			SRUN_TOKEN_REASON="token 必须是小写十六进制（长度 $_n，含非法字符）"
			return 1
			;;
	esac
	if [ "$_n" -ne 16 ]; then
		SRUN_TOKEN_REASON="token 长度 $_n，应为 16"
		return 1
	fi
	SRUN_TOKEN_OK=1
	SRUN_TOKEN_VALUE=$_t
	return 0
}

# =============================================================================
# 文件权限
# =============================================================================
# 八进制权限。busybox 的 stat 不一定编了 -c（有些固件上会直接失败），
# 失败时退回解析 ls -l 的第一列。
srun_file_mode() {
	local _p _m
	_p=${1:-}
	[ -n "$_p" ] || return 1
	_m=$(stat -c '%a' "$_p" 2>/dev/null)
	if [ -n "$_m" ]; then
		printf '%s' "$_m"
		return 0
	fi
	_m=$(ls -l "$_p" 2>/dev/null | awk 'NR == 1 { print substr($1, 2) }')
	case "$_m" in
		rw-------) printf '600' ;;
		rw-r--r--) printf '644' ;;
		rw-rw-r--) printf '664' ;;
		rw-rw-rw-) printf '666' ;;
		rwxr-xr-x) printf '755' ;;
		rwx------) printf '700' ;;
		*) printf '' ;;
	esac
}

# =============================================================================
# 时间 / counter / Name 长度
# =============================================================================
srun_year() { date +%Y 2>/dev/null; }
srun_now_ts() { date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null; }
srun_epoch() { date +%s 2>/dev/null; }

# 系统时间是否可信（无 RTC 的板子冷启动时 year 会是 1970/2024）
srun_time_ok() {
	local _y
	_y=$(srun_year)
	srun_is_num "$_y" || return 1
	[ "$_y" -ge "$SRUN_MIN_YEAR" ] 2>/dev/null || return 1
	return 0
}

# 一天中的秒数（显式十进制化：date +%H 可能返回 08，ash 会当八进制报错）
srun_sod() {
	local _h _m _s
	set -- $(date '+%H %M %S' 2>/dev/null)
	_h=$(srun_strip_zero "${1:-0}")
	_m=$(srun_strip_zero "${2:-0}")
	_s=$(srun_strip_zero "${3:-0}")
	printf '%s' "$(( _h * 3600 + _m * 60 + _s ))"
}

# "HH:MM:SS" -> 秒
srun_sod_from_hms() {
	local _h _m _s _rest
	_h=${1%%:*}
	_rest=${1#*:}
	_m=${_rest%%:*}
	_s=${_rest#*:}
	_h=$(srun_strip_zero "$_h")
	_m=$(srun_strip_zero "$_m")
	_s=$(srun_strip_zero "$_s")
	srun_is_num "$_h" || return 1
	srun_is_num "$_m" || return 1
	srun_is_num "$_s" || return 1
	printf '%s' "$(( _h * 3600 + _m * 60 + _s ))"
}

# 报告用：与 wrapper 读到的原始文本一致（可能含前导零）
srun_offset_raw() { printf '%s' "${SRUN_CFG_OFFSET_RAW:-$SRUN_DEF_OFFSET}"; }

# 计算用：十进制化后的 offset
srun_offset_norm() {
	local _o
	_o=$SRUN_CFG_OFFSET_RAW
	srun_is_num "$_o" || _o=$SRUN_DEF_OFFSET
	printf '%s' "$(srun_strip_zero "$_o")"
}

# counter = (sod + offset)，printf %05x 补 5 位。
# 与 router/route-a/pppd-wrapper.sh 的算法逐字一致：没有 & 0xFFFFF 掩码。
# plan 里提到过掩码，但 wrapper 没有加；UI 必须预测 wrapper 的真实行为，
# 所以这里也不加。合法 offset 区间由 srun_validate 保证不超过 5 位十六进制。
srun_counter_now() {
	local _o _s _c
	_o=$(srun_offset_norm)
	case "$_o" in ''|*[!0-9]*) _o=$SRUN_DEF_OFFSET ;; esac
	_s=$(srun_sod)
	case "$_s" in ''|*[!0-9]*) _s=0 ;; esac
	_c=$(( _s + _o ))
	printf '%05x' "$_c"
}

# Name 长度只由 realm 长度决定（token 固定 16 字节），因此不必拼接、不必读 token
srun_name_len() {
	local _r
	_r=$SRUN_CFG_REALM
	printf '%s' "$(( SRUN_NAME_FIXED_LEN + ${#_r} ))"
}

# =============================================================================
# wrapper 自愈状态
# =============================================================================
srun_wrapper_src() {
	local _p
	for _p in "$SRUN_WRAPPER_SRC_MAIN" "$SRUN_WRAPPER_SRC_PKG"; do
		if [ -f "$_p" ]; then printf '%s' "$_p"; return 0; fi
	done
	return 1
}

# 结果放进 SRUN_WRAPPER_INSTALLED / SRUN_WRAPPER_HOW
#   HOW: marker   -> /usr/sbin/pppd 里有 wrapper 标记
#        identical-> 与源文件逐字节相同（标记被改掉时的兜底）
#        plain    -> 是原版 pppd（wrapper 没装）
#        overwritten -> 既不是 wrapper 也不是原版（被别的包覆盖）
#        missing  -> /usr/sbin/pppd 不存在
srun_wrapper_state() {
	local _src
	SRUN_WRAPPER_INSTALLED=0
	SRUN_WRAPPER_HOW=missing
	[ -f "$SRUN_PPPD" ] || return 1
	if grep -qF "$SRUN_WRAPPER_MARKER" "$SRUN_PPPD" 2>/dev/null; then
		SRUN_WRAPPER_INSTALLED=1
		SRUN_WRAPPER_HOW=marker
		return 0
	fi
	_src=$(srun_wrapper_src) || {
		SRUN_WRAPPER_HOW=plain
		return 1
	}
	if cmp -s "$_src" "$SRUN_PPPD" 2>/dev/null; then
		SRUN_WRAPPER_INSTALLED=1
		SRUN_WRAPPER_HOW=identical
		return 0
	fi
	SRUN_WRAPPER_HOW=overwritten
	return 1
}

# 已安装的 pppd 插件目录版本号（阶段 2 用）
srun_pppd_plugin_ver() {
	local _d
	for _d in "$SRUN_PPPD_PLUGIN_DIR"/*/; do
		[ -d "$_d" ] || continue
		_d=${_d%/}
		printf '%s' "${_d##*/}"
		return 0
	done
	return 1
}

# =============================================================================
# 动作类脚本（apply / dial / hangup）的统一输出
# =============================================================================
# srun_result <ok:0|1> <message> [changed-json] [warnings-json] [extra-json-pairs]
# 输出单行 JSON，UI 直接解析；失败也照样输出一行，方便前端统一处理。
srun_result() {
	if [ "${1:-0}" = 1 ]; then _b=true; else _b=false; fi
	_x=${5:-}
	[ -n "$_x" ] && _x=",$_x"
	printf '{"ok":%s,"message":%s,"changed":[%s],"warnings":[%s]%s}\n' \
		"$_b" "$(srun_json_str "${2:-}")" "${3:-}" "${4:-}" "$_x"
}

# srun_wan_snapshot <iface>
#   设置 SRUN_WAN_UP(0/1) SRUN_WAN_PENDING(0/1) SRUN_WAN_DEV SRUN_WAN_IPV4
#   判定口径与 status.sh 一致：ifstatus up==true，或已经拿到 IPv4
srun_wan_snapshot() {
	local _i _l3 _up _pend
	_i=${1:-$SRUN_DEF_WAN_IFACE}
	_l3=$(ifstatus "$_i" 2>/dev/null)
	_up=$(printf '%s' "$_l3" | srun_json_scalar up)
	_pend=$(printf '%s' "$_l3" | srun_json_scalar pending)
	SRUN_WAN_DEV=$(printf '%s' "$_l3" | srun_json_scalar l3_device)
	SRUN_WAN_PENDING=0
	[ "$_pend" = "true" ] && SRUN_WAN_PENDING=1
	SRUN_WAN_IPV4=""
	if [ -n "$SRUN_WAN_DEV" ]; then
		SRUN_WAN_IPV4=$(srun_ip_addrs4 "$SRUN_WAN_DEV" | awk '/inet /{print $2; exit}' | cut -d/ -f1)
	fi
	SRUN_WAN_UP=0
	[ "$_up" = "true" ] && SRUN_WAN_UP=1
	[ -n "$SRUN_WAN_IPV4" ] && SRUN_WAN_UP=1
	return 0
}

# =============================================================================
# IPv4 地址工具
# =============================================================================
# srun_ip_add <a.b.c.d> <delta>：把最后一段加 delta（中继域名依次占用相邻地址）
srun_ip_add() {
	local _ip _d _o _p
	_ip=${1:-}
	_d=${2:-0}
	case "$_ip" in ''|*[!0-9.]*) return 1 ;; esac
	_o=$(printf '%s' "$_ip" | tr '.' ' ')
	set -- $_o
	[ "$#" -eq 4 ] || return 1
	srun_is_num "$_d" || return 1
	_p=$(( $4 + _d ))
	[ "$_p" -le 254 ] 2>/dev/null || return 1
	printf '%s.%s.%s.%s' "$1" "$2" "$3" "$_p"
}

# 取接口地址行。OpenWrt 默认的 busybox ip 不一定支持 -4/-6 选项，
# 所以先按带选项的形式取，取不到再退回不带选项的形式自己筛。
srun_ip_addrs4() {
	local _d _out
	_d=${1:-}
	[ -n "$_d" ] || return 1
	_out=$(ip -4 addr show dev "$_d" 2>/dev/null)
	[ -n "$_out" ] || _out=$(ip addr show dev "$_d" 2>/dev/null | grep -v 'inet6 ')
	printf '%s' "$_out"
}
srun_ip_addrs6() {
	local _d _out
	_d=${1:-}
	[ -n "$_d" ] || return 1
	_out=$(ip -6 addr show dev "$_d" 2>/dev/null)
	[ -n "$_out" ] || _out=$(ip addr show dev "$_d" 2>/dev/null | grep 'inet6 ')
	printf '%s' "$_out"
}

# srun_resolve6 <domain> [resolver]：取第一个 AAAA（中继目标）
srun_resolve6() {
	local _d _s
	_d=${1:-}
	_s=${2:-}
	[ -n "$_d" ] || return 1
	if srun_have timeout; then
		timeout 3 nslookup "$_d" "$_s" 2>/dev/null
	else
		nslookup "$_d" "$_s" 2>/dev/null
	fi | awk '/^Address [0-9]+:/{print $3}' | grep ':' | tail -n1
}

# =============================================================================
# 校验：每行一条纯文本问题（不含 token）。diag.sh 复用同一套判断。
# =============================================================================
srun_validate() {
	local _realm _off _norm

	_realm=$SRUN_CFG_REALM
	if [ -z "$_realm" ]; then
		printf '%s\n' "realm 为空：CHAP Name 会缺失 @realm，认证必然失败"
	else
		case "$_realm" in
			*[!a-zA-Z0-9.-]*) printf '%s\n' "realm 含非法字符：$_realm" ;;
		esac
		case "$_realm" in
			.*|*.|*..*) printf '%s\n' "realm 域名格式可疑：$_realm" ;;
		esac
	fi

	_off=$SRUN_CFG_OFFSET_RAW
	if ! srun_is_num "$_off"; then
		printf '%s\n' "counter_offset 不是整数（$_off），运行期会回落为 $SRUN_DEF_OFFSET"
	else
		case "$_off" in
			0?*) printf '%s\n' "counter_offset 有前导零（$_off）：ash 算术会按八进制解析，请改成 $(srun_strip_zero "$_off")" ;;
		esac
		_norm=$(srun_strip_zero "$_off")
		if [ "$_norm" -gt 961176 ] 2>/dev/null; then
			printf '%s\n' "counter_offset 过大（$_off）：counter 会超过 5 位十六进制，Name 长度不再等于 43"
		fi
	fi

	if [ "$SRUN_TOKEN_OK" != 1 ]; then
		printf '%s\n' "token 不可用：$SRUN_TOKEN_REASON"
	elif [ -n "$SRUN_TOKEN_MODE" ] && [ "$SRUN_TOKEN_MODE" != 600 ]; then
		printf '%s\n' "token 文件权限是 $SRUN_TOKEN_MODE，应为 600（chmod 600 $SRUN_CFG_TOKEN_FILE）"
	fi

	if [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
		case "$SRUN_WRAPPER_HOW" in
			missing) printf '%s\n' "$SRUN_PPPD 不存在：ppp 包可能未安装" ;;
			plain) printf '%s\n' "$SRUN_PPPD 是原版 pppd，wrapper 未安装：Name 不会被改写，认证必然失败（需要一键自愈）" ;;
			*) printf '%s\n' "$SRUN_PPPD 已被覆盖且不是本项目的 wrapper：需要一键自愈（原版仍应在 $SRUN_PPPD_REAL）" ;;
		esac
	fi
	if [ ! -e "$SRUN_PPPD_REAL" ]; then
		printf '%s\n' "$SRUN_PPPD_REAL 不存在：wrapper 无法转发到真正的 pppd"
	fi

	if [ "$SRUN_CFG_ENABLED" = 1 ] && [ ! -f "$SRUN_ENABLED_FILE" ]; then
		printf '%s\n' "UCI enabled=1 但 $SRUN_ENABLED_FILE 不存在：wrapper 不会生效（需要 apply）"
	fi
	if [ "$SRUN_CFG_ENABLED" = 0 ] && [ -f "$SRUN_ENABLED_FILE" ]; then
		printf '%s\n' "UCI enabled=0 但 $SRUN_ENABLED_FILE 仍存在：wrapper 仍会改写 Name（需要 apply）"
	fi

	if [ "$SRUN_CFG_AUTODIAL" = 1 ] && [ -f "$SRUN_MANUAL_FILE" ]; then
		printf '%s\n' "UCI autodial=1 但 $SRUN_MANUAL_FILE 仍存在：init 脚本仍按手动模式处理（需要 apply）"
	fi
	if [ "$SRUN_CFG_AUTODIAL" = 0 ] && [ ! -f "$SRUN_MANUAL_FILE" ]; then
		printf '%s\n' "UCI autodial=0 但 $SRUN_MANUAL_FILE 不存在：init 脚本仍会自动拨号（需要 apply）"
	fi

	if [ "$SRUN_CFG_TOKEN_FILE" != "$SRUN_DEF_TOKEN_FILE" ]; then
		printf '%s\n' "token_file=$SRUN_CFG_TOKEN_FILE 与 wrapper 固定读取的 $SRUN_DEF_TOKEN_FILE 不同：当前 wrapper 不读自定义路径"
	fi
	if [ "$SRUN_CFG_LOG_FILE" != "$SRUN_DEF_LOG_FILE" ]; then
		printf '%s\n' "log_file=$SRUN_CFG_LOG_FILE 与 wrapper 固定写入的 $SRUN_DEF_LOG_FILE 不同：当前 wrapper 不认这个选项"
	fi

	return 0
}

# =============================================================================
# apply 差异：UCI 期望值 vs 运行期文件（apply.sh 让两者一致）
# =============================================================================
srun_apply_reasons() {
	local _rt _ro
	[ "$SRUN_CFG_UCI" = 1 ] || return 0

	_rt=$(srun_runtime_get "$SRUN_REALM_FILE")
	if [ "$_rt" != "$SRUN_CFG_REALM" ]; then
		printf '%s\n' "运行期 $SRUN_REALM_FILE=${_rt:-<不存在>} 与 UCI realm=$SRUN_CFG_REALM 不一致"
	fi
	_ro=$(srun_runtime_get "$SRUN_OFFSET_FILE")
	if [ "$_ro" != "$SRUN_CFG_OFFSET_RAW" ]; then
		printf '%s\n' "运行期 $SRUN_OFFSET_FILE=${_ro:-<不存在>} 与 UCI counter_offset=$SRUN_CFG_OFFSET_RAW 不一致"
	fi
	return 0
}
