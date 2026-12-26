#!/bin/sh
# NCHU / OpenWrt 21.02. A bounded trial using only a private DHCP config.
# Default trial never writes to /etc. Only --retire persists the verified change.
case "$#:$1" in
    0:) RETIRE=0 ;;
    1:--retire) RETIRE=1 ;;
    *) echo 'usage: sh relay-trial.sh [--retire]'; exit 1 ;;
esac
ORIGINAL_UMASK=$(umask)
umask 077
export LC_ALL=C
unset UCI_CONFIG_DIR
SITE=www.nchu.edu.cn
RELAY=192.168.1.53
CAMPUS=10.1.88.26
DNS=10.1.1.1
RULE="/$SITE/$RELAY"
DIR=/tmp/nchu-www-trial
CONFIG=/etc/config/dhcp
INIT=/etc/init.d/dnsmasq
WINDOW=120
KEY='dhcp.@dnsmasq[0]'
REPORT=''
ACTIVE=0
VIEW="$DIR/shadow"
STAGED=''

say() { printf '%s\n' "$*" >> "$REPORT"; }
fail() { say "STOP $*"; exit 1; }
get() { uci -q get "$KEY.$1" 2>/dev/null; }

# Only accept a single, exact IPv4 answer. Drop server headers, AAAA and CNAME text.
lookup() {
    timeout 5 nslookup "$SITE" "$1" 2>/dev/null | awk '
        /^Name[ \t]*:/ || /canonical name =/ {answer=1}
        answer && $1=="Address:" {print $2}
        answer && $1=="Address" && $2~/^[0-9]+:$/ {print $3}
    ' | awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !seen[$0]++ {print}' | tr '\n' ' ' | sed 's/ $//'
}
await_dns() {
    local count
    count=0
    while [ "$count" -lt 3 ]; do
        sleep 1
        ANSWER=$(lookup 127.0.0.1)
        [ "$ANSWER" = "$1" ] && return 0
        count=$((count+1))
    done
    return 1
}

# rc.common on supported OpenWrt builds calls config_load via /lib/config/uci.sh.
# Exercise the actual loader before requesting any reload.
loaded_addresses() (
    UCI_CONFIG_DIR=$1
    export UCI_CONFIG_DIR
    . /lib/functions.sh || exit 1
    show_one() {
        local a protection domains
        config_get a "$1" address
        config_get protection "$1" rebind_protection
        config_get domains "$1" rebind_domain
        printf '%s|%s|%s\n' "$protection" "$domains" "$a"
    }
    config_load dhcp || exit 1
    config_foreach show_one dnsmasq
)

network_clean() {
    local changes
    [ ! -s /tmp/.uci/network ] &&
    changes=$(uci -q changes network) && [ -z "$changes" ]
}

read_stage() {
    local section pair
    network_clean || fail 'network 有未提交修改或无法读取'
    STAGED=$(uci -q changes dhcp) || fail '无法读取 DHCP 暂存'
    if [ -z "$STAGED" ]; then
        [ ! -s /tmp/.uci/dhcp ] || fail 'DHCP 暂存非空但无法识别'
        return
    fi
    # Match the actual anonymous section ID, never a hard-coded cfg number.
    section=$(uci -X -q show dhcp | sed -n 's/^dhcp\.\(cfg[0-9a-fA-F]*\)=dnsmasq$/\1/p')
    [ -n "$section" ] || fail '无法确认 dnsmasq 节标识，保留暂存'
    pair="dhcp.$section.address-='$RULE'
dhcp.$section.address+='$RULE'"
    [ "$STAGED" = "$pair" ] || fail 'DHCP 含其他未提交修改，保留暂存'
    STAGE_KEY="dhcp.$section.address"
    say 'STAGE_PAIR 发现官网规则先删后加，正在验证持久配置与生效列表'
}

stage_unchanged() {
    local current
    network_clean && current=$(uci -q changes dhcp) && [ "$current" = "$STAGED" ] &&
        { [ -n "$STAGED" ] || [ ! -s /tmp/.uci/dhcp ]; }
}

prepare() {
    [ -x "$INIT" ] && [ -r /lib/functions.sh ] && [ -f "$CONFIG" ] || fail '缺少 OpenWrt 所需文件'
    [ ! -e /tmp/srun.lock ] || fail '插件操作正在进行，请稍后再试'
    read_stage
    if uci -q get 'dhcp.@dnsmasq[1]' >/dev/null 2>&1; then fail '存在多个 dnsmasq，跳过测试'; fi
    [ "$(get rebind_protection)" = 1 ] || fail '未确认重绑定保护已启用'
    case " $(get rebind_domain) " in
        *" nchu.edu.cn "*|*" /nchu.edu.cn/ "*) : ;;
        *) fail '缺少校园域名例外，不会自动添加' ;;
    esac
    before=$(get address) || fail '未读取到 DNS 地址覆盖'
    case " $before " in *" $RULE "*) : ;; *) fail '没有预期的官网中继规则，未修改配置' ;; esac
    [ "$(lookup 127.0.0.1)" = "$RELAY" ] || fail '本机当前未唯一解析到 192.168.1.53'
    [ "$(lookup "$DNS")" = "$CAMPUS" ] || fail '校园 DNS 未唯一返回上次验证过的 10.1.88.26'
    say "BASELINE dnsmasq=$RELAY campus=$CAMPUS rebind=on exception=present"
    mkdir shadow && cp -p "$CONFIG" original || fail '创建临时快照失败'
    if [ -n "$STAGED" ]; then
        # A different package name avoids the global dhcp delta. Reject changed
        # order, duplicates, or a missing original rule even for an exact pair.
        cp original shadow/trialbase || fail '无法核对原始列表'
        persisted=$(uci -c "$DIR/shadow" -q get 'trialbase.@dnsmasq[0].address') ||
            fail '无法读取持久地址列表'
        [ "$persisted" = "$before" ] || fail '暂存改变了地址列表或顺序，不进行测试'
    fi
    # Delete exactly one line, preserving every other byte/section and option.
    awk -v rule="$RULE" '
        $1=="list" && $2=="address" && ($3==rule || $3=="\047"rule"\047" || $3=="\""rule"\"") &&
            (NF==3 || $4~/^#/) {count++;next}
        {print}
        END {if(count!=1)exit 1}
    ' original > shadow/dhcp || fail '规则格式不受支持或存在重复，未开始'
    expected=$(printf '%s\n' "$before" | awk -v rule="$RULE" '{
        for(i=1;i<=NF;i++) if($i!=rule) {printf "%s%s",sep,$i;sep=" "}
    }')
    prefix="1|$(get rebind_domain)|"
    [ "$(loaded_addresses /etc/config)" = "$prefix$before" ] || fail '系统加载器未读到原始规则'
    if [ -n "$STAGED" ]; then
        # -c alone still merges /tmp/.uci/dhcp. Append one compensating
        # del_list to a private savedir only. Leave the real delta intact during the trial.
        mkdir delta || fail '无法创建私有暂存目录'
        uci -c "$DIR/shadow" -t "$DIR/delta" -q del_list "$KEY.address=$RULE" ||
            fail '无法创建临时视图，未修改正式配置'
        [ -s delta/dhcp ] || fail '未找到私有暂存文件'
        # 21.02 uci_load expands -c $UCI_CONFIG_DIR into separate arguments.
        # Use only fixed paths here. Require proof via the actual loader below.
        VIEW="$DIR/shadow -t $DIR/delta"
    fi
    after=$(loaded_addresses "$VIEW") || fail '系统不支持独立配置目录'
    [ "$after" = "$prefix$expected" ] && [ "$before" != "$expected" ] || fail '固件未正确加载独立视图，未触碰运行配置'
    [ "$(uci -c "$DIR/shadow" -q get "$KEY.rebind_protection")" = 1 ] &&
        [ "$(uci -c "$DIR/shadow" -q get "$KEY.rebind_domain")" = "$(get rebind_domain)" ] ||
        fail '保护或例外不一致'
    cmp -s original "$CONFIG" && stage_unchanged || fail '准备过程中配置已变化'
    if [ -n "$STAGED" ]; then say 'STAGE_OK 已确认暂存前后列表一致，测试视图只移除了官网覆盖'; fi
}

# Keep normal init-script file permissions even though our own snapshots are private.
reload_dns() (
    umask "$ORIGINAL_UMASK"
    if [ -n "$1" ]; then
        UCI_CONFIG_DIR=$1
        export UCI_CONFIG_DIR
    else
        unset UCI_CONFIG_DIR
    fi
    timeout 25 "$INIT" reload </dev/null >/dev/null 2>&1
)

# Only called in --retire mode. Preserve original permissions and compare again
# immediately before replacement. Never commit other pending UCI edits.
replace_checked() (
    [ ! -L "$CONFIG" ] || exit 1
    tmp=$(mktemp "$CONFIG.nchu.XXXXXX") || exit 1
    trap 'rm -f "$tmp"' EXIT
    cp -p original "$tmp" && cat "$1" > "$tmp" && cmp -s "$1" "$tmp" &&
        cmp -s "$2" "$CONFIG" && stage_unchanged && mv -f "$tmp" "$CONFIG"
)

retire_override() {
    [ ! -f stop ] && [ ! -e /tmp/srun.lock ] && cmp -s original "$CONFIG" &&
        stage_unchanged || fail '现场配置变化或收到取消请求，未写入'
    backup=$(mktemp -d /tmp/nchu-www-before.XXXXXX) || fail '备份目录创建失败'
    cp -p original "$backup/dhcp" && cmp -s original "$backup/dhcp" || fail '备份校验失败'
    say "BACKUP $backup/dhcp 请勿公开此文件，重启前如需保留请自行保存"
    if [ -n "$STAGED" ]; then
        stage_unchanged && uci -q revert "$STAGE_KEY" || fail '清理同值暂存失败'
        STAGED=''
        stage_unchanged && [ "$(get address)" = "$before" ] || fail '原列表已变化，未写入'
        say '已清除原官网规则的同值删除和添加暂存。'
    fi
    : > committing || fail '无法建立恢复标记'
    replace_checked shadow/dhcp original || fail '未能替换 DHCP 文件'
    reload_dns "" && await_dns "$CAMPUS" && cmp -s shadow/dhcp "$CONFIG" &&
        stage_unchanged || fail '正式配置验证失败，尝试恢复'
    rm -f committing || fail '无法完成确认'
    ACTIVE=0
    say "RETIRED 官网已通过正常 DNS 解析到 $CAMPUS，已移除 $RULE。未停止其他进程或删除接口。"
}

restore() {
    local attempt
    unset UCI_CONFIG_DIR
    if [ -f committing ] && ! cmp -s original "$CONFIG"; then
        if ! replace_checked original shadow/dhcp; then
            say 'WARNING 文件或暂存已变化，未强制覆盖。请检查 BACKUP 和正式配置。'
            return 1
        fi
    fi
    say 'RESTORING 正在重新加载路由器当前的正式配置'
    attempt=0
    while [ "$attempt" -lt 2 ]; do
        attempt=$((attempt+1))
        if reload_dns "" && await_dns "$RELAY"; then
            stage_unchanged || say '注意：运行期间暂存发生变化，未覆盖外部改动'
            if cmp -s original "$CONFIG"; then
                say "RESTORED dnsmasq=$RELAY DHCP 文件与测试前一致"
            else
                say "RESTORED dnsmasq=$RELAY 期间正式配置有外部修改，已保留这些修改"
            fi
            return 0
        fi
    done
    say 'WARNING 未确认 DNS 恢复。请用路由器 IP 登录，检查 /etc/init.d/dnsmasq reload 和 nslookup www.nchu.edu.cn 127.0.0.1'
    return 1
}

finish() {
    result=$?
    trap - EXIT
    trap '' HUP INT TERM PIPE
    if [ "$ACTIVE" = 1 ]; then restore || result=2; fi
    rm -f shadow/dhcp shadow/trialbase delta/dhcp armed committing original stop
    rmdir shadow delta 2>/dev/null || :
    say "END $result"
    rmdir "$DIR" 2>/dev/null || :
    exit "$result"
}

trial() {
    trap '' HUP INT PIPE
    trap 'exit 1' TERM
    trap finish EXIT
    if [ "$RETIRE" = 1 ]; then
        [ ! -L "$CONFIG" ] || fail '不修改符号链接配置'
        for startup in /etc/rc.d/S??v6relay; do
            [ ! -e "$startup" ] || fail '检测到独立 v6relay 自启，请先核对旧服务'
        done
    fi
    prepare
    [ ! -f stop ] || fail '已取消'
    # First verify the unmodified upstream with a temporary view in both modes.
    : > armed || fail '无法建立恢复标记'
    ACTIVE=1
    reload_dns "$VIEW" ||
        fail '临时加载失败，开始恢复'
    await_dns "$CAMPUS" || fail "正常上游未解析到 $CAMPUS，结果为 [$ANSWER]，提前恢复"
    if [ "$RETIRE" = 1 ]; then
        retire_override
        exit 0
    fi
    say "TEST_ACTIVE dnsmasq=$CAMPUS window=$WINDOW"
    left=$WINDOW
    while [ "$left" -gt 0 ] && [ ! -f stop ]; do
        sleep 1
        left=$((left-1))
        if [ "$((left%30))" = 0 ] && [ "$left" -gt 0 ]; then
            say "REMAINING $left 秒"
            cmp -s original "$CONFIG" && stage_unchanged || fail '检测到外部配置变化，提前结束'
        fi
    done
    [ ! -f stop ] || say '已收到提前恢复请求'
    exit 0
}

main() {
    [ "$(id -u)" = 0 ] || { echo '请使用路由器 root 运行'; return 1; }
    for tool in uci timeout awk grep sed tr cmp nslookup mktemp wc; do
        command -v "$tool" >/dev/null 2>&1 || { echo "缺少 $tool，未开始"; return 1; }
    done
    mkdir "$DIR" || { echo '已有测试运行或上次异常退出。请先核对 /tmp/nchu-www-trial'; return 1; }
    cd "$DIR" || return 1
    REPORT=$(mktemp /tmp/nchu-www-result.XXXXXX) || { rmdir "$DIR"; return 1; }
    say "REPORT $REPORT"
    if [ "$RETIRE" = 1 ]; then
        say '永久清理模式。验证后仅移除官网 DNS 覆盖，保留校园域名例外。'
    else
        say '仅绕过官网 DNS 中继，保留 socat 和原有配置。成功或失败均自动恢复。'
    fi
    # The background process owns both the change and its timer. No SSH file
    # descriptor is inherited. The foreground is only a viewer and a fallback.
    ( trial ) </dev/null >/dev/null 2>&1 &
    child=$!
    trap ': > stop; exit 130' HUP INT TERM PIPE
    shown=0
    while kill -0 "$child" 2>/dev/null; do
        lines=$(wc -l < "$REPORT")
        if [ "$lines" -gt "$shown" ]; then
            sed -n "$((shown+1)),${lines}p" "$REPORT"
            shown=$lines
        fi
        sleep 1
    done
    wait "$child"
    rc=$?
    trap - HUP INT TERM PIPE
    if ! grep -q '^END ' "$REPORT"; then
        say 'WARNING 后台任务意外退出'
        if [ -f armed ]; then restore; fi
        rc=2
        rm -f shadow/dhcp shadow/trialbase delta/dhcp armed committing original stop
        rmdir shadow delta "$DIR" 2>/dev/null || :
    fi
    sed -n "$((shown+1)),\$p" "$REPORT"
    return "$rc"
}

main
