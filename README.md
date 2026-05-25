# ADmonitor — 每日 DC 健康巡檢報告系統

每日固定時間自動掃描 `hanlin.com.tw` 全部 9 台 DC（含 RODC）的健康狀況，產出 HTML 報告並寄給指定管理員。

> **Read-only 設計**：對 AD 與所有 DC 完全唯讀，不修改任何資料、不影響 AD 正常運作。詳見 [docs/PLAN.md](docs/PLAN.md)。

---

## 執行環境需求

| 項目 | 預期 |
|---|---|
| OS | Windows Server 2022（也相容 2019/2016/2012R2、Win10/11）|
| PowerShell | 5.1+ |
| .NET Framework | 4.7+（建議 4.8）|
| RSAT-AD-PowerShell | 由 `Setup.ps1` 自動安裝 |
| 加網域 | **不需要** |
| Scheduled Task 執行帳號 | `SYSTEM` |
| AD 查詢帳號 | `hanlin\admonitor`（Domain Admins，密碼填入 `Config\settings.json`）|

### 網路（從監控主機到每台 DC）
TCP: 53 / 88 / 135 / 389 / 445 / 464 / 636 / 3268 / 3269 / 9389、ICMP、RPC 動態埠 (49152–65535)

### DNS 解析需求
**監控主機必須能解析 servers.csv 中各 DC 的 FQDN**（例如 `DCXZ1.hanlin.com.tw`）。原因見「對 DC 認證」章節。  
作法擇一：
- 把監控主機的網卡 DNS 設為公司內部 DNS（推薦，一勞永逸）
- 或在 `C:\Windows\System32\drivers\etc\hosts` 寫死 9 台 DC 對應

---

## 部署流程（首次）

1. 建立 Windows Server 2022 VM（最小需求 1 vCPU / 2 GB RAM / 30 GB Disk）。**不需加入網域**。
2. 確認網路通暢：能 ping 到所有 9 台 DC，並能連到 `smtp.gmail.com:587`。
3. 將整個 ADmonitor 資料夾放到 `C:\ADmonitor\`（路徑可改，但保持完整資料夾結構）。
4. 從範本複製設定檔並填入密碼：
   ```powershell
   Copy-Item Config\settings.example.json Config\settings.json
   notepad Config\settings.json
   ```
   必填欄位：
   - `Domain.QueryUser` / `QueryPassword`：admonitor 帳密
   - `Mail.AppPassword`：Gmail App Password
   - `Mail.From` / `Mail.Recipients`
5. 編輯 `Config\servers.csv`（增刪 DC、改 IP、改 Site/Name、改 Enabled）。
6. **以本機系統管理員身分** 執行 PowerShell：
   ```powershell
   Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
   .\Setup.ps1
   ```
   會自動：
   - 環境預檢（PS / .NET / 必填欄位 / Admin）
   - 安裝 RSAT-AD-PowerShell（如未裝）
   - 鎖定 `Config\` 資料夾 ACL（僅 Administrators + SYSTEM）
   - 註冊 Scheduled Task（每日 08:00，跑 SYSTEM）
7. 立即手動驗證：
   ```powershell
   .\Test-Configuration.ps1
   ```
   會 ping 全部 DC、對第一台 Full DC 跑完整檢查、寄一封測試信。

---

## 開發 / 測試 / 部署 工作流

dev（Win11）跟 prod（Win Server 2022 VM）跑**完全相同**的程式碼與設定檔。

| 階段 | 機器 | 做什麼 |
|---|---|---|
| 開發/迭代 | Win11 dev 機 | 寫程式、單台 DC 測試、產 HTML、寄測試信 |
| 整合測試 | 同上 | `.\Test-Configuration.ps1` 對 9 台 DC 全掃 |
| 部署演練 | Win Server 2022 VM | 拷整包 → `.\Setup.ps1` → 排程觸發驗證 |

### Win11 dev 機一次性準備
```powershell
# 裝 RSAT（一次性，與 VM 一樣）
Add-WindowsCapability -Online -Name 'Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0'
```

---

## 常用指令

```powershell
.\Setup.ps1 -PreCheckOnly         # 只跑預檢，不修改系統
.\Setup.ps1                       # 一鍵部署（需系統管理員）
.\Test-Configuration.ps1          # 預檢：載入模組 → ping 9 台 → 跑完整檢查 → 寄測試信
.\Test-Configuration.ps1 -NoMail  # 同上但不寄信

.\Invoke-ADHealthCheck.ps1                          # 手動執行一次完整流程
.\Invoke-ADHealthCheck.ps1 -NoMail                  # 不寄信
.\Invoke-ADHealthCheck.ps1 -ServerFilter '高雄'     # 只掃 Site/Name/IP 含關鍵字的 DC（除錯用）

.\Install-Schedule.ps1            # 重新註冊排程（讀 settings.json 中時間）
.\Uninstall-Schedule.ps1          # 移除排程
```

---

## 設定檔說明

### `Config\servers.csv`
逐列為一台 DC，欄位：`Site,Name,Fqdn,IP,Type,Enabled`。
- `Fqdn` 必填：認證類查詢（LDAP / SMB / WMI / RSAT / dcdiag）的連線目標。**不能用 IP**（會被 SMB SPN target name validation 拒絕、LDAP signing 也對 IP 不穩）。詳見「對 DC 認證的三個必踩坑」。
- `IP` 用於純網路檢查（Ping / Ports / DNS）— 不依賴 DNS 解析、可獨立判斷網路連通性。
- `Type` 為 `Full` 或 `RODC`（目前檢查邏輯共用，僅供報告顯示）
- `Enabled` 設為 `true` 才會被掃描；要暫停某台改 `false`

### `Config\settings.json`
詳見檔內各區塊註解。重要欄位：

- `Domain.DnsName`：網域 DNS 名稱（DNS SOA 查詢用）
- `Domain.QueryUser` / `QueryPassword`：AD 查詢帳密（必填）
- `Mail.SmtpServer` / `SmtpPort` / `From` / `AppPassword` / `Recipients`：寄信設定
- `Schedule.DailyTime`：每日執行時間，HH:mm
- `Schedule.TaskName`：Task Scheduler 任務名稱
- `Thresholds.*`：各檢查項閾值（時間偏移、磁碟、複製延遲）
- `EventLogs.ErrorLogs`：要掃 Critical/Error 的 log 名稱清單
- `EventLogs.SecurityWatchlist`：Security log 觀察清單（Event ID + 24h 閾值）

修改 `Config\settings.json` 後**不需重新註冊排程**（排程只執行主程式，主程式每次跑都會重讀設定）；若改了 `Schedule.DailyTime` 才需要重跑 `.\Install-Schedule.ps1`。

---

## 健康檢查項目（每台 DC）

| 檢查 | 說明 |
|---|---|
| Connectivity | ICMP ping |
| Ports | TCP 53/88/135/389/445/464/636/3268/3269/9389 |
| DNS | 對 DC 的 53 port 查 SOA |
| LDAP / LDAPS | 用 admonitor 帳密 bind 389 / 636 |
| TimeSkew | LDAP rootDSE.currentTime vs 本機 UTC |
| Services | NTDS / DNS / Kdc / Netlogon / W32Time / DFSR 是否 Running |
| Disk | 所有固定磁碟空餘空間（任何低於閾值都告警）|
| SYSVOL / NETLOGON | 用 admonitor 帳密映射共用、確認可存取後立即斷 |
| EventErrors | 過去 24h 內 Directory Service / DNS Server / DFS Replication log 的 Critical/Error |
| SecurityWatchlist | Security log 中 Watchlist Event ID 24h 內次數超閾值 |
| ReplicationFailures | `Get-ADReplicationFailure` |
| ReplicationLag | `Get-ADReplicationPartnerMetadata` 計算各 partition 的 LastReplicationSuccess 落差 |
| DCDiag | `dcdiag.exe /test:Connectivity /test:Advertising /test:FsmoCheck`（永遠不加 /fix；不含 `/test:Services` 因 dcdiag 對 modern Windows DnsCache 服務型別誤報，且 Services Running 已由本工具的 Services 檢查涵蓋）|

---

## 設定檔重要欄位

`Config\settings.json`：
- `Domain.QueryUser` / `QueryPassword` — 必填，AD 查詢用網域帳密（建議 Domain Admins）
- `Mail.From` / `Mail.AppPassword` / `Mail.Recipients` — 寄件人 email、Gmail App Password、收件人陣列。**Mail.FromDisplayName 目前不使用**（PS 5.1 Send-MailMessage 對 `"DisplayName" <email>` 解析會失敗）
- `Schedule.DailyTime` — 每日執行時間（24h 格式，如 "08:00"）
- `Thresholds.EventLogLookbackHours` — 事件 log 回看小時數，預設 24；dev 測試可調 1 加速
- `EventLogs.EnableSecurityWatchlist` — **預設 false**。Security log 觀察清單為資安稽核功能，並非 AD 健康檢查；遠端掃 Security log 24h 約 5–10 分鐘/台，會大幅拖慢執行時間。需要時設 true。
- `Reporting.LogRetentionDays` / `ReportRetentionDays` — 本機 log/HTML 報告保留天數

`Config\servers.csv`：欄位 `Site,Name,Fqdn,IP,Type,Enabled`。**`Fqdn` 必填**（連線目標、Kerberos SPN 比對）。`IP` 用於 ping/port/DNS 純網路檢查。`Type` 為 `Full` 或 `RODC`。

## 故障排除

| 症狀 | 可能原因 | 排查 |
|---|---|---|
| 寄信失敗「指定字串不在電子郵件地址必要表單中」 | settings.json 中 Recipients/Cc 被 JSON converter 誤轉成 Hashtable | 確認 ConvertTo-HashtableInternal 函式內**有先排除 primitive**（含 string）才進 PSCustomObject 分支 |
| LDAP bind「The supplied credential is invalid」但 RDP 用同帳密通 | 1) 連 IP 而非 FQDN（SMB SPN 驗證）<br>2) 沒開 LDAP Signing/Sealing<br>3) NetworkCredential 沒拆 domain\user | 三項都檢查（見「對 DC 認證的三個必踩坑」） |
| 9 台都 CRIT | Mail Recipients 失效或 ReplicationFailures `-Server` 參數錯（應為 `-EnumeratingServer`）| 看 `Logs\admonitor_*.log` 詳查；對單台直接呼 `Invoke-DCFullCheck` debug |
| ReplicationFailures CRIT 但 IT 確認無問題 | AD 殘留 FailureCount=0 紀錄 | 程式已過濾 `>0`；若仍誤報請檢查 `Get-DCReplicationFailures` 函式 |
| RODC 顯示 LDAPS WARN | RODC 通常無 LDAPS 憑證 | 預期行為，不用處理；判斷為 WARN 不擋整體 |
| RSAT 三項（ReplicationFailures/Lag/DCDiag）全 UNKNOWN | RSAT-AD-PowerShell 未裝 | `Add-WindowsCapability -Online -Name 'Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0'` 或重跑 `Setup.ps1` |
| 高雄 DCKS5 必 CRIT | 從監控主機網段不可達 | 檢查網路路由 / 防火牆；非可控狀況可在 servers.csv 將 Enabled 設 false 暫不掃 |
| 某台 DCDiag UNKNOWN，output 顯示 `主機 XXX.hanlin.com.tw 無法解析為 IP 位址` | servers.csv 該列 `Fqdn` 欄位拼錯（typo）或 DNS 無此主機紀錄 | 1) 檢查 `Fqdn` 是否與 DC 真實 hostname 一致（dcdiag 內部會用 DC 自己宣告的名稱，不是 IP）2) 監控主機 `nslookup <Fqdn>` 確認可解析 |
| 某台 DCDiag 一律 CRIT 且 output 抱怨 `不正確服務類型: DnsCache` | dcdiag 內建表停在 Win 2008/2012 期，把 modern Windows 已併入 svchost share group 的 DnsCache 誤報 | 已從 `$Script:DCDIAG_TESTS` 移除 `Services`，**不要**手動加回；服務 Running 由 `Get-DCServices` 涵蓋 |
| 跑第一台 DC OK，第二台起 dcdiag 全 1326「使用者名稱或密碼不正確」 | `Get-WinEvent -Credential` 在主 PS process token 留 SSPI 殘留毒化後續 dcdiag | 已用 `Invoke-RemoteWinEventInternal` (Start-Job 隔離) 解決；**不要**把 `Get-WinEvent` 改回直接呼叫主 process |

## 對 DC 認證的三個必踩坑（維護者必讀）

從非加網域工作站對 hanlin.com.tw DC 做 SMB / LDAP 認證，這三件事少做一件就會失敗（發現過程見 `CHANGELOG\2026-05-04.md`）：

1. **連線目標必須用 FQDN，不能用 IP** — DC SMB SPN target name validation 會擋掉用 IP 的連線
2. **非 SSL LDAP 必須開 SessionOptions.Signing + Sealing** — KB5005413 後 DC 預設要求 LDAP signing；沒開會回「認證無效」誤導訊息
3. **NetworkCredential 必須拆 domain\user 成三參數版** — `New-Object NetworkCredential('admonitor', $pass, 'hanlin')`，兩參數版會被誤判

這三件事都已實作於 `Modules\ADHealthCheck.psm1` 的 `New-LdapConnectionInternal` 與 `Test-DCSmbShareInternal` 等函式。**若日後要把 IP 改回連線目標、或拿掉 Signing/Sealing 設定、或改回兩參數 NetworkCredential，都會直接讓認證失敗**。

## Read-Only 鐵則（維護者必讀）

對 AD 與 DC 的所有操作必須是 read-only。**禁用以下動詞** 的 cmdlet 對 AD/DC 操作：
`Set-` / `New-` / `Remove-` / `Sync-` / `Add-` / `Move-` / `Disable-` / `Enable-` / `Reset-`

`dcdiag.exe` **絕對不加** `/fix` / `/RegisterInDNS` / `/RecreateMachineAccount` 等修復旗標。

每次重大改動後，跑這個自我檢查（精準匹配，避開 helper 函式名 `New-AdmCredential` 等誤判）：

```powershell
$pattern = '(?-i)\b(Set|New|Remove|Sync|Add|Move|Disable|Enable|Reset)-AD[A-Z]|Clear-EventLog|Wevtutil\s+cl\b|w32tm\s+/resync|dcdiag.*?/fix\b|/RegisterInDNS\b|/RecreateMachineAccount\b'
Get-ChildItem -Recurse -Include *.ps1,*.psm1 | Select-String -Pattern $pattern
```

命中應為 0。
- `(?-i)` 強制大小寫敏感（避開 `New-AdmC...` 等本地 helper 名）
- `-AD[A-Z]` 只匹配 `Set-ADUser`、`Set-ADObject` 這類 AD cmdlet，不會匹配 `Set-Admin*`
- `dcdiag.*?/fix\b` 只在同一行有 `dcdiag` 時才認 `/fix`（避開註解中描述「禁止 /fix」的說明）

---

## 安全性

`Config\settings.json` 含明文帳密。`Setup.ps1` 自動鎖定資料夾 NTFS：

```powershell
icacls Config /inheritance:r /grant:r 'Administrators:(OI)(CI)F' 'SYSTEM:(OI)(CI)F'
```

只有本機 Administrators 與 SYSTEM 能讀寫。

進階強化（未實作）：把兩個密碼欄改成 DPAPI 加密 SecureString — 但會綁機器/帳號，失去拷貝彈性。

---

## 疑難排解

| 症狀 | 排查 |
|---|---|
| `.\Setup.ps1` 預檢失敗 | 看訊息逐項修正：PS 版本、.NET、Admin 權限、settings.json 必填欄位 |
| RSAT 安裝失敗 | Win10/11 走 Features on Demand 需網路；Server 走 Install-WindowsFeature |
| 寄信失敗 | 檢查 Gmail App Password 是否正確；確認 `smtp.gmail.com:587` 通；TLS 1.2 已強制 |
| 某台 DC 全紅 | 先看 Ping 是否通；其次看 Ports（445 不通通常是防火牆）；再看 LDAP（憑證/權限） |
| Service 檢查 CRIT 但服務確實 Running | DCOM/RPC 流量可能被防火牆擋；確認 135 port + 動態高 port 通 |
| Replication 檢查 UNKNOWN | RSAT 未安裝或 ADWS port 9389 不通 |
| HTML 內中文亂碼 | 報告檔以 UTF-8 BOM 寫出；如外部工具解析錯誤，用 `notepad` 直接開不會有問題 |

執行紀錄都在 `Logs\admonitor_yyyyMMdd_HHmmss.log`（PowerShell transcript 格式），保留 30 天。  
歷史報告在 `Reports\admonitor_yyyyMMdd.html`，保留 60 天。  
保留天數可在 `settings.json` 內 `Reporting.LogRetentionDays` / `ReportRetentionDays` 調整。

---

## 跨機接續

整個 `E:\projects\ADmonitor\` 資料夾即為跨機接續的完整依據。新機器上：
1. 拷貝整個資料夾過去
2. 執行 `.\Setup.ps1`（會自動裝 RSAT、鎖 ACL、註冊排程）
3. 執行 `.\Test-Configuration.ps1` 驗收

`docs\PLAN.md` 是設計決策的權威來源；`CHANGELOG\` 是按日期獨立存檔的專案歷程紀錄（索引 `CHANGELOG\INDEX.md`，每日 `CHANGELOG\YYYY-MM-DD.md`）；`CLAUDE.md` 是給 Claude Code 自動載入的專案脈絡。
