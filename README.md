# AI Hub — 原生 macOS 開發預覽 0.2
**狀態：開發預覽，尚未完成正式派工。** 這是原生 SwiftUI 小工具，讓你依序完成連線、設定共用規則庫及體驗模擬任務。不會存放原廠模型 API 金鑰、擅自切換付費 API 或覆寫專案規則。

## 安裝與測試
需要 macOS 13+、Xcode Command Line Tools、Python 3.10+。在 Mac 從本 repo 原始碼編譯：
```sh
./build-mac.sh
open "dist/AI Hub.app"
```
腳本只寫專案的 dist，不安裝系統元件、不修改既有 Agent 設定；使用本機 ad-hoc 簽章，未做 Apple 公證，不應停用 Gatekeeper。已在 macOS CI 編譯不等於已通過使用者 Mac 的操作驗收。

## 從第一步開始
1. **開始使用 · GitHub**：若已用終端機的 `gh` 登入，App 會用官方 API 確認帳號並顯示；按「重新確認登入」可刷新。不必將密碼貼到 App。未登入則按「登入 GitHub」，由 Terminal 啟動官方瀏覽器授權；回到 App 會重新偵測。未找到 gh 時可點安裝或下載。
2. **選擇 Agent**：手動啟用 Claude Code 或 Codex。檢測執行檔不代表已驗證訂閱。Grok、Muse 暫未開放。
3. **規範與工具**：登入後從清單選擇自己的規則 repo，或輸入完整 owner/repository，按「同步這份規則」。只從其預設分支固定 commit 取唯讀快照，列出 AGENTS.md 和 SKILL.md；不執行或覆寫任何專案。完整跨 Agent 原生配置及 MCP/Skills 權限尚未實作。
4. **Bitwarden（選填）**：開啟 Secrets Manager，建立最小權限機器帳號；使用官方 CLI bws。透過本機 SecureField 確認機器存取權杖，使用 project list 驗證，輸出丟棄。驗證成功只將機器憑證存入 macOS Keychain，不存 Vault 內秘密、不寫 GitHub 或提示。尚未完成把秘密注入工具；未在真實帳號測試。
5. **Concord（選填）**：可透過官方 npm 套件安裝（須用戶按確認），或開啟繁中官方指南。選擇專案後明確確認配置，會啟動 `concord setup --no-global --no-adapters`，可能修改所選專案與現有使用者層級的 Concord/Codex 設定；不自動執行。已有全域設定的使用者須留意切換會改全域設定。「檢查連線」啟動官方 doctor。尚未完成 App 內原生交接與實際互通驗收。
6. **任務**：按「準備示範資料」（不再覆蓋已同步的正式規則快照），選已啟用的工具、輸入任務名稱、建立模擬任務。開始、完成、停止、停止後交接可試用，不啟動原廠模型、不耗額度、不碰業務資料。實際本機與原廠雲端原生對話啟動、計費模式確認、憑證注入、版本回復與自動同步等仍待整合驗收。

## 本機測試
```sh
python3 -m unittest discover -s tests -v
```
合成測試涵蓋登入狀態、不輸出憑證、快照完整性及保留、任務去重、規則版本固定、交接狀態；真正的 GitHub OAuth、Bitwarden、Concord 與實際 App 視覺須在 Mac 測試。
