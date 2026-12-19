#!/bin/sh
# Manual one-shot PPPoE test for Srun S4 on OpenWrt.
# No credentials are stored in this script.

set -eu

WAN_DEV="${WAN_DEV:-eth0}"
PPPD="${PPPD:-/usr/sbin/pppd}"
PLUGIN="${PLUGIN:-/usr/lib/pppd/2.4.8/rp-pppoe.so}"
SRUN_CODEC="${SRUN_CODEC:-/usr/libexec/srun/codec.sh}"
ACCOUNT_FILE="${ACCOUNT_FILE:-/etc/srun.account}"
REALM_FILE="${REALM_FILE:-/etc/srun.realm}"

if [ ! -x "$PPPD" ]; then
    echo "ERROR: $PPPD not found or not executable" >&2
    exit 1
fi
if [ ! -f "$PLUGIN" ]; then
    echo "ERROR: PPPoE plugin not found: $PLUGIN" >&2
    echo "Adjust PLUGIN=... or check ppp-mod-pppoe." >&2
    exit 1
fi
if [ ! -f "$SRUN_CODEC" ]; then
    echo "ERROR: shared codec not found: $SRUN_CODEC" >&2
    exit 1
fi
. "$SRUN_CODEC" || exit 1
if [ ! -r "$ACCOUNT_FILE" ] || [ ! -r "$REALM_FILE" ]; then
    echo "ERROR: account/realm runtime files missing; run apply.sh first" >&2
    exit 1
fi
ACCOUNT=$(cat "$ACCOUNT_FILE")
REALM=$(cat "$REALM_FILE")

# 只使用共享 codec；时间由 codec 固定按 Asia/Shanghai 单次采样。
srun_codec_time_sample || { echo "ERROR: cannot sample local time" >&2; exit 1; }
if ! srun_codec_time_ok; then
    echo "ERROR: system time is not plausible; wait for NTP first" >&2
    exit 1
fi
meta=$(srun_codec_describe "$ACCOUNT" "$REALM" "$SRUN_CODEC_NOW_H" "$SRUN_CODEC_NOW_M" "$SRUN_CODEC_NOW_S") || {
    echo "ERROR: invalid account/identity configuration" >&2
    exit 1
}
set -- $meta
COUNTER=$2
NAME_LEN=$5
EXPECTED_LEN=$6
if [ "$NAME_LEN" != "$EXPECTED_LEN" ]; then
    echo "ERROR: dynamic CHAP Name length mismatch" >&2
    exit 1
fi
NAME=$(srun_codec_build_name "$ACCOUNT" "$REALM" "$SRUN_CODEC_NOW_H" "$SRUN_CODEC_NOW_M" "$SRUN_CODEC_NOW_S") || exit 1

echo "timezone : $SRUN_CODEC_NOW_TS"
echo "counter  : $COUNTER"
echo "name_len : $NAME_LEN (dynamic expected $EXPECTED_LEN)"
echo "wan_dev  : $WAN_DEV"
echo
echo "This will stop the current WAN and run one foreground pppd attempt."
echo "SSH over LAN only; do not run this over a WAN SSH session."
if command -v stty >/dev/null 2>&1; then
    printf "Password: "
    stty -echo
    read -r PASS
    stty echo
    printf "\n"
else
    printf "Password (visible; stty not found): "
    read -r PASS
    printf "\n"
fi

cleanup() {
    if command -v stty >/dev/null 2>&1; then stty echo 2>/dev/null || true; fi
    ifdown wan6 2>/dev/null || true
    ifdown wan 2>/dev/null || true
    ifup wan 2>/dev/null || true
    ifup wan6 2>/dev/null || true
}
trap cleanup EXIT INT TERM

ifdown wan6 2>/dev/null || true
ifdown wan 2>/dev/null || true
killall pppd 2>/dev/null || true
sleep 1

# ifdown wan 会把 eth0 置为 admin down；pppd 的 raw socket 需要接口 UP。
ip link set "$WAN_DEV" up 2>/dev/null || ifconfig "$WAN_DEV" up 2>/dev/null || true
sleep 2
echo "link flags : $(ip link show "$WAN_DEV" 2>/dev/null | head -n 1)"
if [ -r "/sys/class/net/$WAN_DEV/carrier" ]; then
    echo "carrier    : $(cat "/sys/class/net/$WAN_DEV/carrier")"
fi

"$PPPD" plugin "$PLUGIN" "nic-$WAN_DEV" \
    user "$NAME" password "$PASS" \
    noauth debug nodetach logfd 2 mtu 1492 mru 1492
