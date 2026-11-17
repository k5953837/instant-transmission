#!/bin/zsh
# 已安裝 App 的端到端測試：/Applications/瞬間移動.app 用 LaunchServices（open）真的啟動，
# 內建引擎用影片檔當鏡頭（不需要相機權限），經 OBS Virtual Camera 讀回畫面。
# 用法：tests/e2e_app.sh <reel.mp4>      （先跑 scripts/build_app.sh；測試期間不要用 OBS Virtual Camera）
# 環境變數：E2E_PLATE_BGR="b g r"  背景板顏色（預設綠色 "40 170 40"）；故意設成非綠色可看 b／c 變紅。
# 案例：a 啟動／選單列圖示／實際輸出  b 真手勢消失  c 真熱鍵切換（螢幕鎖定時 SKIP）  d 選單「結束」  e 外殼被 kill -9
#       g 啟動提示（HUD）＋真熱鍵 ⌃⌥⌘M 在游標處叫出選單（螢幕鎖定時 SKIP；在 f 之前跑，讓 f 的記錄檔檢查涵蓋它）  f 記錄檔乾淨
# 不碰真的資料夾（IT_DATA_DIR）與登入項目；結束時收掉自己開的 App 與引擎、刪暫存。
cd "${0:A:h}/.."
source tests/lib.sh
zmodload zsh/datetime   # $EPOCHREALTIME（量測各項花的時間）

REEL=${1:?用法：tests/e2e_app.sh <reel.mp4>}
[[ -f $REEL ]] || { echo "找不到影片 $REEL"; exit 2; }
REEL=${REEL:A}
BUNDLE_ID="local.instant-transmission"
APP="/Applications/瞬間移動.app"
APP_BIN="$APP/Contents/MacOS/瞬間移動"
ENGINE_PATH="$APP/Contents/Resources/engine/engine"
REAL_LOG="$HOME/Library/Logs/瞬間移動/engine.log"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/it-e2e.XXXXXX")
DATA="$TMP/data"
STATUS="$TMP/status"
UP=0
LAUNCH_ENV=()   # launch_app 額外帶的 --env 參數（g 用它放大 HUD 停留時間）

OWNED=0   # 事前檢查通過後才設 1：檢查沒過（使用者自己的 App／引擎在跑）時，清理絕不能去結束它們
cleanup() {
  ((OWNED)) || { rm -rf "$TMP"; return; }
  has_app && menu_cancel   # 選單若還開著，quit 的 Apple Event 會被擋住
  # 這個 App 是本測試開的（事前檢查保證測試開始時沒有任何實例），所以 --kill 只會收到自己的
  scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" --kill >/dev/null 2>&1
  # 事前檢查保證測試開始時沒有任何包內引擎，所以現在剩下的都是這次測試留下的
  [[ -n "$(engine_pids)" ]] && engine_pids | xargs kill -9 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM   # 被中斷時也要走 EXIT 的清理

# ---------- 事前檢查 ----------
[[ -d $APP ]] || { echo "沒有安裝 $APP，先跑 scripts/build_app.sh"; exit 2; }
[[ -z "$(app_pids)" ]] || { echo "$APP 已經在執行，先結束它再測"; exit 2; }
bundle_running && { echo "有另一份 瞬間移動（$BUNDLE_ID，例如 build/ 裡的）正在執行，先結束它再測"; exit 2; }
[[ -z "$(engine_pids)" ]] || { echo "已有包內引擎行程在跑，先處理再測"; exit 2; }
vcam_locked && { echo "OBS Virtual Camera 正被別的程式使用，先關掉再測"; exit 2; }
# 這裡只設 IT_DATA_DIR（沒有 IT_TEST_CONTROL），外殼啟動時會真的請 OBS Studio 結束：別替使用者關掉正在錄影／直播的 OBS
[[ "$(osascript -e 'application id "com.obsproject.obs-studio" is running' 2>/dev/null)" == true ]] \
  && { echo "OBS Studio 正在執行（App 啟動時會請它結束），先自己關掉再測"; exit 2; }
OWNED=1
# IT_DATA_DIR 讓外殼改用測試的 UserDefaults 網域：清掉之前（例如中斷的 lifecycle_test）留下的鏡頭／特效／預覽設定
defaults delete local.instant-transmission.test 2>/dev/null
mkdir -p "$DATA"
# IT_ENGINE_ARGS 以空白切開：影片路徑含空白會被拆壞，改用暫存資料夾裡的無空白連結
ln -s "$REEL" "$TMP/reel.mp4"
mkbg "$DATA/background.png" ${=E2E_PLATE_BGR:-40 170 40}
LOG_OFFSET=$(stat -f %z "$REAL_LOG" 2>/dev/null || echo 0)

build_winlist "$TMP/winlist" || { echo "swiftc 編 winlist 失敗：$(cat "$TMP/winlist.err")"; exit 2; }

# ---------- 小工具 ----------
launch_app() { # 用 LaunchServices 開（與使用者雙擊相同）；$STATUS 每次啟動換一個新檔
  STATUS="$TMP/status-$1"
  : > "$STATUS"
  open -n --env "IT_DATA_DIR=$DATA" --env "IT_TEST_STATUS=$STATUS" "${LAUNCH_ENV[@]}" \
       --env "IT_ENGINE_ARGS=--video-file $TMP/reel.mp4 --crop $CROP --hold 0.4" "$APP"
}
wait_running() { waitlog "^PHASE running" "$STATUS" ${1:-120}; }   # 每 0.25 秒一次
hotkey() { # 真的按 ⌃⌥⌘T（key code 17 = T），Finder 在最前面
  osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1
  poll 20 0.1 finder_front || return 1
  osascript -e 'tell application "System Events" to key code 17 using {control down, option down, command down}'
}
click_quit() { # 真的點選單列圖示 → 選單項目「結束」
  osascript <<'OSA'
tell application "System Events"
  tell process "瞬間移動"
    click menu bar item 1 of menu bar 1
    delay 0.5
    click menu item "結束" of menu 1 of menu bar item 1 of menu bar 1
  end tell
end tell
OSA
}

# ---------- a ----------
case_a() {
  launch_app a
  local ok=0 i items
  poll 120 0.25 has_app
  poll 120 0.25 menubar_ready
  if ! has_app; then fail "a 啟動：App 行程沒出現"; return; fi
  items=$(menubar_items)
  if (( ${items:-0} < 1 )); then fail "a 啟動：選單列沒有圖示（System Events 數到 ${items:-?} 個）"; return; fi
  if ! wait_running 120; then fail "a 啟動：30 秒內沒進入執行中" "$(tail -3 "$STATUS" | tr '\n' ';')"; return; fi
  # 影片裡的手勢會讓畫面消失：等到狀態是 live、且讀回前後沒有狀態變動才取樣，取不到就等下一輪
  local why="沒有取到穩定的 live 畫面"
  for i in {1..8}; do
    wait_last live 30 || continue
    if grab_stable live "$TMP/a.jpg"; then
      if why=$(is_live "$TMP/a.jpg" 2>&1); then ok=1; else why="live 狀態讀回不是真實畫面 $why"; fi
      break
    fi
  done
  if ((ok)); then UP=1; pass "a 啟動：行程、選單列圖示、執行中、讀回是真實畫面（$why）"
  else UP=1; fail "a 啟動：讀回不是真實畫面" "$why"; fi
}

# ---------- b ----------
case_b() {
  ((UP)) || { fail "b 真手勢消失：前置失敗（App 沒起來）"; return; }
  local i base ok=0 why="影片的手勢一直沒觸發消失"
  for i in {1..3}; do
    base=$(state_count gone)
    wait_count gone $base 45 || break
    sleep 0.3
    if grab_stable gone "$TMP/b.jpg"; then
      if why=$(is_green "$TMP/b.jpg" 2>&1); then ok=1
      else why="消失後讀回不是背景板 $why"; fi
      break
    fi
    why="讀回時狀態有變動，沒有穩定的 gone 畫面"
  done
  ((ok)) && pass "b 真手勢消失：影片手勢觸發 → 讀回是背景板（$why）" || fail "b 真手勢消失" "$why"
}

# ---------- c ----------
# 影片每 23.6 秒循環、手勢在約 2.4 與 6.4 秒：等「回來」完成後那段約 18 秒沒有手勢，熱鍵就在那段時間按。
case_c() {
  ((UP)) || { fail "c 真熱鍵：前置失敗（App 沒起來）"; return; }
  local attempt base ok=0 why="" tried="" BGR1 BGR2
  # 螢幕鎖定時 loginwindow 是最前面，系統不會把按鍵交給熱鍵（實測：鎖定中連按 6 次 ⌃⌥⌘T，App 沒有任何狀態變化），
  # 按了也是白按：這個案例驗不到，略過（不算通過也不算失敗）。
  if screen_locked; then skip "c 真熱鍵" "（螢幕鎖定：系統不會把按鍵交給熱鍵）"; return; fi
  for attempt in 1 2 3; do
    ((attempt > 1)) && tried="$tried [第 $((attempt - 1)) 次：$why]"
    base=$(state_count returning)
    if ! wait_count returning $base 45; then why="等不到影片手勢的『回來』（安靜時段）"; continue; fi
    wait_last live 20 || { why="回來後沒有回到 live"; continue; }
    # 消失
    base=$(state_count gone)
    hotkey || { why="Finder 沒有成為最前面的程式"; continue; }
    if ! wait_count gone $base 4; then why="按熱鍵後 4 秒內沒有消失"; continue; fi
    sleep 0.3
    grab_stable gone "$TMP/c1.jpg" || { why="熱鍵消失後讀回時狀態有變動"; continue; }
    BGR1=$(is_green "$TMP/c1.jpg" 2>&1) || { why="熱鍵消失後讀回不是背景板 $BGR1"; ok=-1; break; }
    # 再按一次：回來
    base=$(state_count live)
    hotkey || { why="Finder 沒有成為最前面的程式"; continue; }
    if ! wait_count live $base 4; then why="再按熱鍵後 4 秒內沒有回來"; continue; fi
    sleep 0.3
    grab_stable live "$TMP/c2.jpg" || { why="熱鍵回來後讀回時狀態有變動"; continue; }
    if ! BGR2=$(is_live "$TMP/c2.jpg" 2>&1); then why="熱鍵回來後讀回不是真實畫面 $BGR2"; ok=-1; break; fi
    ok=1; why="消失 $BGR1、回來 $BGR2"; break
  done
  ((ok == 1)) && pass "c 真熱鍵：按 ⌃⌥⌘T → 消失（綠）→ 再按回來（真實畫面）（$why）" || fail "c 真熱鍵" "$why$tried"
}

# ---------- d ----------
case_d() {
  ((UP)) || { fail "d 選單結束：前置失敗（App 沒起來）"; return; }
  if ! click_quit 2>"$TMP/d.err" >/dev/null; then fail "d 選單結束：點不到選單項目「結束」" "$(cat "$TMP/d.err")"; return; fi
  local ok=0 t0=$EPOCHREALTIME
  poll 40 0.2 no_app && poll 40 0.2 no_engine && poll 40 0.2 lock_free && ok=1
  ((ok)) && pass "d 選單「結束」：App 與包內引擎都消失、虛擬鏡頭鎖釋放（約 $(printf %.1f $(( EPOCHREALTIME - t0 )))s，每項上限 8s）" \
         || fail "d 選單「結束」" "App=$(app_pids | tr '\n' ' ') 引擎=$(engine_pids | tr '\n' ' ') 鎖=$(vcam_locked && echo 持有 || echo 空閒)"
}

# ---------- e ----------
case_e() {
  launch_app e
  local pid
  poll 120 0.25 has_app; pid=$(app_pids | head -1)
  if [[ -z "$pid" ]] || ! wait_running 120; then fail "e kill -9：重新啟動後沒進入執行中"; return; fi
  [[ -n "$(engine_pids)" ]] || { fail "e kill -9：執行中卻找不到包內引擎行程"; return; }
  kill -9 $pid
  local ok=0 t0=$EPOCHREALTIME
  poll 40 0.2 no_engine && poll 40 0.2 lock_free && ok=1
  ((ok)) && pass "e 外殼被 kill -9：包內引擎讀到 stdin EOF 自行結束、鎖釋放（約 $(printf %.1f $(( EPOCHREALTIME - t0 )))s）" \
         || fail "e 外殼被 kill -9" "引擎=$(engine_pids | tr '\n' ' ') 鎖=$(vcam_locked && echo 持有 || echo 空閒)"
}

# ---------- f ----------
case_f() {
  local slice="$TMP/engine-slice.log" size
  size=$(stat -f %z "$REAL_LOG" 2>/dev/null || echo 0)
  if (( size >= LOG_OFFSET )); then tail -c +$((LOG_OFFSET + 1)) "$REAL_LOG" > "$slice"; else cp "$REAL_LOG" "$slice"; fi
  local hits
  hits=$(command grep -nE "Traceback|⚠️ 處理錯誤|leaked semaphore" "$slice" | head -5)
  [[ -z "$hits" ]] && pass "f 記錄檔乾淨：本次執行沒有 Traceback／處理錯誤／leaked semaphore（$(wc -l < "$slice" | tr -d ' ') 行）" \
                   || fail "f 記錄檔有問題" "$hits"
}

# ---------- g ----------
# HUD：啟動後 ready 時顯示、不搶前景；⌃⌥⌘M：真的按鍵 → 選單出現在螢幕上（CGWindowList：layer >= 100 且與顯示器相交）→ Esc 關掉。
# 選單列圖示可能被擠出螢幕（使用者的真實情況），所以這裡驗的是「熱鍵叫出的選單」而不是圖示。
app_wins() { "$TMP/winlist" "$1"; }   # 每行：id layer onscreen ondisplay x y w h
# menu_win <pid>：印出第一個在螢幕上、與顯示器相交的 layer >= 100 視窗（選單）；沒有就回 1
menu_win() { app_wins "$1" | awk '$2 >= 100 && $3 == 1 && $4 == 1 {print; found = 1; exit} END {exit !found}'; }
hud_win() { app_wins "$1" | awk '$2 == 25 && $3 == 1 && $4 == 1 && $7 >= 200 {found = 1} END {exit !found}'; }
menu_win_up() { menu_win "$1" >/dev/null; }
no_menu_win() { ! menu_win "$1" >/dev/null; }
popup_count() { count_lines "^EVENT popup" "$STATUS"; }
popup_above() { (( $(popup_count) > $1 )); }
case_g() {
  if screen_locked; then skip "g HUD／⌃⌥⌘M 選單" "（螢幕鎖定：系統不會把按鍵交給熱鍵，CGWindowList 也不更新）"; return; fi
  LAUNCH_ENV=(--env IT_TEST_HUD_HOLD=8)
  launch_app g
  LAUNCH_ENV=()
  local pid why="" front_note="" win base
  poll 120 0.25 has_app; pid=$(app_pids | head -1)
  if [[ -z $pid ]]; then fail "g 啟動：App 行程沒出現"; return; fi
  # 引擎要好幾秒才 ready：趁這段時間把 Finder 放到最前面，之後檢查 HUD 沒有把前景搶走
  osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1
  poll 20 0.1 finder_front
  if ! waitlog '^EVENT hud 瞬間移動：輸出中' "$STATUS" 120; then fail "g HUD：ready 後沒有 EVENT hud 輸出中" "$(tail -3 "$STATUS" | tr '\n' ';')"; return; fi
  local hud; hud=$(command grep '^EVENT hud ' "$STATUS" | head -1)
  [[ $hud == *"⌃⌥⌘T"* && $hud == *"⌃⌥⌘M"* ]] || { fail "g HUD：內容少了熱鍵提示" "$hud"; return; }
  poll 20 0.25 hud_win $pid || { fail "g HUD：沒有在螢幕上看到 HUD 視窗（layer 25、與顯示器相交）" "$(app_wins $pid | tr '\n' ';')"; return; }
  # 搶焦點＝前景變成外殼或引擎；使用者自己切到別的程式不算
  if front_is_ours; then fail "g HUD：HUD 出現後前景變成外殼／引擎" "前景=$(front_app)"; return; fi
  finder_front && front_note="前景仍是 Finder" || front_note="前景是 $(front_app)（不是外殼或引擎）"
  # ⌃⌥⌘M：Finder 在最前面時真的按鍵
  osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1
  poll 20 0.1 finder_front || front_note="$front_note；按鍵前 Finder 沒能成為最前面"
  base=$(popup_count)
  osascript -e 'tell application "System Events" to key code 46 using {control down, option down, command down}' 2>"$TMP/g.err" \
    || { fail "g ⌃⌥⌘M：按鍵送不出去" "$(cat "$TMP/g.err")"; return; }
  if ! poll 20 0.25 popup_above $base; then fail "g ⌃⌥⌘M：按鍵後 5 秒內沒有 EVENT popup" "$(tail -3 "$STATUS" | tr '\n' ';')"; return; fi
  if ! poll 20 0.25 menu_win_up $pid; then fail "g ⌃⌥⌘M：EVENT popup 了，但螢幕上沒有選單視窗" "$(app_wins $pid | tr '\n' ';')"; menu_cancel; return; fi
  win=$(menu_win $pid)
  front_is_ours && front_note="$front_note；選單開著時前景是 $(front_app)"
  # Esc 關掉選單
  osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1
  if ! poll 20 0.25 no_menu_win $pid; then fail "g Esc：選單沒有關" "$(app_wins $pid | tr '\n' ';')"; menu_cancel; return; fi
  scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" >/dev/null 2>&1
  pass "g HUD 與 ⌃⌥⌘M：ready 後 EVENT hud「${hud#EVENT hud }」、HUD 視窗在螢幕上、焦點沒被搶（$front_note）；按 ⌃⌥⌘M → EVENT popup、選單視窗在螢幕上（id/layer/onscreen/ondisplay/x/y/w/h = $win）；Esc → 選單關閉"
}

case_a; case_b; case_c; case_d; case_e; case_g; case_f

echo "----"
finish "ALL PASS" "$FAILS FAIL"
