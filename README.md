# 出事了阿伯! AI通知工具

同時開很多個 Claude Code session 時，用一個小視窗看誰做完了、誰在等你，點一下就跳過去。

A tiny Windows notifier for Claude Code desktop sessions. Unofficial, not affiliated with Anthropic. The UI is in Traditional Chinese.

## 功能

- 深色介面，列出執行中的 session：狀態、名稱、側欄分類
- 終端機（CLI）session 排在最上面，桌面版 session 在下面，中間有分隔線
- 上方顯示選取 session 的待處理問題或最後回覆
- session 完成、需要你處理或額度用完時：提示音、系統氣泡、視窗上方橘色連結
- 還沒看過的 session 名稱以粗體顯示，直到你在視窗裡點過它
- 篩選列：可隱藏閒置／完成的 session，或依名稱、分類搜尋（只影響清單，不影響通知）
- 同名的 session 會加上資料夾名稱或 ID 前四碼以便區分
- 可從視窗直接新增終端機 session（見下方）
- 視窗保持在最上層並停在 Claude 右下角，手動拖動後固定

| 狀態 | 意思 |
|---|---|
| 🟡 需回覆 | 正在等你選擇或核准，或回覆結尾有問句、「請你…」「告訴我…」等交代 |
| 🔴 額度用完 | 最後回覆是額度用完的訊息 |
| 🔵 完成 | 做完了，你還沒看 |
| 執行中 | 正在工作 |
| 閒置 | 沒有偵測到待辦 |

| 操作 | 作用 |
|---|---|
| 單擊、`↑` `↓` | 選取並查看內容 |
| 雙擊、`Enter` | 跳到該 session |
| `→` | 展開該列選單（跳轉、標為已讀），`←` 或 `Esc` 關閉 |
| 列尾 `▾`、右鍵 | 開啟該列選單 |
| `Esc` | 回到 Claude |
| 拖曳標題列 | 移動視窗 |
| `全部已讀` | 把所有未讀標記清掉 |
| 托盤圖示右鍵 | 顯示視窗、全部標為已讀、新增終端機、結束 |
| `✕` | 關閉程式 |

### 新增終端機

按「＋ 新終端機」，輸入名稱與資料夾，會開一個獨立的 Windows Terminal 視窗並執行 `claude -n "名稱"`，視窗標題就是名稱，之後雙擊清單就能精準切回那個視窗。

- 需要 Windows Terminal（`wt.exe`），且 `claude` 在 PATH 中
- 名稱只能用文字、數字、空白與 `_ . ( ) -`
- 上次使用的資料夾會被記住

自己手動開的終端機 session 會嘗試切到終端機視窗，但可能不是對的那一個，此時視窗上方會提示確認。Windows Terminal 開多個分頁時，只能切到視窗，分頁要自己選。

多個 session 同時通知時，點系統氣泡會打開通知視窗讓你挑選。

> ⚠ 對話內容會顯示在置頂視窗和系統氣泡上，分享螢幕前請先關閉本工具。

## 需求

- Windows，Windows PowerShell 5.1（系統內建）
- Claude 桌面版，使用 Code 分頁
- 不需要安裝其他套件，也不需要系統管理員權限

## 安裝與啟動

1. 按本頁右上方綠色的 **Code** 按鈕，選 **Download ZIP**。
2. **解壓縮前**，在 ZIP 上按右鍵 → **內容** → 勾選下方的 **解除封鎖** → **確定**。
3. 按右鍵 → **解壓縮全部**。
4. 進入解壓縮後的資料夾，雙擊 `start.cmd`。

> 第 2 步不能省略。沒有解除封鎖時，Windows 會拒絕執行下載來的腳本，畫面上只會看到視窗一閃就消失。
> 如果已經解壓縮了，刪掉解壓出來的資料夾，回到第 2 步重做。

`start.cmd` 會開啟通知視窗，以及一個最小化的 PowerShell 主控台。主控台是腳本本身，請保持最小化；關掉它或關掉通知視窗都會結束程式。

同一時間只會開一個通知視窗，再次執行會把已開啟的視窗叫到前景。

> 本工具是未簽章的 PowerShell 腳本，會列舉視窗、把視窗拉到前景並啟動終端機，部分防毒軟體可能誤判（例如 Avast 的 IDP.Generic）。原始碼可直接檢視；被攔截時請自行確認內容後再放行，或向防毒廠商回報誤判。

## 移除

從托盤右鍵選「結束」後刪掉資料夾即可。本工具不寫入登錄檔，也不修改 Claude 的任何設定。想清掉記住的設定，刪除 `%LOCALAPPDATA%\something-happened-ai-notifier`。

## 會讀取與寫入的資料

- 讀取 `%USERPROFILE%\.claude\sessions` 與 `projects`（包含對話紀錄）
- 讀取 Claude 桌面版的設定檔與 session 紀錄（分類、session ID）
- 只在 `%LOCALAPPDATA%\something-happened-ai-notifier` 寫入 `seen.json`（已讀時間）與 `settings.json`（篩選、視窗大小、終端機資料夾）
- 「新增終端機」會啟動 `wt.exe` 與 `claude`
- 腳本不會把任何資料傳到網路

## 疑難排解

只印出清單文字，不開視窗：

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\notify.ps1 -Dump
```

- **已讀狀態或設定重開後消失**：`%LOCALAPPDATA%\something-happened-ai-notifier` 寫不進去（被防毒軟體攔截或權限不足），在防毒軟體中放行該資料夾。
- **畫面上方出現「讀不到…資料」**：Claude 更新後內部檔案格式可能改變，本工具需要跟著調整。
- **沒有系統氣泡**：檢查 Windows 的通知與「請勿打擾」設定。
- **啟動後沒反應**：可能已經有一個視窗在執行。否則執行 `powershell -NoProfile -ExecutionPolicy RemoteSigned -STA -File .\notify.ps1` 查看錯誤訊息。
- **出現亂碼或語法錯誤**：`notify.ps1` 必須是 UTF-8 with BOM 編碼。

## 限制

- 只在一台 Windows 上、Microsoft Store 版的 Claude 桌面版使用過
- 依賴 Claude 未公開的內部檔案格式與 `claude://` 連結，更新後可能失效
- 「待回覆／待處理」是依中文字詞判斷，可能誤判，其他語言大多抓不到
- 終端機跳轉依終端機程式而定，找不到視窗時會提示手動切換
- 只負責通知與跳轉，不能代替你回覆或核准

## 授權

[MIT](LICENSE)
