# 校园主站访问问题与早期中继方案（历史记录）

> 历史记录。2026-12-26 宿舍网实测官网可通过 IPv4 直接访问，下面的 IPv6-only 判断不适用于这次测试环境。请按[新版说明](../../guides/dns-migration.md)排查和升级。

> 结论（2026-12-05 定位并验证）：**不是 MTU、不是 DNS、不是学校风控**。
> `www.nchu.edu.cn` 只有 AAAA 记录（IPv6-only），而 LAN 客户端拿到的 IPv6 地址是 ULA，
> 路由器上又只有一条**带源地址条件**的 IPv6 默认路由，导致内网发出的 IPv6 包在路由器上
> 直接"无路由"，浏览器报 `ERR_ADDRESS_UNREACHABLE`。
>
> 而本机固件（`5.4-qsdk` 厂商定制）**内核里没有 `ip6table_nat.ko`、没有 nftables、
> 也没有 kmod-jool**，所以"给内网做 NAT66"这条路在本机上走不通。实际可用的方案见第 5 节。

---

## 1. 症状

- 路由器认证成功、上网正常；
- 内网设备打开 `https://www.nchu.edu.cn/` → **ERR_ADDRESS_UNREACHABLE**；
- `web.nchu.edu.cn` 等子域正常；
- 路由器本机 `curl https://www.nchu.edu.cn/` → **200 OK**。

---

## 2. 证据链

### 2.1 主站没有 A 记录

```text
$ nslookup www.nchu.edu.cn
*** Can't find www.nchu.edu.cn: No answer
www.nchu.edu.cn  canonical name = webcluster.device.nchu.edu.cn
Address 1: 2001:250:6c0c:81::1044:2     # CERNET
Address 2: 240e:670:d00:81::1044:2      # 电信
Address 3: 2408:864c:607:81::1044:2     # 联通
Address 4: 2409:8738:cff:81::1044:2     # 移动
```

四个全是 IPv6，一个 IPv4 都没有。而子域有 A 记录：

```text
$ nslookup web.nchu.edu.cn
Address 1: 210.35.32.11                 # ← IPv4 存在，所以子域能开
```

### 2.2 路由器本机 IPv6 通

```text
$ curl https://www.nchu.edu.cn/
code=200 remote_ip=240e:670:d00:81::1044:2 tls=0.173971s
```

原因：pppoe-wan 上有全局地址 `240e:670:d01:1200:xxxx:xxxx:xxxx:xxxx/64`（已脱敏）。

### 2.3 内网只有 ULA，且没有普通 IPv6 默认路由

```text
br-lan:   inet6 fdb6:b0a5:755f::1/60        # 只有 ULA
ifstatus: "ipv6-prefix": [ ]                # 运营商/学校没下发 PD 前缀

ip -6 route:
default from 240e:670:d01:1200::/64 via fe80::... dev pppoe-wan
```

**只有这一条默认路由，而且带 `from 240e:670:d01:1200::/64`。**
内网设备源地址是 `fdb6:...`，不匹配 → 没有可用默认路由 → 内核回"no route"
→ 客户端 `connect()` 得到 ENETUNREACH → Chrome 报 **ERR_ADDRESS_UNREACHABLE**。

### 2.4 旁证

```text
ip6tables -t mangle -L -n -v
:FORWARD ACCEPT [0:0]                       # IPv6 转发计数恒为 0
```

---

## 3. 为什么"关掉 IPv6"不是解法

主站没有 A 记录，关掉 IPv6 后浏览器连地址都拿不到，站点会**彻底无法访问**。

---

## 4. 本机固件能力约束（决定性）

```text
$ ls /lib/modules/$(uname -r)/ | grep -iE 'ip6table|nf_nat'
ip6table_filter.ko
ip6table_mangle.ko
nf_nat.ko                     ← 只有 IPv4 在用，IPv6 的 NAT 表模块缺失
                              ← (没有 ip6table_nat.ko)

$ ls /lib/modules/$(uname -r)/ | grep -i nft
（空）

$ opkg list | grep -iE 'nat6|nftables|jool'
nftables-json / nftables-nojson   ← 只有用户态工具，没有 kmod
jool-tools                        ← 只有用户态工具，没有 kmod-jool
（没有 kmod-ipt-nat6）
```

结论：

| 方案 | 需要什么 | 本机 |
|---|---|---|
| iptables NAT66（`option masq6`） | `ip6table_nat.ko` | ❌ 缺 |
| nftables NAT66 | `nft_nat.ko` + `kmod-nft-*` | ❌ 全缺 |
| Jool / kmod-jool | `kmod-jool` | ❌ feed 无 |
| TAYGA | 用户态，但只能映射固定前缀 | ⚠️ 理论上可装，实测不适用 |

**内核层面不具备 IPv6 NAT 能力，装包无法解决。**

---

## 5. 方案 A：userspace TCP 中继（当前可用）

路由器有 IPv6、内网没有；那就让路由器"用 IPv6 取、用 IPv4 回"。

### 5.1 安装 socat

```sh
opkg update
opkg install socat          # ← 直接装，不要用 "opkg list | grep -q socat" 判断
command -v socat
```

> **踩过的坑**：`opkg list` 列的是"feed 里有、可安装"的包，不是"已安装"的包。
> `opkg list | grep -q socat || opkg install socat` 会命中可安装项而跳过安装，
> 结果 socat 并没装。判断是否已安装要用 `opkg list-installed` 或 `command -v`。

### 5.2 加一个专用 LAN 别名地址

```sh
uci set network.v6relay=interface
uci set network.v6relay.proto='static'
uci set network.v6relay.device='br-lan'
uci set network.v6relay.ipaddr='192.168.1.53'
uci set network.v6relay.netmask='255.255.255.255'
uci commit network
/etc/init.d/network reload
ip addr show br-lan | grep 192.168.1.53
```

> 用 `.53` 而不是 `.1`，是为了避开 LuCI 的 80/443。DHCP 池是 100–249，`.53` 不冲突。

### 5.3 起中继并验证

```sh
socat TCP4-LISTEN:443,bind=192.168.1.53,fork,reuseaddr TCP6:www.nchu.edu.cn:443 &
socat TCP4-LISTEN:80,bind=192.168.1.53,fork,reuseaddr TCP6:www.nchu.edu.cn:80 &

curl -sS -o /dev/null -w 'relay code=%{http_code}\n' \
    --resolve www.nchu.edu.cn:443:192.168.1.53 https://www.nchu.edu.cn/
```

`code=200` 表示中继链路通。

### 5.4 让内网解析到中继

```sh
uci add_list dhcp.@dnsmasq[0].address='/www.nchu.edu.cn/192.168.1.53'
uci commit dhcp && /etc/init.d/dnsmasq restart
nslookup www.nchu.edu.cn          # 应返回 192.168.1.53
```

这一步同时会让该域名的 AAAA 查询返回空，把客户端强制到 IPv4 上。

### 5.5 持久化

见 `router/diagnostics/v6relay.init`（或第 5.5 节的 init 脚本）。

局限：**按域名逐个加**，IPv6-only 的其他校内站点需要同样再加一条。

---

## 6. 方案 B：把 WAN 的 /64 搬到 LAN（原生，待验证）

如果学校 BRAS 把整段 `240e:670:d01:1200::/64` 都路由给这个 PPP 会话，内网可以直接用，
不需要 NAT。

```sh
ip -6 addr add 240e:670:d01:1200::1/64 dev br-lan
/etc/init.d/dnsmasq restart
```

客户端应拿到 `240e:670:d01:1200:xxxx`。成功则持久化：

```sh
uci add_list network.lan.ip6addr='240e:670:d01:1200::1/64'
uci commit network
```

失败立刻回退（回调后客户端地址会因 RA 生命周期残留一段时间）：

```sh
ip -6 addr del 240e:670:d01:1200::1/64 dev br-lan
```

---

## 7. 方案 C：换 fw4/nftables 固件（长期）

OpenWrt 22.03+ 用 fw4 + nftables，IPv6 NAT 只依赖 `nf_nat`，`option masq6 '1'` 即可工作。
涉及刷机风险，需要单独评估。

---

## 8. 已经排除的路

| 试过 | 结果 |
|---|---|
| 主站 IPv4 入口（`--resolve ... 210.35.32.11`） | **404**，TLS 正常但那台机器不服务 www |
| `opkg install kmod-ipt-nat6` | 包不存在 |
| nftables NAT66 | 无内核模块 |
| Jool | 无 kmod-jool |
| 关掉 LAN IPv6 | 主站彻底不可达，不可行 |

---

## 9. 顺带发现

- **PPP MTU 只有 1484**：`network.wan.mtu='1492'` 被套到 eth0 上，pppd 减 8 得 1484，
  日志持续报警。修法：`uci delete network.wan.mtu; uci commit network; ifup wan`。
- **dnsmasq 拦截深澜门户域名**：
  `possible DNS-rebind attack detected: srunwebserver.device.nchu.edu.cn`。
  放行：`uci add_list dhcp.@dnsmasq[0].rebind_domain='nchu.edu.cn'`。
- **认证重试风暴**：22:57–23:01 出现 30+ 次
  `Couldn't attach to PPP unit 0: Socket not connected`（不是认证失败），23:01:29 自愈。
