#!/bin/zsh
# 已安裝 App 的「第一次使用引導」端到端測試：/Applications/瞬間移動.app 用 LaunchServices（open）真的啟動，
# 內建引擎用影片檔當鏡頭（--hold 0.4：影片裡真正的手勢撐 0.4 秒就算），用測試控制通道（FIFO）驅動引導的按鈕動作，
# 再用 App 自己的輸出當證據：狀態檔（IT_TEST_STATUS）的 EVENT onboarding／preview／state、視窗清單、Dock 圖示、背景檔。
# 用法：tests/e2e_onboarding.sh <reel.mp4>      （先跑 scripts/build_app.sh；測試期間不要用 OBS Virtual Camera）
# 案例：
#   o1 強制顯示引導：相機已授權（IT_TEST_CAMERA_AUTH=authorized，測試鉤子模擬、不跳系統視窗）→ 第 1 步自動跳過、直接第 2 步；
#      引導視窗在螢幕上、外殼沒有 Dock 圖示
#   o2 第 2 步內嵌預覽讀得到真引擎的畫面（EVENT preview_frame 的 seq 遞增）、引擎行程沒有任何視窗
#   o3 拍背景：「下一步」＝開始倒數（rebg）→ 倒數 5→1 → 背景檔存好 → 進入第 3 步
#   o4 第 3 步：影片裡的真手勢（hold 0.4）→ 引擎送 state gone → 引導偵測到 → EVENT onboarding success
#   o5 完成：按「完成」→ EVENT onboarding done → 視窗關閉、引擎收到 preview off、仍沒有 Dock 圖示
#   o6 結束收乾淨
# 資料夾一開始是空的（沒有背景）：影片的手勢在第 2 步存好背景之前不會讓畫面消失（沒有背景時 toggle 會回 no_bg），
# 所以 gone 一定發生在第 3 步。不碰真的資料夾（IT_DATA_DIR）、真的 UserDefaults 與 OBS Studio（測試鉤子啟用時外殼不去關 OBS）。
# 螢幕鎖定時 CGWindowList 不會更新視窗：視窗在螢幕上／消失的檢查會註明略過。
cd "${0:A:h}/.."
source tests/lib.sh
zmodload zsh/datetime   # $EPOCHREALTIME

REEL=${1:?用法：tests/e2e_onboarding.sh <reel.mp4>}
[[ -f $REEL ]] || { echo "找不到影片 $REEL"; exit 2; }
REEL=${REEL:A}
TEST_DOMAIN="local.instant-transmission.test"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/it-onb.XXXXXX")
DATA="$TMP/data"
STATUS="$TMP/status"
FIFO="$TMP/ctl"

OWNED=0   # 事前檢查通過後才設 1：檢查沒過（使用者自己的 App／引擎在跑）時，清理絕不能去結束它們
cleanup() {
  exec 9>&- 2>/dev/null
  ((OWNED)) || { rm -rf "$TMP"; return; }
  kill_owned_app
  defaults delete $TEST_DOMAIN 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# ---------- 事前檢查 ----------
preflight_app
command -v swiftc >/dev/null || { echo "找不到 swiftc（要用它編 tests/winlist.swift，查引導視窗用）"; exit 2; }
OWNED=1
defaults delete $TEST_DOMAIN 2>/dev/null
mkdir -p "$DATA"
ln -s "$REEL" "$TMP/reel.mp4"   # IT_ENGINE_ARGS 以空白切開：影片路徑含空白會被拆壞
mkfifo "$FIFO"
exec 9<>"$FIFO"                 # 自己也持有 FIFO：外殼死了寫入不會卡住
: > "$STATUS"
WINLIST="$TMP/winlist"
build_winlist "$WINLIST" || { echo "swiftc 編 winlist 失敗：$(cat "$WINLIST.err")"; exit 2; }

ctl() { print -r -- "$1" >&9; }
has_st() { command grep -q -- "$1" "$STATUS" 2>/dev/null; }
st_count() { count_lines "$1" "$STATUS"; }
# 引導視窗：外殼擁有、在螢幕上、一般層級（layer 0）、寬 >= 400（預覽視窗與引導視窗都是 layer 0；這個測試沒勾「顯示預覽」，所以只會是引導）。
# 有螢幕錄製權限時標題讀得到，一定要符合「使用教學」；沒權限時標題是空的，只靠大小與層級。
onboarding_windows() { app_wins "$1" | awk '$2 == 0 && $3 == 1 && $7 >= 400 && (NF < 9 || index($0, "使用教學"))' | wc -l | tr -d ' '; }
onboarding_win_up() { (( $(onboarding_windows "$1") > 0 )); }
onboarding_win_gone() { (( $(onboarding_windows "$1") == 0 )); }
engine_window_count() { app_wins "$1" | wc -l | tr -d ' '; }
off_events_above() { (( $(st_count '^EVENT preview 0') > $1 )); }   # 引擎確認 preview off 的累計次數超過 n
frames_advanced() { command grep '^EVENT preview_frame ' "$STATUS" | awk '{a[++i]=$3} END{exit !(i >= 2 && a[i] > a[1])}'; }

# ---------- 啟動 ----------
open -n --env "IT_DATA_DIR=$DATA" --env "IT_TEST_STATUS=$STATUS" --env "IT_TEST_CONTROL=$FIFO" \
     --env IT_TEST_ONBOARDING=force --env IT_TEST_CAMERA_AUTH=authorized \
     --env "IT_ENGINE_ARGS=--video-file $TMP/reel.mp4 --crop $CROP --hold 0.4" "$APP"

locked=""; screen_locked && locked=1
SP=""

# ---------- o1 ----------
case_o1() {
  poll 120 0.25 has_app
  SP=$(app_pids | head -1)
  [[ -n $SP ]] || { fail "o1 啟動：App 行程沒出現"; return 1; }
  waitlog "^EVENT onboarding step 2" "$STATUS" 120 || { fail "o1 強制顯示：30 秒內沒有進入引導第 2 步" "$(command grep -E 'onboarding|PHASE' "$STATUS" | tr '\n' ';')"; return 1; }
  waitlog "^PHASE running" "$STATUS" 120 || { fail "o1 引擎 30 秒內沒進入執行中" "$(tail -3 "$STATUS" | tr '\n' ';')"; return 1; }
  [[ "$(st_count '^EVENT onboarding step 1')" == 0 ]] || { fail "o1 相機已授權卻出現了第 1 步" "$(command grep onboarding "$STATUS" | tr '\n' ';')"; return 1; }
  poll 20 0.25 no_dock_icon $SP || { fail "o1 引導視窗開著：外殼出現 Dock 圖示" "$(dock_report $SP)"; return 1; }
  if ((locked)); then
    pass "o1 強制顯示引導：相機已授權 → 跳過第 1 步、第 2 步開始、引擎執行中、外殼沒有 Dock 圖示（$(dock_report $SP)）"
    skip "o1b 引導視窗在螢幕上" "（螢幕鎖定：CGWindowList 不更新視窗）"
  elif poll 40 0.25 onboarding_win_up $SP; then
    pass "o1 強制顯示引導：相機已授權 → 跳過第 1 步、第 2 步開始、引導視窗在螢幕上、引擎執行中、外殼沒有 Dock 圖示（$(dock_report $SP)）"
  else
    fail "o1 引導視窗沒有出現在螢幕上" "$(app_wins $SP | tr '\n' ';')"; return 1
  fi
}

# ---------- o2 ----------
case_o2() {
  local ep; ep=$(engine_pid)
  waitlog "^EVENT preview 1" "$STATUS" 80 || { fail "o2 第 2 步沒有要求預覽（引擎沒回 preview on）" "$(command grep preview "$STATUS" | tr '\n' ';')"; return 1; }
  poll 80 0.25 frames_advanced || { fail "o2 引導內嵌預覽沒有讀到畫面（preview_frame seq 沒遞增）" "$(command grep preview_frame "$STATUS" | tr '\n' ';')"; return 1; }
  [[ "$(st_count '^EVENT preview_window open')" == 0 ]] || { fail "o2 沒勾「顯示預覽」卻開了預覽視窗" "$(command grep preview_window "$STATUS" | tr '\n' ';')"; return 1; }
  [[ -n $ep ]] && [[ "$(engine_window_count $ep)" == 0 ]] \
    && pass "o2 引導內嵌預覽讀到真引擎的畫面（seq $(command grep '^EVENT preview_frame ' "$STATUS" | awk '{print $3}' | tr '\n' ' ')）、沒有獨立預覽視窗、引擎（pid $ep）擁有 0 個視窗" \
    || fail "o2 引擎擁有視窗（預覽應該只在外殼）" "pid=$ep $(app_wins ${ep:-0} | tr '\n' ';')"
}

# ---------- o3 ----------
case_o3() {
  ctl "onboarding next"   # 第 2 步主要按鈕＝開始倒數（rebg）
  waitlog "^EVENT onboarding step 3" "$STATUS" 240 || { fail "o3 拍背景：60 秒內沒進入第 3 步（倒數＋擷取沒完成）" "$(command grep -E 'onboarding|row1' "$STATUS" | tail -8 | tr '\n' ';')"; return 1; }
  local seen
  seen=$(command grep '^EVENT row1 倒數 ' "$STATUS" | command sed -n 's/^EVENT row1 倒數 \([0-9]\).*/\1/p' | uniq | tr '\n' ' ')
  seen=${seen% }
  [[ $seen == "5 4 3 2 1" ]] || { fail "o3 拍背景：倒數沒有 5→1" "看到的順序：${seen:-（沒有倒數）}"; return 1; }
  [[ -s $DATA/background.png ]] && is_live "$DATA/background.png" 2>/dev/null \
    && pass "o3 拍背景：下一步 → 倒數 $seen → 背景檔存好（是真實畫面）→ 進入第 3 步" \
    || fail "o3 拍背景：背景檔不存在或不是真實畫面" "$(ls -la "$DATA" 2>&1 | tr '\n' ';')"
}

# ---------- o4 ----------
case_o4() {
  # 影片的真手勢（hold 0.4）：引擎送 gone → 引導偵測。影片會循環，等久一點（上限 120 秒）。
  waitlog "^EVENT onboarding success" "$STATUS" 480 || { fail "o4 第 3 步：120 秒內影片的手勢沒有讓引導偵測到消失" "state=$(command grep '^EVENT state' "$STATUS" | tail -6 | tr '\n' ';') onboarding=$(command grep onboarding "$STATUS" | tr '\n' ';')"; return 1; }
  [[ "$(state_count gone)" -ge 1 ]] || { fail "o4 有 success 卻沒有引擎的 state gone 事件" "$(command grep '^EVENT state' "$STATUS" | tr '\n' ';')"; return 1; }
  [[ "$(st_count '^EVENT onboarding done')" == 0 ]] || { fail "o4 還沒按完成就出現 done"; return 1; }
  pass "o4 第 3 步：影片的真手勢（hold 0.4）→ 引擎 state gone → 引導 EVENT onboarding success（還沒按完成、沒有 done）"
}

# ---------- o5 ----------
case_o5() {
  local offs0; offs0=$(st_count '^EVENT preview 0')
  ctl "onboarding next"   # 完成
  waitlog "^EVENT onboarding done" "$STATUS" 40 || { fail "o5 按完成後沒有 EVENT onboarding done" "$(command grep onboarding "$STATUS" | tr '\n' ';')"; return 1; }
  waitlog "^EVENT onboarding close" "$STATUS" 40 || { fail "o5 完成後視窗沒有關閉" "$(command grep onboarding "$STATUS" | tr '\n' ';')"; return 1; }
  poll 40 0.25 off_events_above $offs0 || { fail "o5 引導結束後引擎沒有收到 preview off" "$(command grep preview "$STATUS" | tail -4 | tr '\n' ';')"; return 1; }
  no_dock_icon $SP || { fail "o5 完成後外殼出現 Dock 圖示" "$(dock_report $SP)"; return 1; }
  if ((locked)); then
    pass "o5 完成：EVENT onboarding done → close、引擎收到 preview off、外殼沒有 Dock 圖示"
    skip "o5b 引導視窗消失" "（螢幕鎖定：CGWindowList 不更新視窗）"
  elif poll 40 0.25 onboarding_win_gone $SP; then
    pass "o5 完成：EVENT onboarding done → close、視窗消失、引擎收到 preview off、外殼沒有 Dock 圖示"
  else
    fail "o5 完成後引導視窗還在螢幕上" "$(app_wins $SP | tr '\n' ';')"
  fi
}

# ---------- o6 ----------
case_o6() {
  ctl quit
  local t0=$EPOCHREALTIME
  wait_all_gone && pass "o6 結束：App 與包內引擎都消失、虛擬鏡頭鎖釋放（約 $(printf %.1f $(( EPOCHREALTIME - t0 )))s）" \
                || fail "o6 結束沒收乾淨" "App=$(app_pids | tr '\n' ' ') 引擎=$(engine_pids | tr '\n' ' ') 鎖=$(lock_state)"
}

# 前面一步失敗就不往下（後面都是連帶失敗）
case_o1 && case_o2 && case_o3 && case_o4 && case_o5
case_o6

echo "----"
finish "ALL PASS" "$FAILS FAIL"
