# Route A：pppd wrapper 自动生成 Srun 用户名

适用：Redmi AX3000 / OpenWrt 21.02.7 / pppd 2.4.8。  
目标：不编译 C 插件，用一个包装脚本在每次 pppd 启动时生成当前 S4 Name。

已手动验证：

- pppd 2.4.8 能发送 43 字节、含 CRLF 的 Name；
- 服务器接受了路由器 MAC 和当前 counter；
- 所以 wrapper 方案可行。

---

## 1. 原理

<code>/lib/netifd/proto/ppp.sh</code> 会执行：

~~~text
/usr/sbin/pppd ... user "$username" password "$password" ...
~~~

我们把 <code>/usr/sbin/pppd</code> 换成 wrapper：

- 原 pppd 改名为 <code>/usr/sbin/pppd.real</code>；
- wrapper 检测到 PPPoE 时：
  - 读取 <code>/etc/srun.token</code>、realm、offset；
  - 用当前本地时间生成 counter 和完整 Name；
  - 从 UCI 读取 <code>network.wan.password</code>；
  - <code>exec pppd.real ... user "$NAME" password "$PASSWORD"</code>；
- 非 PPPoE 的 pppd 调用原样透传。

要求：

- <code>network.wan.username</code> 必须为空，避免 ppp.sh 自己传 user/password；
- 密码放在 <code>network.wan.password</code>，由 wrapper 读取；
- 时区必须是 Asia/Shanghai；
- 拨号前时间必须正确。

---

## 2. 文件

- <code>pppd-wrapper.sh</code>：安装成 <code>/usr/sbin/pppd</code>；
- <code>install.sh</code>：备份原 pppd 并安装 wrapper；
- 手动测试已验证 pppd/CHAP。

---

## 3. 安装

把本目录传到路由器：

~~~powershell
scp -r <repo>/router/route-a root@192.168.1.1:/root/
~~~

SSH 到路由器：

~~~sh
cd /root/route-a
sh install.sh
~~~

> **不要用 /tmp 作为长期位置**：/tmp 是 tmpfs，重启即失。
> 安装器会把整套文件（wrapper 源 + init 脚本 + 安装器本身）复制到 <code>/etc/srun/</code>，
> 所以装完之后 <code>/root/route-a</code> 和 <code>/tmp</code> 都可以删；
> 重装直接用 <code>sh /etc/srun/install.sh</code>。

它会：

- 备份 <code>/usr/sbin/pppd</code> 到 <code>/usr/sbin/pppd.real</code>；
- 安装 wrapper 到 <code>/usr/sbin/pppd</code>；
- **把整套安装器固化到 <code>/etc/srun/</code>**：<code>pppd-wrapper.sh</code>、<code>srun.init</code>、<code>install.sh</code>（持久化副本，固件升级覆盖后可自愈，也可随时重装）；
- 安装并启用 <code>/etc/init.d/srun</code>（自愈 + 对时闸门 + 拨号控制）；
- 创建 <code>/etc/srun.realm</code>（默认 <code>stu.nchu.edu.cn</code>）；
- 创建 <code>/etc/srun.offset</code>（默认 <code>411</code>）；
- 创建 <code>/etc/srun.enabled</code>；
- 如果 token 文件存在，chmod 600；
- 把 <code>network.wan.auto</code> 设为 <code>0</code>，由 init 脚本在对时完成后拨号
  （不想改就加参数：<code>sh install.sh --no-auto</code>）。

### 3.0 持久化到底靠什么（OpenWrt 存储模型）

| 路径 | 存储层 | 重启后 | sysupgrade（勾选保留配置） |
|---|---|---|---|
| <code>/tmp</code> | tmpfs（内存） | **消失** | 消失 |
| <code>/root</code> | overlay | 保留 | 保留 |
| <code>/etc/config</code>、<code>/etc/srun*</code> | overlay | 保留 | 保留 |
| <code>/etc/srun/</code>（本方案） | overlay | 保留 | 保留 |
| <code>/usr/sbin/pppd</code> | squashfs + overlay 覆盖 | 保留 | **被固件重置** |

所以持久化策略是：

1. **运行位置**在 <code>/usr/sbin/pppd</code>（必须，ppp.sh 只认这个路径）；
2. **源文件**放在 <code>/etc/srun/</code>（升级后仍存在）；
3. **开机时**由 <code>/etc/init.d/srun</code> 检查 <code>/usr/sbin/pppd</code> 是否还是 wrapper，
   不是就从 <code>/etc/srun/pppd-wrapper.sh</code> 自动重装。

这样即使固件升级把 <code>/usr/sbin/pppd</code> 还原成原版，开机后也会自动修回来。

### 3.1 为什么需要 /etc/init.d/srun

| 风险 | 没有守护脚本时 | 有守护脚本时 |
|---|---|---|
| 固件升级 / 重装 ppp 包 | <code>/usr/sbin/pppd</code> 被覆盖，认证静默失效 | 开机检测并自动重装 wrapper |
| 断电冷启动、无 RTC | 时间未同步就拨号 → E2531，且 keepalive 会疯狂重试 | 等时间到 2025 年以后再 <code>ifup wan</code> |
| <code>network.wan.auto='0'</code> | 开机不拨号 | 由脚本决定拨号时机 |

常用命令：

~~~sh
/etc/init.d/srun status     # wrapper / 时间 / 会话状态
/etc/init.d/srun heal       # 立即检查并修复 wrapper
/etc/init.d/srun restart    # 重新走"对时 -> 拨号"
logread | grep srun
~~~

### 3.2 两种拨号模式

| 模式 | 触发条件 | 行为 |
|---|---|---|
| **自动**（默认） | <code>/etc/srun.manual</code> 不存在 | 时间就绪后自动 <code>ifup wan</code> |
| **手动** | <code>/etc/srun.manual</code> 存在 | 只对时并写日志，提示你手动 <code>ifup wan</code> |

切换：

~~~sh
touch /etc/srun.manual      # 进入手动模式
rm -f /etc/srun.manual      # 回到自动模式
/etc/init.d/srun restart
~~~

> 手动模式适合"想先确认时间再亲自拨号"的场景，也方便在时间可能不准的
> 环境里避免触发连续的 E2531 重试。

token 文件应已从手动测试存在：

~~~sh
chmod 600 /etc/srun.token
cat /etc/srun.token
~~~

不要公开 token。

---

## 4. 确认时间正确

~~~sh
date
~~~

- 必须是 CST / +0800；
- 年份正确（2026）；
- 时间准确到分钟以内。

如果时间不对，先让手机热点/wwan 提供网络并同步 NTP：

~~~sh
/etc/init.d/sysntpd restart
sleep 5
date
~~~

时间不对时不要拨号，否则 wrapper 会拒绝（year < 2025）或服务器返回 E2531。

---

## 5. 配置 WAN 为 PPPoE

先备份：

~~~sh
cp /etc/config/network /root/network.bak
~~~

配置：

~~~sh
uci set network.wan.proto='pppoe'
uci set network.wan.device='eth0'
uci set network.wan.username=''
uci set network.wan.password='<password>'
uci set network.wan.ipv6='auto'
uci set network.wan.peerdns='1'
uci set network.wan.keepalive='10 3'
uci set network.wan.mtu='1492'
uci set network.wan6.disabled='1'
uci commit network
~~~

说明：

- username 必须为空；wrapper 会自己注入；
- password 保留在 UCI，wrapper 读取；
- wan6 禁用，IPv6 交给 PPPoE 的 IPv6CP；
- wwan（手机热点）保持不动，可用于 NTP/SSH。

---

## 6. 拨号

另开一个 SSH 看日志：

~~~sh
logread -f | grep -i ppp
~~~

然后：

~~~sh
ifup wan
~~~

观察：

~~~text
CHAP authentication succeeded
local  IP address 10.31.x.x
remote IP address 10.31.0.1
primary DNS address 10.1.1.1
~~~

wrapper 自己的日志：

~~~sh
cat /tmp/srun-pppd.log
~~~

应看到类似：

~~~text
2026-11-30 22:10:00 counter=134d0 name_len=43
~~~

说明每次 pppd 启动都生成了新 counter。

---

## 7. 验证

~~~sh
ifstatus wan
ip addr show ppp0
logread | grep -i ppp
~~~

成功后可测试：

~~~sh
ping -c 3 10.1.1.1
nslookup www.baidu.com 10.1.1.1
~~~

---

## 8. 如果失败

先看：

~~~sh
cat /tmp/srun-pppd.log
logread | grep -i ppp
~~~

常见：

- wrapper 日志没有新行：pppd 没有被调用，检查 ifup wan/proto；
- Name length 不对：token/realm 长度不对；
- system time is not synced：先对时；
- network.wan.password is empty：UCI 密码没设；
- CHAP Name 仍是空/占位：username 不为空，ppp.sh 传了旧 user；
- E2531：时间或 counter 不对，或 WAN 被并发占用；
- 没有 PADI：eth0 没 up 或物理链路。

不要连续重试；每次失败记录日志。

---

## 9. 回滚

~~~sh
mv /usr/sbin/pppd.real /usr/sbin/pppd
rm -f /etc/srun.enabled
cp /root/network.bak /etc/config/network
uci commit network
ifup wan
~~~

这会恢复原 pppd 和原 DHCP WAN。

---

## 10. 重要限制

- 固件升级/重装 ppp 包可能覆盖 <code>/usr/sbin/pppd</code>，需要重装 wrapper；
- 路由器没有 RTC；冷启动时间不对时认证会失败；
- 手机热点/NTP 必须在拨号前把时间校准；
- token、密码、pcap 都是敏感信息，不要公开；
- 只用于本人账号的合法接入，不绕过计费/限速/配额/设备限制。
