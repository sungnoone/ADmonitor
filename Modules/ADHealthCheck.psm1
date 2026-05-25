#requires -Version 5.1
<#
.SYNOPSIS
  ADmonitor 健康檢查核心模組。每個 Test-/Get-/Invoke- 函式對單台 DC 執行一項檢查，回傳統一格式的結果物件。

.DESCRIPTION
  Read-only 設計：所有對 AD/DC 的操作都僅讀取狀態，不修改任何資料。
  禁用動詞：Set/New/Remove/Sync/Add/Move/Disable/Enable/Reset 開頭的 cmdlet 對 AD/DC 一律不准用。
  詳見 docs/PLAN.md「Read-Only 保證」章節。
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 載入 LDAP .NET 程式集（M3 起多處需要）
Add-Type -AssemblyName System.DirectoryServices.Protocols

# ---------- 結果物件樣板 ----------
function New-CheckResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Check,
        [Parameter(Mandatory)] [ValidateSet('OK','WARN','CRIT','UNKNOWN')] [string] $Status,
        [string] $Message = '',
        $Detail = $null,
        [int] $DurationMs = 0,
        [datetime] $StartedAt = [datetime]::UtcNow
    )
    [pscustomobject]@{
        Check      = $Check
        Status     = $Status
        Message    = $Message
        Detail     = $Detail
        DurationMs = $DurationMs
        StartedAt  = $StartedAt
    }
}

# ---------- 共用 helper ----------

function New-AdmCredential {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $UserName,
        [Parameter(Mandatory)] [string] $Password
    )
    if (-not $UserName -or -not $Password) {
        throw 'New-AdmCredential: UserName/Password 不能為空'
    }
    $secure = ConvertTo-SecureString -String $Password -AsPlainText -Force
    New-Object System.Management.Automation.PSCredential ($UserName, $secure)
}

function New-AdmCimSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ComputerName,
        [Parameter(Mandatory)] [pscredential] $Credential,
        [int] $OperationTimeoutSec = 30
    )
    $opt = New-CimSessionOption -Protocol Dcom
    New-CimSession -ComputerName $ComputerName -Credential $Credential -SessionOption $opt -OperationTimeoutSec $OperationTimeoutSec
}

function Invoke-Timed {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Check,
        [Parameter(Mandatory)] [scriptblock] $Action
    )
    $start = [datetime]::UtcNow
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $result = & $Action
        $sw.Stop()
        if ($null -eq $result) {
            return (New-CheckResult -Check $Check -Status 'UNKNOWN' -Message 'no result' -DurationMs $sw.ElapsedMilliseconds -StartedAt $start)
        }
        if (-not ($result.PSObject.Properties.Name -contains 'Status')) {
            return (New-CheckResult -Check $Check -Status 'UNKNOWN' -Message 'invalid result shape' -Detail $result -DurationMs $sw.ElapsedMilliseconds -StartedAt $start)
        }
        if (-not $result.DurationMs) { $result.DurationMs = $sw.ElapsedMilliseconds }
        if (-not $result.StartedAt)  { $result.StartedAt  = $start }
        return $result
    } catch {
        $sw.Stop()
        return (New-CheckResult -Check $Check -Status 'CRIT' -Message ("exception: {0}" -f $_.Exception.Message) -Detail $_.ToString() -DurationMs $sw.ElapsedMilliseconds -StartedAt $start)
    }
}

# 私用：建立 LDAP / LDAPS 連線（read-only bind 用）
# Target 應該是 FQDN（讓 Kerberos SPN 對得上），用 IP 連時 DC 多半會回「認證無效」
function New-LdapConnectionInternal {
    param(
        [Parameter(Mandatory)] [string] $Target,
        [Parameter(Mandatory)] [int] $Port,
        [Parameter(Mandatory)] [pscredential] $Credential,
        [bool] $UseSsl = $false,
        [int] $TimeoutSec = 10
    )
    $id = New-Object System.DirectoryServices.Protocols.LdapDirectoryIdentifier($Target, $Port)
    # 顯式拆 domain\user → NetworkCredential 三參數版（避免某些 SSPI 路徑誤判）
    $rawUser = $Credential.UserName
    if ($rawUser -match '^([^\\]+)\\(.+)$') {
        $netCred = New-Object System.Net.NetworkCredential($Matches[2], $Credential.Password, $Matches[1])
    } else {
        $netCred = New-Object System.Net.NetworkCredential($rawUser, $Credential.Password)
    }
    $conn = New-Object System.DirectoryServices.Protocols.LdapConnection($id, $netCred)
    $conn.AuthType = [System.DirectoryServices.Protocols.AuthType]::Negotiate
    $conn.SessionOptions.ProtocolVersion = 3
    $conn.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
    if ($UseSsl) {
        $conn.SessionOptions.SecureSocketLayer = $true
        # 接受所有伺服器憑證（健康檢查用，憑證問題另外回 WARN，不擋整體）
        $cb = [System.DirectoryServices.Protocols.VerifyServerCertificateCallback]{
            param($connection, $cert)
            return $true
        }
        $conn.SessionOptions.VerifyServerCertificate = $cb
    } else {
        # DC 預設要求 LDAP signing（KB5005413 後的 Windows hardening baseline）；
        # 非 SSL 路徑必須開 Signing/Sealing 才不會被拒（錯誤訊息會誤報為「認證無效」）
        $conn.SessionOptions.Signing = $true
        $conn.SessionOptions.Sealing = $true
    }
    return $conn
}

# ---------- M3：連通性與基本檢查 ----------

function Test-DCConnectivity {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$IP, [int]$TimeoutMs = 1500)
    Invoke-Timed -Check 'Connectivity' -Action {
        $ping = New-Object System.Net.NetworkInformation.Ping
        $success = 0
        $attempts = 2
        $rttList = New-Object System.Collections.Generic.List[int]
        $errors = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $attempts; $i++) {
            try {
                $reply = $ping.Send($IP, $TimeoutMs)
                if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    $success++
                    $rttList.Add([int]$reply.RoundtripTime) | Out-Null
                } else {
                    $errors.Add($reply.Status.ToString()) | Out-Null
                }
            } catch {
                $errors.Add($_.Exception.Message) | Out-Null
            }
        }
        $ping.Dispose()
        if ($success -ge 1) {
            $avgRtt = if ($rttList.Count -gt 0) { [int](($rttList | Measure-Object -Average).Average) } else { -1 }
            New-CheckResult -Check 'Connectivity' -Status 'OK' `
                -Message ("ping {0}: {1}/{2} 成功，平均 {3}ms" -f $IP, $success, $attempts, $avgRtt) `
                -Detail @{ IP = $IP; Success = $success; Attempts = $attempts; AvgRttMs = $avgRtt; Errors = $errors.ToArray() }
        } else {
            New-CheckResult -Check 'Connectivity' -Status 'CRIT' `
                -Message ("ping {0} 全部失敗: {1}" -f $IP, ($errors -join '; ')) `
                -Detail @{ IP = $IP; Success = 0; Attempts = $attempts; Errors = $errors.ToArray() }
        }
    }
}

function Test-DCPorts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$IP,
        [int[]]$Ports = @(53,88,135,389,445,464,636,3268,3269,9389),
        [int]$TimeoutMs = 3000
    )
    Invoke-Timed -Check 'Ports' -Action {
        $open = New-Object System.Collections.Generic.List[int]
        $closed = New-Object System.Collections.Generic.List[int]
        foreach ($p in $Ports) {
            $client = $null
            try {
                $client = New-Object System.Net.Sockets.TcpClient
                $iar = $client.BeginConnect($IP, $p, $null, $null)
                $ok = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
                if ($ok -and $client.Connected) {
                    $client.EndConnect($iar)
                    $open.Add($p) | Out-Null
                } else {
                    $closed.Add($p) | Out-Null
                }
            } catch {
                $closed.Add($p) | Out-Null
            } finally {
                if ($null -ne $client) { try { $client.Close() } catch { } }
            }
        }
        if ($closed.Count -eq 0) {
            New-CheckResult -Check 'Ports' -Status 'OK' `
                -Message ("全部 {0} 個 port 通: {1}" -f $open.Count, ($open -join ',')) `
                -Detail @{ Open = $open.ToArray(); Closed = @() }
        } else {
            New-CheckResult -Check 'Ports' -Status 'CRIT' `
                -Message ("關鍵 port 不通 ({0}): {1}" -f $closed.Count, ($closed -join ',')) `
                -Detail @{ Open = $open.ToArray(); Closed = $closed.ToArray() }
        }
    }
}

function Test-DCDns {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$IP, [Parameter(Mandatory)][string]$DomainDnsName)
    Invoke-Timed -Check 'DNS' -Action {
        try {
            $r = Resolve-DnsName -Server $IP -Name $DomainDnsName -Type SOA -DnsOnly -QuickTimeout -ErrorAction Stop
            if (-not $r) {
                return (New-CheckResult -Check 'DNS' -Status 'CRIT' -Message ("DNS 查詢無結果: {0}" -f $DomainDnsName))
            }
            $primary = ''
            foreach ($rec in $r) {
                if ($rec.PSObject.Properties.Name -contains 'PrimaryServer' -and $rec.PrimaryServer) { $primary = $rec.PrimaryServer; break }
                if ($rec.PSObject.Properties.Name -contains 'NameHost'      -and $rec.NameHost)      { $primary = $rec.NameHost; break }
            }
            New-CheckResult -Check 'DNS' -Status 'OK' `
                -Message ("DNS SOA 回應: {0}" -f $primary) `
                -Detail @{ Server = $IP; QueryName = $DomainDnsName; Primary = $primary }
        } catch {
            New-CheckResult -Check 'DNS' -Status 'CRIT' -Message ("DNS 查詢失敗: {0}" -f $_.Exception.Message)
        }
    }
}

function Test-DCLdapBind {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Fqdn, [Parameter(Mandatory)][pscredential]$Credential)
    Invoke-Timed -Check 'LDAP' -Action {
        $conn = $null
        try {
            $conn = New-LdapConnectionInternal -Target $Fqdn -Port 389 -Credential $Credential -UseSsl:$false -TimeoutSec 10
            $conn.Bind()
            New-CheckResult -Check 'LDAP' -Status 'OK' -Message 'LDAP bind 成功 (port 389)'
        } catch {
            New-CheckResult -Check 'LDAP' -Status 'CRIT' -Message ("LDAP bind 失敗: {0}" -f $_.Exception.Message)
        } finally {
            if ($null -ne $conn) { try { $conn.Dispose() } catch { } }
        }
    }
}

function Test-DCLdapsBind {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Fqdn, [Parameter(Mandatory)][pscredential]$Credential)
    Invoke-Timed -Check 'LDAPS' -Action {
        $conn = $null
        try {
            $conn = New-LdapConnectionInternal -Target $Fqdn -Port 636 -Credential $Credential -UseSsl:$true -TimeoutSec 10
            $conn.Bind()
            New-CheckResult -Check 'LDAPS' -Status 'OK' -Message 'LDAPS bind 成功 (port 636)'
        } catch {
            # LDAPS 失敗只給 WARN（憑證問題不擋整體健康判定）
            New-CheckResult -Check 'LDAPS' -Status 'WARN' -Message ("LDAPS bind 失敗: {0}" -f $_.Exception.Message)
        } finally {
            if ($null -ne $conn) { try { $conn.Dispose() } catch { } }
        }
    }
}

function Get-DCTimeSkew {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Fqdn,
        [Parameter(Mandatory)][pscredential]$Credential,
        [int]$WarnSec = 60,
        [int]$CritSec = 300
    )
    Invoke-Timed -Check 'TimeSkew' -Action {
        $conn = $null
        try {
            $conn = New-LdapConnectionInternal -Target $Fqdn -Port 389 -Credential $Credential -UseSsl:$false -TimeoutSec 10
            $conn.Bind()
            # rootDSE base 查 currentTime
            $req = New-Object System.DirectoryServices.Protocols.SearchRequest('', '(objectClass=*)', 'Base', @('currentTime'))
            $resp = $conn.SendRequest($req)
            if ($resp.Entries.Count -lt 1) {
                return (New-CheckResult -Check 'TimeSkew' -Status 'CRIT' -Message 'rootDSE 無回應')
            }
            $entry = $resp.Entries[0]
            if (-not $entry.Attributes.Contains('currentTime')) {
                return (New-CheckResult -Check 'TimeSkew' -Status 'CRIT' -Message 'rootDSE 無 currentTime 屬性')
            }
            $rawTime = $entry.Attributes['currentTime'][0]
            # AD 的 currentTime 為 Generalized-Time: yyyyMMddHHmmss.0Z
            $dcTime = [datetime]::ParseExact(
                $rawTime,
                'yyyyMMddHHmmss.0Z',
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
            )
            $now = [datetime]::UtcNow
            $skewSec = [int][math]::Abs(($now - $dcTime).TotalSeconds)
            $msg = "DC 時間 {0:o}, 本機 {1:o}, 差距 {2}s" -f $dcTime, $now, $skewSec
            $status = if ($skewSec -ge $CritSec) { 'CRIT' } elseif ($skewSec -ge $WarnSec) { 'WARN' } else { 'OK' }
            New-CheckResult -Check 'TimeSkew' -Status $status -Message $msg `
                -Detail @{ DcTime = $dcTime; LocalTime = $now; SkewSec = $skewSec; WarnSec = $WarnSec; CritSec = $CritSec }
        } catch {
            New-CheckResult -Check 'TimeSkew' -Status 'CRIT' -Message ("時間偏移檢查失敗: {0}" -f $_.Exception.Message)
        } finally {
            if ($null -ne $conn) { try { $conn.Dispose() } catch { } }
        }
    }
}

# ---------- M4：WMI / SMB 共用 / 事件 log ----------

function Get-DCServices {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Fqdn,
        [Parameter(Mandatory)][pscredential]$Credential,
        [string[]]$ServiceNames = @('NTDS','DNS','Kdc','Netlogon','W32Time','DFSR')
    )
    Invoke-Timed -Check 'Services' -Action {
        $cs = $null
        try {
            $cs = New-AdmCimSession -ComputerName $Fqdn -Credential $Credential -OperationTimeoutSec 30
            $filter = ($ServiceNames | ForEach-Object { "Name='$_'" }) -join ' OR '
            $svcs = Get-CimInstance -CimSession $cs -ClassName Win32_Service -Filter $filter -ErrorAction Stop
            $byName = @{}
            foreach ($s in $svcs) { $byName[$s.Name] = $s }
            $missing  = New-Object System.Collections.Generic.List[string]
            $stopped  = New-Object System.Collections.Generic.List[string]
            $running  = New-Object System.Collections.Generic.List[string]
            $detail   = New-Object System.Collections.Generic.List[object]
            foreach ($n in $ServiceNames) {
                if ($byName.ContainsKey($n)) {
                    $s = $byName[$n]
                    $detail.Add( [pscustomobject]@{ Name = $n; State = $s.State; StartMode = $s.StartMode; DisplayName = $s.DisplayName } ) | Out-Null
                    if ($s.State -eq 'Running') { $running.Add($n) | Out-Null } else { $stopped.Add("$n($($s.State))") | Out-Null }
                } else {
                    # DFSR 在某些舊版可能仍是 NTFRS；不算嚴重，只記錄
                    $missing.Add($n) | Out-Null
                }
            }
            if ($stopped.Count -gt 0) {
                New-CheckResult -Check 'Services' -Status 'CRIT' `
                    -Message ("非運作中的關鍵服務: {0}" -f ($stopped -join ', ')) `
                    -Detail @{ Running = $running.ToArray(); Stopped = $stopped.ToArray(); Missing = $missing.ToArray(); Items = $detail.ToArray() }
            } elseif ($missing.Count -gt 0) {
                New-CheckResult -Check 'Services' -Status 'WARN' `
                    -Message ("找不到部分服務（可能版本差異）: {0}" -f ($missing -join ', ')) `
                    -Detail @{ Running = $running.ToArray(); Stopped = @(); Missing = $missing.ToArray(); Items = $detail.ToArray() }
            } else {
                New-CheckResult -Check 'Services' -Status 'OK' `
                    -Message ("全部 {0} 個服務 Running" -f $running.Count) `
                    -Detail @{ Running = $running.ToArray(); Items = $detail.ToArray() }
            }
        } catch {
            New-CheckResult -Check 'Services' -Status 'CRIT' -Message ("WMI/服務查詢失敗: {0}" -f $_.Exception.Message)
        } finally {
            if ($null -ne $cs) { try { Remove-CimSession -CimSession $cs -ErrorAction SilentlyContinue } catch { } }
        }
    }
}

function Get-DCDiskSpace {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Fqdn,
        [Parameter(Mandatory)][pscredential]$Credential,
        [int]$WarnPct = 20,
        [int]$CritPct = 10
    )
    Invoke-Timed -Check 'Disk' -Action {
        $cs = $null
        try {
            $cs = New-AdmCimSession -ComputerName $Fqdn -Credential $Credential -OperationTimeoutSec 30
            # DriveType=3 是 fixed drive
            $disks = Get-CimInstance -CimSession $cs -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop
            if (-not $disks) {
                return (New-CheckResult -Check 'Disk' -Status 'UNKNOWN' -Message '找不到任何固定磁碟')
            }
            $items = New-Object System.Collections.Generic.List[object]
            $worst = 'OK'
            foreach ($d in $disks) {
                $sizeGb = [math]::Round($d.Size / 1GB, 2)
                $freeGb = [math]::Round($d.FreeSpace / 1GB, 2)
                $freePct = if ($d.Size -gt 0) { [math]::Round(($d.FreeSpace / $d.Size) * 100, 1) } else { 0 }
                $st = 'OK'
                if ($freePct -lt $CritPct) { $st = 'CRIT' }
                elseif ($freePct -lt $WarnPct) { $st = 'WARN' }
                $items.Add( [pscustomobject]@{ Drive = $d.DeviceID; SizeGB = $sizeGb; FreeGB = $freeGb; FreePct = $freePct; Status = $st } ) | Out-Null
                if ($st -eq 'CRIT' -or ($st -eq 'WARN' -and $worst -eq 'OK')) { $worst = $st }
            }
            $msg = ($items | ForEach-Object { "{0} {1}GB/{2}GB ({3}%)" -f $_.Drive, $_.FreeGB, $_.SizeGB, $_.FreePct }) -join '; '
            New-CheckResult -Check 'Disk' -Status $worst -Message $msg -Detail @{ Drives = $items.ToArray(); WarnPct = $WarnPct; CritPct = $CritPct }
        } catch {
            New-CheckResult -Check 'Disk' -Status 'CRIT' -Message ("WMI/磁碟查詢失敗: {0}" -f $_.Exception.Message)
        } finally {
            if ($null -ne $cs) { try { Remove-CimSession -CimSession $cs -ErrorAction SilentlyContinue } catch { } }
        }
    }
}

# 私用：通用 SMB 共用檢查（read-only）
# Target 應該是 FQDN（Kerberos SPN 對得上才能通過 SMB SPN target name validation）
function Test-DCSmbShareInternal {
    param(
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$ShareName,
        [Parameter(Mandatory)][pscredential]$Credential,
        [Parameter(Mandatory)][string]$CheckName
    )
    $driveName = 'ADM' + ([guid]::NewGuid().ToString('N').Substring(0,8))
    $rootPath = "\\$Target\$ShareName"
    $drive = $null
    try {
        $drive = New-PSDrive -Name $driveName -PSProvider FileSystem -Root $rootPath -Credential $Credential -ErrorAction Stop -Scope Local
        # 只驗證根目錄存在；不列舉子檔案，避免 SMB 流量
        if (Test-Path -LiteralPath ($driveName + ':\')) {
            return (New-CheckResult -Check $CheckName -Status 'OK' -Message ("$ShareName 共用可存取"))
        } else {
            return (New-CheckResult -Check $CheckName -Status 'CRIT' -Message ("$ShareName 共用映射成功但 Test-Path 失敗"))
        }
    } catch {
        return (New-CheckResult -Check $CheckName -Status 'CRIT' -Message ("$ShareName 共用存取失敗: {0}" -f $_.Exception.Message))
    } finally {
        if ($null -ne $drive) {
            try { Remove-PSDrive -Name $driveName -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Test-DCSysvolShare {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Fqdn, [Parameter(Mandatory)][pscredential]$Credential)
    Invoke-Timed -Check 'SYSVOL' -Action {
        Test-DCSmbShareInternal -Target $Fqdn -ShareName 'SYSVOL' -Credential $Credential -CheckName 'SYSVOL'
    }
}

function Test-DCNetlogonShare {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Fqdn, [Parameter(Mandatory)][pscredential]$Credential)
    Invoke-Timed -Check 'NETLOGON' -Action {
        Test-DCSmbShareInternal -Target $Fqdn -ShareName 'NETLOGON' -Credential $Credential -CheckName 'NETLOGON'
    }
}

# 私用：把 Get-WinEvent 隔離到 Start-Job 子進程執行，避免污染主 PS process token
# (Get-WinEvent -ComputerName -Credential 會在 Win32 LogonUser 留下 logon session 殘留，
#  毒化後續 dcdiag.exe 內部 LDAP bind → 跨 DC 的 dcdiag 一律 1326 失敗)
function Invoke-RemoteWinEventInternal {
    param(
        [Parameter(Mandatory)][string]$Fqdn,
        [Parameter(Mandatory)][pscredential]$Credential,
        [Parameter(Mandatory)][hashtable]$FilterHashtable,
        [int]$MaxEvents = 0,  # 0 = 不限
        [int]$JobTimeoutSec = 60
    )
    $job = Start-Job -ScriptBlock {
        param($f, $c, $fh, $maxE)
        try {
            $params = @{
                ComputerName     = $f
                Credential       = $c
                FilterHashtable  = $fh
                ErrorAction      = 'SilentlyContinue'
            }
            if ($maxE -gt 0) { $params.MaxEvents = $maxE }
            $hits = Get-WinEvent @params
            if (-not $hits) { return @() }
            # 把實際需要的欄位序列化（避開 EventLogRecord 跨 process 序列化問題）
            return @(@($hits) | ForEach-Object {
                [pscustomobject]@{
                    TimeCreated = $_.TimeCreated
                    Level       = $_.LevelDisplayName
                    Id          = $_.Id
                    Source      = $_.ProviderName
                    Message     = if ($_.Message) { $_.Message -replace '\s+', ' ' } else { '' }
                }
            })
        } catch {
            return ,@(@{ __error = $_.Exception.Message })
        }
    } -ArgumentList $Fqdn, $Credential, $FilterHashtable, $MaxEvents
    $waited = Wait-Job -Job $job -Timeout $JobTimeoutSec
    if (-not $waited) {
        try { Stop-Job -Job $job -ErrorAction SilentlyContinue } catch { }
        try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch { }
        throw "Get-WinEvent 子進程 timeout ($JobTimeoutSec sec)"
    }
    $r = Receive-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    if ($null -eq $r) { return ,@() }
    $arr = @($r)
    # 偵測子進程內部錯誤標記
    if ($arr.Count -gt 0 -and $arr[0] -is [hashtable] -and $arr[0].ContainsKey('__error')) {
        throw ("Get-WinEvent 子進程錯誤: {0}" -f $arr[0].__error)
    }
    return ,$arr
}

function Get-DCEventErrors {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Fqdn,
        [Parameter(Mandatory)][pscredential]$Credential,
        [string[]]$LogNames = @('Directory Service','DNS Server','DFS Replication'),
        [int]$LookbackHours = 24,
        [int]$MaxItems = 20
    )
    Invoke-Timed -Check 'EventErrors' -Action {
        $startTime = (Get-Date).AddHours(-$LookbackHours)
        $perLog = @{}
        $allEvents = New-Object System.Collections.Generic.List[object]
        foreach ($log in $LogNames) {
            try {
                $filter = @{
                    LogName   = $log
                    Level     = 1,2  # Critical, Error
                    StartTime = $startTime
                }
                $hits = Invoke-RemoteWinEventInternal -Fqdn $Fqdn -Credential $Credential -FilterHashtable $filter -MaxEvents $MaxItems
            } catch {
                $perLog[$log] = @{ Error = $_.Exception.Message; Count = 0 }
                continue
            }
            $count = @($hits).Count
            $perLog[$log] = @{ Count = $count }
            foreach ($e in @($hits)) {
                $m = [string]$e.Message
                $msgShort = if ($m.Length -gt 200) { $m.Substring(0,200) + '...' } else { $m }
                $allEvents.Add( [pscustomobject]@{
                    LogName     = $log
                    TimeCreated = $e.TimeCreated
                    Level       = $e.Level
                    Id          = $e.Id
                    Source      = $e.Source
                    Message     = $msgShort
                } ) | Out-Null
            }
        }
        $totalCount = ($perLog.Values | ForEach-Object { $_.Count } | Measure-Object -Sum).Sum
        $totalCount = [int]$totalCount
        if ($totalCount -eq 0) {
            New-CheckResult -Check 'EventErrors' -Status 'OK' -Message '過去 24h 無 Critical/Error' -Detail @{ PerLog = $perLog; Events = @() }
        } else {
            $summary = ($LogNames | ForEach-Object { "{0}={1}" -f $_, ($perLog[$_].Count) }) -join ', '
            New-CheckResult -Check 'EventErrors' -Status 'WARN' -Message ("過去 24h 異常事件 共 {0} 筆 ({1})" -f $totalCount, $summary) -Detail @{ PerLog = $perLog; Events = $allEvents.ToArray() }
        }
    }
}

function Get-DCSecurityWatchlist {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Fqdn,
        [Parameter(Mandatory)][pscredential]$Credential,
        [Parameter(Mandatory)][object[]]$Watchlist,
        [int]$LookbackHours = 24
    )
    Invoke-Timed -Check 'SecurityWatchlist' -Action {
        $startTime = (Get-Date).AddHours(-$LookbackHours)
        $ids = @($Watchlist | ForEach-Object { [int]$_.Id })
        $errors = New-Object System.Collections.Generic.List[string]
        # 單次 Get-WinEvent 一次抓所有 watchlist Event ID，遠端 RPC 來回從 N 次降為 1 次
        # 透過 Start-Job 子進程隔離，避免污染主 PS process token（同 Get-DCEventErrors）
        $allEvents = @()
        try {
            $filter = @{
                LogName   = 'Security'
                Id        = $ids
                StartTime = $startTime
            }
            $allEvents = Invoke-RemoteWinEventInternal -Fqdn $Fqdn -Credential $Credential -FilterHashtable $filter -JobTimeoutSec 600
        } catch {
            return (New-CheckResult -Check 'SecurityWatchlist' -Status 'CRIT' -Message ("Security log 查詢失敗: {0}" -f $_.Exception.Message))
        }
        # 本地依 Id 分組（注意：子進程回來的物件已是 pscustomobject，欄位名 Id/Source/Level）
        $grouped = @{}
        foreach ($e in @($allEvents)) {
            $eid = [int]$e.Id
            if (-not $grouped.ContainsKey($eid)) {
                $grouped[$eid] = New-Object System.Collections.Generic.List[object]
            }
            $grouped[$eid].Add($e) | Out-Null
        }
        $hits = New-Object System.Collections.Generic.List[object]
        foreach ($w in $Watchlist) {
            $eventId   = [int]$w.Id
            $threshold = [int]$w.Threshold
            $desc      = [string]$w.Description
            $events    = if ($grouped.ContainsKey($eventId)) { $grouped[$eventId] } else { @() }
            $count     = @($events).Count
            if ($count -ge $threshold) {
                $sample = if ($count -gt 0) {
                    @($events) | Select-Object -First 5 -Property `
                        @{n='TimeCreated'; e={$_.TimeCreated}}, `
                        @{n='Id';          e={$_.Id}}, `
                        @{n='Source';      e={$_.Source}}, `
                        @{n='Message';     e={ $m = [string]$_.Message; if ($m.Length -gt 200) { $m.Substring(0,200) + '...' } else { $m } }}
                } else { @() }
                $hits.Add( [pscustomobject]@{
                    Id          = $eventId
                    Description = $desc
                    Count       = $count
                    Threshold   = $threshold
                    Sample      = @($sample)
                } ) | Out-Null
            }
        }
        if ($hits.Count -eq 0) {
            New-CheckResult -Check 'SecurityWatchlist' -Status 'OK' -Message '無 Security 觀察清單事件超過閾值' -Detail @{ Hits = @(); Errors = $errors.ToArray() }
        } else {
            $summary = ($hits | ForEach-Object { "[{0}]{1}={2}" -f $_.Id, $_.Description, $_.Count }) -join '; '
            New-CheckResult -Check 'SecurityWatchlist' -Status 'WARN' -Message ("Security 異常: {0}" -f $summary) -Detail @{ Hits = $hits.ToArray(); Errors = $errors.ToArray() }
        }
    }
}

# ---------- M5：RSAT 工具（read-only 包裝）----------

# 私用：確保 ActiveDirectory module 已載入；未安裝則丟擲清晰錯誤
function Import-AdModuleInternal {
    if (Get-Module -Name ActiveDirectory) { return }
    if (Get-Module -ListAvailable -Name ActiveDirectory) {
        # 抑制 ActiveDirectory module 預設 mount AD: PSDrive 在非加網域監控主機上的
        # 「找不到執行 Active Directory Web 服務的預設伺服器」warning（不影響功能）
        $env:ADPS_LoadDefaultDrive = '0'
        Import-Module ActiveDirectory -DisableNameChecking -ErrorAction Stop
    } else {
        throw 'ActiveDirectory module 未安裝；請先跑 Setup.ps1 自動安裝 RSAT-AD-PowerShell'
    }
}

function Get-DCReplicationFailures {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Fqdn, [Parameter(Mandatory)][pscredential]$Credential)
    Invoke-Timed -Check 'ReplicationFailures' -Action {
        try {
            Import-AdModuleInternal
            # Get-ADReplicationFailure 不接受 -Server；ADWS 端點要透過 -EnumeratingServer 指定（無 'n'，與 PartnerMetadata 不同名）
            $fails = Get-ADReplicationFailure -Target $Fqdn -EnumeratingServer $Fqdn -Credential $Credential -ErrorAction Stop
            $items = New-Object System.Collections.Generic.List[object]
            if ($fails) {
                foreach ($f in @($fails)) {
                    $fc = [int]$f.FailureCount
                    # FailureCount=0 多半為歷史殘留紀錄，不視為當前失敗
                    if ($fc -le 0) { continue }
                    # 用 [string] 轉，避免 ADPropertyValueCollection 多值欄位顯示成型別名
                    $items.Add( [pscustomobject]@{
                        Partner          = [string]$f.Partner
                        FailureType      = [string]$f.FailureType
                        FailureCount     = $fc
                        FirstFailureTime = $f.FirstFailureTime
                        LastError        = [string]$f.LastError
                    } ) | Out-Null
                }
            }
            $cnt = $items.Count
            if ($cnt -eq 0) {
                New-CheckResult -Check 'ReplicationFailures' -Status 'OK' -Message '無複製失敗' -Detail @{ Failures = @() }
            } else {
                # 從 DN 抽出 partner 名稱（CN=DCxxx 那段），避免訊息塞滿整個 DN
                $msg = ($items | ForEach-Object {
                    $partnerShort = if ($_.Partner -match 'CN=([^,]+)') { $Matches[1] } else { $_.Partner }
                    "{0} {1}x{2}" -f $partnerShort, $_.FailureType, $_.FailureCount
                }) -join '; '
                New-CheckResult -Check 'ReplicationFailures' -Status 'CRIT' -Message ("複製失敗 {0} 筆: {1}" -f $cnt, $msg) -Detail @{ Failures = $items.ToArray() }
            }
        } catch {
            New-CheckResult -Check 'ReplicationFailures' -Status 'CRIT' -Message ("複製失敗查詢失敗: {0}" -f $_.Exception.Message)
        }
    }
}

function Get-DCReplicationPartnerMetadata {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Fqdn,
        [Parameter(Mandatory)][pscredential]$Credential,
        [int]$WarnMinutes = 60,
        [int]$CritMinutes = 1440
    )
    Invoke-Timed -Check 'ReplicationLag' -Action {
        try {
            Import-AdModuleInternal
            # Get-ADReplicationPartnerMetadata 不接受 -Server；ADWS 端點要透過 -EnumerationServer 指定（有 'n'，與 ReplicationFailure 不同名）
            $meta = Get-ADReplicationPartnerMetadata -Target $Fqdn -EnumerationServer $Fqdn -Scope Server -Credential $Credential -ErrorAction Stop
            $items = New-Object System.Collections.Generic.List[object]
            $worst = 'OK'
            $now = Get-Date
            if ($meta) {
                foreach ($m in @($meta)) {
                    $lastSuccess = $m.LastReplicationSuccess
                    if ($null -ne $lastSuccess) {
                        $lagMin = [int]([math]::Abs(($now - $lastSuccess).TotalMinutes))
                    } else {
                        $lagMin = -1
                    }
                    $st = 'OK'
                    if ($lagMin -lt 0) { $st = 'WARN' }
                    elseif ($lagMin -ge $CritMinutes) { $st = 'CRIT' }
                    elseif ($lagMin -ge $WarnMinutes) { $st = 'WARN' }
                    if ($st -eq 'CRIT' -or ($st -eq 'WARN' -and $worst -eq 'OK')) { $worst = $st }
                    # Partner 是 NTDS Settings DN，格式為 CN=NTDS Settings,CN=<DC>,CN=Servers,CN=<Site>,...
                    # 抽出 DC 名稱（緊接在 NTDS Settings 之後的 CN=）
                    $partnerStr = [string]$m.Partner
                    $partnerShort = if ($partnerStr -match 'CN=NTDS Settings,CN=([^,]+)') { $Matches[1] } else { $partnerStr }
                    # Partition 取 DN 第一段或自身（避免顯示 ADPropertyValueCollection）
                    $partitionStr = [string]$m.Partition
                    $items.Add( [pscustomobject]@{
                        Partition           = $partitionStr
                        Partner             = $partnerShort
                        LastReplSuccess     = $lastSuccess
                        LastReplResultCode  = [int]$m.LastReplicationResult
                        LagMinutes          = $lagMin
                        Status              = $st
                    } ) | Out-Null
                }
            }
            if ($items.Count -eq 0) {
                return (New-CheckResult -Check 'ReplicationLag' -Status 'UNKNOWN' -Message '查不到複製夥伴 metadata')
            }
            $msg = ($items | ForEach-Object { "{0}<-{1} lag={2}min" -f $_.Partition, $_.Partner, $_.LagMinutes }) -join '; '
            New-CheckResult -Check 'ReplicationLag' -Status $worst -Message $msg -Detail @{ Items = $items.ToArray(); WarnMinutes = $WarnMinutes; CritMinutes = $CritMinutes }
        } catch {
            New-CheckResult -Check 'ReplicationLag' -Status 'CRIT' -Message ("複製夥伴 metadata 查詢失敗: {0}" -f $_.Exception.Message)
        }
    }
}

# DCDiag 指令字串為寫死常數，禁止外部 override（read-only 保證；永遠不含 /fix）
# ★ 不含 'Services'：dcdiag 內建的服務型別預期表停留在 Win Server 2008/2012 的舊架構，
#   把 DnsCache（modern Windows 已合併入 svchost share process）誤報為「不正確服務類型」。
#   服務 Running 與否由 Get-DCServices（CIM Win32_Service）已正確涵蓋；
#   Connectivity/Advertising/FsmoCheck 才是 dcdiag 仍有獨特價值的部分。
$Script:DCDIAG_TESTS = @('Connectivity','Advertising','FsmoCheck')

function Invoke-DCDiag {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Fqdn, [Parameter(Mandatory)][pscredential]$Credential)
    Invoke-Timed -Check 'DCDiag' -Action {
        $exe = (Get-Command dcdiag.exe -ErrorAction SilentlyContinue)
        if (-not $exe) {
            return (New-CheckResult -Check 'DCDiag' -Status 'UNKNOWN' -Message 'dcdiag.exe 未安裝；請先跑 Setup.ps1 安裝 RSAT')
        }
        # 將 PSCredential 解出明文密碼（僅在 process 記憶體內，dcdiag 透過命令列參數接收）
        $plainPwd = $Credential.GetNetworkCredential().Password
        # 用 cmd /c 包裝命令，必須拒絕含 cmd metachar 的密碼（會破壞 cmd parsing；admonitor 預設密碼不會踩到）
        if ($plainPwd -match '[&|<>^"%]') {
            return (New-CheckResult -Check 'DCDiag' -Status 'CRIT' -Message 'dcdiag 密碼含 cmd 保留字元 (& | < > ^ " %)，無法透過 cmd 包裝執行')
        }
        # 寫死的安全測試項：絕不加 /fix / RegisterInDNS / RecreateMachineAccount 等修復旗標
        $testFlags = (($Script:DCDIAG_TESTS | ForEach-Object { "/test:$_" }) -join ' ')

        # ★ 經實測：PS 5.1 不論 `& exe @args` 或 `Start-Process -ArgumentList` 都會讓 dcdiag 收到
        # 變形的 /u: /p:（推測為 PS native-command argument escaping 對含 \ @ 等的 bug），
        # 結果 dcdiag 一律拋 1326「使用者名稱或密碼不正確」。同樣的 args 直接 `cmd /c '...2>&1'` 從 PS
        # 呼叫卻完全正常 — 推論：cmd 收到單一字串自行 spawn dcdiag，繞過 PS 的 native-arg escape。
        # 用 cmd 內 `2>&1` 把 stderr 併入 stdout，再用 PS 收 cmd /c 的 stdout。
        # 注意：不在 cmd line 裡用 `> "tempfile"` redirect（雙引號會被 PS 二次 escape 把 cmd 弄壞）。
        $cmdLine = 'dcdiag.exe /s:{0} /u:{1} /p:{2} {3} 2>&1' -f `
            $Fqdn, $Credential.UserName, $plainPwd, $testFlags
        try {
            $output = (& cmd.exe /c $cmdLine) | Out-String
            if ($null -eq $output) { $output = '' }
            $output = $output.Trim()
        } catch {
            return (New-CheckResult -Check 'DCDiag' -Status 'CRIT' -Message ("dcdiag 執行失敗: {0}" -f $_.Exception.Message))
        }

        # 解析 "passed test" / "failed test"（en）+「通過測試」/「未通過測試」（zh-TW）
        # dcdiag 輸出語言取決於 OS UI 語言：en-US 主機跑英文、zh-TW 主機跑中文，兩種都要認
        # ★ 注意：必須先比對 failed/未通過，再比 passed/通過 — 否則 "未通過測試 X" 會被
        # "通過測試\s+(\w+)" 子字串吃掉誤判為 passed
        $passed = New-Object System.Collections.Generic.List[string]
        $failed = New-Object System.Collections.Generic.List[string]
        foreach ($line in ($output -split "`r?`n")) {
            if ($line -match 'failed\s+test\s+(\w+)' -or $line -match '未通過測試\s+(\w+)') {
                $failed.Add($Matches[1]) | Out-Null
            } elseif ($line -match 'passed\s+test\s+(\w+)' -or $line -match '通過測試\s+(\w+)') {
                $passed.Add($Matches[1]) | Out-Null
            }
        }
        if ($failed.Count -gt 0) {
            New-CheckResult -Check 'DCDiag' -Status 'CRIT' `
                -Message ("DCDiag failed: {0}" -f ($failed -join ', ')) `
                -Detail @{ Passed = $passed.ToArray(); Failed = $failed.ToArray(); Output = $output }
        } elseif ($passed.Count -eq 0) {
            New-CheckResult -Check 'DCDiag' -Status 'UNKNOWN' `
                -Message 'DCDiag 無 passed/failed 訊息可解析' `
                -Detail @{ Output = $output }
        } else {
            New-CheckResult -Check 'DCDiag' -Status 'OK' `
                -Message ("DCDiag passed: {0}" -f ($passed -join ', ')) `
                -Detail @{ Passed = $passed.ToArray(); Failed = @(); Output = $output }
        }
    }
}

# ---------- 對單台 DC 跑全部檢查 ----------

function Invoke-DCFullCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Server,
        [Parameter(Mandatory)][pscredential]$Credential,
        [Parameter(Mandatory)][hashtable]$Settings
    )

    $results = New-Object System.Collections.Generic.List[object]
    $thr  = $Settings.Thresholds
    $logs = $Settings.EventLogs
    $domainDns = $Settings.DomainDnsName

    # 取得 FQDN（CSV 沒填就從 Name + DnsName 推導，避免向後不相容）
    $fqdn = if ($Server.PSObject.Properties.Name -contains 'Fqdn' -and $Server.Fqdn) {
        [string]$Server.Fqdn
    } else {
        "{0}.{1}" -f $Server.Name, $domainDns
    }
    $ipAddr = [string]$Server.IP

    # IP-only 檢查：純網路層測試
    $pingResult = Test-DCConnectivity -IP $ipAddr -TimeoutMs $thr.PingTimeoutMs
    $results.Add($pingResult)
    $results.Add( (Test-DCPorts -IP $ipAddr -TimeoutMs $thr.PortTimeoutMs) )
    $results.Add( (Test-DCDns -IP $ipAddr -DomainDnsName $domainDns) )

    # ping 不通就跳過所有需要 RPC/SMB/LDAP/ADWS 的檢查（避免每項各自慢慢 timeout）
    if ($pingResult.Status -ne 'OK') {
        $skipMsg = 'ping 不通，跳過遠端認證類檢查'
        foreach ($checkName in 'LDAP','LDAPS','TimeSkew','Services','Disk','SYSVOL','NETLOGON','EventErrors','SecurityWatchlist','ReplicationFailures','ReplicationLag','DCDiag') {
            $results.Add( (New-CheckResult -Check $checkName -Status 'CRIT' -Message $skipMsg) )
        }
    } else {
        # 認證類檢查：用 FQDN（讓 Kerberos SPN 對得上 / 通過 SMB SPN target validation）
        $results.Add( (Test-DCLdapBind -Fqdn $fqdn -Credential $Credential) )
        $results.Add( (Test-DCLdapsBind -Fqdn $fqdn -Credential $Credential) )
        $results.Add( (Get-DCTimeSkew -Fqdn $fqdn -Credential $Credential -WarnSec $thr.TimeSkewWarnSec -CritSec $thr.TimeSkewCritSec) )
        $results.Add( (Get-DCServices -Fqdn $fqdn -Credential $Credential) )
        $results.Add( (Get-DCDiskSpace -Fqdn $fqdn -Credential $Credential -WarnPct $thr.DiskFreeWarnPct -CritPct $thr.DiskFreeCritPct) )
        $results.Add( (Test-DCSysvolShare -Fqdn $fqdn -Credential $Credential) )
        $results.Add( (Test-DCNetlogonShare -Fqdn $fqdn -Credential $Credential) )
        # ★ DCDiag 與 RSAT 必須在 Get-WinEvent 之前跑：實測 Get-WinEvent -Credential 會在當前 PS process
        # 內留下 SSPI/credential 殘留（無法用 Dispose 清掉），導致後續 dcdiag.exe 內部 LDAP bind 拿到
        # 錯誤的預設 credential，回 1326「使用者名稱或密碼不正確」。RSAT 雖實測較不受影響，但保險起見
        # 一併提前。EventErrors / SecurityWatchlist 放最後執行，影響只到該台 DC scan 結束就隨 process 釋放。
        $results.Add( (Get-DCReplicationFailures -Fqdn $fqdn -Credential $Credential) )
        $results.Add( (Get-DCReplicationPartnerMetadata -Fqdn $fqdn -Credential $Credential -WarnMinutes $thr.ReplicationLagWarnMinutes -CritMinutes $thr.ReplicationLagCritMinutes) )
        $results.Add( (Invoke-DCDiag -Fqdn $fqdn -Credential $Credential) )
        $results.Add( (Get-DCEventErrors -Fqdn $fqdn -Credential $Credential -LogNames $logs.ErrorLogs -LookbackHours $thr.EventLogLookbackHours -MaxItems $thr.EventLogMaxItemsPerHost) )
        # Security Watchlist 為選用：預設關（屬於資安稽核而非 AD 健康；遠端掃 Security log 也很慢）
        $secEnabled = $false
        if ($logs -is [hashtable]) {
            if ($logs.ContainsKey('EnableSecurityWatchlist')) { $secEnabled = [bool]$logs['EnableSecurityWatchlist'] }
        } elseif ($logs.PSObject.Properties.Name -contains 'EnableSecurityWatchlist') {
            $secEnabled = [bool]$logs.EnableSecurityWatchlist
        }
        $watchlist = $null
        if ($logs -is [hashtable]) {
            if ($logs.ContainsKey('SecurityWatchlist')) { $watchlist = $logs['SecurityWatchlist'] }
        } else {
            if ($logs.PSObject.Properties.Name -contains 'SecurityWatchlist') { $watchlist = $logs.SecurityWatchlist }
        }
        if ($secEnabled -and $watchlist) {
            $results.Add( (Get-DCSecurityWatchlist -Fqdn $fqdn -Credential $Credential -Watchlist $watchlist -LookbackHours $thr.EventLogLookbackHours) )
        }
    }

    # 整體狀態：以最嚴重者為準
    $rank = @{ 'OK' = 0; 'UNKNOWN' = 1; 'WARN' = 2; 'CRIT' = 3 }
    $worst = ($results | Sort-Object -Property @{Expression={$rank[$_.Status]}} -Descending | Select-Object -First 1).Status

    [pscustomobject]@{
        Site    = $Server.Site
        Name    = $Server.Name
        Fqdn    = $fqdn
        IP      = $ipAddr
        Type    = $Server.Type
        Overall = $worst
        Checks  = $results.ToArray()
    }
}

Export-ModuleMember -Function `
    New-CheckResult, New-AdmCredential, New-AdmCimSession, Invoke-Timed, `
    Test-DCConnectivity, Test-DCPorts, Test-DCDns, `
    Test-DCLdapBind, Test-DCLdapsBind, Get-DCTimeSkew, `
    Get-DCServices, Get-DCDiskSpace, `
    Test-DCSysvolShare, Test-DCNetlogonShare, `
    Get-DCEventErrors, Get-DCSecurityWatchlist, `
    Get-DCReplicationFailures, Get-DCReplicationPartnerMetadata, `
    Invoke-DCDiag, Invoke-DCFullCheck
