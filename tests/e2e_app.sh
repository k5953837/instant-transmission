#!/bin/zsh
# 已安裝 App 的端到端測試：/Applications/瞬間移動.app 用 LaunchServices（open）真的啟動，
# 內建引擎用影片檔當鏡頭（不需要相機權限），經 OBS Virtual Camera 讀回畫面。
# 用法：tests/e2e_app.sh <reel.mp4>      （先跑 scripts/build_app.sh；測試期間不要用 OBS Virtual Camera）
# 環境變數：E2E_PLATE_BGR="b g r"  背景板顏色（預設綠色 "40 170 40"）；故意設成非綠色可看 b／c 變紅。
# 案例：a 啟動／選單列圖示／實際輸出  b 真手勢消失  c 真熱鍵切換  d 選單「結束」  e 外殼被 kill -9  f 記錄檔乾淨
# 不碰真的資料夾（IT_DATA_DIR）與登入項目；結束時收掉自己開的 App 與引擎、刪暫存。
cd "${0:A:h}/.."
source tests/lib.sh

REEL=${1:?用法：tests/e2e_app.sh <reel.mp4>}
[[ -f $REEL ]] || { echo "找不到影片 $REEL"; exit 2; }
REEL=${REEL:A}
APP="/Applications/瞬間移動.app"
APP_BIN="$APP/Contents/MacOS/瞬間移動"
ENGINE_PATH="$APP/Contents/Resources/engine/engine"
REAL_LOG="$HOME/Library/Logs/瞬間移動/engine.log"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/it-e2e.XXXXXX")
DATA="$TMP/data"
STATUS="$TMP/status"
FAILS=0
UP=0

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1${2:+ — $2}"; FAILS=$((FAILS + 1)); }

app_pids() { bundle_pids "$APP_BIN"; }
engine_pids() { bundle_pids "$ENGINE_PATH"; }
now() { perl -MTime::HiRes=time -e 'printf "%.1f", time'; }

OWNED=0   # 事前檢查通過後才設 1：檢查沒過（使用者自己的 App／引擎在跑）時，清理絕不能去結束它們
cleanup() {
  local p i
  ((OWNED)) || { rm -rf "$TMP"; return; }
  if [[ -n "$(app_pids)" ]]; then
    osascript -e 'tell application id "local.instant-transmission" to quit' >/dev/null 2>&1
    for i in {1..80}; do [[ -z "$(app_pids)" ]] && break; sleep 0.1; done
    [[ -n "$(app_pids)" ]] && app_pids | xargs kill -TERM 2>/dev/null
    for i in {1..120}; do [[ -z "$(app_pids)" ]] && break; sleep 0.1; done
    [[ -n "$(app_pids)" ]] && app_pids | xargs kill -9 2>/dev/null
  fi
  # 事前檢查保證測試開始時沒有任何包內引擎，所以現在剩下的都是這次測試留下的
  [[ -n "$(engine_pids)" ]] && engine_pids | xargs kill -9 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM   # 被中斷時也要走 EXIT 的清理

# ---------- 事前檢查 ----------
[[ -d $APP ]] || { echo "沒有安裝 $APP，先跑 scripts/build_app.sh"; exit 2; }
[[ -z "$(app_pids)" ]] || { echo "$APP 已經在執行，先結束它再測"; exit 2; }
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

# ---------- 小工具 ----------
launch_app() { # 用 LaunchServices 開（與使用者雙擊相同）；$STATUS 每次啟動換一個新檔
  STATUS="$TMP/status-$1"
  : > "$STATUS"
  open -n --env "IT_DATA_DIR=$DATA" --env "IT_TEST_STATUS=$STATUS" \
       --env "IT_ENGINE_ARGS=--video-file $TMP/reel.mp4 --crop $CROP --hold 0.4" "$APP"
}
wait_running() { waitlog "^PHASE running" "$STATUS" ${1:-120}; }   # 每 0.25 秒一次
# charging（集氣中，手勢進度的閃動）不算狀態切換：它會在 live／gone 之間隨手勢進度冒出來
state_events() { count_lines -E "^EVENT state (vanishing|gone|returning|live)$" "$STATUS"; }
state_count() { count_lines "^EVENT state $1\$" "$STATUS"; }
last_state() { command grep -E '^EVENT state (vanishing|gone|returning|live)$' "$STATUS" | tail -1 | awk '{print $3}'; }
# wait_last <state> <逾時秒>：等最後一個狀態事件變成 state
wait_last() {
  local i
  for ((i = 0; i < $2 * 4; i++)); do
    [[ "$(last_state)" == "$1" ]] && return 0
    sleep 0.25
  done
  return 1
}
# wait_count <state> <大於這個數> <逾時秒>：等某狀態事件的累計次數超過 base
wait_count() {
  local i
  for ((i = 0; i < $3 * 4; i++)); do
    (( $(state_count "$1") > $2 )) && return 0
    sleep 0.25
  done
  return 1
}
# grab_stable <want> <out.jpg>：讀回一張，且讀回前後狀態沒有變動、最後狀態就是 want 才算數（回 0）
grab_stable() {
  local n0 n1
  n0=$(state_events)
  grab "$2" || return 1
  n1=$(state_events)
  [[ $n0 == $n1 && "$(last_state)" == "$1" ]]
}
menubar_items() {
  osascript -e 'tell application "System Events" to tell process "瞬間移動" to count of menu bar items of menu bar 1' 2>/dev/null
}
front_app() { osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null; }
screen_locked() { ioreg -n Root -d1 -a | plutil -p - 2>/dev/null | command grep -q '"CGSSessionScreenIsLocked" => true'; }
FRONT_NOTE=""
hotkey() { # 真的按 ⌃⌥⌘T（key code 17 = T），Finder 在最前面
  # 螢幕鎖定時 loginwindow 是最前面，任何程式都搶不到前景（等它只是白白花時間，而熱鍵要在影片兩次手勢之間約 18 秒的安靜時段內按完）；
  # 熱鍵是 Carbon 全域熱鍵，鎖定中仍會送達，但「Finder 在前面」這個條件驗不到，會寫在結果上。
  if [[ -n $SCREEN_LOCKED ]]; then
    FRONT_NOTE="；注意：螢幕鎖定中，Finder 前景這個條件沒有驗證到"
  else
    osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1
    local i; for i in {1..20}; do [[ "$(front_app)" == Finder ]] && break; sleep 0.1; done
    [[ "$(front_app)" == Finder ]] || return 1
  fi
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
wait_cond() { # wait_cond <秒> <指令…>：用真實時間輪詢到成功
  local limit=$1 t0; shift
  t0=$(now)
  while :; do
    "$@" && return 0
    (( $(now) - t0 >= limit )) && return 1
    sleep 0.2
  done
}
no_app() { [[ -z "$(app_pids)" ]]; }
no_engine() { [[ -z "$(engine_pids)" ]]; }
lock_free() { ! vcam_locked; }

# ---------- a ----------
case_a() {
  launch_app a
  local ok=0 i items=0
  for i in {1..120}; do [[ -n "$(app_pids)" ]] && break; sleep 0.25; done
  for i in {1..120}; do items=$(menubar_items); [[ ${items:-0} -ge 1 ]] && break; sleep 0.25; done
  if [[ -z "$(app_pids)" ]]; then fail "a 啟動：App 行程沒出現"; return; fi
  if [[ ${items:-0} -lt 1 ]]; then fail "a 啟動：選單列沒有圖示（System Events 數到 ${items:-?} 個）"; return; fi
  if ! wait_running 120; then fail "a 啟動：30 秒內沒進入執行中" "$(tail -3 "$STATUS" | tr '\n' ';')"; return; fi
  # 影片裡的手勢會讓畫面消失：等到狀態是 live、且讀回前後沒有狀態變動才取樣，取不到就等下一輪
  local why="沒有取到穩定的 live 畫面"
  for i in {1..8}; do
    wait_last live 30 || continue
    if grab_stable live "$TMP/a.jpg"; then
      if is_green "$TMP/a.jpg" 2>"$TMP/a.bgr"; then why="live 狀態讀回卻是綠色板 $(cat "$TMP/a.bgr")"; else ok=1; why=$(cat "$TMP/a.bgr"); fi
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
      if is_green "$TMP/b.jpg" 2>"$TMP/b.bgr"; then ok=1; why=$(cat "$TMP/b.bgr")
      else why="消失後讀回不是背景板 $(cat "$TMP/b.bgr")"; fi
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
  local attempt base ok=0 why="" tried=""
  SCREEN_LOCKED=""; screen_locked && SCREEN_LOCKED=1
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
    is_green "$TMP/c1.jpg" 2>"$TMP/c1.bgr" || { why="熱鍵消失後讀回不是背景板 $(cat "$TMP/c1.bgr")"; ok=-1; break; }
    # 再按一次：回來
    base=$(state_count live)
    hotkey || { why="Finder 沒有成為最前面的程式"; continue; }
    if ! wait_count live $base 4; then why="再按熱鍵後 4 秒內沒有回來"; continue; fi
    sleep 0.3
    grab_stable live "$TMP/c2.jpg" || { why="熱鍵回來後讀回時狀態有變動"; continue; }
    if is_green "$TMP/c2.jpg" 2>"$TMP/c2.bgr"; then why="熱鍵回來後讀回仍是背景板 $(cat "$TMP/c2.bgr")"; ok=-1; break; fi
    ok=1; why="消失 $(cat "$TMP/c1.bgr")、回來 $(cat "$TMP/c2.bgr")"; break
  done
  ((ok == 1)) && pass "c 真熱鍵：按 ⌃⌥⌘T → 消失（綠）→ 再按回來（真實畫面）（$why）$FRONT_NOTE" || fail "c 真熱鍵" "$why$tried"
}

# ---------- d ----------
case_d() {
  ((UP)) || { fail "d 選單結束：前置失敗（App 沒起來）"; return; }
  if ! click_quit 2>"$TMP/d.err" >/dev/null; then fail "d 選單結束：點不到選單項目「結束」" "$(cat "$TMP/d.err")"; return; fi
  local ok=0 t0
  t0=$(now)
  wait_cond 8 no_app && wait_cond 8 no_engine && wait_cond 8 lock_free && ok=1
  ((ok)) && pass "d 選單「結束」：App 與包內引擎都消失、虛擬鏡頭鎖釋放（約 $(printf %.1f $(( $(now) - t0 )))s，每項上限 8s）" \
         || fail "d 選單「結束」" "App=$(app_pids | tr '\n' ' ') 引擎=$(engine_pids | tr '\n' ' ') 鎖=$(vcam_locked && echo 持有 || echo 空閒)"
}

# ---------- e ----------
case_e() {
  launch_app e
  local pid i
  for i in {1..120}; do pid=$(app_pids | head -1); [[ -n "$pid" ]] && break; sleep 0.25; done
  if [[ -z "$pid" ]] || ! wait_running 120; then fail "e kill -9：重新啟動後沒進入執行中"; return; fi
  [[ -n "$(engine_pids)" ]] || { fail "e kill -9：執行中卻找不到包內引擎行程"; return; }
  kill -9 $pid
  local t0 ok=0
  t0=$(now)
  wait_cond 8 no_engine && wait_cond 8 lock_free && ok=1
  ((ok)) && pass "e 外殼被 kill -9：包內引擎讀到 stdin EOF 自行結束、鎖釋放（約 $(printf %.1f $(( $(now) - t0 )))s）" \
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

case_a; case_b; case_c; case_d; case_e; case_f

echo "----"
if ((FAILS == 0)); then echo "ALL PASS"; else echo "$FAILS FAIL"; fi
exit $((FAILS > 0))
