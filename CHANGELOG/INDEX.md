# ADmonitor 專案歷程紀錄

每日進度按日期獨立存檔（`YYYY-MM-DD.md`），方便依日期查閱與檢索。  
本檔案（`INDEX.md`）為**索引**與**跨日期靜態參考**（milestone 定義、已知技術 debt、真實 AD 異常、待 IT 操作）。

> 命名約定：`README.md` 是專案唯一名稱，僅放於專案根目錄；CHANGELOG 內的索引檔用 `INDEX.md`。

## 寫入規則

- **寫入前先確認今天的正確日期**：以系統當下日期為準（PowerShell `Get-Date -Format 'yyyy-MM-dd'`、bash `date +%F`，或 Claude Code session 提供的 `currentDate`），**不要**從對話脈絡或記憶推測。錯誤日期的檔案會永遠誤導後續查閱。
- 每完成一件值得記錄的事，在**當日對應檔**內加一行：`[HH:mm] <短描述>`
- **跨日期變化**（milestone 修正、debt 解除、發現新異常）寫到當日檔，**並在本 INDEX 對應段落同步狀態**
- 新一天的工作就建一個新檔 `CHANGELOG/YYYY-MM-DD.md`，無需修改舊檔

## 日期索引（新→舊）

| 日期 | 摘要 | 檔案 |
|---|---|---|
| 2026-05-05 | 文件結構重組：建立 CHANGELOG 資料夾、集中歷程紀錄、確立日期 hygiene 規則 | [2026-05-05.md](2026-05-05.md) |
| 2026-05-04 | M8/M9 完成 + 實機驗證 + 多輪 debug 收尾；端到端跑通並寄信 | [2026-05-04.md](2026-05-04.md) |
| 2026-04-30 | M1~M7 初版骨架（資料夾結構、3 模組、主流程、HTML 渲染、寄信） | [2026-04-30.md](2026-04-30.md) |

## Milestone 定義

| Milestone | 內容 | 完成判定 |
|---|---|---|
| **M1** | 骨架建立：建資料夾、寫 `Config/servers.csv`、`Config/settings.example.json`、`CLAUDE.md`、`docs/PLAN.md`（從 user-profile 計畫檔同步）、`CHANGELOG/` | 結構齊全；新機器拷貝整包即可接續 |
| **M2** | `Modules\ADHealthCheck.psm1` 函式骨架（每函式回 stub object）+ 私用 helper（DCOM CIM session 建立、PSCredential 包裝） | 模組可 import，呼叫 stub 不報錯 |
| **M3** | 連通性與基本檢查實作：Ping / Ports / DNS / LDAP / LDAPS / 時間偏移 | 對單台 DC 執行回正確結果 |
| **M4** | WMI/事件 log 檢查：服務、磁碟、SYSVOL/NETLOGON、3 個 log + Security watchlist | 同上 |
| **M5** | RSAT 檢查：`Get-ADReplicationFailure`、`Get-ADReplicationPartnerMetadata`、`Invoke-DCDiag` | 同上 |
| **M6** | `Modules\ReportBuilder.psm1` HTML 渲染 + `Modules\MailSender.psm1` 寄信（含 TLS 1.2 強制） | 跑一次主程式產出 HTML、收到測試信 |
| **M7** | `Invoke-ADHealthCheck.ps1` 主流程整合 + transcript log + 保留期清理 | 全流程 end-to-end OK |
| **M8** | `Setup.ps1` + `Install-Schedule.ps1` + `Uninstall-Schedule.ps1` + `Test-Configuration.ps1` | Win11 上跑 Setup → 排程出現於工作排程器 → 手動觸發 → 收信 |
| **M9** | `README.md` 撰寫 + 自我檢查跑 Read-Only grep + 9 台 DC 全掃驗收 | 報告產出無錯、grep 命中 0 |

**全部 9 個 milestone 已於 2026-05-04 完成。**

**專案產出**：5 入口腳本（Invoke / Setup / Install-Schedule / Uninstall-Schedule / Test-Configuration）+ 3 模組（AD = 20 export + 1 internal helper / Report = 3 / Mail = 1）+ 3 設定檔 + 4 文件（CLAUDE / README / PLAN / 本資料夾）

## 已知技術 debt（不阻擋驗收）

1. ~~**DCDiag 對全部 9 台回 1326**~~ → **2026-05-04 17:30 已修**（見 [2026-05-04.md](2026-05-04.md) 17:00+ 條目）。根因為 `Get-WinEvent -Credential` 在主 PS process 留 SSPI logon session 殘留毒化後續 dcdiag。修法：`Get-WinEvent` 包 `Start-Job` 隔離 + dcdiag 排在 EventErrors 之前。

2. ~~**同名不同 IP 的 DCXZ1（新忠廠 / 新樂廠）**~~ → **2026-05-04 18:00 已修**（servers.csv 新樂廠那台改名 DCLE — 它在 domain 內本來就叫這個）

3. ~~**ADWS 預設 PSDrive warning**~~ → **2026-05-04 17:00 已修**（`Import-AdModuleInternal` 內設 `$env:ADPS_LoadDefaultDrive='0'`）

4. **Start-Job 開銷**：每台 DC 的 EventErrors 跑在 PS 子進程內，每次 spawn 約 +1-2 sec，9 台總計 +10-15 sec。若日後改 PS 7+ 可換 `Start-ThreadJob`（同進程不同 thread）省這個開銷。

## 真實 AD 異常（程式正確偵測到，IT 該處理）

從 2026-05-04 18:35 最終完整跑（3 OK / 5 WARN / 1 CRIT）：

- **DCKS5（高雄, 192.168.70.6）Ping 全失** → CRIT；從監控主機網段不可達。IT 處理路由 / 防火牆，或 servers.csv 暫設 `Enabled=false`
- **複製延遲對 partner DCLE**：DCTP / DCTY / DCTJ2 / DCTJ4 對 DCLE 的 `LastReplicationSuccess` 偶發 100min+ → ReplicationLag WARN。建議先查 DCLE（192.168.5.5）是否複製異常
- **多數 RODC LDAPS bind 失敗（636）**：DCTY / DCTJ2 / DCTJ4 RODC「LDAP 伺服器無法使用」— RODC 預設沒裝 LDAPS 憑證。設計上 WARN 不擋整體；如要消除，IT 可發 LDAPS 憑證給每台 RODC
- **歷史紀錄**：4/30 也曾偵測到 4625 登入失敗 73 筆、4776 NTLM 失敗 3343 筆（獨立資安事件，非工具問題）

## 待 IT 操作

1. ~~dev 機（Win11）跑 `.\Test-Configuration.ps1` 全掃驗收~~ → **2026-05-04 18:35 已完成**（含寄信端到端 OK）
2. 建立 Win Server 2022 VM、拷貝整包過去、跑 `.\Setup.ps1`（需 admin） → 排程進入 daily 08:00 自動執行
3. 第一個自動執行日早上確認 `wenjen@hanlin.com.tw` 收到 HTML 報告（dev 機 18:35 該封信可作為樣式預覽）
4. 「真實 AD 異常」清單交 IT 排查（特別是高雄 DCKS5 不可達 + DCLE 複製延遲）
