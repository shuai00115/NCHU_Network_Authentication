# OpenWrt 实现下一步：从已验证的 Windows 方案到路由器

> **历史路线图 · 已更正**：本文写于 2026-11-21，保留当时对 Windows 抓包/实现路线的历史认识。文中的“固定 token、5 位 counter、counter_offset=411、固定 43 字节、our_name”等已被 [docs/09-windows-client-analysis-and-refactor.md](09-windows-client-analysis-and-refactor.md) 更正；请以 docs/09 和现行 README/package README 为准，不要把本文的旧公式、UCI 草案或 C 插件伪代码照抄进实现。

> 2026-11-21 状态：Windows 自带 PPPoE 已实测成功；服务器确认会校验 counter。详见 [04-windows-test-results.md](../captures/reports/04-windows-test-results.md)。  
> 现在可以停止 Windows 侧测试，进入路由器实现。

## 0. 你的路由器现状

- 型号：Redmi AX3000（ipq50xx/arm，arm_cortex-a7_neon-vfpv4）；
- OpenWrt 21.02.7，kernel 5.4.164；
- ppp 2.4.8，ppp-mod-pppoe 已安装；
- WAN：eth0，当前 proto=pppoe（Route A 已工作）；
- timezone 已改为 Asia/Shanghai / CST-8；
- **没有 /dev/rtc 设备**；
- 当前时间靠手机热点 wwan + NTP；
- overlay 剩余约 16.7MB，内存 184MB，足够装小插件。

先做手动 pppd 验证，见 [../router/manual-test/README.md](../router/manual-test/README.md)。  
在时间正确的当前窗口内测试，不要急着重启或永久切换到 PPPoE。

手动验证已经成功。Route A（pppd wrapper）实现见 [../router/route-a/README.md](../router/route-a/README.md)。

---

## 1. 已经确认的事实

### 1.1 用户名格式

~~~text
{S4}<counter:05x>\r\n<STATIC_TOKEN>@stu.nchu.edu.cn
~~~

- <code>{S4}</code>：固定；
- <code>counter</code>：5 位小写十六进制；
- <code>STATIC_TOKEN</code>：16 位固定 token；
- <code>\r\n</code>：真实 CRLF；
- 后缀：<code>@stu.nchu.edu.cn</code>。

### 1.2 counter

~~~text
counter = (本地 H*3600 + M*60 + S + 411) & 0xFFFFF
~~~

实测：

| 测试 | counter | 结果 |
|---|---:|---|
| 当前时间 | 12c1d（76829） | Success / IP 10.31.x.x |
| 固定值 | 00000 | E2531: User not found. |
| 旧值（21 分钟前） | 12288 | E2531: User not found. |

结论：**服务器校验 counter，必须用当前本地时间生成。**

### 1.3 Windows 能力

Windows 自带 PPPoE 能原样发送 43 字节、含 CRLF 的 Name。  
因此 pppd 侧只要能把同样的字符串设为 CHAP Name，协议层不需要改。

---

## 2. 路由器侧必须解决的两件事

### 2.1 设置 CHAP Name

pppd 的 <code>user</code> 选项从配置文件读取时，很难安全携带真实 CRLF。  
建议写一个很小的 C pppd 插件：

- 在 <code>plugin_init()</code> 中计算 counter；
- 拼接 <code>{S4}%05x\r\n&lt;token&gt;@realm</code>；
- 设置 pppd 的 <code>our_name</code>；
- CHAP-MD5、IPCP、IPv6CP 继续由 pppd 处理。

插件不做 PADI/PADO、LCP、CHAP 状态机。

### 2.2 拨号前有正确时间

这是比插件更关键的工程问题。  
服务器会拒绝旧 counter，所以 OpenWrt 必须在 pppd 启动前拿到正确的本地时间。

可选方案：

1. **硬件 RTC**：最优；检查 <code>/dev/rtc0</code>。
2. **fake-hwclock**：保存上次时间；重启后恢复。适合短时间重启，长时间断电会过期。
3. **Wi-Fi STA / USB 4G / 第二 WAN 先同步 NTP**：如果路由器有第二条上行，可以先取时再拨 PPPoE。
4. **手动在 LuCI 设置时间**：可作为兜底，但不自动化。
5. **GPS/DS3231 等 RTC 模块**：DIY 可靠方案。

如果路由器没有 RTC，也没有第二条上行，需要明确接受“断电太久后需要手动校时”的限制。

---

## 3. 建议的包结构

~~~text
router/route-a/
├── Makefile
├── src/
│   └── srun_name.c          # pppd 插件：设置 user（CHAP Name）
├── root/
│   ├── etc/config/srun      # token/realm/offset/enabled
│   ├── etc/init.d/srun      # 可选：时间检查/日志
│   └── usr/libexec/srun/    # 可选：诊断脚本
└── luci-app-srun/
    ├── Makefile
    ├── htdocs/.../view/srun/overview.js
    └── ucode/controller/srun.uc
~~~

### 3.1 UCI 配置草案

~~~uci
config srun 'main'
    option enabled '1'
    option interface 'wan'
    option token '...'
    option realm 'stu.nchu.edu.cn'
    option counter_offset '411'
    option wrap_midnight '1'
~~~

### 3.2 插件逻辑草案

~~~c
/* 伪代码 */
time_t now = time(NULL);
struct tm *tm = localtime(&now);
int sod = tm->tm_hour*3600 + tm->tm_min*60 + tm->tm_sec;
int counter = (sod + offset) % 86400;   /* 跨午夜策略待确认 */
snprintf(name, sizeof(name), "{S4}%05x\r\n%s@%s",
         counter, token, realm);
our_name = name;
~~~

跨午夜是否 <code>% 86400</code> 目前没有实测；先做成配置项，夜深时再校准。

---

## 4. 需要你提供的路由器信息

请在 OpenWrt SSH 中执行并回传：

~~~sh
cat /etc/openwrt_release
ubus call system board
uname -a
opkg list-installed | grep -E 'ppp|kmod-ppp|luci'
uci show network
uci show system
ip -d link
date
cat /proc/uptime
ls -l /dev/rtc* 2>/dev/null
df -h
free -m
~~~

另外说明：

- 路由器型号、SoC/架构；
- WAN 口是 <code>wan</code> 还是 <code>wan.100</code>；是否有 VLAN；
- 是否有 RTC；
- 路由器是否长期通电；
- 是否有 Wi-Fi STA、USB 4G 等第二上行可用于取时；
- 学校是否允许路由器接入/共享。

---

## 5. 建议的测试顺序

1. **先手动把路由器时间设对**，确认插件能发出正确 Name；
2. 抓 WAN 包，对比 CHAP Name 与 Windows 的 43 字节格式；
3. 认证成功后，再处理冷启动/NTP；
4. 最后做 LuCI、日志、重连、IPv6、DNS 测试。

不要在时间不对的情况下反复拨号，容易得到 E2531/691 并触发限制。

---

## 6. 安全

- token 和完整 Name 都是账号相关敏感信息；
- 不写入公开仓库、日志、截图；
- 只用于本人账号的合法接入；
- 不绕过计费、限速、配额或设备限制。
