# 選單列外殼 ↔ 引擎 控制協定（v1）

外殼（Swift，`app/`）把引擎（`instant_transmission.py`，打包後是 `Contents/Resources/engine/engine`）當子程序啟動，
用 **stdin 送指令、stdout 收事件**。stderr 一律由外殼導到 `~/Library/Logs/瞬間移動/engine.log`（MediaPipe 很吵，不能讓沒人讀的 pipe 塞滿）。

## 啟動參數

```
engine --control --data-dir <DIR> [--camera-name <名稱片段>] [--fx manga|goku|classic] [--preview] [測試用參數…]
```

- `--control`：開啟控制模式。**只有**控制模式才：讀 stdin 指令、輸出 `@` 事件、stdin EOF＝結束、預設不開預覽視窗。
  沒有 `--control` 時行為與 CLI 版完全相同（`./run.sh`、`tests/*` 不受影響）。
- `--data-dir`：`background.png` 的讀寫位置。外殼固定傳 `~/Library/Application Support/瞬間移動/`。沒給時沿用 CLI 版預設（程式所在資料夾）。
- `--preview`：控制模式下一開始就顯示預覽視窗。
- 測試用參數（`--video-file`、`--crop`、`--bg`、`--no-virtual` 等）原樣沿用。

## 指令（stdin，一行一個，UTF-8）

| 指令 | 作用 |
|---|---|
| `toggle` | 等於按 `v`：在場 → 消失，消失 → 回來（動畫中忽略） |
| `rebg` | 倒數 5 秒後拍背景、存到 `<data-dir>/background.png`。倒數期間虛擬鏡頭照常輸出即時畫面 |
| `preview on` / `preview off` | 開／關預覽視窗（關閉要真的讓視窗消失） |
| `fx manga` / `fx goku` / `fx classic` | 即時切換特效，不用重啟 |
| `quit` | 收乾淨（虛擬鏡頭子程序、鏡頭）後結束，exit 0 |

不認得的指令 → 回 `error` 事件（code `bad_command`），不結束。

## 事件（stdout）

一行一個，格式固定為 `@ ` 加單行 JSON（事件名稱放在 `"event"` 欄位，例 `@ {"event": "state", "state": "gone"}`；非 ASCII 字元以 `\uXXXX` 跳脫），每行立刻 flush。其他 stdout 行外殼一律忽略。

| 事件 | 欄位 | 何時 |
|---|---|---|
| `ready` | `camera`（鏡頭名稱）、`pid`、`has_bg`（bool）、`fx` | 虛擬鏡頭開始輸出後 |
| `state` | `state`：`live`／`charging`／`vanishing`／`gone`／`returning` | 狀態改變時（不重複送同一狀態） |
| `need_bg` | — | 資料夾沒有背景圖時（啟動時送一次）；此時 `toggle` 回 `error` code `no_bg`，不會消失 |
| `countdown` | `n`：5,4,3,2,1 | `rebg` 倒數 |
| `bg_saved` | `path` | 背景存好 |
| `fx` | `fx` | 特效切換完成 |
| `preview` | `on`（bool） | 預覽開關完成 |
| `error` | `code`、`msg`（繁中、給人看） | 見下表 |
| `bye` | — | 結束前最後一行 |

`error.code`：

| code | 意義 | 引擎接著 |
|---|---|---|
| `no_camera` | 找不到任何有畫面的鏡頭（含沒有相機權限） | 送 `bye`，exit 2 |
| `no_frames` | 執行中鏡頭超過 5 秒沒畫面 | 繼續等，恢復後回到 `state` |
| `vcam_busy` | 已有另一個仍在執行的引擎佔用虛擬鏡頭（例如 `./run.sh`）——**不得**殺掉它 | 送 `bye`，exit 3 |
| `vcam_failed` | OBS Virtual Camera 開不起來；或 `ready` 之後虛擬鏡頭子程序意外結束（約 0.5 秒內偵測） | 送 `bye`，exit 3 |
| `no_bg` | 還沒拍背景就 `toggle` | 繼續 |
| `bad_command` | 不認得的指令 | 繼續 |
| `bg_save_failed` | 背景圖寫不進 data-dir | 繼續（沿用舊背景） |
| `internal` | 引擎內部未預期錯誤 | 送 `bye`，exit 1 |

## 結束

- 外殼結束時：送 `quit` → 等 4 秒 → `SIGTERM` → 再等 2 秒 → `SIGKILL`。
- 外殼當掉：引擎讀到 stdin EOF 自行結束（只在 `--control` 模式）。
- 結束後不得殘留任何引擎或虛擬鏡頭子程序。
