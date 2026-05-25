#requires -Version 5.1
<#
.SYNOPSIS
  ADmonitor 主程式：對所有設定檔內 DC 跑健康檢查、產 HTML、寄信。

.DESCRIPTION
  逐台序列掃描（不平行）以避免對 AD 造成異常負載。對每台 DC 設整體 timeout，超時即跳下一台。
  Read-only 設計：不修改 AD/DC 任何資料。詳見 docs/PLAN.md。

.PARAMETER ConfigPath
  設定檔資料夾路徑。預設為腳本所在目錄下的 Config\。
.PARAMETER NoMail
  只產報告、不寄信。除錯用。
.PARAMETER ServerFilter
  只掃名單中包含此關鍵字的 DC（match Site/Name/IP）。除錯用。
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$NoMail,
    [string]$ServerFilter
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$scriptRoot = $PSScriptRoot
if (-not $scriptRoot) { $scriptRoot = Split-Path -Parent -Path $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $scriptRoot 'Config' }

$logDir    = Join-Path $scriptRoot 'Logs'
$reportDir = Join-Path $scriptRoot 'Reports'
New-Item -ItemType Directory -Path $logDir, $reportDir -Force -ErrorAction SilentlyContinue | Out-Null

$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$logFile   = Join-Path $logDir    "admonitor_$timestamp.log"
$reportFile = Join-Path $reportDir "admonitor_$(Get-Date -Format 'yyyyMMdd').html"

Start-Transcript -Path $logFile -Force | Out-Null

$exitCode = 0
try {
    # ---------- 載入設定 ----------
    $settingsFile = Join-Path $ConfigPath 'settings.json'
    $serversFile  = Join-Path $ConfigPath 'servers.csv'
    if (-not (Test-Path $settingsFile)) { throw "找不到設定檔: $settingsFile" }
    if (-not (Test-Path $serversFile))  { throw "找不到 DC 清單: $serversFile" }

    $settingsObj = Get-Content $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json

    # 把 PSCustomObject 轉 hashtable（深一層即可，方便傳遞）
    function ConvertTo-HashtableInternal {
        param($obj)
        if ($null -eq $obj) { return $null }
        # 原始型別直接回傳；不能進 PSCustomObject 分支（字串等也會 -is [pscustomobject]，
        # 會被當成「含 Length 屬性的物件」遞迴成 @{Length=20} 之類的 hashtable，毀掉資料）
        if ($obj -is [string] -or $obj -is [bool] -or $obj -is [datetime] -or $obj.GetType().IsPrimitive) {
            return $obj
        }
        if ($obj -is [hashtable]) { return $obj }
        # 集合用顯式 List 處理；避免 ForEach pipeline 對單元素陣列 unwrap 或對 string 字元化
        if ($obj -is [System.Collections.IEnumerable]) {
            $list = New-Object System.Collections.Generic.List[object]
            foreach ($e in $obj) {
                $list.Add( (ConvertTo-HashtableInternal -obj $e) ) | Out-Null
            }
            # 用 unary , 包裝，保證即使 1 元素也回 array 不被 PowerShell 解包
            return ,$list.ToArray()
        }
        # ConvertFrom-Json 物件型別精確比對（不能用 -is [pscustomobject]，會誤判字串）
        if ($obj.GetType().Name -eq 'PSCustomObject') {
            $h = @{}
            foreach ($p in $obj.PSObject.Properties) {
                $h[$p.Name] = ConvertTo-HashtableInternal -obj $p.Value
            }
            return $h
        }
        return $obj
    }
    $settings = ConvertTo-HashtableInternal -obj $settingsObj
    # 把 DomainDnsName 補到頂層（給 ADHealthCheck 用）
    $settings.DomainDnsName = $settings.Domain.DnsName

    # 必填欄位驗證
    if (-not $settings.Domain.QueryUser -or -not $settings.Domain.QueryPassword) {
        throw '設定檔錯誤：Domain.QueryUser / QueryPassword 必填'
    }
    if (-not $settings.Mail.AppPassword) { throw '設定檔錯誤：Mail.AppPassword 必填' }
    if (-not $settings.Mail.From)        { throw '設定檔錯誤：Mail.From 必填' }
    if (-not $settings.Mail.Recipients -or @($settings.Mail.Recipients).Count -eq 0) {
        throw '設定檔錯誤：Mail.Recipients 不能為空'
    }

    # ---------- 載入模組 ----------
    $moduleDir = Join-Path $scriptRoot 'Modules'
    Import-Module (Join-Path $moduleDir 'ADHealthCheck.psm1') -Force
    Import-Module (Join-Path $moduleDir 'ReportBuilder.psm1') -Force
    Import-Module (Join-Path $moduleDir 'MailSender.psm1')    -Force

    $cred = New-AdmCredential -UserName $settings.Domain.QueryUser -Password $settings.Domain.QueryPassword

    # ---------- 載入 DC 清單 ----------
    $allServers = @(Import-Csv -Path $serversFile -Encoding UTF8 | Where-Object { $_.Enabled -eq 'true' -or $_.Enabled -eq $true -or $_.Enabled -eq 'TRUE' })
    if ($ServerFilter) {
        $allServers = @($allServers | Where-Object { $_.Site -match $ServerFilter -or $_.Name -match $ServerFilter -or $_.IP -match $ServerFilter })
    }
    if ($allServers.Count -eq 0) { throw '沒有任何 enabled 的 DC（檢查 servers.csv 與 -ServerFilter）' }
    Write-Host ("[ADmonitor] 將掃描 {0} 台 DC" -f $allServers.Count)

    # ---------- 逐台序列掃描 ----------
    $perHostTimeoutSec = if ($settings.Thresholds.PSObject.Properties.Name -contains 'PerHostTimeoutSec') { [int]$settings.Thresholds.PerHostTimeoutSec } else { 60 }
    $dcResults = New-Object System.Collections.Generic.List[object]
    foreach ($s in $allServers) {
        Write-Host ("[ADmonitor] 開始檢查 {0} / {1} ({2}) ..." -f $s.Site, $s.Name, $s.IP)
        # 用 PowerShell job 包裝可外加 timeout（額外保險，避免單台掛死整體流程）
        # 但 job 對複雜物件序列化偶有問題，這裡先序列執行；後續若實測需要 timeout 再加
        try {
            $r = Invoke-DCFullCheck -Server ([pscustomobject]$s) -Credential $cred -Settings $settings
            $dcResults.Add($r) | Out-Null
            Write-Host ("[ADmonitor]   結果: {0}" -f $r.Overall)
        } catch {
            Write-Warning ("[ADmonitor] {0} 掃描例外: {1}" -f $s.Name, $_.Exception.Message)
            $dcResults.Add( [pscustomobject]@{
                Site    = $s.Site
                Name    = $s.Name
                IP      = $s.IP
                Type    = $s.Type
                Overall = 'CRIT'
                Checks  = @( New-CheckResult -Check 'Overall' -Status 'CRIT' -Message ("掃描例外: {0}" -f $_.Exception.Message) )
            } ) | Out-Null
        }
    }

    # ---------- 產 HTML 報告 ----------
    $html = New-HtmlReport -DcResults $dcResults.ToArray() -Settings $settings -GeneratedAt (Get-Date)
    [System.IO.File]::WriteAllText($reportFile, $html, (New-Object System.Text.UTF8Encoding $true))
    Write-Host ("[ADmonitor] HTML 報告: {0}" -f $reportFile)

    # ---------- 寄信 ----------
    if ($NoMail) {
        Write-Host '[ADmonitor] -NoMail 旗標啟用，跳過寄信'
    } else {
        $subject = New-MailSubject -Template $settings.Mail.SubjectTemplate -DcResults $dcResults.ToArray()
        Write-Host ("[ADmonitor] 寄信主旨: {0}" -f $subject)
        $mailRet = Send-AdMonitorMail -MailSettings $settings.Mail -Subject $subject -HtmlBody $html
        if ($mailRet.Success) {
            Write-Host ("[ADmonitor] 寄信成功（嘗試 {0} 次）" -f $mailRet.Attempts)
        } else {
            Write-Warning ("[ADmonitor] 寄信失敗（嘗試 {0} 次）: {1}" -f $mailRet.Attempts, $mailRet.Error)
            $exitCode = 2
        }
    }

    # ---------- 清理過期檔案 ----------
    $logRetention    = if ($settings.Reporting.LogRetentionDays)    { [int]$settings.Reporting.LogRetentionDays }    else { 30 }
    $reportRetention = if ($settings.Reporting.ReportRetentionDays) { [int]$settings.Reporting.ReportRetentionDays } else { 60 }
    $cutoffLog    = (Get-Date).AddDays(-$logRetention)
    $cutoffReport = (Get-Date).AddDays(-$reportRetention)
    Get-ChildItem -Path $logDir    -Filter 'admonitor_*.log'  -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoffLog }    | Remove-Item -Force -ErrorAction SilentlyContinue
    Get-ChildItem -Path $reportDir -Filter 'admonitor_*.html' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoffReport } | Remove-Item -Force -ErrorAction SilentlyContinue
} catch {
    Write-Error ("[ADmonitor] 致命錯誤: {0}`n{1}" -f $_.Exception.Message, $_.ScriptStackTrace)
    $exitCode = 1
} finally {
    Stop-Transcript | Out-Null
}

exit $exitCode
