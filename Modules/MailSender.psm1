#requires -Version 5.1
<#
.SYNOPSIS
  寄送 ADmonitor HTML 報告。Gmail SMTP / STARTTLS / 強制 TLS 1.2+。
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 模組載入時即強制使用 TLS 1.2+（2012R2 / .NET 4.5/4.6 環境必要；新版環境多寫一行也無害）
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    # Tls13 在新版 .NET 才有；不存在會擲錯，故包 try
    if ([enum]::IsDefined([Net.SecurityProtocolType], 'Tls13')) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls13
    }
} catch {
    Write-Warning "MailSender: 無法強制 TLS 1.2+（$_）"
}

function Send-AdMonitorMail {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$MailSettings,
        [Parameter(Mandatory)][string]$Subject,
        [Parameter(Mandatory)][string]$HtmlBody,
        [int]$RetryCount = 1
    )

    if (-not $MailSettings.Recipients -or $MailSettings.Recipients.Count -eq 0) {
        throw 'Send-AdMonitorMail: Recipients 為空'
    }
    if (-not $MailSettings.AppPassword) {
        throw 'Send-AdMonitorMail: AppPassword 為空'
    }
    if (-not $MailSettings.From) {
        throw 'Send-AdMonitorMail: From 為空'
    }

    $secure = ConvertTo-SecureString -String $MailSettings.AppPassword -AsPlainText -Force
    $cred   = New-Object System.Management.Automation.PSCredential ($MailSettings.From, $secure)

    # 直接用純 email；display name 透過 MailMessage 物件後處理（Send-MailMessage 對 'Name <email>' 字串解析會擲錯）
    $params = @{
        SmtpServer  = $MailSettings.SmtpServer
        Port        = [int]$MailSettings.SmtpPort
        UseSsl      = $true
        Credential  = $cred
        From        = [string]$MailSettings.From
        To          = @($MailSettings.Recipients)
        Subject     = $Subject
        Body        = $HtmlBody
        BodyAsHtml  = $true
        Encoding    = [System.Text.Encoding]::UTF8
        ErrorAction = 'Stop'
    }
    if ($MailSettings.Cc -and $MailSettings.Cc.Count -gt 0) {
        $params.Cc = @($MailSettings.Cc)
    }

    $attempts = 0
    $maxAttempts = 1 + [int]$RetryCount
    $lastError = $null
    while ($attempts -lt $maxAttempts) {
        $attempts++
        try {
            # Send-MailMessage 在 PS 5.1 仍可用且穩定；PS 7+ 會警告但不擋（在我們的目標環境是 PS 5.1）
            Send-MailMessage @params
            return [pscustomobject]@{ Success = $true; Attempts = $attempts; Error = $null }
        } catch {
            $lastError = $_
            if ($attempts -lt $maxAttempts) {
                Start-Sleep -Seconds 5
            }
        }
    }
    return [pscustomobject]@{ Success = $false; Attempts = $attempts; Error = $lastError.Exception.Message }
}

Export-ModuleMember -Function Send-AdMonitorMail
