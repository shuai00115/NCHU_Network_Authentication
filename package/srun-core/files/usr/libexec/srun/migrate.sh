#!/bin/sh
# =============================================================================
# migrate.sh -- 旧 token/offset 模型到 account 模型的一次性、显式确认迁移
#
#   migrate.sh --check              # 只读：验证候选并输出脱敏元数据
#   migrate.sh --confirm            # 重新校验，备份旧配置，然后切换（需用户明确操作）
#   migrate.sh --rollback [备份ID]  # 从备份恢复；不自动拨号
#
# 绝不从 90_srun / postinst / init 自动调用 --confirm。
# 解码规则：16 位小写 hex -> 每字节 -4 (mod 256) -> 8 个字节；必须全为安全
# 可打印 ASCII（排除 @/#/空白/控制字），且 byte_sum == 旧 counter_offset。
# 失败或未确认时原文件一字不动。输出永不包含完整账号/token/encoded。
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
[ -f "$SRUN_LIB" ] || { printf '{"ok":false,"message":"missing lib"}\n'; exit 1; }
. "$SRUN_LIB"

MODE=check
BK_ID=''
for _arg in "$@"; do
	case "$_arg" in
		--check) MODE=check ;;
		--confirm) MODE=confirm ;;
		--rollback) MODE=rollback ;;
		-h|--help) printf 'usage: migrate.sh --check | --confirm | --rollback [BACKUP_ID]\n'; exit 0 ;;
		-*) printf 'migrate.sh: unknown argument: %s\n' "$_arg" >&2; exit 2 ;;
		*) [ "$MODE" = rollback ] && BK_ID=$_arg || { printf 'migrate.sh: unknown argument: %s\n' "$_arg" >&2; exit 2; } ;;
	esac
done

json_fail() { printf '{"ok":false,"ready":false,"message":%s}\n' "$(srun_json_str "$1")"; exit 1; }

# 确认/回滚都会改关键文件：与 apply/self-heal 共用同一把 BusyBox mkdir mutex。
if [ "$MODE" != check ]; then
	if ! srun_lock_acquire; then
		printf '{"ok":false,"ready":false,"message":%s}\n' "$(srun_json_str '另一个 srun 操作正在进行（迁移未开始），请稍后重试')"
		exit 1
	fi
	umask 077
	MIG_TMP=''
	trap '[ -z "$MIG_TMP" ] || rm -rf "$MIG_TMP"; srun_lock_release' 0
	trap 'exit 1' 1 2 15
	MIG_TMP=$(mktemp -d "$SRUN_TMP/srun-migrate.XXXXXX") || json_fail "无法准备迁移目录"
	if [ "$MODE" = confirm ]; then
		SRUN_FORM_STAGE=$MIG_TMP/new
		srun_private_begin "$SRUN_FORM_STAGE" srun "$SRUN_UCI_FILE" || json_fail "无法读取独立配置，请先处理 srun 暂存"
	fi
fi

# ------------------------------------------------------------- 回滚
BK_ROOT=$SRUN_ETC/srun/backups
UCI_FIELDS="account identity realm_override realm counter_offset token_file verify_name_length"
delete_if_present() {
	srun_config_uci -q get "$1" >/dev/null 2>&1 || return 0
	srun_config_uci -q delete "$1" 2>/dev/null
}

restore_uci_values() {
	local _bk _opt _present _val
	_bk=$1
	[ -d "$_bk" ] || return 1
	SRUN_FORM_STAGE=$MIG_TMP/restore
	srun_private_begin "$SRUN_FORM_STAGE" srun "$SRUN_UCI_FILE" || return 1
	for _opt in $UCI_FIELDS; do
		_present=$(cat "$_bk/uci_$_opt.p" 2>/dev/null) || continue
		if [ "$_present" = 1 ]; then
			_val=$(cat "$_bk/uci_$_opt.v" 2>/dev/null)
			srun_config_uci set "srun.main.$_opt=$_val" 2>/dev/null || return 1
		else
			delete_if_present "srun.main.$_opt" || return 1
		fi
	done
	srun_private_publish "$SRUN_FORM_STAGE" srun "$SRUN_UCI_FILE" 600 || return 1
	SRUN_FORM_STAGE=''
	return 0
}
restore_backup() {
	local _bk _present _path _file _remove_dns _mode
	_bk=$1
	[ -f "$_bk/manifest" ] || return 1
	_remove_dns=0
	# 先核对所有文件。真实拨号程序的快照仅用于比较，不能降级系统程序。
	while IFS='|' read -r _present _path _file; do
		case "$_path" in
			"$SRUN_DHCP_UCI_FILE"|"$SRUN_PPPD_REAL.prev"|"$SRUN_UCI_FILE") continue ;;
			"$SRUN_DNS_MANAGED_FILE")
				if [ "$_present" = 0 ]; then _remove_dns=1; fi
				continue ;;
			"$SRUN_PPPD_REAL")
				if [ "$MODE" = rollback ] && [ "$_present" = 1 ]; then
					cmp -s "$_bk/$_file" "$_path" || json_fail "原版 pppd 备份已变化，未执行回滚"
				fi
				continue ;;
			"$SRUN_PPPD")
				if [ "$MODE" = rollback ]; then
					srun_wrapper_state
					if [ -e "$_path" ] && [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
						cmp -s "$_bk/$_file" "$_path" || json_fail "系统 pppd 已变化，未执行回滚"
					fi
					if [ "$_present" = 1 ] && grep -qF "$SRUN_WRAPPER_MARKER" "$_bk/$_file"; then
						srun_pppd_probe "$SRUN_PPPD_REAL" || json_fail "当前缺少可用原版 pppd，未执行回滚"
					fi
				fi ;;
		esac
		[ "$_present" != 1 ] || [ -f "$_bk/$_file" ] || return 1
	done < "$_bk/manifest"
	[ ! -s "$SRUN_UCI_DELTA_DIR/srun" ] || return 1
	if [ "$_remove_dns" = 1 ]; then srun_sync_dns 0 || return 1; fi
	restore_uci_values "$_bk" || return 1
	while IFS='|' read -r _present _path _file; do
		# 兼容旧备份清单，也不回写整个 DHCP、srun 或 pppd.real 文件。
		case "$_path" in
			''|"$SRUN_UCI_FILE"|"$SRUN_DHCP_UCI_FILE"|"$SRUN_DNS_MANAGED_FILE"|"$SRUN_PPPD_REAL"|"$SRUN_PPPD_REAL.prev") continue ;;
		esac
		if [ "$_present" = 1 ]; then
			cmp -s "$_bk/$_file" "$_path" && continue
			_mode=$(srun_file_mode "$_bk/$_file") || return 1
			srun_atomic_copy "$_bk/$_file" "$_path" "$_mode" || return 1
		else
			rm -f "$_path" 2>/dev/null || return 1
		fi
	done < "$_bk/manifest"
	return 0
}

if [ "$MODE" = rollback ]; then
	if [ -z "$BK_ID" ] && [ -f "$BK_ROOT/latest" ]; then BK_ID=$(cat "$BK_ROOT/latest" 2>/dev/null); fi
	[ -n "$BK_ID" ] || json_fail "没有可用的迁移备份"
	case "$BK_ID" in */*|*..*) json_fail "非法备份标识" ;; esac
	_bk="$BK_ROOT/$BK_ID"
	[ -d "$_bk" ] || json_fail "找不到迁移备份"
	if restore_backup "$_bk"; then
		printf '{"ok":true,"message":%s,"backup_id":%s}\n' "$(srun_json_str "已恢复迁移前配置；旧链路将在下次拨号时生效，未自动重拨")" "$(srun_json_str "$BK_ID")"
		exit 0
	else
		json_fail "恢复备份失败，原备份仍保留在 $BK_ROOT/$BK_ID"
	fi
fi

# ------------------------------------------------------------- 候选校验
# 成功时设置 MC_ACCOUNT MC_IDENTITY MC_REALM MC_REALM_OVERRIDE MC_BYTE_SUM MC_OFFSET
mc_legacy_candidate() {
	local _tok _n _off _off2 _offn _sum _realm _realm2 _pair _i _val _acct _std_realm _identity _override _h
	MC_ACCOUNT=''; MC_IDENTITY=''; MC_REALM=''; MC_REALM_OVERRIDE=''; MC_BYTE_SUM=''; MC_OFFSET=''
	[ "$SRUN_CFG_MODE" = legacy ] || return 1
	[ -f "$SRUN_TOKEN_FILE_LEGACY" ] || return 1
	_tok=$(cat "$SRUN_TOKEN_FILE_LEGACY" 2>/dev/null)
	[ "${#_tok}" -eq 16 ] || return 1
	case "$_tok" in *[!0-9a-f]*) return 1 ;; esac

	# 16 hex = 8 个原始本地账号字节；每字节减 4（mod 256）后必须是安全 ASCII。
	_i=1; _acct=''
	while [ "$_i" -le 16 ]; do
		_pair=$(printf '%s' "$_tok" | cut -c "$_i-$((_i+1))" 2>/dev/null)
		[ "${#_pair}" -eq 2 ] || return 1
		_val=$(( 0x$_pair )) || return 1
		_val=$((_val - 4)); [ "$_val" -lt 0 ] && _val=$((_val + 256))
		_h=$(printf '%03o' "$_val") || return 1
		_acct="$_acct$(printf "\\$_h")"
		_i=$((_i+2))
	done
	srun_codec_account_ok "$_acct" || return 1
	_sum=$(srun_codec_byte_sum "$_acct") || return 1

	# 旧 offset 的运行时文件与 UCI 旧字段若同时存在，必须一致。
	_off=''
	if [ -f "$SRUN_OFFSET_FILE" ]; then _off=$(tr -d '\r\n' < "$SRUN_OFFSET_FILE" 2>/dev/null); fi
	_off2=$(srun_uci_get main counter_offset)
	if [ -n "$_off" ] && [ -n "$_off2" ] && [ "$_off" != "$_off2" ]; then return 1; fi
	[ -n "$_off" ] || _off=$_off2
	case "$_off" in ''|*[!0-9]*) return 1 ;; esac
	_offn=$(srun_strip_zero "$_off")
	[ "$_offn" = "$_sum" ] || return 1

	# 旧 realm：运行时文件优先，并与 UCI 旧 realm 核对。
	_realm=''
	if [ -f "$SRUN_REALM_FILE" ]; then _realm=$(tr -d '\r\n' < "$SRUN_REALM_FILE" 2>/dev/null); fi
	_realm2=$(srun_uci_get main realm)
	if [ -n "$_realm" ] && [ -n "$_realm2" ] && [ "$_realm" != "$_realm2" ]; then return 1; fi
	[ -n "$_realm" ] || _realm=$_realm2
	[ -n "$_realm" ] || _realm=$(srun_codec_identity_realm student)
	srun_codec_realm_ok "$_realm" || return 1

	_identity=other; _override=$_realm
	for _h in student teacher other; do
		_std_realm=$(srun_codec_identity_realm "$_h") || continue
		if [ "$_realm" = "$_std_realm" ]; then _identity=$_h; _override=''; break; fi
	done

	MC_ACCOUNT=$_acct
	MC_IDENTITY=$_identity
	MC_REALM=$_realm
	MC_REALM_OVERRIDE=$_override
	MC_BYTE_SUM=$_sum
	MC_OFFSET=$_offn
	return 0
}

mc_describe_failure() {
	if [ "$SRUN_CFG_MODE" = account ]; then
		printf '%s' "当前已是 account 模型，无需迁移"
	elif [ "$SRUN_CFG_MODE" != legacy ]; then
		printf '%s' "没有检测到可迁移的旧 token/offset 配置"
	elif [ ! -f "$SRUN_TOKEN_FILE_LEGACY" ]; then
		printf '%s' "旧 token 文件不存在，无法迁移"
	else
		printf '%s' "旧 token/offset 校验失败：需为 16 位小写 hex、解码后全部是安全可打印账号字节且 byte_sum 等于旧 counter_offset；若旧文件不一致则先人工核对"
	fi
}

srun_cfg_load

if ! mc_legacy_candidate; then
	_msg=$(mc_describe_failure)
	printf '{"ok":false,"ready":false,"message":%s}\n' "$(srun_json_str "$_msg")"
	exit 1
fi

if [ "$MODE" = check ]; then
	printf '{"ok":true,"ready":true,"message":%s,"account_len":%s,"identity":%s,"realm":%s,"realm_override":%s,"byte_sum":%s,"old_offset":%s}\n' \
		"$(srun_json_str "旧配置可以迁移：请确认后在「配置」页点击确认迁移；未确认前不会改任何文件")" \
		"${#MC_ACCOUNT}" "$(srun_json_str "$MC_IDENTITY")" "$(srun_json_str "$MC_REALM")" \
		"$(srun_json_str "$MC_REALM_OVERRIDE")" "$(srun_json_str "$MC_BYTE_SUM")" "$(srun_json_str "$MC_OFFSET")"
	exit 0
fi

# ------------------------------------------------------------- 确认迁移
umask 077
mkdir -p "$BK_ROOT" 2>/dev/null
_bid=$(date '+%Y%m%d-%H%M%S')-$$
_bk="$BK_ROOT/$_bid"
mkdir "$_bk" 2>/dev/null || json_fail "无法创建迁移备份目录"
chmod 700 "$BK_ROOT" "$_bk" 2>/dev/null || :
: > "$_bk/manifest" || json_fail "无法写迁移备份清单"
BK_N=0
backup_one() {
	local _path _id _present _file
	_path=$1
	BK_N=$((BK_N + 1)); _file=f$BK_N
	if [ -e "$_path" ]; then
		cp -p "$_path" "$_bk/$_file" 2>/dev/null || return 1
		_present=1
	else
		_present=0
	fi
	printf '%s|%s|%s\n' "$_present" "$_path" "$_file" >> "$_bk/manifest" || return 1
	return 0
}

# 失败时恢复用；全部是绝对路径或测试注入的绝对路径。
for _p in "$SRUN_UCI_FILE" "$SRUN_TOKEN_FILE_LEGACY" "$SRUN_OFFSET_FILE" "$SRUN_REALM_FILE" \
	"$SRUN_IDENTITY_FILE" "$SRUN_ACCOUNT_FILE" "$SRUN_ACCOUNT_MODE_MARKER" \
	"$SRUN_ENABLED_FILE" "$SRUN_MANUAL_FILE" "$SRUN_PPPD" "$SRUN_WRAPPER_SRC_MAIN" \
	"$SRUN_CODEC_PERSIST" "$SRUN_PPPD_REAL" \
	"$SRUN_WAN_IFACE_FILE" "$SRUN_LOG_FILE_RUNTIME" "$SRUN_DNS_MANAGED_FILE"; do
	backup_one "$_p" || json_fail "备份旧配置失败，未做任何切换"
done

# 另存 UCI 旧值的逐项快照：实际路由器上 manifest 里的整份 config 已在备份，
# 这里还允许在只有 uci 命令的测试/快照环境里用 uci set/delete 精确恢复。
for _opt in $UCI_FIELDS; do
	if _val=$(srun_config_uci -q get "srun.main.$_opt" 2>/dev/null); then
		printf '1\n' > "$_bk/uci_$_opt.p"
	else
		printf '0\n' > "$_bk/uci_$_opt.p"
		_val=''
	fi
	printf '%s' "$_val" > "$_bk/uci_$_opt.v" || json_fail "写 UCI 值快照失败，未做任何切换"
done

# 备份完成后才改 UCI；旧字段删除前的完整 UCI 已在备份里。
srun_config_uci set "srun.main.account=$MC_ACCOUNT" || json_fail "写入 UCI account 失败，旧配置未切换"
srun_config_uci set "srun.main.identity=$MC_IDENTITY" || json_fail "写入 UCI identity 失败，旧配置未切换"
srun_config_uci set "srun.main.realm_override=$MC_REALM_OVERRIDE" || json_fail "写入 UCI realm_override 失败，旧配置未切换"
for _opt in realm counter_offset token_file verify_name_length; do
	delete_if_present "srun.main.$_opt" || json_fail "删除旧字段失败，旧配置未切换"
done
srun_private_publish "$SRUN_FORM_STAGE" srun "$SRUN_UCI_FILE" 600 || json_fail "提交失败或配置已变化，未切换"
SRUN_FORM_STAGE=''

printf '%s\n' "$_bid" > "$BK_ROOT/latest" 2>/dev/null

# 旧 /etc/srun/pppd-wrapper.sh 是旧模型，不能当新版 wrapper 的 source。
# 包内的新源已在部署时安装；先在备份后把它放到持久源位置，再让 apply 切换。
[ -f "$SRUN_WRAPPER_SRC_PKG" ] || {
	restore_backup "$_bk" || json_fail "缺少新版 wrapper 源且自动恢复备份失败；备份仍在 $BK_ROOT/$_bid"
	json_fail "缺少新版 wrapper 源（$SRUN_WRAPPER_SRC_PKG），已从备份恢复旧配置"
}
if ! srun_atomic_copy "$SRUN_WRAPPER_SRC_PKG" "$SRUN_WRAPPER_SRC_MAIN" 755; then
	restore_backup "$_bk" || json_fail "写持久 wrapper 源失败且自动恢复也失败；备份仍在 $BK_ROOT/$_bid"
	json_fail "写持久 wrapper 源失败，已从备份恢复旧配置"
fi

# 在同一个 shell 的子 shell 里 source apply，保留离线测试的 uci mock 函数；
# 在路由器上 apply 的行为相同（先 set -- 清掉 migrate 的参数）。
_apply_out=$( set --; SRUN_LOCK_BORROW=1; . "${SRUN_LIB%/*}/apply.sh" 2>/dev/null )
case "$_apply_out" in
	*'"ok":true'*) : ;;
	*) restore_backup "$_bk" || json_fail "应用新配置失败，且自动恢复备份也失败；备份仍在 $BK_ROOT/$_bid"
	   json_fail "应用新配置失败，已从迁移备份恢复旧配置" ;;
esac

printf '{"ok":true,"migrated":true,"message":%s,"backup_id":%s,"account_len":%s,"identity":%s,"realm":%s}\n' \
	"$(srun_json_str "迁移完成：已切换为 account 模型，旧文件仍在备份中；不会自动重拨")" \
	"$(srun_json_str "$_bid")" "${#MC_ACCOUNT}" "$(srun_json_str "$MC_IDENTITY")" "$(srun_json_str "$MC_REALM")"
exit 0
