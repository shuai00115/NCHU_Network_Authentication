#!/bin/sh
# =============================================================================
# apply.sh -- 把 /etc/config/srun 下发到运行期文件（UCI -> /etc/srun.*）
#
#   apply.sh            # 校验 + 下发 + 按需修复 wrapper
#   apply.sh --commit   # 先 uci commit srun，再下发（LuCI 保存时用这个）
#   apply.sh --heal     # 强制重装 pppd wrapper（「一键自愈」按钮）
#
# 重要：**不重拨、不重启服务**。
#   保存配置不应该踢掉正在线的会话；需要重拨时由 UI 明确问用户。
#   运行期文件在下次拨号时就被 wrapper 读取，所以不做任何网络动作。
#
# 输出：{"ok":bool,"message":str,"changed":[str],"warnings":[str]}
# 退出码：0 成功；1 校验/写入失败（此时不会留下半套配置）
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

# 前端保存时只把值写进 rpcd 的 uci 暂存区（uci set），
# commit 放到这里做：不依赖浏览器端的 uci apply（该 RPC 在部分固件上会回
# ubus code 5 / NO_DATA），而且 commit 与「读配置 -> 下发」在同一个进程、
# 同一个时刻完成，不会出现「读到的还是旧值」。
if [ "$COMMIT" = 1 ]; then
	_cout=$(uci commit srun 2>&1)
	_crc=$?
	if [ "$_crc" != 0 ]; then
		printf '{"ok":false,"message":%s,"changed":[],"warnings":[]}\n' \
			"$(srun_json_str "uci commit srun 失败（exit $_crc）：$_cout")"
		exit 1
	fi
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

if [ "$COMMIT" = 1 ]; then
	add_change "已提交 /etc/config/srun"
fi

# ============================ 1. 校验（失败则一个文件都不写）=================
case "$SRUN_CFG_REALM" in
	'') fail "realm 为空" ;;
	*[!a-zA-Z0-9.-]*) fail "realm 含非法字符：$SRUN_CFG_REALM" ;;
esac

_off=$(srun_strip_zero "$SRUN_CFG_OFFSET_RAW")
srun_is_num "$_off" || fail "counter_offset 必须是十进制整数（当前：$SRUN_CFG_OFFSET_RAW）"
[ "$_off" -le 961176 ] 2>/dev/null || fail "counter_offset 过大（$_off）：counter 会超过 5 位十六进制"

if [ -f "$SRUN_CFG_TOKEN_FILE" ]; then
	if ! srun_token_check; then
		fail "token 文件不合法：$SRUN_TOKEN_REASON"
	fi
else
	add_warn2 "token 文件不存在（$SRUN_CFG_TOKEN_FILE）：在「配置」页填好之前拨号会失败"
fi

if [ "$SRUN_CFG_VERIFY_NAME_LENGTH" = 1 ]; then
	_len=$(srun_name_len)
	[ "$_len" = "$SRUN_NAME_EXPECTED_LEN" ] ||
		fail "当前 realm 使 CHAP Name 变成 $_len 字节（要求 $SRUN_NAME_EXPECTED_LEN）：realm 可能写错了"
fi

# ============================ 2. 下发运行期文件 =============================
# sync_file <path> <content> <mode> <label>
sync_file() {
	local _p _c _m _l _cur _tmp
	_p=$1
	_c=$2
	_m=$3
	_l=$4
	if [ -f "$_p" ]; then
		_cur=$(srun_trim "$(cat "$_p" 2>/dev/null)")
		if [ "$_cur" = "$_c" ]; then
			[ "$(srun_file_mode "$_p")" = "$_m" ] || chmod "$_m" "$_p" 2>/dev/null
			return 0
		fi
	fi
	_tmp="$_p.tmp.$$"
	printf '%s\n' "$_c" > "$_tmp" 2>/dev/null || {
		rm -f "$_tmp"
		return 1
	}
	chmod "$_m" "$_tmp" 2>/dev/null
	mv -f "$_tmp" "$_p" 2>/dev/null || {
		rm -f "$_tmp"
		return 1
	}
	add_change "$_l"
	return 0
}

sync_file "$SRUN_REALM_FILE" "$SRUN_CFG_REALM" 600 "$SRUN_REALM_FILE" || fail "写入 $SRUN_REALM_FILE 失败"
sync_file "$SRUN_OFFSET_FILE" "$_off" 600 "$SRUN_OFFSET_FILE" || fail "写入 $SRUN_OFFSET_FILE 失败"

# 前导零会被 ash 按八进制解析：顺手把 UCI 里的也规范化，避免 apply.needed 永远为真
if [ "$_off" != "$SRUN_CFG_OFFSET_RAW" ] && srun_have uci; then
	uci set "srun.main.counter_offset=$_off" 2>/dev/null &&
		uci commit srun 2>/dev/null &&
		add_change "UCI counter_offset：$SRUN_CFG_OFFSET_RAW -> $_off"
fi

if [ "$SRUN_CFG_ENABLED" = 1 ]; then
	if [ ! -f "$SRUN_ENABLED_FILE" ]; then
		: > "$SRUN_ENABLED_FILE" && chmod 600 "$SRUN_ENABLED_FILE" &&
			add_change "$SRUN_ENABLED_FILE（创建：启用）"
	fi
elif [ -f "$SRUN_ENABLED_FILE" ]; then
	rm -f "$SRUN_ENABLED_FILE" && add_change "$SRUN_ENABLED_FILE（删除：停用）"
fi

if [ "$SRUN_CFG_AUTODIAL" = 1 ]; then
	if [ -f "$SRUN_MANUAL_FILE" ]; then
		rm -f "$SRUN_MANUAL_FILE" && add_change "$SRUN_MANUAL_FILE（删除：自动拨号）"
	fi
elif [ ! -f "$SRUN_MANUAL_FILE" ]; then
	: > "$SRUN_MANUAL_FILE" && chmod 644 "$SRUN_MANUAL_FILE" &&
		add_change "$SRUN_MANUAL_FILE（创建：手动模式）"
fi

if [ -f "$SRUN_CFG_TOKEN_FILE" ]; then
	if [ "$(srun_file_mode "$SRUN_CFG_TOKEN_FILE")" != 600 ]; then
		chmod 600 "$SRUN_CFG_TOKEN_FILE" && add_change "$SRUN_CFG_TOKEN_FILE（chmod 600）"
	fi
	if [ "$SRUN_CFG_TOKEN_FILE" != "$SRUN_DEF_TOKEN_FILE" ]; then
		add_warn2 "token_file 不是 $SRUN_DEF_TOKEN_FILE：当前 wrapper 只读默认路径，这个设置不会生效"
	fi
fi

# ============================ 3. wrapper 修复 / 一键自愈 ====================
srun_wrapper_state
if [ "$HEAL" = 1 ] || { [ "$SRUN_CFG_ENABLED" = 1 ] && [ "$SRUN_WRAPPER_INSTALLED" != 1 ]; }; then
	_src=$(srun_wrapper_src) ||
		fail "找不到 wrapper 源文件（$SRUN_WRAPPER_SRC_MAIN 或 $SRUN_WRAPPER_SRC_PKG）"

	if [ ! -e "$SRUN_PPPD_REAL" ]; then
		if [ -f "$SRUN_PPPD" ] && ! grep -qF "$SRUN_WRAPPER_MARKER" "$SRUN_PPPD" 2>/dev/null; then
			cp -p "$SRUN_PPPD" "$SRUN_PPPD_REAL" 2>/dev/null &&
				add_change "$SRUN_PPPD_REAL（备份原版 pppd）"
		else
			fail "缺少 $SRUN_PPPD_REAL，且 $SRUN_PPPD 不是原版 pppd（ppp 包是否正常？）"
		fi
	fi

	cp "$_src" "$SRUN_PPPD" 2>/dev/null && chmod 755 "$SRUN_PPPD" 2>/dev/null ||
		fail "安装 wrapper 到 $SRUN_PPPD 失败"
	add_change "$SRUN_PPPD（wrapper）"

	# 让 /etc/init.d/srun 的开机自愈也有最新源文件
	if [ -d "${SRUN_WRAPPER_SRC_MAIN%/*}" ] && [ "$_src" != "$SRUN_WRAPPER_SRC_MAIN" ]; then
		cmp -s "$_src" "$SRUN_WRAPPER_SRC_MAIN" 2>/dev/null ||
			{ cp "$_src" "$SRUN_WRAPPER_SRC_MAIN" && chmod 755 "$SRUN_WRAPPER_SRC_MAIN" &&
				add_change "$SRUN_WRAPPER_SRC_MAIN"; }
	fi
elif [ "$SRUN_WRAPPER_HOW" = "overwritten" ]; then
	add_warn2 "$SRUN_PPPD 被其它程序覆盖（既不是 wrapper 也不是原版 pppd）：点「一键自愈」修复"
fi

# ============================ 4. 输出 =======================================
if [ "$HEAL" = 1 ]; then
	_msg="wrapper 已修复（$SRUN_PPPD）"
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
