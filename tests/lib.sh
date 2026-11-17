# 測試共用函式。用法：先 cd 到專案根目錄，再 `source "${0:A:h}/lib.sh"`（zsh）。
PY=${PY:-.venv/bin/python}
CROP=267,920,986,587   # 原片裡 webcam 視窗的裁切區（x,y,w,h）

# grab <out.jpg>：從 OBS Virtual Camera 讀回一張畫面
grab() {
  timeout -s KILL 12 ffmpeg -hide_banner -loglevel error -f avfoundation -framerate 60 -video_size 1920x1080 \
    -pixel_format uyvy422 -i "OBS Virtual Camera" -frames:v 1 -update 1 -y "$1"
}

# mkbg <png> [b g r]：做一張 1280x720 的純色背景板（預設綠色）
mkbg() {
  $PY -c "import cv2,numpy as np,sys;b=np.zeros((720,1280,3),np.uint8);b[:]=tuple(int(v) for v in sys.argv[2:5]);cv2.imwrite(sys.argv[1],b)" \
    "$1" ${2:-40} ${3:-170} ${4:-40}
}

# LIVE_STD_MIN：真實畫面的最小「亮度（灰階）標準差」（0～255 尺度），在縮成 64x36（INTER_AREA）的圖上算。
# 用灰階算，不是把 BGR 三個通道攤平一起算：後者純色板（例如全洋紅）因為通道之間數值差很大，標準差也很高，會被誤當成有紋理的真實畫面。
# 縮圖（省掉整張 1080p 的運算）會平均掉高頻雜訊，所以標準差比原尺寸低。實測（本機，64x36 灰階）：影片真實畫面 46～69、
# 對比壓到 30% 約 14、壓到 15% 約 7、漸層加邊緣的合成圖 45；純色板／全黑 0、黑畫面加感光雜訊 0.1、全隨機雜訊 2.5（縮圖平均掉了）。
# 5 落在「近乎單色」（≤ 3）與「對比很低的真實畫面」（≥ 7）之間。要調就改這一個地方。
LIVE_STD_MIN=5
# OBS_PLACEHOLDER_MAD_MAX：跟「OBS 待機圖」參考圖的平均絕對差（64x36、BGR 三通道、0～255 尺度）低於它，就當成是待機圖（結束碼 5）。
# 沒有引擎在餵虛擬鏡頭時，OBS Virtual Camera 會輸出自己的待機圖（深藍底、OBS 標誌、劃叉鏡頭圖示）；它的亮度標準差約 24.7，
# 會被 LIVE_STD_MIN 誤判成有紋理的真實畫面，所以要另外用參考圖比對。參考圖＝tests/fixtures/obs_placeholder_64x36.png（沒有引擎時用 grab 讀回、縮成 64x36）。
# 實測（本機）：新讀回的待機圖 vs 參考圖 0.0；另一次（/tmp 舊檔）0.0；待機圖重新壓成 JPEG q30／q60 約 0.9／0.7；
# 影片真實畫面（708 幀、每 35 幀取樣）最小 68.4、最大 103.4。門檻 10 離兩邊都有一個數量級的餘裕。重拍參考圖時要在沒有引擎、OBS Studio 沒開的情況下抓。
OBS_PLACEHOLDER_MAD_MAX=10
# 參考圖是第三方（OBS）的畫面：升級 OBS 後若待機圖變了，要在「沒有引擎在跑、OBS Studio 沒開」時用 grab 重拍、縮成 64x36 存回 fixtures/；
# 自我檢查：is_green 對參考圖本身應回 5（見 placeholder_selfcheck）。
OBS_PLACEHOLDER=${OBS_PLACEHOLDER:-${${(%):-%x}:A:h}/fixtures/obs_placeholder_64x36.png}
# is_green <jpg>：整張平均色是不是綠色（g>120 且比 b、r 都高 60 以上）；平均色（不是綠色時再加亮度標準差）印到 stderr。
# 先縮成 64x36 再算，亮度標準差只在「不是綠色」時才算。
# 結束碼：0 綠色；2 讀不到圖（空檔／壞檔）或讀不到 OBS 待機圖參考圖（$OBS_PLACEHOLDER，大聲失敗、不默默放行）；
#         3 讀得到、不是綠色、不是 OBS 待機圖、而且有紋理（標準差 > LIVE_STD_MIN，真實畫面）；
#         4 讀得到、不是綠色、但近乎單色（黑畫面／其他純色板）；
#         5 跟 OBS 待機圖參考圖幾乎一樣（平均絕對差 < OBS_PLACEHOLDER_MAD_MAX；沒有引擎在輸出）；
#         1 保留給 Python 自己出錯（例外、cv2 缺少…），不代表任何畫面判斷。
# 「是真實畫面」要用 is_live（只認結束碼 3），別用 `! is_green`（讀不到圖、單色或 OBS 待機圖也會被當成真實畫面）。
is_green() {
  $PY -c "
import cv2,sys,numpy as np
f=cv2.imread(sys.argv[1])
if f is None: print('讀不到圖', sys.argv[1], file=sys.stderr); sys.exit(2)
ref=cv2.imread(sys.argv[3])
if ref is None or ref.shape!=(36,64,3): print('讀不到 OBS 待機圖參考圖（要 64x36）', sys.argv[3], file=sys.stderr); sys.exit(2)
s=cv2.resize(f,(64,36),interpolation=cv2.INTER_AREA)
b,g,r=s.reshape(-1,3).mean(0)
mean=[round(b),round(g),round(r)]
if g>120 and g>b+60 and g>r+60: print('BGR mean',mean, file=sys.stderr); sys.exit(0)
mad=float(np.abs(s.astype(np.float32)-ref.astype(np.float32)).mean())
if mad<float(sys.argv[4]): print('BGR mean',mean,'跟 OBS 待機圖的平均絕對差',round(mad,1),'→ OBS 待機圖（沒有引擎在輸出）', file=sys.stderr); sys.exit(5)
sd=float(cv2.cvtColor(s,cv2.COLOR_BGR2GRAY).std())  # 亮度的空間變化；純色板為 0
print('BGR mean',mean,'luma std',round(sd,1), file=sys.stderr)
if sd<=float(sys.argv[2]): print('近乎單色（黑畫面／純色板？）', file=sys.stderr); sys.exit(4)
sys.exit(3)" "$1" "$LIVE_STD_MIN" "$OBS_PLACEHOLDER" "$OBS_PLACEHOLDER_MAD_MAX"
}
# is_live <jpg>：讀得到圖、不是綠色背景板、不是 OBS 待機圖、而且有紋理（真實畫面）才回 0（只認 is_green 的結束碼 3）；平均色與標準差印到 stderr
is_live() { is_green "$1"; (( $? == 3 )); }

# placeholder_selfcheck：參考圖自己要被認成 OBS 待機圖（結束碼 5）；不是就代表參考圖或判斷壞了，所有「真實畫面」檢查都不可信。
placeholder_selfcheck() { is_green "$OBS_PLACEHOLDER" 2>/dev/null; (( $? == 5 )); }

# readback <green|live> <out.jpg> <次數> [讀圖指令…]：讀回畫面直到是（green）或不是（live）背景板綠色；每次間隔 0.5 秒（最後一次之後不睡）。
# 讀圖指令預設 grab（最後一個參數會是 <out.jpg>），可換成 `grab_stable live` 這類。判斷的說明（平均色與標準差）放在 $READBACK_WHY。
# 結束碼：0 符合；1 讀得到圖但不符合；2 最後一次連圖都沒讀到（讀圖指令失敗）。
# is_green 讀不到圖時回 2：不能把「讀不到」當成 live（真實畫面）；回 5 時 $READBACK_WHY 會寫「OBS 待機圖（沒有引擎在輸出）」。
readback() {
  local kind=$1 out=$2 tries=$3 i why rc=2 irc want=3
  [[ $kind == green ]] && want=0   # is_green 的結束碼：0 綠色、3 真實畫面
  local -a grabber=(grab)
  (( $# > 3 )) && grabber=("${@:4}")
  for ((i = 0; i < tries; i++)); do
    if "${grabber[@]}" "$out"; then
      why=$(is_green "$out" 2>&1); irc=$?
      (( irc == want )) && { READBACK_WHY=$why; return 0; }
      rc=1
    else
      why="讀不到虛擬鏡頭"; rc=2
    fi
    (( i + 1 < tries )) && sleep 0.5
  done
  READBACK_WHY=${why:-讀不到畫面}
  return $rc
}

# poll <tries> <sleep> <cmd...>：最多執行 tries 次 cmd（每次之間睡 sleep 秒），成功回 0、全失敗回 1。
# 所有「等到某條件」的測試等待都建立在這一個原語上。
poll() {
  local n=$1 s=$2 i
  shift 2
  for ((i = 0; i < n; i++)); do
    "$@" && return 0
    sleep $s
  done
  return 1
}

# waitlog <pattern> <file> <tries> [sleep]：每 sleep 秒（預設 0.25）看一次 file 有沒有 pattern，找到回 0、逾時回 1
waitlog() { poll $3 ${4:-0.25} command grep -q -- "$1" "$2"; }

# pass／fail／finish：zsh 測試腳本共用的結果統計（FAILS 是失敗計數）
FAILS=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1${2:+ — $2}"; FAILS=$((FAILS + 1)); }
# skip <名稱> [原因]：這個案例在目前環境下驗不到（不是通過也不是失敗），只計入 SKIPS 並在 finish 的結論後面列出數量
SKIPS=0
skip() { echo "SKIP $1${2:+ — $2}"; SKIPS=$((SKIPS + 1)); }
# finish <全過時印的字> <有失敗時印的字>：印結論並以對應的結束碼離開（有略過的案例時，全過的結論後面附上略過數）
finish() {
  local note=""
  ((SKIPS)) && note="（$SKIPS SKIP）"
  if ((FAILS == 0)); then echo "$1$note"; else echo "$2$note"; exit 1; fi
}

# 虛擬鏡頭子程序的鎖檔路徑：從 vcam_worker.py 讀，不另外寫死（路徑改了這裡跟著變，不會變成「永遠沒人用」）。
VCAM_LOCK=$(command sed -n 's/^VCAM_LOCK = "\(.*\)"$/\1/p' vcam_worker.py)
[[ -n $VCAM_LOCK ]] || { echo "tests/lib.sh：讀不到 vcam_worker.py 的 VCAM_LOCK（要在專案根目錄 source）" >&2; exit 2; }

# vcam_locked：虛擬鏡頭子程序的 flock 目前是否被持有（持有＝有引擎正在輸出）。拿得到鎖＝沒人用，回 1。
vcam_locked() {
  $PY -c "
import fcntl,os,sys
fd=os.open(sys.argv[1],os.O_RDWR|os.O_CREAT,0o644)
try: fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
except OSError: sys.exit(0)
fcntl.flock(fd,fcntl.LOCK_UN); os.close(fd)  # 立刻放掉：別等直譯器收尾，免得撞上正在啟動的引擎（它們用 LOCK_NB 不重試）
sys.exit(1)" "$VCAM_LOCK"
}

# leaked_sem <log>：引擎結束後 log 裡有沒有 resource_tracker 的 "leaked semaphore" 警告（有＝回 0）。
# 警告是 resource_tracker 子程序在引擎結束「之後」讀到 EOF 才寫的，`wait` 引擎一回來就 grep 會偶爾漏抓（誤判 PASS），先等一下。
leaked_sem() { sleep 0.5; command grep -q "leaked semaphore" "$1"; }

# count_lines [-E] <pattern> <file>：file 裡符合 pattern 的行數（沒有檔案或沒有符合都印 0）
count_lines() { local n opt=--; [[ $1 == -E ]] && { opt=-E; shift; }; n=$(command grep -c $opt "$1" "$2" 2>/dev/null); echo ${n:-0}; }

# bundle_pids <執行檔路徑前綴>：命令列含該路徑的行程 pid（pgrep -f 比對整條命令列，含 multiprocessing 子程序）
bundle_pids() { pgrep -f -- "$1" 2>/dev/null || true; }

# ---------- 已安裝 App 的測試共用（e2e_app.sh、e2e_menu.sh、shots_ui.sh）：呼叫端要先設好 $TMP（暫存資料夾）----------
BUNDLE_ID=${BUNDLE_ID:-local.instant-transmission}
APP=${APP:-/Applications/瞬間移動.app}
APP_BIN=${APP_BIN:-$APP/Contents/MacOS/瞬間移動}
ENGINE_PATH=${ENGINE_PATH:-$APP/Contents/Resources/engine/engine}
# 測試用 UserDefaults 網域（設了 IT_DATA_DIR 外殼就改用它；onboardingDone、顯示預覽、鏡頭／特效設定會留在裡面）。每次啟動前、清理時都要清掉：reset_test_defaults。
TEST_DOMAIN="local.instant-transmission.test"
reset_test_defaults() { defaults delete $TEST_DOMAIN 2>/dev/null; return 0; }
# bundle_running：任何路徑的同 bundle id App 正在執行（例如 build/瞬間移動.app）。只比對 APP_BIN 不夠：
# 下面的 System Events 操作是用行程名稱「瞬間移動」找 App，另一份在跑時會點到使用者的那一份（例如點它的「結束」）。
bundle_running() { [[ "$(osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null)" == true ]]; }
app_pids() { bundle_pids "$APP_BIN"; }
engine_pids() { bundle_pids "$ENGINE_PATH"; }
# engine_pid：主引擎（控制模式；不含 multiprocessing 子程序）。e2e_menu／e2e_onboarding 共用——之前只定義在 e2e_menu.sh，e2e_onboarding.sh 呼叫時是空的
engine_pid() { pgrep -f -- "^$ENGINE_PATH --control" | head -1; }
has_app() { [[ -n "$(app_pids)" ]]; }
no_app() { [[ -z "$(app_pids)" ]]; }
no_engine() { [[ -z "$(engine_pids)" ]]; }
lock_free() { ! vcam_locked; }
lock_state() { vcam_locked && echo 持有 || echo 空閒; }   # 給失敗訊息用
# all_gone：App、包內引擎都消失、虛擬鏡頭鎖也釋放。wait_all_gone [次數]：每 0.2 秒看一次（預設 100 次＝20 秒）
all_gone() { no_app && no_engine && lock_free; }
wait_all_gone() { poll ${1:-100} 0.2 all_gone; }

# preflight_app：跑測試前的共用事前檢查，任何一項不過就印原因、以結束碼 2 離開（呼叫端要在這之後才設「清理可以結束 App」的記號）。
# 不含各腳本自己的額外檢查（e2e_menu 的登入項目 plist、shots_ui 的螢幕錄製權限…）。
preflight_app() {
  [[ -d $APP ]] || { echo "沒有安裝 $APP，先跑 scripts/build_app.sh"; exit 2; }
  [[ -z "$(app_pids)" ]] || { echo "$APP 已經在執行，先結束它再測"; exit 2; }
  bundle_running && { echo "有另一份 瞬間移動（$BUNDLE_ID，例如 build/ 裡的）正在執行，先結束它再測"; exit 2; }
  [[ -z "$(engine_pids)" ]] || { echo "已有包內引擎行程在跑，先處理再測"; exit 2; }
  vcam_locked && { echo "OBS Virtual Camera 正被別的程式使用，先關掉再測"; exit 2; }
  # 測試沒設 IT_TEST_CONTROL 時，外殼啟動會真的請 OBS Studio 結束：別替使用者關掉正在錄影／直播的 OBS
  [[ "$(osascript -e 'application id "com.obsproject.obs-studio" is running' 2>/dev/null)" == true ]] \
    && { echo "OBS Studio 正在執行（App 啟動時會請它結束），先自己關掉再測"; exit 2; }
  placeholder_selfcheck || { echo "OBS 待機圖參考圖（$OBS_PLACEHOLDER）沒被認成待機圖：參考圖或 is_green 壞了，真實畫面檢查不可信"; exit 2; }
  return 0
}
# kill_owned_app：清理用。只能在 preflight_app 通過之後呼叫（保證測試開始時沒有任何實例，現在剩下的都是本測試開的，--kill 才不會收到使用者的）
kill_owned_app() {
  has_app && menu_cancel   # 選單若還開著，quit 的 Apple Event 會被擋住
  scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" --kill >/dev/null 2>&1
  [[ -n "$(engine_pids)" ]] && engine_pids | xargs kill -9 2>/dev/null
  return 0
}

# 狀態檔（IT_TEST_STATUS，路徑放在 $STATUS）的查詢。charging（集氣中，手勢進度的閃動）不算狀態切換：它會在 live／gone 之間隨手勢進度冒出來
state_events() { count_lines -E "^EVENT state (vanishing|gone|returning|live)$" "$STATUS"; }
state_count() { count_lines "^EVENT state $1\$" "$STATUS"; }
last_state() { command grep -E '^EVENT state (vanishing|gone|returning|live)$' "$STATUS" | tail -1 | awk '{print $3}'; }
last_is() { [[ "$(last_state)" == "$1" ]]; }
count_above() { (( $(state_count "$1") > $2 )); }
# 第一行狀態文字（外殼每次 refresh 寫一行 EVENT row1 <文字>）：用狀態檔等待，不必輪詢 AX
last_row1() { command grep '^EVENT row1 ' "$STATUS" | tail -1 | cut -c12-; }
row1_event_has() { [[ "$(last_row1)" == "$1"* ]]; }
# wait_row1 <文字開頭> <逾時秒>：等最後一個 EVENT row1 以這個開頭
wait_row1() { poll $(( $2 * 4 )) 0.25 row1_event_has "$1"; }
# wait_last <state> <逾時秒>：等最後一個狀態事件變成 state
wait_last() { poll $(( $2 * 4 )) 0.25 last_is "$1"; }
# wait_count <state> <大於這個數> <逾時秒>：等某狀態事件的累計次數超過 base
wait_count() { poll $(( $3 * 4 )) 0.25 count_above "$1" "$2"; }
# off_events_above <n>：引擎確認 preview off（EVENT preview 0）的累計次數超過 n
off_events_above() { (( $(count_lines "^EVENT preview 0" "$STATUS") > $1 )); }
# frames_advanced [base]：預覽畫面在更新——狀態檔裡 EVENT preview_frame <seq>（每 15 幀記一次）至少兩筆、最後一筆的 seq 比第一筆大。
# base 是「之前已有的 preview_frame 行數」，只算它之後新增的（每次開預覽 seq 會重來）；沒給就算全部。
frames_advanced() { command grep '^EVENT preview_frame ' "$STATUS" | tail -n +$(( ${1:-0} + 1 )) | awk '{a[++i]=$3} END{exit !(i >= 2 && a[i] > a[1])}'; }
# grab_stable <want> <out.jpg>：讀回一張，且讀回前後狀態沒有變動、最後狀態就是 want 才算數（回 0）
grab_stable() {
  local n0 n1
  n0=$(state_events)
  grab "$2" || return 1
  n1=$(state_events)
  [[ $n0 == $n1 && "$(last_state)" == "$1" ]]
}

# System Events：選單列圖示、前景程式、螢幕鎖定
menubar_items() {
  osascript -e 'tell application "System Events" to tell process "瞬間移動" to count of menu bar items of menu bar 1' 2>/dev/null
}
menubar_ready() { local n; n=$(menubar_items); (( ${n:-0} >= 1 )); }
front_app() { osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>/dev/null; }
screen_locked() { ioreg -n Root -d1 -a | plutil -p - 2>/dev/null | command grep -q '"CGSSessionScreenIsLocked" => true'; }
finder_front() { [[ "$(front_app)" == Finder ]]; }
# ---------- 視窗（CGWindowList；呼叫端先 build_winlist，並把編出來的路徑放進 $WINLIST）----------
# app_wins <pid> [標題片段]：每行 id layer onscreen ondisplay x y w h 標題（細節見 tests/winlist.swift；標題在最後、可能含空白）
app_wins() { "$WINLIST" "$@"; }
# _win_where menu|hud <pid>：印出第一個符合的視窗行（都要在螢幕上且與顯示器相交；選單＝layer >= 100，HUD＝layer 25 且寬 >= 200）；沒有就回 1
_win_where() {
  app_wins "$2" | awk -v kind="$1" '$3 == 1 && $4 == 1 && (kind == "menu" ? $2 >= 100 : ($2 == 25 && $7 >= 200)) {print; found = 1; exit} END {exit !found}'
}
menu_win() { _win_where menu "$1"; }
hud_win() { _win_where hud "$1"; }
hud_up() { hud_win "$1" >/dev/null; }
menu_win_up() { menu_win "$1" >/dev/null; }
no_menu_win() { ! menu_win "$1" >/dev/null; }
# win_count <pid> <最小寬> <標題片段>：屬於 pid、在螢幕上、一般層級（layer 0）、寬 >= 最小寬的視窗數。
# 有螢幕錄製權限時標題讀得到，就一定要含「標題片段」；沒權限時系統不給別的程式的視窗標題（空的、NF < 9），只靠大小與層級判斷。
win_count() { app_wins "$1" | awk -v minw="$2" -v title="$3" '$2 == 0 && $3 == 1 && $7 >= minw && (NF < 9 || index($0, title))' | wc -l | tr -d ' '; }
# engine_window_count <引擎 pid>：引擎行程擁有的視窗總數（控制模式不開任何視窗，應該是 0）
engine_window_count() { app_wins "$1" | wc -l | tr -d ' '; }

# menu_cancel：把選單關掉（開著的選單會擋住 App 的結束事件）；選單本來就是關的也沒關係。兩種選單都要處理：
#   1. 選單列圖示的選單：AX 的 AXCancel。
#   2. ⌃⌥⌘M（popUp）叫出來的選單：AXCancel 關不掉，要送 Esc（鍵盤事件會交給正在追蹤的選單，前景是誰都一樣）。
#      只有「App 的選單視窗確實還在螢幕上」才送：選單本來就關著時，Esc 會送給使用者正在用的程式。
#      沒有 $WINLIST（沒編 winlist）、螢幕鎖定（CGWindowList 不更新）時略過這一步。
menu_cancel() {
  osascript -e 'tell application "System Events" to tell process "瞬間移動" to perform action "AXCancel" of menu 1 of menu bar item 1 of menu bar 1' >/dev/null 2>&1
  local p
  p=$(app_pids | head -1)
  [[ -n $p && -x "${WINLIST:-}" ]] || return 0
  screen_locked && return 0
  poll 3 0.1 no_menu_win $p && return 0   # AXCancel 剛關掉的選單，視窗要一點時間才會從螢幕上消失
  osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1
  poll 10 0.1 no_menu_win $p
}

# front_pid：最前面程式的 unix pid（lsappinfo；螢幕鎖定時是 loginwindow）；查不到印空字串
front_pid() { lsappinfo info -only pid "$(lsappinfo front 2>/dev/null)" 2>/dev/null | command sed -n 's/^"pid"=\([0-9]*\)$/\1/p'; }
# front_is_ours：最前面的程式是 瞬間移動 外殼或它的包內引擎——「搶走焦點」的真正定義。
# 前景是別的程式（Finder、Slack、使用者剛好點的任何 App）都不算：不能要求前景「剛好還是 Finder」，使用者隨時可能自己切換。
# 結束碼：0 是我們的；1 不是（前景是別的程式）；2 查不到前景（未知）。
# 未知不等於「不是我們的」：呼叫端要把 2 當 FAIL（或明確 SKIP 並註明），不能用 `if front_is_ours` 把它混進「沒搶走焦點」。
front_is_ours() {
  local p i
  for i in 1 2 3 4 5; do   # 查不到就重試一下（約 1 秒），再放棄
    p=$(front_pid)
    [[ -n $p ]] && break
    sleep 0.2
  done
  [[ -n $p ]] || return 2
  if app_pids | command grep -qx -- "$p" || engine_pids | command grep -qx -- "$p"; then return 0; fi
  return 1
}

# app_type <pid>：LaunchServices 對這個行程的 ApplicationType（Foreground＝一般 App，Dock 會有圖示；UIElement／BackgroundOnly＝沒有 Dock 圖示）。
# LaunchServices 還不認得這個行程（例如引擎還沒開過任何視窗）時印空字串。
app_type() { lsappinfo info -only ApplicationType -app "$1" 2>/dev/null | command sed -n 's/^"ApplicationType"="\(.*\)"$/\1/p'; }
# no_dock_icon <pid>：這個行程已被 LaunchServices 認得、而且不是一般（Foreground）App——也就是 Dock 不會有它的圖示。
# 要求「認得」是為了不讓「查不到」被當成通過（引擎還沒被 LaunchServices 登記時 app_type 是空字串，所以呼叫端用 poll 等它）。控制模式的引擎不開 OpenCV 視窗，不會被設成 Foreground。
no_dock_icon() { local t; t=$(app_type "$1"); [[ $t == UIElement || $t == BackgroundOnly ]]; }
# engine_no_dock_icon <引擎 pid>：控制模式的引擎從不開視窗，所以不會向 LaunchServices 登記（app_type 是空字串、headless）。
# 沒登記的行程不可能有 Dock 圖示，所以空字串算通過；只要被登記成 Foreground（有圖示）就不通過。外殼是登記過的 App，仍用嚴格的 no_dock_icon。
engine_no_dock_icon() { local t; t=$(app_type "$1"); [[ $t != Foreground ]]; }
# dock_report <pid>…：印出「pid=類型」給失敗訊息用
dock_report() { local p; for p in "$@"; do printf 'pid %s=%s ' "$p" "$(app_type "$p")"; done; }

# build_winlist <輸出路徑>：編 tests/winlist.swift（列出某 pid 的視窗：ID／layer／是否在螢幕上／是否與顯示器相交／範圍；`--items` 列選單列圖示視窗）
build_winlist() { swiftc -O tests/winlist.swift -o "$1" 2>"$1.err"; }

# ---------- 選單與鍵盤（System Events：只動「瞬間移動」行程；呼叫端要設好 $TMP）----------
# menu_click <項目…>：打開選單、依序點路徑上的項目（中間的是子選單）。失敗時把選單關掉（開著的選單會擋住 App 的結束事件）並回非 0，stderr 留在 $TMP/menu.err
menu_click() {
  osascript - "$@" >/dev/null 2>"$TMP/menu.err" <<'OSA' && return 0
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
  menu_cancel
  return 1
}
# menu_mark <項目…>：讀路徑最後一個項目的勾選記號（✓ 或 -；項目不存在就失敗、印空字串）。選單關著也讀得到（外殼每次狀態改變都會更新項目）。
menu_mark() {
  osascript - "$@" 2>/dev/null <<'OSA'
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
}
# menu_cameras：列出「鏡頭」子選單的項目名稱（每行一個，跳過分隔線）。要打開選單才會重建清單。
menu_cameras() {
  osascript - 2>"$TMP/menu.err" <<'OSA'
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
}
# 第一行狀態（選單項目 1 的名稱）；選單關著也讀得到。等它變化用 wait_row1（狀態檔），這個留給最後的斷言
row1() {
  osascript -e 'tell application "System Events" to tell process "瞬間移動" to get name of menu item 1 of menu 1 of menu bar item 1 of menu bar 1' 2>/dev/null
}
row1_has() { [[ "$(row1)" == "$1"* ]]; }
menu_has() { # 主選單有沒有這個名稱的項目（例如「開始」「停止」「消失」「出現」）
  [[ "$(osascript -e "tell application \"System Events\" to tell process \"瞬間移動\" to exists menu item \"$1\" of menu 1 of menu bar item 1 of menu bar 1" 2>/dev/null)" == true ]]
}
# chord <key code>：按 ⌃⌥⌘ + 該鍵（T＝17、M＝46）；key_esc：按 Esc（正在追蹤的選單會收起來）
chord() { osascript -e "tell application \"System Events\" to key code $1 using {control down, option down, command down}"; }
key_esc() { osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1; }
# finder_to_front：把 Finder 放到最前面並等它真的到前景（回 0 才算成功）
finder_to_front() {
  osascript -e 'tell application "Finder" to activate' >/dev/null 2>&1
  poll 20 0.1 finder_front
}
# popup_count／popup_above <n>：狀態檔裡 EVENT popup（⌃⌥⌘M 叫出選單）的累計數／是否超過 n
popup_count() { count_lines "^EVENT popup" "$STATUS"; }
popup_above() { (( $(popup_count) > $1 )); }
# open_popup_menu <pid>：按 ⌃⌥⌘M 叫出選單，等 EVENT popup 與螢幕上的選單視窗。結束碼：0 成功；2 按鍵送不出去（原因在 $TMP/chord.err）；
# 3 按了但 5 秒內沒有 EVENT popup；4 有 EVENT popup 但螢幕上沒有選單視窗。
open_popup_menu() {
  local base; base=$(popup_count)
  chord 46 2>"$TMP/chord.err" >/dev/null || return 2
  poll 20 0.25 popup_above $base || return 3
  poll 20 0.25 menu_win_up $1 || return 4
}
