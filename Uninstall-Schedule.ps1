#requires -Version 5.1
<#
.SYNOPSIS
  移除 ADmonitor 的 Windows Task Scheduler 工作。
.NOTES
  必須以本機系統管理員身分執行。
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptRoot = $PSScriptRoot
if (-not $scriptRoot) { $scriptRoot = Split-Path -Parent -Path $MyInvocation.MyCommand.Path }

$settingsFile = Join-Path $scriptRoot 'Config\settings.json'
if (-not (Test-Path $settingsFile)) { throw "找不到 settings.json: $settingsFile" }
$cfg = Get-Content $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
$taskName = if ($cfg.Schedule.TaskName) { [string]$cfg.Schedule.TaskName } else { 'ADMonitor_DailyHealthCheck' }

$existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if (-not $existing) {
    Write-Host ("[Uninstall-Schedule] 無此任務: {0}" -f $taskName)
    exit 0
}

Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
Write-Host ("[Uninstall-Schedule] 已移除任務: {0}" -f $taskName) -ForegroundColor Green
exit 0
