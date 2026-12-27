#!/bin/sh
# test-wrapper.sh -- wrapper 到 pppd.real argv 的离线契约测试
# 用假 pppd.real 捕获精确字节；不访问 WAN、不调用真实 pppd/uci。

TESTDIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$TESTDIR/../../.." && pwd)
FILES=$(cd "$TESTDIR/../files" && pwd)
WRAPPER=$FILES/usr/share/srun/pppd-wrapper.sh
CODEC=$FILES/usr/libexec/srun/codec.sh
WORK=${WORK:-${TMPDIR:-/tmp}/srun-test}
T=$WORK-wrapper-$$
DATE_COUNT=$T/date.count
PASSED=0; FAILED=0
ok() { PASSED=$((PASSED+1)); printf 'ok    wrapper %s\n' "$*"; }
bad() { FAILED=$((FAILED+1)); printf 'FAIL  wrapper %s\n' "$*"; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2] expected [$3]"; fi; }
is_true() { if "$@"; then ok "$LABEL"; else bad "$LABEL"; fi; }
is_false() { if "$@"; then bad "$LABEL"; else ok "$LABEL"; fi; }
WIN=0
case "$(uname -s 2>/dev/null)" in Windows_NT|MINGW*|MSYS*|CYGWIN*) WIN=1 ;; esac
# Windows/W64 BusyBox 的 argv 跨进程边界会把 CR 丢掉；POSIX 环境保持严格逐字节。
# codec 的完整字节断言始终严格，Windows 只对这个 exec 边界做去 CR 归一。
eq_name() { # <label> <actual_hex> <actual_len> <expected_hex> <expected_len>
    _ah=$2; _al=$3; _eh=$4; _el=$5
    if [ "$WIN" = 1 ]; then
        _ah=$(printf '%s' "$_ah" | sed 's/0d//g')
        _eh=$(printf '%s' "$_eh" | sed 's/0d//g')
        _el=$((_el - 1))
    fi
    eq "$1 exact bytes" "$_ah" "$_eh"
    eq "$1 byte length" "$_al" "$_el"
}

rm -rf "$T"; mkdir -p "$T/bin" || exit 1
printf '20230001\n' > "$T/account"
printf 'stu.nchu.edu.cn\n' > "$T/realm"
printf 'student\n' > "$T/identity"
printf 'wan\n' > "$T/iface"
: > "$T/enabled"
printf '3634363734343435' > "$T/legacy.token"
printf '411\n' > "$T/legacy.offset"
cat > "$T/pppd.real" <<'EOF'
#!/bin/sh
i=0
for a in "$@"; do
    i=$((i + 1))
    printf '%s' "$a" > "$CAPDIR/arg$i" || exit 1
    printf '%s' "$a" | od -An -tx1 | tr -d ' \n' > "$CAPDIR/arg$i.hex" || exit 1
    printf '%s' "$a" | wc -c | tr -d ' ' > "$CAPDIR/arg$i.len" || exit 1
done
printf '%s\n' "$i" > "$CAPDIR/argc"
exit 0
EOF
chmod 755 "$T/pppd.real" 2>/dev/null || :

# 只对 wrapper 这一次调用提供密码；不接触真实 UCI。
uci() {
    case "$*" in
        *network.lan2.password*) printf '%s\n' 'fixture-lan2-password' ;;
        *network.wan.password*) printf '%s\n' 'fixture-password' ;;
        *) printf '%s\n' 'fixture-password' ;;
    esac
}
# 模拟日期变化并记录调用次数；若一次拨号调用多次，count 会大于 1。
date() {
    read _n < "$DATE_COUNT" 2>/dev/null || _n=0
    _n=$((_n + 1))
    printf '%s\n' "$_n" > "$DATE_COUNT"
    if [ "$_n" -eq 1 ]; then
        printf '%s\n' '2026-12-18 01:02:03 01 02 03 1797526923 CST'
    else
        printf '%s\n' '2026-12-18 23:59:59 23 59 59 1797590399 CST'
    fi
}
run_wrap() { ( . "$WRAPPER" "$@" ); }
fresh_cap() {
    CAPDIR=$T/cap-$1
    rm -rf "$CAPDIR"; mkdir -p "$CAPDIR"
    export CAPDIR
    printf '0\n' > "$DATE_COUNT"
}
argc_of() { cat "$CAPDIR/argc" 2>/dev/null; }
arg_hex() { cat "$CAPDIR/arg$1.hex" 2>/dev/null; }
arg_len() { cat "$CAPDIR/arg$1.len" 2>/dev/null; }
arg_text() { cat "$CAPDIR/arg$1" 2>/dev/null; }

SRUN_CODEC=$CODEC
export SRUN_CODEC SRUN_PPPD_REAL=$T/pppd.real
export SRUN_ACCOUNT_FILE=$T/account SRUN_REALM_FILE=$T/realm SRUN_IDENTITY_FILE=$T/identity
export SRUN_ENABLED_FILE=$T/enabled SRUN_PPPD_LOG=$T/pppd.log SRUN_WAN_IFACE_FILE=$T/iface
export SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
unset SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
GOLD_HEX='7b53347d313031330d0a33363334333633373334333433343335407374752e6e6368752e6564752e636e'
DUSK_HEX='7b53347d31303030300d0a33363334333633373334333433343335407374752e6e6368752e6564752e636e'
TEACHER_HEX='7b53347d313031330d0a33363334333633373334333433343335406e6368752e6564752e636e'
OTHER_HEX='7b53347d313031330d0a3336333433363337333433343334333540746d70'

# 1) 正常 PPPoE 调用：真实字节、exec 参数、单次 date、日志只含元数据。
fresh_cap main
run_wrap rp-pppoe.so debug ipparam wan; _rc=$?
eq 'exit status' "$_rc" '0'
eq 'argc' "$(argc_of)" '8'
eq 'arg1 preserved' "$(arg_text 1)" 'rp-pppoe.so'
eq 'arg2 preserved' "$(arg_text 2)" 'debug'
eq 'arg3 is ipparam' "$(arg_text 3)" 'ipparam'
eq 'arg4 target wan' "$(arg_text 4)" 'wan'
eq 'arg5 is user' "$(arg_text 5)" 'user'
eq_name 'arg6 Name' "$(arg_hex 6)" "$(arg_len 6)" "$GOLD_HEX" 42
eq 'arg7 is password' "$(arg_text 7)" 'password'
eq 'arg8 password value' "$(arg_text 8)" 'fixture-password'
eq 'date sampled exactly once' "$(cat "$DATE_COUNT")" '1'
LABEL='log has counter 1013'; is_true grep -q 'counter=1013' "$SRUN_PPPD_LOG"
LABEL='log has name_len 42'; is_true grep -q 'name_len=42' "$SRUN_PPPD_LOG"
LABEL='log has identity/realm metadata'; is_true grep -q 'identity=student realm=stu.nchu.edu.cn' "$SRUN_PPPD_LOG"
LABEL='log does not contain account'; is_false grep -qF '20230001' "$SRUN_PPPD_LOG"
LABEL='log does not contain encoded'; is_false grep -qF '3634363734343435' "$SRUN_PPPD_LOG"
eq_name 'old token/offset ignored' "$(arg_hex 6)" "$(arg_len 6)" "$GOLD_HEX" 42

# 1b) 接口隔离：只匹配 ipparam 与接口快照相同的目标；其它连接原样透传。
fresh_cap other_iface
run_wrap rp-pppoe.so debug ipparam lan2; _rc=$?
eq 'non-target iface exits' "$_rc" '0'
eq 'non-target iface argc' "$(argc_of)" '4'
eq 'non-target iface arg3' "$(arg_text 3)" 'ipparam'
eq 'non-target iface arg4' "$(arg_text 4)" 'lan2'
eq 'non-target iface no appended user' "$(argc_of)" '4'
eq 'non-target iface no date' "$(cat "$DATE_COUNT")" '0'

fresh_cap no_ipparam
run_wrap rp-pppoe.so debug; _rc=$?
eq 'missing ipparam pass-through' "$(argc_of)" '2'
eq 'missing ipparam no date' "$(cat "$DATE_COUNT")" '0'

fresh_cap no_pppoe_plugin
run_wrap debug ipparam wan; _rc=$?
eq 'non-pppoe plugin pass-through' "$(argc_of)" '3'
eq 'non-pppoe plugin no date' "$(cat "$DATE_COUNT")" '0'

fresh_cap no_iface_file
( SRUN_WAN_IFACE_FILE=$T/no-such-iface; run_wrap rp-pppoe.so ipparam wan ); _rc=$?
eq 'missing iface snapshot pass-through' "$(argc_of)" '3'
eq 'missing iface snapshot no date' "$(cat "$DATE_COUNT")" '0'

printf 'lan2\n' > "$T/iface"
fresh_cap custom_iface
SRUN_CODEC_TEST_NOW='2026-12-18 01:02:03'; SRUN_CODEC_TEST_EPOCH=1797526923; export SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
run_wrap rp-pppoe.so debug ipparam lan2; _rc=$?
eq 'custom iface exit' "$_rc" '0'
eq 'custom iface argc' "$(argc_of)" '8'
eq_name 'custom iface Name' "$(arg_hex 6)" "$(arg_len 6)" "$GOLD_HEX" 42
eq 'custom iface password from lan2' "$(arg_text 8)" 'fixture-lan2-password'
printf 'wan\n' > "$T/iface"
unset SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH

# 2) 18:05:44 注入：四→五位边界，长度 43；注入时不调用 date。
fresh_cap dusk
SRUN_CODEC_TEST_NOW='2026-12-18 18:05:44'; SRUN_CODEC_TEST_EPOCH=1797588344; export SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
run_wrap rp-pppoe.so debug ipparam wan; _rc=$?
eq 'dusk exit status' "$_rc" '0'
eq_name 'dusk Name' "$(arg_hex 6)" "$(arg_len 6)" "$DUSK_HEX" 43
eq 'injected time does not call date' "$(cat "$DATE_COUNT")" '0'

# 3) teacher / other：realm 改变、长度不是 43，但 wrapper 依然接受。
fresh_cap teacher
printf 'nchu.edu.cn\n' > "$T/realm"; printf 'teacher\n' > "$T/identity"
SRUN_CODEC_TEST_NOW='2026-12-18 01:02:03'; SRUN_CODEC_TEST_EPOCH=1797526923
run_wrap rp-pppoe.so debug ipparam wan; _rc=$?
eq 'teacher exit status' "$_rc" '0'
eq_name 'teacher Name' "$(arg_hex 6)" "$(arg_len 6)" "$TEACHER_HEX" 38
fresh_cap other
printf 'tmp\n' > "$T/realm"; printf 'other\n' > "$T/identity"
run_wrap rp-pppoe.so debug ipparam wan; _rc=$?
eq 'other exit status' "$_rc" '0'
eq_name 'other Name' "$(arg_hex 6)" "$(arg_len 6)" "$OTHER_HEX" 30
printf 'stu.nchu.edu.cn\n' > "$T/realm"; printf 'student\n' > "$T/identity"
unset SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH

# 4) 非 PPPoE 与 disabled：原样 exec 到 pppd.real，不注入 user/password。
fresh_cap passthru
run_wrap debug nodetach; _rc=$?
eq 'passthru exit' "$_rc" '0'
eq 'passthru argc' "$(argc_of)" '2'
eq 'passthru arg1' "$(arg_text 1)" 'debug'
eq 'passthru arg2' "$(arg_text 2)" 'nodetach'
eq 'passthru no date' "$(cat "$DATE_COUNT")" '0'
fresh_cap disabled
SRUN_ENABLED_FILE=$T/no-enabled run_wrap rp-pppoe.so debug ipparam wan; _rc=$?
eq 'disabled exit' "$_rc" '0'
eq 'disabled argc' "$(argc_of)" '4'
eq 'disabled date count 0' "$(cat "$DATE_COUNT")" '0'

# 5) 非法账号 / 过旧时间必须 fail closed，且不能调用 pppd.real。
fresh_cap bad
printf 'bad account\n' > "$T/badaccount"
if SRUN_ACCOUNT_FILE=$T/badaccount run_wrap rp-pppoe.so ipparam wan >/dev/null 2>&1; then bad 'bad account fail closed'; else ok 'bad account fail closed'; fi
LABEL='bad account never execs pppd.real'; is_false test -f "$CAPDIR/argc"
printf '20230001\n' > "$T/account"
fresh_cap oldtime
SRUN_CODEC_TEST_NOW='2024-12-31 23:59:59'; SRUN_CODEC_TEST_EPOCH=1735660799; export SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
if run_wrap rp-pppoe.so ipparam wan >/dev/null 2>&1; then bad 'old time fail closed'; else ok 'old time fail closed'; fi
LABEL='old time never execs pppd.real'; is_false test -f "$CAPDIR/argc"

[ "${KEEP:-0}" = 1 ] || rm -rf "$T"
[ "${KEEP:-0}" = 1 ] && printf 'kept: %s\n' "$T"
printf '\n=== wrapper: %s 通过, %s 失败 ===\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
