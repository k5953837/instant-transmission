# 瞬間移動 logo

**概念**：漫畫分格。一個人被「白縫」切開、左半還在、右半只剩線稿（正在消失），周圍是集中線，右下角是「シュン！」。
全部取自消失特效本身（`fx_manga.py`）：墨線、集中線、白縫、白字黑邊的擬聲字，圖示就是那一格的定格。

**顏色**：只有墨黑 `#000000` 與紙白 `#FFFFFF`（與 `fx_manga.py` 的 `INK`／`PAPER` 同值），沒有輔色。
特效本身就是純黑白，加一個品牌色反而會讓圖示和效果長得不像；黑白在淺色、深色 Dock 上也都有對比。

**字型**：「シュン！」取自 Hiragino Sans W9 的字形輪廓、已轉成 path（SVG 不依賴字型），白字＋粗黑邊，微傾 8 度，與特效一致。

## 檔案
| 檔案 | 用途 |
| --- | --- |
| `mark.svg` | 完整版母版（app 圖示 ≥128 px、README、HUD）。1024 畫布，圓角方塊本體 824 px、四周各留 100 px 透明邊（macOS 圖示格線） |
| `mark-simple.svg` | 簡化版（≤64 px）：粗黑框、10 條粗集中線、人像放大且實心、白縫加寬、拿掉 SFX。16／32 px 靠它才看得清 |
| `mark-512.png`、`mark-1024.png` | 完整版匯出，README 引用 |
| `menubar/*.svg｜*.pdf｜*.png｜@2x.png` | 選單列 template 字形（見下） |
| `preview/` | 預覽圖（`.gitignore` 排除、不入版控，跑 `export.sh` 產生）：`sheet-app-icon.png`（16～512 共 6 個尺寸、淺／深底）、`icon-<px>.png`、`menubar-glyphs.png` |
| `build_logo.py` | 產生 SVG（把集中線的隨機抖動固定住）。改了它要重跑：`.venv/bin/python assets/logo/build_logo.py` |
| `render.swift` | 唯一的渲染工具：子命令 `png`／`pdf`／`sheet`／`appicon`／`icns`（`build_shell.sh` 用 `icns`，`export.sh` 用其餘），只做渲染、不開 GUI |
| `export.sh` | 呼叫 `render.swift` 匯出 README 用 PNG、選單列 PDF／PNG、預覽圖 |

## App 圖示怎麼產生
`app/build_shell.sh` → `assets/logo/render.swift icns` 在**建置時**直接讀 `mark.svg`／`mark-simple.svg`，用 `NSImage`（CoreSVG）渲染成各尺寸再交給 `iconutil`。
沒有另外用 CoreGraphics 重畫一份，所以不會有「SVG 與程式碼兩份幾何」不同步的問題。
`build/AppIcon.icns` 只有在不存在、或 `render.swift`／兩個 SVG 比它新時才重做。
CoreSVG 只吃得下基本語法（polygon／path／circle／rect／clipPath），母版刻意不用 CSS、filter、paint-order。

## 選單列字形（template）
18×18 pt、只有黑色＋透明，靠形狀區分狀態（不靠顏色）：

| 檔名 | 狀態 | 形狀 |
| --- | --- | --- |
| `standby` | 待機 | 人像線稿（空心） |
| `live` | 輸出中 | 人像實心＋兩側各兩根往外的刺線 |
| `gone` | 已消失 | 沒有人，只剩白縫＋兩側往內收的速度線 |
| `error` | 錯誤 | 氣的刺線爆框（星芒）＋鏤空驚嘆號 |

外殼載入方式（`app/Sources` 不在這個任務內，之後接線時照這樣做）：
1. 把 `menubar/*.pdf` 放進 app bundle 的 `Contents/Resources/`（`build_shell.sh` 加一行 `cp`）。
2. 用 `Bundle.main.url(forResource: "standby", withExtension: "pdf")` → `NSImage(contentsOf:)`。PDF 向量，`size` 已是 18×18 pt。
3. 設 `image.isTemplate = true`，再指給 `statusItem.button?.image`，系統會依淺／深色選單列自動上色。
4. 備案：同資料夾有 `*.png`（18 px）與 `*@2x.png`（36 px）；若用 PNG 一樣要 `isTemplate = true`，並把 `@2x` 版的 `size` 設成 18×18 pt。
