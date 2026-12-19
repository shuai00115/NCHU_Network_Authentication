# HISTORICAL Windows validation helper (pre-2026-12-18 token model).
# DO NOT use its offset/counter assumptions to generate current Srun CHAP names.
# Current algorithm: docs/09-windows-client-analysis-and-refactor.md + package/srun-core codec.sh

[CmdletBinding()]
param(
    [string]$ConnectionName = 'SrunTest',
    [ValidateSet('timeofday', 'current', 'fixed', 'exact')]
    [string]$Mode = 'exact',
    [string]$Counter = '00000',
    [int]$Offset = 411,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$b64Path = Join-Path $scriptDir '.secrets\name.b64'

if (-not (Get-Command rasdial.exe -ErrorAction SilentlyContinue)) {
    throw 'rasdial.exe not found.'
}
if (-not (Test-Path -LiteralPath $b64Path)) {
    throw "Missing $b64Path. Run: python .\extract-name.py ..\抓包02.pcapng"
}

$b64 = (Get-Content -LiteralPath $b64Path -Raw).Trim()
$name = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64))
$m = [regex]::Match($name, '^\{S4\}([0-9a-f]{5})\r\n([0-9a-f]{16})@(.+)$')
if (-not $m.Success) {
    throw 'The extracted Name does not match the expected {S4}...CRLF...@realm pattern.'
}

$origCounter = $m.Groups[1].Value
$realm = $m.Groups[3].Value
$crlf = [string]::Concat([char]13, [char]10)
$newName = $name
$newCounter = $origCounter

function New-TimeOfDayName {
    param(
        [string]$BaseName,
        [int]$TimeOffset
    )
    $now = Get-Date
    $sod = $now.Hour * 3600 + $now.Minute * 60 + $now.Second
    $value = ($sod + $TimeOffset) -band 0xfffff
    $counter = ('{0:x5}' -f $value)
    $built = $BaseName -replace '^\{S4\}[0-9a-f]{5}', ('{S4}' + $counter)
    return [PSCustomObject]@{ Name = $built; Counter = $counter }
}

switch ($Mode) {
    'exact' {
        $newName = $name
        $newCounter = $origCounter
    }
    'fixed' {
        if ($Counter -notmatch '^[0-9a-f]{5}$') {
            throw 'Counter must be exactly 5 lowercase hex characters, e.g. 00000 or 14540.'
        }
        $newCounter = $Counter
        $newName = $name -replace '^\{S4\}[0-9a-f]{5}', ('{S4}' + $Counter)
    }
    'timeofday' {
        $built = New-TimeOfDayName -BaseName $name -TimeOffset $Offset
        $newName = $built.Name
        $newCounter = $built.Counter
    }
    'current' {
        # Historical alias; now uses the calibrated time-of-day formula.
        $built = New-TimeOfDayName -BaseName $name -TimeOffset $Offset
        $newName = $built.Name
        $newCounter = $built.Counter
    }
}

if ($Mode -eq 'exact') {
    Write-Warning 'exact mode reuses the counter from the extracted capture. Make sure that capture is fresh.'
}

if (-not $newName.Contains($crlf)) {
    throw 'Internal error: CRLF was lost while building the test name.'
}
if ($newName.Length -ne 43) {
    throw "Internal error: expected Name length 43, got $($newName.Length)."
}

Write-Host ''
Write-Host 'Srun CHAP Name test'
Write-Host '-------------------'
Write-Host ("connection      : {0}" -f $ConnectionName)
Write-Host ("mode            : {0}" -f $Mode)
Write-Host ("original counter: {0}" -f $origCounter)
Write-Host ("test counter    : {0}" -f $newCounter)
Write-Host ("realm           : {0}" -f $realm)
Write-Host ("name length     : {0}" -f $newName.Length)
Write-Host ("CRLF preserved  : {0}" -f $newName.Contains($crlf))
Write-Host ''

if ($DryRun) {
    Write-Host 'Dry run only; no password prompt, no dial.'
    exit 0
}

$secure = Read-Host -Prompt 'Password (hidden; not logged)' -AsSecureString
$plain = [Net.NetworkCredential]::new('', $secure).Password

Write-Host ''
Write-Host 'This will make ONE dial attempt. Make sure Wireshark is already capturing.'
$answer = Read-Host 'Type YES to dial, anything else to cancel'
if ($answer -ne 'YES') {
    Write-Host 'Cancelled.'
    exit 1
}

# For time-based modes, regenerate the counter at the last moment so it is fresh.
if ($Mode -eq 'timeofday' -or $Mode -eq 'current') {
    $built = New-TimeOfDayName -BaseName $name -TimeOffset $Offset
    $newName = $built.Name
    $newCounter = $built.Counter
    Write-Host ("counter at dial time: {0}" -f $newCounter)
    if (-not $newName.Contains($crlf) -or $newName.Length -ne 43) {
        throw 'Internal error: the refreshed Name lost CRLF or has the wrong length.'
    }
}

# Clean up a previous test connection if any. Failure is ignored on purpose.
& rasdial.exe $ConnectionName /disconnect 2>$null | Out-Null

$output = & rasdial.exe $ConnectionName $newName $plain 2>&1
$code = $LASTEXITCODE

$safeOutput = ($output | Out-String)
$safeOutput = $safeOutput.Replace($newName, '<full-name>').Replace($plain, '<password>')
if ($safeOutput.Trim().Length -gt 0) {
    Write-Host ''
    Write-Host 'rasdial output:'
    Write-Host $safeOutput.Trim()
}

Write-Host ''
Write-Host ("rasdial exit code: {0}" -f $code)

$entry = [PSCustomObject]@{
    time         = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
    connection   = $ConnectionName
    mode         = $Mode
    counter      = $newCounter
    exit_code    = $code
    output       = $safeOutput.Trim()
}
$logPath = Join-Path $scriptDir 'test-log.txt'
($entry | ConvertTo-Json -Compress) | Add-Content -LiteralPath $logPath -Encoding UTF8

Write-Host ("log: {0}" -f $logPath)
if ($code -eq 0) {
    Write-Host ''
    Write-Host 'If this succeeded, disconnect before the next test:'
    Write-Host ("  rasdial.exe {0} /disconnect" -f $ConnectionName)
}
exit $code
