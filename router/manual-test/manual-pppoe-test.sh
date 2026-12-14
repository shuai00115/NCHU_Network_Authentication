#!/bin/sh
# Manual one-shot PPPoE test for Srun S4 on OpenWrt.
# No credentials are stored in this script.

set -eu

WAN_DEV="${WAN_DEV:-eth0}"
TOKEN_FILE="${TOKEN_FILE:-/etc/srun.token}"
REALM="${REALM:-stu.nchu.edu.cn}"
PPPD="${PPPD:-/usr/sbin/pppd}"
PLUGIN="${PLUGIN:-/usr/lib/pppd/2.4.8/rp-pppoe.so}"

if [ ! -x "$PPPD" ]; then
    echo "ERROR: $PPPD not found or not executable" >&2
    exit 1
fi
if [ ! -f "$PLUGIN" ]; then
    echo "ERROR: PPPoE plugin not found: $PLUGIN" >&2
    echo "Adjust PLUGIN=... or check ppp-mod-pppoe." >&2
    exit 1
fi
if [ ! -f "$TOKEN_FILE" ]; then
    echo "ERROR: token file not found: $TOKEN_FILE" >&2
    echo "Create it locally, do not paste the token into chat." >&2
    exit 1
fi

TOKEN=$(cat "$TOKEN_FILE")
case "$TOKEN" in
    *[!0-9a-f]*|'')
        echo "ERROR: token must be 16 lowercase hex characters" >&2
        exit 1
        ;;
esac
if [ "${#TOKEN}" -ne 16 ]; then
    echo "ERROR: token length is ${#TOKEN}, expected 16" >&2
    exit 1
fi

# Local time of day. Set timezone to Asia/Shanghai first.
H=$(date +%H); M=$(date +%M); S=$(date +%S)
H=${H#0}; M=${M#0}; S=${S#0}
[ -n "$H" ] || H=0
[ -n "$M" ] || M=0
[ -n "$S" ] || S=0
SOD=$((H*3600 + M*60 + S))
COUNTER=$(printf '%05x' $((SOD + 411)))
NAME=$(printf '{S4}%s\r\n%s@%s' "$COUNTER" "$TOKEN" "$REALM")
NAME_LEN=${#NAME}

echo "timezone : $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "counter  : $COUNTER"
echo "name_len : $NAME_LEN (must be 43)"
echo "wan_dev  : $WAN_DEV"
echo
if [ "$NAME_LEN" -ne 43 ]; then
    echo "ERROR: unexpected Name length; check token/realm." >&2
    exit 1
fi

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
