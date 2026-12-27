# v6relay：把 IPv6-only 校内站点代理成 IPv4（已归档）

> **归档历史方案**：本目录只作历史资料，脚本和说明不是当前插件组件，也不会进入正式 IPK。请勿在当前路由器上执行；尤其是 `v6relay-apply.sh` 和下方示例包含 `killall socat` 等命令，仅作历史保留。官网已验证可用 IPv4 直连，当前插件不再使用中继，见[升级说明](../../docs/guides/dns-migration.md)。

用于解决「学校部分站点只有 AAAA 记录，而客户端没有可用的 IPv6」的问题，
**不依赖客户端支持 IPv6**。

## 原理

```text
客户端 (IPv4)
   └─> dnsmasq: <域名> -> 192.168.1.2xx
        └─> socat 监听 192.168.1.2xx:80/443
             └─> [AAAA] 真实 IPv6 地址
```

每个域名一个专用 LAN IP，避免 443 端口冲突；客户端看到的是标准 IPv4 站点，
TLS 证书按域名校验，浏览器不会报警。

## 部署

```sh
opkg update && opkg install socat

mkdir -p /usr/bin
# 把 v6relay-apply.sh 放到 /usr/bin/
chmod +x /usr/bin/v6relay-apply.sh

# 域名列表
cat > /etc/v6relay.domains   # 见 domains.example

# DHCP 池让出一段给中继专用（100~199），200~249 留给中继
uci set dhcp.lan.limit='100'
uci commit dhcp
/etc/init.d/dnsmasq restart

/usr/bin/v6relay-apply.sh
/usr/bin/v6relay-apply.sh --status
```

## 开机自启

```sh
cat > /etc/init.d/v6relay <<'EOF'
#!/bin/sh /etc/rc.common
START=99
STOP=10
start() { /usr/bin/v6relay-apply.sh; }
stop()  { killall socat 2>/dev/null; }
EOF
chmod +x /etc/init.d/v6relay
/etc/init.d/v6relay enable
```

## 验证

```sh
nslookup www.nchu.edu.cn            # 应返回 192.168.1.200
curl -sS -o /dev/null -w '%{http_code}\n' --resolve www.nchu.edu.cn:443:192.168.1.200 https://www.nchu.edu.cn/
```

## 注意

- 只能代理 **TCP**（80/443）；纯 UDP 服务不适用；
- 依赖学校 DNS 能返回 AAAA，重启后重新解析；
- 如果某个域名其实有正常 A 记录，**不要**加进来；
- 迁移前先清掉旧的手工配置（`address=/www.nchu.edu.cn/192.168.1.53`、`.53` 别名、旧 socat 进程）。
