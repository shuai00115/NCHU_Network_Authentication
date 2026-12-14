#!/bin/sh
# v6relay-apply.sh -- 为「只有 AAAA、没有 A」的校内站点建立 IPv4 -> IPv6 中继
#
# 原理：
#   每个域名分配一个专用 LAN IP（192.168.1.200 ~ 249），
#   在 80/443 上各起一个 socat，转发到该域名解析出的 IPv6 地址；
#   再用 dnsmasq 的 address= 把这个域名指向专用 IP。
#   客户端全程走 IPv4，与客户端是否支持 IPv6 完全无关。
#
# 用法：
#   v6relay-apply.sh            按 /etc/v6relay.domains 应用（会先清理上一次的配置）
#   v6relay-apply.sh --status   查看当前生效条目
#
# 依赖：socat
# 注意：专用 IP 段必须避开 DHCP 池（建议 dhcp.lan.limit 改成 100，即 100~199）

set -u

DOMAINS_FILE=${DOMAINS_FILE:-/etc/v6relay.domains}
IFACE=${IFACE:-br-lan}
BASE_PREFIX=${BASE_PREFIX:-192.168.1}
BASE_INDEX=${BASE_INDEX:-200}
MAX_INDEX=${MAX_INDEX:-249}
RESOLVER=${RESOLVER:-10.1.1.1}
PORTS=${PORTS:-"80 443"}

log() { printf '[v6relay] %s\n' "$*"; }

# 直接用学校 DNS 解析，绕开本机 dnsmasq 的 address= 覆盖
resolve6() {
    nslookup "$1" "$RESOLVER" 2>/dev/null \
        | awk '/^Address [0-9]+:/{print $3}' \
        | grep ':' | tail -n1
}

stop_all() {
    killall socat 2>/dev/null
    ipx_i=$BASE_INDEX
    while [ "$ipx_i" -le "$MAX_INDEX" ]; do
        ip addr del "${BASE_PREFIX}.${ipx_i}/32" dev "$IFACE" 2>/dev/null
        ipx_i=$((ipx_i + 1))
    done
}

clear_dns() {
    ipx_i=$BASE_INDEX
    while [ "$ipx_i" -le "$MAX_INDEX" ]; do
        ipx="${BASE_PREFIX}.${ipx_i}"
        list=$(uci -q get dhcp.@dnsmasq[0].address 2>/dev/null || true)
        for e in $list; do
            case "$e" in
                *"/$ipx") uci -q del_list "dhcp.@dnsmasq[0].address=$e" ;;
            esac
        done
        ipx_i=$((ipx_i + 1))
    done
}

apply() {
    [ -f "$DOMAINS_FILE" ] || { log "缺少 $DOMAINS_FILE"; exit 1; }
    command -v socat >/dev/null 2>&1 || { log "请先 opkg install socat"; exit 1; }

    stop_all
    clear_dns

    i=$BASE_INDEX
    n=0
    while IFS= read -r line || [ -n "$line" ]; do
        d=$(printf '%s' "$line" | tr -d '\r' | sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//')
        [ -z "$d" ] && continue

        if [ "$i" -gt "$MAX_INDEX" ]; then
            log "IP 段用完，跳过 $d（调大 MAX_INDEX 或分批）"
            continue
        fi

        addr6=$(resolve6 "$d")
        if [ -z "$addr6" ]; then
            log "跳过 $d：$RESOLVER 没有返回 AAAA"
            continue
        fi

        ipx="${BASE_PREFIX}.${i}"
        ip addr add "$ipx/32" dev "$IFACE" 2>/dev/null
        for p in $PORTS; do
            socat "TCP4-LISTEN:$p,bind=$ipx,fork,reuseaddr" "TCP6:[$addr6]:$p" >/dev/null 2>&1 &
        done
        uci -q add_list "dhcp.@dnsmasq[0].address=/$d/$ipx"
        log "$d  ->  $ipx  ->  [$addr6]"
        n=$((n + 1))
        i=$((i + 1))
    done < "$DOMAINS_FILE"

    uci commit dhcp
    /etc/init.d/dnsmasq restart
    log "完成：$n 个域名已接管"
}

status() {
    log "--- LAN 别名地址 ---"
    ip addr show "$IFACE" 2>/dev/null | grep -E 'inet .*\/(32)' || log "(无)"
    log "--- 中继进程 ---"
    ps 2>/dev/null | grep '[s]ocat' | wc -l | awk '{print "socat 进程数: " $1}'
    log "--- dnsmasq 覆盖 ---"
    uci -q get dhcp.@dnsmasq[0].address 2>/dev/null | tr ' ' '\n' | grep -v '^$' || log "(无)"
}

case "${1:-}" in
    --status) status ;;
    *)        apply ;;
esac
