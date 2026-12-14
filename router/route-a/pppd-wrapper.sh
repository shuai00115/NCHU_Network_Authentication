#!/bin/sh
# Route A: pppd wrapper for Srun S4.
# Installed as /usr/sbin/pppd; the real binary is /usr/sbin/pppd.real.

PATH=/usr/sbin:/usr/bin:/sbin:/bin
REAL=/usr/sbin/pppd.real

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

if [ "$PPPOE" -ne 1 ] || [ ! -f /etc/srun.enabled ]; then
    exec "$REAL" "$@"
fi

TOKEN=$(cat /etc/srun.token 2>/dev/null)
if [ -z "$TOKEN" ]; then
    echo "srun wrapper: missing /etc/srun.token" >&2
    exit 1
fi

TOKEN_LEN=$(printf '%s' "$TOKEN" | wc -c | tr -d ' ')
case "$TOKEN" in
    *[!0-9a-f]*|'')
        echo "srun wrapper: token must be lowercase hex" >&2
        exit 1
        ;;
esac
if [ "$TOKEN_LEN" -ne 16 ]; then
    echo "srun wrapper: token length is $TOKEN_LEN, expected 16" >&2
    exit 1
fi

REALM=$(cat /etc/srun.realm 2>/dev/null)
[ -n "$REALM" ] || REALM=stu.nchu.edu.cn

OFFSET=$(cat /etc/srun.offset 2>/dev/null)
[ -n "$OFFSET" ] || OFFSET=411
case "$OFFSET" in
    *[!0-9]*) OFFSET=411 ;;
esac

YEAR=$(date +%Y)
if [ "$YEAR" -lt 2025 ]; then
    echo "srun wrapper: system time is not synced (year=$YEAR)" >&2
    exit 1
fi

H=$(date +%H | sed 's/^0//')
M=$(date +%M | sed 's/^0//')
S=$(date +%S | sed 's/^0//')
[ -n "$H" ] || H=0
[ -n "$M" ] || M=0
[ -n "$S" ] || S=0
SOD=$((H*3600 + M*60 + S))
COUNTER=$(printf '%05x' $((SOD + OFFSET)))
NAME=$(printf '{S4}%s\r\n%s@%s' "$COUNTER" "$TOKEN" "$REALM")
NAME_LEN=$(printf '%s' "$NAME" | wc -c | tr -d ' ')

if [ "$NAME_LEN" -ne 43 ]; then
    echo "srun wrapper: Name length is $NAME_LEN, expected 43" >&2
    exit 1
fi

PASSWORD=$(uci -q get network.wan.password)
if [ -z "$PASSWORD" ]; then
    echo "srun wrapper: network.wan.password is empty" >&2
    exit 1
fi

printf '%s counter=%s name_len=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$COUNTER" "$NAME_LEN" >> /tmp/srun-pppd.log

# network.wan.username must be empty, so ppp.sh does not pass its own user/password.
# The wrapper appends both at the end; pppd uses the last user/password options.
exec "$REAL" "$@" user "$NAME" password "$PASSWORD"
