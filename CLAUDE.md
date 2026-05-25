# ADmonitor — Claude Code 專案記憶

## 專案目的
每日掃描 `hanlin.com.tw` 9 台 DC 健康狀況，產出 HTML 報告寄給管理員 (`wenjen@hanlin.com.tw`)。Read-only、不寫死 DC 清單、IT 可隨時調整。

## 部署環境
- **產線**：Windows Server 2022 VM（不需加網域），跑 Windows 工作排程器，daily 08:00（時間可調）
- **dev**：Win11，跟產線完全同程式碼，PS 5.1 + RSAT 即可

## 認證模式
**單一路徑**：永遠用 `Config\settings.json` 中 `hanlin\admonitor` + 密碼做 AD 查詢。Scheduled Task 跑 SYSTEM。
不做雙模式、不做 Kerberos、不依賴加網域。

## 對 DC 認證的三個必踩坑（請參考 `docs/PLAN.md` 與 memory `dc_auth_quirks.md`）
1. **連線必須用 FQDN，不能 IP**（SMB SPN target name validation）— servers.csv 的 Fqdn 欄位
2. **非 SSL LDAP 必須開 SessionOptions.Signing + Sealing**（KB5005413 hardening）
3. **NetworkCredential 必須拆 domain\user 成三參數版**（不能整個 `hanlin\admonitor` 塞兩參數版）

## RSAT cmdlet 命名陷阱（修改 RSAT 用法時必看）
- `Get-ADReplicationFailure` 的 ADWS 端點參數叫 **`-EnumeratingServer`**（無 'n'）
- `Get-ADReplicationPartnerMetadata` 的同一個概念叫 **`-EnumerationServer`**（有 'n'）
- 兩個都 **不接受** `-Server`（會丟 ParameterBindingException）
- 兩個都需要 `-Target $Fqdn -EnumeratingServer/EnumerationServer $Fqdn -Credential $cred`，缺一不可
- ADReplicationFailure 結果中 `FailureCount=0` 是 AD 自動清整中的歷史紀錄，**不該** 列為 CRIT，必須過濾 `>0`

## PowerShell 5.1 雷區（改 converter / mail / 子程序時必看，請參考 memory `powershell_pitfalls.md`）
1. **`$obj -is [pscustomobject]` 對字串也回 true**（PSObject 包裝普及全型別）
   - 寫 JSON→Hashtable converter 時必須先排除 primitive：`$obj -is [string] -or $obj -is [bool] -or $obj.GetType().IsPrimitive`
   - 否則字串會被當「有 Length 屬性的物件」遞迴成 `@{Length=20}`
2. **`@(string)` 會被 PowerShell unwrap 回 string；接著 `.Count` 取到 string.Length 而非陣列長度**
   - 解：用顯式 `[List[object]]` + 回傳前用 unary `,` 包裝：`return ,$list.ToArray()`
3. **`Send-MailMessage -From '"Name" <email>'` 會丟「指定字串不在電子郵件地址必要表單中」**
   - 解：From 直接用純 email；display name 透過 MailMessage 物件後處理或暫不支援
4. **函式內用 `$args` 變數會 shadow PowerShell automatic 變數**
   - 解：改名為 `$dcdiagArgs` / `$myArgs` 等明確名稱
5. **`.psm1` / `.ps1` 含中文必須 UTF-8 BOM**，否則 PS 5.1 解碼成 CP950 parser 失敗
   - 寫完用 `[System.IO.File]::WriteAllText($f, $c, (New-Object System.Text.UTF8Encoding $true))` 強轉

## 設計上有意關閉、可需要時開啟的功能
- **`EventLogs.EnableSecurityWatchlist`**：預設 `false`。Security log 4625/4776 等屬資安稽核非 AD 健康，且遠端掃 24h Security log 每台耗時 5–10 分鐘。設成 `true` 可重新啟用。
- **dev 機通常無法跑 RSAT 檢查**（ReplicationFailures / ReplicationLag / DCDiag），需先 `Add-WindowsCapability -Online -Name 'Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0'`（admin 身分）。Setup.ps1 會自動處理產線部署。
- **單台 ping 不通即跳過**該台所有遠端認證類檢查（避免每項各自 RPC timeout 累加 5+ 分鐘）。在 Invoke-DCFullCheck 內。

## dev 端開發注意
- dev 機（Win11 WORKGROUP）若要呼叫 RSAT 的 `Get-AD*`，**必須對每個 cmdlet 都顯式帶 `-Credential` 與 `-EnumeratingServer/-EnumerationServer`**（無法 default discovery，會出現「找不到執行 ADWS 的預設伺服器」warning）
- `(Get-CimInstance Win32_ComputerSystem).PartOfDomain` 應為 `False`、`Domain` 為 `WORKGROUP` 才符合預期 dev 模式

## Read-Only 鐵則（不可違反）
不准用 `Set-` / `New-` / `Remove-` / `Sync-` / `Add-` / `Move-` / `Disable-` / `Enable-` / `Reset-` 開頭的 cmdlet 對 AD/DC 操作。
`dcdiag.exe` 永遠不加 `/fix`、`/RegisterInDNS`、`/RecreateMachineAccount` 等修復旗標。
詳見 `docs\PLAN.md` 的「Read-Only 保證」章節。

每次重大改動後手動跑一次自我檢查：
```powershell
Get-ChildItem -Recurse -Include *.ps1,*.psm1 |
  Select-String -Pattern 'Set-AD|New-AD|Remove-AD|Sync-AD|Add-AD|Move-AD|Disable-AD|Enable-AD|Reset-AD|Clear-EventLog|Wevtutil cl|w32tm /resync|/fix\b'
```
命中應為 0（除了註解中的「禁止」說明）。

## 不用 git
此專案目前不用版本控制。`Config\settings.json` 直接放實際密碼；改動靠手動備份。

## 關鍵檔案
- 計畫主文件：`docs\PLAN.md`（所有設計決策的權威來源；跨機接續時讀這份）
- 進度紀錄：`CHANGELOG\` 資料夾（每日獨立檔 `YYYY-MM-DD.md` + `INDEX.md` 索引；含 M1..M9 milestone 進度、技術 debt、真實 AD 異常）
  - **寫入前必先確認今天的正確日期**（`Get-Date -Format 'yyyy-MM-dd'` 或 session 提供的 currentDate），不要從對話脈絡推測，避免寫到錯誤的日期檔
- DC 清單：`Config\servers.csv`（**`Name` 與 `Fqdn` 必須對應同一台 DC** — Fqdn 由 dcdiag 用來做 LDAP search，typo 會回 `主機 XXX 無法解析為 IP 位址` → DCDiag UNKNOWN）
- 實際設定：`Config\settings.json`（含密碼，ACL 鎖死）
- 設定範本：`Config\settings.example.json`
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
- **明文密碼 + NTFS ACL**，不用 DPAPI：保留拷貝即可跑的彈性
- **不加網域**：dev/prod 一致、減少前置條件
- **Scheduled Task 跑 SYSTEM**：不在 task 設定存網域密碼
- **網路測試用 IP、認證類查詢用 FQDN**：DC SMB SPN target validation 拒絕 IP 連線、LDAP signing requirement 對 IP 也不穩定。Ping/Port/DNS 留 IP，其餘走 FQDN。（決策歷程見 `CHANGELOG\2026-05-04.md`）
- **PowerShell 5.1**（不用 PS 7）：Windows 內建、零安裝
- **用 RSAT**：取得 `Get-ADReplicationFailure` 等黃金 cmdlet
- **SecurityWatchlist 預設關**：屬資安稽核非 AD 健康；遠端掃 24h Security log 太慢；可用 `EventLogs.EnableSecurityWatchlist=true` 開啟

## 跨機接續
整個 `E:\projects\ADmonitor\` 資料夾即為跨機接續的完整依據。新機器上：
1. 拷貝整個資料夾過去
2. 用 Claude Code 進該目錄 → 本檔（CLAUDE.md）自動載入
3. 讀 `docs\PLAN.md` 取得完整設計、看 `CHANGELOG\INDEX.md` 索引與 `CHANGELOG\YYYY-MM-DD.md` 各日進度
4. 直接接續，不用重新討論

## 已知未做事項
詳見 `docs\PLAN.md` 的「範圍外」與「後續可能的演進」章節。

## DCDiag 跨 DC 污染防線（改 EventErrors / DCDiag 順序時必看）
**`Get-WinEvent -ComputerName -Credential` 會在主 PS process 留下 SSPI logon session 殘留**（Windows process token 層級，子進程繼承也會中），毒化後續 `dcdiag.exe` 內部 LDAP bind → 1326「使用者名稱或密碼不正確」。
現行解法（已實作）：
1. `Get-WinEvent` 包進 `Start-Job` 子進程隔離（見 `Invoke-RemoteWinEventInternal` helper），主 process token 永遠乾淨
2. `Invoke-DCFullCheck` 內 dcdiag 排在 EventErrors **之前**（保險，雖然 Start-Job 已隔離污染）
3. dcdiag 本身用 `cmd /c '...string... 2>&1'` 形式呼叫，避開 PS 5.1 native exe argument escaping bug
4. dcdiag parser 必須同時認 en `passed test` / `failed test` 與 zh-TW「通過測試」/「未通過測試」，且**先比 failed 再比 passed**（substring 衝突）

**禁止**：把 `Get-WinEvent` 改回直接呼叫主 process（會立刻讓 dcdiag 從第 2 台起一律 1326）。

> 此防線的完整 debug 歷程見 `CHANGELOG\2026-05-04.md` 17:00+ 條目。

## 已知技術 debt（不影響 daily 運作但日後可改）
- **同名不同 IP 的 DCXZ1（新忠廠 192.168.1.6 / 新樂廠 192.168.5.5）**：servers.csv 兩列 FQDN 相同，DNS 只會解析到其中一台。報告中以 IP 區分但 RSAT 查詢實質上重複打同一目標。日後 IT 釐清是否真有兩台同名 DC 後再修。
- **Start-Job 開銷**：每台 DC 的 EventErrors 跑在 PS 子進程內，每次 spawn ~1-2 sec，9 台共 +10-15 sec。日後若改 PS 7+ 可換 `Start-ThreadJob` 省掉。
