#!/bin/zsh
# 已安裝 App 的「選單」端到端測試：/Applications/瞬間移動.app 用 LaunchServices（open）真的啟動，
# 內建引擎用影片檔當鏡頭（--hold 999：手勢永遠不會觸發，畫面狀態只由選單操作決定），
# 用 System Events（AX）真的點選單列圖示裡的每個項目，再用 App 自己的輸出當證據：
# OBS Virtual Camera 讀回的畫面、狀態檔（IT_TEST_STATUS）、引擎行程與命令列、檔案、UserDefaults 測試網域。
# 用法：tests/e2e_menu.sh <reel.mp4>      （先跑 scripts/build_app.sh；測試期間不要用 OBS Virtual Camera）
# 環境變數：E2E_PLATE_BGR="b g r"  背景板顏色（預設綠色 "40 170 40"）；故意設成非綠色可看 m2／m3 變紅。
#           E2E_M3_WATCH=<檔案>  m3 改盯這個（必須是不會被重拍改掉的綠色 png）而不是真的 background.png，用來確認 m3 真的會因為「背景檔沒變」而紅。
# 案例：m1 停止／開始  m2 消失／出現  m3 重拍背景（倒數 5→1、背景檔換成真畫面）  m4 特效切換  m5 鏡頭切換（重啟引擎）
#       m6 顯示預覽  m7 登入時啟動（LaunchAgent plist）  m8 --login 待命啟動  m9 結束
# 不碰真的資料夾（IT_DATA_DIR）、真的 UserDefaults 與 OBS Studio；登入項目 plist 只有在測試前不存在時才測，結束時（含被中斷）只刪「本測試自己建的」那一個。
# 螢幕鎖定時 AX 選單點擊仍然有效（實測），但 CGWindowList 不會更新「視窗被關掉」：m6 的視窗消失與前景檢查會註明略過。
cd "${0:A:h}/.."
source tests/lib.sh
zmodload zsh/datetime   # $EPOCHREALTIME

REEL=${1:?用法：tests/e2e_menu.sh <reel.mp4>}
[[ -f $REEL ]] || { echo "找不到影片 $REEL"; exit 2; }
REEL=${REEL:A}
BUNDLE_ID="local.instant-transmission"
APP="/Applications/瞬間移動.app"
APP_BIN="$APP/Contents/MacOS/瞬間移動"
ENGINE_PATH="$APP/Contents/Resources/engine/engine"
LOGIN_PLIST="$HOME/Library/LaunchAgents/local.instant-transmission.plist"
TEST_DOMAIN="local.instant-transmission.test"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/it-menu.XXXXXX")
DATA="$TMP/data"
STATUS="$TMP/status"
BG="$DATA/background.png"

# 打開選單、依序點路徑上的項目（中間的是子選單）。失敗時把選單關掉（開著的選單會擋住 App 的結束事件）並回非 0。
cat > "$TMP/menu_click.applescript" <<'OSA'
on run argv
  tell application "System Events"
    tell process "瞬間移動"
      set bar to menu bar item 1 of menu bar 1
      click bar
      delay 0.4
      set cur to menu 1 of bar
      repeat with i from 1 to count of argv
        set mi to menu item (item i of argv) of cur
        click mi
        if i < (count of argv) then
          delay 0.4
          set cur to menu 1 of mi
        end if
      end repeat
    end tell
  end tell
end run
OSA
# 讀路徑最後一個項目的勾選記號（✓ 或 -；項目不存在就失敗、印空字串）。選單關著也讀得到（外殼每次狀態改變都會更新項目）。
cat > "$TMP/menu_mark.applescript" <<'OSA'
on run argv
  tell application "System Events"
    tell process "瞬間移動"
      set cur to menu 1 of menu bar item 1 of menu bar 1
      repeat with i from 1 to (count of argv) - 1
        set cur to menu 1 of menu item (item i of argv) of cur
      end repeat
      -- 項目不存在要讓 osascript 失敗（呼叫端拿到空字串），不能被當成「沒勾選」；只有讀記號這一步的錯誤（沒勾選時可能讀不到）才算 "-"
      set mi to menu item (item -1 of argv) of cur
      if not (exists mi) then error "沒有項目 " & (item -1 of argv)
      try
        set v to value of attribute "AXMenuItemMarkChar" of mi
        if v is missing value then return "-"
        return v as text
      on error
        return "-"
      end try
    end tell
  end tell
end run
OSA
# 列出「鏡頭」子選單的項目名稱（每行一個，跳過分隔線）。要打開選單才會重建清單。
cat > "$TMP/menu_cameras.applescript" <<'OSA'
tell application "System Events"
  tell process "瞬間移動"
    set bar to menu bar item 1 of menu bar 1
    click bar
    delay 0.4
    set top to menu 1 of bar
    click menu item "鏡頭" of top
    delay 0.5
    set out to ""
    repeat with mi in menu items of menu 1 of menu item "鏡頭" of top
      set nm to name of mi
      if nm is not missing value then set out to out & nm & linefeed
    end repeat
    try
      perform action "AXCancel" of top
    end try
    return out
  end tell
end tell
OSA

# menu_click <項目…>：失敗時 stderr 留在 $TMP/menu.err
menu_click() {
  osascript "$TMP/menu_click.applescript" "$@" >/dev/null 2>"$TMP/menu.err" && return 0
  menu_cancel
  return 1
}
menu_mark() { osascript "$TMP/menu_mark.applescript" "$@" 2>/dev/null; }
# 第一行狀態（選單項目 1 的名稱）；選單關著也讀得到
row1() {
  osascript -e 'tell application "System Events" to tell process "瞬間移動" to get name of menu item 1 of menu 1 of menu bar item 1 of menu bar 1' 2>/dev/null
}
row1_has() { [[ "$(row1)" == "$1"* ]]; }
menu_has() { # 主選單有沒有這個名稱的項目（例如「開始」「停止」「消失」「出現」）
  [[ "$(osascript -e "tell application \"System Events\" to tell process \"瞬間移動\" to exists menu item \"$1\" of menu 1 of menu bar item 1 of menu bar 1" 2>/dev/null)" == true ]]
}

OWNED=0   # 事前檢查通過後才設 1：檢查沒過（使用者自己的 App／引擎在跑）時，清理絕不能去結束它們
LOGIN_PLIST_MINE=0   # m7 在「確認 plist 事前不存在」之後、點選單建立它之前設 1：只有本測試建的 plist，清理才會刪
cleanup() {
  ((OWNED)) || { rm -rf "$TMP"; return; }
  has_app && menu_cancel
  # 這個 App 是本測試開的（事前檢查保證測試開始時沒有任何實例），所以 --kill 只會收到自己的
  scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" --kill >/dev/null 2>&1
  # 事前檢查保證測試開始時沒有任何包內引擎，所以現在剩下的都是這次測試留下的
  [[ -n "$(engine_pids)" ]] && engine_pids | xargs kill -9 2>/dev/null
  # 登入項目 plist 是使用者真實設定的同一個路徑：只刪本測試自己建的（App 已先結束，不會再被它重建）
  ((LOGIN_PLIST_MINE)) && rm -f "$LOGIN_PLIST"
  defaults delete $TEST_DOMAIN 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP   # 被中斷（含關掉終端機的 HUP）時也要走 EXIT 的清理

# ---------- 事前檢查 ----------
[[ -d $APP ]] || { echo "沒有安裝 $APP，先跑 scripts/build_app.sh"; exit 2; }
[[ -z "$(app_pids)" ]] || { echo "$APP 已經在執行，先結束它再測"; exit 2; }
bundle_running && { echo "有另一份 瞬間移動（$BUNDLE_ID，例如 build/ 裡的）正在執行，先結束它再測"; exit 2; }
[[ -z "$(engine_pids)" ]] || { echo "已有包內引擎行程在跑，先處理再測"; exit 2; }
vcam_locked && { echo "OBS Virtual Camera 正被別的程式使用，先關掉再測"; exit 2; }
[[ "$(osascript -e 'application id "com.obsproject.obs-studio" is running' 2>/dev/null)" == true ]] \
  && { echo "OBS Studio 正在執行（App 啟動時會請它結束），先自己關掉再測"; exit 2; }
# 登入項目 plist 是使用者真的設定（同一個路徑）：已經有就不測，免得測試去關掉使用者開的登入項目
[[ -e $LOGIN_PLIST ]] && { echo "$LOGIN_PLIST 已存在（使用者自己開的登入項目），先到選單關掉再測"; exit 2; }
command -v swiftc >/dev/null || { echo "找不到 swiftc（要用它編 tests/winlist.swift，m6 查預覽視窗用）"; exit 2; }
OWNED=1
defaults delete $TEST_DOMAIN 2>/dev/null
mkdir -p "$DATA"
ln -s "$REEL" "$TMP/reel.mp4"   # IT_ENGINE_ARGS 以空白切開：影片路徑含空白會被拆壞
mkbg "$BG" ${=E2E_PLATE_BGR:-40 170 40}
mkbg "$TMP/plate.png" ${=E2E_PLATE_BGR:-40 170 40}   # 原始背景板，之後拿來對照「背景已換成真畫面」

# 列出某 pid 的視窗（可依標題過濾）：用共用的 tests/winlist.swift（CGWindowList，不需要輔助使用權限）。
WINLIST="$TMP/winlist"   # lib.sh 的 app_wins／menu_cancel 也用它
build_winlist "$WINLIST" || { echo "swiftc 編 winlist 失敗：$(cat "$WINLIST.err")"; exit 2; }

# ---------- 小工具 ----------
# launch_app <標籤> [App 參數…]：用 LaunchServices 開（與使用者雙擊相同）；$STATUS 每次啟動換一個新檔
launch_app() {
  STATUS="$TMP/status-$1"; shift
  : > "$STATUS"
  local appargs=()
  (($#)) && appargs=(--args "$@")
  open -n --env "IT_DATA_DIR=$DATA" --env "IT_TEST_STATUS=$STATUS" \
       --env "IT_ENGINE_ARGS=--video-file $TMP/reel.mp4 --crop $CROP --hold 999" "$APP" "${appargs[@]}"
}
phase_count() { count_lines "^PHASE $1" "$STATUS"; }
# wait_phase_above <階段> <大於這個數> <逾時秒>：狀態檔裡 PHASE <階段> 的累計行數超過 n
phase_above() { (( $(phase_count "$1") > $2 )); }
wait_phase_above() { poll $(( $3 * 4 )) 0.25 phase_above "$1" "$2"; }
engine_pid() { pgrep -f -- "^$ENGINE_PATH --control" | head -1; }   # 主引擎（不含 multiprocessing 子程序）
has_engine() { [[ -n "$(engine_pid)" ]]; }
engine_cmd() { ps -o command= -p "$1" 2>/dev/null; }
# engine_changed_from <舊 pid>：現在有主引擎、而且不是舊的那一個（給 poll 用：不能把 $(engine_pid) 直接寫在 poll 的參數裡，那只會算一次）
engine_changed_from() { local p; p=$(engine_pid); [[ -n $p && $p != $1 ]]; }
# 測試網域裡的設定值（字串原樣、布林是 true／false、沒設過就空）。不用 `defaults read`：它會把非 ASCII 字元印成 \uXXXX。
default_of() { defaults export $TEST_DOMAIN - 2>/dev/null | plutil -extract "$1" raw -o - - 2>/dev/null; }
# readback <green|live> <out.jpg> <次數>：讀回畫面直到是（green）或不是（live）背景板綠色；每次間隔 0.5 秒
readback() {
  local i why
  for ((i = 0; i < $3; i++)); do
    # is_green 讀不到圖時回 2：不能把「讀不到」當成 live（真實畫面）
    if grab "$2"; then
      if [[ $1 == green ]]; then why=$(is_green "$2" 2>&1) && { READBACK_WHY=$why; return 0; }
      else why=$(is_live "$2" 2>&1) && { READBACK_WHY=$why; return 0; }; fi
    else
      why="讀不到虛擬鏡頭"
    fi
    sleep 0.5
  done
  READBACK_WHY=${why:-讀不到畫面}
  return 1
}
# 啟動 App、等到執行中（每個「需要乾淨起點」的案例用）
boot_app() {
  launch_app "$1"
  poll 120 0.25 has_app && poll 120 0.25 menubar_ready && wait_phase_above running 0 30
}
mean_diff() { # mean_diff <a> <b>：兩張圖縮成 64x36 後的平均絕對差（印到 stdout）
  $PY -c "
import cv2,sys,numpy as np
r=lambda p: cv2.resize(cv2.imread(p),(64,36),interpolation=cv2.INTER_AREA).astype(float)
print(round(float(np.abs(r(sys.argv[1])-r(sys.argv[2])).mean()),1))" "$1" "$2"
}
# 預覽視窗：印出屬於 pid $1、標題含 "Instant Transmission (preview)"、而且在螢幕上（第 3 欄 onscreen=1）的視窗數
preview_windows() { app_wins "$1" "Instant Transmission (preview)" | awk '$3 == 1' | wc -l | tr -d ' '; }
preview_win_up() { (( $(preview_windows "$1") > 0 )); }
preview_win_gone() { (( $(preview_windows "$1") == 0 )); }

# ---------- m1 ----------
case_m1() {
  boot_app m1 || { fail "m1 停止／開始：App 沒進入執行中" "$(tail -3 "$STATUS" | tr '\n' ';')"; return; }
  menu_click 停止 || { fail "m1 停止／開始：點不到「停止」" "$(cat "$TMP/menu.err")"; return; }
  local ok=0
  poll 60 0.25 no_engine && poll 40 0.2 lock_free && poll 20 0.25 row1_has 待命 && menu_has 開始 && ok=1
  ((ok)) || { fail "m1 停止" "引擎=$(engine_pids | tr '\n' ' ') 鎖=$(vcam_locked && echo 持有 || echo 空閒) 第一行=$(row1)"; return; }
  menu_click 開始 || { fail "m1 停止／開始：點不到「開始」" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  wait_phase_above running 1 30 && has_engine && poll 20 0.25 row1_has 輸出中 && ok=1
  ((ok)) || { fail "m1 開始：沒有回到輸出中" "第一行=$(row1) 引擎=$(engine_pid)"; return; }
  readback live "$TMP/m1.jpg" 12 \
    && pass "m1 停止／開始：停止 → 引擎行程消失、鎖釋放、第一行「待命中」；開始 → 引擎回來、第一行「輸出中」、讀回是真實畫面（$READBACK_WHY）" \
    || fail "m1 開始：讀回不是真實畫面" "$READBACK_WHY"
}

# ---------- m2 ----------
case_m2() {
  local base ok=0
  base=$(state_count gone)
  menu_click 消失 || { fail "m2 消失／出現：點不到「消失」" "$(cat "$TMP/menu.err")"; return; }
  wait_count gone $base 10 && poll 20 0.25 row1_has 已消失 && menu_has 出現 && ok=1
  ((ok)) || { fail "m2 消失：沒有進入已消失" "最後狀態=$(last_state) 第一行=$(row1)"; return; }
  readback green "$TMP/m2a.jpg" 12 || { fail "m2 消失：讀回不是背景板" "$READBACK_WHY"; return; }
  local why1=$READBACK_WHY
  base=$(state_count live)
  menu_click 出現 || { fail "m2 消失／出現：點不到「出現」" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  wait_count live $base 10 && poll 20 0.25 row1_has 輸出中 && menu_has 消失 && ok=1
  ((ok)) || { fail "m2 出現：沒有回到輸出中" "最後狀態=$(last_state) 第一行=$(row1)"; return; }
  readback live "$TMP/m2b.jpg" 12 \
    && pass "m2 消失／出現：消失 → 第一行「已消失」、項目變「出現」、讀回是背景板（$why1）；出現 → 讀回是真實畫面（$READBACK_WHY）" \
    || fail "m2 出現：讀回仍是背景板" "$READBACK_WHY"
}

# ---------- m3 ----------
# 倒數期間第一行是「倒數 n…」：每約 0.2 秒讀一次，收集 n 的出現順序，應該剛好是 5 4 3 2 1。
case_m3() {
  local watch="${E2E_M3_WATCH:-$BG}"   # 要盯的背景檔（預設是真的 <IT_DATA_DIR>/background.png）
  local sha0 mt0 sha1 mt1 r n last="" seen=() t0=$EPOCHREALTIME re='倒數 ([0-9])'
  sha0=$(shasum -a 1 < "$watch"); mt0=$(stat -f %Fm "$watch")
  is_green "$watch" 2>/dev/null || { fail "m3 重拍背景：事前背景檔不是背景板（測試環境不對）"; return; }
  menu_click "重拍背景…" || { fail "m3 重拍背景：點不到「重拍背景…」" "$(cat "$TMP/menu.err")"; return; }
  while (( EPOCHREALTIME - t0 < 25 )); do
    r=$(row1)
    if [[ $r =~ $re ]]; then
      n=$match[1]
      [[ $n != $last ]] && { seen+=($n); last=$n; }
    elif ((${#seen})); then
      break   # 倒數結束（第一行不再是倒數）
    fi
    sleep 0.1
  done
  [[ "${seen[*]}" == "5 4 3 2 1" ]] || { fail "m3 重拍背景：倒數沒有 5→1" "看到的順序：${seen[*]:-（沒有倒數）}"; return; }
  # 引擎收齊 20 張畫面、存檔、回 bg_saved 之後，背景檔才會換
  local changed=0
  for ((n = 0; n < 60; n++)); do
    sha1=$(shasum -a 1 < "$watch"); mt1=$(stat -f %Fm "$watch")
    [[ $sha1 != $sha0 && $mt1 != $mt0 ]] && { changed=1; break; }
    sleep 0.25
  done
  ((changed)) || { fail "m3 重拍背景：倒數完 15 秒內背景檔沒換（mtime／內容都沒變）" "倒數 ${seen[*]}，$watch"; return; }
  is_live "$watch" 2>/dev/null || { fail "m3 重拍背景：背景檔換了但仍是背景板綠色或讀不到（沒有拍到即時畫面）"; return; }
  poll 20 0.25 row1_has 輸出中 || { fail "m3 重拍背景：存好後第一行沒回到輸出中" "第一行=$(row1)"; return; }
  # 新背景生效：消失 → 讀回應該長得像新背景、不像原來的綠色板
  local base ok=0
  base=$(state_count gone)
  menu_click 消失 || { fail "m3 重拍背景：點不到「消失」" "$(cat "$TMP/menu.err")"; return; }
  wait_count gone $base 10 && ok=1
  ((ok)) || { fail "m3 重拍背景：消失沒有發生" "最後狀態=$(last_state)"; return; }
  sleep 1   # 讓動畫結束、畫面穩定
  grab "$TMP/m3.jpg" || { fail "m3 重拍背景：讀不到虛擬鏡頭"; return; }
  local d_new d_plate
  d_new=$(mean_diff "$TMP/m3.jpg" "$BG"); d_plate=$(mean_diff "$TMP/m3.jpg" "$TMP/plate.png")
  # 與新背景的差要小、且比與舊綠色板的差小很多
  base=$(state_count live)
  menu_click 出現 && wait_count live $base 10   # 還原成出現狀態，後面的案例從 live 開始
  if (( d_new < 30 )) && (( d_new * 2 < d_plate )); then
    pass "m3 重拍背景：倒數 ${seen[*]}、背景檔換成真畫面（不再是背景板）、消失後讀回 ≈ 新背景（與新背景差 $d_new、與舊背景板差 $d_plate）"
  else
    fail "m3 重拍背景：消失後讀回不像新背景" "與新背景差 $d_new、與舊背景板差 $d_plate"
  fi
}

# ---------- m4 ----------
case_m4() {
  local pid0 ok=0
  pid0=$(engine_pid)
  menu_click 特效 金色光暈 || { fail "m4 特效：點不到 特效 ▸ 金色光暈" "$(cat "$TMP/menu.err")"; return; }
  waitlog "^EVENT fx goku" "$STATUS" 40 \
    && [[ "$(menu_mark 特效 金色光暈)" == "✓" && "$(menu_mark 特效 "漫畫（預設）")" == "-" ]] \
    && [[ "$(default_of fx)" == goku && "$(engine_pid)" == "$pid0" ]] && ok=1
  ((ok)) || { fail "m4 特效 ▸ 金色光暈" "引擎確認=$(command grep -c '^EVENT fx goku' "$STATUS") 勾選=$(menu_mark 特效 金色光暈)/$(menu_mark 特效 "漫畫（預設）") defaults=$(default_of fx) 引擎 pid $pid0→$(engine_pid)"; return; }
  menu_click 特效 "漫畫（預設）" || { fail "m4 特效：點不到 特效 ▸ 漫畫" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  waitlog "^EVENT fx manga" "$STATUS" 40 \
    && [[ "$(menu_mark 特效 "漫畫（預設）")" == "✓" && "$(menu_mark 特效 金色光暈)" == "-" ]] \
    && [[ "$(default_of fx)" == manga && "$(engine_pid)" == "$pid0" ]] && ok=1
  ((ok)) && pass "m4 特效：金色光暈 → 引擎確認 fx goku、勾選移過去、UserDefaults fx=goku；換回漫畫同樣成立；引擎沒有重啟（pid $pid0）" \
         || fail "m4 特效 ▸ 換回漫畫" "引擎確認=$(command grep -c '^EVENT fx manga' "$STATUS") 勾選=$(menu_mark 特效 "漫畫（預設）") defaults=$(default_of fx)"
}

# ---------- m5 ----------
# 內建引擎在有 --video-file 時一律讀影片（--camera-name 不會被用到），所以這裡驗的是「外殼真的重啟引擎、命令列帶對參數」，不是真的換了鏡頭。
case_m5() {
  local cams cam pid0 pid1 pid2 cmd ok=0 auto="自動（MacBook → iPhone）" runs t0 d1 out
  # 列不出來（AX 出錯、子選單壞掉）是 FAIL，不是 SKIP：只有清單讀到了、有「自動」、但沒有實體鏡頭才略過
  out=$(osascript "$TMP/menu_cameras.applescript" 2>"$TMP/menu.err") || { menu_cancel; fail "m5 鏡頭：讀不到「鏡頭」子選單" "$(cat "$TMP/menu.err")"; return; }
  cams=("${(@f)out}")
  (( ${cams[(Ie)$auto]} )) || { fail "m5 鏡頭：「鏡頭」子選單沒有「$auto」" "項目：${(j:、:)cams}"; return; }
  cam=${${cams:#"$auto"}[1]}   # 第一個「自動」以外的鏡頭
  if [[ -z $cam ]]; then skip "m5 鏡頭" "（選單裡沒有列出任何實體鏡頭，沒東西可選）"; return; fi
  pid0=$(engine_pid); runs=$(phase_count running)
  t0=$EPOCHREALTIME
  menu_click 鏡頭 "$cam" || { fail "m5 鏡頭：點不到 鏡頭 ▸ $cam" "$(cat "$TMP/menu.err")"; return; }
  poll 120 0.25 engine_changed_from "$pid0"
  pid1=$(engine_pid); cmd=$(engine_cmd "$pid1")
  [[ -n $pid1 && $pid1 != $pid0 && $cmd == *"--camera-name $cam"* && "$(default_of cameraName)" == "$cam" ]] \
    && wait_phase_above running $runs 60 && poll 20 0.25 row1_has 輸出中 && ok=1
  d1=$((EPOCHREALTIME - t0))
  ((ok)) || { fail "m5 鏡頭 ▸ $cam：引擎沒有帶 --camera-name 重啟" "pid $pid0→$pid1 命令列=$cmd defaults=$(default_of cameraName) running 次數 $runs→$(phase_count running) 第一行=$(row1)"; return; }
  t0=$EPOCHREALTIME
  menu_click 鏡頭 "$auto" || { fail "m5 鏡頭：點不到 鏡頭 ▸ 自動" "$(cat "$TMP/menu.err")"; return; }
  poll 120 0.25 engine_changed_from "$pid1"
  pid2=$(engine_pid); cmd=$(engine_cmd "$pid2")
  ok=0; runs=$((runs + 1))
  [[ -n $pid2 && $pid2 != $pid1 && $cmd != *"--camera-name"* && -z "$(default_of cameraName)" ]] \
    && wait_phase_above running $runs 60 && poll 20 0.25 row1_has 輸出中 && ok=1
  ((ok)) && pass "m5 鏡頭：選「$cam」→ 引擎重啟（pid $pid0→$pid1）命令列帶 --camera-name；選「自動」→ 再重啟（→$pid2）不帶 --camera-name；每次都回到輸出中（重啟到輸出中約 $(printf %.0f $d1) 秒／$(printf %.0f $((EPOCHREALTIME - t0))) 秒）" \
         || fail "m5 鏡頭 ▸ 自動：引擎沒有不帶 --camera-name 重啟" "pid $pid1→$pid2 命令列=$cmd defaults=$(default_of cameraName) running 次數 $runs→$(phase_count running) 第一行=$(row1)"
}

# ---------- m6 ----------
case_m6() {
  local ep locked="" ok=0 m6_front_note="" fo
  screen_locked && locked=1
  ep=$(engine_pid)
  [[ -n $ep ]] || { fail "m6 顯示預覽：找不到引擎"; return; }
  ((locked)) || { osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1; poll 20 0.1 finder_front || echo "NOTE m6：Finder 沒能成為最前面（使用者可能在操作別的程式），只檢查預覽視窗沒有讓前景變成外殼／引擎"; }
  preview_win_gone $ep || { fail "m6 顯示預覽：還沒打開就已經有預覽視窗"; return; }
  menu_click 顯示預覽 || { fail "m6 顯示預覽：點不到「顯示預覽」" "$(cat "$TMP/menu.err")"; return; }
  waitlog "^EVENT preview 1" "$STATUS" 40 && poll 40 0.25 preview_win_up $ep \
    && [[ "$(menu_mark 顯示預覽)" == "✓" && "$(default_of preview)" == true ]] && ok=1
  ((ok)) || { fail "m6 顯示預覽（開）" "引擎確認=$(command grep -c '^EVENT preview 1' "$STATUS") 視窗數=$(preview_windows $ep) 勾選=$(menu_mark 顯示預覽) defaults=$(default_of preview)"; return; }
  if ((locked)); then
  else
    sleep 1
    # 「搶走焦點」＝前景變成 瞬間移動 外殼或它的引擎；前景是別的程式（例如使用者剛好點了 Slack）不算
    # front_is_ours：0 是我們的、1 不是、2 查不到前景——查不到不能當成「沒搶走」，當 FAIL
    front_is_ours; fo=$?
    ((fo == 2)) && { fail "m6 顯示預覽：查不到最前面的程式（System Events 沒回 pid），無法判斷預覽視窗有沒有搶走前景"; return; }
    ((fo == 0)) && { fail "m6 顯示預覽：預覽視窗搶走了前景" "前景=$(front_app)"; return; }
    m6_front_note="；前景是 $(front_app)（不是外殼或引擎）"
  fi
  # 預覽視窗開著：外殼與引擎都不能在 Dock 出現圖示（引擎的 OpenCV 視窗預設會把它變成一般 App，要靠 _make_accessory 改回來）
  local sp; sp=$(app_pids | head -1)
  poll 20 0.25 no_dock_icon $ep && no_dock_icon $sp \
    || { fail "m6 顯示預覽（開）：Dock 出現了圖示（Foreground＝有圖示）" "$(dock_report $sp $ep)"; return; }
  menu_click 顯示預覽 || { fail "m6 顯示預覽：點不到「顯示預覽」（關）" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  waitlog "^EVENT preview 0" "$STATUS" 40 && [[ "$(menu_mark 顯示預覽)" == "-" && "$(default_of preview)" == false ]] && ok=1
  ((ok)) || { fail "m6 顯示預覽（關）" "引擎確認=$(command grep -c '^EVENT preview 0' "$STATUS") 勾選=$(menu_mark 顯示預覽) defaults=$(default_of preview)"; return; }
  if ! ((locked)) && ! poll 20 0.25 preview_win_gone $ep; then fail "m6 顯示預覽（關）：視窗還在" "視窗數=$(preview_windows $ep)"; return; fi
  # 預覽關掉之後也一樣：沒有 Dock 圖示（引擎行程還在、只是視窗關了）
  no_dock_icon $ep && no_dock_icon $sp || { fail "m6 顯示預覽（關）：Dock 出現了圖示" "$(dock_report $sp $ep)"; return; }
  pass "m6 顯示預覽：勾選 → 引擎確認 preview on、引擎行程（pid $ep）出現標題「Instant Transmission (preview)」的視窗、UserDefaults preview=true；取消 → 引擎確認 off、勾選取消、UserDefaults preview=false；開與關之後外殼（pid $sp）與引擎（pid $ep）都沒有 Dock 圖示（$(dock_report $sp $ep)）${m6_front_note}"
  # 鎖定時驗不到的兩項獨立成一行 SKIP（不算通過）：前景沒被外殼／引擎搶走、關掉預覽後視窗真的消失
  ((locked)) && skip "m6b 預覽視窗消失／不搶 Finder 前景" "（螢幕鎖定：loginwindow 在最前面；CGWindowList 在鎖定時不更新視窗移除——同一次實測裡 NSWindow orderOut+close 的對照視窗也一直顯示在螢幕上，所以無法判斷是引擎沒關還是清單沒更新；解鎖後重跑）"
}

# ---------- m7 ----------
case_m7() {
  local ok=0 j
  # 注意：啟用登入項目時，macOS 可能跳出「已加入背景項目」（Background item added）通知——這是預期的，不用處理；
  # 它是因為測試真的在 ~/Library/LaunchAgents 建了 plist（結束前一定會刪掉）。
  # 事前 plist 不可能存在（事前檢查拒絕執行），這裡再確認一次；確認後才設「這個 plist 是本測試建的」的記號，清理（含中斷）只刪有記號的
  [[ ! -e $LOGIN_PLIST ]] || { fail "m7 登入時啟動：plist 事前就存在（不是本測試建的，不碰它）" "$LOGIN_PLIST"; return; }
  [[ "$(menu_mark 登入時啟動)" == "-" ]] || { fail "m7 登入時啟動：事前就已勾選或讀不到項目" "勾選=$(menu_mark 登入時啟動)"; return; }
  LOGIN_PLIST_MINE=1   # 要在點選單「之前」設：點下去 plist 就可能出現，之後任何一步被中斷都要能清掉
  menu_click 登入時啟動 || { fail "m7 登入時啟動：點不到" "$(cat "$TMP/menu.err")"; return; }
  poll 20 0.25 test -f "$LOGIN_PLIST" || { fail "m7 登入時啟動：點了之後沒有 plist"; return; }
  plutil -lint "$LOGIN_PLIST" >/dev/null || { fail "m7 登入時啟動：plist 沒過 plutil -lint" "$(plutil -lint "$LOGIN_PLIST")"; return; }
  j=$(plutil -convert json -o - "$LOGIN_PLIST")
  jq -e --arg bin "$APP_BIN" '.Label == "local.instant-transmission" and .ProgramArguments == [$bin, "--login"] and .RunAtLoad == true' <<<"$j" >/dev/null \
    || { fail "m7 登入時啟動：plist 內容不對" "$j"; return; }
  [[ "$(menu_mark 登入時啟動)" == "✓" ]] || { fail "m7 登入時啟動：plist 有了但選單沒打勾"; return; }
  menu_click 登入時啟動 || { fail "m7 登入時啟動：點不到（取消）" "$(cat "$TMP/menu.err")"; return; }
  poll 20 0.25 test ! -e "$LOGIN_PLIST" && [[ "$(menu_mark 登入時啟動)" == "-" ]] && ok=1
  # 選單已經把自己建的 plist 刪掉了：記號清掉，之後清理就不會去碰這個路徑（萬一使用者此刻自己建了一個）
  [[ ! -e $LOGIN_PLIST ]] && LOGIN_PLIST_MINE=0
  ((ok)) && pass "m7 登入時啟動：勾選 → $LOGIN_PLIST 出現、plutil -lint OK、ProgramArguments=[$APP_BIN, --login]、RunAtLoad=true、選單打勾；取消 → plist 刪除、勾選取消" \
         || fail "m7 登入時啟動：取消後 plist 還在或仍打勾" "$(ls -la "$LOGIN_PLIST" 2>&1)"
}

# ---------- m8 ----------
case_m8() {
  scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" >"$TMP/quit.out" 2>&1 || { fail "m8 待命啟動：前一個實例沒結束" "$(tail -2 "$TMP/quit.out")"; return; }
  poll 40 0.2 no_app && poll 40 0.2 no_engine && poll 40 0.2 lock_free || { fail "m8 待命啟動：前一個實例沒收乾淨"; return; }
  launch_app m8 --login
  poll 120 0.25 has_app && poll 120 0.25 menubar_ready || { fail "m8 待命啟動：App 沒起來"; return; }
  sleep 6
  # 下面的點擊用行程名稱找 App：自己開的實例必須還在，才不會點到別的同名 App
  has_app || { fail "m8 待命啟動：App 啟動後又自己結束了" "$(tail -3 "$STATUS" | tr '\n' ';')"; return; }
  local ok=0
  no_engine && lock_free && row1_has 待命 && menu_has 開始 && ok=1
  ((ok)) || { fail "m8 --login 啟動後 6 秒：不是待命" "引擎=$(engine_pids | tr '\n' ' ') 鎖=$(vcam_locked && echo 持有 || echo 空閒) 第一行=$(row1)"; return; }
  menu_click 開始 || { fail "m8 待命啟動：點不到「開始」" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  wait_phase_above running 0 30 && has_engine && poll 20 0.25 row1_has 輸出中 && ok=1
  ((ok)) && pass "m8 --login 待命啟動：6 秒後沒有引擎、虛擬鏡頭鎖空閒、第一行「待命中」；選單「開始」→ 引擎起來、輸出中" \
         || fail "m8 待命啟動：按開始後沒有輸出中" "第一行=$(row1) 引擎=$(engine_pid)"
}

# ---------- m9 ----------
case_m9() {
  has_app || { fail "m9 結束：沒有本測試開的 App 可結束（不去點別的同名 App 的「結束」）"; return; }
  menu_click 結束 || { fail "m9 結束：點不到「結束」" "$(cat "$TMP/menu.err")"; return; }
  local ok=0 t0=$EPOCHREALTIME
  poll 40 0.2 no_app && poll 40 0.2 no_engine && poll 40 0.2 lock_free && ok=1
  ((ok)) && pass "m9 選單「結束」：App 與包內引擎都消失、虛擬鏡頭鎖釋放（約 $(printf %.1f $(( EPOCHREALTIME - t0 )))s）" \
         || fail "m9 選單「結束」" "App=$(app_pids | tr '\n' ' ') 引擎=$(engine_pids | tr '\n' ' ') 鎖=$(vcam_locked && echo 持有 || echo 空閒)"
}

# m1～m7 共用同一個 App 實例（照順序：每個案例接著上一個的狀態），m8 重開一個待命實例，m9 結束它。
# m1 起不來就整串跳過：後面全是連帶失敗，只會淹掉真正的原因。
case_m1
if has_app && has_engine; then
  case_m2; case_m3; case_m4; case_m5; case_m6; case_m7
else
  for c in m2 m3 m4 m5 m6 m7; do fail "$c：前置失敗（m1 之後 App／引擎沒在跑）"; done
fi
case_m8; case_m9

echo "----"
finish "ALL PASS" "$FAILS FAIL"
