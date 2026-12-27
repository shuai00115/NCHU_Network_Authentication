# 05 校园服务访问问题排查记录

> 历史记录。2026-12-26 宿舍网实测官网可通过 IPv4 直接访问，下面的 IPv6-only 判断不适用于这次测试环境。请按[新版说明](../../guides/dns-migration.md)排查和升级。

> 时间：2026-12-05 ~ 2026-12-06
> 环境：Redmi AX3000 / OpenWrt 21.02.7 / pppd 2.4.8 / Route A wrapper
> 结论：三个**互相独立**的问题叠加在一起，分别解决。

---

## 0. 结论速查

| 症状 | 根因 | 解法 | 状态 |
|---|---|---|---|
| www.nchu.edu.cn 打不开，子域正常 | 主站**只有 AAAA**（IPv6-only），本固件**无法做 IPv6 NAT** | socat IPv4↔IPv6 中继 | 已生效 |
| 教务 / 新 OA / 门户 / SSO 打不开 | 这些域名解析到 **10.1.x 私网地址**，被 dnsmasq 的 **DNS 重绑定保护**丢弃应答 | rebind_domain 白名单 | 已生效 |
| PC 上 baidu / bilibili 打不开，bing 正常 | PC 的 **IPv6 数据包被过滤驱动吞掉**，浏览器优先 IPv6 后卡死 | 关闭 LAN IPv6 分发 | 已生效 |

**关键认知**：这三个问题的"打不开"长得一模一样，但分别属于**协议层、DNS 层、客户端驱动层**。混在一起查会得出错误判断。

---

## 1. 问题一：www.nchu.edu.cn 打不开

### 1.1 症状

- 路由器认证正常、上网正常；
- 内网设备打开 https://www.nchu.edu.cn/ → `ERR_ADDRESS_UNREACHABLE`；
- web.nchu.edu.cn 等子域正常；
- 路由器本机 curl https://www.nchu.edu.cn/ → **200**。

### 1.2 证据

~~~text
$ nslookup www.nchu.edu.cn
*** Can't find www.nchu.edu.cn: No answer          ← A 查询无记录
Address 1: 2001:250:6c0c:81::1044:2    ← CERNET
Address 2: 240e:670:d00:81::1044:2     ← 电信
Address 3: 2408:864c:607:81::1044:2    ← 联通
Address 4: 2409:8738:cff:81::1044:2    ← 移动
~~~

**四个全是 IPv6，一个 IPv4 都没有。** 子域 web.nchu.edu.cn 有 A 记录（210.35.32.11），所以能开。

内网侧只能拿到 ULA，且运营商没下发 PD 前缀：

~~~text
br-lan:    inet6 fdb6:b0a5:755f::1/60     ← 只有 ULA
ifstatus:  "ipv6-prefix": [ ]              ← 无 PD
ip -6 route:
default from 240e:670:d01:1200::/64 via fe80::... dev pppoe-wan   ← 唯一一条，且带源地址条件
~~~

内网源地址是 fdb6::/7（ULA），不满足 from 条件 → 无路由 → 客户端 ENETUNREACH → `ERR_ADDRESS_UNREACHABLE`。

### 1.3 为什么"给内网做 NAT66"走不通

~~~text
$ ls /lib/modules/$(uname -r)/ | grep -iE 'ip6table|nf_nat'
ip6table_filter.ko
ip6table_mangle.ko
nf_nat.ko                     ← 只有 IPv4 在用
                              ← 没有 ip6table_nat.ko

$ ls /lib/modules/$(uname -r)/ | grep -i nft
（空）

$ opkg list | grep -iE 'nat6|jool'
nftables-json / nftables-nojson   ← 只有用户态工具
jool-tools                        ← 只有用户态工具，无 kmod-jool
（没有 kmod-ipt-nat6）
~~~

| 方案 | 依赖 | 本机 |
|---|---|---|
| iptables NAT66（option masq6） | ip6table_nat.ko | 缺 |
| nftables NAT66 | nft_nat.ko + kmod-nft-* | 全缺 |
| Jool | kmod-jool | feed 无 |

**这是编译期决定的，装包无法解决。** 网上 kmod-ipt-nat6 的教程对本机全部无效。

### 1.4 排除掉的其它猜测

| 猜测 | 排除依据 |
|---|---|
| MTU/MSS 黑洞 | SYN-ACK 能回、握手能完成；MSS 钳制值 1424 正确 |
| NAT 校验和算错 | 91/91 完整包 TCP 校验和全部正确 |
| DNS 问题 | 解析结果正确，路由器可达 |
| 学校对 NAT 转发限流 | 同一源地址、路由器本机可通 |

### 1.5 最终方案：socat 中继

~~~text
客户端 (IPv4) → 192.168.1.53:443 → socat → [240e:670:d00:81::1044:2]:443
~~~

~~~sh
opkg install socat

uci set network.v6relay=interface
uci set network.v6relay.proto='static'
uci set network.v6relay.device='br-lan'
uci set network.v6relay.ipaddr='192.168.1.53'
uci set network.v6relay.netmask='255.255.255.255'
uci commit network
/etc/init.d/network reload

# 中继目标必须写字面 IPv6 地址，见下方"踩坑"
socat TCP4-LISTEN:443,bind=192.168.1.53,fork,reuseaddr TCP6:[240e:670:d00:81::1044:2]:443 &
socat TCP4-LISTEN:80,bind=192.168.1.53,fork,reuseaddr  TCP6:[240e:670:d00:81::1044:2]:80 &

uci add_list dhcp.@dnsmasq[0].address='/www.nchu.edu.cn/192.168.1.53'
uci commit dhcp && /etc/init.d/dnsmasq restart
~~~

**踩坑**：`address=` 是**全路由器生效**的，本机解析也会指向中继；如果 socat 用域名而不是字面地址，就会解析失败（`Name does not resolve`）。**中继目标必须写字面 IPv6 地址。**

多域名统一管理见 [archive/v6relay/README.md](../../../archive/v6relay/README.md)（已归档，仅作历史参考，不要直接执行）。

---

## 2. 问题二：教务 / OA / 门户打不开（DNS 重绑定保护）

### 2.1 症状

- 浏览器直接访问 http://10.1.88.84/ **能开**；
- 访问 http://jwc-publish2.jwc.nchu.edu.cn/ 显示**无法解析**；
- PC 上 curl 报 `Could not resolve host`；
- 路由器上 `nslookup <域名> 10.1.1.1` **能**解析；
- 手机浏览器显示 `DNS_PROBE_STARTED`。

### 2.2 证据

~~~sh
$ nslookup jwc-publish2.jwc.nchu.edu.cn 10.1.1.1
Address 1: 10.1.88.84            ← 校内私网 IPv4

$ nslookup newoa.nchu.edu.cn 10.1.1.1
Address 1: 10.1.89.5
Address 2: 240e:670:d00:81::89:5
~~~

~~~text
dnsmasq: possible DNS-rebind attack detected: jwc-publish2.jwc.nchu.edu.cn
dnsmasq: possible DNS-rebind attack detected: newoa.nchu.edu.cn
~~~

### 2.3 根因

这些域名解析到 **RFC1918 私网地址**（10.1.88.0/23、10.1.89.0/24）。dnsmasq 默认开启 **DNS 重绑定保护**：转发出去的公网域名如果收到私网地址应答，判定为可能的 DNS-rebind 攻击，**直接丢弃**。

所以：

- IP 直连不受影响（不经 DNS）；
- 路由器上的 nslookup 直接问 10.1.1.1，绕过 dnsmasq，所以能解析；
- 客户端走 dnsmasq → 被丢 → `Could not resolve host`。

### 2.4 修复

~~~sh
uci add_list dhcp.@dnsmasq[0].rebind_domain='nchu.edu.cn'
uci commit dhcp
/etc/init.d/dnsmasq restart
~~~

rebind_domain 对该域名**及其所有子域**生效，一次覆盖教务、OA、门户、SSO。

> 重启后 dnsmasq 启动时会打印 `DNS rebinding protection is active, will discard upstream RFC1918 responses!`，这是 **OpenWrt init 脚本的常规提示**，不是告警。

### 2.5 验证与后续链路

~~~sh
curl -sS -m 5 -o /dev/null -w 'passport=%{http_code}\n' \
     --resolve passport.nchu.edu.cn:443:10.1.89.3 https://passport.nchu.edu.cn/
# -> passport=200
~~~

新 OA 的登录链路是 newoa(http/80) --302--> https://passport.nchu.edu.cn/loging.aspx?...，两个域名都在白名单内，整条链路正常。

**教训**：`Connection refused` ≠ 网络不通，而是"主机在线、该端口没服务"。判断前先分清三类错误：

| 错误 | 含义 |
|---|---|
| Connection refused | 主机在线，端口无服务 |
| timeout | 包出去了没回来（路由 / 防火墙 / 上游丢弃） |
| Could not resolve | **DNS 层失败** |

---

## 3. 问题三：PC 上 baidu / bilibili 打不开，bing 正常

### 3.1 现象

| 测试 | 结果 |
|---|---|
| curl -4 https://www.baidu.com/ | 200 |
| curl -6 https://www.baidu.com/ | 超时 |
| curl -6 https://www.bing.com/ | Could not resolve host（**www.bing.com 没有 AAAA**） |

**一个解释覆盖全部**：PC 的 **IPv4 完好、IPv6 数据路径损坏**。浏览器优先 IPv6，双栈站点（百度/B站）卡死；bing 没有 AAAA，只能走 IPv4，所以能开。

### 3.2 抓包证据（最关键的发现）

同时抓 LAN 侧和 WAN 侧，PC 发起的同一连接：

~~~text
LAN 侧（br-lan）：
  SYN        PC -> 服务器      OK
  SYN-ACK    服务器 -> PC      OK
  ACK        PC -> 服务器      OK
  —— 19 秒，零个包 ——
  RST        PC -> 服务器  seq=467      ← 序列号前进了 466 字节

WAN 侧（pppoe-wan）：同样没有任何数据包
~~~

**RST 的 seq 前进了 466**，说明 curl 的 TLS ClientHello（466 字节）**已经交给 TCP 层发出**，但**网线上一个字节都没有**——包在 PC 内部、到达网卡之前就被吞掉了。

### 3.3 排除清单

| 猜测 | 排除依据 |
|---|---|
| 路由器丢包 | LAN 侧抓包就已经没有该数据包 |
| flow offloading | flow_offloading=0 |
| MSS 钳制吞包 | 钳制只匹配 SYN；且握手能完成 |
| conntrack 异常 | 握手包正常建立表项 |

### 3.4 嫌疑：客户端网络过滤驱动

PC 上并存的过滤组件：

~~~text
SangforPWEx   Running   Sangfor VPN Security Protect Service
SangforSP     Running   SangforSP
Capsa Packet Driver (INSECURE_NPCAP)      Enabled
Capsa Packet Driver (INSECURE_CAPSADRV)   Enabled
~~~

这类 NDIS 过滤驱动通常"IPv4 测得很足、IPv6 数据路径没覆盖"，表现正好是 ICMPv6 与握手正常、TCP 数据包消失。

### 3.5 处置

**短期（已采用）**：关闭 LAN 的 IPv6 分发，让客户端只走 IPv4。

~~~sh
uci set dhcp.lan.ra='disabled'
uci set dhcp.lan.dhcpv6='disabled'
uci commit dhcp
/etc/init.d/odhcpd restart
~~~

此时除 IPv6-only 的主站外，其他一切正常（主站由中继解决）。

**根治（可选）**：

~~~powershell
Set-Service SangforPWEx -StartupType Disabled
Set-Service SangforSP -StartupType Disabled
Restart-Computer
curl.exe -6 -v --max-time 10 https://www.baidu.com/ -o NUL   # 返回 200 才算修好
~~~

修好后可重新打开 RA：`uci set dhcp.lan.ra='server'; uci set dhcp.lan.dhcpv6='server'`。
路由器侧 NAT66 配置保留着（masq6 + 普通默认路由），随时可用。

---

## 4. 当前定稿的网络状态

~~~text
上游：PPPoE 认证（Route A wrapper + /etc/init.d/srun 自愈/对时闸门）
│
├─ IPv4 正常工作，NAT 到 10.31.x
├─ IPv6 WAN  ：路由器本机可用（240e:670:d01:1200:.../64，无 PD）
├─ IPv6 LAN  ：分发关闭（ra=disabled）—— 规避客户端驱动问题
├─ NAT66     ：masq6 + default dev pppoe-wan 保留但闲置，可随时启用
├─ www.nchu.edu.cn（IPv6-only）→ socat 中继 192.168.1.53
└─ 校内 10.1.x 系统 → dnsmasq rebind_domain='nchu.edu.cn' 放行
~~~

---

## 5. 排错命令速查

~~~sh
# DNS 层
nslookup <域名>              # 走 dnsmasq（客户端视角）
nslookup <域名> 10.1.1.1     # 直连学校 DNS（排除 dnsmasq 干扰）
logread | grep -i rebind

# 路由层
ip -6 route | grep '^default'
ip6tables -t nat -L POSTROUTING -n -v | grep -i masq

# 客户端可达性（区分三类错误）
curl -sS -m 5 -o /dev/null -w '%{http_code}\n' http://<ip>/
Test-NetConnection <ip> -Port 443

# 抓包对比（定位丢包发生在哪一跳）
tcpdump -i br-lan    -n 'ip6 and host <目标>'
tcpdump -i pppoe-wan -n 'ip6 and host <目标>'
~~~

---

## 6. 未完成 / 待验证

1. **PC 侧 IPv6 根因确认**（禁用深信服后重测）——确认后可恢复原生 IPv6；
2. 手机在恢复 RA 后是否能正常使用 IPv6；
3. 跨午夜 counter 回绕仍未实测；
4. 若学校以后下发 PD 前缀，可改用原生 IPv6 并关闭中继与 NAT66。
