#!/bin/sh
# =============================================================================
# relay.sh -- IPv4 -> IPv6 中继下发（socat + dnsmasq address=）
#
#   relay.sh             # 按 UCI compat 段应用（先清理上一次，幂等）
#   relay.sh status      # 只读：看当前状态
#   relay.sh stop        # 清理：停自己起的 socat、删别名 IP、删 dnsmasq 覆盖
#
# 原理（沿用 router/v6relay/v6relay-apply.sh）：
#   每个域名分一个 LAN 别名 IP（base+(i-1)），在 80/443 上各起一个 socat
#   转发到该域名解析出的 IPv6 地址；再用 dnsmasq 的 address=/domain/ip 把
#   域名指到这个别名 IP。客户端全程走 IPv4，与它是否支持 IPv6 无关。
#
# 与老脚本的区别（生产环境踩过）：
#   - 不用 killall socat（会误杀别人起的 socat），只按 /var/run/srun-relay/*.pid 收尸；
#   - 只在 dnsmasq 覆盖真的变了时才 commit + restart，避免每次 apply 都抖一下 DNS；
#   - 域名不再由 /etc/v6relay.domains 决定，改由 UCI compat.relay_domain 决定。
#
# 输出：{"ok":bool,"message":str,"changed":[],"warnings":[],"relay":[...]}
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","changed":[],"warnings":[],"relay":[]}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

CMD=${1:-apply}
case "$CMD" in
	apply|status|stop) ;;
	-h|--help) printf 'usage: relay.sh [apply|status|stop]\n'; exit 0 ;;
	*)
		printf '{"ok":false,"message":%s,"changed":[],"warnings":[],"relay":[]}\n' \
			"$(srun_json_str "unknown command: $CMD")"
		exit 2
		;;
esac

srun_cfg_load

STATE_DIR=${SRUN_RELAY_STATE:-/var/run/srun-relay}
BASE_IP=$(srun_compat_get relay_base_ip "")
IFACE=$(srun_compat_get relay_iface br-lan)
PORTS=$(srun_compat_get relay_ports "80 443")
RESOLVER=$(srun_compat_get relay_resolver 10.1.1.1)
DOMAINS=$(srun_uci_list compat relay_domain)
DOMAIN_SPACE=$(printf '%s' "$DOMAINS" | tr '\n' ' ')

CHANGED=""
WARNS=""
RELAY_JSON=""
add_change() { CHANGED="$CHANGED${CHANGED:+,}$(srun_json_str "$1")"; }
add_warn2() { WARNS="$WARNS${WARNS:+,}$(srun_json_str "$1")"; }
add_relay() { RELAY_JSON="$RELAY_JSON${RELAY_JSON:+,}$1"; }

fail() {
	srun_err "relay: $1"
	srun_result 0 "$1" "$CHANGED" "$WARNS" "\"relay\":[$RELAY_JSON]"
	exit 1
}

entry_domain() { _t=${1#/}; printf '%s' "${_t%%/*}"; }
entry_ip() { printf '%s' "${1##*/}"; }

# 判断某个 IP 是否落在我们的地址块里（base ~ base+63）
relay_ours() {
	local _i _ip
	[ -n "$BASE_IP" ] || return 1
	_i=0
	while [ "$_i" -lt 64 ]; do
		_ip=$(srun_ip_add "$BASE_IP" "$_i" 2>/dev/null)
		[ -n "$_ip" ] || break
		[ "$_ip" = "$1" ] && return 0
		_i=$((_i + 1))
	done
	return 1
}

ip_on_iface() {
	[ -n "$IFACE" ] || return 1
	srun_ip_addrs4 "$IFACE" 2>/dev/null | grep -q "[ ]$1/"
}

# ---------------------------------------------------------------- 清理
relay_stop_socat() {
	local _f _pid _n
	_n=0
	[ -d "$STATE_DIR" ] || return 0
	for _f in "$STATE_DIR"/*.pid; do
		[ -f "$_f" ] || continue
		_pid=$(cat "$_f" 2>/dev/null)
		if [ -n "$_pid" ] && kill "$_pid" 2>/dev/null; then
			_n=$((_n + 1))
		fi
		rm -f "$_f"
	done
	printf '%s' "$_n"
}

relay_stop_ips() {
	local _i _ip _n
	_n=0
	[ -n "$BASE_IP" ] || return 0
	_i=0
	while [ "$_i" -lt 64 ]; do
		_ip=$(srun_ip_add "$BASE_IP" "$_i" 2>/dev/null)
		[ -n "$_ip" ] || break
		if ip_on_iface "$_ip"; then
			ip addr del "$_ip/32" dev "$IFACE" 2>/dev/null && _n=$((_n + 1))
		fi
		_i=$((_i + 1))
	done
	printf '%s' "$_n"
}

# 删掉属于我们的 dnsmasq address 覆盖；返回 0 表示有改动
relay_clean_dns() {
	local _e _ed _eip _drop _n
	_n=0
	for _e in $(srun_dhcp_get address); do
		case "$_e" in
			/*/*) ;;
			*) continue ;;
		esac
		_ed=$(entry_domain "$_e")
		_eip=$(entry_ip "$_e")
		_drop=0
		relay_ours "$_eip" && _drop=1
		case " $DOMAIN_SPACE " in
			*" $_ed "*) _drop=1 ;;
		esac
		[ "$_drop" = 1 ] || continue
		uci -q del_list "dhcp.@dnsmasq[0].address=$_e" 2>/dev/null && _n=$((_n + 1))
	done
	[ "$_n" -gt 0 ] && return 0
	return 1
}

relay_cleanup() { # relay_cleanup <是否记录到 changed>
	local _socat _ips
	_socat=$(relay_stop_socat)
	_ips=$(relay_stop_ips)
	if [ "${1:-0}" = 1 ]; then
		[ "$_socat" -gt 0 ] 2>/dev/null && add_change "停止 socat 进程 $_socat 个"
		[ "$_ips" -gt 0 ] 2>/dev/null && add_change "移除别名 IP $_ips 个"
	fi
	if relay_clean_dns >/dev/null 2>&1; then
		[ "${1:-0}" = 1 ] && add_change "清理 dnsmasq 覆盖"
		return 0
	fi
	return 1
}

# 停 socat + 删别名 IP + 删 dnsmasq 覆盖，并在 DNS 真的有变化时提交
relay_stop_all() {
	if relay_cleanup 1 >/dev/null 2>&1; then
		uci commit dhcp 2>/dev/null
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
	fi
}

# dnsmasq address 列表归一化（顺序无关），用于判断「真的变了吗」
relay_dns_norm() {
	printf '%s' "$1" | tr ' ' '\n' | grep . | sort | tr '\n' ' '
}

# ---------------------------------------------------------------- status
relay_status() {
	local _i _d _ip _t _lsn _pt
	_i=0
	while IFS= read -r _d; do
		[ -n "$_d" ] || continue
		_i=$((_i + 1))
		_ip=$(srun_ip_add "$BASE_IP" "$((_i - 1))" 2>/dev/null)
		_t=$(srun_resolve6 "$_d" "$RESOLVER")
		_lsn=0
		_pt=0
		for _p in $PORTS; do
			_pt=$((_pt + 1))
			if netstat -ltn 2>/dev/null | awk -v a="$_ip:$_p" '$4 == a {print "y"; exit}' | grep -q y; then
				_lsn=$((_lsn + 1))
			fi
		done
		add_relay "$(printf '{"domain":%s,"ip":%s,"target":%s,"listeners":%s,"ports":%s,"listening":%s}' \
			"$(srun_json_str "$_d")" "$(srun_json_str "$_ip")" "$(srun_json_str "$_t")" \
			"$(srun_json_num "$_lsn")" "$(srun_json_num "$_pt")" \
			"$(srun_json_bool "$([ "$_lsn" -gt 0 ] && echo 1 || echo 0)")")"
	done <<EOF
$DOMAINS
EOF
	srun_result 1 "中继状态已读取（$(( _i )) 个域名）" "" "" "\"relay\":[$RELAY_JSON]"
	exit 0
}

# ---------------------------------------------------------------- apply
relay_apply() {
	local _enabled _i _d _ip _p _t _pid _dns_before _dns_after

	_enabled=$(srun_bool01 "$(srun_compat_get relay_enabled 1)")
	if [ "$_enabled" != 1 ]; then
		relay_stop_all
		srun_result 1 "中继未启用（compat.relay_enabled=0），已清理旧配置" "$CHANGED" "$WARNS" "\"relay\":[]"
		exit 0
	fi

	[ -n "$BASE_IP" ] || fail "compat.relay_base_ip 为空"
	srun_ip_add "$BASE_IP" 0 >/dev/null 2>&1 || fail "compat.relay_base_ip 不是合法 IPv4：$BASE_IP"
	[ -n "$IFACE" ] || fail "compat.relay_iface 为空"
	if ! srun_have socat; then
		fail "socat 未安装：opkg update && opkg install socat"
	fi
	if [ -z "$DOMAINS" ]; then
		relay_stop_all
		srun_result 1 "没有配置中继域名（compat.relay_domain），已清理旧配置" "$CHANGED" "$WARNS" "\"relay\":[]"
		exit 0
	fi

	_dns_before=$(srun_dhcp_get address)

	# 先清后建：socat / 别名 IP / dnsmasq 覆盖都只清我们自己的
	relay_cleanup 0 >/dev/null 2>&1
	if ! mkdir -p "$STATE_DIR" 2>/dev/null; then
		# 极少数情况下 /var 不可写：仍然把 socat 起来，只是 relay.sh stop 收不了尸
		add_warn2 "无法创建 $STATE_DIR：socat 进程将无法被 relay.sh stop 回收"
		STATE_DIR=""
	fi

	_i=0
	while IFS= read -r _d; do
		[ -n "$_d" ] || continue
		_i=$((_i + 1))
		_ip=$(srun_ip_add "$BASE_IP" "$((_i - 1))" 2>/dev/null)
		if [ -z "$_ip" ]; then
			add_warn2 "跳过 $_d：地址块已用完（base=$BASE_IP 第 $_i 个）"
			continue
		fi
		_t=$(srun_resolve6 "$_d" "$RESOLVER")
		if [ -z "$_t" ]; then
			add_warn2 "跳过 $_d：${RESOLVER} 没有返回 AAAA"
			continue
		fi

		if ! ip_on_iface "$_ip"; then
			if ip addr add "$_ip/32" dev "$IFACE" 2>/dev/null; then
				add_change "别名 IP $_ip/$IFACE"
			else
				add_warn2 "添加别名 $_ip/$IFACE 失败"
				continue
			fi
		fi

		_lsn=0
		for _p in $PORTS; do
			socat "TCP4-LISTEN:$_p,bind=$_ip,fork,reuseaddr" "TCP6:[$_t]:$_p" >/dev/null 2>&1 &
			_pid=$!
			if [ -n "$_pid" ]; then
				if [ -n "$STATE_DIR" ]; then
					printf '%s\n' "$_pid" > "$STATE_DIR/${_i}-${_p}.pid" 2>/dev/null
				fi
				_lsn=$((_lsn + 1))
			fi
		done
		add_change "$_d -> $_ip -> [$_t]（$_lsn 个端口）"

		uci -q add_list "dhcp.@dnsmasq[0].address=/$_d/$_ip" 2>/dev/null
	done <<EOF
$DOMAINS
EOF

	# dnsmasq 覆盖变了才 commit + restart，避免每次 apply 都抖 DNS
	_dns_after=$(srun_dhcp_get address)
	if [ "$(relay_dns_norm "$_dns_before")" != "$(relay_dns_norm "$_dns_after")" ]; then
		uci commit dhcp 2>/dev/null || add_warn2 "uci commit dhcp 失败"
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
		add_change "dnsmasq 覆盖已更新并重启"
	fi

	# 给 socat 一点时间，然后按 netstat 实际确认（pid 存在不代表绑定成功）
	sleep 1
	RELAY_NS=$(netstat -ltn 2>/dev/null)
	relay_status_silent

	# 没起来的端口逐条告警（最常见原因是端口被占用）
	_vi=0
	while IFS= read -r _vd; do
		[ -n "$_vd" ] || continue
		_vi=$((_vi + 1))
		_vip=$(srun_ip_add "$BASE_IP" "$((_vi - 1))" 2>/dev/null)
		[ -n "$_vip" ] || continue
		for _vp in $PORTS; do
			printf '%s\n' "$RELAY_NS" | awk -v a="$_vip:$_vp" '$4 == a {print "y"; exit}' | grep -q y ||
				add_warn2 "端口 $_vip:$_vp 没在监听（可能被占用：netstat -ltn | grep :$_vp）"
		done
	done <<EOF
$DOMAINS
EOF

	if [ "$_i" -eq 0 ]; then
		srun_result 1 "没有可用的中继域名（全部解析失败）" "$CHANGED" "$WARNS" "\"relay\":[]"
		exit 0
	fi
	srun_result 1 "中继已下发（$_i 个域名，base=$BASE_IP，iface=$IFACE）" \
		"$CHANGED" "$WARNS" "\"relay\":[$RELAY_JSON]"
	exit 0
}

# apply 成功后想知道结果，但 relay_status 会自己 exit —— 这里只填 RELAY_JSON
relay_status_silent() {
	local _i _d _ip _t _lsn _pt _f
	_i=0
	while IFS= read -r _d; do
		[ -n "$_d" ] || continue
		_i=$((_i + 1))
		_ip=$(srun_ip_add "$BASE_IP" "$((_i - 1))" 2>/dev/null)
		[ -n "$_ip" ] || continue
		_t=$(srun_resolve6 "$_d" "$RESOLVER")
		_lsn=0
		_pt=0
		for _p in $PORTS; do
			_pt=$((_pt + 1))
			# 按 netstat 实际判断是否在监听（pid 存在 ≠ 绑定成功）
			if printf '%s\n' "${RELAY_NS:-$(netstat -ltn 2>/dev/null)}" |
				awk -v a="$_ip:$_p" '$4 == a {print "y"; exit}' | grep -q y; then
				_lsn=$((_lsn + 1))
			fi
		done
		add_relay "$(printf '{"domain":%s,"ip":%s,"target":%s,"listeners":%s,"ports":%s}' \
			"$(srun_json_str "$_d")" "$(srun_json_str "$_ip")" "$(srun_json_str "$_t")" \
			"$(srun_json_num "$_lsn")" "$(srun_json_num "$_pt")")"
	done <<EOF
$DOMAINS
EOF
	return 0
}

case "$CMD" in
	status) relay_status ;;
	stop)
		relay_stop_all
		srun_result 1 "中继已停止并清理" "$CHANGED" "$WARNS" "\"relay\":[]"
		exit 0
		;;
	*) relay_apply ;;
esac
