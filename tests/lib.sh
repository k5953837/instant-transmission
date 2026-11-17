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

# is_green <jpg>：整張平均色是不是綠色（g>120 且比 b、r 都高 60 以上）；平均色印到 stderr。
# 結束碼：0 綠色、1 不是綠色、2 讀不到圖（空檔／壞檔）——「不是綠色」要用 is_live，別用 `! is_green`（讀不到圖也會被當成真實畫面）。
is_green() {
  $PY -c "
import cv2,sys
f=cv2.imread(sys.argv[1])
if f is None: print('讀不到圖', sys.argv[1], file=sys.stderr); sys.exit(2)
b,g,r=f.reshape(-1,3).mean(0)
print('BGR mean',[round(b),round(g),round(r)], file=sys.stderr)
sys.exit(0 if (g>120 and g>b+60 and g>r+60) else 1)" "$1"
}
# is_live <jpg>：讀得到圖、而且不是綠色背景板（真實畫面）才回 0；平均色印到 stderr
is_live() { is_green "$1"; (( $? == 1 )); }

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

# ---------- 已安裝 App 的測試共用（e2e_app.sh、e2e_menu.sh）：呼叫端先設好 APP_BIN、ENGINE_PATH、BUNDLE_ID ----------
# bundle_running：任何路徑的同 bundle id App 正在執行（例如 build/瞬間移動.app）。只比對 APP_BIN 不夠：
# 下面的 System Events 操作是用行程名稱「瞬間移動」找 App，另一份在跑時會點到使用者的那一份（例如點它的「結束」）。
bundle_running() { [[ "$(osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null)" == true ]]; }
app_pids() { bundle_pids "$APP_BIN"; }
engine_pids() { bundle_pids "$ENGINE_PATH"; }
has_app() { [[ -n "$(app_pids)" ]]; }
no_app() { [[ -z "$(app_pids)" ]]; }
no_engine() { [[ -z "$(engine_pids)" ]]; }
lock_free() { ! vcam_locked; }

# 狀態檔（IT_TEST_STATUS，路徑放在 $STATUS）的查詢。charging（集氣中，手勢進度的閃動）不算狀態切換：它會在 live／gone 之間隨手勢進度冒出來
state_events() { count_lines -E "^EVENT state (vanishing|gone|returning|live)$" "$STATUS"; }
state_count() { count_lines "^EVENT state $1\$" "$STATUS"; }
last_state() { command grep -E '^EVENT state (vanishing|gone|returning|live)$' "$STATUS" | tail -1 | awk '{print $3}'; }
last_is() { [[ "$(last_state)" == "$1" ]]; }
count_above() { (( $(state_count "$1") > $2 )); }
# wait_last <state> <逾時秒>：等最後一個狀態事件變成 state
wait_last() { poll $(( $2 * 4 )) 0.25 last_is "$1"; }
# wait_count <state> <大於這個數> <逾時秒>：等某狀態事件的累計次數超過 base
wait_count() { poll $(( $3 * 4 )) 0.25 count_above "$1" "$2"; }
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
# menu_cancel：把選單列圖示的選單關掉（開著的選單會擋住 App 的結束事件）；選單本來就是關的也沒關係
menu_cancel() {
  osascript -e 'tell application "System Events" to tell process "瞬間移動" to perform action "AXCancel" of menu 1 of menu bar item 1 of menu bar 1' >/dev/null 2>&1
}

# front_pid：最前面程式的 unix pid（System Events）
front_pid() { osascript -e 'tell application "System Events" to get unix id of first process whose frontmost is true' 2>/dev/null; }
# front_is_ours：最前面的程式是 瞬間移動 外殼或它的包內引擎——「搶走焦點」的真正定義。
# 前景是別的程式（Finder、Slack、使用者剛好點的任何 App）都不算：不能要求前景「剛好還是 Finder」，使用者隨時可能自己切換。
front_is_ours() {
  local p
  p=$(front_pid)
  [[ -n $p ]] && { app_pids | command grep -qx -- "$p" || engine_pids | command grep -qx -- "$p"; }
}

# build_winlist <輸出路徑>：編 tests/winlist.swift（列出某 pid 的視窗：ID／layer／是否在螢幕上／是否與顯示器相交／範圍）
build_winlist() { swiftc -O tests/winlist.swift -o "$1" 2>"$1.err"; }
