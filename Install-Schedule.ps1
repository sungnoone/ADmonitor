#requires -Version 5.1
<#
.SYNOPSIS
  註冊 Windows Task Scheduler 工作排程，每日固定時間跑 Invoke-ADHealthCheck.ps1。

.NOTES
  跑 SYSTEM 帳號（不需網域密碼；認證在 settings.json 內顯式帶入）。
  必須以本機系統管理員身分執行。
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$scriptRoot = $PSScriptRoot
if (-not $scriptRoot) { $scriptRoot = Split-Path -Parent -Path $MyInvocation.MyCommand.Path }

$mainScript = Join-Path $scriptRoot 'Invoke-ADHealthCheck.ps1'
if (-not (Test-Path $mainScript)) { throw "找不到主程式: $mainScript" }

$settingsFile = Join-Path $scriptRoot 'Config\settings.json'
if (-not (Test-Path $settingsFile)) { throw "找不到 settings.json: $settingsFile" }

$cfg = Get-Content $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
$dailyTime = if ($cfg.Schedule.DailyTime) { [string]$cfg.Schedule.DailyTime } else { '08:00' }
$taskName  = if ($cfg.Schedule.TaskName)  { [string]$cfg.Schedule.TaskName }  else { 'ADMonitor_DailyHealthCheck' }

Write-Host ("[Install-Schedule] 任務名稱: {0}" -f $taskName)
Write-Host ("[Install-Schedule] 每日執行時間: {0}" -f $dailyTime)
Write-Host ("[Install-Schedule] 主程式: {0}" -f $mainScript)

# 移除既有同名任務
$existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host ("[Install-Schedule] 移除既有 task: {0}" -f $taskName)
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
}

$action = New-ScheduledTaskAction `
    -Execute 'powershell.exe' `
    -Argument ("-NoProfile -ExecutionPolicy Bypass -File `"{0}`"" -f $mainScript) `
    -WorkingDirectory $scriptRoot

$trigger = New-ScheduledTaskTrigger -Daily -At $dailyTime

$principal = New-ScheduledTaskPrincipal `
    -UserId 'SYSTEM' `
    -LogonType ServiceAccount `
    -RunLevel Highest

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::FromHours(1)) `
    -MultipleInstances IgnoreNew

$task = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'ADmonitor 每日 DC 健康巡檢（讀 settings.json 內 admonitor 帳密做 AD 查詢；read-only）'

Register-ScheduledTask -TaskName $taskName -InputObject $task -Force | Out-Null

Write-Host ("[Install-Schedule] 註冊成功。可在工作排程器查看 / 手動觸發: {0}" -f $taskName) -ForegroundColor Green
exit 0
