# Redmi AX3000 / OpenWrt 手动 PPPoE 验证

目标：在不动 LuCI、不编译 C 插件的前提下，先验证 **pppd 2.4.8 能否把带 CRLF 的完整 Name 发给服务器**。

当前环境：

- Redmi AX3000，ipq50xx/arm，OpenWrt 21.02.7；
- ppp 2.4.8，ppp-mod-pppoe 已安装；
- WAN 是 eth0，目前 proto=dhcp；
- 没有 /dev/rtc*，时间是当前 DHCP WAN 通过 NTP 校准的；
- 系统 timezone 还是 UTC，必须改。

> 重要：一旦把 WAN 从 DHCP 改成 PPPoE，冷启动时可能没有网络给 NTP 对时；counter 需要当前时间，时间不对会认证失败。  
> 所以先用现在这段“时间正确”的窗口做手动测试，不要急着重启或永久切换 WAN。

---

## 0. 备份

~~~sh
cp /etc/config/network /root/network.bak
cp /etc/config/system /root/system.bak
~~~

---

## 1. 设置本地时区

现在是 UTC；counter 用的是**本地时间**，必须改成 Asia/Shanghai。

~~~sh
uci set system.@system[0].timezone='CST-8'
uci set system.@system[0].zonename='Asia/Shanghai'
uci commit system
/etc/init.d/system restart
date
~~~

应显示 <code>CST</code> 或 <code>+0800</code>，时间约比 UTC 快 8 小时。

---

## 2. 检查 pppd 和插件

~~~sh
which pppd
pppd --version
ls -l /usr/lib/pppd/2.4.8/
~~~

确认：

- <code>/usr/sbin/pppd</code> 存在；
- <code>/usr/lib/pppd/2.4.8/rp-pppoe.so</code> 存在。

如果路径不同，运行脚本时用 <code>PPPD=...</code> 或 <code>PLUGIN=...</code> 覆盖。

---

## 3. 准备 token 文件

从抓包的 CHAP Name 第二行取出 16 位 token；**不要发到聊天里**。

在路由器本地执行：

~~~sh
umask 077
cat > /etc/srun.token <<'EOF'
在这里粘贴你的16位token
EOF
chmod 600 /etc/srun.token
~~~

token 必须是 16 位小写十六进制。

---

## 4. 可选：抓包

如果装了 tcpdump：

~~~sh
which tcpdump
tcpdump -i eth0 -n -e -s0 -w /tmp/pppoe-manual.pcap 'ether proto 0x8863 or ether proto 0x8864'
~~~

在另一个 SSH 窗口运行；测试结束后 Ctrl+C，把 pcap 取回。

如果没装，也可以先只看 pppd debug 输出；失败时再装 tcpdump。

---

## 5. 运行手动测试

把 <code>manual-pppoe-test.sh</code> 传到路由器，例如 <code>/tmp/manual-pppoe-test.sh</code>：

~~~sh
chmod +x /tmp/manual-pppoe-test.sh
sh /tmp/manual-pppoe-test.sh
~~~

脚本会：

1. 计算当前 counter；
2. 构造完整 Name；
3. 停掉 wan/wan6；
4. 前台运行一次 pppd；
5. 退出时恢复 wan/wan6。

看到：

~~~text
counter  : xxxxx
name_len : 43 (must be 43)
~~~

确认长度 43 后输入校园网密码。

> 如果路由器没有 <code>stty</code>，脚本会退化为**明文显示密码**；这是 BusyBox 精简构建的限制。测试机本地操作即可，测试完清屏。

### 成功时应看到

pppd 日志里类似：

~~~text
CHAP authentication succeeded
local  IP address 10.31.x.x
remote IP address 10.31.0.1
primary DNS address 10.1.1.1
~~~

看到后按 Ctrl+C，脚本会恢复 WAN。

### 失败时：Network is down

如果 pppd 输出：

~~~text
error sending pppoe packet: Network is down
Timeout waiting for PADO packets
~~~

说明 <code>eth0</code> 被 **admin down** 了，不是 PPPoE 服务器的问题。  
<code>ifdown wan</code> 会把 WAN 设备置为 down；pppd 的 raw socket 需要接口是 UP。

更新后的脚本会在 pppd 之前执行：

~~~sh
ip link set eth0 up
~~~

并打印：

~~~text
link flags : ...
carrier    : 1
~~~

如果还不行，手动检查：

~~~sh
ip link show eth0
cat /sys/class/net/eth0/carrier
ip link set eth0 up
~~~

- 需要看到 <code>UP</code> 和 <code>LOWER_UP</code>；
- <code>carrier</code> 应为 1；
- 如果 <code>carrier</code> 是 0，说明网线/WAN 口物理链路没起来，换线或确认插在 WAN 口。

如果 <code>ip link set eth0 up</code> 报错，可以试：

~~~sh
ifconfig eth0 up
~~~

修复后重新运行脚本。

### 失败时

保存 pppd 输出和 pcap，重点看：

- pppd 是否发出 CHAP Response；
- Name 是否 43 字节、含 CRLF；
- 服务器返回什么；pppd 日志可能只写 <code>CHAP authentication failed</code>。

不要连续重试很多次。

## 5.1 pppd 日志在哪里看

手动脚本是**前台**运行 pppd，并且现在加了 <code>logfd 2</code>，所以日志会直接输出到当前 SSH 终端，运行脚本的窗口里就能看到。

如果你已经跑完、想找刚才的日志，有三个地方：

### 1. 当前终端

脚本没有退出时，pppd 的 <code>debug</code> 输出就在这个窗口；向上滚动即可。

### 2. OpenWrt 系统日志（推荐）

另开一个 SSH 窗口，先执行：

~~~sh
logread -f | grep -i ppp
~~~

然后再运行测试脚本。  
如果已经跑完，直接看最近日志：

~~~sh
logread | grep -i ppp
~~~

重点找：

~~~text
CHAP authentication succeeded
CHAP authentication failed
local  IP address ...
remote IP address ...
primary DNS address ...
~~~

### 3. 保存到文件

如果怕终端滚动丢失，可以这样运行：

~~~sh
sh /tmp/manual-pppoe-test.sh 2>&1 | tee /tmp/pppd-manual.log
~~~

密码提示仍会显示；pppd 的 stdout/stderr 会同时写入 <code>/tmp/pppd-manual.log</code>。

跑完后：

~~~sh
cat /tmp/pppd-manual.log
~~~

### 不要混淆

- <code>dmesg</code>：内核日志，通常没有 CHAP 认证结果；
- <code>ifstatus wan</code>：netifd 的接口状态，不是这次手动 pppd 的日志；
- <code>logread</code>：OpenWrt 的 syslog 环形缓冲，pppd 默认会写这里。

> 不要用 pppd 的 <code>dump</code> 选项，它可能把 PAP/CHAP 相关信息完整打印出来；测试用 <code>debug</code> 即可。

---

## 6. 如果手动测试成功

说明 pppd 能原样发送 CRLF，接下来才值得做自动集成：

- 方案 A：小 C pppd 插件设置 <code>our_name</code>；
- 方案 B：pppd wrapper/自定义 netifd proto，每次启动前生成 Name。

方案 A 更干净，但需要 OpenWrt SDK 编译 <code>arm_cortex-a7_neon-vfpv4</code> 的 .so 或 ipk。  
方案 B 不需要编译，但要小心替换/包装 pppd。

---

## 7. 时间问题

这台路由器没有 RTC，当前时间靠 DHCP WAN 的 NTP。  
一旦 WAN 变成 PPPoE：

- 冷启动时没有网络，无法 NTP；
- counter 会错，认证失败。

可选方案：

- fake-hwclock（短时间重启可用，长时间断电会过期）；
- 第二条上行（Wi-Fi STA / USB 4G / 家用上游）先对时；
- 局域网内的 NTP 源；
- 硬件 RTC；
- 手动校时。

先做手动测试，再决定时间方案。

---

## 8. 安全

- token、CHAP Name、pcap 都是敏感信息；
- 不要公开上传；
- 只用于本人账号的合法接入；
- 不要绕过计费、限速、配额或设备限制。
