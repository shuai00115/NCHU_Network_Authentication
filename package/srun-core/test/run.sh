#!/bin/sh
# =============================================================================
# run.sh -- status.sh 回归测试（不需要真机、不需要 LuCI，busybox 就能跑）
#
#   sh run.sh                 # 工作目录用 $TMPDIR 或 /tmp
#   WORK=./x sh run.sh        # /tmp 不可写时（例如 Windows）
#   KEEP=1 sh run.sh          # 保留夹具目录便于翻看
#
# 覆盖：7 种状态 + 中继 + account 动态长度 + 脱敏 + 日志 skew + --fast + --text
# =============================================================================

TESTDIR=$(cd "$(dirname "$0")" && pwd)
FILES=$(cd "$TESTDIR/../files" && pwd)
ACTDIR=$FILES/usr/libexec/srun
LIB=$ACTDIR/lib.sh
STATUS=$ACTDIR/status.sh
CODEC=$ACTDIR/codec.sh
ROOT=$(cd "$TESTDIR/../../.." && pwd)
WRAPPER=$ROOT/router/route-a/pppd-wrapper.sh

WORK=${WORK:-${TMPDIR:-/tmp}/srun-test}
KEEP=${KEEP:-0}
PASSED=0
FAILED=0
SC=''

[ -f "$LIB" ] || { printf 'missing %s\n' "$LIB" >&2; exit 1; }
[ -f "$STATUS" ] || { printf 'missing %s\n' "$STATUS" >&2; exit 1; }
[ -f "$CODEC" ] || { printf 'missing %s\n' "$CODEC" >&2; exit 1; }
[ -f "$WRAPPER" ] || { printf 'missing %s\n' "$WRAPPER" >&2; exit 1; }
. "$CODEC"
mkdir -p "$WORK" || { printf 'cannot create %s\n' "$WORK" >&2; exit 1; }

# ------------------------------------------------------------------ 小工具
fail() { FAILED=$((FAILED + 1)); printf 'FAIL  %-14s %s\n' "$SC" "$*"; }
ok() { PASSED=$((PASSED + 1)); printf 'ok    %-14s %s\n' "$SC" "$*"; }

# check <描述> <命令...>
check() {
	_desc=$1
	shift
	if "$@" >/dev/null 2>&1; then ok "$_desc"; else fail "$_desc"; fi
}

dec() { # 去掉前导零（ash 会把 08 当八进制）
	_v=${1:-0}
	while :; do
		case "$_v" in
			0?*) _v=${_v#0} ;;
			*) break ;;
		esac
	done
	[ -n "$_v" ] || _v=0
	printf '%s' "$_v"
}

put() { # put <相对路径> <内容>
	mkdir -p "$D/${1%/*}" 2>/dev/null
	printf '%s' "$2" > "$D/$1"
}

uci_set() { # uci_set <path> <value>
	# 真实的 uci get 输出总带行尾换行；夹具必须一致，
	# 否则 $(uci get) | tr ' ' '\\n' 的最后一项会因 EOF 无换行而被 while read 丢掉
	_n=$(printf '%s' "$1" | tr '.@[]' '_____')
	mkdir -p "$D/uci"
	printf '%s\n' "$2" > "$D/uci/$_n"
}

# --------------------------------------------------------------- 用例骨架
new_case() { # new_case <name>
	SC=$1
	D=$WORK/$SC
	rm -rf "$D"
	mkdir -p "$D/uci" "$D/etc" "$D/tmp" "$D/mock" "$D/sbin" "$D/config"
	: > "$D/config/srun"
	TEST_NOW='2026-12-18 01:02:03'
	TEST_EPOCH=1797526923
	ACCOUNT_UNDER_TEST=20230001
	ENCODED_UNDER_TEST=3634363734343435
	IDENTITY_UNDER_TEST=student
	REALM_UNDER_TEST=stu.nchu.edu.cn
	uci_set srun.main srun
	uci_set srun.main.enabled 1
	uci_set srun.main.account $ACCOUNT_UNDER_TEST
	uci_set srun.main.identity $IDENTITY_UNDER_TEST
	uci_set srun.main.realm_override ''
	uci_set srun.main.autodial 0
	uci_set srun.main.wait_seconds 900
	uci_set srun.main.require_time 1
	uci_set srun.main.log_file "$D/tmp/srun-pppd.log"
	uci_set srun.main.wan_iface wan
	uci_set srun.compat.relay_enabled 0
	uci_set srun.compat.relay_base_ip 192.168.1.53
	uci_set srun.compat.relay_iface br-lan
	uci_set srun.compat.relay_ports '80 443'
	uci_set srun.compat.relay_resolver 10.1.1.1
	uci_set dhcp.@dnsmasq[0].rebind_domain nchu.edu.cn
	uci_set dhcp.@dnsmasq[0].rebind_protection 1
	uci_set dhcp.@dnsmasq[0].rebind_localhost 1
	uci_set dhcp.lan.ra disabled
	uci_set dhcp.lan.dhcpv6 disabled
	put etc/srun.account "$ACCOUNT_UNDER_TEST
"
	put etc/srun.identity student
	put etc/srun.realm stu.nchu.edu.cn
	put etc/srun/.account-mode ''
	put etc/srun.enabled ''
	put etc/srun.manual ''
	mkdir -p "$D/etc/srun"
	cp "$WRAPPER" "$D/etc/srun/pppd-wrapper.sh"
	cp "$D/etc/srun/pppd-wrapper.sh" "$D/sbin/pppd"
	chmod 755 "$D/sbin/pppd" 2>/dev/null
	put sbin/pppd.real binary
	put mock/ntpd ''
}

wan_up() {
	put mock/ifstatus.json '{
	"up": true,
	"pending": false,
	"l3_device": "pppoe-wan",
	"uptime": 914,
	"dns-server": [
		"10.1.1.1"
	]
}'
	put mock/ip4.txt "2: pppoe-wan: <POINTOPOINT,UP,LOWER_UP> mtu 1492
    inet 10.31.0.79 peer 10.31.0.1/32 scope global pppoe-wan"
	put mock/ip6.txt "2: pppoe-wan: <POINTOPOINT,UP,LOWER_UP> mtu 1492
    inet6 240e:670:d01:1200:abcd:1234:5678:9abc/64 scope global dynamic
    inet6 fe80::1/10 scope link"
}

wan_down() {
	put mock/ifstatus.json '{
	"up": false,
	"pending": false,
	"l3_device": "pppoe-wan"
}'
	put mock/ip4.txt ''
	put mock/ip6.txt ''
}

# 写一条拨号日志。counter 从「同一个时间戳」推出，因此正常情况 counter_delta=0
pppd_log() { # pppd_log [强制 counter] [account] [realm] [identity]
	_forced=${1:-}
	_acct=${2:-$ACCOUNT_UNDER_TEST}
	_realm=${3:-$REALM_UNDER_TEST}
	_id=${4:-$IDENTITY_UNDER_TEST}
	_hms=${TEST_NOW#* }
	_lh=$(dec "${_hms%%:*}")
	_lr=${_hms#*:}
	_lm=$(dec "${_lr%%:*}")
	_ls=$(dec "${_lr#*:}")
	_d=$(srun_codec_describe "$_acct" "$_realm" "$_lh" "$_lm" "$_ls") || { fail "pppd_log: codec 拒绝夹具"; return 1; }
	set -- $_d
	_exp_ctr=$2
	_len=$5
	if [ -n "$_forced" ]; then _ctr=$_forced; else _ctr=$_exp_ctr; fi
	put tmp/srun-pppd.log "$TEST_NOW CST counter=$_ctr name_len=$_len counter_len=${#_ctr} identity=$_id realm=$_realm
"
}

export_env() {
	SRUN_LIB=$LIB
	SRUN_CODEC=$CODEC
	SRUN_WRAPPER_SRC_PKG=$WRAPPER
	SRUN_ETC=$D/etc
	SRUN_UCI_FILE=$D/config/srun
	SRUN_TMP=$D/tmp
	SRUN_PPPD=$D/sbin/pppd
	SRUN_PPPD_REAL=$D/sbin/pppd.real
	SRUN_PPPD_PLUGIN_DIR=$D/plugin
	SRUN_RELAY_STATE=$D/relay-state
	M_SC_DIR=$D
	if [ -f "$D/mock/badtime" ]; then
		SRUN_CODEC_TEST_NOW='1970-01-01 00:00:00'
		SRUN_CODEC_TEST_EPOCH=0
	else
		SRUN_CODEC_TEST_NOW=$TEST_NOW
		SRUN_CODEC_TEST_EPOCH=$TEST_EPOCH
	fi
	export SRUN_WRAPPER_SRC_PKG
	export SRUN_LIB SRUN_CODEC SRUN_ETC SRUN_UCI_FILE SRUN_TMP SRUN_PPPD SRUN_PPPD_REAL SRUN_PPPD_PLUGIN_DIR SRUN_RELAY_STATE M_SC_DIR
	export SRUN_CODEC_TEST_NOW SRUN_CODEC_TEST_EPOCH
}

run_status() { # run_status [flags...]
	export_env
	( . "$TESTDIR/mocks.sh"; . "$STATUS" "$@" )
}

run_action() { # run_action <script> [args...] —— 独立进程，更贴近真机
	_sc=$1
	shift
	export_env
	sh "$TESTDIR/run-action.sh" "$_sc" "$@"
}

capture_action() { # capture_action <script> [args...]
	_sp=$1
	run_action "$@" > "$D/out.json" 2> "$D/err.txt"
	OUT=$D/out.json
	if [ ! -s "$OUT" ]; then
		fail "run_action $sp 无输出（stderr: $(head -n 3 "$D/err.txt")）"
		return 1
	fi
	return 0
}

check_file() { # check_file <path> <expected>
	_act=$(tr -d '\r\n' < "$1" 2>/dev/null)
	if [ "$_act" = "$2" ]; then ok "文件 $(basename "$1") = $2"; else fail "文件 $1 期望 [$2] 实际 [$_act]"; fi
}

OUT=
capture() { # capture [flags...]：跑一次并把 JSON 落到 $D/out.json
	run_status "$@" > "$D/out.json" 2> "$D/err.txt"
	OUT=$D/out.json
	if [ ! -s "$OUT" ]; then
		fail "status.sh 无输出（stderr: $(head -n 3 "$D/err.txt")）"
		return 1
	fi
	return 0
}

json_ok() {
	check "输出以 { 开头" grep -q '^{$' "$OUT"
	check "输出以 } 结尾" grep -q '^}$' "$OUT"
	check "不含原始账号" hasnt "$ACCOUNT_UNDER_TEST"
	check "不含 encoded 派生值" hasnt "$ENCODED_UNDER_TEST"
	check "不含未脱敏的 {S4} Name" hasnt_re '\{S4\}[0-9a-f]'
}

has() { grep -q -- "$1" "$OUT" 2>/dev/null; }
hasnt() { ! grep -q -- "$1" "$OUT" 2>/dev/null; }
hasnt_re() { ! grep -Eq -- "$1" "$OUT" 2>/dev/null; }

# =============================================================== 用例
printf '工作目录：%s\n' "$WORK"

# 1) 已认证
new_case connected
wan_up
pppd_log
put mock/logread.txt 'Sat Dec  6 15:19:13 2026 user.notice srun: 已触发 ifup wan'
if capture --fast; then
	json_ok
	check 'state=connected'        has '"state": "connected"'
	check 'wan.up=true'            has '"up": true'
	check 'wan.ipv4'               has '"ipv4": "10.31.0.79"'
	check 'wan.peer'               has '"peer": "10.31.0.1"'
	check 'wan.dns'                has '"dns": "10.1.1.1"'
	check 'wan.uptime'             has '"uptime": 914'
	check 'ipv6.wan_gua'           has '"wan_gua": "240e:670:d01:1200:abcd:1234:5678:9abc"'
	check 'auth.name_len=42'       has '"name_len": 42'
	check 'auth.expected_len=42'   has '"expected_len": 42'
	check 'auth.counter=1013'      has '"counter": "1013"'
	check 'auth.counter_hex_len=4' has '"counter_hex_len": 4'
	check 'auth.name_len_ok'       has '"name_len_ok": true'
	check 'auth.ok=true'           has '"ok": true'
	check 'model=account'          has '"model": "account"'
	check 'config.identity student' has '"identity": "student"'
	check 'config.account_len=8'   has '"account_len": 8'
	check 'config.account_configured' has '"account_configured": true'
	check 'wrapper installed'      has '"installed": true'
	check 'apply 无差异'           has '"needed": false'
	check 'counter_delta=0'        has '"counter_delta_s": 0'
fi

# 2) 未认证（WAN 没起来，自动拨号模式）
new_case unauth
wan_down
uci_set srun.main.autodial 1
rm -f "$D/etc/srun.manual"
if capture --fast; then
	json_ok
	check 'state=unauth'    has '"state": "unauth"'
	check 'dial_mode=auto'  has '"dial_mode": "auto"'
	check 'wan.up=false'    has '"up": false'
fi

# 3) 等待对时（无 RTC）
new_case time_wait
wan_down
put mock/badtime ''
if capture --fast; then
	json_ok
	check 'state=time_wait' has '"state": "time_wait"'
	check 'time.ok=false'   has '"ok": false'
	check 'year=1970'       has '"year": 1970'
	check '给出告警'        has '等待对时'
fi

# 4) 未配置（缺原始账号）
new_case noaccount
wan_down
uci_set srun.main.account ''
rm -f "$D/etc/srun.account"
if capture --fast; then
	json_ok
	check 'state=unconfigured' has '"state": "unconfigured"'
	check 'auth.ok=false'      has '"auth": {'
	check 'auth.reason 非空'   has '"reason": "原始账号尚未配置"'
	check 'account_configured=false' has '"account_configured": false'
fi

# 5) 异常（pppd 是原版，wrapper 没装）
new_case broken
wan_down
put sbin/pppd '#!/bin/sh
echo real pppd'
rm -rf "$D/etc/srun"
if capture --fast; then
	json_ok
	check 'state=broken'          has '"state": "broken"'
	check 'wrapper not installed' has '"installed": false'
	check '提示需要自愈'          has '一键自愈'
fi

# 6) 已停用
new_case disabled
wan_down
uci_set srun.main.enabled 0
rm -f "$D/etc/srun.enabled"
if capture --fast; then
	json_ok
	check 'state=disabled'  has '"state": "disabled"'
	check 'enabled=false'   has '"enabled": false'
fi

# 7) 拨号中（刚尝试过，会话未建立）
new_case dialing
wan_down
pppd_log
if capture --fast; then
	json_ok
	check 'state=dialing'  has '"state": "dialing"'
fi

# 8) 中继：已应用且两个端口都在监听 + 日志脱敏
new_case relay
wan_up
pppd_log
uci_set srun.compat.relay_enabled 1
uci_set srun.compat.relay_domain www.nchu.edu.cn
uci_set dhcp.@dnsmasq[0].address /www.nchu.edu.cn/192.168.1.53
put mock/ip4.txt "2: pppoe-wan: <UP> mtu 1492
    inet 10.31.0.79 peer 10.31.0.1/32 scope global pppoe-wan
5: br-lan: <UP> mtu 1500
    inet 192.168.1.1/24 scope global br-lan
    inet 192.168.1.53/32 scope global br-lan"
put mock/netstat.txt "Active Internet connections (only servers)
Proto Recv-Q Send-Q Local Address           Foreign Address         State
tcp        0      0 192.168.1.53:80         0.0.0.0:*               LISTEN
tcp        0      0 192.168.1.53:443        0.0.0.0:*               LISTEN"
put mock/nslookup_www.nchu.edu.cn.txt "Server:		10.1.1.1
Address:	10.1.1.1:53

Name:	www.nchu.edu.cn
Address 1: 240e:670:d00:81::1044:2"
put mock/logread.txt 'Sat Dec  6 15:19:12 2026 daemon.debug pppd[1]: srun CHAP name={S4}1013@stu.nchu.edu.cn sent'
if capture; then
	json_ok
	# relay[] 是紧凑输出（"key":value），其它顶层字段才是 "key": value
	check 'relay ip 命中'        has '"ip":"192.168.1.53"'
	check 'relay 监听 2/2'       has '"listeners":2'
	check 'relay listening=true' has '"listening":true'
	check 'relay 目标 AAAA'      has '240e:670:d00:81::1044:2'
	check '中继 IP 在位'         has '"ip_present":true'
	check '日志脱敏 CHAP Name'   has '{S4}<redacted>'
	check '日志不含 encoded'     hasnt '3634363734343435'
fi

# 9) counter 与本地时间不一致（改过账号/身份或时间被校正过）
new_case skew
wan_up
pppd_log 00011
if capture --fast; then
	json_ok
	check '给出 skew_hint'     has '"skew_hint": "上次拨号 counter=00011'
	check 'counter_delta 非 0' hasnt '"counter_delta_s": 0'
fi

# 10) 人读模式
new_case textmode
wan_up
pppd_log
if capture --text --fast; then
	check '包含状态行'   grep -q '总状态' "$OUT"
	check '包含 counter' grep -q '当前 counter' "$OUT"
	check '包含警告段'   grep -q '警告' "$OUT"
	check '有姓名长度'   grep -q 'Name 长度' "$OUT"
fi

# 10b) 18:05:44 动态 5 位 counter -> 43 字节（与默认凌晨的 42 字节不同）
new_case dusk43
wan_up
TEST_NOW='2026-12-18 18:05:44'; TEST_EPOCH=1797588344
pppd_log
if capture --fast; then
	json_ok
	check 'dusk name_len=43' has '"name_len": 43'
	check 'dusk expected_len=43' has '"expected_len": 43'
	check 'dusk counter=10000' has '"counter": "10000"'
	check 'dusk counter_hex_len=5' has '"counter_hex_len": 5'
	check 'dusk last_counter=10000' has '"last_counter": "10000"'
	check 'dusk counter_delta=0' has '"counter_delta_s": 0'
fi

# 10c) 身份不同、长度也不同的动态期望（不依赖 43 常量）
new_case teacher_early
wan_up
uci_set srun.main.identity teacher
put etc/srun.identity teacher
put etc/srun.realm nchu.edu.cn
IDENTITY_UNDER_TEST=teacher
REALM_UNDER_TEST=nchu.edu.cn
pppd_log
if capture --fast; then
	json_ok
	check 'teacher name_len=38' has '"name_len": 38'
	check 'teacher expected_len=38' has '"expected_len": 38'
	check 'teacher realm' has '"realm": "nchu.edu.cn"'
	check 'teacher identity' has '"identity": "teacher"'
fi

new_case other_early
wan_up
uci_set srun.main.identity other
put etc/srun.identity other
put etc/srun.realm tmp
IDENTITY_UNDER_TEST=other
REALM_UNDER_TEST=tmp
pppd_log
if capture --fast; then
	json_ok
	check 'other name_len=30' has '"name_len": 30'
	check 'other expected_len=30' has '"expected_len": 30'
	check 'other realm' has '"realm": "tmp"'
fi

# 10d) 高级 realm 覆盖优先于 identity 映射
new_case override_realm
wan_up
uci_set srun.main.realm_override custom.example.cn
put etc/srun.realm custom.example.cn
REALM_UNDER_TEST=custom.example.cn
pppd_log
if capture --fast; then
	json_ok
	check 'override realm' has '"realm": "custom.example.cn"'
	check 'override name_len=44' has '"name_len": 44'
	check 'override stored' has '"realm_override": "custom.example.cn"'
fi

# 10e) 不同账号：byte_sum 与 encoded 一起改变
new_case other_account
wan_up
uci_set srun.main.account abc123
put etc/srun.account abc123
ACCOUNT_UNDER_TEST=abc123
ENCODED_UNDER_TEST=656667353637
pppd_log
if capture --fast; then
	json_ok
	check 'abc123 counter=1047' has '"counter": "1047"'
	check 'abc123 name_len=38' has '"name_len": 38'
	check 'abc123 account_len=6' has '"account_len": 6'
fi

# 10f) 非法账号与旧现场的可见性
new_case invalid_account
wan_down
uci_set srun.main.account 'bad account'
put etc/srun.account 'bad account'
ACCOUNT_UNDER_TEST='bad account'
if capture --fast; then
	json_ok
	check 'invalid state=unconfigured' has '"state": "unconfigured"'
	check 'invalid auth.ok=false' has '"auth": {'
	check 'invalid reason' has '原始账号本地部分含非法字符'
fi

# 10g) 未确认迁移的旧现场：模式显示、旧 wrapper 保持、apply --heal 不切换
new_case legacy_pending
wan_up
uci_set srun.main.account ''
uci_set srun.main.identity student
uci_set srun.main.counter_offset 392
uci_set srun.main.realm stu.nchu.edu.cn
rm -f "$D/etc/srun.account" "$D/etc/srun.identity" "$D/etc/srun/.account-mode"
put etc/srun.token 3634363734343435
put etc/srun.offset 392
put etc/srun.realm stu.nchu.edu.cn
put etc/srun/pppd-wrapper.sh '#!/bin/sh
# Route A: pppd wrapper for Srun S4.
exec /usr/sbin/pppd.real "$@"
'
cp "$D/etc/srun/pppd-wrapper.sh" "$D/sbin/pppd"
if capture --fast; then
	json_ok
	check 'legacy model' has '"model": "legacy"'
	check 'legacy pending' has '"legacy_pending": true'
	check 'legacy not unconfigured' hasnt '"state": "unconfigured"'
	check 'legacy state connected' has '"state": "connected"'
	check 'legacy wrapper how' has '"how": "legacy-marker"'
	check 'legacy apply no diff' has '"needed": false'
	check 'legacy auth ok false' has '"ok": false'
fi
cp "$D/sbin/pppd.real" "$D/sbin/pppd"
if capture_action apply.sh --heal; then
	check 'reinstall legacy wrapper recovered' cmp -s "$D/sbin/pppd" "$D/etc/srun/pppd-wrapper.sh"
fi
cp "$D/sbin/pppd" "$D/sbin/pppd.before-legacy"
cp "$D/etc/srun/pppd-wrapper.sh" "$D/etc/srun/pppd-wrapper.before-legacy"
cp "$D/etc/srun.token" "$D/etc/srun.token.before-legacy"
if capture_action apply.sh --heal; then
	check 'legacy heal ok=true' has '"ok":true'
	check 'legacy heal says pending' has '未迁移'
	check 'legacy wrapper unchanged' cmp -s "$D/sbin/pppd" "$D/sbin/pppd.before-legacy"
	check 'legacy source unchanged' cmp -s "$D/etc/srun/pppd-wrapper.sh" "$D/etc/srun/pppd-wrapper.before-legacy"
	check 'legacy token unchanged' cmp -s "$D/etc/srun.token" "$D/etc/srun.token.before-legacy"
fi

# 直接填入一个新账号并保存/apply（不走旧迁移）也必须切到新版 wrapper；旧 /etc/srun 源不能复活。
uci_set srun.main.account 20230002
if capture_action apply.sh; then
	check 'direct new account ok' has '"ok":true'
	check_file "$D/etc/srun.account" '20230002'
	check 'direct new account marker' test -f "$D/etc/srun/.account-mode"
	check 'direct new account installs new wrapper' grep -qF 'srun_codec_build_name' "$D/sbin/pppd"
	check 'direct new account refreshes persistent wrapper' cmp -s "$D/etc/srun/pppd-wrapper.sh" "$WRAPPER"
	check 'direct new account persists codec' cmp -s "$D/etc/srun/codec.sh" "$CODEC"
fi

# ---------------------------------------------- apply.sh / dial.sh / hangup.sh
action_json_ok() {
	check "单行 JSON" grep -q '^{"ok":' "$OUT"
}

# 11) apply：UCI account/identity/realm_override -> 运行期文件
new_case apply_sync
wan_down
uci_set srun.main.account 20230002
uci_set srun.main.identity teacher
uci_set srun.main.realm_override ''
uci_set srun.main.autodial 0
ACCOUNT_UNDER_TEST=20230002
ENCODED_UNDER_TEST=3634363734343436
IDENTITY_UNDER_TEST=teacher
REALM_UNDER_TEST=nchu.edu.cn
rm -f "$D/etc/srun.manual" "$D/etc/srun.enabled"
if capture_action apply.sh; then
	action_json_ok
	check 'ok=true'              has '"ok":true'
	check '有 changed'           hasnt '"changed":[]'
	check_file "$D/etc/srun.account" '20230002'
	check_file "$D/etc/srun.identity" 'teacher'
	check_file "$D/etc/srun.realm" 'nchu.edu.cn'
	check 'account mode marker' test -f "$D/etc/srun/.account-mode"
	check 'enabled 已创建'       test -f "$D/etc/srun.enabled"
	check 'manual 已创建'        test -f "$D/etc/srun.manual"
	check 'apply 不重拨'         test ! -f "$D/mock/ifup.calls"
	# 幂等；不要求 Windows/NTFS 上 chmod 生效。
	if capture_action apply.sh; then
		check '第二次不重写 account' hasnt 'srun.account'
		check '第二次不重写 identity' hasnt 'srun.identity'
		check '第二次不重写 realm'   hasnt 'srun.realm'
		check '第二次不重建 manual'  hasnt 'srun.manual'
		check '第二次不改 enabled'   hasnt 'srun.enabled'
	fi
fi

# 12) apply：非法原始账号一个文件都不写（失败保留旧运行期快照）
new_case apply_invalid
wan_down
uci_set srun.main.account 'bad account'
if capture_action apply.sh; then
	check 'ok=false'             has '"ok":false'
	check '提示账号非法'         has '原始账号'
	check_file "$D/etc/srun.account" '20230001'
	check_file "$D/etc/srun.realm" 'stu.nchu.edu.cn'
fi

# 13) apply --heal：备份原版 pppd 并装回 wrapper
new_case apply_heal
wan_down
put sbin/pppd '#!/bin/sh
echo real pppd'
rm -f "$D/sbin/pppd.real"
if capture_action apply.sh --heal; then
	action_json_ok
	check 'ok=true'              has '"ok":true'
	check 'pppd.real 已备份'     test -f "$D/sbin/pppd.real"
	check 'pppd 变成 wrapper'    grep -q 'Route A: pppd wrapper' "$D/sbin/pppd"
fi

# 14) dial：已在线不重复拨号
new_case dial_online
wan_up
if capture_action dial.sh; then
	action_json_ok
	check '提示已在线'           has '已在线'
	check '未触发 ifup'          test ! -f "$D/mock/ifup.calls"
fi

# 15) dial：成功
new_case dial_ok
wan_down
put mock/ifstatus-up.json '{
	"up": true,
	"pending": false,
	"l3_device": "pppoe-wan"
}'
put mock/ip4-up.txt '2: pppoe-wan: <UP> mtu 1492
    inet 10.31.0.79 peer 10.31.0.1/32 scope global pppoe-wan'
if capture_action dial.sh; then
	action_json_ok
	check '拨号成功'             has '拨号成功'
	check 'ifup 被调用'          test -f "$D/mock/ifup.calls"
fi

# 16) dial：require_time 拦截（无 RTC）
new_case dial_gate_time
wan_down
put mock/badtime ''
if capture_action dial.sh; then
	check 'ok=false'             has '"ok":false'
	check '提示 require_time'    has 'require_time'
	check '未触发 ifup'          test ! -f "$D/mock/ifup.calls"
fi

# 17) dial：wrapper 缺失时拒绝
new_case dial_gate_wrapper
wan_down
put sbin/pppd '#!/bin/sh
echo real'
rm -rf "$D/etc/srun"
if capture_action dial.sh; then
	check 'ok=false'             has '"ok":false'
	check '提示一键自愈'         has '一键自愈'
	check '未触发 ifup'          test ! -f "$D/mock/ifup.calls"
fi

# 18) dial：已触发但会话没起来（不能让 UI 以为失败）
new_case dial_pending
wan_down
if capture_action dial.sh; then
	check 'ok=true'              has '"ok":true'
	check 'pending=true'         has '"pending":true'
	check 'ifup 被调用'          test -f "$D/mock/ifup.calls"
fi

# 18b) apply --commit：先 commit 再下发（LuCI 保存走这条路）
new_case apply_commit
wan_down
uci_set srun.main.account 20230002
uci_set srun.main.identity teacher
if capture_action apply.sh --commit; then
	action_json_ok
	check 'ok=true'              has '"ok":true'
	check 'changed 记录 commit'  has '已提交 /etc/config/srun'
	check_file "$D/etc/srun.account" '20230002'
	check_file "$D/etc/srun.identity" 'teacher'
	check_file "$D/etc/srun.realm" 'nchu.edu.cn'
	check 'commit srun called' grep -qx srun "$D/mock/uci.commit.calls"
	check 'commit network called' grep -qx network "$D/mock/uci.commit.calls"
fi

# 18c) commit 失败必须报错、且不写运行期文件
new_case apply_commit_fail
wan_down
put mock/uci-commit-fail ''
uci_set srun.main.identity teacher
if capture_action apply.sh --commit; then
	check 'ok=false'             has '"ok":false'
	check '提示 commit 失败'     has 'uci commit srun 失败'
	check_file "$D/etc/srun.realm" 'stu.nchu.edu.cn'
fi

# 19) hangup：断开成功
new_case hangup_ok
wan_up
put mock/ifstatus-down.json '{
	"up": false,
	"pending": false,
	"l3_device": "pppoe-wan"
}'
if capture_action hangup.sh; then
	action_json_ok
	check '已断开'               has '已断开'
	check 'ifdown 被调用'        test -f "$D/mock/ifdown.calls"
fi

# 20) hangup：本来就没有会话
new_case hangup_idle
wan_down
if capture_action hangup.sh; then
	check 'ok=true'              has '"ok":true'
	check '提示无会话'           has '当前没有活动会话'
fi

# ---------------------------------------------- relay.sh / diag.sh
# 23) relay：两个域名都下发（.53/.54，各 2 个端口）
new_case relay_apply
wan_down
uci_set srun.compat.relay_enabled 1
uci_set srun.compat.relay_domain 'www.nchu.edu.cn jwc.nchu.edu.cn'
uci_set srun.compat.relay_base_ip 192.168.1.53
uci_set srun.compat.relay_iface br-lan
uci_set srun.compat.relay_ports '80 443'
put mock/nslookup_www.nchu.edu.cn.txt 'Address 1: 240e:670:d00:81::1044:2'
put mock/nslookup_jwc.nchu.edu.cn.txt 'Address 1: 240e:670:d00:82::1044:3'
if capture_action relay.sh; then
	action_json_ok
	check 'ok=true'              has '"ok":true'
	check '第一个域名'           has '"domain":"www.nchu.edu.cn"'
	check '第二个域名'           has '"domain":"jwc.nchu.edu.cn"'
	check '第二个用 .54'         has '"ip":"192.168.1.54"'
	check 'dnsmasq 覆盖 www'     grep -q 'www.nchu.edu.cn/192.168.1.53' "$D/uci/dhcp__dnsmasq_0__address"
	check 'dnsmasq 覆盖 jwc'     grep -q 'jwc.nchu.edu.cn/192.168.1.54' "$D/uci/dhcp__dnsmasq_0__address"
	check 'socat 起了 4 个'      test "$(wc -l < "$D/mock/socat.calls")" -eq 4
	check '别名 IP 已加'         grep -q '192.168.1.53/32' "$D/mock/aliases.txt"
	check 'socat 指向 AAAA'      grep -q 'TCP6:\[240e:670:d00:81::1044:2\]:80' "$D/mock/socat.calls"

	# 24) relay stop：清理干净
	if capture_action relay.sh stop; then
		check 'stop ok=true'          has '"ok":true'
		check 'dnsmasq 覆盖已清空'    test -z "$(tr -d ' \n' < "$D/uci/dhcp__dnsmasq_0__address")"
		check '别名 IP 已删'          test ! -s "$D/mock/aliases.txt"
	fi
fi

# 25) relay：没解析到 AAAA 的域名要跳过并告警
new_case relay_skip
wan_down
uci_set srun.compat.relay_enabled 1
uci_set srun.compat.relay_domain 'www.nchu.edu.cn dead.example.cn'
put mock/nslookup_www.nchu.edu.cn.txt 'Address 1: 240e:670:d00:81::1044:2'
if capture_action relay.sh; then
	check 'ok=true'              has '"ok":true'
	check '跳过并告警'           has '没有返回 AAAA'
	check '只加了一个别名'       test "$(wc -l < "$D/mock/aliases.txt")" -eq 1
fi

# 26) relay：未启用时清理并返回 ok
new_case relay_disabled
wan_down
uci_set srun.compat.relay_enabled 0
uci_set srun.compat.relay_domain 'www.nchu.edu.cn'
if capture_action relay.sh; then
	check 'ok=true'              has '"ok":true'
	check '提示未启用'           has '中继未启用'
fi

# 27) relay：socat 未装时要明确报错
new_case relay_nosocat
wan_down
uci_set srun.compat.relay_enabled 1
uci_set srun.compat.relay_domain 'www.nchu.edu.cn'
put mock/no-socat ''
if capture_action relay.sh; then
	check 'ok=false'             has '"ok":false'
	check '提示装 socat'         has 'socat 未安装'
fi

# 28) diag：健康状态下没有 fail
new_case diag_ok
wan_up
pppd_log
if capture_action diag.sh; then
	action_json_ok
	check '没有 fail'            has '"fail":0'
	check '含 wrapper 检查项'    has '"id":"wrapper"'
	check '含 account 检查项'    has '"id":"account"'
	check '含 name_len 检查项'   has '"id":"name_len"'
	check '含 relay 检查项'      has '"id":"relay_'
	check '有 summary'           has '"summary":'
fi

# 29) diag：能定位 wrapper / 账号 / WAN 三处故障
new_case diag_findings
wan_down
put sbin/pppd '#!/bin/sh
echo real pppd'
rm -f "$D/sbin/pppd.real"
uci_set srun.main.account ''
rm -f "$D/etc/srun.account"
if capture_action diag.sh; then
	action_json_ok
	check 'wrapper 报 fail'      has '"id":"wrapper","title":"pppd wrapper","status":"fail"'
	check 'account 报 fail'      has '"id":"account","title":"账号配置","status":"fail"'
	check 'wan 报 fail'          has '"id":"wan","title":"WAN 会话","status":"fail"'
	check 'summary 有 fail'      hasnt '"fail":0'
	check '带修复建议'           has '一键自愈'
fi

# 30) diag：--text 人读输出 + --bundle 缺文件时优雅报错
new_case diag_text
wan_down
if capture_action diag.sh --text --bundle; then
	check '人读含汇总'           grep -q '汇总' "$OUT"
	check '人读含 ok/warn/fail'  grep -q '\[fail\]' "$OUT"
	check 'bundle 缺文件有提示'  hasnt '"ok":true'
fi

# 31) diag：中继 443 在监听、80 被 uhttpd 占用 → warn 而不是 fail，并指出占用者
new_case diag_relay_port80
wan_up
uci_set srun.compat.relay_enabled 1
uci_set srun.compat.relay_domain 'www.nchu.edu.cn'
uci_set dhcp.@dnsmasq[0].address '/www.nchu.edu.cn/192.168.1.53'
put mock/nslookup_www.nchu.edu.cn.txt 'Address 1: 2001:250:6c0c:81::1044:2'
put mock/netstat.txt 'Proto Recv-Q Send-Q Local Address           Foreign Address         State
tcp        0      0 0.0.0.0:80              0.0.0.0:*               LISTEN
tcp        0      0 192.168.1.53:443        0.0.0.0:*               LISTEN'
if capture_action diag.sh; then
	action_json_ok
	check '中继项是 warn'           has '"id":"relay_1","title":"中继 www.nchu.edu.cn","status":"warn"'
	check '指出 80 被占用'          has '已被其它服务占用'
	check '说明 443 不受影响'       has '443 一般不受影响'
	check '没有 fail'               has '"fail":0'
fi

# 32) diag：两个端口都在监听 → ok（这条专门覆盖 awk 判定）
new_case diag_relay_ok
wan_up
uci_set srun.compat.relay_enabled 1
uci_set srun.compat.relay_domain 'www.nchu.edu.cn'
uci_set dhcp.@dnsmasq[0].address '/www.nchu.edu.cn/192.168.1.53'
put mock/nslookup_www.nchu.edu.cn.txt 'Address 1: 2001:250:6c0c:81::1044:2'
put mock/netstat.txt 'Proto Recv-Q Send-Q Local Address           Foreign Address         State
tcp        0      0 192.168.1.53:80         0.0.0.0:*               LISTEN
tcp        0      0 192.168.1.53:443        0.0.0.0:*               LISTEN'
if capture_action diag.sh; then
	action_json_ok
	check '中继项是 ok'             has '"id":"relay_1","title":"中继 www.nchu.edu.cn","status":"ok"'
	check '详情含 2/2'              has '2/2 端口在监听'
	check '没有 fail'               has '"fail":0'
fi

# 33) diag：一个端口都没监听 → fail
new_case diag_relay_dead
wan_up
uci_set srun.compat.relay_enabled 1
uci_set srun.compat.relay_domain 'www.nchu.edu.cn'
uci_set dhcp.@dnsmasq[0].address '/www.nchu.edu.cn/192.168.1.53'
put mock/nslookup_www.nchu.edu.cn.txt 'Address 1: 2001:250:6c0c:81::1044:2'
put mock/netstat.txt 'Proto Recv-Q Send-Q Local Address           Foreign Address         State
tcp        0      0 192.168.1.53:53         0.0.0.0:*               LISTEN'
if capture_action diag.sh; then
	check '中继项是 fail'           has '"id":"relay_1","title":"中继 www.nchu.edu.cn","status":"fail"'
	check '指出没有端口在监听'      has '没有一个端口在监听'
fi

# =============================================================== 子套件
mkdir -p "$WORK/_suites"
SUITES_FAILED=0
for _suite in test-codec.sh test-wrapper.sh test-migrate.sh; do
	WORK="$WORK/_suites" sh "$TESTDIR/$_suite" || SUITES_FAILED=$((SUITES_FAILED + 1))
done

# =============================================================== 收尾
if [ "$KEEP" != 1 ]; then
	rm -rf "$WORK"
fi
printf '\n=== 主测试: %s 通过, %s 失败；子套件失败数: %s ===\n' "$PASSED" "$FAILED" "$SUITES_FAILED"
[ "$FAILED" -eq 0 ] && [ "$SUITES_FAILED" -eq 0 ]
