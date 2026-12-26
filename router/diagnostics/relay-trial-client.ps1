# Reads only the router's status stream. Closing this viewer does not own the rollback.
param([string]$Router = '192.168.1.1')
$ErrorActionPreference='Stop'
$report=Join-Path $PSScriptRoot ("relay-trial-{0}-{1}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'),$PID)
$encoding=New-Object System.Text.UTF8Encoding($true)
$inputStream=New-Object System.IO.StreamReader([Console]::OpenStandardInput(),[Text.Encoding]::UTF8)
$site='www.nchu.edu.cn'
function Write-TrialLine([string]$Message) {
    Write-Host $Message
    [IO.File]::AppendAllText($report, $Message+[Environment]::NewLine, $encoding)
}
function Show-TrialDns([string]$Name) {
    try {
        $answers=@(Resolve-DnsName -Name $Name -Type A -Server $Router -DnsOnly -NoHostsFile -QuickTimeout |
            Where-Object { $_.Type -eq 'A' -and $_.Section -eq 'Answer' } | Select-Object -ExpandProperty IPAddress -Unique)
        if (!$answers.Count) { throw 'no A' }
        Write-TrialLine "电脑向网关查询 $Name = $($answers -join ', ')"
    } catch { Write-TrialLine "电脑向网关查询 $Name 未取得 A 记录" }
}
function Test-TrialHome {
    $proc=New-Object System.Diagnostics.Process
    try {
        $proc.StartInfo.FileName=(Get-Command curl.exe -CommandType Application).Source
        $proc.StartInfo.Arguments='-q --noproxy "*" -4 -s --connect-timeout 4 --max-time 8 --max-filesize 2097152 -w "\n__NCHU__%{http_code}|%{remote_ip}" https://www.nchu.edu.cn/'
        $proc.StartInfo.UseShellExecute=$false
        $proc.StartInfo.RedirectStandardOutput=$true
        $proc.StartInfo.StandardOutputEncoding=[Text.Encoding]::UTF8
        $proc.StartInfo.CreateNoWindow=$true
        [void]$proc.Start()
        $body=$proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit()
        $result='未确认官网首页'
        if ($body -match '__NCHU__(\d{3})\|([0-9.]*)\s*$') {
            $status=$Matches[1]
            $ip=$Matches[2]
            Write-TrialLine "电脑普通 IPv4 HTTPS 请求：curl=$($proc.ExitCode) HTTP=$status 目标=$ip"
            if ($proc.ExitCode -eq 0 -and $status -eq '200' -and $body -match '(?is)<title[^>]*>\s*南昌航空大学[^<]*</title>') {
                if ($ip -eq '10.1.88.26') { $result='电脑已正常解析并通过校园 IPv4 打开官网，未使用原中继地址。' }
                elseif ($ip -eq '192.168.1.53') { $result='电脑仍访问原中继地址，可能存在缓存，不能认定直连成功。' }
                else { $result="官网可达，但实际目标为 $ip，需单独核对。" }
            }
        }
        Write-TrialLine $result
    } catch { Write-TrialLine '电脑端 curl 测试未完成，请手动打开浏览器验证。' }
    finally { $proc.Dispose() }
}
$restored=$false
$end=''
Write-TrialLine "诊断报告 $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "保存到 $report"
while ($null -ne ($line=$inputStream.ReadLine())) {
    Write-TrialLine $line
    if ($line -match '^TEST_ACTIVE ') {
        Write-TrialLine '现在请用浏览器打开 https://www.nchu.edu.cn/ 并试一下教务和统一认证页面。测试到期会自动恢复。'
        Show-TrialDns $site
        Test-TrialHome
        Show-TrialDns 'jwc-publish2.jwc.nchu.edu.cn'
        Show-TrialDns 'newoa.nchu.edu.cn'
    } elseif ($line -eq 'REMAINING 60 秒') {
        Write-TrialLine '测试中段再次核对电脑实际连接的地址。'
        Show-TrialDns $site
        Test-TrialHome
    } elseif ($line -match '^RESTORED ') {
        $restored=$true
        Show-TrialDns $site
        Show-TrialDns 'jwc-publish2.jwc.nchu.edu.cn'
        Show-TrialDns 'newoa.nchu.edu.cn'
    } elseif ($line -match '^END [0-9]+$') { $end=$line }
}
if (!$end) { Write-TrialLine '未收到结束标记。若 SSH 断开，请等待回滚，并按 README 核对路由器状态。' }
if ($end -eq 'END 0' -and $restored) { exit 0 }
exit 1
