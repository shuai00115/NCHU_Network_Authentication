# Srun 校园网认证插件方案（ipk + LuCI 图形化）

> **文档定位**：从"能工作的 Route A wrapper"升级为**可分发的 OpenWrt 软件包**，
> 并提供 **Web 图形化后台**（LuCI）做配置、状态查看、诊断与拨号控制。
>
> **当前生产方案**（2026-12-06 已验证稳定）：
> Route A pppd wrapper + <code>/etc/init.d/srun</code>（自愈 + 对时闸门 + 手动/自动拨号）。
> 本方案**不得破坏**这套兜底，迁移必须可回滚。

---

## 0. 关键前提（先读完再动手）

| 事实 | 来源 | 影响 |
|---|---|---|
| pppd 2.4.8 的 CHAP Name 来自全局数组 <code>user</code>，**不是 our_name** | ppp 源码 + 手工实测 | C 插件必须写 <code>user</code> |
| 本固件**无 <code>ip6table_nat.ko</code>**、无 nft、无 kmod-jool | 实机验证 | 插件不要试图做 IPv6 NAT，沿用 socat 中继 |
| 路由器**无 RTC** | 实机 | 必须保留对时闸门 |
| <code>www.nchu.edu.cn</code> 只有 AAAA | 抓包 | 需要中继；插件负责管理中继清单 |
| 校内系统解析到 10.1.x | 抓包 | 需要 dnsmasq rebind_domain 白名单 |
| 固件升级会重置 <code>/usr</code> | 实测 | 运行期文件放 <code>/etc</code>，开机自愈 |

**结论**：插件要做的是**把已经验证的 shell 方案包化 + 图形化**，
而不是重新发明认证逻辑。

---

## 1. 目标与范围

### 1.1 MVP（必须实现）

1. **状态页**：认证状态、当前 counter、本地时间与偏差提示、WAN IP/DNS、在线时长；
2. **配置页**：token（写入文件，UI 不回显）、realm、offset、启用开关、自动/手动拨号、对时等待上限；
3. **操作**：立即拨号 / 断开 / 重拨；一键自愈（重装 wrapper）；
4. **诊断页**：查看最近日志、生成诊断包（复用 <code>collect-diag.sh</code>）、显示关键检查项（DNS/路由/NAT）；
5. **持久化**：<code>/etc/init.d/srun</code> 自愈 + 对时闸门保持不变；
6. **兼容开关**：<code>rebind_domain</code> 白名单、中继域名列表管理。

### 1.2 可选增强（P2）

- C pppd 插件 <code>srun-name.so</code>（替代 wrapper，不修改 <code>/usr/sbin/pppd</code>）；
- 认证历史/失败统计；
- counter 跨午夜策略的可配置化（<code>&amp; 0xFFFFF</code> vs <code>% 86400</code>）；
- 多 WAN/多账号。

### 1.3 明确不做

- 不实现 PPPoE/LCP/CHAP 状态机；
- 不绕过学校的计费、限速、配额、设备限制；
- 不自动抓包（pcap 含敏感信息）。

---

## 2. 总体架构

~~~text
┌─────────────────────────────────────────────┐
│ LuCI 前端  /www/luci-static/resources/view/srun/*.js │
│   - 状态 / 配置 / 诊断 三个页面              │
└───────────────┬─────────────────────────────┘
                │ fs.exec() 调用后端脚本，读 JSON
┌───────────────▼─────────────────────────────┐
│ 后端脚本  /usr/libexec/srun/*.sh            │
│   status.sh apply.sh dial.sh hangup.sh      │
│   diag.sh relay.sh                          │
└───────────────┬─────────────────────────────┘
        ┌───────┴────────┐
        ▼                ▼
/etc/config/srun    /etc/srun.*   (token/realm/offset/enabled/manual)
        │
        ▼
/etc/init.d/srun  ──►  wrapper(/usr/sbin/pppd) ──► pppd.real
        │
        └─► v6relay（socat）+ dnsmasq rebind/address
~~~

**设计原则**：前端只负责展示与调参，**所有状态判断都在 shell 脚本里**
（这些逻辑已经在生产环境验证过，不要再写一遍）。

---

## 3. 两个实施阶段（强烈建议分两期）

### 阶段 1：LuCI 应用（不编译，1~2 天出可用版本）

| 交付 | 说明 |
|---|---|
| <code>luci-app-srun</code> | 纯 JS 页面 + shell 后端 |
| 依赖 | <code>luci-base</code>、<code>socat</code>（可选） |
| 编译 | 不需要 SDK，可直接把文件 scp 到路由器验证，再打成 ipk |

**为什么先做这个**：C 插件需要 OpenWrt SDK + ppp 2.4.8 headers + ABI 匹配，
链路长、失败点多；而 LuCI 阶段可以**当天见效**，且不改变认证路径。

### 阶段 2：C pppd 插件（可选，需要 SDK）

| 交付 | 说明 |
|---|---|
| <code>kmod/usr/lib/pppd/2.4.8/srun-name.so</code> | 设置 <code>user</code> |
| 依赖 | <code>ppp</code>、与固件同版本的 ppp 源码/SDK |

收益：不替换 <code>/usr/sbin/pppd</code>，升级后无需自愈。
风险：ABI 不匹配会导致 pppd 直接起不来（需可随时回滚）。

---

## 4. 包与文件布局

~~~text
package/
├── srun-core/                 # 共用后端（阶段 1 就装）
│   ├── Makefile
│   └── files/
│       ├── etc/config/srun
│       ├── etc/init.d/srun                 # 现有脚本迁移进来
│       ├── etc/uci-defaults/90_srun
│       ├── usr/libexec/srun/
│       │   ├── status.sh
│       │   ├── apply.sh
│       │   ├── dial.sh
│       │   ├── hangup.sh
│       │   ├── diag.sh
│       │   ├── relay.sh
│       │   └── lib.sh                      # 公共函数：读写配置、日志
│       └── usr/share/srun/
│           ├── pppd-wrapper.sh             # 现有 wrapper
│           └── collect-diag.sh             # 现有诊断脚本
│
├── luci-app-srun/             # 阶段 1 前端
│   ├── Makefile
│   ├── htdocs/luci-static/resources/view/srun/
│   │   ├── status.js
│   │   ├── config.js
│   │   └── diag.js
│   ├── root/usr/share/luci/menu.d/luci-app-srun.json
│   └── root/usr/share/rpcd/acl.d/luci-app-srun.json
│
└── srun-pppd-plugin/          # 阶段 2（可选）
    ├── Makefile
    └── src/srun-name.c
~~~

---

## 5. UCI 配置 schema（<code>/etc/config/srun</code>）

~~~uci
config srun 'main'
	option enabled '1'               # 总开关
	option token_file '/etc/srun.token'
	option realm 'stu.nchu.edu.cn'
	option counter_offset '411'
	option autodial '0'              # 1=对时后自动拨号, 0=手动
	option wait_seconds '900'        # 对时最多等待
	option require_time '1'          # 时间未就绪是否禁止拨号
	option verify_name_length '1'    # Name 必须 43 字节
	option log_file '/tmp/srun-pppd.log'

config compat 'compat'
	option rebind_whitelist '1'      # 自动写 rebind_domain
	option relay_enabled '1'         # 启用 IPv4->IPv6 中继
	option relay_base_ip '192.168.1.53'
	list relay_domain 'www.nchu.edu.cn'
~~~

**迁移策略**：首次启动时 <code>uci-defaults</code> 从现有
<code>/etc/srun.token</code>、<code>/etc/srun.realm</code>、<code>/etc/srun.offset</code>、
<code>/etc/srun.enabled</code> 读取并填充，保证**平滑升级、不丢配置**。

---

## 6. 后端接口约定

所有脚本：只读 stdout 输出 JSON/纯文本，错误写 stderr 并返回非 0。

| 脚本 | 参数 | 输出（示例） |
|---|---|---|
| <code>status.sh</code> | — | 见下 |
| <code>apply.sh</code> | 从 UCI 读，无参数 | 生成 /etc/srun.*、重装 wrapper、重载服务 |
| <code>dial.sh</code> | — | 触发 <code>ifup wan</code> |
| <code>hangup.sh</code> | — | <code>ifdown wan</code> |
| <code>diag.sh</code> | — | 诊断文本（或 pcap 清单） |
| <code>relay.sh</code> | <code>apply|status</code> | 中继状态 |

<code>status.sh</code> 输出示例：

~~~json
{
  "enabled": true,
  "wrapper": { "installed": true, "real_exists": true, "mode": "manual" },
  "time": { "now": "2026-12-06 15:20:00 CST", "ok": true, "skew_hint": "" },
  "auth": { "counter": "14469", "name_len": 43, "last_attempt": "2026-12-06 15:19:12" },
  "wan": { "up": true, "ipv4": "10.31.0.79", "peer": "10.31.0.1", "dns": "10.1.1.1", "uptime": 914 },
  "ipv6": { "wan_gua": "240e:670:d01:1200:...", "lan_ra": "disabled", "nat66": "idle" },
  "compat": { "rebind_domain": "nchu.edu.cn", "relay": [ { "domain": "www.nchu.edu.cn", "ip": "192.168.1.53", "target": "240e:670:d00:81::1044:2", "listening": true } ] }
}
~~~

**为什么用 fs.exec 而不是 ubus**：不同 21.02 定制镜像的 ucode/lua 控制器支持不一致，
<code>fs.exec</code> + shell 是版本无关的最小公共面。

---

## 7. LuCI 前端

### 7.1 菜单

~~~json
{
  "admin/services/srun": {
    "title": "Srun 校园网认证",
    "order": 60,
    "action": { "type": "view", "path": "srun/status" },
    "depends": { "acl": [ "luci-app-srun" ] }
  },
  "admin/services/srun/status": { "title": "状态", ... },
  "admin/services/srun/config": { "title": "配置", ... },
  "admin/services/srun/diag":   { "title": "诊断", ... }
}
~~~

### 7.2 状态页要素

- 认证状态灯（已连接 / 拨号中 / 未认证 / 对时等待中）；
- **counter 与本地时间并排显示**（counter 是时间派生量，最容易排错）；
- WAN IPv4 / 对端 / DNS / 在线时长；
- IPv6 概要（WAN 地址、LAN RA 是否关闭、NAT66 闲置）；
- 快捷按钮：立即拨号、断开、重拨、一键自愈；
- 最近 5 条 srun 日志。

### 7.3 配置页要素

- token：**只允许写入，不回显**；输入框留空表示"不修改"；保存后 <code>chmod 600</code>；
- realm / offset / 自动或手动拨号 / 等待上限；
- 兼容开关：rebind 白名单、中继启用与域名列表（可增删）；
- 保存后自动执行 <code>apply.sh</code>，并提示"是否需要重新拨号"。

### 7.4 诊断页要素

- 一键跑检查项：DNS 解析、<code>ip -6 route</code>、NAT 规则、中继监听、wrapper 完整性；
- 每项给出 <code>ok / warn / fail</code> 与**修复建议**（直接对应 docs/06 的坑）；
- 生成诊断包（脱敏：不含 token、不含密码）。

---

## 8. 阶段 2：C pppd 插件（可选）

### 8.1 核心事实（别写错）

pppd 2.4.8 中：

- <code>char user[MAXNAMELEN]</code>：**本机向对端认证时使用的名字** → CHAP Name 取这个；
- <code>our_name</code>：用于**认证对端**的本地名字，不是 CHAP Name。

所以：

~~~c
snprintf(user, sizeof(user), "%s", full_name);
~~~

**不是** <code>our_name</code>。手工测试已证明 <code>user</code> 选项能发送 43 字节含 CRLF 的 Name。

### 8.2 时序风险（重要）

如果只写 <code>plugin_init()</code>，而 ppp.sh 在命令行里又传了
<code>user &lt;占位符&gt;</code>，**后解析的选项会覆盖插件的值**。

两种稳妥写法（都需在真机验证）：

**做法 A：依赖参数顺序**（简单但脆弱）
<code>pppd_options</code> 里把 <code>plugin srun-name.so</code> 放在最后。

**做法 B：用 phasechange 通知器**（推荐）

~~~c
static void srun_phase(void *arg)
{
	int p = *(int *)arg;
	if (p == PHASE_ESTABLISH)
		build_and_set_user();   /* 此时所有选项已解析完 */
}

void plugin_init(void)
{
	pppd_version = 0;   /* 由 pppd_version[] = VERSION 提供，见下 */
	add_notifier(&phasechange, srun_phase, NULL);
}
~~~

> 注意：必须声明 <code>char pppd_version[] = VERSION;</code>，否则 ABI 检查失败。

### 8.3 代码骨架

~~~c
#include <pppd/pppd.h>
#include <pppd/fsm.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

char pppd_version[] = VERSION;

static int read_trim(const char *path, char *buf, size_t len)
{
	FILE *f = fopen(path, "r");
	if (!f) return -1;
	if (!fgets(buf, len, f)) { fclose(f); return -1; }
	fclose(f);
	size_t n = strlen(buf);
	while (n > 0 && (buf[n-1] == '\n' || buf[n-1] == '\r')) buf[--n] = 0;
	return 0;
}

static int valid_token(const char *s)
{
	size_t n = strlen(s), i;
	if (n != 16) return 0;
	for (i = 0; i < n; i++)
		if (!((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f')))
			return 0;
	return 1;
}

static void build_and_set_user(void)
{
	char token[64] = {0}, realm[128] = {0}, off_s[32] = {0}, name[MAXNAMELEN];
	int offset = 411, sod, counter, n;
	time_t now;
	struct tm *tm;

	if (read_trim("/etc/srun.token", token, sizeof(token)) < 0 || !valid_token(token)) {
		error("srun: invalid /etc/srun.token\n");
		return;
	}
	if (read_trim("/etc/srun.realm", realm, sizeof(realm)) < 0 || !realm[0])
		snprintf(realm, sizeof(realm), "%s", "stu.nchu.edu.cn");
	if (read_trim("/etc/srun.offset", off_s, sizeof(off_s)) == 0)
		offset = atoi(off_s);

	now = time(NULL);
	tm = localtime(&now);
	if (!tm || tm->tm_year + 1900 < 2025) {
		error("srun: system time is not synced\n");
		return;
	}

	sod = tm->tm_hour * 3600 + tm->tm_min * 60 + tm->tm_sec;
	counter = (sod + offset) & 0xFFFFF;

	n = snprintf(name, sizeof(name), "{S4}%05x\r\n%s@%s", counter, token, realm);
	if (n != 43) {
		error("srun: unexpected Name length %d\n", n);
		return;
	}

	snprintf(user, sizeof(user), "%s", name);
	info("srun: counter=%05x name_len=%d\n", counter, n);
}

static void srun_phase(void *arg)
{
	if (*(int *)arg == PHASE_ESTABLISH)
		build_and_set_user();
}

void plugin_init(void)
{
	add_notifier(&phasechange, srun_phase, NULL);
	info("srun: plugin loaded\n");
}
~~~

### 8.4 编译

- 需要与固件**同版本的 ppp 2.4.8 源码/头文件**（<code>pppd/pppd.h</code>、<code>pppd/fsm.h</code>）；
- OpenWrt SDK（目标 <code>ipq50xx/arm</code>，<code>arm_cortex-a7_neon-vfpv4</code>，musl）；
- <code>-fPIC -shared</code> 产出 <code>srun-name.so</code>；
- 安装路径：<code>/usr/lib/pppd/2.4.8/srun-name.so</code>；
- **ABI 必须匹配**：<code>pppd_version[] = VERSION</code>，否则 pppd 拒绝加载。

### 8.5 启用方式（迁移自 wrapper）

~~~sh
# 恢复原版 pppd
mv /usr/sbin/pppd.real /usr/sbin/pppd
rm -f /etc/srun.enabled

uci set network.wan.username='srun'          # 占位符，让 ppp.sh 传 password
uci set network.wan.pppd_options='plugin /usr/lib/pppd/2.4.8/srun-name.so'
uci commit network
ifup wan
~~~

---

## 9. 迁移与回滚

### 9.1 迁移顺序（必须）

1. 备份：<code>cp /etc/config/network /root/network.bak</code>，保留 <code>/etc/srun/*</code>；
2. 安装 <code>srun-core</code>（只加文件，不改认证路径）；
3. 打开 LuCI 页面确认状态读取正确；
4. 再决定是否上阶段 2 插件。

### 9.2 回滚

~~~sh
# 阶段 2 回滚到 wrapper
mv /usr/sbin/pppd.real /usr/sbin/pppd 2>/dev/null
cp /usr/share/srun/pppd-wrapper.sh /usr/sbin/pppd
touch /etc/srun.enabled
uci delete network.wan.pppd_options
uci commit network
/etc/init.d/srun restart
~~~

**验收标准**：回滚后 5 分钟内能重新认证成功。

---

## 10. 安全要求

1. token、密码**永不写入日志、永不在 UI 回显**；
2. <code>/etc/srun.token</code> 必须 <code>chmod 600</code>；
3. 诊断包脱敏后再允许下载；
4. LuCI ACL 只放行 <code>srun</code> 相关的 <code>fs.exec</code> 白名单命令（不要给 root shell）；
5. 日志里的 CHAP Name 只记长度与 counter，**不记完整串**。

---

## 11. 测试清单（含验收标准）

- [ ] 全新安装（无 <code>/etc/srun.*</code>）→ 能引导填 token 并成功认证
- [ ] 已有配置升级 → 自动导入，**零配置迁移**
- [ ] 手动模式：重启后只提示不拨号
- [ ] 自动模式：重启后对时完成自动拨号
- [ ] 故意破坏 <code>/usr/sbin/pppd</code> → 开机自愈成功
- [ ] 断网重连：keepalive 恢复后状态页正确反映
- [ ] counter 与本地时间一致性校验（偏差 &gt; 2 分钟给出警告）
- [ ] UI 中 token 不可回显、不可见
- [ ] 诊断页能识别出：DNS 重绑定、NAT 规则缺失、中继未监听、wrapper 被覆盖
- [ ] 回滚到 wrapper 后仍可认证

---

## 12. 风险登记

| 风险 | 影响 | 缓解 |
|---|---|---|
| C 插件 ABI 不匹配 | pppd 起不来，直接断网 | 保留 wrapper + 一键回滚 |
| LuCI 版本差异（ucode/lua） | 页面不显示 | 用 <code>fs.exec</code> + shell，不依赖控制器 |
| token 泄露 | 账号安全 | 只写不读、ACL 最小化 |
| 升级固件重置 /usr | 服务失效 | /etc 副本 + 自愈（现有机制） |
| 学校策略变化 | 认证失效 | 诊断页给出明确失败原因 |

---

## 13. 下一步需要提供的信息

新开对话做开发时，请先提供这些（**不用发密码/token 明文**）：

### 13.1 环境

~~~sh
cat /etc/openwrt_release
ubus call system board
opkg list-installed | grep -E 'luci|ucode|socat|ppp'
ls /usr/lib/lua/luci 2>/dev/null && echo "lua-luCI 存在"
ls /www/luci-static/resources/view 2>/dev/null | head
uci show network | sed "s/password='[^']*'/password='<redacted>'/"
uci show dhcp | grep -E 'rebind|ra=|dhcpv6'
~~~

### 13.2 开发方式

1. 有没有 **OpenWrt SDK / 交叉编译环境**？（决定阶段 2 是否可行）
2. 能否提供一台**可以随便折腾的测试路由**？（不要在主路由上装未验证的 ipk）
3. 打包目标是 **ipk** 还是"直接放文件"就够？
4. LuCI 界面语言：中文 / 中英双语？

### 13.3 功能取舍

1. MVP 五项里有没有要砍的？特别是"诊断页"工作量最大；
2. 中继域名列表要不要在 UI 里管理（还是先固定一条）？
3. 需不需要"多账号/多 WAN"？
4. token 输入方式：网页填写 / 只允许上传文件 / 两者都要？

### 13.4 既有资产

1. 当前 <code>/etc/init.d/srun</code> 与本仓库 <code>router/route-a/srun.init</code> 的差异；
2. 当前 <code>/etc/srun.*</code> 文件清单（不要内容）；
3. 是否已经装过第三方插件（避免冲突）。

---

## 14. 参考资料

- [README](../README.md) — 项目总览与当前状态
- [docs/03-openwrt-roadmap.md](03-openwrt-roadmap.md) — 早期路线图（部分已被实现超越）
- [docs/04-ipv6-only-site-fix.md](04-ipv6-only-site-fix.md) — IPv6-only 站点专项
- [docs/05-campus-services-troubleshooting.md](05-campus-services-troubleshooting.md) — 校园服务兼容排查
- [docs/06-pitfalls.md](06-pitfalls.md) — 踩坑记录与排错方法论
- [router/route-a/README.md](../router/route-a/README.md) — 当前生产方案
- [router/v6relay/README.md](../router/v6relay/README.md) — 中继自动化
