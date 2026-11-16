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

# is_green <jpg>：整張平均色是不是綠色（g>120 且比 b、r 都高 60 以上）；平均色印到 stderr
is_green() {
  $PY -c "
import cv2,sys
f=cv2.imread(sys.argv[1]); b,g,r=f.reshape(-1,3).mean(0)
print('BGR mean',[round(b),round(g),round(r)], file=sys.stderr)
sys.exit(0 if (g>120 and g>b+60 and g>r+60) else 1)" "$1"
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
# finish <全過時印的字> <有失敗時印的字>：印結論並以對應的結束碼離開
finish() {
  if ((FAILS == 0)); then echo "$1"; else echo "$2"; exit 1; fi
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
