#!/bin/sh
# =============================================================================
# test-v021.sh -- v0.2.1 稳定性修复的离线回归（BusyBox / mock，无真机）
#
# 覆盖：pppd 安全安装/备份/自愈/升级/卸载、默认停用、配置事务与回滚、
# DNS 白名单、自定义 WAN、redial 阶段与超时、错误码、状态诚实性、脱敏、锁。
# 仅使用独立临时目录和合成账号/密码；不访问真实路由器或网络。
# =============================================================================

TESTDIR=$(cd "$(dirname "$0")" && pwd)
FILES=$(cd "$TESTDIR/../files" && pwd)
ACTDIR=$FILES/usr/libexec/srun
LIB=$ACTDIR/lib.sh
CODEC=$ACTDIR/codec.sh
ROOT=$(cd "$TESTDIR/../../.." && pwd)
WRAPPER=$FILES/usr/share/srun/pppd-wrapper.sh
WORK=${WORK:-${TMPDIR:-/tmp}/srun-test}
BASE=$WORK/v021
mkdir -p "$BASE" || exit 1
PASSED=0; FAILED=0; SC=''; D=''; OUT=''; RC=0
ACCOUNT_UNDER_TEST=20230001
ENCODED_UNDER_TEST=3634363734343435
IDENTITY_UNDER_TEST=student
REALM_UNDER_TEST=stu.nchu.edu.cn
TEST_NOW='2026-12-18 01:02:03'
TEST_EPOCH=1797526923

ok() { PASSED=$((PASSED+1)); printf 'ok    %-24s %s\n' "$SC" "$*"; }
bad() { FAILED=$((FAILED+1)); printf 'FAIL  %-24s %s\n' "$SC" "$*"; }
check() { _d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$_d"; else bad "$_d"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got [$2] expected [$3]"; fi; }
has() { grep -q -- "$1" "$OUT" 2>/dev/null; }
hasnt() { ! grep -q -- "$1" "$OUT" 2>/dev/null; }
put() { mkdir -p "${D}/${1%/*}" 2>/dev/null; printf '%s' "$2" > "$D/$1"; }
uci_set() {
	_n=$(printf '%s' "$1" | tr '.@[]' '_____')
	mkdir -p "$D/uci"
	printf '%s\n' "$2" > "$D/uci/$_n"
}
ug() { tr -d '\r\n' < "$D/uci/$(printf '%s' "$1" | tr '.@[]' '_____')" 2>/dev/null; }
no_temp_files() { [ "$(find "$D" \( -name '*.srun-stage*' -o -name '*.srun-tmp*' \) -print 2>/dev/null | wc -l | tr -d ' ')" = 0 ]; }

new_case() {
	SC=$1; D=$BASE/$SC
	rm -rf "$D"
	mkdir -p "$D/uci" "$D/etc/srun" "$D/tmp" "$D/mock" "$D/sbin" "$D/config" "$D/uci-delta"
	: > "$D/config/srun"
	mkdir -p "$D/etc/config" "$D/mock/sys-net" "$D/uci-delta"
	: > "$D/etc/config/network"
	: > "$D/etc/config/dhcp"
	uci_set srun.main srun
	uci_set srun.main.enabled 1
	uci_set srun.main.account "$ACCOUNT_UNDER_TEST"
	uci_set srun.main.identity "$IDENTITY_UNDER_TEST"
	uci_set srun.main.realm_override ''
	uci_set srun.main.autodial 0
	uci_set srun.main.wait_seconds 900
	uci_set srun.main.require_time 1
	uci_set srun.main.log_file "$D/tmp/srun-pppd.log"
	uci_set srun.main.wan_iface wan
	uci_set srun.compat.rebind_whitelist 1
	uci_set network.wan interface
	uci_set network.wan.proto pppoe
	uci_set network.wan.password synthetic-password-20230001
	uci_set dhcp.@dnsmasq[0].rebind_domain nchu.edu.cn
	uci_set dhcp.@dnsmasq[0].rebind_protection 1
	uci_set dhcp.@dnsmasq[0].rebind_localhost 1
	uci_set dhcp.lan.ra disabled
	uci_set dhcp.lan.dhcpv6 disabled
	put etc/srun.account "$ACCOUNT_UNDER_TEST"
	put etc/srun.identity student
	put etc/srun.realm stu.nchu.edu.cn
	put etc/srun.wan-iface wan
	put etc/srun.log-file "$D/tmp/srun-pppd.log"
	put etc/srun/.account-mode ''
	put etc/srun.enabled ''
	put etc/srun.manual ''
	cp "$WRAPPER" "$D/etc/srun/pppd-wrapper.sh"
	cp "$WRAPPER" "$D/sbin/pppd"
	chmod 755 "$D/sbin/pppd" || exit 1
	put sbin/pppd.real '#!/bin/sh
echo pppd version 2.4.8-stub
'
	chmod 755 "$D/sbin/pppd.real" || exit 1
	put mock/ifstatus.json '{"up":false,"pending":false,"l3_device":"pppoe-wan","proto":"pppoe"}'
	put mock/ifstatus-down.json '{"up":false,"pending":false,"l3_device":"pppoe-wan","proto":"pppoe"}'
	put mock/ifstatus-up.json '{"up":true,"pending":false,"l3_device":"pppoe-wan","proto":"pppoe","uptime":20,"dns-server":["10.1.1.1"]}'
	put mock/ip4-up.txt '2: pppoe-wan: <POINTOPOINT,UP,LOWER_UP> mtu 1492
    inet 10.31.0.79 peer 10.31.0.1/32 scope global pppoe-wan'
	put mock/ip4.txt ''
	put mock/ip6.txt ''
	put mock/logread.txt ''
	put mock/ntpd ''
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
	SRUN_DNSMASQ_INIT=$D/dnsmasq-init
	SRUN_LOCK_DIR=$D/tmp/srun.lock
	SRUN_LOCK_WAIT=0
	M_SC_DIR=$D
	if [ -f "$D/mock/badtime" ]; then
		SRUN_CODEC_TEST_NOW='1970-01-01 00:00:00'
		SRUN_CODEC_TEST_EPOCH=0
	else
		SRUN_CODEC_TEST_NOW=$TEST_NOW
		SRUN_CODEC_TEST_EPOCH=$TEST_EPOCH
	fi
	export SRUN_LIB SRUN_CODEC SRUN_ETC SRUN_UCI_FILE SRUN_TMP SRUN_PPPD SRUN_PPPD_REAL
	export SRUN_WRAPPER_SRC_PKG SRUN_PPPD_PLUGIN_DIR SRUN_UCI_DELTA_DIR SRUN_DNSMASQ_INIT
	export SRUN_LOCK_DIR SRUN_LOCK_WAIT M_SC_DIR SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
}

capture_action() {
	export_env
	( sh "$TESTDIR/run-action.sh" "$@" ) > "$D/out.json" 2> "$D/err.txt"
	RC=$?; OUT=$D/out.json
	return 0
}
capture_status() { capture_action status.sh "$@"; }
capture_diag() { capture_action diag.sh "$@"; }
run_90() {
	export_env
	( . "$TESTDIR/mocks.sh"; . "$FILES/etc/uci-defaults/90_srun" ) > "$D/out.json" 2> "$D/err.txt"
	RC=$?; OUT=$D/out.json
	return 0
}
wan_up() { cp "$D/mock/ifstatus-up.json" "$D/mock/ifstatus.json"; cp "$D/mock/ip4-up.txt" "$D/mock/ip4.txt"; }
wan_down() { cp "$D/mock/ifstatus-down.json" "$D/mock/ifstatus.json"; : > "$D/mock/ip4.txt"; }

if [ "${REPAIR_ONLY:-0}" = 1 ]; then
	. "$TESTDIR/repair-cases.sh"
	printf '\n=== repair: %s 通过, %s 失败 ===\n' "$PASSED" "$FAILED"
	[ "$FAILED" -eq 0 ]
	exit $?
fi

printf '工作目录：%s\n' "$BASE"
check '包内不预设 enabled，交由 90_srun 初始化' test "$(grep -c '^[[:space:]]*option enabled ' "$FILES/etc/config/srun")" = 0

# ============================================================ 1. 全新安装 / 默认停用
new_case fresh_install
rm -rf "$D/uci" "$D/etc" "$D/uci-delta"
mkdir -p "$D/uci" "$D/etc/srun" "$D/uci-delta"
: > "$D/config/srun"
put sbin/pppd '#!/bin/sh
echo pppd version 2.4.8-original
'
cp "$D/sbin/pppd" "$D/sbin/pppd.orig"
rm -f "$D/sbin/pppd.real"
run_90
eq '90_srun exit' "$RC" '0'
eq 'fresh default enabled=0' "$(ug srun.main.enabled)" '0'
eq 'fresh default account empty' "$(ug srun.main.account)" ''
check 'fresh no enabled marker' test ! -e "$D/etc/srun.enabled"
check 'fresh pppd untouched' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.orig"
check 'fresh no pppd.real' test ! -e "$D/sbin/pppd.real"
capture_action apply.sh --heal
check 'fresh apply --heal ok' has '"ok":true'
check 'fresh still original pppd' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.orig"
check 'fresh still no pppd.real' test ! -e "$D/sbin/pppd.real"
check 'fresh still no enabled marker' test ! -e "$D/etc/srun.enabled"
capture_status --fast
check 'fresh state unconfigured' has '"state": "unconfigured"'
check 'fresh setup unconfigured' has '"setup_state": "unconfigured"'
check 'fresh state_code UNCONFIGURED' has '"state_code": "UNCONFIGURED"'
check 'fresh active=false' has '"active": false'
check 'fresh not broken' hasnt '"state": "broken"'
check 'fresh no auth claim' hasnt '已认证'

# ============================================================ 2. 自定义 WAN + 密码提交
new_case custom_iface
uci_set network.lanppp interface
uci_set network.lanppp.proto pppoe
uci_set network.lanppp.password old-lanppp-password
uci_set srun.main.wan_iface lanppp
SRUN_NEW_PASSWORD='synthetic-new-password-2026'; export SRUN_NEW_PASSWORD
capture_action apply.sh --commit
unset SRUN_NEW_PASSWORD
check 'custom iface apply ok' has '"ok":true'
check 'custom iface code OK' has '"code":"OK"'
eq 'runtime iface lanppp' "$(tr -d '\r\n' < "$D/etc/srun.wan-iface")" 'lanppp'
eq 'network lanppp password saved' "$(ug network.lanppp.password)" 'synthetic-new-password-2026'
eq 'network wan password untouched' "$(ug network.wan.password)" 'synthetic-password-20230001'
check 'commit srun called' grep -qx srun "$D/mock/uci.commit.calls"
check 'commit network called' grep -qx network "$D/mock/uci.commit.calls"
check 'no ifup/ifdown on save' test ! -e "$D/mock/ifup.calls" -a ! -e "$D/mock/ifdown.calls"
check 'apply output no password' hasnt 'synthetic-new-password-2026'
check 'apply output no account' hasnt "$ACCOUNT_UNDER_TEST"
check 'apply output no encoded' hasnt "$ENCODED_UNDER_TEST"
check 'no stage temp after custom apply' no_temp_files

# 不存在的接口 / 非 PPPoE / 非法接口名
new_case iface_missing
uci_set srun.main.wan_iface no_such_wan
capture_action apply.sh --commit
check 'missing iface fails' has '"ok":false'
check 'missing iface code' has '"code":"IFACE_NOT_FOUND"'
check 'missing iface no commit' test ! -e "$D/mock/uci.commit.calls"
eq 'missing iface runtime unchanged' "$(tr -d '\r\n' < "$D/etc/srun.wan-iface")" 'wan'
capture_status --fast
check 'missing iface status invalid' has '"setup_state": "invalid_config"'
check 'missing iface state_code' has '"state_code": "CONFIG_INVALID"'
check 'missing iface warning text' has '不存在'

new_case iface_not_pppoe
uci_set network.lanstatic interface
uci_set network.lanstatic.proto static
uci_set srun.main.wan_iface lanstatic
capture_action apply.sh --commit
check 'non-pppoe fails' has '"ok":false'
check 'non-pppoe code' has '"code":"IFACE_NOT_PPPOE"'
check 'non-pppoe no commit' test ! -e "$D/mock/uci.commit.calls"

new_case iface_badname
uci_set srun.main.wan_iface 'bad iface'
capture_action apply.sh --commit
check 'bad iface name fails' has '"ok":false'
check 'bad iface name code' has '"code":"CONFIG_INVALID"'

# ============================================================ 3. 停用 / 无效配置
new_case disable_behavior
uci_set srun.main.enabled 0
capture_action apply.sh --commit
check 'disable apply ok' has '"ok":true'
check 'disable removes enabled marker' test ! -e "$D/etc/srun.enabled"
check 'disable keeps wrapper in place' grep -qF 'Route A: pppd wrapper' "$D/sbin/pppd"
check 'disable no ifup/down' test ! -e "$D/mock/ifup.calls" -a ! -e "$D/mock/ifdown.calls"
capture_status --fast
check 'disable status disabled' has '"state": "disabled"'
check 'disable setup configured_disabled' has '"setup_state": "configured_disabled"'
check 'disable active false' has '"active": false'

new_case invalid_identity
uci_set srun.main.identity admin
capture_action apply.sh --commit
check 'invalid identity fails' has '"ok":false'
check 'invalid identity code' has '"code":"CONFIG_INVALID"'
check 'invalid identity no commit' test ! -e "$D/mock/uci.commit.calls"
eq 'invalid identity runtime unchanged' "$(tr -d '\r\n' < "$D/etc/srun.identity")" 'student'

new_case invalid_fields
uci_set srun.main.wait_seconds 99999
capture_action apply.sh --commit
check 'bad wait_seconds fails' has '"ok":false'
check 'bad wait_seconds no commit' test ! -e "$D/mock/uci.commit.calls"
uci_set srun.main.wait_seconds 900
uci_set srun.main.realm_override 'bad realm'
capture_action apply.sh --commit
check 'bad realm_override fails' has '"ok":false'
check 'bad realm_override msg' has 'realm'
check 'bad realm_override no commit' test ! -e "$D/mock/uci.commit.calls"

# ============================================================ 4. 提交/切换失败与回滚
new_case second_commit_fail
uci_set srun.main.identity teacher
put mock/uci-commit-fail-network ''
SRUN_NEW_PASSWORD='synthetic-second-commit-pass'; export SRUN_NEW_PASSWORD
capture_action apply.sh --commit
unset SRUN_NEW_PASSWORD
check 'network commit fail ok=false' has '"ok":false'
check 'network commit fail message' has 'uci commit network 失败'
check 'network commit fail code' has '"code":"UCI_COMMIT_FAILED"'
check 'srun commit was called' grep -qx srun "$D/mock/uci.commit.calls"
check 'network commit was called' grep -qx network "$D/mock/uci.commit.calls"
eq 'network commit fail runtime identity rolled back' "$(tr -d '\r\n' < "$D/etc/srun.identity")" 'student'
check 'network commit fail still enabled' test -f "$D/etc/srun.enabled"
check 'network commit fail no password leak' hasnt 'synthetic-second-commit-pass'

new_case runtime_mv_fail
uci_set srun.main.account 20230002
uci_set srun.main.identity teacher
put mock/fail-mv 'srun.account.srun-stage'
capture_action apply.sh --commit
check 'runtime mv fail ok=false' has '"ok":false'
check 'runtime mv fail code' has '"code":"SYSTEM_ERROR"'
check 'runtime mv fail message' has '切换运行期文件失败'
eq 'runtime mv fail account rolled back' "$(tr -d '\r\n' < "$D/etc/srun.account")" '20230001'
eq 'runtime mv fail identity rolled back' "$(tr -d '\r\n' < "$D/etc/srun.identity")" 'student'
check 'runtime mv fail temp cleaned' no_temp_files
rm -f "$D/mock/fail-mv"
capture_action apply.sh --commit
check 'retry after rollback ok' has '"ok":true'
eq 'retry runtime account updated' "$(tr -d '\r\n' < "$D/etc/srun.account")" '20230002'
eq 'retry runtime identity updated' "$(tr -d '\r\n' < "$D/etc/srun.identity")" 'teacher'

new_case chmod_fail
uci_set srun.main.account 20230002
put mock/fail-chmod '.srun-stage'
capture_action apply.sh --commit
check 'chmod fail ok=false' has '"ok":false'
check 'chmod fail code SYSTEM_ERROR' has '"code":"SYSTEM_ERROR"'
eq 'chmod fail account unchanged' "$(tr -d '\r\n' < "$D/etc/srun.account")" '20230001'
check 'chmod fail no commit' test ! -e "$D/mock/uci.commit.calls"
check 'chmod fail temp cleaned' no_temp_files

# 配置文件和临时文件名/权限意图：Windows 的 chmod 不生效，用 mock 记录请求
new_case perm_intent
uci_set srun.main.account 20230002
uci_set srun.main.identity teacher
: > "$D/mock/log-chmod"
capture_action apply.sh --commit
check 'chmod requested account 600' grep -q '600 .*srun.account.srun-stage' "$D/mock/chmod.calls"
check 'chmod requested identity 600' grep -q '600 .*srun.identity.srun-stage' "$D/mock/chmod.calls"
check 'chmod requested realm 600' grep -q '600 .*srun.realm.srun-stage' "$D/mock/chmod.calls"

# ============================================================ 5. pppd 安装/备份/自愈
new_case backup_copy_fail
put sbin/pppd '#!/bin/sh
echo pppd version 2.4.8-original
'
cp "$D/sbin/pppd" "$D/sbin/pppd.orig"
rm -f "$D/sbin/pppd.real"
put mock/fail-cp 'pppd.real.srun-stage'
capture_action apply.sh --heal
check 'backup copy fail ok=false' has '"ok":false'
check 'backup copy fail message' has '备份原版 pppd 失败'
check 'backup copy fail keeps original pppd' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.orig"
check 'backup copy fail no pppd.real' test ! -e "$D/sbin/pppd.real"
check 'backup copy fail temp cleaned' no_temp_files

new_case wrapper_install_fail
put sbin/pppd '#!/bin/sh
echo pppd version 2.4.8-original
'
cp "$D/sbin/pppd" "$D/sbin/pppd.orig"
rm -f "$D/sbin/pppd.real"
put mock/fail-cp 'sbin/pppd.srun-stage'
capture_action apply.sh --heal
check 'wrapper install fail ok=false' has '"ok":false'
check 'wrapper install fail message' has '安装 wrapper 到'
check 'wrapper install fail keeps original' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.orig"
check 'wrapper install fail no pppd.real' test ! -e "$D/sbin/pppd.real"
check 'wrapper install fail temp cleaned' no_temp_files

new_case pppd_missing
rm -f "$D/sbin/pppd" "$D/sbin/pppd.real"
capture_action apply.sh --heal
check 'pppd missing fails' has '"ok":false'
check 'pppd missing no wrapper' test ! -e "$D/sbin/pppd"

new_case pppd_noexec
put sbin/pppd '#!/bin/sh
echo pppd version 2.4.8-original
'
cp "$D/sbin/pppd" "$D/sbin/pppd.orig"
rm -f "$D/sbin/pppd.real"
SRUN_TEST_FORCE_NOEXEC="$D/sbin/pppd"; export SRUN_TEST_FORCE_NOEXEC
capture_action apply.sh --heal
unset SRUN_TEST_FORCE_NOEXEC
check 'pppd noexec fails' has '"ok":false'
check 'pppd noexec mentions not executable' has '不可执行'
check 'pppd noexec keeps original' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.orig"
check 'pppd noexec no pppd.real' test ! -e "$D/sbin/pppd.real"

new_case corrupt_backup
put sbin/pppd.real '#!/bin/sh
echo broken
'
capture_status --fast
check 'corrupt backup state broken' has '"state": "broken"'
check 'corrupt backup setup core_broken' has '"setup_state": "core_broken"'
check 'corrupt backup real_valid false' has '"real_valid": false'
capture_action apply.sh --heal
check 'corrupt backup heal fails' has '"ok":false'
check 'corrupt backup code' has '"code":"PPPD_BACKUP_INVALID"'
check 'corrupt backup wrapper untouched' grep -qF 'Route A: pppd wrapper' "$D/sbin/pppd"
cp "$WRAPPER" "$D/sbin/pppd.real"
capture_action apply.sh --heal
check 'wrapper-as-backup fails' has '"ok":false'
check 'wrapper-as-backup recognized' has '是项目的 pppd wrapper'

new_case heal_idempotent
cp "$D/sbin/pppd" "$D/sbin/pppd.before"
cp "$D/sbin/pppd.real" "$D/sbin/pppd.real.before"
capture_action apply.sh --heal
check 'heal first ok' has '"ok":true'
check 'heal first pppd unchanged' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.before"
check 'heal first pppd.real unchanged' cmp -s "$D/sbin/pppd.real" "$D/sbin/pppd.real.before"
capture_action apply.sh --heal
check 'heal second ok' has '"ok":true'
check 'heal second changed empty' grep -qF '"changed":[]' "$OUT"
check 'heal second pppd unchanged' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.before"
check 'heal second pppd.real unchanged' cmp -s "$D/sbin/pppd.real" "$D/sbin/pppd.real.before"

new_case upgrade_detect
put sbin/pppd.real '#!/bin/sh
echo pppd version 2.4.8-old
'
put sbin/pppd '#!/bin/sh
echo pppd version 2.4.8-new
'
capture_action apply.sh --heal
check 'upgrade detect ok' has '"ok":true'
check 'upgrade detect warning' has '系统升级'
check 'upgrade pppd is wrapper' grep -qF 'Route A: pppd wrapper' "$D/sbin/pppd"
check 'upgrade pppd.real is new original' grep -qF '2.4.8-new' "$D/sbin/pppd.real"
check 'upgrade old backup archived' grep -qF '2.4.8-old' "$D/sbin/pppd.real.prev"

# ============================================================ 6. 卸载恢复
new_case uninstall_ok
capture_action uninstall.sh --restore-pppd
check 'uninstall restore ok' has '"ok":true'
check 'uninstall restored true' has '"restored":true'
check 'uninstall pppd equals backup' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.real"
check 'uninstall pppd not wrapper' sh -c '! grep -qF "Route A: pppd wrapper" "$1"' sh "$D/sbin/pppd"
check 'uninstall disables marker' test ! -e "$D/etc/srun.enabled"

new_case uninstall_refuse
put sbin/pppd.real '#!/bin/sh
echo broken
'
cp "$D/sbin/pppd" "$D/sbin/pppd.before"
capture_action uninstall.sh --restore-pppd
check 'uninstall corrupt backup rejected' has '"ok":false'
check 'uninstall corrupt message' has '拒绝恢复'
check 'uninstall corrupt keeps wrapper' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.before"
cp "$WRAPPER" "$D/sbin/pppd.real"
capture_action uninstall.sh --restore-pppd
check 'uninstall wrapper backup rejected' has '"ok":false'
check 'uninstall wrapper backup mentions wrapper' has 'wrapper'

new_case uninstall_no_wrapper
put sbin/pppd '#!/bin/sh
echo pppd version 2.4.8-original
'
cp "$D/sbin/pppd" "$D/sbin/pppd.before"
capture_action uninstall.sh --restore-pppd
check 'uninstall no wrapper ok' has '"ok":true'
check 'uninstall no wrapper restored=false' has '"restored":false'
check 'uninstall no wrapper unchanged' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.before"

# ============================================================ 7. 重拨 / 动作错误码
new_case redial_online
wan_up
capture_action redial.sh --wait 2
check 'redial online rc' test "$RC" -eq 0
check 'redial online ok' has '"ok":true'
check 'redial online code' has '"code":"REDIAL_SUCCESS"'
check 'redial online message' has '重拨成功'
check 'redial online ifdown called' test -f "$D/mock/ifdown.calls"
check 'redial online ifup called' test -f "$D/mock/ifup.calls"
check 'redial final interface up' grep -q '"up":true' "$D/mock/ifstatus.json"

new_case redial_offline
capture_action redial.sh --wait 2
check 'redial offline rc' test "$RC" -eq 0
check 'redial offline success' has '"code":"REDIAL_SUCCESS"'
check 'redial offline ifup called' test -f "$D/mock/ifup.calls"
check 'redial offline no ifdown' test ! -e "$D/mock/ifdown.calls"

new_case redial_ifdown_fail
wan_up
put mock/ifdown-fail ''
capture_action redial.sh --wait 1
check 'redial ifdown fail rc' test "$RC" -ne 0
check 'redial ifdown fail ok=false' has '"ok":false'
check 'redial ifdown fail code' has '"code":"IFDOWN_FAILED"'
check 'redial ifdown fail message' has '断开失败'
check 'redial ifdown fail no ifup' test ! -e "$D/mock/ifup.calls"

new_case redial_down_timeout
wan_up
put mock/ifdown-stuck ''
capture_action redial.sh --wait 1
check 'redial down timeout rc' test "$RC" -ne 0
check 'redial down timeout code' has '"code":"TIMEOUT"'
check 'redial down timeout phase' has '"timeout_phase":"down"'
check 'redial down timeout message' has '断开超时'
check 'redial down timeout no ifup' test ! -e "$D/mock/ifup.calls"

new_case redial_ifup_fail
wan_up
put mock/ifup-fail ''
capture_action redial.sh --wait 1
check 'redial ifup fail rc' test "$RC" -ne 0
check 'redial ifup fail code' has '"code":"IFUP_FAILED"'
check 'redial ifup fail message' has '拨号失败'
check 'redial ifup fail ifdown called' test -f "$D/mock/ifdown.calls"

new_case redial_up_timeout
wan_up
rm -f "$D/mock/ifstatus-up.json" "$D/mock/ip4-up.txt"
capture_action redial.sh --wait 1
check 'redial up timeout rc' test "$RC" -ne 0
check 'redial up timeout code' has '"code":"TIMEOUT"'
check 'redial up timeout phase' has '"timeout_phase":"up"'
check 'redial up timeout message' has '等待连接超时'
check 'redial up timeout ifup called' test -f "$D/mock/ifup.calls"

new_case redial_phases
wan_up
capture_action redial.sh --phase down --wait 1
check 'phase down ok' has '"ok":true'
check 'phase down code DISCONNECTED' has '"code":"DISCONNECTED"'
check 'phase down no ifup yet' test ! -e "$D/mock/ifup.calls"
capture_action redial.sh --phase up --wait 1
check 'phase up ok' has '"ok":true'
check 'phase up code CONNECTED' has '"code":"CONNECTED"'
check 'phase up ifup called' test -f "$D/mock/ifup.calls"
_calls_before=$(wc -l < "$D/mock/ifup.calls")
capture_action redial.sh --phase up --wait 1
check 'phase up again refuses online' has '"code":"OLD_SESSION_PRESENT"'
check 'phase up again did not ifup' test "$(wc -l < "$D/mock/ifup.calls")" -eq "$_calls_before"

new_case dial_ifup_fail
put mock/ifup-fail ''
capture_action dial.sh
check 'dial ifup fail rc' test "$RC" -ne 0
check 'dial ifup fail code' has '"code":"IFUP_FAILED"'
check 'dial ifup fail ok=false' has '"ok":false'

new_case hangup_ifdown_fail
wan_up
put mock/ifdown-fail ''
capture_action hangup.sh
check 'hangup ifdown fail rc' test "$RC" -ne 0
check 'hangup ifdown fail code' has '"code":"IFDOWN_FAILED"'
check 'hangup ifdown fail ok=false' has '"ok":false'

new_case hangup_timeout
wan_up
put mock/ifdown-stuck ''
capture_action hangup.sh --wait 1
check 'hangup timeout rc' test "$RC" -ne 0
check 'hangup timeout code' has '"code":"TIMEOUT"'
check 'hangup timeout ok=false' has '"ok":false'
check 'hangup timeout message' has '断开超时'

new_case lock_busy
mkdir -p "$D/tmp/srun.lock"
printf '%s\n' "$$" > "$D/tmp/srun.lock/pid"
capture_action dial.sh
check 'lock busy rc' test "$RC" -ne 0
check 'lock busy code' has '"code":"LOCK_BUSY"'
check 'lock busy no ifup' test ! -e "$D/mock/ifup.calls"
rm -rf "$D/tmp/srun.lock"
capture_action dial.sh --wait 1
check 'after unlock dial ok' has '"ok":true'

new_case stale_lock
mkdir -p "$D/tmp/srun.lock"
printf '999999\n' > "$D/tmp/srun.lock/pid"
capture_action dial.sh --wait 1
check 'stale lock recovered' has '"ok":true'
check 'stale lock removed' test ! -e "$D/tmp/srun.lock"

# ============================================================ 8. 状态诚实性 / 时间 / 脱敏
new_case wan_up_no_session
put mock/ifstatus.json '{"up":true,"pending":false,"l3_device":"","proto":"pppoe"}'
: > "$D/mock/ip4.txt"
capture_status --fast
check 'up no session not connected' hasnt '"state": "connected"'
check 'up no session state unconfirmed' has '"state": "unconfirmed"'
check 'up no session state_code' has '"state_code": "NETWORK_UNCONFIRMED"'
check 'up no session interface_up' has '"interface_up": true'
check 'up no session pppoe_session false' has '"pppoe_session": false'
check 'up no session ipv4_obtained false' has '"ipv4_obtained": false'
check 'up no session auth_confirmed false' has '"auth_confirmed": false'

new_case session_no_ipv4
put mock/ifstatus.json '{"up":true,"pending":false,"l3_device":"pppoe-wan","proto":"pppoe"}'
: > "$D/mock/ip4.txt"
capture_status --fast
check 'session no ipv4 unconfirmed' has '"state": "unconfirmed"'
check 'session no ipv4 pppoe_session true' has '"pppoe_session": true'
check 'session no ipv4 ipv4_obtained false' has '"ipv4_obtained": false'

new_case truthfulness
wan_up
capture_status --fast
check 'truth state connected' has '"state": "connected"'
check 'truth state_code CONNECTED_UNVERIFIED' has '"state_code": "CONNECTED_UNVERIFIED"'
check 'truth text says unconfirmed' has '认证状态未确认'
check 'truth auth_confirmed false' has '"auth_confirmed": false'
check 'truth ipv4_obtained true' has '"ipv4_obtained": true'
check 'truth pppoe_session true' has '"pppoe_session": true'
check 'truth no "已认证"' hasnt '已认证'

new_case time_message
put mock/badtime ''
capture_status --fast --text
check 'time text state' grep -q '等待对时' "$OUT"
check 'time text full range' grep -q '完整日期/epoch' "$OUT"
check 'time text not NTP proof' grep -q 'NTP' "$OUT"
check 'time text year' grep -q 'year=1970' "$OUT"

new_case sensitive_outputs
capture_status --fast
check 'status no account' hasnt "$ACCOUNT_UNDER_TEST"
check 'status no encoded' hasnt "$ENCODED_UNDER_TEST"
check 'status no password' hasnt 'synthetic-password-20230001'
check 'status no raw S4 name' hasnt '{S4}'
capture_diag
check 'diag no account' hasnt "$ACCOUNT_UNDER_TEST"
check 'diag no encoded' hasnt "$ENCODED_UNDER_TEST"
check 'diag no password' hasnt 'synthetic-password-20230001'
SRUN_NEW_PASSWORD='synthetic-leak-check-password'; export SRUN_NEW_PASSWORD
capture_action apply.sh --commit
unset SRUN_NEW_PASSWORD
check 'apply no password output' hasnt 'synthetic-leak-check-password'
check 'apply no account output' hasnt "$ACCOUNT_UNDER_TEST"
check 'apply no encoded output' hasnt "$ENCODED_UNDER_TEST"
check 'apply no S4 name' hasnt '{S4}'

# ============================================================ 9. DNS 白名单
new_case dns_enable
rm -f "$D/uci/dhcp__dnsmasq_0__rebind_domain"
uci_set dhcp.@dnsmasq[0].rebind_domain ''
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/mock/dnsmasq.calls"\n' "$D" > "$D/dnsmasq-init"
chmod 755 "$D/dnsmasq-init" 2>/dev/null
capture_action apply.sh
check 'dns enable apply ok' has '"ok":true'
check 'dns added nchu' grep -q 'nchu.edu.cn' "$D/uci/dhcp__dnsmasq_0__rebind_domain"
check 'dns managed file has nchu' grep -q '^nchu.edu.cn$' "$D/etc/srun/rebind-managed"
check 'dns reload called once' test "$(wc -l < "$D/mock/dnsmasq.calls")" -eq 1
_c1=$(grep -c '^dhcp$' "$D/mock/uci.commit.calls" 2>/dev/null || true)
capture_action apply.sh
check 'dns repeat ok' has '"ok":true'
check 'dns repeat no duplicate' test "$(grep -o 'nchu.edu.cn' "$D/uci/dhcp__dnsmasq_0__rebind_domain" | wc -l)" -eq 1
_eq2=$(grep -c '^dhcp$' "$D/mock/uci.commit.calls" 2>/dev/null || true)
check 'dns repeat no extra dhcp commit' test "$_eq2" -eq "$_c1"
check 'dns repeat no extra reload' test "$(wc -l < "$D/mock/dnsmasq.calls")" -eq 1

new_case dns_user_entry
uci_set dhcp.@dnsmasq[0].rebind_domain 'corp.example.com nchu.edu.cn'
capture_action apply.sh
check 'dns user entry preserved' grep -q 'corp.example.com' "$D/uci/dhcp__dnsmasq_0__rebind_domain"
check 'dns user entry not managed' test ! -e "$D/etc/srun/rebind-managed"
check 'dns user entry no reload' test ! -e "$D/mock/dnsmasq.calls"
uci_set dhcp.@dnsmasq[0].rebind_domain 'corp.example.com'
capture_action apply.sh
check 'dns adds after user entry' grep -q 'corp.example.com nchu.edu.cn' "$D/uci/dhcp__dnsmasq_0__rebind_domain"
uci_set srun.compat.rebind_whitelist 0
capture_action apply.sh
check 'dns off removes managed nchu' grep -qv 'nchu.edu.cn' "$D/uci/dhcp__dnsmasq_0__rebind_domain"
check 'dns off preserves user entry' grep -q 'corp.example.com' "$D/uci/dhcp__dnsmasq_0__rebind_domain"
check 'dns off removes managed marker' test ! -e "$D/etc/srun/rebind-managed"

new_case dns_bad_realm
uci_set srun.main.realm_override 'evil.example.com'
capture_action apply.sh
check 'dns non-campus apply ok' has '"ok":true'
check 'dns non-campus warns scope' has '不属于允许自动维护'
check 'dns non-campus no whitelist' sh -c '! grep -q "evil.example.com" "$1"' sh "$D/uci/dhcp__dnsmasq_0__rebind_domain"
check 'dns non-campus no managed marker' test ! -e "$D/etc/srun/rebind-managed"

new_case dns_commit_fail
uci_set dhcp.@dnsmasq[0].rebind_domain ''
put mock/uci-commit-fail-dhcp ''
capture_action apply.sh
check 'dns commit fail still ok' has '"ok":true'
check 'dns commit fail warning' has 'uci commit dhcp 失败'
check 'dns commit fail no managed marker' test ! -e "$D/etc/srun/rebind-managed"

. "$TESTDIR/repair-cases.sh"

# ============================================================ 结束
printf '\n=== v021: %s 通过, %s 失败 ===\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
