#!/bin/sh
# OpenWrt / BusyBox ash. Run with "sh rebind-check.sh" or pipe into ssh "sh -s".
# Never change UCI, restart a service or use the production DNS port as a listener.
umask 077
export LC_ALL=C
SITE=www.nchu.edu.cn
DNS=10.1.1.1
BASE=45000
CHILD=''
WORK=''
REPORT=''
say() {
    printf '%s\n' "$*"
    if [ -n "$REPORT" ]; then printf '%s\n' "$*" >> "$REPORT"; fi
}
stop_test() {
    if [ -n "$CHILD" ]; then
        kill -TERM "$CHILD" 2>/dev/null || :
        wait "$CHILD" 2>/dev/null || :
        CHILD=''
    fi
}
cleanup() {
    trap '' HUP INT TERM
    stop_test
    case "$WORK" in /tmp/nchu-rebind-run.??????) rm -rf "$WORK" ;; esac
}
abort() { say "未完成：$*"; exit 1; }
trap cleanup EXIT
trap 'exit 130' HUP INT TERM

for tool in dnsmasq awk grep mktemp timeout; do
    command -v "$tool" >/dev/null 2>&1 || abort "缺少 $tool；未安装或修改任何软件。"
done
WORK=$(mktemp -d /tmp/nchu-rebind-run.XXXXXX) || abort '无法创建临时目录'
REPORT=$(mktemp /tmp/nchu-rebind-report.XXXXXX) || abort '无法创建报告'
say "NCHU DNS 重绑定对照测试  $(date '+%Y-%m-%d %H:%M:%S')"
say "目标 $SITE A  |  上游 $DNS  |  仅绑定 127.0.0.1 临时高端口"
say "报告 $REPORT"
say "$(dnsmasq --version 2>/dev/null | awk 'NR==1 {print;exit}')"

# Read only the relevant installed settings, never dump the entire DHCP config.
if command -v uci >/dev/null 2>&1; then
    protection=$(uci -q get 'dhcp.@dnsmasq[0].rebind_protection' 2>/dev/null)
    case "$protection" in 0|1) : ;; *) protection='未显式设置' ;; esac
    exception=$(uci -q get 'dhcp.@dnsmasq[0].rebind_domain' 2>/dev/null | awk '
        { for(i=1;i<=NF;i++) if($i=="nchu.edu.cn" || $i=="/nchu.edu.cn/") found=1 }
        END {print found ? "有" : "未发现"}')
    override=$(uci -q get 'dhcp.@dnsmasq[0].address' 2>/dev/null | awk '
        index($0,"/www.nchu.edu.cn/") {found=1} END {print found ? "有" : "未发现"}')
    say "当前首个 dnsmasq 的 UCI 配置（仅读取）：保护=$protection  校园例外=$exception  官网 address 覆盖=$override"
fi

# Ignore DNS server lines such as "Address 1: 127.0.0.1" in BusyBox output.
extract_ipv4() {
    awk '
        function emit(ip, a,n,i) {
            n=split(ip,a,".")
            if(n!=4 || a[1]==127 || ip=="0.0.0.0") return
            for(i=1;i<=4;i++) if(a[i]!~/^[0-9]+$/ || a[i]>255) return
            if(!seen[ip]++) print ip
        }
        /^Name[ \t]*:/ || /canonical name =/ {answer=1}
        answer && $1=="Address:" {emit($2)}
        answer && $1=="Address" && $2~/^[0-9]+:$/ {emit($3)}
        $3=="IN" && $4=="A" {emit($5)}
        NF==1 {emit($1)}
    ' "$1"
}

# Fallback for OpenWrt builds whose nslookup ignores custom ports.
# One standard, recursion-desired UDP A question. Decode only IN A answers,
# skipping CNAMEs and never counting additional-section glue as a website IP.
wire_query() {
    command -v socat >/dev/null 2>&1 || return 1
    command -v hexdump >/dev/null 2>&1 || return 1
    printf '\116\103\001\000\000\001\000\000\000\000\000\000\003www\004nchu\003edu\002cn\000\000\001\000\001' |
        timeout 6 socat -T 4 -t 4 - "UDP4:127.0.0.1:$PORT" > "$WORK/packet" 2>/dev/null
    hexdump -v -e '1/1 "%u "' "$WORK/packet" | awk '
        function u16(i) {return b[i]*256+b[i+1]}
        function skip(i, c) {
            while(i<=n) {
                c=b[i++]
                if(c==0) return i
                if(c>=192 && i<=n) return i+1
                if(c>63) exit 1
                i+=c
            }
            exit 1
        }
        {for(i=1;i<=NF;i++) b[++n]=$i}
        END {
            if(n<12 || u16(1)!=20035 || b[3]<128 || int(b[3]/2)%2 || u16(5)!=1) exit 1
            print "rcode=" b[4]%16
            if(b[4]%16) exit
            pos=skip(13)+4
            for(j=0;j<u16(7);j++) {
                pos=skip(pos)
                len=u16(pos+8)
                if(pos+9+len>n) exit 1
                if(u16(pos)==1 && u16(pos+2)==1 && len==4)
                    printf "%d.%d.%d.%d\n",b[pos+10],b[pos+11],b[pos+12],b[pos+13]
                pos+=10+len
            }
        }' > "$WORK/answer"
}

# A query must reach the temporary listener. A timeout alone is never a block.
query_test() {
    client=''
    for method in dig drill nslookup socat; do
        command -v "$method" >/dev/null 2>&1 || continue
        case "$method" in
            dig) timeout 6 dig @127.0.0.1 -p "$PORT" "$SITE" A +time=3 +tries=1 +noall +answer > "$WORK/answer" 2>&1 ;;
            drill) timeout 6 drill -p "$PORT" @127.0.0.1 "$SITE" A > "$WORK/answer" 2>&1 ;;
            nslookup) timeout 6 nslookup "$SITE" "127.0.0.1:$PORT" > "$WORK/answer" 2>&1 ;;
            socat) wire_query || continue ;;
        esac
        if grep -Fq "query[A] $SITE from 127.0.0.1" "$WORK/log"; then
            client=$method
            return 0
        fi
    done
    return 1
}

run_case() {
    group=$1
    say ""
    say "[$group] $2"
    attempt=0
    while [ "$attempt" -lt 3 ]; do
        PORT=$((BASE + ($$ + seqno * 11 + attempt) % 10000))
        attempt=$((attempt+1))
        {
            printf 'port=%s\n' "$PORT"
            printf 'listen-address=127.0.0.1\nbind-interfaces\n'
            printf 'no-resolv\nno-poll\nno-hosts\ncache-size=0\n'
            printf 'server=/%s/%s\n' "$SITE" "$DNS"
            printf 'pid-file=%s/pid\nlog-queries\nlog-facility=-\n' "$WORK"
            case "$group" in
                B) printf 'stop-dns-rebind\n' ;;
                C) printf 'stop-dns-rebind\nrebind-domain-ok=/nchu.edu.cn/\n' ;;
            esac
        } > "$WORK/config" || abort '写临时配置失败'
        if ! dnsmasq --test -C "$WORK/config" >"$WORK/check" 2>&1; then
            say "$(head -n 3 "$WORK/check")"
            abort '当前 dnsmasq 不接受临时配置。'
        fi
        dnsmasq -d -C "$WORK/config" </dev/null >"$WORK/log" 2>&1 &
        CHILD=$!
        sleep 1
        if kill -0 "$CHILD" 2>/dev/null; then break; fi
        wait "$CHILD" 2>/dev/null || :
        CHILD=''
        grep -qi 'address already in use' "$WORK/log" || break
    done
    if [ -z "$CHILD" ]; then
        say "$(head -n 4 "$WORK/log")"
        abort '临时实例无法启动，未触碰已有进程。'
    fi
    if ! query_test; then
        abort '未验证到临时端口的 A 查询。请检查本机 dig、drill、nslookup 或 socat + hexdump 是否可用。'
    fi
    kill -0 "$CHILD" 2>/dev/null || abort '测试实例意外退出。'
    stop_test
    seqno=$((seqno+1))
    grep -Fq "forwarded $SITE to $DNS" "$WORK/log" || abort '日志未确认转发给指定校园 DNS，无法判定。'
    extract_ipv4 "$WORK/answer" > "$WORK/$group.ips"
    ips=$(awk '{printf "%s%s", NR==1?"":", ", $1}' "$WORK/$group.ips")
    hit=$(awk '
        /possible DNS-rebind attack detected:/ {
            name=$NF; sub(/\.$/,"",name)
            if(name=="www.nchu.edu.cn" || name=="webcluster.device.nchu.edu.cn") print $0
        }' "$WORK/log" | head -n 1)
    [ -n "$ips" ] || ips='未取得有效 IPv4'
    say "127.0.0.1:$PORT  工具=$client  A=$ips"
    if [ -n "$hit" ]; then
        say "$hit"
        : > "$WORK/$group.block"
    else
        say '未见目标域名的重绑定拦截日志。'
    fi
    if [ ! -s "$WORK/$group.ips" ]; then
        detail=$(grep -Ei 'timed out|timeout|SERVFAIL|REFUSED|NXDOMAIN|no answer|rcode=' "$WORK/answer" | head -n 1)
        [ -z "$detail" ] || say "客户端提示：$detail"
    fi
}

seqno=0
run_case A '隔离基线：临时实例不启用重绑定保护'
run_case B '临时实例启用保护，不添加例外'
run_case C '临时实例启用保护，且只对 nchu.edu.cn 域添加例外'
same=$(awk '
    NR==FNR {seen[$1]=1;next}
    seen[$1] && ($1~/^10\./ || $1~/^192\.168\./ || $1~/^172\.(1[6-9]|2[0-9]|3[01])\./) {print $1;exit}
' "$WORK/A.ips" "$WORK/C.ips")
say ""
if [ -n "$same" ] && [ ! -s "$WORK/B.ips" ] && [ -f "$WORK/B.block" ] &&
   [ ! -f "$WORK/A.block" ] && [ ! -f "$WORK/C.block" ]; then
    say "已复现：B 记录了重绑定拦截，A 和 C 均返回 $same。"
    say '当前环境下，校园域名例外可恢复该 A 记录。此结论不能单独证明历史故障的唯一原因。'
elif [ -s "$WORK/B.ips" ] && [ ! -f "$WORK/B.block" ]; then
    say '未复现：开启保护后 B 仍能返回 IPv4。请核对实际使用的上游、DNS 覆盖和软件版本。'
else
    say '证据不足：缺少一致的私网地址、明确的拦截日志或有效应答。超时不能证明重绑定拦截。'
fi
say "测试结束。临时实例均已停止，报告保留在 $REPORT"
