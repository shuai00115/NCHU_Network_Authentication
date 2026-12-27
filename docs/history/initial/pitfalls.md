# 06 踩坑记录与排错方法论

> 汇总 2026-11-04 ~ 2026-12-06 全部排查过程中踩过的坑。
> 每一条都对应一次真实误判，目的是**下次不要重走**。

---

## A. 三条铁律

### 铁律 1：先分清错误类型，再动手

"打不开"至少有四种完全不同的原因，处理方式互不相通：

| 错误 | 层次 | 典型原因 |
|---|---|---|
| <code>Could not resolve host</code> / <code>DNS_PROBE_*</code> | **DNS 层** | dnsmasq 覆盖、重绑定保护、上游无记录 |
| <code>ERR_ADDRESS_UNREACHABLE</code> | **路由层** | 本机无该地址族的路由 |
| <code>timeout</code> | 传输层 | 包出去了没回来 |
| <code>Connection refused</code> | 应用层 | 主机在线，端口没服务 |
| <code>ERR_CONNECTION_CLOSED</code> | 传输层 | 连接建立后被对端/中继关闭 |

**教训**：最初把"主站打不开"当成 MTU 问题查了三轮，真正原因是 DNS 只返回 AAAA。

### 铁律 2：同时抓两端，不要只抓一头

只看 WAN 侧抓包会误判为"上游丢包"；只看 LAN 侧会误判为"路由器没问题"。

~~~sh
tcpdump -i br-lan    -n 'ip6 and host <目标>'
tcpdump -i pppoe-wan -n 'ip6 and host <目标>'
~~~

**教训**：PC 的 TLS ClientHello 在两端都不存在，才最终定位到"包在 PC 内部就被吞了"，
而不是路由器的锅。

### 铁律 3：区分"配置存在"和"配置生效"

~~~sh
uci show firewall | grep masq6      # 配置存在
ip6tables -t nat -L POSTROUTING -n -v | grep -i masq   # 规则真的存在
~~~

**教训**：<code>masq6='1'</code> 写进了 UCI，但一次 <code>/etc/init.d/firewall restart</code>
就把手工加的 NAT 规则冲掉了，表现为源地址退回 ULA、全部超时。

---

## B. 逐条踩坑

### B1. 诊断脚本在 <code>set -u</code> 下被双引号提前展开

~~~sh
# 错误写法：$ip 在外层就被展开，set -u 直接退出
runs "ip=$(nslookup $SITE1 ...); ... http://$ip/"
~~~

**症状**：<code>collect-diag.sh: line 95: ip: parameter not set</code>，脚本中途退出，
最关键的几段（MTU/IPv6/计数器）一条都没跑。

**正确**：执行期变量放在单引号里，或先在函数外算好再传。

### B2. busybox nslookup 与 BIND 的输出格式不同

~~~text
busybox:  Address 1: 1.2.3.4        ← 带序号
BIND:     Address: 1.2.3.4          ← 不带序号
~~~

**症状**：用 <code>/^Address:/{print $2}</code> 在 busybox 上只会匹配到**服务器地址**那一行
（<code>10.1.1.1:53</code>），于是"直连 IP 测试"实际去连了 DNS 服务器。

**正确**：两种格式都匹配，再用 <code>grep -E '^[0-9.]+$'</code> 过滤。

### B3. PPP 接口名不是 ppp0

OpenWrt 会把 <code>ppp0</code> 重命名为 <code>pppoe-wan</code>。

**症状**：<code>/proc/net/dev</code> 里 grep <code>ppp0</code> 永远为空 → 流量采样恒为 0，
被误判成"真的没流量"。

**正确**：从 <code>ifstatus wan</code> 的 <code>l3_device</code> 取名字。

### B4. <code>opkg list</code> 是"可安装"不是"已安装"

~~~sh
# 错误：feed 里有 socat 就短路，跳过安装
opkg list | grep -q socat || opkg install socat

# 正确
opkg list-installed | grep -q '^socat' || opkg install socat
command -v socat
~~~

### B5. opkg 架构不匹配

~~~text
Packages for socat found, but incompatible with the architectures configured
~~~

说明 feed 的包架构与本机 <code>opkg print-architecture</code> 不一致，
**不是"包不存在"**。这类镜像（厂商定制 21.02.7）常见。

### B6. <code>ip6tables -D</code> 必须匹配完整规则

fw3 生成的规则带 <code>-m comment --comment "!fw3: ..."</code>，少写一段就报
<code>No chain/target/match by that name</code>。

**正确**：用行号删除。

~~~sh
ip6tables -t mangle -L FORWARD -n -v --line-numbers
ip6tables -t mangle -D FORWARD 1
~~~

### B7. 防火墙重启会冲刷 IPv6 nat 表

~~~text
 * Flushing IPv6 nat table
 * Populating IPv6 nat table
~~~

手工 <code>ip6tables -t nat -A ...</code> 的规则全没。**必须写进 UCI**（<code>masq6</code>），
或用 init 脚本托管。

### B8. dnsmasq 的 <code>address=</code> 覆盖是全路由器生效

给中继加 <code>address=/www.nchu.edu.cn/192.168.1.53</code> 后，
**路由器自己也解析成 192.168.1.53**。如果 socat 用域名而不是字面 IPv6 地址，
就会解析失败：

~~~text
socat[20930] E getaddrinfo("www.nchu.edu.cn", ...): Name does not resolve
~~~

**正确**：中继目标写字面地址 <code>TCP6:[240e:...]:443</code>。

### B9. DNS 重绑定保护会拦掉校内私网应答

~~~text
dnsmasq: possible DNS-rebind attack detected: newoa.nchu.edu.cn
~~~

校内系统解析到 <code>10.1.88.x</code> / <code>10.1.89.x</code>，被当成 DNS 重绑定攻击丢弃。
表现是"IP 能开、域名不能开"。

~~~sh
uci add_list dhcp.@dnsmasq[0].rebind_domain='nchu.edu.cn'
~~~

### B10. 客户端过滤驱动会破坏 IPv6 数据路径

**证据**：PC 发出的 TLS ClientHello 在 LAN 和 WAN 两侧抓包都不存在，
但 RST 的 <code>seq</code> 前进了 466 字节 —— 说明数据已交给 TCP，却没上过网线。

**嫌疑**：深信服 <code>SangforPWEx</code> / <code>SangforSP</code>、Capsa / Npcap 过滤驱动。

**处置**：关闭 LAN 的 IPv6 分发（<code>ra='disabled'</code>），客户端统一走 IPv4。

### B11. 双栈站点的"部分能开"是假象

| 站点 | 有 AAAA | 现象 |
|---|---|---|
| baidu / bilibili | 有 | IPv6 优先 → 卡死 |
| **www.bing.com** | **没有** | 只能 IPv4 → 正常 |

**教训**：不要根据"某些站点能开"推断"网络正常"，要看 DNS 返回的地址族。

### B12. <code>curl --max-time</code> 太短会误判地址轮换

~~~text
* IPv6: 2408:..., 2409:..., 2001:250:..., 240e:...
*   Trying [2408:...]:443...
* Connection timed out after 10013 milliseconds   ← 10 秒全花在第一个地址
~~~

主站有 4 个 AAAA（CERNET/电信/联通/移动），只有与出口同网的那条能通。
**正确**：用 <code>--resolve</code> 指定单条地址验证，或给足 <code>--max-time</code>。

### B13. 并发拨号会抢占 PPP unit 0

~~~text
pppd: Renamed interface ppp0 to pppoe-wan
pppd: Couldn't attach to PPP unit 0: Socket not connected
pppd: Sent PADT / Exit                                  ← 每 4 秒循环
~~~

**原因**：netifd（<code>auto=1</code> 或 keepalive 重试）+ 手动 <code>ifup</code> +
守护脚本的 <code>ifup</code> 同时来 → 抢内核 PPP 单元。

**正确**：只保留一个拨号触发源（<code>auto=0</code> + 要么手动、要么脚本），
残留时清接口并重载模块。

~~~sh
ifdown wan; killall pppd
ip link del pppoe-wan 2>/dev/null
rmmod pppoe 2>/dev/null; modprobe pppoe
ifup wan
~~~

### B14. <code>/tmp</code> 是 tmpfs

放 <code>/tmp</code> 的安装包、脚本重启全没。持久化必须落到 <code>/etc</code>（overlay），
<code>/usr</code> 会被固件升级重置。

### B15. 手写守护脚本的日志要看时间

守护脚本 <code>start()</code> 里先 <code>sleep 5</code>，重启后几秒内查日志当然是空的，
容易误判为"服务没启动"。

---

## C. 当前已知的硬约束（不是 bug，是环境事实）

| 约束 | 影响 | 应对 |
|---|---|---|
| 内核无 <code>ip6table_nat.ko</code>，无 nft、无 kmod-jool | 无法做 IPv6 NAT | socat 中继 |
| 运营商不下发 PD 前缀 | 内网无法原生路由 IPv6 | 同上 |
| 路由器无 RTC | 冷启动时间不对 → E2531 | init 脚本对时闸门 |
| <code>www.nchu.edu.cn</code> 只有 AAAA | 客户端无 IPv6 就打不开 | socat 中继 |
| 校内域名解析到 10.1.x | 被重绑定保护拦截 | rebind_domain |
| 客户端过滤驱动 | IPv6 数据路径坏 | 关 LAN IPv6 |
| <code>/usr</code> 会被升级重置 | wrapper 消失 | /etc 副本 + 开机自愈 |

---

## D. 诊断命令速查

~~~sh
# ---- 认证 ----
tail -20 /tmp/srun-pppd.log            # wrapper 生成的 counter 记录
logread | grep -iE 'pppd|chap' | tail  # 认证结果
/etc/init.d/srun status                # wrapper / 时间 / 模式

# ---- DNS ----
nslookup <域名>                        # 客户端视角（经 dnsmasq）
nslookup <域名> 10.1.1.1               # 绕过 dnsmasq
logread | grep -i rebind

# ---- IPv6 ----
ip -6 route | grep '^default'
ip6tables -t nat -L POSTROUTING -n -v
ping6 -c2 <地址>

# ---- 转发/丢包 ----
tcpdump -i br-lan    -n 'host <目标>'
tcpdump -i pppoe-wan -n 'host <目标>'
iptables -L FORWARD -n -v
ip6tables -L FORWARD -n -v

# ---- 一键采集 ----
sh /root/router/diagnostics/collect-diag.sh
~~~
