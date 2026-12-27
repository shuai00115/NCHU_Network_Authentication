#!/bin/sh
# test-migrate.sh -- 旧 token/offset 模型迁移与回滚的离线测试
# 只用合成 token；不访问路由器、真实账号或网络。

TESTDIR=$(cd "$(dirname "$0")" && pwd)
FILES=$(cd "$TESTDIR/../files" && pwd)
ACTDIR=$FILES/usr/libexec/srun
LIB=$ACTDIR/lib.sh
CODEC=$ACTDIR/codec.sh
ROOT=$(cd "$TESTDIR/../../.." && pwd)
WRAPPER=$FILES/usr/share/srun/pppd-wrapper.sh
WORK=${WORK:-${TMPDIR:-/tmp}/srun-test}
PASSED=0; FAILED=0; SC=''; D=''; OUT=''; RC=0
ok() { PASSED=$((PASSED+1)); printf 'ok    %-17s %s\n' "$SC" "$*"; }
bad() { FAILED=$((FAILED+1)); printf 'FAIL  %-17s %s\n' "$SC" "$*"; }
check() { _d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$_d"; else bad "$_d"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2] expected [$3]"; fi; }
has() { grep -q -- "$1" "$OUT" 2>/dev/null; }
hasnt() { ! grep -q -- "$1" "$OUT" 2>/dev/null; }
put() { mkdir -p "$D/${1%/*}"; printf '%s' "$2" > "$D/$1"; }
uci_set() { _n=$(printf '%s' "$1" | tr '.@[]' '_____'); mkdir -p "$D/uci"; printf '%s\n' "$2" > "$D/uci/$_n"; }
uci_get() { cat "$D/uci/$(printf '%s' "$1" | tr '.@[]' '_____')" 2>/dev/null | tr -d '\r\n'; }
file_has() { grep -qF -- "$2" "$1" 2>/dev/null; }
file_lacks() { ! grep -qF -- "$2" "$1" 2>/dev/null; }

# 合成旧账号 20230001 的旧格式 token；仅用于迁移测试。
LEGACY_TOKEN=3634363734343435
LEGACY_OFFSET=392

new_legacy_case() {
    SC=$1
    D=$WORK/$SC
    rm -rf "$D"; mkdir -p "$D/uci" "$D/etc" "$D/tmp" "$D/mock" "$D/sbin" "$D/config" "$D/etc/srun"
    : > "$D/config/srun"
	mkdir -p "$D/etc/config" "$D/mock/sys-net" "$D/uci-delta"
	: > "$D/etc/config/network"
	: > "$D/etc/config/dhcp"
    uci_set srun.main srun
    uci_set srun.main.enabled 1
    uci_set srun.main.account ''
    uci_set srun.main.identity student
    uci_set srun.main.realm_override ''
    uci_set srun.main.realm stu.nchu.edu.cn
    uci_set srun.main.counter_offset "$LEGACY_OFFSET"
    uci_set srun.main.token_file "$D/etc/srun.token"
    uci_set srun.main.verify_name_length 1
    uci_set srun.main.autodial 0
    uci_set srun.main.wait_seconds 900
    uci_set srun.main.require_time 1
    uci_set srun.main.log_file "$D/tmp/srun-pppd.log"
    uci_set srun.main.wan_iface wan
    uci_set network.wan interface
    uci_set network.wan.proto pppoe
    uci_set network.wan.password synthetic-password-20230001
    uci_set dhcp.@dnsmasq[0].rebind_domain nchu.edu.cn
    uci_set dhcp.@dnsmasq[0].rebind_protection 1
    uci_set dhcp.lan.ra disabled
    uci_set dhcp.lan.dhcpv6 disabled
    put etc/srun.token $LEGACY_TOKEN
    put etc/srun.offset $LEGACY_OFFSET
    put etc/srun.realm stu.nchu.edu.cn
    put etc/srun.enabled ''
    put etc/srun.manual ''
    put etc/srun/pppd-wrapper.sh '#!/bin/sh
# Route A: pppd wrapper for Srun S4.
# legacy fixture: no codec reference
exec /usr/sbin/pppd.real "$@"
'
    cp "$D/etc/srun/pppd-wrapper.sh" "$D/sbin/pppd"
    chmod 755 "$D/sbin/pppd" 2>/dev/null || :
    put sbin/pppd.real '#!/bin/sh
echo pppd version 2.4.8-stub
'
	chmod 755 "$D/sbin/pppd.real" || exit 1
    put mock/ntpd ''
    put mock/ifstatus.json '{ "proto":"pppoe", "up": false, "pending": false, "l3_device": "pppoe-wan" }'
    put mock/ip4.txt ''
    put mock/ip6.txt ''
}
export_env() {
    SRUN_LIB=$LIB
    SRUN_CODEC=$CODEC
    SRUN_ETC=$D/etc
    SRUN_UCI_FILE=$D/config/srun
    SRUN_TMP=$D/tmp
    SRUN_PPPD=$D/sbin/pppd
    SRUN_PPPD_REAL=$D/sbin/pppd.real
    SRUN_WRAPPER_SRC_PKG=$WRAPPER
    SRUN_PPPD_PLUGIN_DIR=$D/plugin
    SRUN_UCI_DELTA_DIR=$D/uci-delta
    SRUN_DNSMASQ_INIT=$D/no-dnsmasq-init
    M_SC_DIR=$D
    SRUN_CODEC_TEST_NOW='2026-12-18 01:02:03'
    SRUN_CODEC_TEST_EPOCH=1797526923
    export SRUN_LIB SRUN_CODEC SRUN_ETC SRUN_UCI_FILE SRUN_TMP SRUN_PPPD SRUN_PPPD_REAL
    export SRUN_WRAPPER_SRC_PKG SRUN_PPPD_PLUGIN_DIR M_SC_DIR
    export SRUN_UCI_DELTA_DIR SRUN_DNSMASQ_INIT
    export SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
}
run_mig() { export_env; sh "$TESTDIR/run-action.sh" migrate.sh "$@" > "$D/out.json" 2> "$D/err.txt"; RC=$?; OUT=$D/out.json; }
run_status() { export_env; sh "$TESTDIR/run-action.sh" status.sh "$@" > "$D/status.json" 2> "$D/status.err"; RC=$?; OUT=$D/status.json; }
run_dial() { export_env; sh "$TESTDIR/run-action.sh" dial.sh "$@" > "$D/out.json" 2> "$D/err.txt"; RC=$?; OUT=$D/out.json; }
run_uci_defaults() {
    export_env
    ( . "$TESTDIR/mocks.sh"; . "$FILES/etc/uci-defaults/90_srun" ) > "$D/out.json" 2> "$D/err.txt"
    RC=$?; OUT=$D/out.json
}

# ---------- 1. 只读检查、确认迁移、回滚 ----------
new_legacy_case valid
cp "$D/sbin/pppd" "$D/pppd.before"; cp "$D/etc/srun.token" "$D/token.before"; cp "$D/etc/srun.offset" "$D/offset.before"
run_mig --check
eq 'check rc' "$RC" '0'
check 'check ok=true' has '"ok":true'
check 'check ready=true' has '"ready":true'
check 'candidate account_len=8' has '"account_len":8'
check 'candidate student' has '"identity":"student"'
check 'candidate realm' has '"realm":"stu.nchu.edu.cn"'
check 'candidate byte_sum' has '"byte_sum":"392"'
check 'candidate old_offset' has '"old_offset":"392"'
check 'check 不泄露完整账号' hasnt '20230001'
check 'check 不泄露 token/encoded' hasnt '3634363734343435'
check 'check 不泄露完整 Name' hasnt '{S4}'
check 'check 不写文件' cmp -s "$D/sbin/pppd" "$D/pppd.before"
check 'check 不动 token' cmp -s "$D/etc/srun.token" "$D/token.before"
check 'check 无备份目录' test ! -e "$D/etc/srun/backups"

run_mig --confirm
eq 'confirm rc' "$RC" '0'
check 'confirm ok=true' has '"ok":true'
check 'confirm migrated=true' has '"migrated":true'
check 'confirm 不泄露完整账号' hasnt '20230001'
check 'confirm 不泄露 token' hasnt '3634363734343435'
eq 'UCI account 已写入' "$(uci_get srun.main.account)" '20230001'
eq 'UCI identity student' "$(uci_get srun.main.identity)" 'student'
check 'UCI 旧 offset 已移除' test ! -f "$D/uci/srun_main_counter_offset"
check 'UCI 旧 realm 已移除' test ! -f "$D/uci/srun_main_realm"
check 'UCI 旧 token_file 已移除' test ! -f "$D/uci/srun_main_token_file"
check 'UCI 旧 verify 已移除' test ! -f "$D/uci/srun_main_verify_name_length"
eq 'runtime account' "$(tr -d '\r\n' < "$D/etc/srun.account")" '20230001'
eq 'runtime identity' "$(tr -d '\r\n' < "$D/etc/srun.identity")" 'student'
eq 'runtime realm' "$(tr -d '\r\n' < "$D/etc/srun.realm")" 'stu.nchu.edu.cn'
check 'account mode marker' test -f "$D/etc/srun/.account-mode"
check '新 wrapper 已安装' cmp -s "$D/sbin/pppd" "$WRAPPER"
check '新 wrapper 持久源' cmp -s "$D/etc/srun/pppd-wrapper.sh" "$WRAPPER"
check 'codec 持久副本' cmp -s "$D/etc/srun/codec.sh" "$CODEC"
check '旧 token 未删除' cmp -s "$D/etc/srun.token" "$D/token.before"
check '旧 offset 未删除' cmp -s "$D/etc/srun.offset" "$D/offset.before"
_bid=$(cat "$D/etc/srun/backups/latest" 2>/dev/null); _bk="$D/etc/srun/backups/$_bid"
check '备份存在' test -n "$_bid" -a -d "$_bk"
check '备份含旧 token' grep -q 'srun.token' "$_bk/manifest"
check '备份含旧 UCI 值' test -f "$_bk/uci_counter_offset.v"
check '备份含旧 wrapper' grep -q 'pppd-wrapper.sh' "$_bk/manifest"
check '备份可读旧 token' grep -rqF '3634363734343435' "$_bk"
run_status --fast
eq 'migrated status rc' "$RC" '0'
check 'migrated model=account' has '"model": "account"'
check 'migrated auth.ok=true' has '"auth": {'
check 'migrated name_len=42' has '"name_len": 42'
check 'migrated no account leak' hasnt '20230001'
check 'migrated no encoded leak' hasnt '3634363734343435'
check 'migrated no {S4} leak' hasnt '{S4}'

cp "$D/sbin/pppd.real" "$D/real.before"
put sbin/pppd.real '#!/bin/sh
echo pppd version 2.5.1-new
'
run_mig --rollback "$_bid"
check 'rollback 拦截已更新的原版' test "$RC" -ne 0
check 'rollback 不降级原版' grep -q '2.5.1-new' "$D/sbin/pppd.real"
check 'rollback 拒绝时保留账号标记' test -f "$D/etc/srun/.account-mode"
cp "$D/real.before" "$D/sbin/pppd.real"
cp "$D/sbin/pppd" "$D/new.wrapper"
put sbin/pppd '#!/bin/sh
echo pppd version 2.5.2-new
'
run_mig --rollback "$_bid"
check 'rollback 拦截系统新装的拨号程序' test "$RC" -ne 0
check 'rollback 不覆盖系统新装的拨号程序' grep -q '2.5.2-new' "$D/sbin/pppd"
cp "$D/new.wrapper" "$D/sbin/pppd"
# 旧清单可能要求恢复整个 DHCP 和归档副本，必须忽略。
printf '0|%s|old_dhcp\n0|%s|old_prev\n' "$D/etc/config/dhcp" "$D/sbin/pppd.real.prev" >> "$_bk/manifest"
put etc/config/dhcp 'later change'
put sbin/pppd.real.prev 'new archive'
uci_set srun.main.wait_seconds 123
run_mig --rollback "$_bid"
check 'rollback 保留迁移后的 DHCP 配置' grep -qx 'later change' "$D/etc/config/dhcp"
check 'rollback 保留归档副本' grep -qx 'new archive' "$D/sbin/pppd.real.prev"
eq 'rollback 保留迁移后修改的无关字段' "$(uci_get srun.main.wait_seconds)" 123
eq 'rollback 保留用户原有白名单' "$(uci_get dhcp.@dnsmasq[0].rebind_domain)" nchu.edu.cn
eq 'rollback rc' "$RC" '0'
check 'rollback ok=true' has '"ok":true'
eq 'rollback UCI account 空' "$(uci_get srun.main.account)" ''
eq 'rollback UCI counter_offset' "$(uci_get srun.main.counter_offset)" '392'
eq 'rollback UCI realm' "$(uci_get srun.main.realm)" 'stu.nchu.edu.cn'
check 'rollback 旧 realm field back' test -f "$D/uci/srun_main_realm"
check 'rollback account 运行期文件被删' test ! -e "$D/etc/srun.account"
check 'rollback account 标记被删' test ! -e "$D/etc/srun/.account-mode"
check 'rollback 旧 wrapper 安装回' cmp -s "$D/sbin/pppd" "$D/pppd.before"
check 'rollback 旧 wrapper 源恢复' cmp -s "$D/etc/srun/pppd-wrapper.sh" "$D/pppd.before"
check 'rollback 旧 token 原封不动' cmp -s "$D/etc/srun.token" "$D/token.before"
check 'rollback 旧 offset 原封不动' cmp -s "$D/etc/srun.offset" "$D/offset.before"
check 'rollback codec 持久副本清理' test ! -e "$D/etc/srun/codec.sh"
run_status --fast
check 'rollback status model=legacy' has '"model": "legacy"'
check 'rollback status legacy_pending=true' has '"legacy_pending": true'
check 'rollback status not unconfigured' hasnt '"state": "unconfigured"'

# ---------- 2. 错误输入必须拒绝且不改状态 ----------
new_legacy_case bad_offset
uci_set srun.main.counter_offset 411
cp "$D/sbin/pppd" "$D/pppd.before"; cp "$D/etc/srun.token" "$D/token.before"
run_mig --check
check 'bad offset check 非零' test "$RC" -ne 0
check 'bad offset check ready=false' has '"ready":false'
run_mig --confirm
check 'bad offset confirm 非零' test "$RC" -ne 0
check 'bad offset 未写 UCI account' test "$(uci_get srun.main.account)" = ''
check 'bad offset wrapper 未变' cmp -s "$D/sbin/pppd" "$D/pppd.before"
check 'bad offset token 未变' cmp -s "$D/etc/srun.token" "$D/token.before"
check 'bad offset 无备份目录' test ! -e "$D/etc/srun/backups"

new_legacy_case uppercase_token
put etc/srun.token 6A35363738393A3B
put etc/srun.offset 466
uci_set srun.main.counter_offset 466
run_mig --check; check 'uppercase token rejected' test "$RC" -ne 0
run_mig --confirm; check 'uppercase confirm non-zero' test "$RC" -ne 0
check 'uppercase 未迁移' test "$(uci_get srun.main.account)" = ''

new_legacy_case bad_chars
put etc/srun.token 2424242424242424
put etc/srun.offset 256
uci_set srun.main.counter_offset 256
run_mig --check; check 'decoded whitespace rejected' test "$RC" -ne 0

new_legacy_case bad_length
put etc/srun.token 3634
run_mig --check; check 'short token rejected' test "$RC" -ne 0

new_legacy_case non_numeric_offset
uci_set srun.main.counter_offset abc
run_mig --check; check 'non-numeric offset rejected' test "$RC" -ne 0

# 模拟确认后、切换前失败：必须自动恢复旧 UCI 与文件。
new_legacy_case failed_apply
cp "$D/sbin/pppd" "$D/pppd.before"; cp "$D/etc/srun.token" "$D/token.before"
export_env
SRUN_WRAPPER_SRC_PKG="$D/no-such-wrapper" sh "$TESTDIR/run-action.sh" migrate.sh --confirm > "$D/out.json" 2> "$D/err.txt"
RC=$?; OUT=$D/out.json
check 'failed apply rc nonzero' test "$RC" -ne 0
check 'failed apply reports rollback' has '已从备份恢复旧配置'
check 'failed apply restores UCI account' test "$(uci_get srun.main.account)" = ''
check 'failed apply restores old offset' test "$(uci_get srun.main.counter_offset)" = '392'
check 'failed apply restores old realm field' test -f "$D/uci/srun_main_realm"
check 'failed apply wrapper unchanged' cmp -s "$D/sbin/pppd" "$D/pppd.before"
check 'failed apply no account marker' test ! -e "$D/etc/srun/.account-mode"
check 'failed apply no runtime account' test ! -e "$D/etc/srun.account"
check 'failed apply token unchanged' cmp -s "$D/etc/srun.token" "$D/token.before"

# ---------- 3. 未确认迁移的旧现场保持可拨号；90_srun 不自动迁 ----------
new_legacy_case legacy_dial
run_dial --wait 1
check 'legacy dial allowed' test -f "$D/mock/ifup.calls"
check 'legacy dial not rejected' hasnt '"ok":false'
run_mig --check; check 'dial does not migrate' test "$(uci_get srun.main.account)" = ''

new_legacy_case script_import
rm -f "$D/uci/srun_main_enabled" "$D/uci/srun_main_counter_offset" "$D/uci/srun_main_token_file"
run_uci_defaults
eq '纯脚本安装首次继承启用标记' "$(uci_get srun.main.enabled)" 1
uci_set srun.main.enabled 0
run_uci_defaults
eq '用户显式停用优先于旧标记' "$(uci_get srun.main.enabled)" 0

new_legacy_case owned_dns
uci_set srun.compat.rebind_whitelist 1
uci_set dhcp.@dnsmasq[0].rebind_domain corp.example
run_mig --confirm
check '迁移已添加托管白名单' test -f "$D/etc/srun/rebind-managed"
uci_set dhcp.@dnsmasq[0].rebind_domain 'corp.example nchu.edu.cn later.example'
run_mig --rollback
eq '托管白名单可撤销' "$RC" 0
eq '仅移除迁移新增的托管域' "$(uci_get dhcp.@dnsmasq[0].rebind_domain | tr -d ' ')" 'corp.examplelater.example'
check '撤销后移除标记' test ! -e "$D/etc/srun/rebind-managed"

new_legacy_case uci_defaults
cp "$D/sbin/pppd" "$D/pppd.before"; cp "$D/etc/srun.token" "$D/token.before"
run_uci_defaults
eq '90_srun rc' "$RC" '0'
check '90_srun reports migration pending' has '不自动迁移'
check '90_srun keeps account empty' test "$(uci_get srun.main.account)" = ''
check '90_srun keeps offset old' test "$(uci_get srun.main.counter_offset)" = '392'
check '90_srun keeps wrapper' cmp -s "$D/sbin/pppd" "$D/pppd.before"
check '90_srun keeps token' cmp -s "$D/etc/srun.token" "$D/token.before"
check '90_srun no backup' test ! -e "$D/etc/srun/backups"

printf '\n=== migrate: %s 通过, %s 失败 ===\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
