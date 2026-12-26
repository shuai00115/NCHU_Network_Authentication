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
DIAG_IFACE_OK=0
srun_iface_check "$SRUN_CFG_WAN_IFACE" && DIAG_IFACE_OK=1
DIAG_IFACE_CODE=$SRUN_IFACE_CHECK_CODE
DIAG_IFACE_MSG=$SRUN_IFACE_CHECK_MSG
DIAG_ACTIVE=0
if [ "$SRUN_CFG_ACTIVE" = 1 ] && [ "$DIAG_IFACE_OK" = 1 ]; then DIAG_ACTIVE=1; fi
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

# ---------------------------------------------------------------- 1. wrapper
# 未配置/停用不是“程序损坏”：此时不应把原版 pppd 判为失败。
srun_wrapper_state
if [ "$SRUN_CFG_MODE" = legacy ]; then
	if [ "$SRUN_WRAPPER_INSTALLED" = 1 ]; then
		chk wrapper "pppd wrapper" ok "$SRUN_PPPD 旧模型 wrapper 在位（$SRUN_WRAPPER_HOW）" ""
	else
		chk wrapper "pppd wrapper" fail "$SRUN_PPPD 旧模型 wrapper 不在位（$SRUN_WRAPPER_HOW）" \
			"执行 /usr/libexec/srun/apply.sh --heal 尝试恢复旧 wrapper；确认迁移仍由用户显式操作"
	fi
elif [ "$DIAG_ACTIVE" != 1 ]; then
	if [ "$SRUN_CFG_ENABLED" = 1 ]; then
		chk wrapper "pppd wrapper" warn "已启用但配置不完整，尚未接管 pppd（$SRUN_WRAPPER_HOW；安全透传原版）" \
			"补全账号/身份并确认 WAN 接口后保存配置"
	else
		chk wrapper "pppd wrapper" ok "未启用/未配置：pppd 不被接管（当前 $SRUN_WRAPPER_HOW，原版拨号不受影响）" ""
	fi
elif [ "$SRUN_WRAPPER_INSTALLED" = 1 ] && [ "$SRUN_WRAPPER_HOW" = legacy-marker ]; then
	chk wrapper "pppd wrapper" fail "$SRUN_PPPD 仍是旧 token 模型的 wrapper，不会使用共享 codec" \
		"执行 /usr/libexec/srun/apply.sh --heal 或保存一次配置，切换到新版 wrapper"
elif [ "$SRUN_WRAPPER_INSTALLED" = 1 ]; then
	chk wrapper "pppd wrapper" ok "$SRUN_PPPD 在位（$SRUN_WRAPPER_HOW）" ""
else
	chk wrapper "pppd wrapper" fail "$SRUN_PPPD 不是本项目的新版 wrapper（$SRUN_WRAPPER_HOW）" \
		"在「状态」页点「一键自愈」；自愈会先验证原版 pppd 再改文件"
fi

# 固件升级后 /usr/sbin/pppd 可能变为新版原版，而旧 pppd.real 已不匹配。
# 用 srun_pppd_probe 同时检查存在、可执行、非 wrapper 且 --version 可运行。
if [ "$DIAG_ACTIVE" != 1 ] && [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
	chk pppd_real "原版 pppd" ok "未接管，当前无需 pppd.real 备份" ""
elif srun_pppd_probe "$SRUN_PPPD_REAL"; then
	chk pppd_real "原版 pppd" ok "$SRUN_PPPD_REAL（$SRUN_PPPD_PROBE_VERSION）" ""
else
	chk pppd_real "原版 pppd" fail "$SRUN_PPPD_REAL 不可用：$SRUN_PPPD_PROBE_MSG" \
		"先确认 pppd 包与原版程序；人工检查后再 /etc/init.d/srun heal。禁止把 wrapper 当备份"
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
elif [ "$SRUN_CFG_MODE" = unconfigured ]; then
	chk account "账号配置" warn "原始账号尚未配置（全新安装默认停用，尚未接管网络）" "在「配置」页填写原始账号（本地部分）并选择身份后启用"
else
	chk account "账号配置" fail "$SRUN_AUTH_REASON" "查看账号/身份输入并在「配置」页重新保存"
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
elif [ "$SRUN_CFG_MODE" = unconfigured ]; then
	chk name_len "CHAP Name 长度" warn "未配置，尚不计算动态长度" "填写账号并启用后这里会显示实际/期望长度"
else
	chk name_len "CHAP Name 长度" fail "无法计算：$SRUN_AUTH_REASON" "先修复账号/身份配置"
fi

# ---------------------------------------------------------------- 4. 时间
if srun_time_ok_current; then
	chk time "系统时间" ok "$(srun_now_ts)（UTC+8，完整日期/epoch 范围通过；不等于已确认 NTP 同步）" ""
else
	chk time "系统时间" fail "完整日期/epoch 未通过可信范围（year=$(srun_year)），可能还没同步" \
		"路由器无 RTC：等时间校正后重试；require_time=1 时拨号会被拦截（范围检查不证明 NTP 已同步）"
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
if [ "$DIAG_ACTIVE" != 1 ] && [ "$SRUN_CFG_ENABLED" != 1 ]; then
	chk wan_iface "WAN 接口配置" ok "未启用，不要求 PPPoE 接口" ""
elif [ "$DIAG_IFACE_OK" = 1 ]; then
	chk wan_iface "WAN 接口配置" ok "$SRUN_CFG_WAN_IFACE → proto=$SRUN_IFACE_CHECK_PROTO" ""
else
	chk wan_iface "WAN 接口配置" fail "$DIAG_IFACE_MSG" \
		"在「配置」页选择 /etc/config/network 中实际存在的 PPPoE 接口；本插件不会接管其它接口"
fi
if [ "$DIAG_ACTIVE" != 1 ]; then
	chk wan "WAN 会话" warn "当前未生效（未启用/未配置），不判定会话（$SRUN_CFG_WAN_IFACE）" \
		"完成账号和接口配置并启用后，保存配置即可检查"
elif [ "$SRUN_WAN_VALID" != 1 ] || [ "$SRUN_WAN_PROTO" != pppoe ]; then
	chk wan "WAN 会话" warn "接口状态不可用或实际协议不是 PPPoE" "请检查 WAN 实际网络协议"
elif [ "$SRUN_WAN_IPV4_OK" = 1 ] && [ "$SRUN_WAN_PPPOE_SESSION" = 1 ]; then
	chk wan "WAN 会话" ok "$SRUN_CFG_WAN_IFACE -> $SRUN_WAN_DEV，接口 up、PPPoE 会话已建立、IPv4 $SRUN_WAN_IPV4；认证状态尚未确认" ""
elif [ "$SRUN_WAN_PENDING" = 1 ]; then
	chk wan "WAN 会话" warn "正在拨号（pending），尚未确认 PPPoE 会话与 IPv4" "等几秒；一直不成功看 logread | grep pppd"
elif [ "$SRUN_WAN_IFACE_UP" = 1 ] && [ "$SRUN_WAN_PPPOE_SESSION" = 1 ]; then
	chk wan "WAN 会话" warn "接口 up、PPPoE 会话已建立，但尚未取得 IPv4（认证状态未确认）" \
		"看 logread | grep -E 'pppd|ipcp'；确认账号/密码并稍后重试"
elif [ "$SRUN_WAN_IFACE_UP" = 1 ]; then
	chk wan "WAN 会话" warn "接口 up=true，但没有 l3_device / PPPoE 会话（不能视为已认证）" \
		"检查所选 interface proto 是否 pppoe、网络接口是否实际拨号；看 logread | grep pppd"
else
	chk wan "WAN 会话" fail "没有 IPv4，接口也未启动（$SRUN_CFG_WAN_IFACE）" "点「立即拨号」；失败原因看 logread | grep -E 'pppd|srun'"
fi

# ---------------------------------------------------------------- 7. DNS 重绑定
_reb=$(srun_dhcp_get rebind_domain)
_ok=0
for _t in $_reb; do
	case "$SRUN_CFG_REALM" in
		"$_t"|*".$_t") _ok=1 ;;
	esac
done
_rebprot=$(srun_dhcp_get rebind_protection)
[ -n "$_rebprot" ] || _rebprot=1
_rebcand=$(srun_rebind_candidate "$SRUN_CFG_REALM" 2>/dev/null) || _rebcand=''
if [ "$DIAG_ACTIVE" != 1 ] && [ "$SRUN_CFG_MODE" != legacy ]; then
	chk rebind "DNS 重绑定保护" warn "当前未启用/未配置，尚未检查 DNS 白名单（protection=$_rebprot）" \
		"启用并保存后，rebind_whitelist=1 会自动维护 nchu.edu.cn；本版本不直接信任任意 realm"
elif [ "$_rebprot" = "0" ]; then
	chk rebind "DNS 重绑定保护" warn "rebind_protection=0（保护已关闭）" \
		"不建议关闭；应开启保护并让 rebind_whitelist 只维护 nchu.edu.cn"
elif [ "$_ok" = 1 ]; then
	chk rebind "DNS 重绑定保护" ok "realm 命中白名单（${_reb:-空}；rebind_whitelist=$SRUN_CFG_REBIND_WHITELIST）" ""
elif [ "$SRUN_CFG_REBIND_WHITELIST" = 1 ] && [ -n "$_rebcand" ]; then
	chk rebind "DNS 重绑定保护" fail "realm=$SRUN_CFG_REALM 不在 rebind_domain（${_reb:-空}）；自动维护尚未应用" \
		"在「配置」页保存一次（apply 会只增删插件记录的 $_rebcand）；也可手动启用 rebind_whitelist"
elif [ "$SRUN_CFG_REBIND_WHITELIST" = 1 ]; then
	chk rebind "DNS 重绑定保护" warn "realm=$SRUN_CFG_REALM 不属于自动维护范围（仅 nchu.edu.cn）；未改白名单" \
		"仅校园官方域自动维护；自定义 realm 需要人工确认并维护 whitelist"
else
	chk rebind "DNS 重绑定保护" fail "realm=$SRUN_CFG_REALM 不在 rebind_domain（${_reb:-空}），且 rebind_whitelist=0" \
		"手动配置白名单或在「配置」页开启「自动维护 dnsmasq rebind_domain」并保存"
fi

# ---------------------------------------------------------------- 8. 官网 DNS 覆盖
case " $(srun_dhcp_get address) " in
    *" /www.nchu.edu.cn/"*)
        chk site_dns "官网 DNS" warn "www.nchu.edu.cn 仍有本地地址覆盖，未必使用校园 DNS" \
            "请核对 dnsmasq 的 address 规则。旧版用户请参阅项目升级说明，保留校园域名白名单。" ;;
    *) chk site_dns "官网 DNS" ok "未发现官网专用的 address 覆盖" "" ;;
esac

# ---------------------------------------------------------------- 9. 开机服务
if [ -e /etc/rc.d/S??srun ] || [ -e /etc/rc.d/S*srun ]; then
	chk initd "开机自起" ok "/etc/init.d/srun 已 enable" ""
else
	chk initd "开机自起" warn "/etc/init.d/srun 未 enable" "/etc/init.d/srun enable"
fi

# ---------------------------------------------------------------- 10. 最近日志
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
		( SITE1="$FIRST_DOMAIN" SITE2="" WAN_IFACE="$WAN_IFACE" OUT="$BUNDLE_PATH" sh "$_cd" ) >/dev/null 2>&1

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
