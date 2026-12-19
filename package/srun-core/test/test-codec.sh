#!/bin/sh
# test-codec.sh -- 共享 codec 的字面向量/边界测试（不需要路由器）
#
# 期望值来自 docs/09-windows-client-analysis-and-refactor.md §2.1/§2.5 与
# 按该伪代码手算的边界；不从生产 codec 的结果反推 expected。

TESTDIR=$(cd "$(dirname "$0")" && pwd)
CODEC=$(cd "$TESTDIR/../files/usr/libexec/srun" && pwd)/codec.sh
[ -f "$CODEC" ] || { echo "missing $CODEC" >&2; exit 1; }
. "$CODEC"

PASSED=0; FAILED=0
ok() { PASSED=$((PASSED + 1)); printf 'ok    codec   %s\n' "$*"; }
bad() { FAILED=$((FAILED + 1)); printf 'FAIL  codec   %s\n' "$*"; }
eq() { # eq <label> <actual> <expected>
	if [ "$2" = "$3" ]; then ok "$1 = $3"; else bad "$1: got [$2] expected [$3]"; fi
}
nz() { if "$@" >/dev/null 2>&1; then ok "$LABEL"; else bad "$LABEL"; fi; }
zf() { if "$@" >/dev/null 2>&1; then bad "$LABEL"; else ok "$LABEL"; fi; }
hexname() { srun_codec_build_name "$@" | od -An -tx1 | tr -d ' \n'; }
desc_field() { # desc_field <number> <account> <realm> <h> <m> <s>
	srun_codec_describe "$1" "$2" "$3" "$4" "$5" | awk -v n="$1" '{print $n}'
}
# 上面 desc_field 的参数顺序：field account realm h m s
df() { _n=$1; shift; srun_codec_describe "$@" | awk -v n="$_n" '{print $n}'; }

ACCOUNT=20230001
REALM=stu.nchu.edu.cn

# 1. docs/09 §2.5 黄金向量：01:02:03 -> 1013 / 3634363734343435 / 42。
# 精确到字节（包含真实 0d 0a），不要只做子串匹配。
GOLD_HEX='7b53347d313031330d0a33363334333633373334333433343335407374752e6e6368752e6564752e636e'
eq 'golden byte_sum' "$(srun_codec_byte_sum 20230001)" '392'
eq 'golden encoded' "$(srun_codec_encoded 20230001)" '3634363734343435'
eq 'golden counter' "$(df 2 20230001 stu.nchu.edu.cn 01 02 03)" '1013'
eq 'golden counter_len' "$(df 3 20230001 stu.nchu.edu.cn 01 02 03)" '4'
eq 'golden name hex' "$(hexname 20230001 stu.nchu.edu.cn 01 02 03)" "$GOLD_HEX"
eq 'golden name_len' "$(df 5 20230001 stu.nchu.edu.cn 01 02 03)" '42'
eq 'golden expected_len' "$(df 6 20230001 stu.nchu.edu.cn 01 02 03)" '42'

# 2. 18:05:44 的 4->5 位边界（18:05:43 仍为 ffff/42）。
eq '18:05:43 counter' "$(df 2 20230001 stu.nchu.edu.cn 18 05 43)" 'ffff'
eq '18:05:43 name_len' "$(df 5 20230001 stu.nchu.edu.cn 18 05 43)" '42'
eq '18:05:44 counter' "$(df 2 20230001 stu.nchu.edu.cn 18 05 44)" '10000'
eq '18:05:44 counter_len' "$(df 3 20230001 stu.nchu.edu.cn 18 05 44)" '5'
eq '18:05:44 name_len' "$(df 5 20230001 stu.nchu.edu.cn 18 05 44)" '43'

# 3. 00:00、跨午夜与舍入（无掩码、无补零）。
eq '00:00:00 counter' "$(df 2 20230001 stu.nchu.edu.cn 00 00 00)" '188'
eq '00:00:00 name_len' "$(df 5 20230001 stu.nchu.edu.cn 00 00 00)" '41'
eq '00:59:59 counter' "$(df 2 20230001 stu.nchu.edu.cn 00 59 59)" 'f97'
eq '00:59:59 name_len' "$(df 5 20230001 stu.nchu.edu.cn 00 59 59)" '41'
eq '01:01:43 counter' "$(df 2 20230001 stu.nchu.edu.cn 01 01 43)" 'fff'
eq '01:01:43 name_len' "$(df 5 20230001 stu.nchu.edu.cn 01 01 43)" '41'
eq '01:01:44 counter' "$(df 2 20230001 stu.nchu.edu.cn 01 01 44)" '1000'
eq '01:01:44 name_len' "$(df 5 20230001 stu.nchu.edu.cn 01 01 44)" '42'
eq '23:59:59 counter' "$(df 2 20230001 stu.nchu.edu.cn 23 59 59)" '15307'
eq '23:59:59 name_len' "$(df 5 20230001 stu.nchu.edu.cn 23 59 59)" '43'
# 23:59:59 后重新从 00:00:00 取样：counter 回落，无需 & 0xFFFFF。
eq 'midnight fallback counter' "$(df 2 20230001 stu.nchu.edu.cn 00 00 00)" '188'
eq 'midnight fallback len' "$(df 5 20230001 stu.nchu.edu.cn 00 00 00)" '41'
eq 'counter un-masked > 0xFFFFF' "$(srun_codec_counter 86399 1040000)" '112fff'

# 4. 不同账号/不同长度：byte_sum、encoded、总长必须一起变化。
eq '20230002 byte_sum' "$(srun_codec_byte_sum 20230002)" '393'
eq '20230002 encoded' "$(srun_codec_encoded 20230002)" '3634363734343436'
eq '20230002 counter' "$(df 2 20230002 stu.nchu.edu.cn 01 02 03)" '1014'
eq '20230002 name_len' "$(df 5 20230002 stu.nchu.edu.cn 01 02 03)" '42'
eq 'abc123 byte_sum' "$(srun_codec_byte_sum abc123)" '444'
eq 'abc123 encoded' "$(srun_codec_encoded abc123)" '656667353637'
eq 'abc123 counter' "$(df 2 abc123 stu.nchu.edu.cn 01 02 03)" '1047'
eq 'abc123 name_len' "$(df 5 abc123 stu.nchu.edu.cn 01 02 03)" '38'

# 5. 三种身份与 realm 覆盖。
eq 'student realm' "$(srun_codec_resolve_realm student '')" 'stu.nchu.edu.cn'
eq 'teacher realm' "$(srun_codec_resolve_realm teacher '')" 'nchu.edu.cn'
eq 'other realm' "$(srun_codec_resolve_realm other '')" 'tmp'
eq 'override realm' "$(srun_codec_resolve_realm student 'custom.example.cn')" 'custom.example.cn'
eq 'teacher early len' "$(df 5 20230001 nchu.edu.cn 01 02 03)" '38'
eq 'other early len' "$(df 5 20230001 tmp 01 02 03)" '30'
eq 'teacher evening len' "$(df 5 20230001 nchu.edu.cn 18 05 44)" '39'
eq 'other evening len' "$(df 5 20230001 tmp 18 05 44)" '31'

# 6. 输入校验：失败时不得拼出畸形 Name。
LABEL='reject empty account'; zf srun_codec_account_ok ''
LABEL='reject space'; zf srun_codec_account_ok 'abc def'
LABEL='reject tab/control'; zf srun_codec_account_ok "$(printf 'abc\tdef')"
LABEL='reject non-ASCII'; zf srun_codec_account_ok '中文账号'
LABEL='reject @ delimiter'; zf srun_codec_account_ok 'user@realm'
LABEL='reject # delimiter'; zf srun_codec_account_ok 'user#realm'
LABEL='reject invalid realm'; zf srun_codec_realm_ok 'bad realm'
LABEL='reject leading-hyphen realm label'; zf srun_codec_realm_ok '-bad.example'
LABEL='reject trailing-hyphen realm label'; zf srun_codec_realm_ok 'bad-.example'
LABEL='reject unknown identity'; zf srun_codec_resolve_realm admin ''
LABEL='reject bad hour'; zf srun_codec_build_name 20230001 stu.nchu.edu.cn 24 00 00
LABEL='reject bad minute'; zf srun_codec_build_name 20230001 stu.nchu.edu.cn 00 60 00
LABEL='reject extra delimiter in build'; zf srun_codec_build_name 'a@b' stu.nchu.edu.cn 01 02 03

# 7. 时间注入与固定时区。
SRUN_CODEC_TEST_NOW='2026-12-18 01:02:03'; SRUN_CODEC_TEST_EPOCH=1797526923; export SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
srun_codec_time_sample
eq 'injected date' "$SRUN_CODEC_NOW_YEAR-$SRUN_CODEC_NOW_MONTH-$SRUN_CODEC_NOW_DAY" '2026-12-18'
eq 'injected h/m/s' "$SRUN_CODEC_NOW_H/$SRUN_CODEC_NOW_M/$SRUN_CODEC_NOW_S" '1/2/3'
eq 'injected display' "$SRUN_CODEC_NOW_TS" '2026-12-18 01:02:03 CST'
LABEL='injected time plausible'; nz srun_codec_time_ok
eq 'fixed TZ is exported' "$TZ" 'CST-8'
# 不依赖 /tmp 可写：直接在子 shell 隔离验证。
TZT=$(TZ=UTC sh -c '. "$1"; printf "%s" "$TZ"' sh "$CODEC")
eq 'source overrides host TZ' "$TZT" 'CST-8'
SRUN_CODEC_TEST_NOW='2024-12-31 23:59:59'; SRUN_CODEC_TEST_EPOCH=1735660799
srun_codec_time_sample; LABEL='reject implausible old time'; zf srun_codec_time_ok

printf '\n=== codec: %s 通过, %s 失败 ===\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
