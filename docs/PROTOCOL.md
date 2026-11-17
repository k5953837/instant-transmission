# 選單列外殼 ↔ 引擎 控制協定（v1）

外殼（Swift，`app/`）把引擎（`instant_transmission.py`，打包後是 `Contents/Resources/engine/engine`）當子程序啟動，
用 **stdin 送指令、stdout 收事件**。stderr 一律由外殼導到 `~/Library/Logs/瞬間移動/engine.log`（MediaPipe 很吵，不能讓沒人讀的 pipe 塞滿）。

## 啟動參數

```
engine --control --data-dir <DIR> [--camera-name <名稱片段>] [--fx manga|goku|classic] [--preview] [測試用參數…]
```

- `--control`：開啟控制模式。**只有**控制模式才：讀 stdin 指令、輸出 `@` 事件、stdin EOF＝結束、**不開任何視窗**（預覽畫面改走「預覽共享檔」，由外殼自己畫，見下）。
  沒有 `--control` 時行為與 CLI 版完全相同（`./run.sh`、`tests/*` 不受影響）。
- `--data-dir`：`background.png` 的讀寫位置。外殼固定傳 `~/Library/Application Support/瞬間移動/`。沒給時沿用 CLI 版預設（程式所在資料夾）。
- `--preview`：控制模式下一開始就開預覽畫面：`ready` 之後引擎自己處理一次 `preview on`（送出含 `path` 的 `preview` 事件）。
- 測試用參數（`--video-file`、`--crop`、`--bg`、`--no-virtual` 等）原樣沿用。

## 指令（stdin，一行一個，UTF-8）

| 指令 | 作用 |
|---|---|
| `toggle` | 等於按 `v`：在場 → 消失，消失 → 回來（動畫中忽略） |
| `rebg` | 倒數 5 秒後拍背景、存到 `<data-dir>/background.png`。倒數期間虛擬鏡頭照常輸出即時畫面 |
| `preview on` / `preview off` | 開／關預覽畫面：開＝引擎開始把縮小的輸出畫面寫進預覽共享檔；關＝停止寫入並刪檔。**引擎不會開任何視窗**。重複 `preview on`（已開著）只會再回一次含同一個 `path` 的事件 |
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
| `preview` | `on`（bool）；`on=true` 時另有 `path`（共享檔絕對路徑）、`w`、`h`（像素）、`format`（固定 `"BGRA"`） | 預覽開關完成。`on=true`：檔案已建好、檔頭已寫好，但 `seq` 可能還是 0（還沒有第一幀，見下）；`on=false`：引擎已停止寫入且檔案已刪除 |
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
| `preview_failed` | 預覽共享檔建不起來（`preview on` 時），或寫入中途出錯 | 緊接著送 `preview` `on=false`，繼續（虛擬鏡頭輸出不受影響） |
| `internal` | 引擎內部未預期錯誤 | 送 `bye`，exit 1 |

## 預覽共享檔

外殼的原生預覽視窗要的畫面，由引擎寫進一個**記憶體映射檔**，外殼用 `mmap`（唯讀、`MAP_SHARED`）讀。沒有 socket、沒有鎖。

- **路徑**：`<data-dir>/preview.bin`（事件 `preview.path` 為準，一律用事件給的路徑）。
- **內容**：虛擬鏡頭**輸出**的那一幀（含消失特效）縮小後的樣子，寬 640（輸出寬小於 640 時用輸出寬）、高依輸出比例（1280x720 → 640x360）。**乾淨畫面，不含任何文字或進度條**——倒數、集氣進度由外殼依檔頭的狀態碼自己疊。
- **更新率**：上限 15 fps（輸出畫面來得更快也只寫 15 幀／秒）；鏡頭沒畫面、或剛 `preview on` 時 `seq` 可能暫時停在 0。
- **生命週期**：
  - 每次 `preview on`（從關到開）引擎先 `unlink` 舊檔、再**建一個新檔**（新 inode），絕不在原檔上截斷。**外殼每收到 `on=true` 都要重新 `open`＋`mmap`**，不要沿用舊映射。
  - `preview off`：引擎先停止寫入、刪檔，**之後**才送 `on=false`。外殼若還握著舊映射，它只會停在最後一幀（`seq` 不再增加），不會出錯。
  - 引擎正常結束（`quit`／EOF／SIGTERM）時，若預覽開著會先刪檔再送 `bye`。引擎被 `kill -9` 時檔案會殘留；外殼啟動時可忽略、下次 `preview on` 引擎會先 `unlink` 再建。
- **建立失敗**：回 `error` `preview_failed` + `preview` `on=false`；之後外殼再送 `preview on` 可重試。

### 二進位排版（全部 little-endian；偏移單位 byte）

檔案大小 = `64 + 2 × slot_size`。

**檔頭（offset 0，固定 64 bytes）**

| offset | 型別 | 欄位 | 值 |
|---|---|---|---|
| 0 | 4 bytes | `magic` | ASCII `ITPV`（`49 54 50 56`） |
| 4 | u32 | `version` | `1` |
| 8 | u32 | `width` | 與事件 `w` 相同 |
| 12 | u32 | `height` | 與事件 `h` 相同 |
| 16 | u32 | `stride` | 每列 byte 數，固定 `width × 4`（無額外補位） |
| 20 | u32 | `format` | `1` = BGRA8888（記憶體順序 B,G,R,A；A 恆為 255） |
| 24 | u32 | `slot_size` | `32 + stride × height` |
| 28 | u32 | `header_size` | `64`（槽 0 的起點） |
| 32 | u64 | `seq` | 已發佈的幀數；`0`＝還沒有任何一幀。**8 bytes 對齊**，寫入端一次寫入 |
| 40 | u32 | `writer_pid` | 引擎 pid |
| 44 | 20 bytes | 保留 | 0 |

**槽 k（k = 0、1）起點 = `header_size + k × slot_size`**

| 槽內 offset | 型別 | 欄位 | 說明 |
|---|---|---|---|
| 0 | u32 | `state` | 狀態碼：`0` live、`1` charging、`2` vanishing、`3` gone、`4` returning、`5` countdown（重拍背景倒數與擷取期間；前五個與 `state` 事件同義，`5` 只存在於這裡） |
| 4 | f32 | `progress` | 集氣進度 0..1（手勢撐住的比例；動畫期間為 0） |
| 8 | u32 | `countdown` | `state=5` 時為倒數 5,4,3,2,1，擷取背景那一段為 0；其他狀態恆為 0 |
| 12 | u32 | 保留 | 0 |
| 16 | u64 | `ts_ms` | 寫入時的 Unix 時間（毫秒） |
| 24 | 8 bytes | 保留 | 0 |
| 32 | `stride × height` bytes | 像素 | 由上而下、每列由左而右，BGRA |

像素起點 = 檔案 offset `64 + k × slot_size + 32`（只保證 4 bytes 對齊：`slot_size` 不一定是 16 的倍數，所以槽 1 的像素位址不保證 16 bytes 對齊；`CGDataProvider` 沒有這個要求）。

### seq 協定（雙槽，與虛擬鏡頭的共享記憶體同一套）

- 第 `s` 幀（`s ≥ 1`）放在**槽 `s & 1`**；`seq` 永遠等於「最新已完整寫好的那一幀的編號」。
- 寫入端：把第 `s+1` 幀（中繼資料＋像素）寫進**不是最新**的那一槽（`(s+1) & 1`），**全部寫完才**把 `seq` 設成 `s+1`。所以 `seq` 指到的槽在被發佈的當下一定是完整的，寫入端也永遠不會去動它，直到下一幀發佈後再下一幀開始寫。
- 讀取端（一幀）：
  1. `s1 = seq`；`s1 == 0` → 還沒有幀，稍後再試。
  2. 複製槽 `s1 & 1` 的 `state/progress/countdown/ts` 與像素（想零拷貝的話，直接拿映射上的像素位址建 `CGImage`，但畫完之前仍要做第 3 步）。
  3. `s2 = seq`；**`s2 == s1` 才有效**。`s2 != s1` 表示寫入端可能已經繞回來蓋掉這一槽 → **撕裂，丟掉這份重讀**（連續失敗多次就放棄這一輪，下個計時器再來）。
  - 檢查用「嚴格相等」而不是「差 ≤ 1」：寫入端在發佈第 `s+1` 幀後就可能開始寫第 `s+2` 幀（正是槽 `s & 1`）。
  - 以 `seq` 增加與否判斷有沒有新畫面；`seq` 好幾秒沒變（`preview off` 後、或鏡頭沒畫面）就沿用上一張。
- 記憶體順序（Swift 讀取端的具體做法）：
  1. 用 `UnsafeRawPointer.load(fromByteOffset: 32, as: UInt64.self)` 讀 `seq`（偏移 32、8 bytes 對齊，一般載入即可；讀的是映射上的記憶體，每次呼叫都會重讀）。`seq == 0` → 還沒有幀，結束這一輪。
  2. 複製槽 `seq & 1` 的中繼資料與像素到自己的緩衝（像素用 `memcpy`）。
  3. 呼叫 `atomicMemoryFence(ordering: .acquiring)`（`import Synchronization`，macOS 15+、macOS 26 的純 `swiftc` 直接可用，不需 swift-atomics 也不需 C shim；備案是 C 輔助函式裡的 `atomic_thread_fence(memory_order_acquire)`）。它的作用是讓第 2 步的讀取不會被排到第 4 步的重讀之後。
  4. 重讀 `seq`：與第 1 步相等 → 接受這一幀；不相等 → 丟掉（或重試，見上面的讀取端流程）。
  - Python 寫入端是 best-effort：它在像素寫完之後才對 `seq` 做一次對齊的 8 bytes 寫入，但 Python 下不了 release barrier，所以**不靠順序保證正確性**，靠的是上述的 `seq` 前後再驗證。極少數情況下仍可能讀到壞的一幀（例如寫入端的 `seq` 被看見得比像素早），那只是畫面上偶發的瑕疵，下一幀就會蓋掉，外殼不必特別處理。

外殼的讀取端實作在 `app/Sources/PreviewWindow.swift`（`PreviewReader`：開檔驗檔頭、mmap、上面四步；`PreviewFeed`：15 fps 計時器、`.common` 模式）；
`app/tests/preview_reader_check.sh <reel.mp4>` 用真引擎驗證它（seq 遞增、畫面非純色、`preview off` 刪檔後不當）。

### 建 CGImage

`CGBitmapInfo = byteOrder32Little + noneSkipFirst`（`CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue`）、`bitsPerComponent 8`、`bitsPerPixel 32`、`bytesPerRow = stride`、色彩空間 sRGB。Alpha 恆為 255，所以 premultiplied 與否沒差別。

## 結束

- 外殼結束時：送 `quit` → 等 4 秒 → `SIGTERM` → 再等 2 秒 → `SIGKILL`。
- 外殼當掉：引擎讀到 stdin EOF 自行結束（只在 `--control` 模式）。
- 結束後不得殘留任何引擎或虛擬鏡頭子程序。
