#requires -Version 5.1
<#
.SYNOPSIS
  ADmonitor 預檢腳本：讀設定檔、ping 全部 DC、對隨機一台跑完整檢查、寄一封測試信。
  專門用來在第一次部署或設定變更後做端到端驗證。

.PARAMETER NoMail
  跳過寄信步驟。
#>
[CmdletBinding()]
param(
    [switch]$NoMail
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$scriptRoot = $PSScriptRoot
if (-not $scriptRoot) { $scriptRoot = Split-Path -Parent -Path $MyInvocation.MyCommand.Path }

function Write-Section { param($t) Write-Host "`n=== $t ===" -ForegroundColor Cyan }

# ---------- 載入設定 ----------
Write-Section '載入設定檔'
$settingsFile = Join-Path $scriptRoot 'Config\settings.json'
$serversFile  = Join-Path $scriptRoot 'Config\servers.csv'
foreach ($f in $settingsFile, $serversFile) {
    if (-not (Test-Path $f)) { throw "找不到: $f" }
}
$cfg = Get-Content $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
Write-Host ("[OK] settings.json：寄件人 {0}，收件人 {1} 人，每日 {2}" -f $cfg.Mail.From, @($cfg.Mail.Recipients).Count, $cfg.Schedule.DailyTime)

$servers = @(Import-Csv $serversFile -Encoding UTF8 | Where-Object { $_.Enabled -eq 'true' -or $_.Enabled -eq 'TRUE' })
Write-Host ("[OK] servers.csv：啟用 DC {0} 台" -f $servers.Count)

# ---------- 載入模組 ----------
Write-Section '載入 PowerShell 模組'
$moduleDir = Join-Path $scriptRoot 'Modules'
Import-Module (Join-Path $moduleDir 'ADHealthCheck.psm1') -Force
Import-Module (Join-Path $moduleDir 'ReportBuilder.psm1') -Force
Import-Module (Join-Path $moduleDir 'MailSender.psm1')    -Force
Write-Host '[OK] 三個模組均已載入'

# ---------- Ping 全部 DC ----------
Write-Section ("Ping 全部 {0} 台 DC" -f $servers.Count)
$pingFailed = 0
foreach ($s in $servers) {
    $r = Test-DCConnectivity -IP $s.IP -TimeoutMs ([int]$cfg.Thresholds.PingTimeoutMs)
    if ($r.Status -eq 'OK') {
        $statusColor = 'Green'
    } else {
        $statusColor = 'Red'
        $pingFailed++
    }
    Write-Host ("  [{0}] {1,-22} {2,-15} : {3}" -f $r.Status, ("$($s.Site)/$($s.Name)"), $s.IP, $r.Message) -ForegroundColor $statusColor
}
$summaryColor = if ($pingFailed -eq 0) { 'Green' } else { 'Yellow' }
Write-Host ("[結果] 失敗 {0} / {1}" -f $pingFailed, $servers.Count) -ForegroundColor $summaryColor

# ---------- 對第一台 enabled DC 跑完整檢查 ----------
$firstFull = ($servers | Where-Object { $_.Type -eq 'Full' } | Select-Object -First 1)
if (-not $firstFull) { $firstFull = $servers[0] }
Write-Section ("對 {0}/{1} ({2}) 跑完整檢查" -f $firstFull.Site, $firstFull.Name, $firstFull.IP)

$cred = New-AdmCredential -UserName $cfg.Domain.QueryUser -Password $cfg.Domain.QueryPassword

# 把 PSCustomObject 轉 hashtable 給 Invoke-DCFullCheck
function ConvertTo-HashtableInternal { param($obj)
    if ($null -eq $obj) { return $null }
    # 原始型別優先排除（字串等也會 -is [pscustomobject]，會被當成「含 Length 屬性的物件」毀資料）
    if ($obj -is [string] -or $obj -is [bool] -or $obj -is [datetime] -or $obj.GetType().IsPrimitive) {
        return $obj
    }
    if ($obj -is [hashtable]) { return $obj }
    # 集合用顯式 List 處理；避免 ForEach pipeline 對單元素陣列 unwrap 或對 string 字元化
    if ($obj -is [System.Collections.IEnumerable]) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($e in $obj) { $list.Add( (ConvertTo-HashtableInternal -obj $e) ) | Out-Null }
        return ,$list.ToArray()
    }
    if ($obj.GetType().Name -eq 'PSCustomObject') {
        $h = @{}; foreach ($p in $obj.PSObject.Properties) { $h[$p.Name] = ConvertTo-HashtableInternal -obj $p.Value }
        return $h
    }
    return $obj
}
$settingsHt = ConvertTo-HashtableInternal -obj $cfg
$settingsHt.DomainDnsName = $settingsHt.Domain.DnsName

$dcResult = Invoke-DCFullCheck -Server ([pscustomobject]$firstFull) -Credential $cred -Settings $settingsHt
Write-Host "`n各檢查項結果：" -ForegroundColor Cyan
foreach ($c in $dcResult.Checks) {
    $color = switch ($c.Status) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'CRIT' { 'Red' } default { 'Gray' } }
    Write-Host ("  [{0,-7}] {1,-22} {2,5}ms  {3}" -f $c.Status, $c.Check, $c.DurationMs, $c.Message) -ForegroundColor $color
}
Write-Host ("`n整體: {0}" -f $dcResult.Overall) -ForegroundColor Cyan

# ---------- 寄測試信 ----------
if ($NoMail) {
    Write-Host "`n[NoMail] 跳過寄信步驟" -ForegroundColor Yellow
    exit 0
}

Write-Section '寄測試信'
$testHtml = New-HtmlReport -DcResults @($dcResult) -Settings $settingsHt -GeneratedAt (Get-Date)
$subject = '[AD健康報告] 測試 ' + (Get-Date -Format 'yyyy-MM-dd HH:mm')
Write-Host ("收件人: {0}" -f (($cfg.Mail.Recipients) -join ', '))
$mailRet = Send-AdMonitorMail -MailSettings $settingsHt.Mail -Subject $subject -HtmlBody $testHtml
if ($mailRet.Success) {
    Write-Host ("[OK] 寄信成功（嘗試 {0} 次）" -f $mailRet.Attempts) -ForegroundColor Green
    exit 0
} else {
    Write-Host ("[FAIL] 寄信失敗（嘗試 {0} 次）: {1}" -f $mailRet.Attempts, $mailRet.Error) -ForegroundColor Red
    exit 2
}
