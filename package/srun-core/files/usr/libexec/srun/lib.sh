#!/bin/sh
# =============================================================================
# lib.sh -- srun 后端公共函数库（srun-core 的唯一实现点）
#
# 被 status.sh / apply.sh / dial.sh / hangup.sh / diag.sh / relay.sh source。
#
# 设计约束（依据 docs/09-windows-client-analysis-and-refactor.md）：
#   1) 只依赖 busybox + OpenWrt 基础工具；不依赖 jq / python / lua / curl。
#   2) 任何函数都不输出完整账号 / encoded / password；日志只出现 counter 与长度。
#   3) 普通配置以 UCI 为唯一人工来源；未迁移的旧现场由 legacy_pending 保留原状。
#   4) 不用 set -e / set -u：单项检查失败只能降级为 warning
#      （router/diagnostics/collect-diag.sh 曾被 set -u 直接打断）。
#   5) 所有内部命令都带 2>/dev/null 且只通过 $(...) 取值，
#      保证内部输出不会漏进调用者 stdout（status.sh 的 stdout 必须是纯 JSON）。
#
# 版本：0.2.0（账号动态派生）
# =============================================================================

SRUN_VER=0.2.0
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
SRUN_CODEC=${SRUN_CODEC:-/usr/libexec/srun/codec.sh}
SRUN_CODEC_PERSIST=${SRUN_CODEC_PERSIST:-$SRUN_ETC/srun/codec.sh}

[ -n "${SRUN_WRAPPER_MARKER:-}" ] || SRUN_WRAPPER_MARKER="Route A: pppd wrapper"

SRUN_ENABLED_FILE=$SRUN_ETC/srun.enabled
SRUN_MANUAL_FILE=$SRUN_ETC/srun.manual
SRUN_REALM_FILE=$SRUN_ETC/srun.realm
SRUN_OFFSET_FILE=$SRUN_ETC/srun.offset
SRUN_ACCOUNT_FILE=$SRUN_ETC/srun.account
SRUN_IDENTITY_FILE=$SRUN_ETC/srun.identity
SRUN_TOKEN_FILE_LEGACY=$SRUN_ETC/srun.token
SRUN_ACCOUNT_MODE_MARKER=$SRUN_ETC/srun/.account-mode

# codec.sh 是唯一编码实现。找不到时下面的 codec 调用会返回非零，
# 由状态/诊断明确报缺失，不会退回旧公式。
[ -f "$SRUN_CODEC" ] && . "$SRUN_CODEC"

# ---- 默认值（必须与 /etc/config/srun 保持一致）-----------------------------
SRUN_DEF_ENABLED=1
SRUN_DEF_ACCOUNT=''
SRUN_DEF_IDENTITY=student
SRUN_DEF_REALM_OVERRIDE=''
SRUN_DEF_AUTODIAL=0
SRUN_DEF_WAIT_SECONDS=900
SRUN_DEF_REQUIRE_TIME=1
SRUN_DEF_LOG_FILE=$SRUN_TMP/srun-pppd.log
SRUN_DEF_WAN_IFACE=wan

# ---- 配置快照（srun_cfg_load 填充；这里先给默认，单独 source 也能用）-------
SRUN_CFG_UCI=0
SRUN_CFG_SOURCE=defaults
SRUN_CFG_ENABLED=$SRUN_DEF_ENABLED
SRUN_CFG_ACCOUNT=$SRUN_DEF_ACCOUNT
SRUN_CFG_IDENTITY=$SRUN_DEF_IDENTITY
SRUN_CFG_REALM_OVERRIDE=$SRUN_DEF_REALM_OVERRIDE
SRUN_CFG_REALM=
SRUN_CFG_MODE=unconfigured
SRUN_CFG_LEGACY_PENDING=0
SRUN_CFG_AUTODIAL=$SRUN_DEF_AUTODIAL
SRUN_CFG_WAIT_SECONDS=$SRUN_DEF_WAIT_SECONDS
SRUN_CFG_REQUIRE_TIME=$SRUN_DEF_REQUIRE_TIME
SRUN_CFG_LOG_FILE=$SRUN_DEF_LOG_FILE
SRUN_CFG_WAN_IFACE=$SRUN_DEF_WAN_IFACE

# wrapper 检查结果（srun_wrapper_state 填充）
SRUN_WRAPPER_INSTALLED=0
SRUN_WRAPPER_HOW=none

# 同一次时间采样在 status/diag 内复用；时间闸门会强制重新采样。
SRUN_TIME_CACHED=0
SRUN_AUTH_DESCRIBED=0
SRUN_AUTH_OK=0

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
# 脱敏（安全要求 5：日志里不出现完整账号 / encoded / CHAP Name）。
# 不依赖“内存里有旧 token”的假设：遇到 {S4} 就把本行剩余部分截掉；
# CHAP Name 含真实 CRLF 时，pcap 文本化会拆成下一行，因此下一行若是
# hex@realm 续行也一并遮掉。
# =============================================================================
srun_redact() {
	printf '%s' "${1:-}" | awk '
		BEGIN { skip = 0 }
		{
			if (skip) {
				if ($0 ~ /^[0-9a-fA-F]+@/) { print "<redacted-continuation>"; skip = 0; next }
				skip = 0
			}
			i = index($0, "{S4}")
			if (i > 0) {
				print substr($0, 1, i - 1) "{S4}<redacted>"
				skip = 1
			} else print $0
		}'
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

# 是否还有尚未确认迁移的旧模型现场。只看旧模型专属痕迹，不看
# /etc/srun.enabled、manual 等新模型也使用的标记。
srun_legacy_pending_detect() {
	[ -n "${SRUN_CFG_ACCOUNT:-}" ] && return 1
	[ -e "$SRUN_ACCOUNT_MODE_MARKER" ] && return 1
	[ -e "$SRUN_TOKEN_FILE_LEGACY" ] && return 0
	[ -e "$SRUN_OFFSET_FILE" ] && return 0
	[ -n "$(srun_uci_get main counter_offset)" ] && return 0
	[ -n "$(srun_uci_get main token_file)" ] && return 0
	return 1
}

srun_cfg_load() {
	local _v _id _ov

	SRUN_AUTH_DESCRIBED=0
	SRUN_TIME_CACHED=0
	SRUN_CFG_UCI=0
	SRUN_CFG_SOURCE=defaults
	if [ -f "$SRUN_UCI_FILE" ] && srun_have uci && uci -q get "$SRUN_UCI_NAME.main" >/dev/null 2>&1; then
		SRUN_CFG_UCI=1
		SRUN_CFG_SOURCE=uci
	elif [ -e "$SRUN_ACCOUNT_FILE" ] || [ -e "$SRUN_TOKEN_FILE_LEGACY" ] || [ -e "$SRUN_OFFSET_FILE" ]; then
		SRUN_CFG_SOURCE=legacy
	fi

	# enabled：UCI 优先；纯旧部署则按 /etc/srun.enabled 文件
	if [ "$SRUN_CFG_UCI" = 1 ]; then
		SRUN_CFG_ENABLED=$(srun_bool01 "$(srun_cfg enabled "$SRUN_DEF_ENABLED")")
	else
		if [ -f "$SRUN_ENABLED_FILE" ]; then SRUN_CFG_ENABLED=1; else SRUN_CFG_ENABLED=0; fi
	fi

	# account 是唯一的新模型账号来源；UCI 不可用时才兼容从运行期快照读取。
	if [ "$SRUN_CFG_UCI" = 1 ]; then
		SRUN_CFG_ACCOUNT=$(srun_uci_get main account)
		_id=$(srun_uci_get main identity)
		_ov=$(srun_uci_get main realm_override)
	else
		SRUN_CFG_ACCOUNT=$(cat "$SRUN_ACCOUNT_FILE" 2>/dev/null)
		_id=$(srun_runtime_get "$SRUN_IDENTITY_FILE")
		_ov=''
	fi
	SRUN_CFG_IDENTITY=$(srun_trim "$_id")
	[ -n "$SRUN_CFG_IDENTITY" ] || SRUN_CFG_IDENTITY=$SRUN_DEF_IDENTITY
	SRUN_CFG_REALM_OVERRIDE=$(srun_trim "$_ov")

	SRUN_CFG_MODE=unconfigured
	SRUN_CFG_LEGACY_PENDING=0
	if [ -n "$SRUN_CFG_ACCOUNT" ]; then
		SRUN_CFG_MODE=account
	elif srun_legacy_pending_detect; then
		SRUN_CFG_MODE=legacy
		SRUN_CFG_LEGACY_PENDING=1
	fi

	# 有效 realm 只由共享 codec 解析。legacy 模式仍显示旧 realm（仅供状态/兼容项），
	# 但不参与新 Name 生成，也不会回退成任何新编码公式。
	if [ "$SRUN_CFG_MODE" = legacy ]; then
		_v=$(srun_runtime_get "$SRUN_REALM_FILE")
		[ -n "$_v" ] || _v=$(srun_uci_get main realm)
		[ -n "$_v" ] || _v=$(srun_codec_identity_realm student 2>/dev/null)
		SRUN_CFG_REALM=$(srun_trim "$_v")
	else
		SRUN_CFG_REALM=$(srun_codec_resolve_realm "$SRUN_CFG_IDENTITY" "$SRUN_CFG_REALM_OVERRIDE" 2>/dev/null)
	fi

	# autodial：UCI 优先；旧部署由 /etc/srun.manual 反推（存在=手动）
	if [ "$SRUN_CFG_UCI" = 1 ]; then
		SRUN_CFG_AUTODIAL=$(srun_bool01 "$(srun_cfg autodial "$SRUN_DEF_AUTODIAL")")
	elif [ -f "$SRUN_MANUAL_FILE" ]; then
		SRUN_CFG_AUTODIAL=0
	else
		SRUN_CFG_AUTODIAL=$(srun_bool01 "$SRUN_DEF_AUTODIAL")
	fi

	SRUN_CFG_REQUIRE_TIME=$(srun_bool01 "$(srun_cfg require_time "$SRUN_DEF_REQUIRE_TIME")")
	SRUN_CFG_WAIT_SECONDS=$(srun_cfg wait_seconds "$SRUN_DEF_WAIT_SECONDS")
	SRUN_CFG_LOG_FILE=$(srun_cfg log_file "$SRUN_DEF_LOG_FILE")
	SRUN_CFG_WAN_IFACE=$(srun_cfg wan_iface "$SRUN_DEF_WAN_IFACE")

	srun_is_num "$SRUN_CFG_WAIT_SECONDS" || SRUN_CFG_WAIT_SECONDS=$SRUN_DEF_WAIT_SECONDS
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
# 时间 / 账号派生摘要（计算全部委托 codec.sh；这里只缓存一次采样）
# =============================================================================
srun_time_sample() {
	[ "${SRUN_TIME_CACHED:-0}" = 1 ] && return 0
	srun_codec_time_sample || return 1
	SRUN_TIME_CACHED=1
	return 0
}

# 对时闸门必须重新采样，否则 init 的等待循环会永远读同一个旧时间。
srun_time_resample() {
	SRUN_TIME_CACHED=0
	SRUN_AUTH_DESCRIBED=0
	srun_time_sample
}

srun_year() { srun_time_sample || return 1; printf '%s' "${SRUN_CODEC_NOW_YEAR:-}"; }
srun_now_ts() { srun_time_sample || return 1; printf '%s' "${SRUN_CODEC_NOW_TS:-}"; }
srun_epoch() { srun_time_sample || return 1; printf '%s' "${SRUN_CODEC_NOW_EPOCH:-}"; }

# 基于当前缓存采样检查完整日期、数值范围和 epoch 下限（不只比较年份）。
srun_time_ok_current() {
	[ "${SRUN_TIME_CACHED:-0}" = 1 ] || return 1
	srun_codec_time_ok
}

# 系统时间是否可信（无 RTC 的板子冷启动时 year 会是 1970/2024）。
# 每次调用都重新采样，保证等待对时的循环能观察到时间变化。
srun_time_ok() {
	srun_time_resample || return 1
	srun_time_ok_current
}

# 一天中的秒数：只从 codec 的同一快照取，不再次调用 date。
srun_sod() {
	srun_time_sample || return 1
	printf '%s' "$(( ${SRUN_CODEC_NOW_H:-0} * 3600 + ${SRUN_CODEC_NOW_M:-0} * 60 + ${SRUN_CODEC_NOW_S:-0} ))"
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

# 新模型当前 Name 的动态摘要。只写长度与 counter，绝不写账号/encoded/Name。
# 成功时设置：OK BYTE_SUM COUNTER COUNTER_LEN ENCODED_LEN NAME_LEN EXPECTED_LEN
srun_auth_describe() {
	local _d
	if [ "${SRUN_AUTH_DESCRIBED:-0}" = 1 ]; then
		[ "$SRUN_AUTH_OK" = 1 ]
		return $?
	fi
	SRUN_AUTH_DESCRIBED=1
	SRUN_AUTH_OK=0
	SRUN_AUTH_REASON=""
	SRUN_AUTH_BYTE_SUM=""
	SRUN_AUTH_COUNTER=""
	SRUN_AUTH_COUNTER_LEN=""
	SRUN_AUTH_ENCODED_LEN=""
	SRUN_AUTH_NAME_LEN=""
	SRUN_AUTH_EXPECTED_LEN=""
	if [ "$SRUN_CFG_MODE" != account ]; then
		SRUN_AUTH_REASON="尚未完成账号配置/旧配置迁移"
		return 1
	fi
	if [ -z "$SRUN_CFG_ACCOUNT" ]; then
		SRUN_AUTH_REASON="原始账号为空"
		return 1
	fi
	if [ -z "$SRUN_CFG_REALM" ]; then
		SRUN_AUTH_REASON="identity 或 realm_override 解析出的 realm 非法"
		return 1
	fi
	srun_time_sample || {
		SRUN_AUTH_REASON="无法取得本地时间样本"
		return 1
	}
	_d=$(srun_codec_describe "$SRUN_CFG_ACCOUNT" "$SRUN_CFG_REALM" \
		"${SRUN_CODEC_NOW_H:-}" "${SRUN_CODEC_NOW_M:-}" "${SRUN_CODEC_NOW_S:-}" 2>/dev/null) || {
		if ! srun_codec_account_ok "$SRUN_CFG_ACCOUNT"; then
			SRUN_AUTH_REASON="原始账号本地部分含非法字符（不允许空白、控制字符、@、# 或非 ASCII）"
		elif ! srun_codec_realm_ok "$SRUN_CFG_REALM"; then
			SRUN_AUTH_REASON="identity 或 realm_override 解析出的 realm 非法"
		else
			SRUN_AUTH_REASON="账号编码器拒绝了当前输入或时间样本"
		fi
		return 1
	}
	set -- $_d
	SRUN_AUTH_BYTE_SUM=$1
	SRUN_AUTH_COUNTER=$2
	SRUN_AUTH_COUNTER_LEN=$3
	SRUN_AUTH_ENCODED_LEN=$4
	SRUN_AUTH_NAME_LEN=$5
	SRUN_AUTH_EXPECTED_LEN=$6
	SRUN_AUTH_OK=1
	return 0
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
		if grep -qF 'srun_codec_build_name' "$SRUN_PPPD" 2>/dev/null; then
			SRUN_WRAPPER_HOW=marker
		else
			# 未迁移时这是正常的旧 wrapper；account 模型下必须被替换。
			SRUN_WRAPPER_HOW=legacy-marker
		fi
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
# 校验：每行一条纯文本问题（不含 token / 完整账号 / encoded）。
# diag.sh 复用同一套判断。
# =============================================================================
srun_validate() {
	local _m

	if [ "$SRUN_CFG_MODE" = legacy ]; then
		printf '%s\n' "检测到旧 token/offset 配置：当前仍走旧 wrapper，尚未确认迁移；新账号模型未启用"
	elif [ "$SRUN_CFG_MODE" = account ]; then
		if srun_auth_describe; then
			:
		else
			printf '%s\n' "账号/身份配置不可用：$SRUN_AUTH_REASON"
		fi
		_m=$(srun_file_mode "$SRUN_ACCOUNT_FILE")
		if [ -n "$_m" ] && [ "$_m" != 600 ]; then
			printf '%s\n' "账号运行期文件权限是 $_m，应为 600（chmod 600 $SRUN_ACCOUNT_FILE）"
		fi
	else
		printf '%s\n' "原始账号尚未配置：在「配置」页填写账号并选择身份（或确认迁移旧配置）"
	fi

	if [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
		case "$SRUN_WRAPPER_HOW" in
			missing) printf '%s\n' "$SRUN_PPPD 不存在：ppp 包可能未安装" ;;
			plain) printf '%s\n' "$SRUN_PPPD 是原版 pppd，wrapper 未安装：Name 不会被改写，认证必然失败（需要一键自愈）" ;;
			*) printf '%s\n' "$SRUN_PPPD 已被覆盖且不是本项目的 wrapper：需要一键自愈（原版仍应在 $SRUN_PPPD_REAL）" ;;
			esac
	fi
	if [ "$SRUN_CFG_MODE" = account ] && [ "$SRUN_WRAPPER_HOW" = legacy-marker ]; then
		printf '%s\n' "当前仍安装着旧 token 模型的 wrapper：账号模型需要新版 wrapper（执行一键自愈或 apply）"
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

	if [ "$SRUN_CFG_LOG_FILE" != "$SRUN_DEF_LOG_FILE" ]; then
		printf '%s\n' "log_file=$SRUN_CFG_LOG_FILE 与 wrapper 固定写入的 $SRUN_DEF_LOG_FILE 不同：当前 wrapper 不认这个选项"
	fi

	return 0
}

# =============================================================================
# apply 差异：UCI 期望值 vs 运行期文件（apply.sh 让两者一致）
# =============================================================================
srun_apply_reasons() {
	local _rt _ra _ri
	[ "$SRUN_CFG_UCI" = 1 ] || return 0
	# legacy_pending 是有意保持旧路径，不能提示成“需要 apply”去切新 wrapper。
	[ "$SRUN_CFG_MODE" = legacy ] && return 0

	if [ "$SRUN_CFG_MODE" = account ]; then
		_ra=$(cat "$SRUN_ACCOUNT_FILE" 2>/dev/null)
		if [ "$_ra" != "$SRUN_CFG_ACCOUNT" ]; then
			printf '%s\n' "运行期 $SRUN_ACCOUNT_FILE 与 UCI account 不一致（内容不显示）"
		fi
		_ri=$(srun_runtime_get "$SRUN_IDENTITY_FILE")
		if [ "$_ri" != "$SRUN_CFG_IDENTITY" ]; then
			printf '%s\n' "运行期 $SRUN_IDENTITY_FILE=${_ri:-<不存在>} 与 UCI identity=$SRUN_CFG_IDENTITY 不一致"
		fi
		[ -e "$SRUN_ACCOUNT_MODE_MARKER" ] || printf '%s\n' "缺少账号模型标记 $SRUN_ACCOUNT_MODE_MARKER（需要 apply）"
	elif [ -e "$SRUN_ACCOUNT_FILE" ] || [ -e "$SRUN_IDENTITY_FILE" ]; then
		printf '%s\n' "UCI 没有账号但仍有运行期账号文件；需要 apply 清理旧快照"
	fi

	_rt=$(srun_runtime_get "$SRUN_REALM_FILE")
	if [ "$_rt" != "$SRUN_CFG_REALM" ]; then
		printf '%s\n' "运行期 $SRUN_REALM_FILE=${_rt:-<不存在>} 与 UCI realm=$SRUN_CFG_REALM 不一致"
	fi
	return 0
}
