#requires -Version 5.1
<#
.SYNOPSIS
  ADmonitor 一鍵部署：環境預檢 → 安裝 RSAT → 鎖 Config ACL → 註冊排程。

.PARAMETER PreCheckOnly
  只跑預檢，不修改系統狀態。

.NOTES
  必須以本機系統管理員身分執行。
#>
[CmdletBinding()]
param(
    [switch]$PreCheckOnly
)

$ErrorActionPreference = 'Stop'

$scriptRoot = $PSScriptRoot
if (-not $scriptRoot) { $scriptRoot = Split-Path -Parent -Path $MyInvocation.MyCommand.Path }

function Write-Section { param($t) Write-Host "`n=== $t ===" -ForegroundColor Cyan }

function Test-Prerequisites {
    Write-Section '環境預檢'
    $errors = @()

    # PowerShell 版本
    if ($PSVersionTable.PSVersion -lt [Version]'5.1') {
        $errors += "PowerShell 版本不足（目前 $($PSVersionTable.PSVersion)，需 5.1+）。請先安裝 WMF 5.1: https://www.microsoft.com/download/details.aspx?id=54616"
    } else {
        Write-Host "[OK] PowerShell $($PSVersionTable.PSVersion)"
    }

    # .NET Framework
    $netRel = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -EA SilentlyContinue).Release
    if (-not $netRel) {
        $errors += '.NET Framework 4 找不到。請安裝 .NET 4.8: https://dotnet.microsoft.com/download/dotnet-framework'
    } elseif ($netRel -lt 460798) {
        $errors += ".NET Framework < 4.7（Release=$netRel）。請升級到 4.8: https://dotnet.microsoft.com/download/dotnet-framework"
    } else {
        Write-Host "[OK] .NET Framework Release=$netRel"
    }

    # 系統管理員身分
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        $errors += '本腳本需以系統管理員身分執行。請對 PowerShell 圖示按右鍵 → 以系統管理員身分執行'
    } else {
        Write-Host '[OK] 已以系統管理員身分執行'
    }

    # settings.json 必填欄位
    $settingsFile = Join-Path $scriptRoot 'Config\settings.json'
    if (-not (Test-Path $settingsFile)) {
        $errors += "找不到 Config\settings.json。請從 Config\settings.example.json 複製一份並填入密碼"
    } else {
        try {
            $cfg = Get-Content $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if (-not $cfg.Domain.QueryUser -or -not $cfg.Domain.QueryPassword) {
                $errors += 'settings.json 中 Domain.QueryUser / QueryPassword 必填'
            }
            if (-not $cfg.Mail.AppPassword) { $errors += 'settings.json 中 Mail.AppPassword 必填' }
            if (-not $cfg.Mail.From)        { $errors += 'settings.json 中 Mail.From 必填' }
            if (-not $cfg.Mail.Recipients -or @($cfg.Mail.Recipients).Count -eq 0) {
                $errors += 'settings.json 中 Mail.Recipients 不能為空'
            }
            if (-not $errors) {
                Write-Host ("[OK] settings.json 必填欄位齊全（收件人 {0} 人）" -f @($cfg.Mail.Recipients).Count)
            }
        } catch {
            $errors += "settings.json 解析失敗: $($_.Exception.Message)"
        }
    }

    # servers.csv 至少一筆 enabled
    $serversFile = Join-Path $scriptRoot 'Config\servers.csv'
    if (-not (Test-Path $serversFile)) {
        $errors += '找不到 Config\servers.csv'
    } else {
        try {
            $rows = @(Import-Csv $serversFile -Encoding UTF8 | Where-Object { $_.Enabled -eq 'true' -or $_.Enabled -eq 'TRUE' })
            if ($rows.Count -eq 0) {
                $errors += 'servers.csv 沒有任何 Enabled=true 的 DC'
            } else {
                Write-Host ("[OK] servers.csv 啟用 DC 共 {0} 台" -f $rows.Count)
            }
        } catch {
            $errors += "servers.csv 解析失敗: $($_.Exception.Message)"
        }
    }

    if ($errors) {
        Write-Host "`n=== 預檢失敗 ===" -ForegroundColor Red
        $errors | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        return $false
    }
    Write-Host '[預檢通過]' -ForegroundColor Green
    return $true
}

function Ensure-RsatAdModule {
    Write-Section 'RSAT ActiveDirectory module'
    if (Get-Module -ListAvailable -Name ActiveDirectory) {
        Write-Host '[OK] RSAT ActiveDirectory 已安裝'
        return
    }
    Write-Host '[..] 未偵測到 RSAT，準備自動安裝'

    $productType = (Get-CimInstance Win32_OperatingSystem).ProductType
    # ProductType: 1=Workstation (Win10/11), 2=DC, 3=Server (member)

    if ($productType -eq 1) {
        # Win10/11 Client：Features on Demand
        $caps = Get-WindowsCapability -Online -Name 'Rsat.ActiveDirectory.DS-LDS.Tools*' |
                Where-Object State -ne 'Installed'
        if ($caps) {
            foreach ($cap in $caps) {
                Write-Host "[..] Add-WindowsCapability $($cap.Name)"
                Add-WindowsCapability -Online -Name $cap.Name -ErrorAction Stop | Out-Null
            }
            Write-Host '[OK] Win10/11 RSAT 安裝完成'
        }
    } else {
        # Server：Install-WindowsFeature
        Import-Module ServerManager -ErrorAction SilentlyContinue
        Install-WindowsFeature -Name RSAT-AD-PowerShell -ErrorAction Stop | Out-Null
        Write-Host '[OK] Server RSAT-AD-PowerShell 安裝完成'
    }

    if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
        throw 'RSAT 安裝後仍找不到 ActiveDirectory module；請手動排查'
    }
}

function Lock-ConfigAcl {
    Write-Section '鎖定 Config 資料夾 ACL'
    $cfg = Join-Path $scriptRoot 'Config'
    if (-not (Test-Path $cfg)) {
        Write-Warning "Config 資料夾不存在: $cfg"
        return
    }
    & icacls.exe $cfg /inheritance:r /grant:r 'Administrators:(OI)(CI)F' 'SYSTEM:(OI)(CI)F' | Out-Null
    Write-Host "[OK] Config 資料夾權限已鎖定（僅 Administrators + SYSTEM）"
}

function Register-Schedule {
    Write-Section '註冊 Scheduled Task'
    $installScript = Join-Path $scriptRoot 'Install-Schedule.ps1'
    if (-not (Test-Path $installScript)) {
        throw "找不到 Install-Schedule.ps1: $installScript"
    }
    & $installScript
}

# ---------- 主流程 ----------
Write-Host "`n========== ADmonitor Setup ==========`n" -ForegroundColor Cyan
Write-Host "Script root: $scriptRoot"

$preOk = Test-Prerequisites
if (-not $preOk) {
    Write-Host "`n部署中止。請按上方指示修正後重跑 .\Setup.ps1" -ForegroundColor Red
    exit 1
}

if ($PreCheckOnly) {
    Write-Host "`n[PreCheckOnly] 只做預檢，不修改系統狀態。" -ForegroundColor Yellow
    exit 0
}

Ensure-RsatAdModule
Lock-ConfigAcl
Register-Schedule

Write-Host "`n========== 部署完成 ==========`n" -ForegroundColor Green
Write-Host '可立即手動執行驗證：' -ForegroundColor Yellow
Write-Host '  .\Test-Configuration.ps1' -ForegroundColor Yellow
Write-Host '  .\Invoke-ADHealthCheck.ps1' -ForegroundColor Yellow
exit 0
