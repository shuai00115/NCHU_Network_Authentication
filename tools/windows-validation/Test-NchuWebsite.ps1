# Windows PowerShell 5.1 / PowerShell 7. 只读取网络状态并请求公开首页。
[CmdletBinding()]
param(
    [ValidateSet('Dorm', 'Hotspot')]
    [string]$Network = 'Dorm'
)
$ErrorActionPreference = 'Stop'
$site = 'www.nchu.edu.cn'
$reference = '218.65.113.252'
$curl = (Get-Command curl.exe -CommandType Application).Source
$reportDir = Join-Path $PSScriptRoot 'reports'
[void][IO.Directory]::CreateDirectory($reportDir)
$report = Join-Path $reportDir ("NCHU-{0}-{1}-{2}.txt" -f $Network, (Get-Date -Format 'yyyyMMdd-HHmmss'), $PID)
$utf = New-Object System.Text.UTF8Encoding($true)
function Write-Result([string]$Line) {
    [IO.File]::AppendAllText($report, $Line + [Environment]::NewLine, $utf)
    Write-Host $Line
}

# 参数均为脚本固定值或通过 IPAddress 校验的地址。禁用 .curlrc、代理和跳转，保留证书校验。
function Invoke-Request([string]$Options) {
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo.FileName = $curl
    $p.StartInfo.Arguments = '-q --noproxy "*" -s --connect-timeout 5 --max-time 10 --max-filesize 2097152 ' + $Options
    $p.StartInfo.UseShellExecute = $false
    $p.StartInfo.CreateNoWindow = $true
    $p.StartInfo.RedirectStandardOutput = $true
    $p.StartInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
    try {
        [void]$p.Start()
        $body = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        return [pscustomobject]@{Code=$p.ExitCode; Body=$body}
    } finally { $p.Dispose() }
}

function Get-Records([string]$Label, [string]$Server, [string]$Kind) {
    $query = @{Name=$site;Type=$Kind;DnsOnly=$true;QuickTimeout=$true;ErrorAction='Stop'}
    if ($Server) { $query.Server=$Server; $query.NoHostsFile=$true }
    try {
        $records = @(Resolve-DnsName @query)
        $ips = @($records | Where-Object { $_.Type -eq $Kind -and $_.IPAddress -and $_.Section -eq 'Answer' } |
            Select-Object -ExpandProperty IPAddress -Unique)
        $alias = @($records | Where-Object { $_.Type -eq 'CNAME' -and $_.NameHost -eq 'webcluster.device.nchu.edu.cn' })
        $note = if ($alias.Count) { ' (CNAME webcluster.device.nchu.edu.cn)' } else { '' }
        $value = if ($ips.Count) { $ips -join ', ' } else { '本次未返回该类地址' }
        Write-Result "$Label $Kind = $value$note"
        return $ips
    } catch {
        $key = ($_.FullyQualifiedErrorId -split ',')[0]
        if ($key -notmatch '^[a-zA-Z0-9_]+$') { $key = 'DNS_ERROR' }
        Write-Result "$Label $Kind 查询失败 ($key)"
    }
}

function Get-PublicRecords([string]$Kind) {
    $n = if ($Kind -eq 'A') { 1 } else { 28 }
    $res = Invoke-Request ('-f "https://dns.google/resolve?name=' + $site + '&type=' + $Kind + '"')
    if ($res.Code) { Write-Result "公共 DNS (Google DoH) $Kind 不可用 (curl=$($res.Code))"; return }
    try {
        $obj = $res.Body | ConvertFrom-Json
        if ($null -eq $obj.Status -or $obj.Status -ne 0) { Write-Result "公共 DNS $Kind 无有效应答 (status=$($obj.Status))"; return }
        $ips = @($obj.Answer | Where-Object { $_.type -eq $n } | ForEach-Object {
            $addr = $null
            if ([Net.IPAddress]::TryParse($_.data, [ref]$addr)) { $addr.ToString() }
        } | Select-Object -Unique)
        $value = if ($ips.Count) { $ips -join ', ' } else { '本次未返回该类地址' }
        Write-Result "公共 DNS (Google DoH) $Kind = $value"
        return $ips
    } catch { Write-Result "公共 DNS $Kind 应答格式异常" }
}

function Test-Home([string]$Label, [string]$Options) {
    $argsText = $Options + ' -w "\n__RESULT__%{http_code}|%{remote_ip}|%{time_connect}|%{time_appconnect}|%{time_total}" https://' + $site + '/'
    $res = Invoke-Request $argsText
    $data = ($res.Body -split '__RESULT__')[-1] -split '\|'
    if ($data.Count -ne 5 -or $data[0] -notmatch '^\d{3}$') {
        Write-Result "$Label 无有效结果 (curl=$($res.Code))"
        return $false
    }
    $verified = $res.Code -eq 0 -and $data[0] -eq '200' -and $res.Body -match '(?is)<title[^>]*>\s*南昌航空大学[^<]*</title>'
    $msg = switch ($res.Code) {
        0 { if ($verified) { '官网首页正常' } else { '请核查状态码、重定向或页面标题' } }
        6 { '域名解析失败' }
        7 { '连接失败' }
        28 { if ($data[2] -match '^0(\.0+)?$') { '连接建立前超时' } elseif ($data[3] -match '^0(\.0+)?$') { 'TLS 阶段超时' } else { '接收网页超时' } }
        35 { 'TLS 握手失败' }
        60 { '证书校验失败' }
        default { '请求未完成' }
    }
    Write-Result ("{0} | {1} | curl={2} HTTP={3} 目标={4} TCP={5}s TLS={6}s 总计={7}s" -f $Label,$msg,$res.Code,$data[0],$data[1],$data[2],$data[3],$data[4])
    return $verified
}

Write-Result "南昌航空大学官网诊断 | $site | $Network | $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')"
Write-Result '仅测试 HTTPS 首页，不跟随重定向。TCP/TLS 为从请求开始计算的累计秒数。'
Write-Result '--- 1. 网络与 DNS ---'
$gateway = $null
try {
    $connected = @(Get-NetIPInterface -AddressFamily IPv4 -ConnectionState Connected | Select-Object -ExpandProperty InterfaceIndex)
    $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -PolicyStore ActiveStore |
        Where-Object { $_.NextHop -ne '0.0.0.0' -and $connected -contains $_.InterfaceIndex } | Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric })
    if ($routes.Count) {
        $gateway = $routes[0].NextHop
        $servers = @(Get-DnsClientServerAddress -InterfaceIndex $routes[0].InterfaceIndex | ForEach-Object { $_.ServerAddresses })
        Write-Result "已连接的 IPv4 默认路由数=$($routes.Count)，网关查询网卡=$($routes[0].InterfaceIndex)；所选网卡 DNS 列表包含网关=$($servers -contains $gateway)"
    }
} catch { Write-Result '未能完整读取路由或 DNS 信息，继续测试。' }
$system4 = @(Get-Records '系统' '' 'A')
$system6 = @(Get-Records '系统' '' 'AAAA')
$gw4 = @()
if ($gateway) {
    $gw4 = @(Get-Records '网关' $gateway 'A')
    Get-Records '网关' $gateway 'AAAA' | Out-Null
} else { Write-Result '未识别 IPv4 网关，跳过网关 DNS。' }
$campus4 = @()
if ($Network -eq 'Dorm') {
    $campus4 = @(Get-Records '校园 DNS 候选 10.1.1.1' '10.1.1.1' 'A')
    Get-Records '校园 DNS 候选 10.1.1.1' '10.1.1.1' 'AAAA' | Out-Null
}
$pub4 = @(Get-PublicRecords 'A')
if (!$pub4.Count) {
    $pub4 = @(Get-Records '备用公共 DNS 223.5.5.5' '223.5.5.5' 'A')
    Get-Records '备用公共 DNS 223.5.5.5' '223.5.5.5' 'AAAA' | Out-Null
} else {
    $pub6 = @(Get-PublicRecords 'AAAA')
    if (!$pub6.Count) { Get-Records '备用公共 DNS 223.5.5.5' '223.5.5.5' 'AAAA' | Out-Null }
}

Write-Result '--- 2. HTTPS 直连（不使用 HTTP 代理） ---'
if ($Network -eq 'Dorm') {
    foreach ($dest in (@($system4 + $gw4 + $campus4 + '10.1.1.1' + $reference) | Select-Object -Unique)) {
        try {
            $route = Find-NetRoute -RemoteIPAddress $dest -ErrorAction Stop | Where-Object { $_.DestinationPrefix } | Select-Object -First 1
            if ($route) { Write-Result "路由预测 $dest 网卡=$($route.InterfaceIndex) 经所选网关=$($route.NextHop -eq $gateway) 本地直连=$($route.NextHop -eq '0.0.0.0')" }
        } catch { Write-Result "无法读取 $dest 的选路" }
    }
}
$normal = Test-Home '系统自动选择' ''
$v4 = Test-Home '系统 IPv4' '-4'
$v6 = Test-Home '系统 IPv6' '-6'
$campusOK = $false
if ($Network -eq 'Dorm') {
    # 只测试本次官网查询实际返回的校园地址，避免把任意私网地址当作官网。
    if ($campus4 -contains '10.1.88.26') {
        $campusOK = Test-Home '指定校园 IPv4 10.1.88.26' "-4 --resolve $($site):443:10.1.88.26"
        if (!$campusOK) { $campusOK = Test-Home '校园 IPv4 复测' "-4 --resolve $($site):443:10.1.88.26" }
    } else { Write-Result '本次校园 DNS 未返回先前记录的 10.1.88.26，跳过指定校园地址测试。' }
}
$targets = @(@($pub4 + $reference) | Select-Object -Unique | Where-Object {
    $_ -match '^\d+\.\d+\.\d+\.\d+$' -and $_ -notmatch '^(0\.|10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|22[4-9]\.|23\d\.|24\d\.|25\d\.)'
} | Select-Object -First 3)
$direct = $campusOK
foreach ($ip in $targets) {
    $source = if ($pub4 -contains $ip) { '公共解析' } else { '热点历史地址' }
    $ok = Test-Home "指定 IPv4 $ip ($source)" "-4 --resolve $($site):443:$ip"
    if ($ok) { $direct = $true }
}
if (!$v4) { $retry = Test-Home '系统 IPv4 复测' '-4' } else { $retry = $false }

Write-Result '--- 3. 初步判断 ---'
$local = @(@($system4 + $gw4) | Where-Object { $_ -match '^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)' })
if ($local.Count) { Write-Result '系统或网关返回了私网 IPv4。可能是插件中继或校内解析，不能据此认定官网支持公网 IPv4。' }
if ($campusOK) { Write-Result '校园 IPv4 已返回官网首页。可进一步验证按域名使用校内 DNS，暂时保留现有中继。' }
if (!$system6.Count -and !$v6) { Write-Result '系统未取得 AAAA，本次无法据此判断 IPv6 链路是否可达。' }
if ($direct) { Write-Result '该网络可通过指定 IPv4 打开官网，当前这条路径无需 IPv6 中继。' }
if ($v4 -and $v6) { Write-Result '系统解析下 IPv4 和 IPv6 均能取到官网首页。' }
if ($retry) { Write-Result '首次 IPv4 失败，复测成功，存在间歇性问题。' }
if (!$v4 -and !$retry -and $direct) { Write-Result '指定地址成功而系统 IPv4 失败，优先核对 DNS、插件中继及地址差异。' }
if (!$v4 -and !$retry -and !$direct -and $v6) { Write-Result '本次只有 IPv6 成功，尚不能判定官网没有 IPv4。请比较热点报告及错误阶段。' }
if (!$v4 -and !$retry -and !$direct -and !$v6 -and !$normal) { Write-Result '所有路径都未验证到官网首页，请确认校园网已认证，并检查解析、连接与 TLS 结果。' }
if ($normal) { Write-Result '自动选择路径访问正常。若浏览器仍失败，请记录浏览器错误码，并核对安全 DNS、代理或 VPN。' }
Write-Result '公共 DNS 或校园 DNS 超时仅表示本次查询未成功。指定地址只对单次请求生效，请勿写入 hosts。'
Write-Host "报告已保存：$report"
