#requires -Version 5.1
<#
.SYNOPSIS
  將 ADHealthCheck 結果集渲染成 HTML 報告與 email subject。
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 狀態 → 顏色
$Script:StatusColor = @{
    'OK'      = '#2e7d32'  # 綠
    'WARN'    = '#f9a825'  # 黃
    'CRIT'    = '#c62828'  # 紅
    'UNKNOWN' = '#9e9e9e'  # 灰
}

# 狀態 → 中文標籤
$Script:StatusLabel = @{
    'OK'      = '正常'
    'WARN'    = '警告'
    'CRIT'    = '嚴重'
    'UNKNOWN' = '未知'
}

function ConvertTo-HtmlEncoded {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Text)
}

function Get-StatusBadgeHtml {
    param([string]$Status)
    $color = $Script:StatusColor[$Status]
    $label = $Script:StatusLabel[$Status]
    if (-not $color) { $color = '#9e9e9e'; $label = $Status }
    return "<span style=`"display:inline-block;padding:2px 8px;border-radius:3px;background:$color;color:#fff;font-weight:600;font-size:12px;`">$label</span>"
}

function Get-OverallStatus {
    param([object[]]$DcResults)
    $rank = @{ 'OK' = 0; 'UNKNOWN' = 1; 'WARN' = 2; 'CRIT' = 3 }
    $worst = 'OK'
    foreach ($d in $DcResults) {
        if ($rank[$d.Overall] -gt $rank[$worst]) { $worst = $d.Overall }
    }
    return $worst
}

function New-MailSubject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Template,
        [Parameter(Mandatory)][object[]]$DcResults
    )
    $total    = $DcResults.Count
    $okCount  = @($DcResults | Where-Object { $_.Overall -eq 'OK' }).Count
    $overall  = Get-OverallStatus -DcResults $DcResults
    $overallLabel = $Script:StatusLabel[$overall]
    $date     = (Get-Date -Format 'yyyy-MM-dd')
    $subject  = $Template `
        -replace '\{date\}',     $date `
        -replace '\{overall\}',  $overallLabel `
        -replace '\{okCount\}',  $okCount `
        -replace '\{total\}',    $total
    return $subject
}

function New-HtmlReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$DcResults,
        [Parameter(Mandatory)][hashtable]$Settings,
        [datetime]$GeneratedAt = (Get-Date)
    )

    $total   = $DcResults.Count
    $okCount   = @($DcResults | Where-Object { $_.Overall -eq 'OK' }).Count
    $warnCount = @($DcResults | Where-Object { $_.Overall -eq 'WARN' }).Count
    $critCount = @($DcResults | Where-Object { $_.Overall -eq 'CRIT' }).Count
    $unkCount  = @($DcResults | Where-Object { $_.Overall -eq 'UNKNOWN' }).Count
    $overall   = Get-OverallStatus -DcResults $DcResults

    $generatedTxt = $GeneratedAt.ToString('yyyy-MM-dd HH:mm:ss zzz')
    $hostName     = [System.Net.Dns]::GetHostName()

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!DOCTYPE html>')
    [void]$sb.AppendLine('<html lang="zh-TW"><head>')
    [void]$sb.AppendLine('<meta charset="UTF-8">')
    [void]$sb.AppendLine('<title>AD Monitor 每日健康報告</title>')
    [void]$sb.AppendLine('<style>')
    [void]$sb.AppendLine('body{font-family:"Segoe UI","Microsoft JhengHei",Arial,sans-serif;background:#f5f5f5;color:#212121;margin:0;padding:20px;font-size:14px;}')
    [void]$sb.AppendLine('.container{max-width:1200px;margin:0 auto;background:#fff;padding:24px;box-shadow:0 1px 3px rgba(0,0,0,0.1);border-radius:6px;}')
    [void]$sb.AppendLine('h1{margin-top:0;font-size:22px;border-bottom:2px solid #1976d2;padding-bottom:8px;}')
    [void]$sb.AppendLine('h2{margin-top:32px;font-size:18px;color:#1976d2;}')
    [void]$sb.AppendLine('table{width:100%;border-collapse:collapse;margin-top:8px;}')
    [void]$sb.AppendLine('th{background:#1976d2;color:#fff;text-align:left;padding:8px;font-size:13px;}')
    [void]$sb.AppendLine('td{border-bottom:1px solid #e0e0e0;padding:6px 8px;vertical-align:top;font-size:13px;}')
    [void]$sb.AppendLine('tr:hover td{background:#f9f9f9;}')
    [void]$sb.AppendLine('.summary{display:flex;gap:16px;flex-wrap:wrap;margin:16px 0;}')
    [void]$sb.AppendLine('.summary-card{flex:1;min-width:120px;padding:12px;border-radius:4px;text-align:center;color:#fff;font-weight:600;}')
    [void]$sb.AppendLine('details{margin-top:16px;border:1px solid #e0e0e0;border-radius:4px;}')
    [void]$sb.AppendLine('details summary{padding:10px;background:#fafafa;cursor:pointer;font-weight:600;}')
    [void]$sb.AppendLine('details[open] summary{background:#e3f2fd;}')
    [void]$sb.AppendLine('.detail-body{padding:12px;}')
    [void]$sb.AppendLine('.event-tbl td,.event-tbl th{font-size:12px;}')
    [void]$sb.AppendLine('pre{white-space:pre-wrap;word-break:break-all;background:#fafafa;padding:8px;border:1px solid #e0e0e0;font-size:12px;margin:4px 0;}')
    [void]$sb.AppendLine('.muted{color:#757575;font-size:12px;}')
    [void]$sb.AppendLine('</style>')
    [void]$sb.AppendLine('</head><body><div class="container">')

    # 標題與摘要
    [void]$sb.AppendLine('<h1>AD Monitor 每日健康報告</h1>')
    [void]$sb.AppendLine('<p class="muted">產生時間: ' + (ConvertTo-HtmlEncoded $generatedTxt) + ' / 來源主機: ' + (ConvertTo-HtmlEncoded $hostName) + ' / 整體: ' + (Get-StatusBadgeHtml $overall) + '</p>')

    [void]$sb.AppendLine('<div class="summary">')
    [void]$sb.AppendLine("<div class='summary-card' style='background:#455a64;'>總數<br><span style='font-size:24px'>$total</span></div>")
    [void]$sb.AppendLine("<div class='summary-card' style='background:$($Script:StatusColor['OK']);'>正常<br><span style='font-size:24px'>$okCount</span></div>")
    [void]$sb.AppendLine("<div class='summary-card' style='background:$($Script:StatusColor['WARN']);'>警告<br><span style='font-size:24px'>$warnCount</span></div>")
    [void]$sb.AppendLine("<div class='summary-card' style='background:$($Script:StatusColor['CRIT']);'>嚴重<br><span style='font-size:24px'>$critCount</span></div>")
    [void]$sb.AppendLine("<div class='summary-card' style='background:$($Script:StatusColor['UNKNOWN']);'>未知<br><span style='font-size:24px'>$unkCount</span></div>")
    [void]$sb.AppendLine('</div>')

    # 主彙整表（按 Site 排序）
    [void]$sb.AppendLine('<h2>DC 健康總覽</h2>')
    [void]$sb.AppendLine('<table>')
    [void]$sb.AppendLine('<tr><th>Site</th><th>Name</th><th>IP</th><th>Type</th><th>Ping</th><th>Ports</th><th>LDAP</th><th>Services</th><th>Disk</th><th>SYSVOL</th><th>Repl</th><th>DCDiag</th><th>整體</th></tr>')
    foreach ($dc in ($DcResults | Sort-Object Site, Name)) {
        $cell = @{}
        foreach ($c in $dc.Checks) {
            $cell[$c.Check] = $c.Status
        }
        $cellHtml = {
            param($k)
            if ($cell.ContainsKey($k)) { return (Get-StatusBadgeHtml $cell[$k]) } else { return '<span class="muted">-</span>' }
        }
        [void]$sb.AppendLine('<tr>')
        [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $dc.Site) + '</td>')
        [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $dc.Name) + '</td>')
        [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $dc.IP) + '</td>')
        [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $dc.Type) + '</td>')
        [void]$sb.AppendLine('<td>' + (& $cellHtml 'Connectivity') + '</td>')
        [void]$sb.AppendLine('<td>' + (& $cellHtml 'Ports') + '</td>')
        [void]$sb.AppendLine('<td>' + (& $cellHtml 'LDAP') + '</td>')
        [void]$sb.AppendLine('<td>' + (& $cellHtml 'Services') + '</td>')
        [void]$sb.AppendLine('<td>' + (& $cellHtml 'Disk') + '</td>')
        [void]$sb.AppendLine('<td>' + (& $cellHtml 'SYSVOL') + '</td>')
        [void]$sb.AppendLine('<td>' + (& $cellHtml 'ReplicationFailures') + '</td>')
        [void]$sb.AppendLine('<td>' + (& $cellHtml 'DCDiag') + '</td>')
        [void]$sb.AppendLine('<td>' + (Get-StatusBadgeHtml $dc.Overall) + '</td>')
        [void]$sb.AppendLine('</tr>')
    }
    [void]$sb.AppendLine('</table>')

    # 異常事件明細
    [void]$sb.AppendLine('<h2>異常事件明細</h2>')
    $eventRows = New-Object System.Collections.Generic.List[object]
    foreach ($dc in $DcResults) {
        # 取 EventErrors
        $ev = $dc.Checks | Where-Object { $_.Check -eq 'EventErrors' }
        if ($ev -and $ev.Detail -and $ev.Detail.Events) {
            foreach ($e in $ev.Detail.Events) {
                $eventRows.Add( [pscustomobject]@{
                    Site        = $dc.Site
                    Name        = $dc.Name
                    IP          = $dc.IP
                    LogName     = $e.LogName
                    TimeCreated = $e.TimeCreated
                    Level       = $e.Level
                    Id          = $e.Id
                    Source      = $e.Source
                    Message     = $e.Message
                    SecExtra    = ''
                } ) | Out-Null
            }
        }
        # 取 SecurityWatchlist
        $sec = $dc.Checks | Where-Object { $_.Check -eq 'SecurityWatchlist' }
        if ($sec -and $sec.Detail -and $sec.Detail.Hits) {
            foreach ($h in $sec.Detail.Hits) {
                if ($h.Sample) {
                    foreach ($sample in $h.Sample) {
                        $eventRows.Add( [pscustomobject]@{
                            Site        = $dc.Site
                            Name        = $dc.Name
                            IP          = $dc.IP
                            LogName     = 'Security'
                            TimeCreated = $sample.TimeCreated
                            Level       = 'Watch'
                            Id          = $sample.Id
                            Source      = $sample.Source
                            Message     = $sample.Message
                            SecExtra    = ("[{0}] x{1}" -f $h.Description, $h.Count)
                        } ) | Out-Null
                    }
                }
            }
        }
    }
    if ($eventRows.Count -eq 0) {
        [void]$sb.AppendLine('<p class="muted">過去 24 小時內無 Critical/Error 事件，且 Security 觀察清單未超過閾值。</p>')
    } else {
        [void]$sb.AppendLine('<table class="event-tbl">')
        [void]$sb.AppendLine('<tr><th>DC</th><th>Site</th><th>Log</th><th>時間</th><th>Level</th><th>EventID</th><th>Source</th><th>訊息摘要 / 觀察項</th></tr>')
        foreach ($r in ($eventRows | Sort-Object TimeCreated -Descending)) {
            $extra = if ($r.SecExtra) { '<br><span class="muted">' + (ConvertTo-HtmlEncoded $r.SecExtra) + '</span>' } else { '' }
            $tcStr = if ($r.TimeCreated -is [datetime]) { $r.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss') } else { [string]$r.TimeCreated }
            [void]$sb.AppendLine('<tr>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded ("{0} ({1})" -f $r.Name, $r.IP)) + '</td>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $r.Site) + '</td>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $r.LogName) + '</td>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $tcStr) + '</td>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded ([string]$r.Level)) + '</td>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded ([string]$r.Id)) + '</td>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded ([string]$r.Source)) + '</td>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded ([string]$r.Message)) + $extra + '</td>')
            [void]$sb.AppendLine('</tr>')
        }
        [void]$sb.AppendLine('</table>')
    }

    # 各 DC 詳情
    [void]$sb.AppendLine('<h2>各 DC 詳細結果</h2>')
    foreach ($dc in ($DcResults | Sort-Object Site, Name)) {
        $titleHtml = "{0} / {1} ({2}) - {3}" -f $dc.Site, $dc.Name, $dc.IP, $dc.Type
        [void]$sb.AppendLine('<details>')
        [void]$sb.AppendLine('<summary>' + (ConvertTo-HtmlEncoded $titleHtml) + ' &nbsp;' + (Get-StatusBadgeHtml $dc.Overall) + '</summary>')
        [void]$sb.AppendLine('<div class="detail-body">')
        [void]$sb.AppendLine('<table>')
        [void]$sb.AppendLine('<tr><th style="width:15%">檢查項</th><th style="width:8%">狀態</th><th style="width:10%">耗時</th><th>說明</th></tr>')
        foreach ($c in $dc.Checks) {
            $detailJson = ''
            if ($null -ne $c.Detail) {
                try {
                    $detailJson = ($c.Detail | ConvertTo-Json -Depth 5 -Compress)
                    if ($detailJson.Length -gt 600) { $detailJson = $detailJson.Substring(0,600) + '...' }
                } catch { $detailJson = '' }
            }
            $detailHtml = if ($detailJson) { '<br><pre>' + (ConvertTo-HtmlEncoded $detailJson) + '</pre>' } else { '' }
            [void]$sb.AppendLine('<tr>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $c.Check) + '</td>')
            [void]$sb.AppendLine('<td>' + (Get-StatusBadgeHtml $c.Status) + '</td>')
            [void]$sb.AppendLine('<td>' + $c.DurationMs + ' ms</td>')
            [void]$sb.AppendLine('<td>' + (ConvertTo-HtmlEncoded $c.Message) + $detailHtml + '</td>')
            [void]$sb.AppendLine('</tr>')
        }
        [void]$sb.AppendLine('</table>')
        [void]$sb.AppendLine('</div></details>')
    }

    [void]$sb.AppendLine('<p class="muted" style="margin-top:32px;">由 ADmonitor 自動產生 — 設定檔: <code>Config\settings.json</code></p>')
    [void]$sb.AppendLine('</div></body></html>')

    return $sb.ToString()
}

Export-ModuleMember -Function New-HtmlReport, New-MailSubject, Get-OverallStatus
