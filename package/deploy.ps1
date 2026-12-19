#Requires -Version 5.1
<#
.SYNOPSIS
    把 srun-core / luci-app-srun 的文件直接放到 OpenWrt 路由器上（不需要 SDK，不打包 ipk）。

.DESCRIPTION
    传输用 scp -O（OpenSSH 9 起默认走 SFTP，而 OpenWrt 的 dropbear 只支持老的 scp 协议）。
    只要求两次密码：
      1) scp -r 把「已规范化成 LF 的暂存目录」推到 /tmp；
      2) ssh 执行安装脚本：cp 到位 + chmod + 跑 uci-defaults（+ 可选 status）。
    不依赖路由器上的 base64 applet（很多固件的 busybox 没编进来）。

.PARAMETER Target
    ssh 目标，默认 root@192.168.1.1。

.PARAMETER Part
    core（默认）= 后端脚本 + uci-defaults；luci = 前端页面；all = 两者。

.PARAMETER Force
    覆盖已存在的 /etc/config/srun（默认保留；覆盖时先备份成 .bak）。

.PARAMETER NoUciDefaults
    不自动执行 /etc/uci-defaults/90_srun。

.PARAMETER Check
    部署完执行 /usr/libexec/srun/status.sh --text 看结果。

.PARAMETER DryRun
    不连路由器：只生成暂存目录与安装脚本，并打印出来（可手工复制执行）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File package\deploy.ps1 -Target root@192.168.1.1 -Check
#>
[CmdletBinding()]
param(
    [string]$Target = 'root@192.168.1.1',
    [ValidateSet('core', 'luci', 'all')][string]$Part = 'core',
    [switch]$Force,
    [switch]$NoUciDefaults,
    [switch]$Check,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

if (-not $PSScriptRoot) {
    throw '请用 powershell -ExecutionPolicy Bypass -File package/deploy.ps1 运行（-File 才会设置 $PSScriptRoot）'
}

$PkgDir = $PSScriptRoot
$RepoRoot = Split-Path -Parent $PkgDir
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$LF = [string][char]10
$CRLF = [string][char]13 + [string][char]10
$Sep = [string][char]92

function New-Entry([string]$src, [string]$dst, [string]$mode, [bool]$keep) {
    return [pscustomobject]@{ Src = $src; Dst = $dst; Mode = $mode; Keep = $keep }
}

function Get-TreeEntries([string]$localBase, [string]$remoteBase) {
    $list = @()
    if (-not (Test-Path -LiteralPath $localBase)) { return $list }
    $resolved = (Resolve-Path -LiteralPath $localBase).Path
    Get-ChildItem -LiteralPath $resolved -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($resolved.Length).Replace($Sep, '/')
        $list += (New-Entry $_.FullName ($remoteBase + $rel) '644' $false)
    }
    return $list
}

# ---------------------------------------------------------------- 清单
# srun-core/files 整棵树直接映射到 /，新加脚本不用改这里
function Get-CoreEntries() {
    $base = Join-Path $PkgDir 'srun-core/files'
    $resolved = (Resolve-Path -LiteralPath $base).Path
    $list = @()
    Get-ChildItem -LiteralPath $resolved -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($resolved.Length).Replace($Sep, '/')
        $mode = '644'
        if ($rel -eq '/etc/config/srun') { $mode = '600' }
        elseif ($rel -match '\.sh$' -or $rel -match '/uci-defaults/' -or $rel -match '/init\.d/') { $mode = '755' }
        $keep = ($rel -eq '/etc/config/srun')
        $list += (New-Entry $_.FullName $rel $mode $keep)
    }
    return $list
}

$entries = @()
if ($Part -eq 'core' -or $Part -eq 'all') {
    $entries += Get-CoreEntries
    $entries += (New-Entry (Join-Path $RepoRoot 'router/route-a/pppd-wrapper.sh') '/usr/share/srun/pppd-wrapper.sh' '755' $false)
    $entries += (New-Entry (Join-Path $RepoRoot 'router/diagnostics/collect-diag.sh') '/usr/share/srun/collect-diag.sh' '755' $false)
}
if ($Part -eq 'luci' -or $Part -eq 'all') {
    $entries += Get-TreeEntries (Join-Path $PkgDir 'luci-app-srun/htdocs') '/www'
    $entries += Get-TreeEntries (Join-Path $PkgDir 'luci-app-srun/root') ''
}

$missing = @()
foreach ($e in $entries) { if (-not (Test-Path -LiteralPath $e.Src)) { $missing += $e.Src } }
if ($missing.Count -gt 0) {
    throw ('缺少源文件：' + ($missing -join ', '))
}

Write-Host ("目标 {0}  组件 {1}  待部署 {2} 个文件" -f $Target, $Part, $entries.Count)

# ---------------------------------------------------------------- 暂存（统一 LF）
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$stageName = 'srun-deploy-' + $stamp
$stageDir = Join-Path ([IO.Path]::GetTempPath()) $stageName
if (Test-Path -LiteralPath $stageDir) { Remove-Item -Recurse -Force $stageDir }
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

$installLines = New-Object System.Collections.Generic.List[string]
$idx = 0
foreach ($e in $entries) {
    $name = 'f' + $idx
    $text = [IO.File]::ReadAllText($e.Src, $Utf8)
    if ($text.Contains($CRLF)) { $text = $text.Replace($CRLF, $LF) }
    [IO.File]::WriteAllText((Join-Path $stageDir $name), $text, $Utf8)

    $dst = $e.Dst
    $dir = $dst.Substring(0, $dst.LastIndexOf('/'))
    $mode = $e.Mode
    $src = '/tmp/' + $stageName + '/' + $name
    $installLines.Add("mkdir -p '$dir'")

    $keepIt = $e.Keep -and (-not $Force)
    if ($keepIt) {
        $installLines.Add("if [ -f '$dst' ]; then log 'keep   $dst'; else cp -f '$src' '$dst'; chmod $mode '$dst'; log 'push   $dst'; fi")
    }
    else {
        if ($e.Keep) {
            $installLines.Add("if [ -f '$dst' ] && [ ! -f '$dst.bak' ]; then cp -f '$dst' '$dst.bak'; log 'backup $dst.bak'; fi")
        }
        $installLines.Add("cp -f '$src' '$dst'")
        $installLines.Add("chmod $mode '$dst'")
        $installLines.Add("log 'push   $dst'")
    }
    $idx++
}

$header = @'
#!/bin/sh
# 由 package/deploy.ps1 生成：把 /tmp 里的暂存文件装到位
set -e
log() { echo "[deploy] $*"; }

'@

$uciBlock = ''
if (-not $NoUciDefaults -and $Part -ne 'luci') {
    $uciBlock = @'
if [ -f /etc/uci-defaults/90_srun ]; then
	log '执行 /etc/uci-defaults/90_srun'
	sh /etc/uci-defaults/90_srun || log 'uci-defaults 返回非 0，请看上面输出'
fi

'@
}

$luciBlock = ''
if ($Part -eq 'luci' -or $Part -eq 'all') {
    $luciBlock = @'
/etc/init.d/rpcd restart 2>/dev/null || killall -HUP rpcd 2>/dev/null || true
log 'rpcd 已重载（acl.d 生效）'
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache* 2>/dev/null || true
log 'LuCI 缓存已清理（刷新浏览器即可）'

'@
}

$checkBlock = ''
if ($Check) {
    $checkBlock = @'
log '--- /usr/libexec/srun/status.sh --text ---'
/usr/libexec/srun/status.sh --text || log 'status.sh 返回非 0'

'@
}

$footer = @'

rm -rf '/tmp/__STAGE__'
log '完成'
'@

$installScript = $header + ($installLines -join $LF) + $LF + $uciBlock + $luciBlock + $checkBlock + $footer.Replace('__STAGE__', $stageName)
[IO.File]::WriteAllText((Join-Path $stageDir 'install.sh'), $installScript, $Utf8)

if ($DryRun) {
    Write-Host ''
    Write-Host '暂存目录：'
    Write-Host ('  ' + $stageDir)
    foreach ($e in $entries) { Write-Host ("  源 {0}" -f $e.Src) ; Write-Host ("  到 {0} [{1}]" -f $e.Dst, $e.Mode) }
    Write-Host ''
    Write-Host '安装脚本（未连接路由器，可手工执行）：'
    Write-Host '----------------------------------------------------------------'
    Write-Host $installScript
    Write-Host '----------------------------------------------------------------'
    Write-Host '手工执行：'
    Write-Host ('  scp -O -r "{0}" {1}:/tmp/' -f $stageDir, $Target)
    Write-Host ('  ssh {0} sh /tmp/{1}/install.sh' -f $Target, $stageName)
    Write-Host '清理暂存：'
    Write-Host ('  Remove-Item -Recurse -Force "{0}"' -f $stageDir)
    return
}

# ---------------------------------------------------------------- 1) 推暂存目录
if (-not (Get-Command scp -ErrorAction SilentlyContinue)) {
    throw '本机 PATH 里没有 scp（Windows 可选功能里的 OpenSSH Client）'
}

$dstTmp = $Target + ':/tmp/'
$scpOk = $false
$scpOut = ''
foreach ($extra in @(@('-O'), @())) {
    $scpArgs = @() + $extra + @('-r') + @($stageDir) + @($dstTmp)
    $scpOut = (& scp @scpArgs 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0) { $scpOk = $true; break }
    if ($scpOut -notmatch 'unknown option|illegal option|invalid option') { break }
    Write-Host '  （本机 scp 不支持 -O，改用默认协议重试）'
}
if (-not $scpOk) {
    throw ('scp 失败：' + [Environment]::NewLine + $scpOut + [Environment]::NewLine + '暂存目录仍在：' + $stageDir)
}
Write-Host ('  push   /tmp/{0}/（{1} 个文件）' -f $stageName, $entries.Count)

# ---------------------------------------------------------------- 2) 在路由器上装到位
$remoteInstall = 'sh /tmp/' + $stageName + '/install.sh'
& ssh $Target $remoteInstall
if ($LASTEXITCODE -ne 0) {
    throw ('远端安装脚本返回 ' + $LASTEXITCODE + '；暂存目录 /tmp/' + $stageName + ' 仍在，可手工排查')
}

Remove-Item -Recurse -Force $stageDir -ErrorAction SilentlyContinue

Write-Host ''
Write-Host '提示：第一次 ssh 需要先接受主机指纹（先 ssh root@<router> 登录一次即可）。'
Write-Host '旧配置未确认迁移时仍走旧 wrapper；迁移可用 /usr/libexec/srun/migrate.sh --check / --confirm / --rollback。'
Write-Host '不要直接删 /etc/srun.*；回滚前先查看 migrate.sh --rollback 的备份。'
