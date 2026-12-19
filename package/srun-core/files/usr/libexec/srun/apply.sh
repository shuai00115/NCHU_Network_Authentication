#!/bin/sh
# =============================================================================
# apply.sh -- 把 /etc/config/srun 下发到运行期文件（UCI -> /etc/srun.*）
#
#   apply.sh            # 校验 + 下发 + 按需修复 wrapper
#   apply.sh --commit   # 先 uci commit srun，再下发（LuCI 保存时用这个）
#   apply.sh --heal     # 强制重装 pppd wrapper + codec（「一键自愈」按钮）
#
# 重要：**不重拨、不重启服务**，也不改 WAN。
# 未确认迁移的旧模型现场（legacy_pending）会原样保留旧 wrapper / token / offset；
# 本脚本绝不自动切换旧配置。切换只由 migrate.sh --confirm 或用户填好新 account 后触发。
#
# 输出：{"ok":bool,"message":str,"changed":[str],"warnings":[str]}
# 退出码：0 成功；1 校验/写入失败（校验失败时不会留下半套新配置）
# =============================================================================

SRUN_LIB=${SRUN_LIB:-/usr/libexec/srun/lib.sh}
if [ ! -f "$SRUN_LIB" ]; then
	printf '{"ok":false,"message":"missing %s","changed":[],"warnings":[]}\n' "$SRUN_LIB"
	exit 1
fi
. "$SRUN_LIB"

HEAL=0
COMMIT=0
for _arg in "$@"; do
	case "$_arg" in
		--commit) COMMIT=1 ;;
		--heal) HEAL=1 ;;
		-h|--help) printf 'usage: apply.sh [--commit] [--heal]\n'; exit 0 ;;
		*)
			printf '{"ok":false,"message":%s,"changed":[],"warnings":[]}\n' "$(srun_json_str "unknown argument: $_arg")"
			exit 2
			;;
	esac
done

if [ "$COMMIT" = 1 ]; then
	# 配置页的宽带密码写入 network.wan.password；必须与 srun 一起提交。
	for _cfg in srun network; do
		_cout=$(uci commit "$_cfg" 2>&1)
		_crc=$?
		if [ "$_crc" != 0 ]; then
			printf '{"ok":false,"message":%s,"changed":[],"warnings":[]}\n' \
				"$(srun_json_str "uci commit $_cfg 失败（exit $_crc）：$_cout")"
			exit 1
		fi
	done
fi

srun_cfg_load

CHANGED=""
WARNS=""
add_change() { CHANGED="$CHANGED${CHANGED:+,}$(srun_json_str "$1")"; }
add_warn2() { WARNS="$WARNS${WARNS:+,}$(srun_json_str "$1")"; }

fail() {
	srun_err "apply: $1"
	srun_result 0 "$1" "$CHANGED" "$WARNS"
	exit 1
}

if [ "$COMMIT" = 1 ]; then add_change "已提交 /etc/config/srun"; fi

# ============================ 0. 未迁移旧现场：只报告，不切换 ==================
if [ "$SRUN_CFG_MODE" = legacy ]; then
	# 重装/卸载升级时旧包 prerm 可能把 pppd.real 原版放回了 /usr/sbin/pppd。
	# legacy 现场不能装新 wrapper，但应从 /etc/srun 的旧持久副本恢复旧 wrapper。
	srun_wrapper_state
	if [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; then
		_lsrc=$(srun_wrapper_src) || _lsrc=''
		if [ -n "$_lsrc" ] && grep -qF "$SRUN_WRAPPER_MARKER" "$_lsrc" 2>/dev/null && ! grep -qF 'srun_codec_build_name' "$_lsrc" 2>/dev/null; then
			if cp "$_lsrc" "$SRUN_PPPD" 2>/dev/null && chmod 755 "$SRUN_PPPD" 2>/dev/null; then
				add_change "$SRUN_PPPD（恢复旧模型 wrapper）"
				srun_wrapper_state
			fi
		fi
	fi
	_msg="检测到未迁移的旧配置：保持旧 token/offset 不变；旧 wrapper 在位时继续旧路径，本次不切换新模型"
	srun_log "apply: $_msg"
	srun_result 1 "$_msg" "$CHANGED" "$WARNS"
	exit 0
fi

# ============================ 1. 校验（失败则一个文件都不写）=================
if [ -z "$SRUN_CFG_REALM" ] || ! srun_codec_realm_ok "$SRUN_CFG_REALM"; then
	fail "identity 或 realm_override 解析出的 realm 非法"
fi
if [ "$SRUN_CFG_MODE" = account ]; then
	if ! srun_codec_account_ok "$SRUN_CFG_ACCOUNT"; then
		fail "原始账号本地部分为空或含非法字符（不显示内容）"
	fi
	# 用当天最大的秒数+字节和做一次性边界检查，不需要依赖系统当前时间是否正确。
	if ! srun_codec_build_name "$SRUN_CFG_ACCOUNT" "$SRUN_CFG_REALM" 23 59 59 >/dev/null 2>&1; then
		fail "账号/身份组合超出 CHAP Name 可承载边界或无法编码"
	fi
	# 直接填写新 account 时，不能把 /etc/srun/pppd-wrapper.sh 里遗留的旧 wrapper
	# 当成新源再装回去。只有包内新版 source 才允许进入 account 模型。
	if [ ! -f "$SRUN_CODEC" ]; then
		fail "找不到共享 codec：$SRUN_CODEC"
	fi
	if [ ! -f "$SRUN_WRAPPER_SRC_PKG" ] || ! grep -qF 'srun_codec_build_name' "$SRUN_WRAPPER_SRC_PKG" 2>/dev/null; then
		fail "找不到新版 wrapper 源（$SRUN_WRAPPER_SRC_PKG）；旧 wrapper 源不会被当成新模型源安装"
	fi
fi

# ============================ 2. 下发运行期文件 =============================
# sync_file <path> <content> <mode> <label>
sync_file() {
	local _p _c _m _l _cur _tmp
	_p=$1; _c=$2; _m=$3; _l=$4
	if [ -f "$_p" ]; then
		_cur=$(tr -d '\r\n' < "$_p" 2>/dev/null)
		if [ "$_cur" = "$_c" ]; then
			[ "$(srun_file_mode "$_p")" = "$_m" ] || chmod "$_m" "$_p" 2>/dev/null
			return 0
		fi
	fi
	_tmp="$_p.tmp.$$"
	printf '%s\n' "$_c" > "$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }
	chmod "$_m" "$_tmp" 2>/dev/null
	mv -f "$_tmp" "$_p" 2>/dev/null || { rm -f "$_tmp"; return 1; }
	add_change "$_l"
	return 0
}

if [ "$SRUN_CFG_MODE" = account ]; then
	sync_file "$SRUN_ACCOUNT_FILE" "$SRUN_CFG_ACCOUNT" 600 "$SRUN_ACCOUNT_FILE" || fail "写入 $SRUN_ACCOUNT_FILE 失败"
	sync_file "$SRUN_IDENTITY_FILE" "$SRUN_CFG_IDENTITY" 600 "$SRUN_IDENTITY_FILE" || fail "写入 $SRUN_IDENTITY_FILE 失败"
	if [ ! -e "$SRUN_ACCOUNT_MODE_MARKER" ]; then
		mkdir -p "${SRUN_ACCOUNT_MODE_MARKER%/*}" 2>/dev/null
		: > "$SRUN_ACCOUNT_MODE_MARKER" && chmod 600 "$SRUN_ACCOUNT_MODE_MARKER" && add_change "$SRUN_ACCOUNT_MODE_MARKER（账号模型标记）"
	fi
else
	# 新模型未配置账号：清掉可能残留的运行期账号快照，但保留历史迁移标记。
	if [ -e "$SRUN_ACCOUNT_FILE" ]; then rm -f "$SRUN_ACCOUNT_FILE" && add_change "$SRUN_ACCOUNT_FILE（删除：未配置 account）"; fi
	if [ -e "$SRUN_IDENTITY_FILE" ]; then rm -f "$SRUN_IDENTITY_FILE" && add_change "$SRUN_IDENTITY_FILE（删除：未配置 account）"; fi
fi
sync_file "$SRUN_REALM_FILE" "$SRUN_CFG_REALM" 600 "$SRUN_REALM_FILE" || fail "写入 $SRUN_REALM_FILE 失败"

if [ "$SRUN_CFG_ENABLED" = 1 ]; then
	if [ ! -f "$SRUN_ENABLED_FILE" ]; then
		: > "$SRUN_ENABLED_FILE" && chmod 600 "$SRUN_ENABLED_FILE" && add_change "$SRUN_ENABLED_FILE（创建：启用）"
	fi
elif [ -f "$SRUN_ENABLED_FILE" ]; then
	rm -f "$SRUN_ENABLED_FILE" && add_change "$SRUN_ENABLED_FILE（删除：停用）"
fi

if [ "$SRUN_CFG_AUTODIAL" = 1 ]; then
	if [ -f "$SRUN_MANUAL_FILE" ]; then
		rm -f "$SRUN_MANUAL_FILE" && add_change "$SRUN_MANUAL_FILE（删除：自动拨号）"
	fi
elif [ ! -f "$SRUN_MANUAL_FILE" ]; then
	: > "$SRUN_MANUAL_FILE" && chmod 644 "$SRUN_MANUAL_FILE" && add_change "$SRUN_MANUAL_FILE（创建：手动模式）"
fi

# ============================ 3. wrapper / codec 安装与自愈 =================
srun_wrapper_state
if [ -f "$SRUN_WRAPPER_SRC_PKG" ]; then
	_src=$SRUN_WRAPPER_SRC_PKG
else
	_src=$(srun_wrapper_src) || _src=''
fi
_need_wrapper=0
if [ "$HEAL" = 1 ]; then
	_need_wrapper=1
elif [ "$SRUN_CFG_ENABLED" = 1 ]; then
	if [ "$SRUN_WRAPPER_INSTALLED" != 1 ] || [ -z "$_src" ] || ! cmp -s "$_src" "$SRUN_PPPD" 2>/dev/null; then
		_need_wrapper=1
	fi
fi

if [ "$_need_wrapper" = 1 ]; then
	[ -n "$_src" ] || fail "找不到 wrapper 源文件（$SRUN_WRAPPER_SRC_MAIN 或 $SRUN_WRAPPER_SRC_PKG）"
	[ -f "$SRUN_CODEC" ] || fail "找不到共享 codec：$SRUN_CODEC"
	if [ ! -e "$SRUN_PPPD_REAL" ]; then
		if [ -f "$SRUN_PPPD" ] && ! grep -qF "$SRUN_WRAPPER_MARKER" "$SRUN_PPPD" 2>/dev/null; then
			cp -p "$SRUN_PPPD" "$SRUN_PPPD_REAL" 2>/dev/null && add_change "$SRUN_PPPD_REAL（备份原版 pppd）"
		else
			fail "缺少 $SRUN_PPPD_REAL，且 $SRUN_PPPD 不是原版 pppd（ppp 包是否正常？）"
		fi
	fi
	if ! cmp -s "$_src" "$SRUN_PPPD" 2>/dev/null; then
		cp "$_src" "$SRUN_PPPD" 2>/dev/null && chmod 755 "$SRUN_PPPD" 2>/dev/null || fail "安装 wrapper 到 $SRUN_PPPD 失败"
		add_change "$SRUN_PPPD（wrapper）"
	fi
	# /etc 的持久副本：固件升级 /usr 被重置后，init heal 仍能恢复 wrapper。
	if [ -d "${SRUN_WRAPPER_SRC_MAIN%/*}" ] && ! cmp -s "$_src" "$SRUN_WRAPPER_SRC_MAIN" 2>/dev/null; then
		cp "$_src" "$SRUN_WRAPPER_SRC_MAIN" 2>/dev/null && chmod 755 "$SRUN_WRAPPER_SRC_MAIN" && add_change "$SRUN_WRAPPER_SRC_MAIN" || fail "写入 $SRUN_WRAPPER_SRC_MAIN 失败"
	fi
	mkdir -p "${SRUN_CODEC_PERSIST%/*}" 2>/dev/null
	if ! cmp -s "$SRUN_CODEC" "$SRUN_CODEC_PERSIST" 2>/dev/null; then
		cp "$SRUN_CODEC" "$SRUN_CODEC_PERSIST" 2>/dev/null && chmod 755 "$SRUN_CODEC_PERSIST" && add_change "$SRUN_CODEC_PERSIST" || fail "写入 $SRUN_CODEC_PERSIST 失败"
	fi
elif [ "$SRUN_WRAPPER_HOW" = overwritten ]; then
	add_warn2 "$SRUN_PPPD 被其它程序覆盖（既不是 wrapper 也不是原版 pppd）：点「一键自愈」修复"
fi

# ============================ 4. 输出 =======================================
if [ "$HEAL" = 1 ]; then
	_msg="wrapper/codec 已修复（$SRUN_PPPD）"
elif [ -n "$CHANGED" ]; then
	_msg="运行期文件已更新（$(( $(printf '%s' "$CHANGED" | tr ',' '\n' | grep -c .) )) 项）"
else
	_msg="配置没有变化：运行期文件已是最新"
fi
if [ "$SRUN_CFG_ENABLED" = 1 ] && [ "$SRUN_WRAPPER_INSTALLED" = 1 ]; then
	_msg="$_msg；需要重新拨号后新参数才生效"
fi

srun_log "apply: $_msg"
srun_result 1 "$_msg" "$CHANGED" "$WARNS"
exit 0
