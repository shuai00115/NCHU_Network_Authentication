#!/bin/sh
# 由 test-v021.sh 加载，共用独立的合成环境。对应 docs/13。
new_case legacy_no_backup
rm -f "$D/etc/srun/.account-mode" "$D/sbin/pppd.real"
uci_set srun.main.account ''
put etc/srun.token 'fixture'
put sbin/pppd '#!/bin/sh
echo pppd version 2.4.8-original
'
cp "$D/sbin/pppd" "$D/orig"
put etc/srun/pppd-wrapper.sh '#!/bin/sh
# Route A: pppd wrapper
exec /usr/sbin/pppd.real "$@"
'
capture_action apply.sh --heal
check 'legacy missing backup rejected' has '"code":"PPPD_BACKUP_INVALID"'
check 'legacy keeps original' cmp -s "$D/sbin/pppd" "$D/orig"

new_case off_dhcp
wan_up
uci_set srun.main.enabled 0
uci_set srun.main.account ''
uci_set network.wan.proto dhcp
put mock/ifstatus.json '{"up":true,"pending":false,"l3_device":"eth0","proto":"dhcp"}'
capture_action hangup.sh --wait 1
check 'inactive hangup denied' has '"ok":false'
check 'DHCP preserved' test ! -e "$D/mock/ifdown.calls"
uci_set dhcp.@dnsmasq[0].rebind_domain ''
rm -f "$D/sbin/pppd.real"
put sbin/pppd '#!/bin/sh
echo pppd version 2.4.8-original
'
capture_action apply.sh --heal
check 'inactive heal succeeds' has '"ok":true'
check 'inactive DNS unmodified' test ! -e "$D/mock/uci.commit.calls"
check 'inactive DNS no marker' test ! -e "$D/etc/srun/rebind-managed"
capture_diag
check 'original needs no backup' has '"id":"pppd_real","title":"原版 pppd","status":"ok"'

new_case up_without_ipv4
wan_up
: > "$D/mock/ip4.txt"
put mock/ifdown-stuck ''
capture_action hangup.sh --wait 1
check 'up without v4 no false down' has '"code":"TIMEOUT"'
check 'hangup attempted' test -f "$D/mock/ifdown.calls"
capture_action redial.sh --wait 1
check 'redial old session up' has '"old_session_down":false'
check 'no overlapping PPP' test ! -f "$D/mock/ifup.calls"
rm -f "$D/mock/ifdown-stuck"
capture_action hangup.sh --wait 1
check 'can hang up without IPv4' has '"code":"DISCONNECTED"'

new_case tearing_down
wan_up
put mock/ifstatus.json '{"up":true,"pending":false,"l3_device":"ppp42","proto":"pppoe"}'
mkdir -p "$D/mock/sys-net/ppp42"
put mock/ifstatus-down.json '{"up":false,"pending":false,"proto":"pppoe"}'
capture_action redial.sh --wait 1
check '旧设备尚在时不确认断开' has '"old_session_down":false'
check '等待设备退出超时' has '"timeout_phase":"down"'
check '不启动第二条会话' test ! -f "$D/mock/ifup.calls"
mkdir -p "$D/mock/sys-net/pppoe-wan"
capture_action redial.sh --phase up
check '分步连接也检查默认设备' has '"code":"OLD_SESSION_PRESENT"'

new_case runtime_dhcp
wan_up
put mock/ifstatus.json '{"up":true,"pending":false,"l3_device":"eth0","proto":"dhcp"}'
capture_action dial.sh
check 'DHCP not PPP' has '"code":"WAN_UNCONFIRMED"'
capture_status --fast
check 'DHCP unconfirmed' has '"state": "unconfirmed"'
check 'no PPP session' has '"pppoe_session": false'
capture_action hangup.sh
check 'DHCP no down' test ! -f "$D/mock/ifdown.calls"
rm -f "$D/mock/ifstatus.json"
capture_action redial.sh
check 'status error stops redial' has '"code":"WAN_UNCONFIRMED"'
put mock/ifstatus.json '{"up":false,"pending":true,"proto":"pppoe"}'
capture_action redial.sh --phase up
check 'pending not down' has '"code":"OLD_SESSION_PRESENT"'
check 'pending no ifup' test ! -f "$D/mock/ifup.calls"

new_case preflight
wan_up
uci_set network.wan.password ''
capture_action redial.sh --phase down
check 'empty password stops redial' has '"ok":false'
uci_set network.wan.password synthetic
rm -f "$D/etc/srun.identity"
capture_action redial.sh
check 'inconsistent runtime stops redial' has '"ok":false'
put etc/srun.identity student
rm -f "$D/sbin/pppd.real"
capture_action redial.sh
check 'broken backup stops redial' has '"code":"PPPD_BACKUP_INVALID"'
check 'preflight preserves session' test ! -e "$D/mock/ifdown.calls"

new_case first_account
rm -f "$D/etc/srun/.account-mode" "$D/etc/srun/pppd-wrapper.sh"
rmdir "$D/etc/srun"
uci_set srun.compat.rebind_whitelist 0
capture_action apply.sh --commit
check 'first account save successful' has '"ok":true'
check 'first account marker created' test -f "$D/etc/srun/.account-mode"
check 'persistent wrapper present' test -f "$D/etc/srun/pppd-wrapper.sh"

new_case dns_cleanup
uci_set dhcp.@dnsmasq[0].rebind_domain corp.example
capture_action apply.sh
uci_set srun.main.enabled 0
capture_action apply.sh --commit
eq 'disable restores DNS' "$(ug dhcp.@dnsmasq[0].rebind_domain)" 'corp.example'
uci_set srun.main.enabled 1
capture_action apply.sh
capture_action uninstall.sh --restore-pppd
eq 'uninstall restores DNS' "$(ug dhcp.@dnsmasq[0].rebind_domain)" 'corp.example'
check 'uninstall clears ownership' test ! -e "$D/etc/srun/rebind-managed"

# 独立于浏览器的后端表单测试。旧 UCI 与本次提交刻意选择不同的接口。
new_case form_isolation
uci_set network.campus interface
uci_set network.campus.proto pppoe
uci_set network.campus.password original
export SRUN_FORM_ENABLED=1 SRUN_FORM_ACCOUNT=20230002 SRUN_FORM_IDENTITY=teacher
export SRUN_FORM_WAN_IFACE=campus SRUN_FORM_WAIT_SECONDS=120 SRUN_FORM_REALM_OVERRIDE=''
export SRUN_FORM_REQUIRE_TIME=1 SRUN_FORM_AUTODIAL=0 SRUN_FORM_REBIND_WHITELIST=1
export SRUN_NEW_PASSWORD='synthetic form $pass'
put uci-delta/network 'pending changes'
capture_action apply.sh --form
check 'CLI stage conflict' has '"code":"CONFIG_CONFLICT"'
check 'CLI stage preserved' grep -qx 'pending changes' "$D/uci-delta/network"
rm -f "$D/uci-delta/network"
SRUN_FORM_IDENTITY=invalid
capture_action apply.sh --form
check 'invalid form blocked' has '"ok":false'
eq 'invalid form unchanged' "$(ug srun.main.wan_iface)" wan
check 'invalid form no commit' test ! -f "$D/mock/uci.commit.calls"
SRUN_FORM_IDENTITY=teacher
put mock/race-srun ''
capture_action apply.sh --form
check '提交时新产生的 srun 暂存拦截保存' has '"code":"CONFIG_CONFLICT"'
check '未清除并发暂存' grep -qx 'user pending' "$D/uci-delta/srun"
eq '未写入表单接口' "$(ug srun.main.wan_iface)" wan
rm -f "$D/mock/race-srun" "$D/uci-delta/srun"
put mock/race-network ''
capture_action apply.sh --form
check '提交时新产生的 network 暂存拦截保存' has '"code":"CONFIG_CONFLICT"'
check '并发网络暂存保留' grep -qx 'user pending' "$D/uci-delta/network"
eq '未写入新密码' "$(ug network.campus.password)" original
check '已发布的 srun 文件已恢复' test ! -s "$D/config/srun"
eq '并发冲突后接口恢复' "$(ug srun.main.wan_iface)" wan
rm -f "$D/mock/race-network" "$D/uci-delta/network"
put mock/write-network ''
capture_action apply.sh --form
check '外部修改文件后拒绝保存' has '"code":"CONFIG_CONFLICT"'
check '未回滚外部写入' grep -qx 'concurrent writer' "$D/etc/config/network"
rm -f "$D/mock/write-network"
put mock/fail-mv 'srun.account.srun-stage'
capture_action apply.sh --form
check '配置发布后运行文件切换失败' has '"code":"SYSTEM_ERROR"'
eq '失败时保留原接口' "$(ug srun.main.wan_iface)" wan
eq '失败时恢复新接口的旧密码' "$(ug network.campus.password)" original
rm -f "$D/mock/fail-mv"
capture_action apply.sh --form
check 'valid isolated save' has '"ok":true'
eq 'form changes interface' "$(ug srun.main.wan_iface)" campus
eq 'form changes identity' "$(ug srun.main.identity)" teacher
eq 'runtime follows form' "$(cat "$D/etc/srun.wan-iface")" campus
eq 'password belongs to new interface' "$(ug network.campus.password)" "$SRUN_NEW_PASSWORD"
eq 'old password unaffected' "$(ug network.wan.password)" 'synthetic-password-20230001'
check 'no obsolete defaults generated' test ! -e "$D/uci/srun_compat_relay_domain"
check 'no password in result' hasnt 'synthetic form'
unset SRUN_NEW_PASSWORD
capture_action apply.sh --form
check 'empty password save' has '"ok":true'
eq 'blank password preserved' "$(ug network.campus.password)" 'synthetic form $pass'
eq 'DNS option remains available' "$(ug srun.compat.rebind_whitelist)" 1
check 'no network restart' test ! -e "$D/mock/ifdown.calls" -a ! -e "$D/mock/ifup.calls"
