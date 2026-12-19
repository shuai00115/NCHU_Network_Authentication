# Windows 上网认证客户端逆向分析与重构建议


> **实现状态更新（2026-12-18，重构后）**：本分析仍是对比依据与黄金向量的权威来源；文中“当前实现仍是 token/offset/%05x/43 字节”的描述是**重构前基线**。后续 P0/P1 已按本文 §5 落地：共享 codec、account+identity、显式迁移/回滚和动态长度；最新实现/测试结果见 [README.md](../README.md) 与 [package/README.md](../package/README.md)。用户现场反馈新模型已正常使用；低位 counter 窗口（01:01:25～18:05:24）、教师/其他身份等边界仍待用户专门复验。

> 分析日期：2026-12-18  
> 分析对象：`C:\Users\shuai\Downloads\上网认证客户端20251016.exe`  
> 客户端产品版本：2.1.4（`srun4-portal-pppoe`）  
> 配套提示词：[10-refactor-prompt.md](10-refactor-prompt.md)

> **重要：本文更正了仓库此前对 Srun CHAP 用户名的判断。**  
> 旧文档把 CHAP Name 中的 16 位十六进制称为“固定 token”，把 `411` 称为协议常量或需要手工校准的 `counter_offset`。对客户端原生 DLL 的分析表明：这两者都是由**原始账号本地部分**推导出来的，不能跨账号复用。本文是协议结论的优先依据；重构后的现行实现与文档同步状态见 [README.md](../README.md)；旧 README、抓包报告、C 插件计划中的相关段落属于历史记录（已加更正标注）。

---

## 0. 摘要

1. **底层认证方向不变**：客户端使用 Windows 系统 PPPoE ＋ CHAP-MD5，项目继续使用 `pppd + rp-pppoe.so` 是正确路线，不需要重写 PPPoE 协议栈。
2. **账号不是固定 token**：真正的用户名生成函数是 `SrunClientEncryptAccount.dll` 导出的 `SRunEncodeAccountV4D`。`{S4}` 后的 counter 由“当天秒数 + 账号本地部分的字节和”决定；CRLF 后的十六进制串是“账号本地部分逐字节 `+4` 再 hex”。
3. **411 是派生值，不是常量**：当前分析样本的账号是 8 位数字，其 ASCII 码之和恰好是 411。换一个账号，两个派生值都会变化。
4. **43 字节不是固定长度**：counter 使用 `%x`（非补零），凌晨、上午可能只有 3～4 位十六进制；教师、其他身份使用不同的 realm，长度也不同。
5. **项目当前实现仍能服务该单一账号的晚间拨号**，因为 `%05x` 生成的 `0019b` 等与客户端 `19b` 在数值上相同，且该账号的 `token/offset` 当前仍是对的；但这属于“碰巧符合”，不是可泛化、可维护的协议模型。

---

## 1. 分析对象、证据与方法

### 1.1 文件信息

| 项目 | 值 |
|---|---|
| 文件名 | `上网认证客户端20251016.exe` |
| 大小 | 146,111,597 字节 |
| SHA-256 | `AE302E76E8E75FFE80B1C17B4A3F408C36CD1F25826783E200A3F0CBAC37102D` |
| PE 类型 | 32 位 PE，NSIS 安装包 |
| 版本资源 | `FileDescription=深澜 pppoe 客户端`、`ProductName=网络准入认证客户端`、`FileVersion=2.1.4`、`CompanyName=srun` |
| Authenticode | 外层安装包 `NotSigned` |

NSIS 包内同时带 `app-64.7z`、`app-32.7z`、`nsis7z.dll` 和卸载程序。分析使用 x64 分支：

```text
上网认证客户端20251016.exe
└─ NSIS
   └─ $PLUGINSDIR/app-64.7z
      ├─ 网络准入认证客户端.exe       Electron 主程序
      └─ resources/
         ├─ app.asar                  主进程 / preload / 渲染层
         ├─ SrunClientEncryptAccount.dll
         ├─ nanchang.cer              CN=nchu-CA 的自签根证书
         └─ app-update.yml            generic 更新源
```

`SrunClientEncryptAccount.dll` 是 64 位 PE，导出 `SRunEncodeAccountV4D`，大小为 11,776 字节，SHA-256 为 `b4353107561ebaf9a5f751edc952a079b3d78f3d30f431459a6d4b4cdc73ffd6`。

### 1.2 证据链与限制

- 使用 IDA Pro 9.5 的 Hex-Rays 反编译器读取了 `SRunEncodeAccountV4D` 的伪代码和反汇编。
- 解包 `app.asar` 后审阅了 `electron-preload.js`、`electron-main.js` 和渲染层 `js/*.js`。
- 用 Python `ctypes` 直接调用导出的 `SRunEncodeAccountV4D`，对合成账号验证输出。
- 对仓库中已有的 9 份含 CHAP Response 的 pcapng 做了离线解码校验。
- **没有**安装运行完整 Electron 客户端，也没有在校园网上发起真实认证或重拨。
- 静态结论不依赖账号密码；没有把真实账号、完整 CHAP Name 或密码写入本文。

---

## 2. 关键发现：CHAP 用户名的真实算法

### 2.1 `SRunEncodeAccountV4D` 的伪代码

函数签名（x64）：

```c
char *SRunEncodeAccountV4D(const char *source, char *destination, int destination_size);
```

客户端在 preload 中以 256 字节输出缓冲区调用它。算法可以等价写成：

```python
login = "学号或账号@realm"

# 先找 '@'，找不到再找 '#'；两者都没有时 realm 为空
partition = login.split("@", 1) if "@" in login else login.split("#", 1)
local = partition[0]
realm = partition[1] if len(partition) == 2 else ""

# 注意：这里的字节和按 DLL 中 MSVC 有符号 char 的语义计算；
# 对普通 ASCII 学号/账号，等于各字符 ASCII 码求和。
byte_sum = sum(signed_byte(c) for c in local.encode("utf-8"))
sod = local_hour * 3600 + local_minute * 60 + local_second   # 本地时间

counter = format(sod + byte_sum, "x")                         # C 的 %x，无前导零
encoded = "".join(format((c + 4) & 0xFF, "02x") for c in local.encode("utf-8"))

name = "{S4}" + counter + "\r\n" + encoded
if realm:
    name += "@" + realm
```

其中 `\r\n` 是真实的两个字节 `0d 0a`，不是字面量。

### 2.2 精确边界行为

| 细项 | 客户端实际行为 |
|---|---|
| 分隔符 | 优先在 `@` 处分割；没有 `@` 时再找 `#`；都没有则整个输入视为 `local`，末尾不追加 `@realm` |
| 大小写 | hex 使用小写 |
| counter 格式 | `%x`：无前导零，无 `& 0xFFFFF` 掩码；正常长度账号不会超过 5 位，异常长的输入可能超过 5 位 |
| counter 来源 | 一次 `_time64` → `_localtime64`，即本机时区的本地时间，不是 UTC，也不是 uptime |
| 账号移位 | 只对 `local` 的字节 `+4`，realm 原样拼回；不是整个字符串逐字符移位 |
| 输入带 `#` | DLL 接受 `user#realm`，输出仍用 `@` 连接 realm；正式 UI 只使用 `@` |
| 输出长度 | 由数据决定，不强制 43 字节 |
| 时间边界 | 跨午夜后 `sod` 归零，counter 变回 `byte_sum` 的十六进制，因此凌晨/上午一般比晚间短 |
| 编码 | JS 侧把字符串交给 C；普通 8 位学号、ASCII 账号无编码歧义。非 ASCII 输入不建议支持 |

### 2.3 旧模型与真实模型对照

旧模型：

```text
CHAP Name = {S4}<counter:05x>\r\n<STATIC_TOKEN>@stu.nchu.edu.cn
counter   = 本地当天秒数 + 411
```

真实模型：

```text
local       = 原始账号去掉 @realm 后的本地部分
byte_sum    = sum(local)
shifted_hex = hex((local 的每个字节 + 4) & 0xff)
CHAP Name   = {S4}<hex(local_secs_of_day + byte_sum)>\r\n<shifted_hex>@<realm>
```

因此：

- **“16 位 token”就是账号本地部分编码后的 hex**。当前这个账号恰好 8 位数字，所以得到 16 个 hex 字符；账号长度不同，hex 长度就不同。
- **“411”就是这个 8 位数字账号的字符码之和**。它随账号变化；它不是服务器时间窗口、设备指纹或客户端随机盐。
- 旧报告说“账号没有直接出现在字符串里，token 可能承载账号/设备映射”，是因为只观察到了编码后的结果，没有找到编码器。
- 签名/密码都没有参与 `SRunEncodeAccountV4D`；密码仍由标准 CHAP-MD5 处理。

### 2.4 仓库数据的交叉验证

分析时对现有 pcapng 中的 CHAP Response 做了只读校验，未输出原始敏感值：

| 检查 | 结果 |
|---|---|
| 含 CHAP Response 的抓包数 | 9（含成功包和失败包） |
| CRLF 后段十六进制长度 | 全部为 16 |
| 逐字节 `-4` 后的形态 | 全部为同一个 8 位十进制数字账号 |
| 该账号的字节和 | 411 |
| `counter - 抓包当天秒数` | 409～411（抓包时间戳与 dial 时刻存在 1～2 秒采样差，与旧报告一致） |
| 旧 pcap 的 realm | 均为 `stu.nchu.edu.cn` |

这说明旧数据本身没有错，**错的是对数据的解释**：411 和 16 位 hex 对所有旧抓包固定，是因为抓包始终是同一个账号。

> 另：本地私密样本 `private/CHAP-token.txt` 保存的是 43 字节完整 CHAP Name；按上述规则解码，同样得到 8 位数字账号且字节和为 411。不要把它的内容写进文档、测试或公开记录。

### 2.5 黄金测试向量（合成账号，可安全写入测试）

输入 `20230001@stu.nchu.edu.cn`，本地时间 `01:02:03`：

```text
local           = "20230001"
byte_sum        = 392
sod             = 01*3600 + 02*60 + 03 = 3723
counter         = hex(3723 + 392) = hex(4115) = "1013"
shifted_hex     = "3634363734343435"
可见写法        = {S4}1013<CRLF>3634363734343435@stu.nchu.edu.cn
实际字节长度    = 4 + 4 + 2 + 16 + 1 + 15 = 42
```

同一账号到 `18:05:44`，`sod + 392 = 65536 = 0x10000`，counter 首次变为 5 位，长度才回到 **43**。  
按 5 位 counter 计算，8 位账号的典型长度：

| 身份 | realm | 长度 |
|---|---|---:|
| 学生 | `stu.nchu.edu.cn` | 43 |
| 教师 | `nchu.edu.cn` | 39 |
| 其他 | `tmp` | 31 |

因此按真实算法生成 Name 的实现不能硬性要求 43 字节，否则会拒绝教师、其他身份以及每天较早时段的拨号。当前项目的 `verify_name_length=1` 在 apply 阶段就已经会用 43 字节拒绝教师/其他 realm；改用无补零的 `%x` 后，凌晨的长度问题也会暴露。

### 2.6 当前项目实现中的具体偏差

| 位置 | 当前实现 | 问题 |
|---|---|---|
| [router/route-a/pppd-wrapper.sh](../router/route-a/pppd-wrapper.sh) | 读 `/etc/srun.token`、`/etc/srun.realm`、`/etc/srun.offset`；拼接 `{S4}%05x\r\n<token>@<realm>` | 没使用原始账号；把派生值当输入；固定 `%05x`；要求名称恰好 43 字节 |
| [package/srun-core/files/usr/libexec/srun/lib.sh](../package/srun-core/files/usr/libexec/srun/lib.sh) | `srun_token_check`、`srun_counter_now`、`srun_name_len` 把 token 当固定输入 | 状态页/诊断/UI 都建立在错误模型上；`srun_name_len` 固定按 43 反推 |
| [package/srun-core/files/etc/config/srun](../package/srun-core/files/etc/config/srun) | `token_file`、`counter_offset=411`、`verify_name_length=1` | 概念和默认值都是账号专属的 |
| [package/luci-app-srun/htdocs/luci-static/resources/view/srun/config.js](../package/luci-app-srun/htdocs/luci-static/resources/view/srun/config.js) | token 密文式输入框、counter 偏移、强制 43 字节 | 用户无法只填“学号 + 身份”，换账号必错 |
| [package/srun-core/test/run.sh](../package/srun-core/test/run.sh) | 测试数据把 `0123456789abcdef` 当 token，固定 offset 411 | 离线全绿也不能证明它符合真实账号编码；只是测试了错误假设 |

---

## 3. 客户端完整认证行为

### 3.1 登录身份与入口

渲染层登录页提供“学生 / 教师 / 其他”三选一，分别拼成：

| UI 选择 | 发送给编码器的登录名 |
|---|---|
| 学生 | `<账号>@stu.nchu.edu.cn` |
| 教师 | `<账号>@nchu.edu.cn` |
| 其他 | `<账号>@tmp` |

默认认证方式是 PPPoE；页面还提供“IPoE DHCP 网络认证”选项。

### 3.2 PPPoE 主路径

1. 用户输入账号、密码，选择身份。
2. preload 用 `SRunEncodeAccountV4D(username, out, 256)` 生成 CHAP Name。
3. 执行 `rasdial "srun-pppoe" "<编码后的用户名>" "<原密码>"`。
4. 系统和 Windows PPPoE 栈完成 PADI/PADO/PADR/PADS、LCP、CHAP-MD5、IPCP/IPv6CP。
5. 客户端创建/读取用户目录下的 `srun.pbk` 电话簿条目（连接名 `srun-pppoe`，IP 分配、IPv6 分配等由系统 RAS 完成）。
6. 客户端不自己实现 PPPoE/CHAP 协议栈。

### 3.3 拨号后的在线确认与状态

- `checkAuthStatus()` 先 `fetch("https://www.baidu.com")` 做外网探测，成功后才查询认证状态。
- `getUserInfo()` 对 `srun-pppoe` 网卡逐个地址调用：
  - `GET http://10.1.88.4/cgi-bin/rad_user_info`
  - 当响应 `error == "ok"` 时，认为在线，保存 `user_name`、`wallet_balance`、`sum_bytes`、`sum_seconds`、`products_name` 等字段并触发 `online`。
- 成功后页面显示账号、产品、累计时长、流量、IPv4/IPv6；还调用：
  - `GET http://10.1.88.4/v2/srun_portal_message?per-page=100` 获取通知公告；
  - `GET http://10.1.88.4/v1/srun_portal_log?username=...` 获取日志。
- 自助服务地址默认 `http://10.1.88.9:8800`（或 Portal 配置的 `ServiceIP`），链接里带 Base64 编码的 `zh-CN:username[:md5(password)]`。
- 退出时渲染进程调用 `window.pppoe.disconnect()`，最终执行 `rasdial "srun-pppoe" /d`。

### 3.4 IPoE / Portal 分支

- `js/302.js` 启动时若检测到本机存在 `10.*` 网卡，会尝试 `portal.init("10.1.88.4")`，再 `portal.online()` 验证 Portal 页面；成功后将认证方式切到 `ipoe`，并让 `<webview>` 打开 `http://10.1.88.4/srun_portal_pc?theme=app&ac_id=...`。
- preload 中还存在完整的 Portal v2 直连接口：`/cgi-bin/get_challenge`、`/cgi-bin/srun_portal`、`/cgi-bin/rad_user_dm`，以及 `{SRBX1}`（XXTEA + 自定义 Base64）等信息编码代码。
- **但当前渲染层路径并没有调用 `window.portal.loginAccount()`**；IPoE UI 走的是内嵌 webview，用户仍需在 Portal 页面完成登录。因此在当前构建里，这些直连接口属于未使用/待验证代码，不应误认为项目必须实现的功能。

### 3.5 心跳、证书、更新与实现质量

- **UDP 心跳是死代码**：preload 定义了 `startHeartbeat()`（向 `10.1.88.4:3338` 发送 60 字节 UDP），但整个应用没有调用它。项目不应把“补心跳”作为当前任务。
- **证书**：客户端首启会尝试用 `Import-Certificate` 把 `CN=nchu-CA` 自签根证书导入 `Cert:\LocalMachine\Root`。但配置里 `useHttps:false`，主流程基本是 HTTP。
- **更新**：`app-update.yml` 的 `url` 是 `http://10.1.88.4/static/dist/pppoe`，为 HTTP 更新的 `electron-updater` generic 源；外层安装包未签名。
- **密码保存**：“记住密码”会把密码写入 localforage（渲染层存储），未见系统凭据库或加密保护。
- **已观察到的潜在 Bug**：`ipv6AuthBaseURL` getter 使用了 `this.authIPv4`；`checkAuthStatus()` 在 `fetch` 成功但 `getUserInfo()` 未置 online 时 Promise 可能一直 pending；空用户名校验引用了不存在的 `$refs` 名称。不要照抄这些实现。

---

## 4. 项目对比结论

### 4.1 应保留的既有设计

- **标准 PPPoE + CHAP-MD5 + pppd**：已由抓包和真机验证，客户端同样走标准系统 PPPoE；不需要重写协议。
- **pppd wrapper 作为过渡方案**：在修正账号编码后仍然可用；`/usr/sbin/pppd.real` 备份、自愈、init 对时闸门均有工程价值。
- **对时闸门/无 RTC 处理**：客户端依赖 Windows 的系统时间，路由器无 RTC 更需要闸门；但应把时区固定为校园所在时区（通常 `Asia/Shanghai`），时间同步判定不只是 `year >= 2025`。
- **离线回归、诊断与脱敏流程**：继续保留，但测试/文案必须按新模型重写。
- **IPv6 中继、DNS rebind 白名单、ipk/LuCI 页面**：与本次账号编码更正无直接冲突，不要在本轮重构中顺手重做。

### 4.2 必须修正的模型和实现

| 优先级 | 事项 | 说明 |
|---|---|---|
| P0 | 去掉“token/固定 offset”数据模型 | 改为原始 `account` + 身份/ realm；counter 和 encoded 每次拨号派生 |
| P0 | counter 改为 `%x`，不补零、不掩码 | 对齐 DLL；counter 已是 5 位时 `%05x` 与 `%x` 相同，但补零时段是否被服务端接受尚未知，必须消除格式差异 |
| P0 | 去掉固定 43 字节硬校验 | 依据账号长度、realm、counter hex 长度动态计算，教师/其他/凌晨都合法 |
| P0 | 单次取本地时间 | 当前 wrapper 分别取 H/M/S 三次 `date`，跨秒/跨零点可能不一致；与客户端单次 `localtime` 对齐 |
| P0 | 重写测试为账号编码模型 | 删除伪 token 夹具；增加黄金向量、边界、独立身份、多账号和跨午夜用例 |
| P1 | UI 增加身份选项与原始账号输入 | 学生/教师/其他映射三种 realm；不再让用户输入“token” |
| P1 | 迁移脚本和文档同步 | 老配置可从旧 token 反解账号；状态/诊断/README/抓包报告/阶段 2 计划必须统一改口径 |
| P2 | 在线校验增强 | 可选访问 `rad_user_info` 校验服务端状态；不要放到 5 秒 polling 里 |
| P2 | IPoE 支持与 C 插件 | 独立规划；现有 C 插件计划仍基于旧 token 模型，不能直接实施 |

### 4.3 关于“43 字节”与凌晨的进一步说明

- 对当前这个 8 位账号，`byte_sum=411`：
  - `00:00:00`～约 `01:01:24`：counter 为 3 位 hex，Name 为 41 字节；
  - 约 `01:01:25`～`18:05:24`：counter 为 4 位 hex，Name 为 42 字节；
  - `18:05:25` 起：counter 为 5 位 hex，Name 回到 43 字节。
- 现有成功抓包都在晚上，所以“全部 43 字节”是采样偏差。  
- 旧 wrapper 仍用 `%05x`，因此实际发送 `0019b` 等补零形式；服务器是否以整数解析 counter 仍**未知**。不要以“能上网”证明补零正确；应直接对齐客户端无补零格式，并在真机验证。

---

## 5. 目标重构设计

### 5.1 配置/数据模型

建议 UCI（概念示例）：

```uci
config srun 'main'
    option enabled '1'
    option account '20230001'      # 原始本地部分，不含 @realm；真实使用不要填示例
    option identity 'student'      # student -> stu.nchu.edu.cn / teacher -> nchu.edu.cn / other -> tmp
    option realm 'stu.nchu.edu.cn' # 可选的高级覆盖；默认由 identity 派生
    option autodial '0'
    option wait_seconds '900'
    option require_time '1'
    option wan_iface 'wan'
```

原则：

- 单一人工配置入口为 UCI；不要同时让用户填 `account` 后又手填派生 `token/offset`。
- 移除或废弃 `token_file`、`counter_offset`、`verify_name_length` 的旧语义；需要兼容旧现场时只读迁移，不能再让它们决定新拨号。
- `account` 属于可识别个人信息，运行期文件建议 `/etc/srun.account`（0600）；日志、诊断、状态 JSON 不输出完整账号或完整 encoded 值。
- 密码仍留在既有 `network.wan.password`，但其更新入口已加入同一个 LuCI 配置页（密码框留空=不修改、不回显已存值；保存同时提交 `srun` 与 `network`）。

### 5.2 共享编码器

新增单一实现点，例如 `package/srun-core/files/usr/libexec/srun/codec.sh`（名字可自定）：

```text
srun_resolve_realm <identity> <override_realm>
srun_byte_sum_hex <local>
srun_build_chap_name <local> <realm> <hour> <minute> <second>
```

要求：

- 供 `pppd-wrapper.sh` 与 `lib.sh`/`status.sh`/`diag.sh` 共同调用，禁止两处复制算法。
- 显式 `LC_ALL=C`；账号仅允许安全可打印 ASCII；拒绝含 `@`、`#`、空白、控制字符的本地部分（realm 单独校验）。
- 用一次 `date '+%H %M %S'` 或等价调用取得时间；留出只用于测试的时间注入接口（例如环境变量），生产路径默认当前本地时间。
- 内部日志只打印 counter、长度、identity、realm，不打印账号原文/encoded。
- 在 `package/build-ipk.js` 的自动遍历逻辑下新增文件会自动进入包；确认 `package/srun-core/Makefile` 与 `deploy.ps1` 的文件覆盖策略仍能安装该文件。

### 5.3 拨号流程（新）

```text
UCI account + identity/realm
        │ apply.sh 校验/写入 /etc/srun.account + /etc/srun.realm 等
        ▼
pppd-wrapper.sh 检测 rp-pppoe.so 且 enabled
        │ 调用共享编码器：
        │   byte_sum = sum(account)
        │   encoded  = hex(byte+4)
        │   counter  = printf('%x', sod + byte_sum)
        │   name     = {S4}<counter>\r\n<encoded>@<realm>
        ▼
exec /usr/sbin/pppd.real "$@" user "$NAME" password "$PASSWORD"
```

名称长度验证改为：

```text
expected_len = 4 + len(counter) + 2 + 2*len(local_bytes) + 1 + len(realm)
```

不再把 `43` 写死；可在状态/诊断显示实际长度与期望是否一致，并显示 `counter_hex_len`。

### 5.4 迁移旧配置

1. 读取旧 `/etc/srun.token`，确认 16 位小写 hex；逐字节 hex 解码、`-4`，得到 8 字节账号本地部分。
2. 校验结果全部是可打印 ASCII（当前样本应为 8 位数字），并核对 `sum(local) == old counter_offset`。
3. 成功后把 `account` 写入 UCI（或临时运行期文件）并应用；写入前备份旧 `/etc/srun.token`、`/etc/srun.offset`。
4. 迁移失败则保留旧文件并标记 `unconfigured`，给出可手工恢复的提示；不要静默生成错误 Name。
5. 迁移完成并经过一次真机验证后，才允许删除旧 token/offset 文件和旧 UI 字段。不要在未验证前做不可逆清理。

### 5.5 需要同步改动的文件面

| 层 | 文件/位置 | 改动 |
|---|---|---|
| UCI 默认与迁移 | `etc/config/srun`、`etc/uci-defaults/90_srun` | 新增 `account`/`identity`，废弃 `token_file`/`counter_offset` |
| wrapper | `router/route-a/pppd-wrapper.sh` | 去掉 token/offset/43 字节硬校验，调用编码器，单次取时间 |
| 核心库 | `lib.sh` | 重写 token/counter/name 函数；配置快照、校验、apply diff 同步 |
| 动作/状态/诊断 | `apply.sh`、`status.sh`、`diag.sh`、`dial.sh` | 提示、闸门、JSON 字段、脱敏与文案全部改为 account/identity；`name_len` 动态 |
| LuCI | `config.js`、`status.js`、`diag.js`、ACL | 替换 token/offset 表单；身份下拉；不再审核写 token 文件；动态长度提示 |
| 测试 | `package/srun-core/test/run.sh`、`mocks.sh`、`run-action.sh` | 重写夹具与断言；黄金向量；凌晨/跨日/教师/其他/换账号 |
| 打包 | `build-ipk.js`、`package/srun-core/Makefile`、`deploy.ps1` | 确认新 codec 文件、无旧 token ACL/路径残留 |
| 文档 | `README.md`、`package/README.md`、`docs/00-project-handbook.md`、`captures/reports/02*`、`docs/07*`、`docs/C-PPPD-PLUGIN-PLAN.md`、`docs/08*` | 全部撤掉 token/固定 411/固定 43 的旧结论；阶段 2 提示词特别危险，必须先改 |

---

## 6. 测试与验收

### 6.1 必须有离线黄金用例

| 用例 | 输入/时间 | 期望 |
|---|---|---|
| 合成学生账号 01:02:03 | `20230001@stu.nchu.edu.cn`，`01:02:03` | counter `1013`，encoded `3634363734343435`，长度 42 |
| 合成学生账号晚间 | 同账号，`18:05:44` | counter `10000`，长度 43 |
| 凌晨边界 | 同账号，`00:00:00`、`00:59:59` | counter 与长度按算法自动变化，不报“必须 43” |
| 跨午夜 | `23:59:59` → `00:00:00` | sod 归零、counter 回落、无需 `& 0xFFFFF` |
| 不同账号 | 例如 `20230002` | byte_sum 与原账号不同（393），encoded 变化 |
| 教师/其他 | `identity=teacher/other` | realm 分别 `nchu.edu.cn`/`tmp`，不因长度非 43 被拒绝 |
| 旧 token 迁移 | 由合成账号生成的旧格式 token + 对应 offset | 只能接受能反解且 sum 匹配的旧配置，错误匹配要拒绝 |
| 非 ASCII/非法输入 | 中文、空格、控制字符、额外 `@` | 明确报错，不拼接出畸形 Name |

离线测试应将时钟注入编码器，不要依赖测试机当前时间。  
现有测试文件里 `0123456789abcdef` 不能继续充当合法 token；它是 16 位 hex，但解码后不是合法账号，且与 411 无关。

### 6.2 验收标准

1. `sh package/srun-core/test/run.sh` 全绿；新增黄金向量和边界用例。
2. 任意一串 `account` 改动时，`status/auth` 与 wrapper 产生的 Name 都是由新公式推导；不存在硬编码 411/43。
3. 在用户本人账号上，于安全、合适的时间做一次真机拨号验证；记录拨号时的本地时间、counter、实际 Name 长度（必要时只记录长度和 counter，不公开完整 Name）。
4. 教师/其他身份无需真实登录：离线编码与长度校验通过即可；若无法真机验证，应明确标记。
5. 旧配置迁移有一次可回滚的演练；旧 `/etc/srun.token` 不提前删除。
6. 用户文档、UI 文案、诊断 JSON、测试与源码中不再出现“固定 token/固定 411/固定 43”的现存误导。
7. 不提交真实账号、旧 token、完整 CHAP Name、密码或抓包。

---

## 7. 建议的优先级与范围

### P0（本轮重构必须做）

- 改账号模型、编码器、wrapper、lib、配置、状态、诊断、LuCI 表单。
- 重写测试夹具，加入黄金向量和边界。
- 升级迁移旧配置并同步文档。

### P1（同一轮收尾）

- 显式时区：`Asia/Shanghai`（或 UTC+8）且时间校验不只靠年份。
- UI 显示动态 Name 长度和当前 counter；label 从 “token” 改成“账号”。
- 检查所有调用者/ACL/打包清单没有旧字段残留。

### P2（另开任务，不要混进本次大改）

- 低频 `rad_user_info` 在线核验、流量/时长展示、公告。
- 真正的 IPoE/Portal v2 支持（独立模块，先确认网络确实存在该接入方式）。
- C pppd 插件替代 wrapper；**先纠正其计划里旧 token 算法**，再评估 SDK/ABI。
- C 插件构建成功之前不要删除现有 wrapper 自愈机制。

---

## 8. 不要做的事

- 不要把“token 储存在 `/etc/srun.token`、修改 411”作为跨账号兼容方案继续迭代。
- 不要重写 PPPoE、CHAP-MD5 或 IPCP 协议栈。
- 不要实现客户端里未被调用的 UDP 3338 心跳。
- 不要把客户端的 `LocalMachine\Root` 证书导入、HTTP 自动更新、localforage 存密码等做法搬进项目。
- 不要在测试或文档里使用真实账号/密码/旧 token/完整 CHAP Name；合成账号已经足够。
- 不要在未获用户确认时对正在使用的路由器执行拨号、断网或改 WAN 配置。

---

## 9. 参考与文件索引

- 项目入口与旧协议描述（含待更正的旧结论）：[README.md](../README.md)
- 当前 wrapper：[router/route-a/pppd-wrapper.sh](../router/route-a/pppd-wrapper.sh)
- 当前核心库：[package/srun-core/files/usr/libexec/srun/lib.sh](../package/srun-core/files/usr/libexec/srun/lib.sh)
- 当前 UCI 默认值：[package/srun-core/files/etc/config/srun](../package/srun-core/files/etc/config/srun)
- 配置页：[package/luci-app-srun/htdocs/luci-static/resources/view/srun/config.js](../package/luci-app-srun/htdocs/luci-static/resources/view/srun/config.js)
- 现有回归测试：[package/srun-core/test/run.sh](../package/srun-core/test/run.sh)
- 旧抓包分析（需要更正）：[captures/reports/02-windows-validation.md](../captures/reports/02-windows-validation.md)
- 阶段 2 C 插件计划（基于旧模型，暂不可直接执行）：[docs/C-PPPD-PLUGIN-PLAN.md](C-PPPD-PLUGIN-PLAN.md)、[docs/08-stage2-c-plugin-prompt.md](08-stage2-c-plugin-prompt.md)
- 开新对话用的重构提示词：[docs/10-refactor-prompt.md](10-refactor-prompt.md)
