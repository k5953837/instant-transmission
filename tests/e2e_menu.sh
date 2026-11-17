#!/bin/zsh
# 已安裝 App 的「選單」端到端測試：/Applications/瞬間移動.app 用 LaunchServices（open）真的啟動，
# 內建引擎用影片檔當鏡頭（--hold 999：手勢永遠不會觸發，畫面狀態只由選單操作決定），
# 用 System Events（AX）真的點選單列圖示裡的每個項目，再用 App 自己的輸出當證據：
# OBS Virtual Camera 讀回的畫面、狀態檔（IT_TEST_STATUS）、引擎行程與命令列、檔案、UserDefaults 測試網域。
# 用法：tests/e2e_menu.sh <reel.mp4>      （先跑 scripts/build_app.sh；測試期間不要用 OBS Virtual Camera）
# 環境變數：E2E_PLATE_BGR="b g r"  背景板顏色（預設綠色 "40 170 40"）；故意設成非綠色可看 m2／m3 變紅。
#           E2E_M3_WATCH=<檔案>  m3 改盯這個（必須是不會被重拍改掉的綠色 png）而不是真的 background.png，用來確認 m3 真的會因為「背景檔沒變」而紅。
# 案例：m1 停止／開始  m2 消失／出現  m3 重拍背景（倒數 5→1、背景檔換成真畫面）  m4 特效切換  m5 鏡頭切換（重啟引擎）
#       m6 顯示預覽（外殼的原生視窗：標題、畫面更新、引擎 0 視窗、無 Dock 圖示）  m6b 用視窗關閉鈕關預覽  m7 登入時啟動（LaunchAgent plist）  m8 --login 待命啟動  m9 結束
# 不碰真的資料夾（IT_DATA_DIR）、真的 UserDefaults 與 OBS Studio；登入項目 plist 只有在測試前不存在時才測，結束時（含被中斷）只刪「本測試自己建的」那一個。
# 螢幕鎖定時 AX 選單點擊仍然有效（實測），但 CGWindowList 不會更新「視窗被關掉」：m6／m6b 的視窗檢查與前景檢查會註明略過。
cd "${0:A:h}/.."
source tests/lib.sh
zmodload zsh/datetime   # $EPOCHREALTIME

REEL=${1:?用法：tests/e2e_menu.sh <reel.mp4>}
[[ -f $REEL ]] || { echo "找不到影片 $REEL"; exit 2; }
REEL=${REEL:A}
LOGIN_PLIST="$HOME/Library/LaunchAgents/local.instant-transmission.plist"
TEST_DOMAIN="local.instant-transmission.test"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/it-menu.XXXXXX")
DATA="$TMP/data"
STATUS="$TMP/status"
BG="$DATA/background.png"

# 選單操作（menu_click／menu_mark／menu_cameras／row1／row1_has／menu_has）與按鍵都在 lib.sh；等第一行文字變化用 wait_row1（狀態檔 EVENT row1）。

OWNED=0   # 事前檢查通過後才設 1：檢查沒過（使用者自己的 App／引擎在跑）時，清理絕不能去結束它們
LOGIN_PLIST_MINE=0   # m7 在「確認 plist 事前不存在」之後、點選單建立它之前設 1：只有本測試建的 plist，清理才會刪
cleanup() {
  ((OWNED)) || { rm -rf "$TMP"; return; }
  kill_owned_app
  # 登入項目 plist 是使用者真實設定的同一個路徑：只刪本測試自己建的（App 已先結束，不會再被它重建）
  ((LOGIN_PLIST_MINE)) && rm -f "$LOGIN_PLIST"
  defaults delete $TEST_DOMAIN 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP   # 被中斷（含關掉終端機的 HUP）時也要走 EXIT 的清理

# ---------- 事前檢查 ----------
preflight_app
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
  open -n --env "IT_DATA_DIR=$DATA" --env "IT_TEST_STATUS=$STATUS" --env IT_TEST_ONBOARDING=skip \
       --env "IT_ENGINE_ARGS=--video-file $TMP/reel.mp4 --crop $CROP --hold 999" "$APP" "${appargs[@]}"
}
phase_count() { count_lines "^PHASE $1" "$STATUS"; }
# wait_phase_above <階段> <大於這個數> <逾時秒>：狀態檔裡 PHASE <階段> 的累計行數超過 n
phase_above() { (( $(phase_count "$1") > $2 )); }
wait_phase_above() { poll $(( $3 * 4 )) 0.25 phase_above "$1" "$2"; }
has_engine() { [[ -n "$(engine_pid)" ]]; }
engine_cmd() { ps -o command= -p "$1" 2>/dev/null; }
# engine_changed_from <舊 pid>：現在有主引擎、而且不是舊的那一個（給 poll 用：不能把 $(engine_pid) 直接寫在 poll 的參數裡，那只會算一次）
engine_changed_from() { local p; p=$(engine_pid); [[ -n $p && $p != $1 ]]; }
# 測試網域裡的設定值（字串原樣、布林是 true／false、沒設過就空）。不用 `defaults read`：它會把非 ASCII 字元印成 \uXXXX。
default_of() { defaults export $TEST_DOMAIN - 2>/dev/null | plutil -extract "$1" raw -o - - 2>/dev/null; }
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
# 預覽視窗（原生，屬於外殼自己）：印出屬於 pid $1、在螢幕上、一般層級（layer 0）、寬 >= 300 的視窗數。
# 標題「瞬間移動 預覽」：有螢幕錄製權限時視窗標題讀得到，就一定要符合；沒有權限時系統不給別的程式的視窗標題（空的），只靠大小與層級判斷。
preview_windows() { app_wins "$1" | awk '$2 == 0 && $3 == 1 && $7 >= 300 && (NF < 9 || index($0, "瞬間移動 預覽"))' | wc -l | tr -d ' '; }
preview_win_up() { (( $(preview_windows "$1") > 0 )); }
preview_win_gone() { (( $(preview_windows "$1") == 0 )); }
# 引擎行程擁有的視窗總數（控制模式不開任何視窗，應該是 0）
engine_window_count() { app_wins "$1" | wc -l | tr -d ' '; }
# 預覽畫面在更新：狀態檔裡 EVENT preview_frame <seq>（每 15 幀記一次）至少兩筆、最後一筆的 seq 比第一筆大。
# frame_base 之後新增的才算（每次開預覽 seq 會重來，所以用「這次新增」的行數）。
frames_advanced() {
  command grep '^EVENT preview_frame ' "$STATUS" | tail -n +$(( FRAME_BASE + 1 )) | awk '{a[++i]=$3} END{exit !(i >= 2 && a[i] > a[1])}'
}
off_events_above() { (( $(count_lines "^EVENT preview 0" "$STATUS") > $1 )); }   # 引擎確認 preview off 的累計次數超過 n
window_closes_above() { (( $(count_lines "^EVENT preview_window close" "$STATUS") > $1 )); }   # 外殼記錄的預覽視窗關閉累計次數超過 n
# 用 AX 按預覽視窗的關閉鈕（等同使用者按左上角的紅色圓鈕）
click_preview_close() {
  osascript -e 'tell application "System Events" to tell process "瞬間移動" to click (first button of window "瞬間移動 預覽" whose subrole is "AXCloseButton")' >"$TMP/close.out" 2>&1
}

# ---------- m1 ----------
case_m1() {
  boot_app m1 || { fail "m1 停止／開始：App 沒進入執行中" "$(tail -3 "$STATUS" | tr '\n' ';')"; return; }
  menu_click 停止 || { fail "m1 停止／開始：點不到「停止」" "$(cat "$TMP/menu.err")"; return; }
  local ok=0
  poll 60 0.25 no_engine && poll 40 0.2 lock_free && wait_row1 待命 5 && row1_has 待命 && menu_has 開始 && ok=1
  ((ok)) || { fail "m1 停止" "引擎=$(engine_pids | tr '\n' ' ') 鎖=$(lock_state) 第一行=$(row1)"; return; }
  menu_click 開始 || { fail "m1 停止／開始：點不到「開始」" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  wait_phase_above running 1 30 && has_engine && wait_row1 輸出中 5 && row1_has 輸出中 && ok=1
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
  wait_count gone $base 10 && wait_row1 已消失 5 && row1_has 已消失 && menu_has 出現 && ok=1
  ((ok)) || { fail "m2 消失：沒有進入已消失" "最後狀態=$(last_state) 第一行=$(row1)"; return; }
  readback green "$TMP/m2a.jpg" 12 || { fail "m2 消失：讀回不是背景板" "$READBACK_WHY"; return; }
  local why1=$READBACK_WHY
  base=$(state_count live)
  menu_click 出現 || { fail "m2 消失／出現：點不到「出現」" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  wait_count live $base 10 && wait_row1 輸出中 5 && row1_has 輸出中 && menu_has 消失 && ok=1
  ((ok)) || { fail "m2 出現：沒有回到輸出中" "最後狀態=$(last_state) 第一行=$(row1)"; return; }
  readback live "$TMP/m2b.jpg" 12 \
    && pass "m2 消失／出現：消失 → 第一行「已消失」、項目變「出現」、讀回是背景板（$why1）；出現 → 讀回是真實畫面（$READBACK_WHY）" \
    || fail "m2 出現：讀回仍是背景板" "$READBACK_WHY"
}

# ---------- m3 ----------
# 倒數期間第一行是「倒數 n…」：外殼每次 refresh 都把第一行寫進狀態檔（EVENT row1），倒數結束後從點擊之後新增的行取出 n 的出現順序，應該剛好是 5 4 3 2 1。
# 沒有人輪詢 AX：不受輪詢間隔影響，也不會漏看到只出現一瞬間的數字。
countdown_done() { # 點擊後新增的 EVENT row1 裡出現過倒數、而且最後一行已經不是倒數
  local rows; rows=$(command grep '^EVENT row1 ' "$STATUS" | tail -n +$(( ROW1_BASE + 1 )))
  [[ $rows == *"倒數 "* && "$(tail -1 <<<"$rows")" != "EVENT row1 倒數"* ]]
}
# bg_changed：背景檔的內容與 mtime 都和事前不同
bg_changed() { [[ "$(shasum -a 1 < "$M3_WATCH")" != $M3_SHA0 && "$(stat -f %Fm "$M3_WATCH")" != $M3_MT0 ]]; }
# m3_settled：消失後讀回的畫面已經像新背景（與新背景的差 < 30），取到的圖放在 $TMP/m3.jpg
m3_settled() { grab "$TMP/m3.jpg" && (( $(mean_diff "$TMP/m3.jpg" "$BG") < 30 )); }
case_m3() {
  M3_WATCH="${E2E_M3_WATCH:-$BG}"   # 要盯的背景檔（預設是真的 <IT_DATA_DIR>/background.png）
  local seen r
  M3_SHA0=$(shasum -a 1 < "$M3_WATCH"); M3_MT0=$(stat -f %Fm "$M3_WATCH")
  is_green "$M3_WATCH" 2>/dev/null || { fail "m3 重拍背景：事前背景檔不是背景板（測試環境不對）"; return; }
  ROW1_BASE=$(count_lines "^EVENT row1 " "$STATUS")
  menu_click "重拍背景…" || { fail "m3 重拍背景：點不到「重拍背景…」" "$(cat "$TMP/menu.err")"; return; }
  poll 100 0.25 countdown_done   # 倒數 5 秒，上限 25 秒
  seen=$(command grep '^EVENT row1 ' "$STATUS" | tail -n +$(( ROW1_BASE + 1 )) | command sed -n 's/^EVENT row1 倒數 \([0-9]\).*/\1/p' | uniq | tr '\n' ' ')
  seen=${seen% }
  [[ $seen == "5 4 3 2 1" ]] || { fail "m3 重拍背景：倒數沒有 5→1" "看到的順序：${seen:-（沒有倒數）}"; return; }
  # 引擎收齊 20 張畫面、存檔、回 bg_saved 之後，背景檔才會換
  poll 60 0.25 bg_changed || { fail "m3 重拍背景：倒數完 15 秒內背景檔沒換（mtime／內容都沒變）" "倒數 $seen，$M3_WATCH"; return; }
  is_live "$M3_WATCH" 2>/dev/null || { fail "m3 重拍背景：背景檔換了但仍是背景板綠色或讀不到（沒有拍到即時畫面）"; return; }
  wait_row1 輸出中 5 && row1_has 輸出中 || { fail "m3 重拍背景：存好後第一行沒回到輸出中" "第一行=$(row1)"; return; }
  # 新背景生效：消失 → 讀回應該長得像新背景、不像原來的綠色板
  local base ok=0
  base=$(state_count gone)
  menu_click 消失 || { fail "m3 重拍背景：點不到「消失」" "$(cat "$TMP/menu.err")"; return; }
  wait_count gone $base 10 && ok=1
  ((ok)) || { fail "m3 重拍背景：消失沒有發生" "最後狀態=$(last_state)"; return; }
  poll 20 0.5 m3_settled   # 等畫面穩定成新背景；逾時就拿最後一張去比，下面的判斷會給出數字
  [[ -s $TMP/m3.jpg ]] || { fail "m3 重拍背景：讀不到虛擬鏡頭"; return; }
  local d_new d_plate
  d_new=$(mean_diff "$TMP/m3.jpg" "$BG"); d_plate=$(mean_diff "$TMP/m3.jpg" "$TMP/plate.png")
  # 與新背景的差要小、且比與舊綠色板的差小很多
  base=$(state_count live)
  menu_click 出現 && wait_count live $base 10   # 還原成出現狀態，後面的案例從 live 開始
  if (( d_new < 30 )) && (( d_new * 2 < d_plate )); then
    pass "m3 重拍背景：倒數 $seen、背景檔換成真畫面（不再是背景板）、消失後讀回 ≈ 新背景（與新背景差 $d_new、與舊背景板差 $d_plate）"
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
  out=$(menu_cameras) || { menu_cancel; fail "m5 鏡頭：讀不到「鏡頭」子選單" "$(cat "$TMP/menu.err")"; return; }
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
    && wait_phase_above running $runs 60 && wait_row1 輸出中 5 && row1_has 輸出中 && ok=1
  d1=$((EPOCHREALTIME - t0))
  ((ok)) || { fail "m5 鏡頭 ▸ $cam：引擎沒有帶 --camera-name 重啟" "pid $pid0→$pid1 命令列=$cmd defaults=$(default_of cameraName) running 次數 $runs→$(phase_count running) 第一行=$(row1)"; return; }
  t0=$EPOCHREALTIME
  menu_click 鏡頭 "$auto" || { fail "m5 鏡頭：點不到 鏡頭 ▸ 自動" "$(cat "$TMP/menu.err")"; return; }
  poll 120 0.25 engine_changed_from "$pid1"
  pid2=$(engine_pid); cmd=$(engine_cmd "$pid2")
  ok=0; runs=$((runs + 1))
  [[ -n $pid2 && $pid2 != $pid1 && $cmd != *"--camera-name"* && -z "$(default_of cameraName)" ]] \
    && wait_phase_above running $runs 60 && wait_row1 輸出中 5 && row1_has 輸出中 && ok=1
  ((ok)) && pass "m5 鏡頭：選「$cam」→ 引擎重啟（pid $pid0→$pid1）命令列帶 --camera-name；選「自動」→ 再重啟（→$pid2）不帶 --camera-name；每次都回到輸出中（重啟到輸出中約 $(printf %.0f $d1) 秒／$(printf %.0f $((EPOCHREALTIME - t0))) 秒）" \
         || fail "m5 鏡頭 ▸ 自動：引擎沒有不帶 --camera-name 重啟" "pid $pid1→$pid2 命令列=$cmd defaults=$(default_of cameraName) running 次數 $runs→$(phase_count running) 第一行=$(row1)"
}

# ---------- m6 ----------
# 預覽是外殼自己的原生視窗（標題「瞬間移動 預覽」，視窗屬於外殼行程）：引擎只把畫面寫進共享檔，行程裡一個視窗都沒有。
# 開：勾選 → 外殼視窗出現、畫面在更新（EVENT preview_frame 的 seq 遞增）、引擎沒有任何視窗、沒有 Dock 圖示、前景沒被搶走；
# 關：取消勾選 → 視窗消失、引擎確認 preview off；再開之後用視窗的關閉鈕關（m6b）→ 勾選自動取消、引擎收到 preview off。
case_m6() {
  local ep sp locked="" ok=0 m6_front_note="" fo
  screen_locked && locked=1
  ep=$(engine_pid); sp=$(app_pids | head -1)
  [[ -n $ep && -n $sp ]] || { fail "m6 顯示預覽：找不到引擎或外殼"; return; }
  ((locked)) || { finder_to_front || echo "NOTE m6：Finder 沒能成為最前面（使用者可能在操作別的程式），只檢查預覽視窗沒有讓前景變成外殼／引擎"; }
  preview_win_gone $sp || { fail "m6 顯示預覽：還沒打開就已經有預覽視窗"; return; }
  [[ "$(engine_window_count $ep)" == 0 ]] || { fail "m6 顯示預覽：打開之前引擎就擁有視窗" "$(app_wins $ep | tr '\n' ';')"; return; }
  FRAME_BASE=$(count_lines "^EVENT preview_frame " "$STATUS")
  menu_click 顯示預覽 || { fail "m6 顯示預覽：點不到「顯示預覽」" "$(cat "$TMP/menu.err")"; return; }
  waitlog "^EVENT preview 1" "$STATUS" 40 && waitlog "^EVENT preview_window open" "$STATUS" 40 \
    && [[ "$(menu_mark 顯示預覽)" == "✓" && "$(default_of preview)" == true ]] && ok=1
  ((ok)) || { fail "m6 顯示預覽（開）" "引擎確認=$(command grep -c '^EVENT preview 1' "$STATUS") 視窗事件=$(command grep -c '^EVENT preview_window open' "$STATUS") 勾選=$(menu_mark 顯示預覽) defaults=$(default_of preview)"; return; }
  # 視窗在螢幕上（螢幕鎖定時 CGWindowList 不可靠，只靠事件）
  if ! ((locked)); then
    poll 40 0.25 preview_win_up $sp || { fail "m6 顯示預覽（開）：外殼沒有「瞬間移動 預覽」視窗在螢幕上" "$(app_wins $sp | tr '\n' ';')"; return; }
  fi
  # 畫面在更新：seq 遞增（每 15 幀記一筆，約 1 秒一筆）
  poll 60 0.25 frames_advanced || { fail "m6 顯示預覽（開）：畫面沒有更新（preview_frame seq 沒遞增）" "seq=$(command grep '^EVENT preview_frame ' "$STATUS" | tail -n +$(( FRAME_BASE + 1 )) | awk '{print $3}' | tr '\n' ' ')"; return; }
  local seqs; seqs=$(command grep '^EVENT preview_frame ' "$STATUS" | tail -n +$(( FRAME_BASE + 1 )) | awk '{print $3}' | tr '\n' ' ')
  # 引擎一個視窗都沒有（不再有 OpenCV 視窗）
  [[ "$(engine_window_count $ep)" == 0 ]] || { fail "m6 顯示預覽（開）：引擎擁有視窗（預覽應該只在外殼）" "$(app_wins $ep | tr '\n' ';')"; return; }
  if ! ((locked)); then
    # 先等 1 秒再看前景：搶焦點是預覽視窗出現「之後」才可能發生的事，沒有可輪詢的條件（否則一開始就看會永遠通過）
    sleep 1
    # 「搶走焦點」＝前景變成 瞬間移動 外殼或它的引擎（預覽視窗用 orderFrontRegardless、不啟動 App）；前景是別的程式不算
    # front_is_ours：0 是我們的、1 不是、2 查不到前景——查不到不能當成「沒搶走」，當 FAIL
    front_is_ours; fo=$?
    ((fo == 2)) && { fail "m6 顯示預覽：查不到最前面的程式（lsappinfo 沒回 pid），無法判斷預覽視窗有沒有搶走前景"; return; }
    ((fo == 0)) && { fail "m6 顯示預覽：預覽視窗搶走了前景" "前景=$(front_app)"; return; }
    m6_front_note="；前景是 $(front_app)（不是外殼或引擎）"
  fi
  # 預覽視窗開著：外殼與引擎都不能在 Dock 出現圖示（外殼 LSUIElement＋.accessory；引擎不開視窗）
  poll 20 0.25 no_dock_icon $sp && engine_no_dock_icon $ep \
    || { fail "m6 顯示預覽（開）：Dock 出現了圖示（Foreground＝有圖示）" "$(dock_report $sp $ep)"; return; }
  menu_click 顯示預覽 || { fail "m6 顯示預覽：點不到「顯示預覽」（關）" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  waitlog "^EVENT preview 0" "$STATUS" 40 && [[ "$(menu_mark 顯示預覽)" == "-" && "$(default_of preview)" == false ]] && ok=1
  ((ok)) || { fail "m6 顯示預覽（關）" "引擎確認=$(command grep -c '^EVENT preview 0' "$STATUS") 勾選=$(menu_mark 顯示預覽) defaults=$(default_of preview)"; return; }
  waitlog "^EVENT preview_window close" "$STATUS" 40 || { fail "m6 顯示預覽（關）：外殼沒有記錄視窗關閉（EVENT preview_window close）"; return; }
  if ! ((locked)) && ! poll 20 0.25 preview_win_gone $sp; then fail "m6 顯示預覽（關）：視窗還在" "視窗數=$(preview_windows $sp)"; return; fi
  # 預覽關掉之後也一樣：沒有 Dock 圖示、引擎沒有視窗
  no_dock_icon $sp && engine_no_dock_icon $ep || { fail "m6 顯示預覽（關）：Dock 出現了圖示" "$(dock_report $sp $ep)"; return; }
  [[ "$(engine_window_count $ep)" == 0 ]] || { fail "m6 顯示預覽（關）：引擎擁有視窗" "$(app_wins $ep | tr '\n' ';')"; return; }
  pass "m6 顯示預覽：勾選 → 引擎確認 preview on、外殼（pid $sp）出現標題「瞬間移動 預覽」的視窗、畫面更新（seq $seqs）、引擎（pid $ep）擁有 0 個視窗、UserDefaults preview=true；取消 → 引擎確認 off、視窗消失、勾選取消、preview=false；開與關之後外殼與引擎都沒有 Dock 圖示（$(dock_report $sp $ep)）${m6_front_note}"
  # 鎖定時驗不到的兩項獨立成一行 SKIP（不算通過）：前景沒被外殼／引擎搶走、視窗真的在螢幕上與消失
  ((locked)) && skip "m6b 預覽視窗在螢幕上／消失／不搶 Finder 前景" "（螢幕鎖定：loginwindow 在最前面；CGWindowList 在鎖定時不更新視窗移除，無法判斷；解鎖後重跑）"
}

# ---------- m6b ----------
# 使用者按預覽視窗的關閉鈕（AX 點 AXCloseButton）：視窗關、「顯示預覽」自動取消勾選、引擎收到 preview off
case_m6b() {
  screen_locked && { skip "m6b 用視窗關閉鈕關預覽" "（螢幕鎖定：AX 找不到視窗）"; return; }
  local sp ep ok=0 offs0 closes0
  sp=$(app_pids | head -1); ep=$(engine_pid)
  offs0=$(count_lines "^EVENT preview 0" "$STATUS")
  closes0=$(count_lines "^EVENT preview_window close" "$STATUS")   # m6 已經記過一次 close：只算這次新增的，不然一開始就成立
  menu_click 顯示預覽 || { fail "m6b 預覽關閉鈕：點不到「顯示預覽」（開）" "$(cat "$TMP/menu.err")"; return; }
  poll 40 0.25 preview_win_up $sp || { fail "m6b 預覽關閉鈕：視窗沒出現" "$(app_wins $sp | tr '\n' ';')"; return; }
  click_preview_close || { fail "m6b 預覽關閉鈕：AX 按不到視窗的關閉鈕" "$(cat "$TMP/close.out")"; return; }
  poll 40 0.25 window_closes_above $closes0 \
    && poll 40 0.25 preview_win_gone $sp \
    && [[ "$(default_of preview)" == false && "$(menu_mark 顯示預覽)" == "-" ]] && ok=1
  ((ok)) || { fail "m6b 預覽關閉鈕：關了之後視窗還在、或勾選／設定沒取消" "視窗數=$(preview_windows $sp) 勾選=$(menu_mark 顯示預覽) defaults=$(default_of preview)"; return; }
  poll 40 0.25 off_events_above $offs0 \
    && no_dock_icon $sp && engine_no_dock_icon $ep \
    && pass "m6b 用視窗關閉鈕關預覽：視窗消失、勾選自動取消（preview=false）、引擎確認 preview off、沒有 Dock 圖示" \
    || fail "m6b 預覽關閉鈕：引擎沒有收到 preview off、或出現 Dock 圖示" "引擎確認 off 次數=$(count_lines '^EVENT preview 0' "$STATUS")（之前 $offs0） $(dock_report $sp $ep)"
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
  wait_all_gone || { fail "m8 待命啟動：前一個實例沒收乾淨"; return; }
  launch_app m8 --login
  poll 120 0.25 has_app && poll 120 0.25 menubar_ready || { fail "m8 待命啟動：App 沒起來"; return; }
  sleep 6   # 負面檢查（6 秒內都不該自己開始輸出），沒有可輪詢的條件，只能等
  # 下面的點擊用行程名稱找 App：自己開的實例必須還在，才不會點到別的同名 App
  has_app || { fail "m8 待命啟動：App 啟動後又自己結束了" "$(tail -3 "$STATUS" | tr '\n' ';')"; return; }
  local ok=0
  no_engine && lock_free && row1_has 待命 && menu_has 開始 && ok=1
  ((ok)) || { fail "m8 --login 啟動後 6 秒：不是待命" "引擎=$(engine_pids | tr '\n' ' ') 鎖=$(lock_state) 第一行=$(row1)"; return; }
  menu_click 開始 || { fail "m8 待命啟動：點不到「開始」" "$(cat "$TMP/menu.err")"; return; }
  ok=0
  wait_phase_above running 0 30 && has_engine && wait_row1 輸出中 5 && row1_has 輸出中 && ok=1
  ((ok)) && pass "m8 --login 待命啟動：6 秒後沒有引擎、虛擬鏡頭鎖空閒、第一行「待命中」；選單「開始」→ 引擎起來、輸出中" \
         || fail "m8 待命啟動：按開始後沒有輸出中" "第一行=$(row1) 引擎=$(engine_pid)"
}

# ---------- m9 ----------
case_m9() {
  has_app || { fail "m9 結束：沒有本測試開的 App 可結束（不去點別的同名 App 的「結束」）"; return; }
  menu_click 結束 || { fail "m9 結束：點不到「結束」" "$(cat "$TMP/menu.err")"; return; }
  local ok=0 t0=$EPOCHREALTIME
  wait_all_gone && ok=1
  ((ok)) && pass "m9 選單「結束」：App 與包內引擎都消失、虛擬鏡頭鎖釋放（約 $(printf %.1f $(( EPOCHREALTIME - t0 )))s）" \
         || fail "m9 選單「結束」" "App=$(app_pids | tr '\n' ' ') 引擎=$(engine_pids | tr '\n' ' ') 鎖=$(lock_state)"
}

# m1～m7（含 m6b）共用同一個 App 實例（照順序：每個案例接著上一個的狀態），m8 重開一個待命實例，m9 結束它。
# m1 起不來就整串跳過：後面全是連帶失敗，只會淹掉真正的原因。
case_m1
if has_app && has_engine; then
  case_m2; case_m3; case_m4; case_m5; case_m6; case_m6b; case_m7
else
  for c in m2 m3 m4 m5 m6 m6b m7; do fail "$c：前置失敗（m1 之後 App／引擎沒在跑）"; done
fi
case_m8; case_m9

echo "----"
finish "ALL PASS" "$FAILS FAIL"
