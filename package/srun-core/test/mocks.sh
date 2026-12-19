#!/bin/sh
# =============================================================================
# mocks.sh -- 把路由器命令换成固定夹具（回归测试用，真机不部署）
#
# 用 shell 函数覆盖：函数优先于 PATH 查找，因此只要在同一个 shell 里 source，
# 被测脚本调用 uci / ifstatus / ip 时就会命中这里。
# 夹具目录由 M_SC_DIR 指定。
# =============================================================================

M_DIR=${M_SC_DIR:-/tmp/srun-test/case}

uci() {
	[ "${1:-}" = "-q" ] && shift
	case "${1:-}" in
		commit)
			[ -f "$M_DIR/mock/uci-commit-fail" ] && return 1
			printf '%s\n' "${2:-}" >> "$M_DIR/mock/uci.commit.calls" 2>/dev/null
			return 0
			;;
		set)
			_arg=${2:-}; _k=${_arg%%=*}; _v=${_arg#*=}
			_f="$M_DIR/uci/$(printf '%s' "$_k" | tr '.@[]' '_____')"
			mkdir -p "$M_DIR/uci" 2>/dev/null
			printf '%s\n' "$_v" > "$_f" || return 1
			return 0
			;;
		delete)
			_f="$M_DIR/uci/$(printf '%s' "${2:-}" | tr '.@[]' '_____')"
			[ -f "$_f" ] || return 1
			rm -f "$_f"
			return 0
			;;
		add_list)
			_k=${2%%=*}; _v=${2#*=}
			_f="$M_DIR/uci/$(printf '%s' "$_k" | tr '.@[]' '_____')"
			mkdir -p "$M_DIR/uci" 2>/dev/null
			if [ -f "$_f" ] && [ -n "$(cat "$_f")" ]; then
				printf '%s %s\n' "$(cat "$_f")" "$_v" > "$_f"
			else
				printf '%s\n' "$_v" > "$_f"
			fi
			return 0
			;;
		del_list)
			_k=${2%%=*}; _v=${2#*=}
			_f="$M_DIR/uci/$(printf '%s' "$_k" | tr '.@[]' '_____')"
			[ -f "$_f" ] || return 1
			printf '%s' "$(cat "$_f")" | tr ' ' '\n' | grep -v -x -F "$_v" > "$_f.tmp" 2>/dev/null
			mv -f "$_f.tmp" "$_f"
			return 0
			;;
		get)
			shift
			_f="$M_DIR/uci/$(printf '%s' "${1:-}" | tr '.@[]' '_____')"
			if [ -f "$_f" ]; then cat "$_f"; return 0; fi
			return 1
			;;
	esac
	return 1
}
ifstatus() { cat "$M_DIR/mock/ifstatus.json" 2>/dev/null || return 1; }
ip() {
	case "$*" in
		"addr add "*)
			set -- $*
			mkdir -p "$M_DIR/mock" 2>/dev/null
			printf '%s\n' "$3" >> "$M_DIR/mock/aliases.txt"
			return 0
			;;
		"addr del "*)
			set -- $*
			[ -f "$M_DIR/mock/aliases.txt" ] || return 1
			grep -v -x -F "$3" "$M_DIR/mock/aliases.txt" > "$M_DIR/mock/aliases.tmp" 2>/dev/null
			mv -f "$M_DIR/mock/aliases.tmp" "$M_DIR/mock/aliases.txt"
			return 0
			;;
		"-4 addr show dev "*|"addr show dev "*)
			cat "$M_DIR/mock/ip4.txt" 2>/dev/null
			if [ -f "$M_DIR/mock/aliases.txt" ]; then
				while IFS= read -r _a; do
					[ -n "$_a" ] && printf '    inet %s scope global br-lan\n' "$_a"
				done < "$M_DIR/mock/aliases.txt"
			fi
			return 0
			;;
		"-6 addr show dev "*)
			cat "$M_DIR/mock/ip6.txt" 2>/dev/null
			return 0
			;;
	esac
	return 1
}
netstat() { cat "$M_DIR/mock/netstat.txt" 2>/dev/null; }
logread() { cat "$M_DIR/mock/logread.txt" 2>/dev/null; }
logger() { :; }
# 动作脚本用：ifup/ifdown 会把夹具切到 up/down，并记录调用
ifup() {
	printf '%s\n' "$1" >> "$M_DIR/mock/ifup.calls" 2>/dev/null
	[ -f "$M_DIR/mock/ifstatus-up.json" ] && cp "$M_DIR/mock/ifstatus-up.json" "$M_DIR/mock/ifstatus.json"
	[ -f "$M_DIR/mock/ip4-up.txt" ] && cp "$M_DIR/mock/ip4-up.txt" "$M_DIR/mock/ip4.txt"
	return 0
}
ifdown() {
	printf '%s\n' "$1" >> "$M_DIR/mock/ifdown.calls" 2>/dev/null
	[ -f "$M_DIR/mock/ifstatus-down.json" ] && cp "$M_DIR/mock/ifstatus-down.json" "$M_DIR/mock/ifstatus.json"
	: > "$M_DIR/mock/ip4.txt"
	return 0
}
if [ ! -f "$M_DIR/mock/no-socat" ]; then
	socat() {
		printf '%s\n' "$*" >> "$M_DIR/mock/socat.calls" 2>/dev/null
		return 0
	}
fi
ubus() { return 1; }
sleep() { :; }
pgrep() { [ -f "$M_DIR/mock/ntpd" ] && return 0; return 1; }
timeout() { shift; "$@"; }
nslookup() { cat "$M_DIR/mock/nslookup_${1:-}.txt" 2>/dev/null || return 1; }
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
