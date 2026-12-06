<p align="center"><img src="assets/logo/mark-512.png" alt="瞬間移動 logo" width="160"></p>

<p align="center"><a href="README.md">English</a> · <b>繁體中文</b></p>

# 瞬間移動虛擬鏡頭（Instant Transmission Cam）

食指＋中指併攏放在眉心，停 0.8 秒 → 你在 Google Meet 裡「咻」地消失，只剩空房間。
再做一次 → 瞬間移動回來。靈感來自 [Nicovic17/vanish_webcam](https://github.com/Nicovic17/vanish_webcam) 的 Goku 模式。

## Mac app（推薦）：「瞬間移動.app」
1. 安裝／更新：`scripts/build_app.sh`（建置引擎＋外殼、簽章、裝到 `/Applications/瞬間移動.app`；只改外殼時加 `--skip-engine`）
2. 第一次打開會跳出 3 步教學：允許相機 → 倒數 5 秒離開畫面拍背景 → 對著預覽做手勢、當場看到自己消失（可按「跳過教學」）
   之後開會前從 Spotlight／Launchpad 打開「瞬間移動」→ 畫面中央提示「輸出中＋鏡頭名」
3. 進 Google Meet，鏡頭選「OBS Virtual Camera」→ 兩指放眉心消失、再一次回來
- `⌃⌥⌘T` 消失／出現；`⌃⌥⌘M` 在游標處叫出選單（選單列太擠、圖示被擠掉時用）
- 選單：開始／停止、消失／出現、重拍背景（倒數 5 秒）、鏡頭、特效、顯示預覽（原生視窗，下方顯示狀態與集氣）、登入時啟動（登入只待命、不開鏡頭）、結束
- 選單列圖示 4 態：待命（空心人像）、輸出中（實心＋刺線）、已消失（白縫＋速度線）、錯誤（星芒）
- Logo 與圖示來源：`assets/logo/`（說明見該目錄 README；`assets/logo/export.sh` 重新產生）
- 背景圖：`~/Library/Application Support/瞬間移動/background.png`；記錄檔：`~/Library/Logs/瞬間移動/engine.log`
- 架構：Swift 選單列外殼（`app/`）用 stdin／stdout 控制 PyInstaller 打包的引擎（`packaging/`），協定見 `docs/PROTOCOL.md`
- 測試（會操作畫面、虛擬鏡頭，**別在使用電腦時跑**）：`tests/e2e_app.sh <reel>`、`tests/e2e_menu.sh <reel>`、`tests/e2e_onboarding.sh <reel>`、`app/tests/lifecycle_test.sh`、`tests/test_control.sh <reel>`
- 介面截圖（只截 app 自己的視窗）：`tests/shots_ui.sh <reel> <輸出目錄> both`；不碰畫面的預覽通道檢查：`app/tests/preview_reader_check.sh <reel>`

## 終端機版：每次開會
1. **先**跑 `./run.sh --new-bg` → 倒數 5 秒內離開畫面，拍空房間背景（之後 `./run.sh` 會沿用）
2. **再**進 Google Meet → 鏡頭選「OBS Virtual Camera」（2026-11-16 實測 Chrome 預設就選它），關掉 Meet 的背景／取景特效
   - 順序很重要：先進 Meet 才開程式，Meet 可能只顯示頭像；這時退出重進會議
3. 兩指放眉心 → 消失；再一次 → 回來

## 按鍵與觸發
- 預覽視窗：`v` 手動切換（保險）· `b` 重拍背景 · `d` 偵錯資訊 · `q` 離開
- 外部觸發：`kill -USR1 <pid>`（pid 啟動時會印出），可綁到快捷鍵

## 鏡頭
- 依「名稱」開鏡頭，不用 OpenCV 編號：裝了 OBS 之後編號會亂，曾經開到 OBS 自己（自己拍自己）。
- 自動依序試 MacBook 內建 → iPhone → 其他，挑第一台**真的有出畫面**的。
  MacBook 螢幕蓋著（接外接螢幕）時內建鏡頭沒畫面，會自動改用 iPhone 接續互通相機。
- 指定：`--camera-name iPhone`；清單：`--list-cameras`

## 調整
- `--fx manga`（預設）：墨線描邊＋氣的刺線 → 集中線 → 速度線收縮 → 白縫＋「シュン！」（`fx_manga.py`）
- `--fx goku`：金色光暈 → 殘影色散 → 光柱＋衝擊波＋火花（`fx.py`，`--glow gold|blue`）
- `--fx classic`：第一版（速度線＋光柱）
- 特效位置在動畫開始時鎖定在人物身上，不會跟著遮罩跑掉
- 預覽特效：錄一段自己做手勢的影片，再用同角度拍一張沒人的背景照，跑 `./run.sh --video-file 影片 --bg 背景照 --no-virtual`（沒給 `--bg` 會沿用或覆寫鏡頭用的 `background.png`）
- `--hold 1.0`：手勢要撐更久才觸發（預設 0.8 秒；誤觸就調高）
- `--radius 1.2`：指尖離眉心可以更遠
- `--stats`：每 3 秒印輸出 FPS（正常約 30）

## 注意
- 背景是靜態照片：電腦／鏡頭不能移動，光線變了要按 `b` 重拍（消失瞬間會自動做曝光校正）。
- Meet 自己的預覽是鏡像的，別人看到的是正的。
- OBS 本身不用開；`./run.sh` 會關掉它以免搶虛擬鏡頭。
- 首次設定（已完成）：系統設定 → 一般 → 登入項目與延伸功能 → 相機延伸功能 → OBS Virtual Camera 打開。
- 重建環境：`uv venv -p 3.12 .venv && uv pip install -p .venv/bin/python -r requirements.txt`

## 測試
- `.venv/bin/python tests/test_reel.py <原片.mp4>`：手勢偵測應剛好觸發 2 次
- `./tests/e2e_vcam.sh`：主程式 → OBS Virtual Camera → 讀回，觸發消失後必須讀到綠色測試背景
- `./tests/e2e_gesture.sh <原片.mp4>`：原片當鏡頭，由**真的手勢偵測**觸發消失，讀回必須是背景圖
- 測試用參數：`--video-file 影片 --crop x,y,w,h --bg 背景圖`（影片會循環播放）

## 已知坑（都已處理）
- 上次沒收乾淨的虛擬鏡頭子程序會跟新的搶 OBS Virtual Camera → Meet 沒畫面。啟動時會自動清掉（🧹）。

## 授權與貢獻
- 授權：[MIT](LICENSE)
- 歡迎發 PR：設定、測試與 PR 檢查清單見 [CONTRIBUTING.md](CONTRIBUTING.md)（英文，issue／PR 用中文寫也可以）
