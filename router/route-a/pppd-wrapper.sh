#!/bin/sh
# Route A: pppd wrapper for Srun S4.
# Installed as /usr/sbin/pppd; the real binary is /usr/sbin/pppd.real.
#
# v0.2.1 接口隔离：OpenWrt 21.02.7 的 ppp.sh（ppp_generic_setup）调用 pppd 时带
#   ipparam <network 接口名>
# 本 wrapper 只对 ipparam 与 /etc/srun.wan-iface 完全相同的 PPPoE 调用生效。
# 其它 PPPoE / PPP / VPN 连接（没有匹配的 ipparam）一律原样 exec pppd.real。
# 如果 ipparam 缺失、接口快照缺失/非法，也按“不匹配”处理（安全透传）。
#
# 账号编码只调用 /usr/libexec/srun/codec.sh。此处不再读取旧 token/offset 文件，
# 也不保留旧 %05x 或 43 字节分支；未迁移的旧现场继续使用已经安装的旧 wrapper。

PATH=/usr/sbin:/usr/bin:/sbin:/bin
REAL=${SRUN_PPPD_REAL:-/usr/sbin/pppd.real}
ENABLED_FILE=${SRUN_ENABLED_FILE:-/etc/srun.enabled}
IFACE_FILE=${SRUN_WAN_IFACE_FILE:-/etc/srun.wan-iface}

if [ ! -x "$REAL" ]; then
    echo "srun wrapper: $REAL not found" >&2
    exit 1
fi

# ------------------------------------------------ 只识别 ipparam 精确匹配的目标
PPPOE=0
TARGET_IFACE=""
_prev=""
for _arg in "$@"; do
    case "$_arg" in
        *rp-pppoe.so*) PPPOE=1 ;;
    esac
    if [ "$_prev" = "ipparam" ]; then
        TARGET_IFACE=$_arg
    fi
    case "$_arg" in
        ipparam=*) TARGET_IFACE=${_arg#ipparam=} ;;
    esac
    _prev=$_arg
done

if [ "$PPPOE" -ne 1 ] || [ -z "$TARGET_IFACE" ]; then
    exec "$REAL" "$@"
fi

# 与 apply/lib 中 srun_iface_name_ok 同样的窄字符集；这里不 source lib.sh，
# 也不让一个非法快照把参数拆成多个单词。
case "$TARGET_IFACE" in
    [A-Za-z0-9]*) : ;;
    *) exec "$REAL" "$@" ;;
esac
case "$TARGET_IFACE" in
    *[!A-Za-z0-9_.-]*) exec "$REAL" "$@" ;;
esac
if [ ! -r "$IFACE_FILE" ]; then
    exec "$REAL" "$@"
fi
CONFIG_IFACE=$(cat "$IFACE_FILE" 2>/dev/null | tr -d '\r\n')
[ -n "$CONFIG_IFACE" ] || exec "$REAL" "$@"
[ "$TARGET_IFACE" = "$CONFIG_IFACE" ] || exec "$REAL" "$@"

# 非目标接口在此前已经原样透传。目标接口仅在 enabled 标记存在时接管。
if [ ! -f "$ENABLED_FILE" ]; then
    exec "$REAL" "$@"
fi

SRUN_CODEC=${SRUN_CODEC:-/usr/libexec/srun/codec.sh}
if [ ! -f "$SRUN_CODEC" ] && [ -f /etc/srun/codec.sh ]; then
    SRUN_CODEC=/etc/srun/codec.sh
fi
if [ ! -f "$SRUN_CODEC" ]; then
    echo "srun wrapper: shared codec not found" >&2
    exit 1
fi
. "$SRUN_CODEC" || {
    echo "srun wrapper: failed to load shared codec" >&2
    exit 1
}

ACCOUNT_FILE=${SRUN_ACCOUNT_FILE:-/etc/srun.account}
REALM_FILE=${SRUN_REALM_FILE:-/etc/srun.realm}
IDENTITY_FILE=${SRUN_IDENTITY_FILE:-/etc/srun.identity}
LOG_FILE=${SRUN_PPPD_LOG:-}
if [ -z "$LOG_FILE" ]; then
    LOG_FILE=$(cat "${SRUN_LOG_FILE_RUNTIME:-/etc/srun.log-file}" 2>/dev/null | tr -d '\r\n')
fi
[ -n "$LOG_FILE" ] || LOG_FILE=/tmp/srun-pppd.log

if [ ! -r "$ACCOUNT_FILE" ] || [ ! -r "$REALM_FILE" ] || [ ! -r "$IDENTITY_FILE" ]; then
    echo "srun wrapper: account/identity runtime files missing; confirm migration or apply config" >&2
    exit 1
fi

ACCOUNT=$(cat "$ACCOUNT_FILE" 2>/dev/null)
REALM=$(cat "$REALM_FILE" 2>/dev/null)
IDENTITY=$(cat "$IDENTITY_FILE" 2>/dev/null)
case "$IDENTITY" in
    student|teacher|other) : ;;
    *) echo "srun wrapper: invalid identity runtime file" >&2; exit 1 ;;
esac
if ! srun_codec_account_ok "$ACCOUNT"; then
    echo "srun wrapper: invalid account runtime file" >&2
    exit 1
fi
if ! srun_codec_realm_ok "$REALM"; then
    echo "srun wrapper: invalid realm runtime file" >&2
    exit 1
fi

# 同一份采样同时供 Name、日志和闸门使用；此处只调用一次 date。
srun_codec_time_sample 2>/dev/null || {
    echo "srun wrapper: cannot sample local time" >&2
    exit 1
}
if ! srun_codec_time_ok; then
    echo "srun wrapper: system time is not plausible" >&2
    exit 1
fi

META=$(srun_codec_describe "$ACCOUNT" "$REALM" "$SRUN_CODEC_NOW_H" "$SRUN_CODEC_NOW_M" "$SRUN_CODEC_NOW_S" 2>/dev/null) || {
    echo "srun wrapper: invalid account/identity configuration" >&2
    exit 1
}
# 六列：byte_sum counter counter_len encoded_len name_len expected_len
IFS=' ' read -r _byte_sum _counter _counter_len _encoded_len _name_len _expected_len <<EOF
$META
EOF

NAME=$(srun_codec_build_name "$ACCOUNT" "$REALM" "$SRUN_CODEC_NOW_H" "$SRUN_CODEC_NOW_M" "$SRUN_CODEC_NOW_S" 2>/dev/null) || {
    echo "srun wrapper: failed to build CHAP Name" >&2
    exit 1
}
NAME_LEN=$(printf '%s' "$NAME" | wc -c | tr -d ' ')
if [ "$NAME_LEN" != "$_expected_len" ] || [ "$NAME_LEN" != "$_name_len" ]; then
    echo "srun wrapper: CHAP Name length check failed" >&2
    exit 1
fi

# 宽带密码跟所选 network 接口一致：network.<wan_iface>.password（不再硬编码 wan）。
PASSWORD=$(uci -q get "network.$TARGET_IFACE.password" 2>/dev/null)
if [ -z "$PASSWORD" ]; then
    echo "srun wrapper: network.$TARGET_IFACE.password is empty" >&2
    exit 1
fi

# 日志只写派生元数据；日志文件创建时用 077 的目录 umask（不改 pppd 继承的 umask）。
( umask 077; printf '%s counter=%s name_len=%s counter_len=%s identity=%s realm=%s\n' \
    "$SRUN_CODEC_NOW_TS" "$_counter" "$NAME_LEN" "$_counter_len" "$IDENTITY" "$REALM" >> "$LOG_FILE" ) 2>/dev/null

# network.<iface>.username 必须为空，ppp.sh 才不会自带 user/password。
# wrapper 在末尾追加 user/password；pppd 采用最后出现的选项值。
exec "$REAL" "$@" user "$NAME" password "$PASSWORD"
