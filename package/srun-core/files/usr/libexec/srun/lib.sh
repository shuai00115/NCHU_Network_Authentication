#!/bin/sh
# =============================================================================
# lib.sh -- srun 后端公共函数库（srun-core 的唯一实现点）
#
# 被 status.sh / apply.sh / dial.sh / hangup.sh / diag.sh source。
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
# 版本：0.2.1（稳定性修复版）
# =============================================================================

SRUN_VER=0.2.1
SRUN_UCI_NAME=srun

# ---- 路径常量（可用环境变量覆盖：仅用于离线测试与打包适配）------------------
SRUN_ETC=${SRUN_ETC:-/etc}
SRUN_TMP=${SRUN_TMP:-/tmp}
SRUN_UCI_FILE=${SRUN_UCI_FILE:-$SRUN_ETC/config/srun}
SRUN_NETWORK_UCI_FILE=${SRUN_NETWORK_UCI_FILE:-$SRUN_ETC/config/network}
SRUN_DHCP_UCI_FILE=${SRUN_DHCP_UCI_FILE:-$SRUN_ETC/config/dhcp}
SRUN_UCI_DELTA_DIR=${SRUN_UCI_DELTA_DIR:-/tmp/.uci}
SRUN_DNSMASQ_INIT=${SRUN_DNSMASQ_INIT:-/etc/init.d/dnsmasq}
SRUN_PPPD=${SRUN_PPPD:-/usr/sbin/pppd}
SRUN_PPPD_REAL=${SRUN_PPPD_REAL:-/usr/sbin/pppd.real}
SRUN_PPPD_PLUGIN_DIR=${SRUN_PPPD_PLUGIN_DIR:-/usr/lib/pppd}
SRUN_WRAPPER_SRC_MAIN=${SRUN_WRAPPER_SRC_MAIN:-$SRUN_ETC/srun/pppd-wrapper.sh}
SRUN_WRAPPER_SRC_PKG=${SRUN_WRAPPER_SRC_PKG:-/usr/share/srun/pppd-wrapper.sh}
SRUN_INITD=${SRUN_INITD:-/etc/init.d/srun}
SRUN_CODEC=${SRUN_CODEC:-/usr/libexec/srun/codec.sh}
SRUN_CODEC_PERSIST=${SRUN_CODEC_PERSIST:-$SRUN_ETC/srun/codec.sh}
SRUN_WAN_IFACE_FILE=${SRUN_WAN_IFACE_FILE:-$SRUN_ETC/srun.wan-iface}
SRUN_LOG_FILE_RUNTIME=${SRUN_LOG_FILE_RUNTIME:-$SRUN_ETC/srun.log-file}
SRUN_DNS_MANAGED_FILE=${SRUN_DNS_MANAGED_FILE:-$SRUN_ETC/srun/rebind-managed}
SRUN_LOCK_DIR=${SRUN_LOCK_DIR:-$SRUN_TMP/srun.lock}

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
SRUN_DEF_ENABLED=0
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
SRUN_CFG_ACTIVE=0
SRUN_CFG_REBIND_WHITELIST=1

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
# 互斥与原子文件操作（BusyBox ash；不依赖 flock）
# =============================================================================
# 用 mkdir 的原子性做 mutex，锁内写 pid。进程被 kill -9 或断电后，
# 下一次操作会发现 pid 已不存在并回收锁；空锁只在本进程等到第 3 次才回收，
# 避免两个进程刚创建锁目录、还没写入 pid 时互相误删。
srun_lock_acquire() {
	local _wait _i _owner _pidfile _v
	[ "${SRUN_LOCK_HELD:-0}" = 1 ] && return 0
	_wait=${SRUN_LOCK_WAIT:-5}
	srun_is_num "$_wait" || _wait=5
	_i=0
	_pidfile="$SRUN_LOCK_DIR/pid"
	while ! mkdir "$SRUN_LOCK_DIR" 2>/dev/null; do
		_owner=$(cat "$_pidfile" 2>/dev/null)
		if [ -n "$_owner" ] && srun_is_num "$_owner" && ! kill -0 "$_owner" 2>/dev/null; then
			rm -rf "$SRUN_LOCK_DIR" 2>/dev/null
			continue
		fi
		if [ ! -f "$_pidfile" ] && [ "$_i" -ge 2 ]; then
			rm -rf "$SRUN_LOCK_DIR" 2>/dev/null
			continue
		fi
		[ "$_i" -ge "$_wait" ] && return 2
		_i=$((_i + 1))
		sleep 1
	done
	printf '%s\n' "$$" > "$_pidfile" 2>/dev/null || { rm -rf "$SRUN_LOCK_DIR" 2>/dev/null; return 2; }
	SRUN_LOCK_HELD=1
	return 0
}

srun_lock_release() {
	local _owner
	[ "${SRUN_LOCK_HELD:-0}" = 1 ] || return 0
	_owner=$(cat "$SRUN_LOCK_DIR/pid" 2>/dev/null)
	[ "$_owner" = "$$" ] && rm -rf "$SRUN_LOCK_DIR" 2>/dev/null
	SRUN_LOCK_HELD=0
	return 0
}

# 同目录临时文件 + 内容校验 + chmod + mv。任何一步失败都返回非零并清理临时文件。
srun_atomic_copy() {
	local _src _dst _mode _dir _tmp _n=0 _err
	_src=${1:-}; _dst=${2:-}; _mode=${3:-600}
	[ -n "$_src" ] && [ -n "$_dst" ] || return 1
	[ -f "$_src" ] || { srun_err "原子复制：源文件不存在 $_src"; return 1; }
	_dir=${_dst%/*}
	[ "$_dir" = "$_dst" ] && _dir=.
	mkdir -p "$_dir" 2>/dev/null || { srun_err "原子复制：无法创建目录 $_dir"; return 1; }
	while :; do
		_tmp="$_dst.srun-tmp.$$${_n:+.$_n}"
		[ ! -e "$_tmp" ] && break
		_n=$((_n + 1))
		[ "$_n" -lt 100 ] || return 1
	done
	if ! ( umask 077; cp "$_src" "$_tmp" ) 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null; srun_err "原子复制：cp 失败 $_dst"; return 1
	fi
	if ! cmp -s "$_src" "$_tmp" 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null; srun_err "原子复制：完整性校验失败 $_dst"; return 1
	fi
	if ! chmod "$_mode" "$_tmp" 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null; srun_err "原子复制：chmod 失败 $_dst"; return 1
	fi
	# 发布配置副本前最后复核原文件和独立的命令行暂存。
	if [ -n "${4:-}" ] && { ! cmp -s "$4" "$_dst" || [ -s "$SRUN_UCI_DELTA_DIR/$5" ]; }; then
		rm -f "$_tmp"
		return 2
	fi
	if ! mv -f "$_tmp" "$_dst" 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null; srun_err "原子复制：mv 失败 $_dst"; return 1
	fi
	return 0
}

# 写单行（或小段）文本，初始权限就由 umask 限制为 0600，再显式 chmod。
srun_atomic_write() {
	local _dst _mode _text _dir _tmp _n=0 _back _cur
	_dst=${1:-}; _mode=${2:-600}; _text=${3:-}
	[ -n "$_dst" ] || return 1
	_dir=${_dst%/*}
	[ "$_dir" = "$_dst" ] && _dir=.
	mkdir -p "$_dir" 2>/dev/null || { srun_err "原子写入：无法创建目录 $_dir"; return 1; }
	while :; do
		_tmp="$_dst.srun-tmp.$$${_n:+.$_n}"
		[ ! -e "$_tmp" ] && break
		_n=$((_n + 1))
		[ "$_n" -lt 100 ] || return 1
	done
	if ! ( umask 077; printf '%s\n' "$_text" > "$_tmp" ) 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null; srun_err "原子写入：写临时文件失败 $_dst"; return 1
	fi
	_cur=$(tr -d '\r\n' < "$_tmp" 2>/dev/null)
	if [ "$_cur" != "$_text" ]; then
		rm -f "$_tmp" 2>/dev/null; srun_err "原子写入：内容校验失败 $_dst"; return 1
	fi
	if ! chmod "$_mode" "$_tmp" 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null; srun_err "原子写入：chmod 失败 $_dst"; return 1
	fi
	if ! mv -f "$_tmp" "$_dst" 2>/dev/null; then
		rm -f "$_tmp" 2>/dev/null; srun_err "原子写入：mv 失败 $_dst"; return 1
	fi
	return 0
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
# 表单的变更只进入本次操作的独立 UCI 暂存目录。
# -t 仍可能查找默认 delta。使用独立配置副本和临时包名，避免混入原包的暂存。
srun_private_begin() {
	local _dir _pkg _src
	_dir=$1; _pkg=$2; _src=$3
	[ -f "$_src" ] && [ ! -L "$_src" ] && [ ! -s "$SRUN_UCI_DELTA_DIR/$_pkg" ] &&
		mkdir -p "$_dir/conf" "$_dir/delta" &&
		cp "$_src" "$_dir/before_$_pkg" &&
		cp "$_dir/before_$_pkg" "$_dir/conf/txn$$_$_pkg"
}

srun_private_uci() {
	local _dir
	_dir=$1; shift
	[ "$1" != -q ] || shift
	uci -c "$_dir/conf" -t "$_dir/delta" -q "$1" "txn$$_$2"
}

srun_private_publish() {
	local _dir _pkg _dest _mode
	_dir=$1; _pkg=$2; _dest=$3; _mode=$4
	srun_private_uci "$_dir" commit "$_pkg" >/dev/null 2>&1 || return 1
	srun_atomic_copy "$_dir/conf/txn$$_$_pkg" "$_dest" "$_mode" "$_dir/before_$_pkg" "$_pkg"
}

SRUN_FORM_STAGE=''
srun_config_uci() {
	if [ -n "$SRUN_FORM_STAGE" ]; then
		srun_private_uci "$SRUN_FORM_STAGE" "$@"
	else
		uci "$@"
	fi
}

srun_uci_get() {
	srun_have uci || { printf ''; return 1; }
	srun_config_uci -q get "$SRUN_UCI_NAME.$1.$2" 2>/dev/null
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
	if [ -f "$SRUN_UCI_FILE" ] && srun_have uci && srun_config_uci -q get "$SRUN_UCI_NAME.main" >/dev/null 2>&1; then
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
	SRUN_CFG_REBIND_WHITELIST=$(srun_bool01 "$(srun_compat_get rebind_whitelist 1)")

	[ "$SRUN_FORM_STAGE" ] || srun_is_num "$SRUN_CFG_WAIT_SECONDS" || SRUN_CFG_WAIT_SECONDS=$SRUN_DEF_WAIT_SECONDS

	# 有效接管状态：enabled=1 且账号/身份/接口配置可用时才创建 enabled 标记。
	# legacy_pending 保持原有旧链路判断，不能因为新默认值 0 意外断掉升级用户。
	SRUN_CFG_ACTIVE=0
	if [ "$SRUN_CFG_ENABLED" = 1 ]; then
		if [ "$SRUN_CFG_MODE" = account ]; then
			if srun_codec_account_ok "$SRUN_CFG_ACCOUNT" && srun_codec_realm_ok "$SRUN_CFG_REALM"; then
				SRUN_CFG_ACTIVE=1
			fi
		elif [ "$SRUN_CFG_MODE" = legacy ]; then
			SRUN_CFG_ACTIVE=1
		fi
	fi
	return 0
}

# =============================================================================
# WAN 接口校验（network.<iface> 必须存在且 proto=pppoe）
# =============================================================================
# 只验证 UCI 语义。pppd 的 ipparam 就是 network 接口名（OpenWrt 21.02.7
# package/network/services/ppp/files/ppp.sh 的 ppp_generic_setup：
#   proto_run_command "$config" /usr/sbin/pppd nodetach ipparam "$config" ...
# ），因此 wrapper 以 ipparam 做精确匹配，不再影响其它 PPP/PPPoE/VPN。
srun_iface_name_ok() {
	local _v
	_v=${1:-}
	[ -n "$_v" ] || return 1
	[ "${#_v}" -le 32 ] || return 1
	case "$_v" in
		[A-Za-z0-9]*) : ;;
		*) return 1 ;;
	esac
	case "$_v" in
		*[!A-Za-z0-9_.-]*) return 1 ;;
	esac
	return 0
}

# 结果：SRUN_IFACE_CHECK_OK(0/1) SRUN_IFACE_CHECK_CODE SRUN_IFACE_CHECK_MSG
#       SRUN_IFACE_CHECK_EXISTS(0/1) SRUN_IFACE_CHECK_PROTO
srun_iface_check() {
	local _i _section _proto
	_i=${1:-$SRUN_CFG_WAN_IFACE}
	SRUN_IFACE_CHECK_OK=0
	SRUN_IFACE_CHECK_CODE=CONFIG_INVALID
	SRUN_IFACE_CHECK_MSG=""
	SRUN_IFACE_CHECK_EXISTS=0
	SRUN_IFACE_CHECK_PROTO=""
	if ! srun_iface_name_ok "$_i"; then
		SRUN_IFACE_CHECK_CODE=CONFIG_INVALID
		SRUN_IFACE_CHECK_MSG="WAN 接口名非法：只能使用字母/数字/下划线/连字符/点，且以字母或数字开头（最多 32 字符）"
		return 1
	fi
	if ! srun_have uci; then
		SRUN_IFACE_CHECK_CODE=DEPENDENCY_MISSING
		SRUN_IFACE_CHECK_MSG="找不到 uci，无法验证 WAN 接口 $_i"
		return 1
	fi
	if ! _section=$(uci -q get "network.$_i" 2>/dev/null) || [ "$_section" != interface ]; then
		SRUN_IFACE_CHECK_CODE=IFACE_NOT_FOUND
		SRUN_IFACE_CHECK_MSG="WAN 接口不存在：/etc/config/network 中没有 network.$_i"
		return 1
	fi
	SRUN_IFACE_CHECK_EXISTS=1
	_proto=$(uci -q get "network.$_i.proto" 2>/dev/null)
	SRUN_IFACE_CHECK_PROTO=$_proto
	if [ "$_proto" != pppoe ]; then
		SRUN_IFACE_CHECK_CODE=IFACE_NOT_PPPOE
		SRUN_IFACE_CHECK_MSG="WAN 接口 $_i 的 proto=${_proto:-<空>}，不是 pppoe；本插件只接管明确选择的 PPPoE 接口"
		return 1
	fi
	SRUN_IFACE_CHECK_OK=1
	SRUN_IFACE_CHECK_CODE=OK
	SRUN_IFACE_CHECK_MSG=""
	return 0
}

# DNS 重绑定白名单的「自动维护范围」：只允许校园官方域 nchu.edu.cn。
# 不接受任意 realm_override 直接当白名单（例如 evil.example 或 tmp），
# 也不会写入 realm 本身，而是写入覆盖其子域的官方根域。
srun_rebind_candidate() {
	local _r
	_r=$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')
	case "$_r" in
		nchu.edu.cn|*.nchu.edu.cn) printf '%s' 'nchu.edu.cn'; return 0 ;;
	esac
	return 1
}

# 仅操作单个固定域名。用私有暂存区，不移动或提交别人的 dhcp 变更。
# 参数为 1 时确保存在，0 时仅清理本插件添加的条目。
srun_sync_dns() {
	local _want _domains _cmd _delta _domain _rc
	_want=$1
	_domain=nchu.edu.cn
	SRUN_DNS_CHANGE=''
	SRUN_DNS_WARNING=''
	if [ "$_want" != 1 ]; then
		[ -f "$SRUN_DNS_MANAGED_FILE" ] || return 0
		if [ "$(srun_runtime_get "$SRUN_DNS_MANAGED_FILE")" != "$_domain" ]; then
			SRUN_DNS_WARNING="DNS 白名单记录异常，未删除条目"
			return 1
		fi
	fi
	if [ -s "$SRUN_UCI_DELTA_DIR/dhcp" ]; then
		SRUN_DNS_WARNING="有待处理的 dhcp 暂存，未修改 DNS 白名单"
		return 1
	fi
	_delta=$(mktemp -d "$SRUN_TMP/srun-dns.XXXXXX") || { SRUN_DNS_WARNING="无法创建 DNS 暂存目录"; return 1; }
	if ! srun_private_begin "$_delta" dhcp "$SRUN_DHCP_UCI_FILE"; then
		rm -rf "$_delta"
		SRUN_DNS_WARNING="无法读取独立的 DHCP 配置，未修改 DNS 白名单"
		return 1
	fi
	_domains=$(srun_private_uci "$_delta" get 'dhcp.@dnsmasq[0].rebind_domain')
	case " $_domains " in
		*" $_domain "*)
			if [ "$_want" = 1 ]; then rm -rf "$_delta"; return 0; fi
			_cmd=del_list ;;
		*)
			if [ "$_want" != 1 ]; then
				rm -rf "$_delta"
				rm -f "$SRUN_DNS_MANAGED_FILE" || { SRUN_DNS_WARNING="清理 DNS 记录失败"; return 1; }
				return 0
			fi
			_cmd=add_list ;;
	esac
	_rc=0
	srun_private_uci "$_delta" "$_cmd" "dhcp.@dnsmasq[0].rebind_domain=$_domain" >/dev/null 2>&1 &&
		srun_private_publish "$_delta" dhcp "$SRUN_DHCP_UCI_FILE" "$(srun_file_mode "$SRUN_DHCP_UCI_FILE")" || _rc=1
	rm -rf "$_delta"
	if [ "$_rc" != 0 ]; then
		SRUN_DNS_WARNING="DNS 白名单变更或 uci commit dhcp 失败，认证配置不受影响"
		return 1
	fi
	if [ "$_want" = 1 ]; then
		SRUN_DNS_CHANGE="DNS 白名单：添加 $_domain"
		srun_atomic_write "$SRUN_DNS_MANAGED_FILE" 600 "$_domain" ||
			SRUN_DNS_WARNING="未能记录新增 DNS 条目，请人工核对"
	else
		SRUN_DNS_CHANGE="DNS 白名单：清理插件维护的条目"
		rm -f "$SRUN_DNS_MANAGED_FILE" || SRUN_DNS_WARNING="清理 DNS 记录失败"
	fi
	if ! "$SRUN_DNSMASQ_INIT" reload >/dev/null 2>&1; then
		SRUN_DNS_WARNING="$SRUN_DNS_WARNING DNS 已保存，dnsmasq 重载失败，请手动检查"
	fi
	return 0
}

# 保存/应用前对 UCI 待应用值做完整校验（在永久 commit 之前调用）。
# 结果：SRUN_CFG_VALID_OK(0/1) SRUN_CFG_VALID_CODE SRUN_CFG_VALID_MSG
srun_cfg_validate() {
	local _v
	SRUN_CFG_VALID_OK=0
	SRUN_CFG_VALID_CODE=CONFIG_INVALID
	SRUN_CFG_VALID_MSG=""

	# 布尔开关只允许常见写法，避免拼错后静默当作 0 把原有在线配置改掉。
	for _v in enabled autodial require_time; do
		_bool=$(srun_uci_get main "$_v")
		case "$_bool" in
			''|0|1|true|false|yes|no|on|off) : ;;
			*)
				SRUN_CFG_VALID_MSG="配置项 $_v 的布尔值非法（只允许 0/1）"
				return 1
				;;
		esac
	done
	_bool=$(srun_uci_get compat rebind_whitelist)
	case "$_bool" in
		''|0|1|true|false|yes|no|on|off) : ;;
		*)
			SRUN_CFG_VALID_MSG="配置项 rebind_whitelist 的布尔值非法（只允许 0/1）"
			return 1
			;;
	esac

	case "$SRUN_CFG_IDENTITY" in
		student|teacher|other) : ;;
		*)
			SRUN_CFG_VALID_MSG="identity 只能是 student / teacher / other"
			return 1
			;;
	esac
	if ! srun_codec_realm_ok "$SRUN_CFG_REALM"; then
		SRUN_CFG_VALID_MSG="identity 或 realm_override 解析出的 realm 非法"
		return 1
	fi
	if [ -n "$SRUN_CFG_REALM_OVERRIDE" ] && ! srun_codec_realm_ok "$SRUN_CFG_REALM_OVERRIDE"; then
		SRUN_CFG_VALID_MSG="realm_override 格式非法"
		return 1
	fi

	if ! srun_is_num "$SRUN_CFG_WAIT_SECONDS" || [ "$SRUN_CFG_WAIT_SECONDS" -gt 3600 ] 2>/dev/null; then
		SRUN_CFG_VALID_MSG="wait_seconds 必须是 0..3600 的整数"
		return 1
	fi
	if [ -z "$SRUN_CFG_LOG_FILE" ]; then
		SRUN_CFG_VALID_MSG="log_file 不能为空"
		return 1
	fi

	if ! srun_iface_name_ok "$SRUN_CFG_WAN_IFACE"; then
		SRUN_CFG_VALID_MSG="WAN 接口名非法（只允许字母/数字/下划线/连字符/点）"
		return 1
	fi

	if [ -n "$SRUN_CFG_ACCOUNT" ]; then
		if ! srun_codec_account_ok "$SRUN_CFG_ACCOUNT"; then
			SRUN_CFG_VALID_MSG="原始账号本地部分为空或含非法字符（不显示内容）"
			return 1
		fi
		if ! srun_codec_build_name "$SRUN_CFG_ACCOUNT" "$SRUN_CFG_REALM" 23 59 59 >/dev/null 2>&1; then
			SRUN_CFG_VALID_MSG="账号/身份组合超出 CHAP Name 可承载边界或无法编码"
			return 1
		fi
	fi

	# 接口是否存在、是否 pppoe 只在打算实际启用时才是硬性要求。
	# 停用/清空账号时仍允许保存（否则接口被删后将无法停用并恢复原网络）。
	if [ "$SRUN_CFG_ENABLED" = 1 ] && [ -n "$SRUN_CFG_ACCOUNT" ]; then
		if ! srun_iface_check "$SRUN_CFG_WAN_IFACE"; then
			SRUN_CFG_VALID_CODE=$SRUN_IFACE_CHECK_CODE
			SRUN_CFG_VALID_MSG=$SRUN_IFACE_CHECK_MSG
			return 1
		fi
	fi

	if [ ! -f "$SRUN_CODEC" ]; then
		SRUN_CFG_VALID_CODE=DEPENDENCY_MISSING
		SRUN_CFG_VALID_MSG="找不到共享 codec：$SRUN_CODEC"
		return 1
	fi

	SRUN_CFG_VALID_OK=1
	SRUN_CFG_VALID_CODE=OK
	return 0
}

# 拨号前置闸门（dial.sh / redial.sh 共用；失败时设置 code 与可展示的 message）。
# 不做任何修改；time 检查每次重新采样。
# 切断旧会话前先验证管理范围；停用、未配置及尚未下发的接口不允许操作。
srun_target_ready() {
	SRUN_DIAL_GATE_CODE=NOT_MANAGED
	SRUN_DIAL_GATE_MSG="当前未管理此接口，已保留原连接"
	[ "$SRUN_CFG_ACTIVE" = 1 ] && [ -f "$SRUN_ENABLED_FILE" ] || return 1
	if ! srun_iface_check "$SRUN_CFG_WAN_IFACE"; then
		SRUN_DIAL_GATE_CODE=$SRUN_IFACE_CHECK_CODE
		SRUN_DIAL_GATE_MSG=$SRUN_IFACE_CHECK_MSG
		return 1
	fi
	srun_wrapper_state || return 1
	[ -x "$SRUN_PPPD" ] || return 1
	case "$SRUN_CFG_MODE:$SRUN_WRAPPER_HOW" in
		legacy:legacy-marker) [ "$SRUN_CFG_WAN_IFACE" = wan ] && [ -s "$SRUN_TOKEN_FILE_LEGACY" ] ;;
		account:marker|account:identical)
			[ "$(srun_runtime_get "$SRUN_WAN_IFACE_FILE")" = "$SRUN_CFG_WAN_IFACE" ] ;;
		*) return 1 ;;
	esac
}

srun_redial_ready() {
	srun_target_ready || return 1
	SRUN_DIAL_GATE_CODE=CONFIG_INVALID
	if [ -s "$SRUN_UCI_DELTA_DIR/network" ] || [ -s "$SRUN_UCI_DELTA_DIR/srun" ]; then
		SRUN_DIAL_GATE_MSG="存在未提交的配置，请先核对再重拨"
		return 1
	fi
	if [ "$SRUN_CFG_MODE" = account ] && [ -n "$(srun_apply_reasons)" ]; then
		SRUN_DIAL_GATE_MSG="配置与运行期文件不一致，请先保存或自愈。未断开原连接"
		return 1
	fi
	if [ -z "$(uci -q get "network.$SRUN_CFG_WAN_IFACE.password" 2>/dev/null)" ]; then
		SRUN_DIAL_GATE_MSG="目标接口未配置宽带密码，未断开原连接"
		return 1
	fi
	if ! srun_pppd_probe "$SRUN_PPPD_REAL"; then
		SRUN_DIAL_GATE_CODE=PPPD_BACKUP_INVALID
		SRUN_DIAL_GATE_MSG="原版 pppd 不可用，未断开原连接"
		return 1
	fi
	if [ "$SRUN_CFG_MODE" = account ] && ! srun_time_ok; then
		SRUN_DIAL_GATE_CODE=TIME_NOT_READY
		SRUN_DIAL_GATE_MSG="时间不符合 wrapper 的最低要求，未断开原连接"
		return 1
	fi
	return 0
}

srun_dial_prereq() {
	SRUN_DIAL_GATE_CODE=OK
	SRUN_DIAL_GATE_MSG=""
	if [ "$SRUN_CFG_ENABLED" != 1 ]; then
		SRUN_DIAL_GATE_CODE=DISABLED
		SRUN_DIAL_GATE_MSG="srun 已停用（enabled=0）：wrapper 不会改写 CHAP Name"
		return 1
	fi
	srun_wrapper_state
	if [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
		SRUN_DIAL_GATE_CODE=WRAPPER_NOT_INSTALLED
		SRUN_DIAL_GATE_MSG="pppd wrapper 未安装（$SRUN_WRAPPER_HOW）：先点「一键自愈」"
		return 1
	fi
	if [ "$SRUN_CFG_MODE" = legacy ]; then
		# 未迁移旧现场：Name 由已安装的旧 wrapper 生成，新代码不复制旧公式。
		if [ ! -f "$SRUN_TOKEN_FILE_LEGACY" ]; then
			SRUN_DIAL_GATE_CODE=CONFIG_INVALID
			SRUN_DIAL_GATE_MSG="旧 token 文件缺失，无法以旧配置拨号；请确认迁移或配置账号"
			return 1
		fi
		return 0
	fi
	if [ "$SRUN_CFG_MODE" != account ]; then
		SRUN_DIAL_GATE_CODE=NOT_CONFIGURED
		SRUN_DIAL_GATE_MSG="原始账号尚未配置：请到「配置」页填写账号和身份，或确认迁移旧配置"
		return 1
	fi
	if [ "$SRUN_WRAPPER_HOW" = legacy-marker ]; then
		SRUN_DIAL_GATE_CODE=WRAPPER_LEGACY
		SRUN_DIAL_GATE_MSG="pppd 仍是旧 token 模型的 wrapper：先执行一键自愈以切换到账号编码器"
		return 1
	fi
	if ! srun_iface_check "$SRUN_CFG_WAN_IFACE"; then
		SRUN_DIAL_GATE_CODE=$SRUN_IFACE_CHECK_CODE
		SRUN_DIAL_GATE_MSG=$SRUN_IFACE_CHECK_MSG
		return 1
	fi
	if ! srun_auth_describe; then
		SRUN_DIAL_GATE_CODE=CONFIG_INVALID
		SRUN_DIAL_GATE_MSG="原始账号/身份配置不可用：$SRUN_AUTH_REASON"
		return 1
	fi
	if [ "$SRUN_CFG_REQUIRE_TIME" = 1 ] && ! srun_time_ok; then
		SRUN_DIAL_GATE_CODE=TIME_NOT_READY
		SRUN_DIAL_GATE_MSG="系统时间未通过完整日期/epoch 范围检查（year=$(srun_year)）：require_time=1 已拦截拨号（时间不准确可能导致认证 E2531）；请等时间校正或在配置页关闭该开关"
		return 1
	fi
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

# 对 /usr/sbin/pppd 或 pppd.real 做可运行性检查。只认「非 wrapper 且能运行
# --version 的 pppd」。结果是：SRUN_PPPD_PROBE_OK(0/1)、
# SRUN_PPPD_PROBE_REASON（missing/empty/not_executable/wrapper/not_pppd/run_failed/ok）
# 和 SRUN_PPPD_PROBE_MSG（可直接展示的说明，绝不包含配置内容）。
srun_pppd_probe() {
	local _p _out _rc _lower
	_p=${1:-}
	SRUN_PPPD_PROBE_OK=0
	SRUN_PPPD_PROBE_REASON=missing
	SRUN_PPPD_PROBE_MSG="${_p:-pppd} 不存在"
	SRUN_PPPD_PROBE_VERSION=""
	if [ ! -e "$_p" ]; then
		return 1
	fi
	if [ ! -f "$_p" ]; then
		SRUN_PPPD_PROBE_REASON=not_file
		SRUN_PPPD_PROBE_MSG="$_p 不是普通文件"
		return 1
	fi
	if [ ! -s "$_p" ]; then
		SRUN_PPPD_PROBE_REASON=empty
		SRUN_PPPD_PROBE_MSG="$_p 是空文件"
		return 1
	fi
	# SRUN_TEST_FORCE_NOEXEC 仅供 Windows BusyBox 离线测试模拟无执行位
	# （Windows 上 chmod 后 -x 恒为真）；生产环境不会设置该变量。
	if [ "${SRUN_TEST_FORCE_NOEXEC:-}" = "$_p" ] || [ ! -x "$_p" ]; then
		SRUN_PPPD_PROBE_REASON=not_executable
		SRUN_PPPD_PROBE_MSG="$_p 不可执行（需要 chmod 755 或确认 ppp 包）"
		return 1
	fi
	if grep -qF "$SRUN_WRAPPER_MARKER" "$_p" 2>/dev/null; then
		SRUN_PPPD_PROBE_REASON=wrapper
		SRUN_PPPD_PROBE_MSG="$_p 是项目的 pppd wrapper，不是可恢复的原版 pppd"
		return 1
	fi
	if srun_have timeout; then
		_out=$(timeout 3 "$_p" --version 2>&1)
		_rc=$?
	else
		_out=$("$_p" --version 2>&1)
		_rc=$?
	fi
	if [ "$_rc" -ne 0 ] || [ -z "$_out" ]; then
		SRUN_PPPD_PROBE_REASON=run_failed
		SRUN_PPPD_PROBE_MSG="$_p 存在（可执行）但 --version 运行失败（exit=$_rc）；不能当作可用原版 pppd"
		return 1
	fi
	_lower=$(printf '%s' "$_out" | head -n 1 | tr 'A-Z' 'a-z')
	case "$_lower" in
		*pppd*) : ;;
		*)
			SRUN_PPPD_PROBE_REASON=not_pppd
			SRUN_PPPD_PROBE_MSG="$_p 能运行，但 --version 输出不像 pppd：$_lower"
			return 1
			;;
	esac
	SRUN_PPPD_PROBE_OK=1
	SRUN_PPPD_PROBE_REASON=ok
	SRUN_PPPD_PROBE_MSG="$_lower"
	SRUN_PPPD_PROBE_VERSION="$_lower"
	return 0
}

# 兼容旧调用：路径是否为「非 wrapper 的可用 pppd」。
srun_pppd_is_original() {
	srun_pppd_probe "${1:-}"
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
# srun_result <ok:0|1> <message> [changed-json] [warnings-json] [extra-json-pairs] [code] [status]
# 输出单行 JSON，UI 直接解析；失败也照样输出一行，方便前端统一处理。
# status: success（已确认）| accepted（已接受但尚未完成）| error（失败/超时）
# 旧调用只传前五个参数也仍兼容，自动补 code=OK / OPERATION_FAILED。
srun_result() {
	local _b _x _code _st
	if [ "${1:-0}" = 1 ]; then _b=true; else _b=false; fi
	_x=${5:-}
	_code=${6:-}
	_st=${7:-}
	if [ -z "$_code" ]; then
		if [ "$_b" = true ]; then _code=OK; else _code=OPERATION_FAILED; fi
	fi
	if [ -z "$_st" ]; then
		if [ "$_b" = true ]; then _st=success; else _st=error; fi
	fi
	[ -n "$_x" ] && _x="$_x,"
	printf '{"ok":%s,"message":%s,"changed":[%s],"warnings":[%s],%s"code":%s,"status":%s}\n' \
		"$_b" "$(srun_json_str "${2:-}")" "${3:-}" "${4:-}" "$_x" "$(srun_json_str "$_code")" "$(srun_json_str "$_st")"
}

# srun_wan_snapshot <iface>
#   设置 SRUN_WAN_UP(0/1) SRUN_WAN_PENDING(0/1) SRUN_WAN_DEV SRUN_WAN_IPV4
#   判定口径与 status.sh 一致：ifstatus up==true，或已经拿到 IPv4
srun_wan_snapshot() {
	local _i _l3 _up _pend
	_i=${1:-$SRUN_DEF_WAN_IFACE}
	_l3=$(ifstatus "$_i" 2>/dev/null) || _l3=''
	SRUN_WAN_JSON=$_l3
	_up=$(printf '%s' "$_l3" | srun_json_scalar up)
	_pend=$(printf '%s' "$_l3" | srun_json_scalar pending)
	SRUN_WAN_DEV=$(printf '%s' "$_l3" | srun_json_scalar l3_device)
	SRUN_WAN_PROTO=$(printf '%s' "$_l3" | srun_json_scalar proto)
	SRUN_WAN_VALID=0
	case "$_up:$_pend" in true:true|false:true|true:false|false:false) SRUN_WAN_VALID=1 ;; esac
	SRUN_WAN_IFACE_UP=0
	[ "$_up" = "true" ] && SRUN_WAN_IFACE_UP=1
	SRUN_WAN_PENDING=0
	[ "$_pend" = "true" ] && SRUN_WAN_PENDING=1
	SRUN_WAN_IPV4=""
	SRUN_WAN_PEER=""
	if [ -n "$SRUN_WAN_DEV" ]; then
		local _inet
		_inet=$(srun_ip_addrs4 "$SRUN_WAN_DEV" | awk '/inet /{print; exit}')
		SRUN_WAN_IPV4=$(printf '%s' "$_inet" | awk '{split($2,a,"/");print a[1]}')
		SRUN_WAN_PEER=$(printf '%s' "$_inet" | awk '{for(i=1;i<=NF;i++) if($i=="peer") print $(i+1)}' | cut -d/ -f1)
	fi
	# 分别检查接口状态、运行协议和 L3 设备，避免把 DHCP 当成 PPPoE。
	# 是否真的取得 IPv4。SRUN_WAN_UP 保持旧口径（up 或已有 IPv4），
	# 以免破坏 dial/hangup 的旧调用；状态机改用更严格的三项组合。
	SRUN_WAN_PPPOE_SESSION=0
	[ "$SRUN_WAN_VALID" = 1 ] && [ "$SRUN_WAN_PROTO" = pppoe ] && [ "$SRUN_WAN_IFACE_UP" = 1 ] && [ -n "$SRUN_WAN_DEV" ] && SRUN_WAN_PPPOE_SESSION=1
	if [ "$SRUN_WAN_PPPOE_SESSION" = 1 ]; then
		SRUN_LAST_PPP_DEV=$SRUN_WAN_DEV
	fi
	SRUN_WAN_IPV4_OK=0
	[ "$SRUN_WAN_IFACE_UP" = 1 ] && [ -n "$SRUN_WAN_IPV4" ] && SRUN_WAN_IPV4_OK=1
	SRUN_WAN_UP=0
	[ "$SRUN_WAN_IFACE_UP" = 1 ] && SRUN_WAN_UP=1
	[ -n "$SRUN_WAN_IPV4" ] && SRUN_WAN_UP=1
	return 0
}

# =============================================================================
# IPv4 地址工具
# =============================================================================
# 不将 ifstatus 失败、协议不明或 pending 当成断开成功。
srun_checked_snapshot() {
	srun_wan_snapshot "$SRUN_CFG_WAN_IFACE"
	[ "$SRUN_WAN_VALID" = 1 ] && [ "$SRUN_WAN_PROTO" = pppoe ]
}

srun_wan_down() {
	local _dev _net
	[ "$SRUN_WAN_VALID" = 1 ] && [ "$SRUN_WAN_IFACE_UP" = 0 ] &&
		[ "$SRUN_WAN_PENDING" = 0 ] && [ -z "$SRUN_WAN_IPV4" ] || return 1
	# netifd 在拆除期间可能已清空 l3_device，但旧 PPP 设备尚在。
	_net=${SRUN_SYS_NET:-/sys/class/net}
	_dev=${SRUN_LAST_PPP_DEV:-${SRUN_WAN_DEV:-pppoe-$SRUN_CFG_WAN_IFACE}}
	case "$_dev" in ''|.|..|*/*) return 1 ;; esac
	[ -d "$_net" ] && [ ! -e "$_net/$_dev" ] && [ ! -e "$_net/pppoe-$SRUN_CFG_WAN_IFACE" ]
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

# =============================================================================
# 校验：每行一条纯文本问题（不含 token / 完整账号 / encoded）。
# diag.sh 复用同一套判断。
# =============================================================================
srun_validate() {
	local _m

	if [ "$SRUN_CFG_MODE" = legacy ]; then
		printf '%s\n' "检测到旧 token/offset 配置：当前仍走旧 wrapper，尚未确认迁移；新账号模型未启用"
		return 0
	fi
	if [ "$SRUN_CFG_MODE" = account ]; then
		if srun_auth_describe; then
			_m=$(srun_file_mode "$SRUN_ACCOUNT_FILE")
			if [ -n "$_m" ] && [ "$_m" != 600 ]; then
				printf '%s\n' "账号运行期文件权限是 $_m，应为 600（chmod 600 $SRUN_ACCOUNT_FILE）"
			fi
		else
			printf '%s\n' "账号/身份配置不可用：$SRUN_AUTH_REASON"
			return 0
		fi
	else
		printf '%s\n' "原始账号尚未配置：在「配置」页填写账号和身份并启用（未完成前不会接管原 pppd）"
	fi

	# 停用或未配置不是“程序损坏”：此时原版 pppd 保持原样才是安全状态。
	# 只有 enabled=1 且账号/身份/接口配置有效，才进入 wrapper 与自愈警告。
	if [ "$SRUN_CFG_ACTIVE" != 1 ]; then
		if [ "$SRUN_CFG_ENABLED" = 1 ] && [ -f "$SRUN_ENABLED_FILE" ]; then
			printf '%s\n' "UCI 配置尚未生效，但 $SRUN_ENABLED_FILE 仍存在：请执行 apply 清理（清理前 wrapper 只会在目标接口尝试接管）"
		fi
		if [ "$SRUN_CFG_ENABLED" = 0 ] && [ -f "$SRUN_ENABLED_FILE" ]; then
			printf '%s\n' "UCI enabled=0 但 $SRUN_ENABLED_FILE 仍存在：wrapper 仍会生效（需要 apply）"
		fi
		return 0
	fi

	if ! srun_iface_check "$SRUN_CFG_WAN_IFACE"; then
		printf '%s\n' "$SRUN_IFACE_CHECK_MSG"
	fi
	if [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
		case "$SRUN_WRAPPER_HOW" in
			missing) printf '%s\n' "$SRUN_PPPD 不存在：ppp 包可能未安装" ;;
			plain) printf '%s\n' "$SRUN_PPPD 是原版 pppd，wrapper 未安装：Name 不会被改写（需要一键自愈）" ;;
			*) printf '%s\n' "$SRUN_PPPD 已被系统升级或其它程序替换：需要一键自愈；会先验证原版程序与旧备份，无法确认时不会覆盖" ;;
			esac
	fi
	if [ "$SRUN_WRAPPER_HOW" = legacy-marker ]; then
		printf '%s\n' "当前仍安装着旧 token 模型的 wrapper：账号模型需要新版 wrapper（执行一键自愈或 apply）"
	fi
	if ! srun_pppd_probe "$SRUN_PPPD_REAL" >/dev/null 2>&1; then
		printf '%s\n' "$SRUN_PPPD_REAL 不可用：$SRUN_PPPD_PROBE_MSG"
	fi

	if [ ! -f "$SRUN_ENABLED_FILE" ]; then
		printf '%s\n' "UCI 已启用且配置有效，但 $SRUN_ENABLED_FILE 不存在：wrapper 不会生效（需要 apply）"
	fi

	if [ "$SRUN_CFG_AUTODIAL" = 1 ] && [ -f "$SRUN_MANUAL_FILE" ]; then
		printf '%s\n' "UCI autodial=1 但 $SRUN_MANUAL_FILE 仍存在：init 脚本仍按手动模式处理（需要 apply）"
	fi
	if [ "$SRUN_CFG_AUTODIAL" = 0 ] && [ ! -f "$SRUN_MANUAL_FILE" ]; then
		printf '%s\n' "UCI autodial=0 但 $SRUN_MANUAL_FILE 不存在：init 脚本仍会自动拨号（需要 apply）"
	fi

	_m=$(srun_runtime_get "$SRUN_LOG_FILE_RUNTIME")
	if [ "$_m" != "$SRUN_CFG_LOG_FILE" ]; then
		printf '%s\n' "运行期日志路径与 UCI log_file 不一致（需要 apply）"
	fi

	return 0
}

# =============================================================================
# apply 差异：UCI 期望值 vs 运行期文件（apply.sh 让两者一致）
# =============================================================================
srun_apply_reasons() {
	local _rt _ra _ri _rw _rl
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
	_rw=$(srun_runtime_get "$SRUN_WAN_IFACE_FILE")
	if [ "$_rw" != "$SRUN_CFG_WAN_IFACE" ]; then
		printf '%s\n' "运行期 WAN 接口快照与 UCI wan_iface=$SRUN_CFG_WAN_IFACE 不一致"
	fi
	_rl=$(srun_runtime_get "$SRUN_LOG_FILE_RUNTIME")
	if [ "$_rl" != "$SRUN_CFG_LOG_FILE" ]; then
		printf '%s\n' "运行期 log_file 与 UCI log_file 不一致"
	fi

	if [ "$SRUN_CFG_ACTIVE" = 1 ]; then
		[ -f "$SRUN_ENABLED_FILE" ] || printf '%s\n' "UCI 已启用且配置有效，但 $SRUN_ENABLED_FILE 不存在"
	else
		[ -f "$SRUN_ENABLED_FILE" ] && printf '%s\n' "当前未到有效启用状态，但 $SRUN_ENABLED_FILE 仍存在"
	fi
	if [ "$SRUN_CFG_AUTODIAL" = 1 ]; then
		[ -f "$SRUN_MANUAL_FILE" ] && printf '%s\n' "UCI autodial=1 但 $SRUN_MANUAL_FILE 仍存在"
	else
		[ -f "$SRUN_MANUAL_FILE" ] || printf '%s\n' "UCI autodial=0 但 $SRUN_MANUAL_FILE 不存在"
	fi
	return 0
}
