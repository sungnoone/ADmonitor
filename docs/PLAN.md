# AD Monitor — 每日 DC 健康巡檢報告系統

## Context（為何要做這件事）

目前 9 台 DC 分散於台南新忠廠/新樂廠、中和、桃園、台中、高雄等據點，無集中監控。一旦某台 DC 服務中斷、複製失敗或時間飄移，可能要等到使用者反應才察覺。本工具要做的事：

- 每日固定時間自動掃描全部 DC（含 RODC）的關鍵健康指標
- 將結果整理成 HTML 報告，寄給指定管理員
- DC 清單、收件人、執行時間、認證資訊全部從外部設定檔讀取，IT 隨時可增刪而無需改程式碼
- **單一執行模式**：永遠用 settings.json 中的 `hanlin\admonitor`（Domain Admins）做 AD 查詢；不論主機加不加網域、不論 dev 機（Win11）或產線（Win2022 VM）都跑同一份程式碼
- 部署目標主機建議：**新建 Windows Server 2022 VM**（不需加入網域、僅需網路通暢、PS 5.1+、RSAT 即可）

## Read-Only 保證（核心設計原則）

> **本工具對 AD 與所有 DC 必須完全是 read-only，不修改任何資料、不觸發任何同步動作、不寫入任何遠端 log/檔案、不影響 AD 正常運作。**

### 強制規範（程式層面）
1. **AD 物件**：只用 `Get-AD*`、`Get-CimInstance` 這類 `Get-` cmdlet。**禁止**使用 `New-*`、`Set-*`、`Remove-*`、`Add-*`、`Move-*`、`Sync-*`、`Disable-*`、`Enable-*`、`Reset-*` 等任何會改變狀態的 cmdlet。
2. **dcdiag.exe**：只用安全測試項，**絕對不加 `/fix`、`/RegisterInDNS`、`/RecreateMachineAccount` 等修復或寫入旗標**。當前計畫測試項：
   ```
   dcdiag.exe /s:<IP> /u:.. /p:.. /test:Connectivity /test:Advertising /test:FsmoCheck
   ```
   程式碼會把這個 cmdline 寫死成常數，不接受任何外部 override。
3. **複製**：只用 `Get-ADReplicationFailure`、`Get-ADReplicationPartnerMetadata` 讀取狀態。**禁止** `Sync-ADObject`、`repadmin /syncall` 等觸發同步的指令。
4. **事件 log**：只用 `Get-WinEvent`。**禁止** `Clear-EventLog`、`Wevtutil cl`、`Limit-EventLog` 等清除/修改 log 的指令。
5. **SYSVOL/NETLOGON**：用 `New-PSDrive` 只讀映射、檢查根目錄存在後立即 `Remove-PSDrive`，不寫入、不列舉子檔案。
6. **時間同步**：只讀 rootDSE 的 `currentTime` 屬性與本機 `Get-Date` 比對；**禁止** `w32tm /resync`、`Set-Date` 等任何時間調整。
7. **DNS**：只用 `Resolve-DnsName` 查詢。**禁止** `Register-DnsClient`、`Add-DnsServerResourceRecord` 等寫入。
8. **WMI/CIM**：只用 `Get-CimInstance` 讀取。**禁止** `Invoke-CimMethod` 對遠端 DC（除非未來明確新增 read-only method）。

### 流量/負載控制（避免影響 AD 正常運作）
1. **逐台序列掃描**：不平行 storm 9 台 DC（避免複製拓樸異常時雪崩）。實作上用 `foreach`，不用 `ForEach-Object -Parallel`。
2. **單台超時**：每台 DC 整體 timeout 60 秒，超時即跳下一台、該列標 UNKNOWN。
3. **事件 log 取量**：`StartTime` 限定在過去 24 小時、每 log 至多取 N 筆（settings.json 中 `EventLogMaxItemsPerHost`）。不全 log 撈。
4. **PSDrive 即建即拆**：每次檢查完立刻 `Remove-PSDrive`，避免長時間佔住 SMB session。
5. **執行頻率**：一日一次，08:00 期間離主要使用者高峰較遠（如有需要可改 06:00）。

### 帳號權限的縮減路徑（後續演進可選）
目前用 admonitor（Domain Admins）查詢，**權限上**雖然有寫入能力，但**程式行為**保證 read-only。  
後續若要進一步縮權限，可改成最小權限帳號：
- `Event Log Readers` 群組 → 讀遠端 log
- AD `Read property` 權限 → 查 AD 屬性
- 對 DC 機器物件的 DCOM/WMI 讀取權
- 不再需要 Domain Admins

這次不做這個切換（admonitor 已既存），但 README 會記錄此選項。

### 自我檢查（每次重大改動後手動跑一次）
- 對整個 ADmonitor 資料夾用 PowerShell `Select-String` 搜：
  ```powershell
  Get-ChildItem -Recurse -Include *.ps1,*.psm1 |
    Select-String -Pattern 'Set-AD|New-AD|Remove-AD|Sync-AD|Add-AD|Move-AD|Disable-AD|Enable-AD|Reset-AD|Clear-EventLog|Wevtutil cl|w32tm /resync|/fix\b'
  ```
  命中應為 0（除非是註解中的「禁止使用」說明）。
- README 在「貢獻 / 維護」章節寫明此規範。

## 執行環境需求（部署前清單）

> **README 與 Setup.ps1 開頭都會明確列出並逐項預檢；任一項不符就中止並印出修正指引。**

### 主機
| 項目 | 預期值 | 預檢方式 |
|---|---|---|
| OS | Windows Server 2022（也相容 2019/2016/2012R2、Win10/11）| `Get-CimInstance Win32_OperatingSystem` |
| PowerShell | 5.1+ | `$PSVersionTable.PSVersion` |
| .NET Framework | 4.7+（建議 4.8）| 讀 `HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full` 的 `Release` ≥ 461808 |
| RSAT-AD-PowerShell | 已安裝 | `Get-Module -ListAvailable ActiveDirectory`；缺則 Setup.ps1 自動裝 |
| 加網域 | **不需要**。可加可不加，程式不依賴 | — |
| Scheduled Task 執行帳號 | `SYSTEM`（已是本機最高權；認證走 settings.json）| Setup.ps1 直接設定 |
| AD 查詢用帳號 | `hanlin\admonitor`（Domain Admins，由 IT 預先建立，密碼填入 settings.json）| 啟動時 LDAP bind 試一次，失敗則中止 |

### 網路（從監控主機到每台 DC）
| Port | 協定 | 用途 |
|---|---|---|
| ICMP | ping | 連通性 |
| 53 | TCP | DNS 查詢 |
| 88 | TCP | Kerberos |
| 135 | TCP | RPC（WMI/事件 log）|
| 389 | TCP | LDAP |
| 445 | TCP | SMB（SYSVOL/NETLOGON）|
| 464 | TCP | Kerberos password change |
| 636 | TCP | LDAPS |
| 3268 / 3269 | TCP | Global Catalog / GC over SSL |
| 9389 | TCP | ADWS（RSAT `Get-AD*` 走此協定）|
| 49152–65535 | TCP | RPC 動態埠（WMI/Event Log）|

### 服務帳號權限
- `hanlin\admonitor`：已 Domain Admins，所有檢查均可通過
- 若日後想縮權限，最低需求：
  - 對每台 DC 的 `Service Control Manager` 讀取（`Get-CimInstance Win32_Service`）
  - 對每台 DC 的 `Security` 等事件 log 讀取（`Event Log Readers` 群組）
  - AD 內 `Read replication metadata` 與 `Read property` 權限

## 技術選型

| 項目 | 選擇 | 理由 |
|---|---|---|
| 語言 | PowerShell 5.1+ | Windows 內建，無需安裝；調用 .NET 與 WMI 容易 |
| AD 查詢主力 | RSAT ActiveDirectory module（`Get-AD*`，走 ADWS 9389）| 提供 `Get-ADReplicationFailure` / `Get-ADReplicationPartnerMetadata` 等複製健康黃金指標；Setup 階段自動安裝 |
| AD 查詢輔助 | `System.DirectoryServices.Protocols`（純 .NET LDAP）| 用於 LDAP/LDAPS bind 健康度檢查、rootDSE 取時間 |
| 官方完整測試 | `dcdiag.exe /s:<IP> /u:.. /p:.. /test:Connectivity,Replications,Advertising,FsmoCheck` | RSAT 安裝後可用；補強 cmdlet 看不到的細節 |
| 服務/事件/磁碟查詢 | `Get-CimInstance` + DCOM session | 不需 WinRM TrustedHosts；只需 DC 端 RPC/DCOM 通；明文帳密透過 PSCredential 帶入 |
| SMB 共用檢查 | `New-PSDrive` 對 `\\IP\SYSVOL`、`\\IP\NETLOGON` | 同時驗證 SMB+認證+SYSVOL 完整性 |
| DNS 查詢 | `Resolve-DnsName -Server <DC IP>` | 直接打到 DC 上的 DNS，驗證 DNS 服務有沒有回應 |
| 時間偏移 | LDAP rootDSE 的 `currentTime` 屬性 vs 工作站時間 | 不需開 NTP、不依賴 w32tm |
| 寄信 | `Send-MailMessage` over `smtp.gmail.com:587` STARTTLS | 內建可用；App Password 走 PSCredential |
| 排程 | Windows Task Scheduler（`Register-ScheduledTask`），跑 SYSTEM | 內建；不需在 task 設定中存任何網域密碼 |
| 設定格式 | `settings.json` + `servers.csv` | JSON 易讀、CSV 易編輯；CSV 給 DC 清單最直覺 |
| AD 查詢認證 | settings.json 中 `QueryUser=hanlin\admonitor` + `QueryPassword`，每次 cmdlet 都顯式帶入 `-Credential` | 單一程式路徑；不論主機是否加網域都運作 |
| SMTP 認證 | settings.json 中 `AppPassword`（Gmail App Password）| 同檔；NTFS ACL 鎖死 Config 資料夾 |

## 檔案結構

```
E:\projects\ADmonitor\
├── CLAUDE.md                # Claude Code 自動載入；下次開啟即知專案脈絡
├── README.md                # 給 IT 維護者讀；部署、設定、ACL 強化、常見問題
├── docs\
│   └── PLAN.md              # 計畫主文件（從 user-profile 同步而來，跨機接續依據）
├── Config\
│   ├── servers.csv          # DC 清單（可隨時增刪、編輯）
│   ├── settings.json        # 認證、SMTP、排程、閾值、收件人（實際使用）
│   └── settings.example.json # 範本，密碼欄空白
├── Modules\
│   ├── ADHealthCheck.psm1   # 單台 DC 各類檢查函式
│   ├── ReportBuilder.psm1   # 彙整結果 → HTML
│   └── MailSender.psm1      # 寄信
├── CHANGELOG\
│   ├── INDEX.md             # 索引 + milestone 定義 + 已知技術 debt + 真實 AD 異常
│   └── YYYY-MM-DD.md        # 每日進度獨立檔（按日期命名）
├── Logs\
│   └── admonitor_*.log      # 每次執行的 transcript（自動建）
├── Reports\                 # 歷史 HTML 報告封存（保留 N 天，自動建）
├── Invoke-ADHealthCheck.ps1 # 主程式進入點
├── Setup.ps1                # 一鍵部署：偵測+安裝 RSAT、ACL 鎖 Config、註冊排程
├── Install-Schedule.ps1     # 註冊 Task Scheduler 工作
├── Uninstall-Schedule.ps1   # 移除 Task Scheduler 工作
└── Test-Configuration.ps1   # 預檢：讀 config、ping 全部 DC、跑一台完整檢查、寄測試信
```

### 跨機接續性
**整包 `E:\projects\ADmonitor\` 即為跨機接續的完整依據**。新機器上：
1. 拷貝整個資料夾到新機器
2. 用 Claude Code 進該目錄 → `CLAUDE.md` 自動載入
3. 讀 `docs\PLAN.md` 取得完整設計、看 `CHANGELOG\INDEX.md` 索引與各日 `CHANGELOG\YYYY-MM-DD.md` 進度
4. 直接接續，不需要重新討論計畫

User profile 路徑（`C:\Users\hl\.claude\plans\` 與 memory 目錄）是「working copy」：M1 完成時要同步一份計畫檔到 `docs\PLAN.md`，之後若計畫有重大變更，工作流程是「改 user-profile 計畫檔 → 確認後 copy 到 docs\PLAN.md」。memory 條目是 nice-to-have，不影響接續。

## 設定檔範本

### `Config\servers.csv`（**以實際使用為準**，含 Fqdn 欄）
```csv
Site,Name,Fqdn,IP,Type,Enabled
台南新忠廠,DCXZ1,DCXZ1.hanlin.com.tw,192.168.1.6,Full,true
台南新忠廠,DCXZ4,DCXZ4.hanlin.com.tw,192.168.1.5,Full,true
台南新樂廠,DCXZ1,DCXZ1.hanlin.com.tw,192.168.5.5,Full,true
中和分公司,DCTP,DCTP.hanlin.com.tw,192.168.3.5,Full,true
中和分公司,DCTP1,DCTP1.hanlin.com.tw,192.168.3.6,Full,true
桃園,DCTY,DCTY.hanlin.com.tw,192.168.30.6,RODC,true
台中,DCTJ2,DCTJ2.hanlin.com.tw,192.168.40.6,RODC,true
台中,DCTJ4,DCTJ4.hanlin.com.tw,192.168.40.5,RODC,true
高雄,DCKS5,DCKS5.hanlin.com.tw,192.168.70.6,RODC,true
```

> **欄位職責**：
> - **`IP`**：純網路檢查（Ping / Ports / DNS）— 用 IP 不依賴 DNS 解析
> - **`Fqdn`**：所有需認證的檢查（LDAP / WMI / SMB / RSAT / dcdiag）— 必用 FQDN，原因為 DC SMB SPN target validation 與 LDAP signing requirement 強制要求
>
> 此分工的決策歷程見 `CHANGELOG/2026-05-04.md`、技術細節見 memory `dc_auth_quirks.md`。

### `Config\settings.json`
```json
{
  "Domain": {
    "DnsName": "hanlin.com.tw",
    "QueryUser": "hanlin\\admonitor",
    "QueryPassword": "H@nlin711"
  },
  "Mail": {
    "SmtpServer": "smtp.gmail.com",
    "SmtpPort": 587,
    "UseStartTls": true,
    "From": "L133@hanlin.com.tw",
    "FromDisplayName": "AD Monitor",
    "AppPassword": "wdyr vqlb xfir dekl",
    "Recipients": ["wenjen@hanlin.com.tw"],
    "Cc": [],
    "SubjectTemplate": "[AD健康報告] {date} {overall} ({okCount}/{total} OK)"
  },
  "Schedule": {
    "DailyTime": "08:00",
    "TaskName": "ADMonitor_DailyHealthCheck",
    "RunAsUser": "SYSTEM"
  },
  "Thresholds": {
    "PingTimeoutMs": 1500,
    "PortTimeoutMs": 3000,
    "DiskFreeWarnPct": 20,
    "DiskFreeCritPct": 10,
    "TimeSkewWarnSec": 60,
    "TimeSkewCritSec": 300,
    "EventLogLookbackHours": 24,
    "EventLogMaxItemsPerHost": 20,
    "ReplicationLagWarnMinutes": 60,
    "ReplicationLagCritMinutes": 1440
  },
  "EventLogs": {
    "ErrorLogs": [
      "Directory Service",
      "DNS Server",
      "DFS Replication"
    ],
    "SecurityWatchlist": [
      { "Id": 4625, "Threshold": 20, "Description": "帳號登入失敗" },
      { "Id": 4740, "Threshold": 1,  "Description": "帳號鎖定" },
      { "Id": 4771, "Threshold": 20, "Description": "Kerberos 預先驗證失敗" },
      { "Id": 4776, "Threshold": 20, "Description": "NTLM 認證失敗" },
      { "Id": 4724, "Threshold": 1,  "Description": "嘗試重設他人密碼失敗" },
      { "Id": 4727, "Threshold": 1,  "Description": "建立全域安全群組" },
      { "Id": 4730, "Threshold": 1,  "Description": "刪除全域安全群組" },
      { "Id": 4728, "Threshold": 1,  "Description": "成員加入全域安全群組" },
      { "Id": 4729, "Threshold": 1,  "Description": "成員移出全域安全群組" },
      { "Id": 4732, "Threshold": 1,  "Description": "成員加入本機群組" },
      { "Id": 4733, "Threshold": 1,  "Description": "成員移出本機群組" }
    ]
  },
  "Reporting": {
    "ArchiveReports": true,
    "ReportRetentionDays": 60,
    "LogRetentionDays": 30,
    "Language": "zh-TW",
    "AlwaysSendMail": true
  }
}
```

## 健康檢查項目（每台 DC）

| # | 檢查 | 方法 | 失敗判定 |
|---|---|---|---|
| 1 | ICMP ping | `Test-Connection -ComputerName <IP> -Count 2 -Quiet` | 兩次都失敗 → CRIT |
| 2 | 關鍵 TCP Port | `TcpClient.ConnectAsync` 帶 timeout，逐個測試 | 任何必要 port 不通 → CRIT |
| 3 | DNS 服務 | `Resolve-DnsName -Server <IP> -Name hanlin.com.tw -Type SOA` | 例外或無結果 → CRIT |
| 4 | LDAP 綁定 | `LdapConnection` 連 IP:389 用 `admonitor` 帳密 `Bind()` | 例外 → CRIT |
| 5 | LDAPS 綁定 | 同上但走 IP:636 + SSL | 例外 → WARN（憑證問題不擋整體） |
| 6 | 時間偏移 | LDAP rootDSE `currentTime` vs 工作站 UTC | >閾值 → WARN/CRIT |
| 7 | 關鍵服務狀態 | `Get-CimInstance Win32_Service` over DCOM | NTDS/DNS/Kdc/Netlogon/W32Time/DFSR 任何一個非 Running → CRIT |
| 8 | 系統碟磁碟空間 | `Get-CimInstance Win32_LogicalDisk` over DCOM | 低於閾值 → WARN/CRIT |
| 9 | NTDS 資料庫碟空間 | 從註冊表 `NTDS\Parameters\DSA Database file` 解出，再查該磁碟 | 同上 |
| 10 | SYSVOL 共用 | `New-PSDrive -PSProvider FileSystem -Root \\IP\SYSVOL -Credential`、確認可列根目錄、立即 `Remove-PSDrive` | 例外 → CRIT |
| 11 | NETLOGON 共用 | 同上 `\\IP\NETLOGON`，立即 `Remove-PSDrive` | 例外 → CRIT |
| 12 | Directory Service 事件 | `Get-WinEvent -ComputerName <IP> -Credential -FilterHashtable @{LogName='Directory Service';Level=1,2;StartTime=...}` | 有 Error/Critical → WARN（列入明細） |
| 13 | DNS Server 事件 | 同上 LogName='DNS Server' | 同上 |
| 14 | DFS Replication 事件 | 同上 LogName='DFS Replication' | 同上（RODC 也適用） |
| 15 | Security log 重點事件 | `Get-WinEvent` 對 `Security` log 過濾**許可名單 Event ID**（見下表），僅當回看視窗內出現超過閾值次數才回報 | 超過閾值 → WARN（列入明細） |
| 16 | 複製失敗 | `Get-ADReplicationFailure -Target <IP> -Credential $cred`（RSAT）| 任一筆失敗 → CRIT，列出 Partner / FailureType / FirstFailureTime / FailureCount |
| 17 | 複製夥伴最後同步時間 | `Get-ADReplicationPartnerMetadata -Target <IP> -Scope Server -Credential $cred`（RSAT）| 任何 partition 上次成功 > 閾值（預設 60 分鐘）→ WARN；> 24 小時 → CRIT |
| 18 | DCDiag 核心測試（**read-only**，不加 /fix）| `dcdiag.exe /s:<IP> /u:hanlin\admonitor /p:<pwd> /test:Connectivity /test:Advertising /test:FsmoCheck` | 任一測試 failed → CRIT；輸出文字截到報告 |

### Security log 許可名單（預設值，可在 settings.json 調整）

| Event ID | 含意 | 預設閾值（24h 內） |
|---|---|---|
| 4625 | 帳號登入失敗 | ≥ 20 次 |
| 4740 | 帳號被鎖定 | ≥ 1 次 |
| 4771 | Kerberos 預先驗證失敗（密碼錯/時間飄移）| ≥ 20 次 |
| 4776 | NTLM 認證失敗（Status ≠ 0x0）| ≥ 20 次 |
| 4724 | 嘗試重設他人密碼失敗 | ≥ 1 次 |
| 4727 / 4730 | 建立/刪除全域安全群組 | ≥ 1 次（變更稽核）|
| 4728 / 4729 / 4732 / 4733 | 群組成員加入/移除 | ≥ 1 次（變更稽核，特別是 Domain Admins / Enterprise Admins）|

> Security log 大部分是 Information 級別，不能只用 Level=Error 過濾；改成「事件 ID 許可名單 + 次數閾值」邏輯。閾值在 settings.json 內逐 ID 設定，IT 可隨時調整。

> **必要 TCP Port**（Full DC）：53, 88, 135, 389, 445, 464, 636, 3268, 3269, 9389（ADWS）  
> **必要 TCP Port**（RODC）：同上（RODC 也是 GC，3268/3269 應通）  
> 9389 ADWS 是 RSAT `Get-AD*` cmdlets 走的協定，必須加入 port check 清單

## 主程式執行流程（`Invoke-ADHealthCheck.ps1`）

1. 讀 `Config\settings.json`、`Config\servers.csv`
2. 建立 PSCredential（AD 查詢用）+ PSCredential（SMTP 用）
3. 啟動 transcript log → `Logs\admonitor_yyyyMMdd_HHmmss.log`
4. **逐台序列**對每台 Enabled=true 的 DC 跑檢查 1–18；**禁止平行（避免對 AD 造成異常負載）**；每台組成一個 `[pscustomobject]` 結果集
   - 對每台 DC 設整體 timeout（60 秒）防止卡住整個流程
   - 個別檢查失敗不中斷後續檢查（每段 try/catch）
   - SYSVOL/NETLOGON 的 PSDrive 用 finally 區塊保證移除
5. 把所有 DC 結果交給 `ReportBuilder` 產生 HTML（含彩色摘要表 + 各 DC 詳情區段 + 彙整事件清單）
6. 報告寫到 `Reports\admonitor_yyyyMMdd.html`
7. 用 `MailSender` 寄信（HTML 內嵌於 body；Subject 套用 template）
8. 清理本機**自己**的超過保留天數的 log 與 report（不動 DC 上任何檔案）
9. 結束 transcript

## HTML 報告版型

- **頂部摘要**：總數 / 正常 / 警告 / 嚴重，整體健康燈號（綠/黃/紅），執行時間 + 工作站來源
- **彙整表**（按 Site 分組）：每列為一台 DC，欄位：Site、Name、IP、Type、Ping、Ports、LDAP、Services、Disk、SYSVOL、Events、整體狀態
- **詳情區**：每台 DC 一個摺疊區段（HTML `<details>`），列出所有檢查項目的 raw 結果
- **異常事件明細區**：彙整全部 DC 的 Critical/Error 事件成單一列表（欄位：DC / Site / Log / TimeCreated / Level / EventID / Source / Message 摘要 200 字內）；Security log 命中項目附加觸發的 Watchlist Description 與當日次數。**只列明細，不做 Top 統計**（依使用者要求）
- **CSS 內嵌**：避免外部資源；綠 `#2e7d32`、黃 `#f9a825`、紅 `#c62828`、灰 `#9e9e9e`（unknown）
- **語言**：依 `Reporting.Language` 切換 zh-TW（預設）/ en-US 兩套字串

## 一鍵部署（`Setup.ps1`）

`Setup.ps1` 在第一次部署或拷貝到新機器時執行（需系統管理員身分）；**會逐項檢查「執行環境需求」清單，任一項不符即中止並印出修正指引**：

```powershell
# 0. 最低版本與環境檢查
function Test-Prerequisites {
    $errors = @()

    # PowerShell 版本
    if ($PSVersionTable.PSVersion -lt [Version]'5.1') {
        $errors += "PowerShell 版本不足（目前 $($PSVersionTable.PSVersion)，需 5.1+）。請安裝 WMF 5.1: https://www.microsoft.com/download/details.aspx?id=54616"
    }

    # .NET Framework
    $netRel = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -EA SilentlyContinue).Release
    if (-not $netRel -or $netRel -lt 460798) {
        $errors += ".NET Framework < 4.7（Release=$netRel）。請升級到 4.8: https://dotnet.microsoft.com/download/dotnet-framework"
    }

    # settings.json 必填欄位檢查
    $cfg = Get-Content (Join-Path $PSScriptRoot 'Config\settings.json') -Raw | ConvertFrom-Json
    if (-not $cfg.Domain.QueryUser -or -not $cfg.Domain.QueryPassword) {
        $errors += "settings.json 中 Domain.QueryUser / QueryPassword 必填（hanlin\\admonitor + 密碼）"
    }
    if (-not $cfg.Mail.AppPassword) {
        $errors += "settings.json 中 Mail.AppPassword 必填（Gmail App Password）"
    }
    if (-not $cfg.Mail.Recipients -or $cfg.Mail.Recipients.Count -eq 0) {
        $errors += "settings.json 中 Mail.Recipients 至少要有一個收件人"
    }

    if ($errors) {
        Write-Host "`n=== 預檢失敗，無法繼續 ===" -ForegroundColor Red
        $errors | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        exit 1
    }
}

# 1. RSAT AD Module 偵測 + 自動安裝
function Ensure-RsatAdModule {
    if (Get-Module -ListAvailable -Name ActiveDirectory) {
        Write-Host "[OK] RSAT ActiveDirectory module 已安裝"
        return
    }
    Write-Host "[..] 未偵測到 RSAT，準備自動安裝"

    $productType = (Get-CimInstance Win32_OperatingSystem).ProductType
    # ProductType: 1=Workstation (Win10/11), 2=DC, 3=Server (member)

    if ($productType -eq 1) {
        # Win10/11 Client：用 Features on Demand
        $cap = Get-WindowsCapability -Online -Name 'Rsat.ActiveDirectory.DS-LDS.Tools*' |
               Where-Object State -ne 'Installed'
        if ($cap) {
            Add-WindowsCapability -Online -Name $cap.Name -ErrorAction Stop
            Write-Host "[OK] Win10/11 RSAT 安裝完成"
        }
    } else {
        # Server：用 Install-WindowsFeature
        Import-Module ServerManager -ErrorAction SilentlyContinue
        Install-WindowsFeature -Name RSAT-AD-PowerShell -ErrorAction Stop
        Write-Host "[OK] Server RSAT-AD-PowerShell 安裝完成"
    }

    # 二次確認
    if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
        throw "RSAT 安裝後仍找不到 ActiveDirectory module，請手動排查"
    }
}

# 2. 鎖 Config 資料夾 ACL
function Lock-ConfigAcl {
    $cfg = Join-Path $PSScriptRoot 'Config'
    icacls $cfg /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" | Out-Null
    Write-Host "[OK] Config 資料夾權限已鎖死（Administrators + SYSTEM）"
}

# 3. 呼叫 Install-Schedule.ps1 註冊排程
Test-Prerequisites
Ensure-RsatAdModule
Lock-ConfigAcl
& (Join-Path $PSScriptRoot 'Install-Schedule.ps1')
Write-Host "[DONE] 部署完成。可立即手動執行：powershell -File .\Invoke-ADHealthCheck.ps1"
```

> **首次部署標準流程**：
> 1. 建立一台 Windows Server 2022 VM（最小需求 1 vCPU / 2 GB RAM / 30 GB Disk）。**不需要加入網域**。
> 2. 確認網路通暢，能 ping 到所有 9 台 DC，並能連到 smtp.gmail.com:587
> 3. 將 ADmonitor 資料夾放到 `C:\ADmonitor\`
> 4. 編輯 `Config\settings.json`：填入 admonitor 密碼、SMTP App Password、收件人、執行時間
> 5. 以本機系統管理員執行：`.\Setup.ps1`
>    - 預檢通過 → 自動安裝 RSAT → 鎖 Config ACL → 註冊 Scheduled Task（跑 SYSTEM）
> 6. 立即手動跑一次驗證：`.\Test-Configuration.ps1`

## 排程註冊（`Install-Schedule.ps1`）

```powershell
# 流程：
# 1. 讀 settings.json 取得 Schedule.DailyTime / TaskName
# 2. New-ScheduledTaskAction：powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<repo>\Invoke-ADHealthCheck.ps1"
# 3. New-ScheduledTaskTrigger -Daily -At <DailyTime>
# 4. New-ScheduledTaskPrincipal -UserId SYSTEM -LogonType ServiceAccount -RunLevel Highest
# 5. Register-ScheduledTask -TaskName <TaskName> -Force
# 需以本機系統管理員身分執行
```

`Uninstall-Schedule.ps1` 對應做 `Unregister-ScheduledTask`。

> 為何用 SYSTEM 不用 hanlin\admonitor？因為 AD 查詢的認證已在 settings.json 裡顯式帶入；scheduled task 的 principal 只負責「能讀檔、能寫 log、能起 powershell」，SYSTEM 是本機最高權，最簡單可靠，且不需在 task 設定中存任何網域密碼。

## 安全強化（README 必寫）

`settings.json` 含明文 AD 密碼與 SMTP App Password。Setup.ps1 自動鎖 Config 資料夾 NTFS 權限：

```powershell
icacls "C:\ADmonitor\Config" /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F"
```

> 只有本機 Administrators 與 SYSTEM 能讀寫；其他人（包含一般使用者）完全無權限。  
> 進階強化（後續可選）：把兩個密碼欄改成 DPAPI 加密 SecureString — 但會綁定特定機器/帳號，失去「拷貝就能跑」的彈性。當前選擇明文 + ACL 是平衡點。

## 關鍵檔案／函式重點

- **`Invoke-ADHealthCheck.ps1`**：薄薄一層 orchestrator，匯入 modules、跑流程
- **`Modules\ADHealthCheck.psm1`**：
  - `Test-DCConnectivity`（ping）
  - `Test-DCPorts`（TCP 多 port）
  - `Test-DCDns`
  - `Test-DCLdapBind` / `Test-DCLdapsBind`
  - `Get-DCTimeSkew`（讀 rootDSE.currentTime）
  - `Get-DCServices`（CIM/DCOM 查 Win32_Service）
  - `Get-DCDiskSpace`（CIM/DCOM 查 Win32_LogicalDisk + 註冊表問 NTDS 路徑）
  - `Test-DCSysvolShare` / `Test-DCNetlogonShare`（New-PSDrive 後立刻 Remove-PSDrive，read-only）
  - `Get-DCEventErrors`（Get-WinEvent -ComputerName -Credential，掃 Directory Service / DNS Server / DFS Replication 三個 log 的 Critical/Error）
  - `Get-DCSecurityWatchlist`（Get-WinEvent 對 Security log 過濾 settings.json 中許可名單 Event ID，計次後若 ≥ 閾值才回報；自動處理 4625/4771/4776 中只取「失敗」結果的篩選）
  - `Get-DCReplicationFailures`（包 `Get-ADReplicationFailure -Target <IP> -Credential`）
  - `Get-DCReplicationPartnerMetadata`（包 `Get-ADReplicationPartnerMetadata -Target <IP> -Scope Server -Credential`，計算各 partition 的 LastReplicationSuccess 時間差）
  - `Invoke-DCDiag`（呼叫 `dcdiag.exe /s:<IP> /u:.. /p:..` 跑核心測試，正則解析 passed/failed；**指令字串為寫死常數，禁止外部 override**，永遠不含 /fix）
  - `Invoke-DCFullCheck`（總呼叫，回 `[pscustomobject]`）
- **`Modules\ReportBuilder.psm1`**：
  - `New-HtmlReport`（吃結果集 → 完整 HTML 字串）
  - `New-MailSubject`（套 template）
- **`Modules\MailSender.psm1`**：
  - 模組載入時即執行 `[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13`，確保 2012 R2 / .NET 4.5/4.6 環境下 Gmail SMTP（要求 TLS 1.2+）能正常握手
  - `Send-AdMonitorMail`（包 `Send-MailMessage` -UseSsl -Port 587，retry 一次）

## 開發 / 測試 / 部署 工作流

dev（Win11）跟 prod（Win2022 VM）跑**完全相同**的程式碼與設定檔。dev 階段直接在 Win11 跑，不用拷到 VM。

| 階段 | 機器 | 做什麼 |
|---|---|---|
| 開發/迭代 | Win11 dev 機 `E:\projects\ADmonitor` | 寫程式、改邏輯、單台 DC 測試、產 HTML、寄測試信 |
| 整合測試 | 同上 | `Test-Configuration.ps1` 對 9 台 DC 全掃 |
| 部署演練 | Win2022 VM | 拷整包 → `Setup.ps1` → 排程觸發驗證 |

### Win11 dev 機一次性準備
```powershell
# 裝 RSAT（一次性，與 VM 上完全一樣的步驟）
Add-WindowsCapability -Online -Name 'Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0'
```

### 設定檔範本
提供兩份檔：
- `Config/settings.json` — 實際使用，含密碼，部署時手動編輯
- `Config/settings.example.json` — 範本，密碼欄空白，給日後新環境照抄改用

`Logs/` 與 `Reports/` 由程式執行時自動建立，不用預先準備。

## 驗證方式（端到端）

1. **環境預檢**：`.\Setup.ps1 -PreCheckOnly`
   - 印出所有需求檢查結果
   - 不修改任何系統狀態
2. **Config 驗證**：`.\Test-Configuration.ps1`
   - 讀 settings.json + servers.csv，列印確認
   - Ping 全部 DC 一遍
   - 對隨機一台 Full DC 跑完整檢查
   - 寄一封 `[AD健康報告] 測試` 信給 wenjen@hanlin.com.tw
3. **單次手動執行**：`.\Invoke-ADHealthCheck.ps1`
   - 確認 `Reports\admonitor_yyyyMMdd.html` 產生
   - 收件人收到 HTML 信件，色彩、表格、摺疊正常
   - `Logs\admonitor_*.log` 內容完整
4. **排程註冊**：以本機系統管理員執行 `.\Install-Schedule.ps1`
   - 開「工作排程器」確認任務存在、觸發時間正確、帳號為 hanlin\admonitor
   - 右鍵「執行」測試 → 收到信、log 與 report 均產生
5. **故障注入**：暫時把 servers.csv 中某台 DC 的 IP 改成不存在的位址，確認該列在報告中顯示紅色 CRIT 但不影響其他台的掃描

## CLAUDE.md（專案記憶） — 應包含的內容

執行階段第一步建立 `E:\projects\ADmonitor\CLAUDE.md`，內容大綱：

```markdown
# ADmonitor — Claude Code 專案記憶

## 專案目的
每日掃描 hanlin.com.tw 9 台 DC 健康狀況，產出 HTML 報告寄給管理員。Read-only、不寫死 DC 清單、IT 可隨時調整。

## 部署環境
- **產線**：Windows Server 2022 VM（不需加網域），跑 Windows 工作排程器，daily 08:00
- **dev**：Win11，跟產線完全同程式碼，PS 5.1 + RSAT 即可

## 認證模式
**單一路徑**：永遠用 settings.json 中 hanlin\admonitor + 密碼做 AD 查詢。Scheduled Task 跑 SYSTEM。  
不做雙模式、不做 Kerberos / 不依賴加網域。

## Read-Only 鐵則（不可違反）
不准用 Set-/New-/Remove-/Sync-/Add-/Move-/Disable-/Enable-/Reset- 開頭的 cmdlet 對 AD/DC 操作。  
dcdiag 永遠不加 /fix。詳見計畫檔的「Read-Only 保證」章節。  
PR / 改動完成後必跑：grep `Set-AD|New-AD|...|/fix` 應命中為 0。

## 不用 git
專案目前不用版本控制。settings.json 直接放實際密碼；改動靠手動備份。

## 關鍵檔案
- 計畫主文件：`docs\PLAN.md`（所有設計決策的權威來源；跨機接續時讀這份）
- 進度紀錄：`CHANGELOG\` 資料夾（每日獨立檔 `YYYY-MM-DD.md` + `INDEX.md` 索引；M1..M9 milestone）
- DC 清單：`Config\servers.csv`
- 設定：`Config\settings.json`（含密碼，ACL 鎖死）
- 主程式：`Invoke-ADHealthCheck.ps1`
- 部署腳本：`Setup.ps1`

## 常用指令
```powershell
.\Test-Configuration.ps1          # 預檢
.\Invoke-ADHealthCheck.ps1        # 手動執行一次
.\Setup.ps1                       # 首次部署（需系統管理員）
.\Install-Schedule.ps1            # 重新註冊排程
.\Uninstall-Schedule.ps1          # 移除排程
```

## 關鍵決策（Why）
- 明文密碼 + NTFS ACL，不用 DPAPI：保留拷貝即可跑的彈性
- 不加網域：dev/prod 一致、減少前置條件
- Scheduled Task 跑 SYSTEM：不在 task 設定存網域密碼
- 網路測試用 IP、認證類查詢用 FQDN：DC SMB SPN target validation 拒絕 IP、LDAP signing 對 IP 也不穩定（決策歷程見 `CHANGELOG\2026-05-04.md`）
- PowerShell 5.1（不用 PS 7）：Windows 內建、零安裝
- 用 RSAT：取得 Get-ADReplicationFailure 等黃金 cmdlet
- SecurityWatchlist 預設關：屬資安稽核非 AD 健康；遠端掃 24h Security log 太慢；可用 EventLogs.EnableSecurityWatchlist=true 開啟

## 已知未做事項
詳見計畫檔的「範圍外」與「後續可能的演進」章節。
```

## 進度檢查點（避免中斷後接續困難）

實作分為以下 9 個獨立 milestone，每完成一個就在 `CHANGELOG\YYYY-MM-DD.md`（當日對應檔）寫一行 `[HH:mm] M{n} done — <短描述>`，下次進來看 `CHANGELOG\INDEX.md` 索引找到對應日期就知道接哪裡：

| Milestone | 內容 | 完成判定 |
|---|---|---|
| **M1** | 骨架建立：建資料夾、寫 `Config/servers.csv`、`Config/settings.example.json`、`CLAUDE.md`、`docs/PLAN.md`（從 user-profile 計畫檔同步）、`CHANGELOG/INDEX.md` | 結構齊全；新機器拷貝整包即可接續 |
| **M2** | `Modules\ADHealthCheck.psm1` 函式骨架（每函式回 stub object）+ 私用 helper（DCOM CIM session 建立、PSCredential 包裝）| 模組可 import，呼叫 stub 不報錯 |
| **M3** | 連通性與基本檢查實作：Ping / Ports / DNS / LDAP / LDAPS / 時間偏移 | 對單台 DC 執行回正確結果 |
| **M4** | WMI/事件 log 檢查：服務、磁碟、SYSVOL/NETLOGON、3 個 log + Security watchlist | 同上 |
| **M5** | RSAT 檢查：`Get-ADReplicationFailure`、`Get-ADReplicationPartnerMetadata`、`Invoke-DCDiag` | 同上 |
| **M6** | `Modules\ReportBuilder.psm1` HTML 渲染 + `Modules\MailSender.psm1` 寄信（含 TLS 1.2 強制） | 跑一次主程式產出 HTML、收到測試信 |
| **M7** | `Invoke-ADHealthCheck.ps1` 主流程整合 + transcript log + 保留期清理 | 全流程 end-to-end OK |
| **M8** | `Setup.ps1` + `Install-Schedule.ps1` + `Uninstall-Schedule.ps1` + `Test-Configuration.ps1` | Win11 上跑 Setup → 排程出現於工作排程器 → 手動觸發 → 收信 |
| **M9** | `README.md` 撰寫 + 自我檢查跑 Read-Only grep + 9 台 DC 全掃驗收 | 報告產出無錯、grep 命中 0 |

## Memory 應記錄的條目（持久化到 C:\Users\hl\.claude\projects\E--projects-ADmonitor\memory\）

| 類型 | 名稱 | 一句話 |
|---|---|---|
| project | `deployment_target.md` | 產線 Win Server 2022 VM（不加網域），dev Win11；都用 settings.json 中 admonitor 帳密 |
| project | `read_only_constraint.md` | 對 AD/DC 永遠 read-only；禁用 Set/New/Remove/Sync/Add/Move/Disable/Enable/Reset 動詞與 dcdiag /fix |
| project | `no_git.md` | 專案目前不用 git，settings.json 直接含實際密碼，靠 NTFS ACL 與檔案備份保護 |
| feedback | `single_auth_path.md` | 使用者明確要求單一認證路徑（用 settings.json 中 admonitor），拒絕雙模式 / Kerberos fallback 設計 |
| feedback | `minimize_preconditions.md` | 拷貝即用、最少前置條件、避免複雜 setup 學習曲線；可接受明文密碼換取維運簡單 |
| reference | `plan_file.md` | 主計畫檔：`C:\Users\hl\.claude\plans\dc-ad-ad-iridescent-puddle.md` |
| reference | `progress_file.md` | 實作進度：`E:\projects\ADmonitor\CHANGELOG\` 資料夾（INDEX.md + 每日 YYYY-MM-DD.md）|

## 範圍外（這次不做）

- DPAPI / SecretManagement 加密儲存（使用者選擇明文 + ACL）
- Web Dashboard / 歷史趨勢圖（這次只做每日 email 報告）
- 多語系 i18n 完整框架（只做 zh-TW + 英文兩套寫死字串）
- Slack/Teams/Line Notify webhook（先做 email；之後可以加）
- repadmin 整合（`Get-ADReplicationFailure` + `Get-ADReplicationPartnerMetadata` 已涵蓋等價資訊）

## 後續可能的演進（先記著、本次不動）

- 出現 CRIT 時額外推 Teams/Line webhook
- 報告附 30 天健康趨勢圖
- 改為 service account + DPAPI；rotate AD 密碼自動化
- 分離 Full DC / RODC 的檢查邏輯（目前共用，差別僅在 port 集合）
