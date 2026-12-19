#!/bin/sh
# =============================================================================
# diag.sh -- 结构化诊断
#
#   diag.sh              # JSON：{"ok":true,"summary":{...},"checks":[...]}
#   diag.sh --text       # 人读（SSH 上直接看）
#   diag.sh --bundle     # 额外生成脱敏诊断包，JSON 里多一个 bundle 路径
#
# 每个检查项给 ok / warn / fail + 具体值 + 修复建议（对应 docs/06 的坑）。
# 永不输出完整账号 / encoded / 完整 CHAP Name。
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","checks":[]}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

TEXT=0
BUNDLE=0
for _a in "$@"; do
	case "$_a" in
		--text) TEXT=1 ;;
		--bundle) BUNDLE=1 ;;
		-h|--help) printf 'usage: diag.sh [--text] [--bundle]\n'; exit 0 ;;
		*)
			printf '{"ok":false,"message":%s,"checks":[]}\n' "$(srun_json_str "unknown argument: $_a")"
			exit 2
			;;
	esac
done

srun_cfg_load
srun_time_sample

CHECKS=""
CHECKS_TXT=""
N_OK=0
N_WARN=0
N_FAIL=0
NL='
'

chk() { # chk <id> <title> <ok|warn|fail> <detail> <advice>
	local _adv _obj
	# 注意：不能用 "$CHECKS{...}{"id":...}" 这种写法 —— 里面的双引号会截断外层字符串。
	_obj=$(printf '{"id":%s,"title":%s,"status":%s,"detail":%s,"advice":%s}' \
		"$(srun_json_str "$1")" "$(srun_json_str "$2")" "$(srun_json_str "$3")" \
		"$(srun_json_str "$4")" "$(srun_json_str "$5")")
	CHECKS="$CHECKS${CHECKS:+,}$_obj"

	_adv=""
	[ -n "${5:-}" ] && _adv="　→ $5"
	case "$3" in
		ok)
			N_OK=$((N_OK + 1))
			CHECKS_TXT="$CHECKS_TXT$NL[ok]   $2：$4"
			;;
		warn)
			N_WARN=$((N_WARN + 1))
			CHECKS_TXT="$CHECKS_TXT$NL[warn] $2：$4$_adv"
			;;
		*)
			N_FAIL=$((N_FAIL + 1))
			CHECKS_TXT="$CHECKS_TXT$NL[fail] $2：$4$_adv"
			;;
	esac
}

FIRST_DOMAIN=$(srun_uci_list compat relay_domain | grep . | head -n 1)
RESOLVER=$(srun_compat_get relay_resolver 10.1.1.1)

# ---------------------------------------------------------------- 1. wrapper
srun_wrapper_state
if [ "$SRUN_WRAPPER_INSTALLED" = 1 ] && [ "$SRUN_CFG_MODE" = account ] && [ "$SRUN_WRAPPER_HOW" = legacy-marker ]; then
	chk wrapper "pppd wrapper" fail "$SRUN_PPPD 仍是旧 token 模型的 wrapper，不会使用共享 codec" \
		"执行 /usr/libexec/srun/apply.sh --heal 或保存一次配置，切换到新版 wrapper"
elif [ "$SRUN_WRAPPER_INSTALLED" = 1 ]; then
	chk wrapper "pppd wrapper" ok "$SRUN_PPPD 在位（$SRUN_WRAPPER_HOW）" ""
else
	chk wrapper "pppd wrapper" fail "$SRUN_PPPD 不是本项目的 wrapper（$SRUN_WRAPPER_HOW）" \
		"在「状态」页点「一键自愈」，或执行 /usr/libexec/srun/apply.sh --heal"
fi

# 固件升级后 /usr/sbin/pppd 会变成新版原版二进制，但 /etc/srun/pppd.real
# 还是升级前的旧备份 —— 旧二进制可能跑不起来（依赖的库变了）。
# wrapper 一旦转发到跑不起来的 pppd.real，表现就是「pppd 起不来」。
if [ ! -e "$SRUN_PPPD_REAL" ]; then
	chk pppd_real "原版 pppd" fail "$SRUN_PPPD_REAL 不存在（wrapper 无处转发）" \
		"重新安装 ppp 包，然后执行 /usr/libexec/srun/apply.sh --heal"
else
	if srun_have timeout; then
		_pv=$(timeout 3 "$SRUN_PPPD_REAL" --version 2>/dev/null | head -n 1)
	else
		_pv=$("$SRUN_PPPD_REAL" --version 2>/dev/null | head -n 1)
	fi
	if [ -n "$_pv" ]; then
		chk pppd_real "原版 pppd" ok "$SRUN_PPPD_REAL（$_pv）" ""
	else
		chk pppd_real "原版 pppd" warn \
			"$SRUN_PPPD_REAL 存在但跑不起来（固件升级后可能已与新系统不匹配）" \
			"rm -f $SRUN_PPPD_REAL && /etc/init.d/srun heal（删旧备份，重新备份当前 pppd 并装回 wrapper）"
	fi
fi

# ---------------------------------------------------------------- 2. 账号配置
if [ "$SRUN_CFG_MODE" = legacy ]; then
	chk account "账号配置" warn "旧 token/offset 现场待确认迁移；当前仍由旧 wrapper 工作" \
		"到「配置」页查看迁移候选并确认迁移；确认前保持原状"
elif srun_auth_describe; then
	_d="原始账号已配置（${#SRUN_CFG_ACCOUNT} 字节，内容不显示），identity=$SRUN_CFG_IDENTITY，realm=$SRUN_CFG_REALM"
	_m=$(srun_file_mode "$SRUN_ACCOUNT_FILE")
	if [ -n "$_m" ] && [ "$_m" != 600 ]; then
		chk account "账号配置" warn "$_d（运行期文件权限 $_m，应为 600）" "chmod 600 $SRUN_ACCOUNT_FILE"
	else
		chk account "账号配置" ok "$_d" ""
	fi
else
	chk account "账号配置" fail "$SRUN_AUTH_REASON" "在「配置」页填写原始账号（本地部分）并选择身份"
fi

# ---------------------------------------------------------------- 3. Name 长度
if [ "$SRUN_CFG_MODE" = legacy ]; then
	chk name_len "CHAP Name 长度" warn "旧模型待确认迁移，不计算新模型的动态长度" "确认迁移后按 account + identity + 当前时间动态计算"
elif srun_auth_describe; then
	_len=$SRUN_AUTH_NAME_LEN; _exp=$SRUN_AUTH_EXPECTED_LEN
	if [ "$_len" = "$_exp" ]; then
		chk name_len "CHAP Name 长度" ok "$_len 字节（动态期望 $_exp，counter 长度 $SRUN_AUTH_COUNTER_LEN，realm=$SRUN_CFG_REALM）" ""
	else
		chk name_len "CHAP Name 长度" fail "$_len 字节与动态期望 $_exp 不符" "账号/身份输入异常；查看账号配置项"
	fi
else
	chk name_len "CHAP Name 长度" fail "无法计算：$SRUN_AUTH_REASON" "先修复账号/身份配置"
fi

# ---------------------------------------------------------------- 4. 时间
if srun_time_ok_current; then
	chk time "系统时间" ok "$(srun_now_ts)（UTC+8，完整日期范围检查）" ""
else
	chk time "系统时间" fail "完整日期/epoch 未通过可信范围（year=$(srun_year)），可能还没同步" \
		"路由器无 RTC：等 NTP 完成后重试；冷启动会先停在「等待对时」"
fi

# ---------------------------------------------------------------- 5. UCI 与运行期
_reasons=$(srun_apply_reasons)
if [ -z "$_reasons" ]; then
	chk apply "配置下发状态" ok "UCI 与 /etc/srun.* 一致" ""
else
	_first=$(printf '%s' "$_reasons" | head -n 1)
	chk apply "配置下发状态" warn "$_first" "在「配置」页保存一次（会执行 apply.sh）"
fi

# ---------------------------------------------------------------- 6. WAN
srun_wan_snapshot "$SRUN_CFG_WAN_IFACE"
if [ "$SRUN_WAN_UP" = 1 ] && [ -n "$SRUN_WAN_IPV4" ]; then
	chk wan "WAN 会话" ok "$SRUN_CFG_WAN_IFACE -> $SRUN_WAN_DEV，IPv4 $SRUN_WAN_IPV4" ""
elif [ "$SRUN_WAN_PENDING" = 1 ]; then
	chk wan "WAN 会话" warn "正在拨号（pending）" "等几秒；一直不成功看 logread | grep pppd"
else
	chk wan "WAN 会话" fail "没有 IPv4（$SRUN_CFG_WAN_IFACE）" "点「立即拨号」；失败原因看 logread | grep -E 'pppd|srun'"
fi

# ---------------------------------------------------------------- 7. DNS 重绑定
_reb=$(srun_dhcp_get rebind_domain)
_ok=0
for _t in $_reb; do
	case "$SRUN_CFG_REALM" in
		"$_t"|*".$_t") _ok=1 ;;
	esac
done
if [ "$(srun_dhcp_get rebind_protection)" = "0" ]; then
	chk rebind "DNS 重绑定保护" warn "rebind_protection=0（保护已关闭）" \
		"不建议关闭；应改为把 $SRUN_CFG_REALM 加进 rebind_domain 白名单"
elif [ "$_ok" = 1 ]; then
	chk rebind "DNS 重绑定保护" ok "realm 命中白名单（${_reb:-空}）" ""
else
	chk rebind "DNS 重绑定保护" fail "realm=$SRUN_CFG_REALM 不在 rebind_domain（${_reb:-空}）" \
		"在「配置」页勾上「自动维护 dnsmasq rebind_domain」并保存"
fi

# ---------------------------------------------------------------- 8. 校内 DNS / AAAA
if [ -n "$FIRST_DOMAIN" ]; then
	_a6=$(srun_resolve6 "$FIRST_DOMAIN" "$RESOLVER")
	if [ -n "$_a6" ]; then
		chk dns6 "校内 DNS 解析 AAAA" ok "$FIRST_DOMAIN -> $_a6（$RESOLVER）" ""
	else
		chk dns6 "校内 DNS 解析 AAAA" warn "$RESOLVER 没给 $FIRST_DOMAIN 返回 AAAA" \
			"确认 WAN 已连上、relay_resolver 填的是校内 DNS（默认 10.1.1.1）"
	fi
else
	chk dns6 "校内 DNS 解析 AAAA" warn "没有配置中继域名，跳过" "如需 IPv6-only 校内站点，在配置页加域名"
fi

# ---------------------------------------------------------------- 9. NAT66
if grep -qw nat /proc/net/ip6_tables_names 2>/dev/null; then
	chk nat66 "IPv6 NAT" ok "ip6table_nat 可用" ""
else
	chk nat66 "IPv6 NAT" ok "本固件无 ip6table_nat，按设计走 socat 中继（无需 NAT66）" ""
fi

# ---------------------------------------------------------------- 10. socat
if srun_have socat; then
	chk socat "socat" ok "已安装" ""
else
	chk socat "socat" fail "未安装" "opkg update && opkg install socat"
fi

# ---------------------------------------------------------------- 11. 中继
_relay_en=$(srun_bool01 "$(srun_compat_get relay_enabled 1)")
_relay_iface=$(srun_compat_get relay_iface br-lan)
_relay_base=$(srun_compat_get relay_base_ip "")
_relay_ports=$(srun_compat_get relay_ports "80 443")
_relay_addrs=$(srun_dhcp_get address)
_relay_ns=$(netstat -ltn 2>/dev/null)
_relay_i=0
while IFS= read -r _rd; do
	[ -n "$_rd" ] || continue
	_relay_i=$((_relay_i + 1))
	_rip=""
	for _e in $_relay_addrs; do
		_ed=${_e#/}
		if [ "${_ed%%/*}" = "$_rd" ]; then
			_rip=${_ed#*/}
			break
		fi
	done
	_rix=$(srun_ip_add "$_relay_base" "$((_relay_i - 1))" 2>/dev/null)
	if [ "$_relay_en" != 1 ]; then
		chk "relay_$_relay_i" "中继 $_rd" warn "中继未启用（relay_enabled=0）" "在配置页启用中继并保存"
		continue
	fi
	if [ -z "$_rip" ]; then
		chk "relay_$_relay_i" "中继 $_rd" fail "dnsmasq 没有它的 address 覆盖" \
			"执行 relay.sh apply（保存配置不会自动下发中继）"
		continue
	fi
	_lsn=0
	_pt=0
	_miss=""
	for _p in $_relay_ports; do
		_pt=$((_pt + 1))
		if printf '%s\n' "$_relay_ns" | awk -v a="$_rip:$_p" '$4 == a {print "y"; exit}' | grep -q y; then
			_lsn=$((_lsn + 1))
		else
			_miss="$_miss $_p"
		fi
	done
	# 缺的端口是不是被别的服务占了？（典型：uhttpd 绑 0.0.0.0:80）
	_occ=""
	for _p in $_miss; do
		_who=$(printf '%s\n' "$_relay_ns" | awk -v p=":$_p" -v skip="$_rip:$_p" '$4 != skip && substr($4, length($4) - length(p) + 1) == p { print $4; exit }')
		[ -n "$_who" ] && _occ="$_occ $_p($_who)"
	done
	if [ "$_lsn" -eq 0 ]; then
		chk "relay_$_relay_i" "中继 $_rd" fail "$_rd -> $_rip：没有一个端口在监听" \
			"执行 relay.sh apply；确认 socat 已安装且域名能解析出 AAAA"
	elif [ "$_lsn" -lt "$_pt" ]; then
		if [ -n "$_occ" ]; then
			chk "relay_$_relay_i" "中继 $_rd" warn \
				"$_lsn/$_pt 端口在监听；缺$_miss 已被其它服务占用：$_occ（常见是路由器自身 uhttpd 的 80）" \
				"访问 http://该域名会落到路由器自己的 80 端口（表现为打开 LuCI 登录页）。HTTPS 走 443 一般不受影响。修法：把 uhttpd 只绑 LAN 网关（uci set uhttpd.main.listen_http=192.168.1.1:80 后 restart uhttpd），再执行 relay.sh apply；单纯从 relay_ports 去掉 80 不能消除跳转"
		else
			chk "relay_$_relay_i" "中继 $_rd" warn "$_lsn/$_pt 端口在监听（缺$_miss）" \
				"执行 relay.sh apply 看它的告警：可能是端口被占用或 socat 没起来"
		fi
	elif [ -z "$(srun_resolve6 "$_rd" "$RESOLVER")" ]; then
		chk "relay_$_relay_i" "中继 $_rd" warn "$_rd -> $_rip 在监听，但 $RESOLVER 解析不到 AAAA" \
			"检查 WAN / relay_resolver"
	else
		chk "relay_$_relay_i" "中继 $_rd" ok "$_rd -> $_rip（$_lsn/$_pt 端口在监听）" ""
	fi
done <<EOF
$(srun_uci_list compat relay_domain)
EOF
if [ "$_relay_i" -eq 0 ]; then
	if [ "$_relay_en" = 1 ]; then
		chk relay_none "中继" warn "中继已启用但没有配置域名" "在配置页的「中继域名」里加一行一个域名"
	else
		chk relay_none "中继" ok "中继未启用（relay_enabled=0）" ""
	fi
fi

# ---------------------------------------------------------------- 12. 开机服务
if [ -e /etc/rc.d/S??srun ] || [ -e /etc/rc.d/S*srun ]; then
	chk initd "开机自起" ok "/etc/init.d/srun 已 enable" ""
else
	chk initd "开机自起" warn "/etc/init.d/srun 未 enable" "/etc/init.d/srun enable"
fi

# ---------------------------------------------------------------- 13. 最近日志
_recent=$(logread 2>/dev/null | grep -i -E 'srun|pppd' |
		grep -i -E 'E2531|authentication failed|auth failed|login failure|timed out|timeout|no response' |
		tail -n 1)
if [ -n "$_recent" ]; then
	chk logs "最近失败日志" warn "$(srun_redact "$_recent")" "看 logread | grep -E 'pppd|srun' 的完整上下文"
else
	chk logs "最近失败日志" ok "logread 里没有 srun/pppd 的失败关键词" ""
fi

# ---------------------------------------------------------------- 诊断包
BUNDLE_PATH=""
BUNDLE_JSON=""
if [ "$BUNDLE" = 1 ]; then
	_cd=""
	for _p in /usr/share/srun/collect-diag.sh /etc/srun/collect-diag.sh; do
		[ -f "$_p" ] && { _cd=$_p; break; }
	done
	if [ -z "$_cd" ]; then
		chk bundle "诊断包" fail "找不到 collect-diag.sh" "把 router/diagnostics/collect-diag.sh 部署到 /usr/share/srun/"
	else
		BUNDLE_PATH="$SRUN_TMP/srun-diag-$(date +%Y%m%d-%H%M%S).txt"
		( SITE1="$FIRST_DOMAIN" SITE2="" OUT="$BUNDLE_PATH" sh "$_cd" ) >/dev/null 2>&1

		# 二次脱敏：不再依赖旧 token 变量；统一调用可识别 {S4} 跨行 Name 的 srun_redact。
		if [ -f "$BUNDLE_PATH" ]; then
			srun_redact "$(cat "$BUNDLE_PATH" 2>/dev/null)" > "$BUNDLE_PATH.tmp" 2>/dev/null &&
				mv -f "$BUNDLE_PATH.tmp" "$BUNDLE_PATH"
			_sz=$(wc -c < "$BUNDLE_PATH" 2>/dev/null | tr -d ' ')
			chk bundle "诊断包" ok "$BUNDLE_PATH（${_sz:-?} 字节，已脱敏）" "scp 下来：scp root@<router>:$BUNDLE_PATH ."
			BUNDLE_JSON="\"bundle\":$(srun_json_str "$BUNDLE_PATH"),\"bundle_size\":$(srun_json_num "$_sz"),"
		else
			chk bundle "诊断包" fail "诊断包生成失败" "手工执行 sh $_cd 看报错"
		fi
	fi
fi

# ---------------------------------------------------------------- 输出
if [ "$TEXT" = 1 ]; then
	printf 'Srun 诊断  %s\n' "$(srun_now_ts)"
	printf '%s\n' "$CHECKS_TXT" | grep .
	printf '\n汇总：%s 项正常，%s 项警告，%s 项失败\n' "$N_OK" "$N_WARN" "$N_FAIL"
	[ -n "$BUNDLE_PATH" ] && printf '诊断包：%s\n' "$BUNDLE_PATH"
	exit 0
fi

printf '{"ok":true,%s"summary":{"ok":%s,"warn":%s,"fail":%s},"checks":[%s],"message":%s}\n' \
	"$BUNDLE_JSON" "$N_OK" "$N_WARN" "$N_FAIL" "$CHECKS" \
	"$(srun_json_str "$N_OK 项正常，$N_WARN 项警告，$N_FAIL 项失败")"
exit 0
