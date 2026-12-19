#!/bin/sh
# Route A: pppd wrapper for Srun S4.
# Installed as /usr/sbin/pppd; the real binary is /usr/sbin/pppd.real.
#
# 账号编码只调用 /usr/libexec/srun/codec.sh。此处不再读取旧 token/offset 文件，
# 也不保留旧 %05x 或 43 字节分支；未迁移的旧现场继续使用已经安装的旧 wrapper。

PATH=/usr/sbin:/usr/bin:/sbin:/bin
REAL=${SRUN_PPPD_REAL:-/usr/sbin/pppd.real}
ENABLED_FILE=${SRUN_ENABLED_FILE:-/etc/srun.enabled}

if [ ! -x "$REAL" ]; then
    echo "srun wrapper: $REAL not found" >&2
    exit 1
fi

PPPOE=0
for arg in "$@"; do
    case "$arg" in
        *rp-pppoe.so*) PPPOE=1 ;;
    esac
done

if [ "$PPPOE" -ne 1 ] || [ ! -f "$ENABLED_FILE" ]; then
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
LOG_FILE=${SRUN_PPPD_LOG:-/tmp/srun-pppd.log}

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

PASSWORD=$(uci -q get network.wan.password 2>/dev/null)
if [ -z "$PASSWORD" ]; then
    echo "srun wrapper: network.wan.password is empty" >&2
    exit 1
fi

printf '%s counter=%s name_len=%s counter_len=%s identity=%s realm=%s\n' \
    "$SRUN_CODEC_NOW_TS" "$_counter" "$NAME_LEN" "$_counter_len" "$IDENTITY" "$REALM" >> "$LOG_FILE" 2>/dev/null

# network.wan.username must be empty, so ppp.sh does not pass its own user/password.
# The wrapper appends both at the end; pppd uses the last user/password options.
exec "$REAL" "$@" user "$NAME" password "$PASSWORD"
