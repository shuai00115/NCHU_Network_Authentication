#!/bin/sh
# =============================================================================
# codec.sh -- Srun S4 CHAP Name 的单一编码器
#
# 依据 docs/09-windows-client-analysis-and-refactor.md §2.1 与 §5.2：
#   byte_sum = local 的逐字节和
#   encoded  = local 的每个字节 +4 后取两位小写十六进制
#   counter  = printf('%x', 本地当天秒数 + byte_sum)   # 不补零、不掩码
#   Name     = "{S4}" + counter + CRLF + encoded + "@" + realm
#
# 这是生产代码里唯一实现该推导的地方。lib/status/diag/wrapper/测试都必须
# 调用这里，不能再复制公式。函数只输出调用者请求的数据；完整 Name 只应
# 交给 wrapper，不得写入状态、诊断或日志。
#
# 输入契约（docs/09 §5.2）：
#   * account 是本地部分，不含 @/#；只接受 0x21..0x7e 的 ASCII 字节，并
#     排除 @、#。非 ASCII/空白/控制字符一律拒绝，不尝试猜测或切分。
#   * identity 只允许 student / teacher / other；realm_override 非空时
#     优先，否则由 identity 映射。
#   * LC_ALL=C 下按字节计数；固定使用校园时区 UTC+8（POSIX TZ=CST-8），
#     不依赖路由器的全局时区。
# =============================================================================

SRUN_CODEC_TZ=CST-8
SRUN_CODEC_MIN_YEAR=2025
SRUN_CODEC_MIN_EPOCH=1735689600
LC_ALL=C
TZ=$SRUN_CODEC_TZ
export LC_ALL TZ

# 去掉前导零（ash 算术会按八进制解析 08）。只接受纯十进制数字。
srun_codec_dec() {
	local _v
	_v=${1-}
	case "$_v" in ''|*[!0-9]*) return 1 ;; esac
	while :; do
		case "$_v" in
			0?*) _v=${_v#0} ;;
			*) break ;;
			esac
	done
	[ -n "$_v" ] || _v=0
	printf '%s' "$_v"
}

srun_codec_is_uint() {
	case "${1-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}

srun_codec_identity_realm() {
	case "${1-}" in
		student) printf '%s' 'stu.nchu.edu.cn' ;;
		teacher) printf '%s' 'nchu.edu.cn' ;;
		other) printf '%s' 'tmp' ;;
		*) return 1 ;;
	esac
}

# 返回有效 realm；override 为空（未设/空串）时由 identity 映射。
srun_codec_resolve_realm() {
	local _identity _override _realm
	_identity=${1-}
	_override=${2-}
	_realm=$(srun_codec_identity_realm "$_identity") || return 1
	[ -n "$_override" ] && _realm=$_override
	srun_codec_realm_ok "$_realm" || return 1
	printf '%s' "$_realm"
}

# realm 单独校验：非空 ASCII 域名/标签，字母数字点连字符，禁止空标签、
# 首尾点和首尾连字符。允许单标签 tmp。
srun_codec_realm_ok() {
	local _v
	_v=${1-}
	[ -n "$_v" ] || return 1
	case "$_v" in
		*[!A-Za-z0-9.-]*|.*|*.|*..*) return 1 ;;
	esac
	printf '%s' "$_v" | awk -F. '
		{ for (i = 1; i <= NF; i++)
			if ($i == "" || substr($i, 1, 1) == "-" || substr($i, length($i), 1) == "-") bad = 1
		}
		END { exit (bad ? 1 : 0) }'
}

# 只用 awk 的 C-locale 字节/字符检查；不依赖路由器 BusyBox 的 od applet。
srun_codec_account_ok() {
	local _v
	_v=${1-}
	[ -n "$_v" ] || return 1
	printf '%s' "$_v" | awk '
		BEGIN { for (i = 33; i <= 126; i++) allowed[sprintf("%c", i)] = 1 }
		{ n = length($0); total += n
		  for (i = 1; i <= n; i++) {
			c = substr($0, i, 1)
			if (c == "@" || c == "#" || !(c in allowed)) bad = 1
		  } }
		END { if (NR != 1 || total < 1 || bad) exit 1 }'
}

# 用 awk 按字节计算：打印 "byte_sum encoded"。调用前必须验证输入。
srun_codec_scan() {
	printf '%s' "${1-}" | awk '
		BEGIN { for (i = 33; i <= 126; i++) ord[sprintf("%c", i)] = i }
		{ s = $0; n = length(s)
		  for (i = 1; i <= n; i++) {
			b = ord[substr(s, i, 1)]
			if (b == "") { bad = 1; break }
			sum += b; v = b + 4; if (v >= 256) v -= 256
			enc = enc sprintf("%02x", v)
		  } }
		END {
			if (NR != 1 || bad) exit 1
			printf "%d %s\n", sum, enc
		}'
}

srun_codec_byte_sum() {
	local _scan
	srun_codec_account_ok "${1-}" || return 1
	_scan=$(srun_codec_scan "${1-}") || return 1
	printf '%s' "${_scan%% *}"
}

srun_codec_encoded() {
	local _scan
	srun_codec_account_ok "${1-}" || return 1
	_scan=$(srun_codec_scan "${1-}") || return 1
	printf '%s' "${_scan#* }"
}

# counter 的十六进制格式：%x，不补零、不掩码。
srun_codec_counter() {
	local _sod _sum
	_sod=$(srun_codec_dec "${1-}") || return 1
	_sum=$(srun_codec_dec "${2-}") || return 1
	printf '%x' "$(( _sod + _sum ))"
}

# 内部纯长度公式（调用者已经验证过 account/realm）；不参与编码。
_srun_codec_len_formula() {
	local _local _realm _counter
	_local=${1-}; _realm=${2-}; _counter=${3-}
	printf '%s' "$(( 4 + ${#_counter} + 2 + 2 * ${#_local} + 1 + ${#_realm} ))"
}

# 公有的动态长度辅助：先校验再返回公式结果。
srun_codec_expected_len() {
	local _local _realm _counter
	_local=${1-}; _realm=${2-}; _counter=${3-}
	srun_codec_account_ok "$_local" || return 1
	srun_codec_realm_ok "$_realm" || return 1
	case "$_counter" in ''|*[!0-9a-f]*) return 1 ;; esac
	_srun_codec_len_formula "$_local" "$_realm" "$_counter"
}

# 组装完整 Name。stdout 只有精确字节，没有额外换行；调用者必须用双引号读取。
srun_codec_build_name() {
	local _local _realm _h _m _s _scan _sum _encoded _sod _counter _name _expected _len
	_local=${1-}; _realm=${2-}; _h=${3-}; _m=${4-}; _s=${5-}
	srun_codec_account_ok "$_local" || return 1
	srun_codec_realm_ok "$_realm" || return 1
	_h=$(srun_codec_dec "$_h") || return 1
	_m=$(srun_codec_dec "$_m") || return 1
	_s=$(srun_codec_dec "$_s") || return 1
	[ "$_h" -le 23 ] && [ "$_m" -le 59 ] && [ "$_s" -le 59 ] || return 1
	_scan=$(srun_codec_scan "$_local") || return 1
	_sum=${_scan%% *}
	_encoded=${_scan#* }
	_sod=$(( _h * 3600 + _m * 60 + _s ))
	_counter=$(srun_codec_counter "$_sod" "$_sum") || return 1
	_expected=$(_srun_codec_len_formula "$_local" "$_realm" "$_counter") || return 1
	_name=$(printf '{S4}%s\r\n%s@%s' "$_counter" "$_encoded" "$_realm")
	_len=${#_name}
	[ "$_len" -eq "$_expected" ] || return 1
	[ "$_len" -le 255 ] || return 1
	printf '%s' "$_name"
}

# 供 status/diag 使用：只打印无敏感内容的派生元数据。
# 输出六个空格分隔字段：byte_sum counter counter_len encoded_len name_len expected_len
srun_codec_describe() {
	local _local _realm _h _m _s _scan _sum _encoded _sod _counter _name _expected
	_local=${1-}; _realm=${2-}; _h=${3-}; _m=${4-}; _s=${5-}
	srun_codec_account_ok "$_local" || return 1
	srun_codec_realm_ok "$_realm" || return 1
	_h=$(srun_codec_dec "$_h") || return 1
	_m=$(srun_codec_dec "$_m") || return 1
	_s=$(srun_codec_dec "$_s") || return 1
	[ "$_h" -le 23 ] && [ "$_m" -le 59 ] && [ "$_s" -le 59 ] || return 1
	_scan=$(srun_codec_scan "$_local") || return 1
	_sum=${_scan%% *}
	_encoded=${_scan#* }
	_sod=$(( _h * 3600 + _m * 60 + _s ))
	_counter=$(srun_codec_counter "$_sod" "$_sum") || return 1
	_name=$(printf '{S4}%s\r\n%s@%s' "$_counter" "$_encoded" "$_realm")
	_expected=$(_srun_codec_len_formula "$_local" "$_realm" "$_counter") || return 1
	[ "${#_name}" -eq "$_expected" ] || return 1
	printf '%s %s %s %s %s %s\n' "$_sum" "$_counter" "${#_counter}" "${#_encoded}" "${#_name}" "$_expected"
}

# 单次时间采样：把同一时刻写进 SRUN_CODEC_NOW_*，供编码、日志、状态共用。
# SRUN_CODEC_TEST_NOW='YYYY-MM-DD HH:MM:SS' 与 SRUN_CODEC_TEST_EPOCH 仅供
# 离线测试注入；生产路径没有这两个变量时只调用一次 date。
srun_codec_time_sample() {
	local _date _hms _h _m _s _epoch _zone _year _month _day _rest
	if [ -n "${SRUN_CODEC_TEST_NOW:-}" ]; then
		case "$SRUN_CODEC_TEST_NOW" in
			????-??-??\ ??:??:??) ;;
			*) return 1 ;;
		esac
		set -- $SRUN_CODEC_TEST_NOW
		[ "$#" -eq 2 ] || return 1
		_date=$1; _hms=$2
		_h=${_hms%%:*}; _rest=${_hms#*:}; _m=${_rest%%:*}; _s=${_rest#*:}
		_epoch=${SRUN_CODEC_TEST_EPOCH:-0}
		_zone=CST
	else
		# 7 个字段：date time H M S epoch zone；一次 date 调用。
		set -- $(date '+%Y-%m-%d %H:%M:%S %H %M %S %s %Z' 2>/dev/null) || return 1
		[ "$#" -ge 7 ] || return 1
		_date=$1; _hms=$2; _h=$3; _m=$4; _s=$5; _epoch=$6; _zone=$7
	fi
	_h=$(srun_codec_dec "$_h") || return 1
	_m=$(srun_codec_dec "$_m") || return 1
	_s=$(srun_codec_dec "$_s") || return 1
	srun_codec_is_uint "$_epoch" || return 1
	[ "$_h" -le 23 ] && [ "$_m" -le 59 ] && [ "$_s" -le 59 ] || return 1
	_year=${_date%%-*}; _rest=${_date#*-}; _month=${_rest%%-*}; _day=${_rest#*-}
	srun_codec_is_uint "$_year" && srun_codec_is_uint "$_month" && srun_codec_is_uint "$_day" || return 1
	_month=$(srun_codec_dec "$_month") || return 1
	_day=$(srun_codec_dec "$_day") || return 1
	[ "$_month" -ge 1 ] && [ "$_month" -le 12 ] && [ "$_day" -ge 1 ] && [ "$_day" -le 31 ] || return 1
	SRUN_CODEC_NOW_DATE=$_date
	SRUN_CODEC_NOW_YEAR=$_year
	SRUN_CODEC_NOW_MONTH=$_month
	SRUN_CODEC_NOW_DAY=$_day
	SRUN_CODEC_NOW_H=$_h
	SRUN_CODEC_NOW_M=$_m
	SRUN_CODEC_NOW_S=$_s
	SRUN_CODEC_NOW_EPOCH=$_epoch
	SRUN_CODEC_NOW_ZONE=$_zone
	SRUN_CODEC_NOW_TS="$_date $_hms${_zone:+ $_zone}"
	return 0
}

# 对一次已采样时间做完整数值范围检查；不只比较年份。
srun_codec_time_ok() {
	local _v
	for _v in "${SRUN_CODEC_NOW_YEAR:-}" "${SRUN_CODEC_NOW_MONTH:-}" "${SRUN_CODEC_NOW_DAY:-}" \
		"${SRUN_CODEC_NOW_H:-}" "${SRUN_CODEC_NOW_M:-}" "${SRUN_CODEC_NOW_S:-}" \
		"${SRUN_CODEC_NOW_EPOCH:-}"; do
		srun_codec_is_uint "$_v" || return 1
	done
	[ "$SRUN_CODEC_NOW_YEAR" -ge "$SRUN_CODEC_MIN_YEAR" ] 2>/dev/null || return 1
	[ "$SRUN_CODEC_NOW_MONTH" -ge 1 ] && [ "$SRUN_CODEC_NOW_MONTH" -le 12 ] || return 1
	[ "$SRUN_CODEC_NOW_DAY" -ge 1 ] && [ "$SRUN_CODEC_NOW_DAY" -le 31 ] || return 1
	[ "$SRUN_CODEC_NOW_H" -le 23 ] && [ "$SRUN_CODEC_NOW_M" -le 59 ] && [ "$SRUN_CODEC_NOW_S" -le 59 ] || return 1
	[ "$SRUN_CODEC_NOW_EPOCH" -ge "$SRUN_CODEC_MIN_EPOCH" ] 2>/dev/null || return 1
	return 0
}
