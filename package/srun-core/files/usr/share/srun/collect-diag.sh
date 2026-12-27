#!/bin/sh
# collect-diag.sh -- 收集 OpenWrt/Srun 诊断信息，用于排查两个问题：
#   (1) 路由器认证后，LAN 客户端能上外网，但学校主站(www)打不开、部分子站(web)正常
#   (2) 学校认证平台的流量统计一直是 0 byte
#
# 在路由器上以 root 运行：
#   SITE1=www.你的学校域名 SITE2=web.你的学校域名 sh collect-diag.sh
#
# 强烈建议先装 curl（诊断能力差很多）：
#   opkg update && opkg install curl
#
# 输出：/tmp/srun-diag-<时间戳>.txt
# 说明：本脚本不读取 /etc/srun.account 或旧 /etc/srun.token；network 的 password 已打码。
# 直接采集的 logread 仍可能含 CHAP Name，公开前请经 diag.sh --bundle 二次脱敏。
#
# 版本：2026-12-05c
#   修复 set -u 下 "ip: parameter not set"（双引号内引用执行期变量导致提前展开）
#   修复 busybox nslookup 输出 "Address 1: x.x.x.x" 时取不到 IP 的问题
#   修复硬编码 ppp0：OpenWrt 实际接口名是 pppoe-wan，导致流量采样恒为 0

set -u
VERSION=2026-12-05c

SITE1=${SITE1-}
SITE2=${SITE2-}
WAN_IFACE=${WAN_IFACE:-wan}
OUT=${OUT-/tmp/srun-diag-$(date +%Y%m%d-%H%M%S).txt}
LOG_FILE=$(cat /etc/srun.log-file 2>/dev/null | tr -d '\r\n')
[ -n "$LOG_FILE" ] || LOG_FILE=/tmp/srun-pppd.log

# 注意：OpenWrt 把 ppp0 重命名成 pppoe-wan，硬编码 ppp0 会全部取不到。
PPPDEV=$(ifstatus "$WAN_IFACE" 2>/dev/null | sed -n 's/.*"l3_device":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
[ -n "${PPPDEV:-}" ] || PPPDEV=pppoe-wan

have() { command -v "$1" >/dev/null 2>&1; }

sec() {
    printf '\n########## %s ##########\n' "$*" >>"$OUT"
    printf '>>> %s\n' "$*"
}
run() {
    printf '\n$ %s\n' "$*" >>"$OUT"
    "$@" >>"$OUT" 2>&1 || printf '[exit %s]\n' "$?" >>"$OUT"
}
# runs 只接受「外层的 $(...) 已展开完毕」的命令。
# 不要把只在执行期才存在的变量写进双引号里，否则 set -u 会直接退出。
runs() {
    printf '\n$ %s\n' "$1" >>"$OUT"
    sh -c "$1" >>"$OUT" 2>&1 || printf '[exit %s]\n' "$?" >>"$OUT"
}

resolve_ipv4() {
    nslookup "$1" 2>/dev/null \
        | awk '/^Address [0-9]+:/{print $3} /^Address:/{print $2}' \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
        | tail -n1
}

: >"$OUT"
printf 'srun diag started %s (script %s)\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$VERSION" >>"$OUT"
printf 'srun diag script %s\n' "$VERSION"

if [ -z "$SITE1" ]; then
    echo "WARNING: SITE1 未设置，跳过主站探测。"
    echo "用法: SITE1=www.x.edu.cn SITE2=web.x.edu.cn sh collect-diag.sh"
fi

# ---------------------------------------------------------------- 系统与时间
sec "system"
runs "date"
runs "date -u"
runs "cat /etc/openwrt_release 2>/dev/null"
runs "uname -a"
runs "cat /proc/uptime"
runs "uci get system.@system[0].timezone 2>/dev/null; uci get system.@system[0].zonename 2>/dev/null"

sec "tools"
runs 'for t in curl wget nslookup dig ping ping6 traceroute tcpdump; do printf "%-10s %s\n" "$t" "$(command -v "$t" 2>/dev/null || echo MISSING)"; done'

# ------------------------------------------------------------------- WAN 状态
sec "wan state"
runs "ifstatus $WAN_IFACE 2>/dev/null | head -60"
runs "ifstatus ${WAN_IFACE}6 2>/dev/null | head -40"
runs "uci show network | sed \"s/password=.*/password='<redacted>'/\""
run cat "$LOG_FILE"

# ------------------------------------------------------------- 地址、路由、MTU
sec "addresses and routes"
runs "ip addr 2>/dev/null || ifconfig -a"
runs "ip route 2>/dev/null || route -n"
runs "ip -6 addr 2>/dev/null; ip -6 route 2>/dev/null; cat /proc/net/if_inet6 2>/dev/null"
runs "ip link show $PPPDEV 2>/dev/null"
runs "cat /sys/class/net/$PPPDEV/mtu 2>/dev/null"
printf '\n$ ppp device = %s\n' "$PPPDEV" >>"$OUT"

# ------------------------------------------------------------------------ DNS
sec "dns"
runs "cat /etc/resolv.conf"
if [ -n "$SITE1" ]; then
    runs "nslookup $SITE1 2>&1"
    SITE1_IP=$(resolve_ipv4 "$SITE1")
fi
[ -n "$SITE2" ] && runs "nslookup $SITE2 2>&1"
runs "nslookup www.baidu.com 2>&1"

# --------------------------------------------- 站点可达性（从路由器本机发起）
sec "site reachability from router (IPv4)"
probe() {
    if have curl; then
        runs "curl -sS -o /dev/null --max-time 20 -w 'code=%{http_code} remote_ip=%{remote_ip} connect=%{time_connect}s tls=%{time_appconnect}s total=%{time_total}s\n' $1"
    elif have wget; then
        runs "wget -q -O /dev/null -T 20 $1; echo exit=\$?"
    else
        printf '  (no curl/wget)\n' >>"$OUT"
    fi
}

if [ -n "$SITE1" ]; then
    probe "http://$SITE1/"
    probe "https://$SITE1/"
    have curl && runs "curl -sv --max-time 20 -o /dev/null https://$SITE1/ 2>&1 | tail -45"
    printf '\n$ resolved ipv4 for %s: %s\n' "$SITE1" "${SITE1_IP:-<none>}" >>"$OUT"
    if [ -n "${SITE1_IP:-}" ]; then
        runs "curl -sS -o /dev/null --max-time 15 -w 'code=%{http_code}\n' -H 'Host: $SITE1' http://$SITE1_IP/"
    fi
    have traceroute && runs "traceroute -n -w 1 -q 1 -m 8 $SITE1 2>&1"
fi

if [ -n "$SITE2" ]; then
    probe "http://$SITE2/"
    probe "https://$SITE2/"
fi

sec "site reachability baseline"
probe "https://www.baidu.com/"
probe "http://10.1.1.1/"

# -------------------------------------------------------------- MTU / MSS 情况
sec "mtu / mss"
runs "uci show firewall 2>/dev/null | grep -i -E 'mtu'"
runs "iptables-save -t mangle 2>/dev/null"
runs "ip6tables-save -t mangle 2>/dev/null | head -20"
runs "iptables -L FORWARD -n -v 2>/dev/null | head -12"
runs "cat /proc/sys/net/ipv4/tcp_mtu_probing 2>/dev/null"

# ---------------------------------------------------------------- IPv6 是否半通
sec "ipv6"
runs "uci show dhcp 2>/dev/null | grep -E 'lan|ra|dhcpv6|ndp|master' | head -30"
runs "cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null"
runs "ip -6 addr show $PPPDEV 2>/dev/null"
runs "ip -6 route 2>/dev/null | head -20"
have ping6 && runs "ping6 -c 2 -W 2 2400:3200::1 2>&1"
have curl && [ -n "$SITE1" ] && runs "curl -6 -sS -o /dev/null --max-time 15 -w 'code=%{http_code} remote_ip=%{remote_ip} total=%{time_total}s\n' https://$SITE1/ 2>&1"

# ------------------------------------------------- 流量计数器（证明 NAT 确实在走）
sec "traffic counters on ppp0"
runs "grep -E '^ *(.*ppp|br-lan|eth0|wwan0):' /proc/net/dev"
runs "wc -l /proc/net/nf_conntrack 2>/dev/null"
runs "iptables -t nat -L -n -v 2>/dev/null | head -12"

ppp_counter() {
    awk -v d="$PPPDEV:" '$1 == d { sub(/:/, ""); print $2, $10 }' /proc/net/dev 2>/dev/null
}

set -- $(ppp_counter)
rx0=${1-0}; tx0=${2-0}
echo ">>> 5 秒采样中（此刻请让 LAN 客户端访问外网）"
sleep 5
set -- $(ppp_counter)
rx1=${1-0}; tx1=${2-0}
{
    printf '\n%s 5s delta: rx=%s bytes  tx=%s bytes\n' "$PPPDEV" "$((rx1 - rx0))" "$((tx1 - tx0))"
    printf '若这里明显增长，而平台仍是 0，说明流量确实经过 ppp0，问题在平台统计口径。\n'
} >>"$OUT"

# ---------------------------------------------------------------------- 日志
sec "logs"
runs "logread 2>/dev/null | grep -i -E 'pppd|srun|chap|ipcp|ipv6cp' | tail -80"
runs "ls -l /usr/lib/pppd/*/ 2>/dev/null"

# ---------------------------------------------------------------------- 收尾
sec "done"
printf 'file: %s (%s bytes)\n' "$OUT" "$(wc -c <"$OUT" 2>/dev/null)" >>"$OUT"
printf '\nDone: %s\n' "$OUT"
printf '拷出路由器：  scp root@192.168.1.1:%s .\n' "$OUT"
printf '只含 IP/耗时/日志的脱敏版请用 diag.sh --bundle；本脚本原文可能含 CHAP 日志。\n'
