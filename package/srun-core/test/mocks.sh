#!/bin/sh
# =============================================================================
# mocks.sh -- 把路由器命令换成固定夹具（回归测试用，真机不部署）
#
# 用 shell 函数覆盖：函数优先于 PATH 查找，因此只要在同一个 shell 里 source，
# 被测脚本调用 uci / ifstatus / ip 时就会命中这里。
# 夹具目录由 M_SC_DIR 指定。
# =============================================================================

M_DIR=${M_SC_DIR:-/tmp/srun-test/case}

SRUN_SYS_NET=$M_DIR/mock/sys-net
uci() {
	local _store _delta _pkg _arg _v _k _f _line _config _alias
	_config=''
	if [ "$1" = -c ]; then _config=$2; shift 2; fi
	_store="$M_DIR/uci"
	_delta=''
	if [ "$1" = -t ]; then
		_delta=$2
		shift 2
		[ "$1" = -q ] && shift
		if [ "$1" = batch ]; then
			IFS= read -r _line || return 1
			_arg=${_line#set }
			_k=${_arg%%=*}
			_v=${_arg#*=}
			_v=$(printf '%s' "$_v" | sed "s/^'//;s/'$//;s/'\\\\\\\\''/'/g")
			set -- set "$_k=$_v"
		fi
		_alias=${2%%.*}
		if [ -n "$_config" ]; then
			[ -f "$_config/$_alias" ] || return 1
			case "$_alias" in txn[0-9]*_*) set -- "$1" "${2#*_}" ;; *) return 1 ;; esac
		fi
		_pkg=${2%%.*}
		_store="$_delta/$_pkg.mock"
		if [ ! -d "$_store" ]; then
			mkdir -p "$_store" "$_store.before" || return 1
			for _f in "$M_DIR/uci/${_pkg}_"*; do
				[ -f "$_f" ] || continue
				cp "$_f" "$_store/" && cp "$_f" "$_store.before/" || return 1
			done
		fi
	fi
	[ "${1:-}" = "-q" ] && shift
	case "${1:-}" in
		commit)
			printf '%s\n' "${2:-}" >> "$M_DIR/mock/uci.commit.calls" 2>/dev/null
			[ -f "$M_DIR/mock/uci-commit-fail-${2:-}" ] && return 1
			[ -f "$M_DIR/mock/uci-commit-fail" ] && return 1
			if [ -n "$_delta" ]; then
				[ -n "$_config" ] || return 1
				# 模拟检查之后、发布之前，另一个进程写入默认暂存或原文件。
				if [ -f "$M_DIR/mock/race-$_pkg" ]; then
					printf 'user pending\n' > "$SRUN_UCI_DELTA_DIR/$_pkg"
				fi
				if [ -f "$M_DIR/mock/write-$_pkg" ]; then
					printf 'concurrent writer\n' > "$M_DIR/etc/config/$_pkg"
				fi
				printf 'mock-uci %s %s\n' "$_pkg" "$_store" > "$_config/$_alias"
			fi
			return 0
			;;
		set)
			_arg=${2:-}; _k=${_arg%%=*}; _v=${_arg#*=}
			_f="$_store/$(printf '%s' "$_k" | tr '.@[]' '_____')"
			mkdir -p "$_store" 2>/dev/null
			printf '%s\n' "$_v" > "$_f" || return 1
			return 0
			;;
		delete)
			_f="$_store/$(printf '%s' "${2:-}" | tr '.@[]' '_____')"
			[ -f "$_f" ] || return 1
			rm -f "$_f"
			return 0
			;;
		add_list)
			_k=${2%%=*}; _v=${2#*=}
			_f="$_store/$(printf '%s' "$_k" | tr '.@[]' '_____')"
			mkdir -p "$_store" 2>/dev/null
			if [ -f "$_f" ] && [ -n "$(cat "$_f")" ]; then
				printf '%s %s\n' "$(cat "$_f")" "$_v" > "$_f"
			else
				printf '%s\n' "$_v" > "$_f"
			fi
			return 0
			;;
		del_list)
			_k=${2%%=*}; _v=${2#*=}
			_f="$_store/$(printf '%s' "$_k" | tr '.@[]' '_____')"
			[ -f "$_f" ] || return 1
			printf '%s' "$(cat "$_f")" | tr ' ' '\n' | grep -v -x -F "$_v" > "$_f.tmp" 2>/dev/null
			mv -f "$_f.tmp" "$_f"
			return 0
			;;
		revert)
			return 0
			;;
		get)
			shift
			_f="$_store/$(printf '%s' "${1:-}" | tr '.@[]' '_____')"
			if [ -f "$_f" ]; then cat "$_f"; return 0; fi
			return 1
			;;
	esac
	return 1
}
ifstatus() { cat "$M_DIR/mock/ifstatus.json" 2>/dev/null || return 1; }
ip() {
	case "$*" in
		"-4 addr show dev "*|"addr show dev "*)
			cat "$M_DIR/mock/ip4.txt" 2>/dev/null
			return 0
			;;
		"-6 addr show dev "*)
			cat "$M_DIR/mock/ip6.txt" 2>/dev/null
			return 0
			;;
	esac
	return 1
}
# 文件操作失败注入：mock/fail-<cmd> 里写一段子串，命中参数就返回失败。
# 仅测试进程内生效（functions 覆盖对应 applet），不写真实系统。
_cmd_fail() {
	local _f _pat
	_f="$M_DIR/mock/fail-$1"
	[ -f "$_f" ] || return 1
	_pat=$(cat "$_f" 2>/dev/null)
	[ -n "$_pat" ] || return 1
	case "$*" in *"$_pat"*) return 0 ;; esac
	return 1
}
cp() { _cmd_fail cp "$*" && return 1; command cp "$@"; }
mv() {
	local _dest _header _pkg _store _f
	_cmd_fail mv "$*" && return 1
	command mv "$@" || return 1
	_dest=${3:-}
	case "$_dest" in
		"$SRUN_UCI_FILE"|"$M_DIR/etc/config/network"|"$M_DIR/etc/config/dhcp")
			read -r _header _pkg _store < "$_dest" || _header=''
			# 回滚时旧配置可能是空夹具，或者旧事务的路径已经清理。
			if [ "$_header" != mock-uci ] || [ ! -d "$_store" ]; then
				[ -n "${TX:-}" ] || return 0
				_pkg=${_dest##*/}
				_store=$TX/delta/$_pkg.mock.before
				[ -d "$_store" ] || return 0
			fi
			case "$_pkg" in srun|network|dhcp) : ;; *) return 1 ;; esac
			rm -f "$M_DIR/uci/${_pkg}_"*
			for _f in "$_store/"*; do
				[ ! -f "$_f" ] || cp "$_f" "$M_DIR/uci/" || return 1
			done ;;
	esac
	return 0
}
chmod() {
	[ -f "$M_DIR/mock/log-chmod" ] && printf '%s\n' "$*" >> "$M_DIR/mock/chmod.calls" 2>/dev/null
	_cmd_fail chmod "$*" && return 1
	command chmod "$@"
}
mkdir() { _cmd_fail mkdir "$*" && return 1; command mkdir "$@"; }

logread() { cat "$M_DIR/mock/logread.txt" 2>/dev/null; }
logger() { :; }
# 动作脚本用：ifup/ifdown 会把夹具切到 up/down，并记录调用
ifup() {
	printf '%s\n' "$1" >> "$M_DIR/mock/ifup.calls" 2>/dev/null
	[ -f "$M_DIR/mock/ifup-fail" ] && return 1
	[ -f "$M_DIR/mock/ifstatus-up.json" ] && cp "$M_DIR/mock/ifstatus-up.json" "$M_DIR/mock/ifstatus.json"
	[ -f "$M_DIR/mock/ip4-up.txt" ] && cp "$M_DIR/mock/ip4-up.txt" "$M_DIR/mock/ip4.txt"
	return 0
}
ifdown() {
	printf '%s\n' "$1" >> "$M_DIR/mock/ifdown.calls" 2>/dev/null
	[ -f "$M_DIR/mock/ifdown-fail" ] && return 1
	[ -f "$M_DIR/mock/ifdown-stuck" ] && return 0
	[ -f "$M_DIR/mock/ifstatus-down.json" ] && cp "$M_DIR/mock/ifstatus-down.json" "$M_DIR/mock/ifstatus.json"
	: > "$M_DIR/mock/ip4.txt"
	return 0
}
ubus() { return 1; }
sleep() { :; }
pgrep() { [ -f "$M_DIR/mock/ntpd" ] && return 0; return 1; }
timeout() { shift; "$@"; }
# 模拟「无 RTC 冷启动、时间尚未同步」；正常用例用 SRUN_CODEC_TEST_NOW 注入。
date() {
	if [ -f "$M_DIR/mock/badtime" ]; then
		case "${1:-}" in
			+%Y) printf '1970\n'; return 0 ;;
			'+%Y-%m-%d %H:%M:%S %H %M %S %s %Z') printf '1970-01-01 00:00:00 00 00 00 0 UTC\n'; return 0 ;;
		esac
	fi
	command date "$@"
}
