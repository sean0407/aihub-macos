# AI Hub — 原生 macOS 測試版 0.1
**狀態：開發中。** 這是原生 SwiftUI 原始碼和可驗證的本機核心，不是已公證的 Mac 安裝檔。Linux 雲端沒有 macOS SDK，尚未編譯 SwiftUI、未做實機外觀及原廠帳號驗收。不要宣稱已完成 PRD。

## 在 Mac 編譯
需要 macOS 13+、Xcode Command Line Tools、Python 3.10+。解壓後開啟 Terminal，進到資料夾，執行：
```sh
./build-mac.sh
open "dist/AI Hub.app"
```
腳本只寫專案的 dist，不安裝工具、不修改既有 Agent 設定。預設本機 ad-hoc 簽章，未做 Apple 公證。若缺 CLT/Python 先到官方管道安裝。

## 可以試用的功能
- 原生 SwiftUI 系統字型、sidebar、工具列、agent/規則/任務三頁。
- 三頁面可檢測 Agent 執行檔、啟用/停用、只讀 GitHub 快照、合成快照版本、測試任務去重、停止、交接。
- GitHub 連線須已完成原廠 `gh auth login --hostname github.com --web`；App 不讀密碼。使用者自行輸入已授權的 GitHub owner/repository。資料存於 ~/Library/Application Support/AIHub，僅為本機副本。只取指定 markdown，不執行來源 scripts。
- 先使用「載入合成資料」，啟用 Claude 和 Codex，建立合成任務、開始、停止、交接給 Codex。同步新的合成版本，原任務保留版本。合成任務並未呼叫模型，無額度費用。
- 連接真實規則庫只取快照，不自動覆寫任何專案或 Agent 原生設定。MCP/Skills 授權、Bitwarden、Concord 真實接入、原廠雲端/本機任務派工、配額/帳號讀取、原廠對話連結、跨裝置和回復尚待實機與安全驗收，不開假按鈕冒充完成。

## 測試
```sh
python3 -m unittest discover -s tests -v
```
核心使用合成資料，無外部服務、無秘密、無正式專案；在 Linux 測試通過。Mac ABI/SwiftUI 實際編譯、功能和畫面尚未驗證。真實訂閱運行須核准測試任務和確認原廠的帳號及計費模式，無默認付費 API。
