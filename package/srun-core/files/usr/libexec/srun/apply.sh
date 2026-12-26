#!/bin/sh
# =============================================================================
# apply.sh -- 把 /etc/config/srun 校验后下发到运行期文件（UCI -> /etc/srun.*）
#
#   apply.sh            # 校验 + 下发 + 按需修复 wrapper
#   apply.sh --form     # LuCI 固定表单字段，在私有 UCI 暂存区中校验、提交
#   apply.sh --commit   # 校验通过后提交 srun（以及显式传入的 network 密码），再下发
#   apply.sh --heal     # 强制重装 pppd wrapper + codec（仅当前配置有效启用时）
#
# 安全约束（v0.2.1）：
#   * 先在 UCI 暂存值上校验，失败不 commit、不写任何持久配置。
#   * 同目录临时文件 + 原子 mv 切换，提交或切换出错时按快照恢复。
#   * 全新安装 / 未配置 / enabled=0 时绝不会安装或修改 /usr/sbin/pppd。
#   * 只有经 srun_pppd_probe 验证过的原版 pppd 才能被备份；备份也验证后才可覆盖。
#   * 系统升级后 /usr/sbin/pppd 变化：旧备份归档为 pppd.real.prev 后再备份新版。
#   * apply 不重拨、不重启 WAN；只写文件。网络密码由 config.js 用环境变量传入，
#     不进入 argv/日志/JSON；network 的其它 LuCI 暂存修改不会被误提交。
#
# 输出：{"ok":bool,"message":str,"changed":[str],"warnings":[str],
#        "code":str,"status":"success|accepted|error"}
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","changed":[],"warnings":[],"code":"DEPENDENCY_MISSING","status":"error"}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

HEAL=0
FORM=0
COMMIT=0
for _arg in "$@"; do
	case "$_arg" in
		--commit) COMMIT=1 ;;
		--form) COMMIT=1; FORM=1 ;;
		--heal) HEAL=1 ;;
		-h|--help) printf 'usage: apply.sh [--commit|--form] [--heal]\n'; exit 0 ;;
		*)
			printf '{"ok":false,"message":%s,"changed":[],"warnings":[],"code":"CONFIG_INVALID","status":"error"}\n' "$(srun_json_str "unknown argument: $_arg")"
			exit 2
			;;
	esac
done

umask 077
# 先移除导出的凭据，避免继承给无关的子进程。
_new_password=${SRUN_NEW_PASSWORD:-}
unset SRUN_NEW_PASSWORD
CHANGED=""
WARNS=""
add_change() { CHANGED="${CHANGED:+"$CHANGED",}$(srun_json_str "$1")"; }
add_warn2() { WARNS="${WARNS:+"$WARNS",}$(srun_json_str "$1")"; }

LOCK_WAIT=${SRUN_LOCK_WAIT:-5}
_APPLY_LOCK_OWNED=0
if [ "${SRUN_LOCK_BORROW:-0}" = 1 ]; then
	# migrate.sh 已在同一进程/同锁下调用；子 shell 不能误删父进程的锁。
	:
else
	srun_lock_acquire
	_lrc=$?
	if [ "$_lrc" -ne 0 ]; then
		srun_result 0 "另一个 srun 操作正在进行（互斥锁 $SRUN_LOCK_DIR）；请稍后重试" "" "" "" LOCK_BUSY error
		exit 1
	fi
	_APPLY_LOCK_OWNED=1
fi

TX=""
TX_ARMED=0
TX_KEEP=0
STAGE_ACTIONS=""
STAGE_TEMPS=""
stage_n=0
tx_n=0

apply_cleanup() {
	if [ -n "$STAGE_TEMPS" ] && [ -f "$STAGE_TEMPS" ]; then
		while IFS= read -r _ctmp; do
			[ -n "$_ctmp" ] && rm -f "$_ctmp" 2>/dev/null
		done < "$STAGE_TEMPS"
	fi
	if [ -n "$TX" ] && [ -d "$TX" ] && [ "$TX_KEEP" != 1 ]; then
		rm -rf "$TX" 2>/dev/null
	fi
	[ "$_APPLY_LOCK_OWNED" = 1 ] && srun_lock_release
}
trap 'apply_cleanup' 0

# ---------------------------------------------------------------- 事务快照
# 恢复用快照包含持久 UCI 文件、UCI 写暂存、运行期文件、wrapper 源/持久副本、
# pppd 及备份。回滚时按同一份清单全部恢复；失败会明确报告且保留 TX 目录。
tx_save() {
	local _p _b _m
	_p=$1
	tx_n=$((tx_n + 1))
	_b="b$tx_n"
	if [ -e "$_p" ] || [ -L "$_p" ]; then
		cp -p "$_p" "$TX/$_b" 2>/dev/null || return 1
		_m=$(srun_file_mode "$_p" 2>/dev/null)
		[ -n "$_m" ] || _m=600
		printf '1|%s|%s|%s\n' "$_p" "$_b" "$_m" >> "$TX/manifest" || return 1
	else
		printf '0|%s|-|0\n' "$_p" >> "$TX/manifest" || return 1
	fi
	return 0
}

tx_snapshot() {
	local _p
	: > "$TX/manifest" || return 1
	if [ "$COMMIT" = 1 ]; then
		tx_save "$SRUN_UCI_FILE" || return 1
		if [ "$FORM" = 0 ]; then tx_save "$SRUN_UCI_DELTA_DIR/srun" || return 1; fi
	fi
	if [ "$WANT_PASSWORD" = 1 ]; then tx_save "$SRUN_NETWORK_UCI_FILE" || return 1; fi
	for _p in \
		"$SRUN_ACCOUNT_FILE" "$SRUN_IDENTITY_FILE" "$SRUN_REALM_FILE" \
		"$SRUN_WAN_IFACE_FILE" "$SRUN_LOG_FILE_RUNTIME" \
		"$SRUN_ACCOUNT_MODE_MARKER" "$SRUN_ENABLED_FILE" "$SRUN_MANUAL_FILE" \
		"$SRUN_WRAPPER_SRC_MAIN" "$SRUN_CODEC_PERSIST" \
		"$SRUN_PPPD" "$SRUN_PPPD_REAL" "$SRUN_PPPD_REAL.prev"; do
		tx_save "$_p" || return 1
	done
	return 0
}

tx_restore() {
	local _ok _present _p _b _m _keep_real _pkg
	_ok=0
	_keep_real=0
	while IFS='|' read -r _present _p _b _m; do
		[ -n "$_p" ] || continue
		# 入口恢复失败时，保留仍被 wrapper 依赖的备份。
		_pkg=''
		if [ "$_p" = "$SRUN_UCI_FILE" ] && [ "$FORM" = 1 ]; then _pkg=srun; fi
		if [ "$_p" = "$SRUN_NETWORK_UCI_FILE" ]; then _pkg=network; fi
		if [ -n "$_pkg" ]; then
			# 只回滚已由本次事务替换、此后未被其他写入者修改的文件。
			[ -f "$TX/publish_$_pkg" ] || continue
			if ! cmp -s "$TX/conf/txn$$_$_pkg" "$_p"; then
				if ! cmp -s "$TX/before_$_pkg" "$_p"; then _ok=1; fi
				continue
			fi
		fi
		if [ "$_keep_real" = 1 ] && [ "$_p" = "$SRUN_PPPD_REAL" ]; then continue; fi
		if [ "$_present" = 1 ]; then
			if [ ! -f "$TX/$_b" ]; then
				[ "$_p" != "$SRUN_PPPD" ] || _keep_real=1
				_ok=1
				continue
			fi
			if ! cmp -s "$TX/$_b" "$_p" 2>/dev/null; then
				if ! srun_atomic_copy "$TX/$_b" "$_p" "$_m" >/dev/null 2>&1; then
					_ok=1
					[ "$_p" != "$SRUN_PPPD" ] || _keep_real=1
				fi
			fi
		else
			if [ -e "$_p" ]; then
				rm -f "$_p" 2>/dev/null || { _ok=1; [ "$_p" != "$SRUN_PPPD" ] || _keep_real=1; }
			fi
		fi
	done < "$TX/manifest"
	return "$_ok"
}

fail() {
	local _fmsg _fcode _rrc
	trap '' 1 2 15
	_fmsg=${1:-"apply 失败"}
	_fcode=${2:-OPERATION_FAILED}
	if [ "$TX_ARMED" = 1 ] && [ -n "$TX" ] && [ -f "$TX/manifest" ]; then
		tx_restore
		_rrc=$?
		if [ "$_rrc" = 0 ]; then
			_fmsg="$_fmsg（已恢复应用前的配置/运行期文件）"
		else
			TX_KEEP=1
			_fmsg="$_fmsg；自动回滚未完全成功，请人工检查（回滚快照：$TX）"
		fi
	fi
	srun_err "apply: $_fmsg"
	srun_result 0 "$_fmsg" "$CHANGED" "$WARNS" "" "$_fcode" error
	exit 1
}

# 同目录临时文件；准备好后等 UCI commit 成功才 mv。
stage_text() {
	local _dst _mode _text _label _tmp
	_dst=$1; _mode=$2; _text=$3; _label=$4
	if [ -f "$_dst" ] && [ "$(tr -d '\r\n' < "$_dst" 2>/dev/null)" = "$_text" ]; then
		if [ "$(srun_file_mode "$_dst" 2>/dev/null)" != "$_mode" ]; then
			chmod "$_mode" "$_dst" 2>/dev/null || return 1
		fi
		return 0
	fi
	stage_n=$((stage_n + 1))
	_tmp="$_dst.srun-stage.$$.$stage_n"
	( umask 077; printf '%s\n' "$_text" > "$_tmp" ) 2>/dev/null || { rm -f "$_tmp"; return 1; }
	printf '%s\n' "$_tmp" >> "$STAGE_TEMPS" || { rm -f "$_tmp"; return 1; }
	chmod "$_mode" "$_tmp" 2>/dev/null || return 1
	[ "$(tr -d '\r\n' < "$_tmp" 2>/dev/null)" = "$_text" ] || return 1
	printf 'M|%s|%s|%s\n' "$_tmp" "$_dst" "$_label" >> "$STAGE_ACTIONS" || return 1
	return 0
}

stage_copy() {
	local _src _dst _mode _label _tmp
	_src=$1; _dst=$2; _mode=$3; _label=$4
	if [ -f "$_dst" ] && cmp -s "$_src" "$_dst" 2>/dev/null; then
		if [ "$(srun_file_mode "$_dst" 2>/dev/null)" != "$_mode" ]; then
			chmod "$_mode" "$_dst" 2>/dev/null || return 1
		fi
		return 0
	fi
	stage_n=$((stage_n + 1))
	_tmp="$_dst.srun-stage.$$.$stage_n"
	( umask 077; cp "$_src" "$_tmp" ) 2>/dev/null || { rm -f "$_tmp"; return 1; }
	printf '%s\n' "$_tmp" >> "$STAGE_TEMPS" || { rm -f "$_tmp"; return 1; }
	cmp -s "$_src" "$_tmp" 2>/dev/null || return 1
	chmod "$_mode" "$_tmp" 2>/dev/null || return 1
	printf 'M|%s|%s|%s\n' "$_tmp" "$_dst" "$_label" >> "$STAGE_ACTIONS" || return 1
	return 0
}

stage_remove() {
	local _dst _label
	_dst=$1; _label=$2
	[ -e "$_dst" ] || return 0
	printf 'R|%s|%s\n' "$_dst" "$_label" >> "$STAGE_ACTIONS" || return 1
	return 0
}

apply_stages() {
	local _kind _a _b _c
	[ -s "$STAGE_ACTIONS" ] || return 0
	while IFS='|' read -r _kind _a _b _c; do
		case "$_kind" in
			M)
				if [ "$_b" = "$SRUN_PPPD" ]; then
					srun_pppd_probe "$SRUN_PPPD_REAL" || return 1
				fi
				mv -f "$_a" "$_b" 2>/dev/null || return 1
				add_change "$_c"
				;;
			R)
				rm -f "$_a" 2>/dev/null || return 1
				add_change "$_b"
				;;
		esac
	done < "$STAGE_ACTIONS"
	return 0
}

trap 'fail "配置应用被中断" INTERRUPTED' 1 2 15
TX=$(mktemp -d "$SRUN_TMP/srun-apply.XXXXXX" 2>/dev/null) || fail "无法创建私有事务目录" SYSTEM_ERROR
publish_config() {
	local _rc
	: > "$TX/publish_$1" || fail "无法记录配置变更" SYSTEM_ERROR
	srun_private_publish "$TX" "$1" "$2" 600
	_rc=$?
	if [ "$_rc" != 0 ]; then
		rm -f "$TX/publish_$1"
		[ "$_rc" != 2 ] || fail "$1 配置已被其他操作修改，取消保存" CONFIG_CONFLICT
		fail "uci commit $1 失败" UCI_COMMIT_FAILED
	fi
}

# 仅写表单明确声明的字段。空字段删除旧值，列表整体替换，保留其余选项。
form_set() {
	local _key _value
	_key="srun.$1"
	[ "$#" = 2 ] || fail "表单缺少 $1，请刷新页面" CONFIG_INVALID
	_value=$2
	if [ -n "$_value" ]; then
		srun_config_uci -q set "$_key=$_value" || fail "暂存 $1 失败" SYSTEM_ERROR
	elif srun_config_uci -q get "$_key" >/dev/null 2>&1; then
		srun_config_uci -q delete "$_key" || fail "清除 $1 失败" SYSTEM_ERROR
	fi
}

if [ "$FORM" = 1 ]; then
	[ ! -s "$SRUN_UCI_DELTA_DIR/srun" ] && [ ! -s "$SRUN_UCI_DELTA_DIR/network" ] ||
		fail "有待处理的命令行 UCI 修改，请先处理 srun / network 暂存" CONFIG_CONFLICT
	srun_private_begin "$TX" srun "$SRUN_UCI_FILE" || fail "无法准备独立的 srun 配置" CONFIG_CONFLICT
	SRUN_FORM_STAGE=$TX
	srun_cfg_load
	[ "$SRUN_CFG_MODE" != legacy ] || fail "请先确认迁移旧配置，未保存表单" LEGACY_PENDING
	[ -n "$SRUN_FORM_WAN_IFACE" ] && [ -n "$SRUN_FORM_IDENTITY" ] &&
		srun_is_num "$SRUN_FORM_WAIT_SECONDS" || fail "缺少接口、身份或等待时间无效" CONFIG_INVALID
	for _flag in "$SRUN_FORM_ENABLED" "$SRUN_FORM_AUTODIAL" "$SRUN_FORM_REQUIRE_TIME" "$SRUN_FORM_REBIND_WHITELIST"; do
		case "$_flag" in 0|1) : ;; *) fail "缺少开关值或开关非法" CONFIG_INVALID ;; esac
	done
	form_set main.enabled ${SRUN_FORM_ENABLED+"$SRUN_FORM_ENABLED"}
	form_set main.account ${SRUN_FORM_ACCOUNT+"$SRUN_FORM_ACCOUNT"}
	form_set main.identity ${SRUN_FORM_IDENTITY+"$SRUN_FORM_IDENTITY"}
	form_set main.realm_override ${SRUN_FORM_REALM_OVERRIDE+"$SRUN_FORM_REALM_OVERRIDE"}
	form_set main.autodial ${SRUN_FORM_AUTODIAL+"$SRUN_FORM_AUTODIAL"}
	form_set main.wait_seconds ${SRUN_FORM_WAIT_SECONDS+"$SRUN_FORM_WAIT_SECONDS"}
	form_set main.require_time ${SRUN_FORM_REQUIRE_TIME+"$SRUN_FORM_REQUIRE_TIME"}
	form_set main.wan_iface ${SRUN_FORM_WAN_IFACE+"$SRUN_FORM_WAN_IFACE"}
	form_set compat.rebind_whitelist ${SRUN_FORM_REBIND_WHITELIST+"$SRUN_FORM_REBIND_WHITELIST"}
fi
# 读取并核对刚刚准备好的配置，尚未提交。

srun_cfg_load
if [ "$FORM" = 1 ]; then
	[ "$SRUN_CFG_WAN_IFACE" = "$SRUN_FORM_WAN_IFACE" ] && [ "$SRUN_CFG_ACCOUNT" = "$SRUN_FORM_ACCOUNT" ] &&
		[ "$SRUN_CFG_ENABLED" = "$SRUN_FORM_ENABLED" ] || fail "表单与待应用配置不一致" VERIFY_FAILED
fi
srun_wrapper_state

# ---------------------------------------------------------------- legacy 只报告
if [ "$SRUN_CFG_MODE" = legacy ]; then
	# 只在旧备份有效且当前入口可确认就是这份原版时恢复。升级差异留给人工核对。
	if [ "$SRUN_CFG_ENABLED" = 1 ] && [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
		_lsrc=$SRUN_WRAPPER_SRC_MAIN
		srun_pppd_probe "$SRUN_PPPD_REAL" || fail "旧配置缺少有效原版备份，已保留当前拨号程序" PPPD_BACKUP_INVALID
		if [ -e "$SRUN_PPPD" ]; then
			srun_pppd_probe "$SRUN_PPPD" && cmp -s "$SRUN_PPPD" "$SRUN_PPPD_REAL" ||
				fail "当前拨号程序与旧备份不一致，未覆盖" PPPD_UNKNOWN
		fi
		[ -f "$_lsrc" ] && grep -qF "$SRUN_WRAPPER_MARKER" "$_lsrc" &&
			! grep -qF 'srun_codec_build_name' "$_lsrc" || fail "找不到可靠的旧 wrapper 源" DEPENDENCY_MISSING
		srun_atomic_copy "$_lsrc" "$SRUN_PPPD" 755 || fail "恢复旧 wrapper 失败" SYSTEM_ERROR
		add_change "$SRUN_PPPD（恢复旧模型 wrapper）"
	fi
	_msg="检测到未迁移的旧配置：保持旧 token/offset 不变；旧 wrapper 在位时继续旧路径，本次不切换新模型"
	srun_log "apply: $_msg"
	srun_result 1 "$_msg" "$CHANGED" "$WARNS" "" LEGACY_PENDING success
	exit 0
fi

# ---------------------------------------------------------------- 参数校验
if ! srun_cfg_validate; then
	fail "$SRUN_CFG_VALID_MSG" "$SRUN_CFG_VALID_CODE"
fi

# 只有 config.js 通过 env 显式传来的新密码才更新 network。<iface>.password。
WANT_PASSWORD=0
if [ "$COMMIT" = 1 ] && [ -n "$_new_password" ]; then
	WANT_PASSWORD=1
	srun_private_begin "$TX" network "$SRUN_NETWORK_UCI_FILE" || fail "无法准备独立的 network 配置" CONFIG_CONFLICT
	if ! srun_iface_check "$SRUN_CFG_WAN_IFACE"; then
		fail "$SRUN_IFACE_CHECK_MSG" "$SRUN_IFACE_CHECK_CODE"
	fi
	[ "$(srun_private_uci "$TX" get "network.$SRUN_CFG_WAN_IFACE.proto")" = pppoe ] ||
		fail "目标接口配置已变化，请刷新重试" CONFIG_CONFLICT
fi

ACTIVE=0
[ "$SRUN_CFG_ACTIVE" = 1 ] && ACTIVE=1

# ---------------------------------------------------------------- wrapper 预检
# 任何写 pppd 的路径都必须先在只读阶段确认来源；无法确认就中止，不改文件。
_WRAPPER_SRC=""
NEED_WRAPPER=0
BACKUP_ACTION=keep
if [ "$ACTIVE" = 1 ]; then
	for _cand in "$SRUN_WRAPPER_SRC_PKG" "$SRUN_WRAPPER_SRC_MAIN"; do
		if [ -f "$_cand" ] && grep -qF 'srun_codec_build_name' "$_cand" 2>/dev/null; then
			_WRAPPER_SRC=$_cand
			break
		fi
	done
	[ -n "$_WRAPPER_SRC" ] || fail "找不到新版 wrapper 源（$SRUN_WRAPPER_SRC_PKG / $SRUN_WRAPPER_SRC_MAIN）" DEPENDENCY_MISSING
	[ -f "$SRUN_CODEC" ] || fail "找不到共享 codec：$SRUN_CODEC" DEPENDENCY_MISSING

	srun_wrapper_state
	if [ "$HEAL" = 1 ] || [ "$SRUN_WRAPPER_INSTALLED" != 1 ] || ! cmp -s "$_WRAPPER_SRC" "$SRUN_PPPD" 2>/dev/null; then
		NEED_WRAPPER=1
	fi

	case "$SRUN_WRAPPER_HOW" in
		marker|legacy-marker|identical)
			# 当前是项目 wrapper；不能把它或坏文件备份为 pppd.real。
			if ! srun_pppd_probe "$SRUN_PPPD_REAL"; then
				fail "原版 pppd 备份不可用（$SRUN_PPPD_REAL）：$SRUN_PPPD_PROBE_MSG。为保护网络未修改 pppd；请先人工检查/重装 ppp 包" PPPD_BACKUP_INVALID
			fi
			;;
		*)
			if [ -e "$SRUN_PPPD" ] && srun_pppd_probe "$SRUN_PPPD"; then
				# 当前为可用原版 pppd（常见于系统升级后）。若旧备份也有有效原版，
				# 系统升级造成的内容不一致：先归档旧备份，再用当前原版更新 pppd.real。
				if [ -e "$SRUN_PPPD_REAL" ]; then
					if ! srun_pppd_probe "$SRUN_PPPD_REAL"; then
						fail "历史 pppd 备份异常（$SRUN_PPPD_REAL）：$SRUN_PPPD_PROBE_MSG。保持 /usr/sbin/pppd 原样，请人工检查旧备份" PPPD_BACKUP_INVALID
					fi
					if ! cmp -s "$SRUN_PPPD" "$SRUN_PPPD_REAL" 2>/dev/null; then
						BACKUP_ACTION=refresh
					fi
				else
					BACKUP_ACTION=create
				fi
			elif [ ! -e "$SRUN_PPPD" ]; then
				if ! srun_pppd_probe "$SRUN_PPPD_REAL"; then
					fail "缺少 $SRUN_PPPD，且备份 $SRUN_PPPD_REAL 不可用：$SRUN_PPPD_PROBE_MSG；请人工检查 ppp 包" PPPD_BACKUP_INVALID
				fi
			else
				srun_pppd_probe "$SRUN_PPPD" >/dev/null 2>&1
				fail "无法可靠判断 $SRUN_PPPD 是否是原版 pppd：$SRUN_PPPD_PROBE_MSG。保持现状，请人工检查 ppp 包后再执行自愈" PPPD_UNKNOWN
			fi
			;;
	esac
elif [ "$HEAL" = 1 ]; then
	# 停用/未配置时一键自愈是安全的 no-op：不安装 wrapper，原 pppd 保持原样。
	add_warn2 "当前未启用或账号未配置：未安装/修改 pppd；配置完整并启用后再保存或自愈"
fi

# ---------------------------------------------------------------- 建事务目录与快照
if [ "$SRUN_CFG_MODE" = account ]; then
	mkdir -p "$SRUN_ETC/srun" 2>/dev/null || fail "无法创建运行目录" SYSTEM_ERROR
fi
STAGE_ACTIONS="$TX/actions"
STAGE_TEMPS="$TX/temps"
: > "$STAGE_ACTIONS" || fail "无法写临时动作列表" SYSTEM_ERROR
: > "$STAGE_TEMPS" || fail "无法写临时文件列表" SYSTEM_ERROR
if ! tx_snapshot; then
	fail "无法创建配置快照，未做任何修改" SYSTEM_ERROR
fi
TX_ARMED=1

# ---------------------------------------------------------------- 组织待切换文件
# 若目标为停用/未配置，先移除 enabled 标记，再清理账号快照。
if [ "$ACTIVE" != 1 ]; then
	stage_remove "$SRUN_ENABLED_FILE" "$SRUN_ENABLED_FILE（删除：未生效）" || fail "安排删除 enabled 失败" SYSTEM_ERROR
fi

if [ "$SRUN_CFG_MODE" = account ]; then
	stage_text "$SRUN_ACCOUNT_FILE" 600 "$SRUN_CFG_ACCOUNT" "$SRUN_ACCOUNT_FILE" || fail "写入 $SRUN_ACCOUNT_FILE 失败" SYSTEM_ERROR
	stage_text "$SRUN_IDENTITY_FILE" 600 "$SRUN_CFG_IDENTITY" "$SRUN_IDENTITY_FILE" || fail "写入 $SRUN_IDENTITY_FILE 失败" SYSTEM_ERROR
	if [ ! -e "$SRUN_ACCOUNT_MODE_MARKER" ]; then
		stage_text "$SRUN_ACCOUNT_MODE_MARKER" 600 "" "$SRUN_ACCOUNT_MODE_MARKER（账号模型标记）" || fail "写入账号模型标记失败" SYSTEM_ERROR
	fi
else
	stage_remove "$SRUN_ACCOUNT_FILE" "$SRUN_ACCOUNT_FILE（删除：未配置 account）" || fail "清理账号快照失败" SYSTEM_ERROR
	stage_remove "$SRUN_IDENTITY_FILE" "$SRUN_IDENTITY_FILE（删除：未配置 account）" || fail "清理身份快照失败" SYSTEM_ERROR
fi
stage_text "$SRUN_REALM_FILE" 600 "$SRUN_CFG_REALM" "$SRUN_REALM_FILE" || fail "写入 $SRUN_REALM_FILE 失败" SYSTEM_ERROR
stage_text "$SRUN_WAN_IFACE_FILE" 600 "$SRUN_CFG_WAN_IFACE" "$SRUN_WAN_IFACE_FILE" || fail "写入 WAN 接口快照失败" SYSTEM_ERROR
stage_text "$SRUN_LOG_FILE_RUNTIME" 600 "$SRUN_CFG_LOG_FILE" "$SRUN_LOG_FILE_RUNTIME" || fail "写入日志路径快照失败" SYSTEM_ERROR

if [ "$SRUN_CFG_AUTODIAL" = 1 ]; then
	stage_remove "$SRUN_MANUAL_FILE" "$SRUN_MANUAL_FILE（删除：自动拨号）" || fail "更新手动标记失败" SYSTEM_ERROR
else
	if [ ! -f "$SRUN_MANUAL_FILE" ]; then
		stage_text "$SRUN_MANUAL_FILE" 644 "" "$SRUN_MANUAL_FILE（创建：手动模式）" || fail "写入手动模式标记失败" SYSTEM_ERROR
	fi
fi

if [ "$ACTIVE" = 1 ]; then
	if [ "$NEED_WRAPPER" = 1 ]; then
		# 先备份/更新原版，再安装 wrapper；旧备份先归档。
		if [ "$BACKUP_ACTION" = refresh ]; then
			stage_copy "$SRUN_PPPD_REAL" "$SRUN_PPPD_REAL.prev" 755 "$SRUN_PPPD_REAL.prev（归档旧备份）" || fail "归档旧 pppd 备份失败" SYSTEM_ERROR
			stage_copy "$SRUN_PPPD" "$SRUN_PPPD_REAL" 755 "$SRUN_PPPD_REAL（系统升级后备份新版原版）" || fail "备份新版原版 pppd 失败" SYSTEM_ERROR
			add_warn2 "检测到 $SRUN_PPPD 与旧备份不同：已将旧备份归档为 $SRUN_PPPD_REAL.prev，并备份当前原版 pppd"
		elif [ "$BACKUP_ACTION" = create ]; then
			stage_copy "$SRUN_PPPD" "$SRUN_PPPD_REAL" 755 "$SRUN_PPPD_REAL（备份原版 pppd）" || fail "备份原版 pppd 失败" SYSTEM_ERROR
		fi
		stage_copy "$_WRAPPER_SRC" "$SRUN_PPPD" 755 "$SRUN_PPPD（wrapper）" || fail "安装 wrapper 到 $SRUN_PPPD 失败" SYSTEM_ERROR
	fi
	# 持久副本：固件升级 /usr 被重置后，init/heal 仍能恢复 wrapper。
	if [ "$HEAL" = 1 ] || ! cmp -s "$_WRAPPER_SRC" "$SRUN_WRAPPER_SRC_MAIN" 2>/dev/null; then
		stage_copy "$_WRAPPER_SRC" "$SRUN_WRAPPER_SRC_MAIN" 755 "$SRUN_WRAPPER_SRC_MAIN" || fail "写入 $SRUN_WRAPPER_SRC_MAIN 失败" SYSTEM_ERROR
	fi
	if [ "$HEAL" = 1 ] || ! cmp -s "$SRUN_CODEC" "$SRUN_CODEC_PERSIST" 2>/dev/null; then
		stage_copy "$SRUN_CODEC" "$SRUN_CODEC_PERSIST" 755 "$SRUN_CODEC_PERSIST" || fail "写入 $SRUN_CODEC_PERSIST 失败" SYSTEM_ERROR
	fi
	# 只有本次由未生效变成生效时才会创建 enabled；已生效时不重写。
	if [ ! -f "$SRUN_ENABLED_FILE" ]; then
		stage_text "$SRUN_ENABLED_FILE" 600 "" "$SRUN_ENABLED_FILE（创建：启用）" || fail "创建 $SRUN_ENABLED_FILE 失败" SYSTEM_ERROR
	fi
fi

# ---------------------------------------------------------------- UCI 提交
# 先提交 srun；如果提交失败，不进入运行期切换。
if [ "$COMMIT" = 1 ]; then
	if [ "$FORM" = 1 ] && [ -s "$SRUN_UCI_DELTA_DIR/srun" ]; then
		fail "检测到新的 srun 暂存，取消保存" CONFIG_CONFLICT
	fi
	if [ "$FORM" = 1 ]; then
		publish_config srun "$SRUN_UCI_FILE"
	else
		uci commit srun >/dev/null 2>&1 || fail "uci commit srun 失败" UCI_COMMIT_FAILED
	fi
	add_change "已提交 /etc/config/srun"
	if [ "$WANT_PASSWORD" = 1 ]; then
		[ ! -s "$SRUN_UCI_DELTA_DIR/network" ] || fail "已有 network 暂存，未改动" CONFIG_CONFLICT
		# 用标准输入提交带引号的单个 UCI 值，密码不进入外部命令参数。
		_key="network.$SRUN_CFG_WAN_IFACE.password"
		case "$_new_password" in *'
'*) fail "密码不能包含换行" CONFIG_INVALID ;; esac
		_escaped=$(printf '%s' "$_new_password" | sed "s/'/'\\\\''/g")
		printf "set %s='%s'\\n" "txn$$_$_key" "$_escaped" | uci -c "$TX/conf" -t "$TX/delta" -q batch >/dev/null 2>&1 &&
			[ "$(srun_private_uci "$TX" get "$_key" 2>/dev/null)" = "$_new_password" ] ||
			fail "暂存目标接口密码失败" UCI_COMMIT_FAILED
		publish_config network "$SRUN_NETWORK_UCI_FILE"
		[ "$(srun_private_uci "$TX" get "$_key" 2>/dev/null)" = "$_new_password" ] || fail "密码保存结果不一致" VERIFY_FAILED
		add_change "已提交 $_key（已脱敏）"
	fi
fi

# ---------------------------------------------------------------- 切换运行期文件
if ! apply_stages; then
	fail "切换运行期文件失败" SYSTEM_ERROR
fi

# ---------------------------------------------------------------- 最终一致性检查
srun_cfg_load
srun_wrapper_state
_reasons=$(srun_apply_reasons)
if [ -n "$_reasons" ]; then
	fail "应用后配置校验失败：$(printf '%s' "$_reasons" | head -n 1)" VERIFY_FAILED
fi
if [ "$SRUN_CFG_ACTIVE" = 1 ]; then
	if [ "$SRUN_WRAPPER_INSTALLED" != 1 ] || [ "$SRUN_WRAPPER_HOW" = legacy-marker ]; then
		fail "应用后 wrapper 校验失败（$SRUN_WRAPPER_HOW）" VERIFY_FAILED
	fi
	if ! srun_pppd_probe "$SRUN_PPPD_REAL" >/dev/null 2>&1; then
		fail "应用后原版 pppd 备份校验失败：$SRUN_PPPD_PROBE_MSG" VERIFY_FAILED
	fi
fi

# 认证事务到此完成。DNS 是可选操作，失败时保留已验证的认证配置。
TX_ARMED=0
_dns_want=0
if [ "$ACTIVE" = 1 ] && [ "$SRUN_CFG_REBIND_WHITELIST" = 1 ]; then
	if srun_rebind_candidate "$SRUN_CFG_REALM" >/dev/null; then
		_dns_want=1
	else
		add_warn2 "当前 realm 不属于允许自动维护的校园域 nchu.edu.cn"
	fi
fi
srun_sync_dns "$_dns_want"
[ -z "$SRUN_DNS_CHANGE" ] || add_change "$SRUN_DNS_CHANGE"
[ -z "$SRUN_DNS_WARNING" ] || add_warn2 "$SRUN_DNS_WARNING"

# ---------------------------------------------------------------- 输出
if [ "$HEAL" = 1 ] && [ "$ACTIVE" = 1 ]; then
	_msg="wrapper/codec 已修复（$SRUN_PPPD）"
elif [ -n "$CHANGED" ]; then
	_msg="运行期文件已更新（$(printf '%s' "$CHANGED" | tr ',' '\n' | grep -c .) 项）"
else
	_msg="配置没有变化：运行期文件已是最新"
fi
if [ "$ACTIVE" = 1 ]; then
	_msg="$_msg；需要重新拨号后新参数才生效"
elif [ "$SRUN_CFG_ENABLED" = 1 ]; then
	_msg="$_msg；账号未配置或无效，尚未接管 pppd（原网络不受影响）"
else
	_msg="$_msg；srun 已停用，pppd 保持原有拨号行为"
fi

srun_log "apply: $_msg"
srun_result 1 "$_msg" "$CHANGED" "$WARNS" "\"active\":$(srun_json_bool "$ACTIVE")" OK success
exit 0
