# 问题诊断（diagnostics）

用于排查两个上线后发现的症状：

1. **能上外网，但学校主站打不开**（部分子站正常）；
2. **学校认证平台的流量统计一直是 0 byte**。

本目录的脚本不含凭据；采集脚本不读取 `/etc/srun.account` 或旧 token，uci network 输出中的密码会打码。直接采集的 logread 原文仍可能含旧 CHAP Name，公开前请用 `/usr/libexec/srun/diag.sh --bundle` 的二次脱敏或自行检查。

---

## 1. 在路由器上采集

~~~sh
# 建议先装 curl，诊断能力明显更好
opkg update && opkg install curl

cd /tmp
scp -r 你的电脑:.../router/diagnostics /tmp/
# 或者直接把 collect-diag.sh 传进去
SITE1=www.你的学校域名 SITE2=web.你的学校域名 sh /tmp/collect-diag.sh
~~~

输出文件：`/tmp/srun-diag-<时间戳>.txt`。

拷出：

~~~sh
scp root@192.168.1.1:/tmp/srun-diag-*.txt .
~~~

> 5 秒流量采样那一段执行时，请**同时用 LAN 客户端刷新网页**，否则增量是 0 看不出东西。

---

## 2. 在 PC 上做对照实验（比任何抓包都关键）

Windows 里逐条执行，把**完整输出**留下：

~~~powershell
# 1. 解析结果（主站 vs 子站，是否指向校内网段）
nslookup www.你的学校域名
nslookup web.你的学校域名

# 2. 按名字和按 IP 各测一次
ping www.你的学校域名
curl.exe -v --max-time 20 https://www.你的学校域名/ -o NUL

# 3. PMTU 探测：1464 应通，1465 应不通（PPPoE MTU=1492）
ping -f -l 1464 www.你的学校域名
ping -f -l 1465 www.你的学校域名
~~~

浏览器侧：

- 打开 DevTools → Network → 勾 Disable cache → 复现故障 → 右键 Export HAR；
- 记下失败时的**确切错误**：`ERR_CONNECTION_TIMED_OUT` / `ERR_CONNECTION_RESET` / `ERR_EMPTY_RESPONSE` / `ERR_SSL_PROTOCOL_ERROR` / 一直转圈。这四个错误指向完全不同的原因；
- 试一次关闭 QUIC：`chrome://flags/#enable-quic` → Disabled，重启浏览器再试。

---

## 3. 六组决定性实验

| # | 做法 | 能排除什么 |
|---|---|---|
| E1 | **PC 用 Windows 自带 PPPoE 直拨**（不经路由器）访问主站 | 能 → 路由器 NAT/转发特有问题；不能 → 学校侧对 PPPoE 会话的限制 |
| E2 | 路由器 shell 里 `curl` 主站 | 能 → 问题在转发路径（MTU/MSS/IPv6）；不能 → 上游/策略问题 |
| E3 | 用解析出的 IP + `Host:` 头访问（绕过 DNS） | 能 → DNS/解析差异；不能 → 传输层或策略 |
| E4 | 把 ppp0 MTU 临时降到 1400 再试 | 能 → 典型 MSS/MTU 问题 |
| E5 | 临时关 LAN 的 IPv6 RA（`uci set dhcp.lan.ra='disabled'; uci commit dhcp; /etc/init.d/odhcpd restart`）再试 | 能 → IPv6 半通（设备优先 v6 卡住） |
| E6 | 手机用 4G 蜂窝数据访问主站 | 也不能 → 主站自身/地区策略，与校园网无关 |

第 2 问（流量 0）的关键对照：

| # | 做法 | 结论 |
|---|---|---|
| S1 | 认证平台页面截图（账号打码，保留字段名、在线状态、数值、刷新时间） | 显示"在线"但流量 0 → 记账归属问题；显示"不在线" → 会话归属/解析问题 |
| S2 | **Windows 直拨 PPPoE 后**，看平台流量是否增长 | 仍不增长 → 平台本来就不统计 PPPoE 会话（不是你的问题）；会增长 → 路由器会话与客户端会话有差异 |
| S3 | 采集脚本里的 ppp0 5 秒增量 | 增长 → 流量确实在走，平台侧口径问题 |

---

## 4. 要回传的东西

1. `srun-diag-*.txt`（路由器采集）；
2. PC 侧第 2 节的完整输出；
3. 浏览器 HAR 或失败截图（含确切错误码）；
4. 认证平台截图（脱敏）；
5. 两个站点的真实域名（诊断 DNS 必须知道；若不便公开，可在本地自行对照 `nslookup` 结果说明）。
