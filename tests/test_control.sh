#!/bin/zsh
# 控制協定端到端：真引擎（影片檔當鏡頭）+ protocol_check，另加 OBS Virtual Camera 讀回與 vcam_busy。
# 用法：./tests/test_control.sh [reel.mp4]
cd "${0:A:h}/.."
REEL=${1:-reel.mp4}
CROP=267,920,986,587
PY=.venv/bin/python
TMP=$(mktemp -d)
PIDS=()
cleanup() { for p in $PIDS; do kill -9 $p 2>/dev/null; done; exec 3>&- 2>/dev/null; rm -rf $TMP; }
trap cleanup EXIT
FAILS=0
fail() { echo "FAIL  $1"; FAILS=$((FAILS+1)); }
ok() { echo "PASS  $1"; }

# --hold 999：影片裡本來就有手勢，關掉自動偵測，狀態才不會被影片自己觸發；切換一律用 toggle 指令
engine() { echo $PY -u instant_transmission.py --control --data-dir $1 --video-file $REEL --crop $CROP --hold 999 }
mkbg() { $PY -c "import cv2,numpy as np;b=np.zeros((720,1280,3),np.uint8);b[:]=(40,170,40);cv2.imwrite('$1/background.png',b)"; }

echo "== 1. 沒有背景 (--no-bg) =="
D1=$TMP/nobg; mkdir -p $D1
$PY tests/protocol_check.py --no-bg -- ${=$(engine $D1)} || fail "protocol_check --no-bg"

echo "== 2. 有背景 (--bg-present) =="
D2=$TMP/bg; mkdir -p $D2; mkbg $D2
$PY tests/protocol_check.py --bg-present -- ${=$(engine $D2)} || fail "protocol_check --bg-present"

echo "== 3. stdin EOF 結束 (--eof) =="
D3=$TMP/eof; mkdir -p $D3; mkbg $D3
$PY tests/protocol_check.py --bg-present --eof -- ${=$(engine $D3)} || fail "protocol_check --eof"

echo "== 4. OBS Virtual Camera 讀回：toggle 後 = 綠色背景；rebg 倒數期間 = 即時畫面 =="
D4=$TMP/obs; mkdir -p $D4; mkbg $D4
mkfifo $TMP/in
grab() { timeout -s KILL 12 ffmpeg -hide_banner -loglevel error -f avfoundation -framerate 60 -video_size 1920x1080 \
  -pixel_format uyvy422 -i "OBS Virtual Camera" -frames:v 1 -update 1 -y "$1"; }
green() { $PY -c "
import cv2,sys
f=cv2.imread(sys.argv[1]); b,g,r=f.reshape(-1,3).mean(0)
print('BGR mean',[round(b),round(g),round(r)], file=sys.stderr)
sys.exit(0 if (g>120 and g>b+60 and g>r+60) else 1)" $1; }
waitev() { for i in {1..${3:-120}}; do command grep -q "$1" $2 && return 0; sleep 0.25; done; return 1; }
${=$(engine $D4)} <$TMP/in >$TMP/ev.log 2>$TMP/err.log &
E=$!; PIDS+=($E)
exec 3>$TMP/in
if waitev '"ready"' $TMP/ev.log 240; then
  sleep 1; echo toggle >&3
  if waitev '"gone"' $TMP/ev.log 40; then
    sleep 0.5; grab $TMP/gone.jpg
    green $TMP/gone.jpg && ok "toggle 後讀回是綠色背景" || fail "toggle 後讀回不是綠色"
  else fail "沒等到 state gone"; fi
  echo rebg >&3
  if waitev '"n": 4' $TMP/ev.log 60 || waitev '"n":4' $TMP/ev.log 5; then
    grab $TMP/live.jpg
    green $TMP/live.jpg && fail "rebg 倒數期間讀回仍是綠色（虛擬鏡頭沒送即時畫面）" || ok "rebg 倒數期間讀回是即時畫面（非綠色）"
  else fail "沒等到 countdown 4"; fi
  waitev bg_saved $TMP/ev.log 120 || fail "沒等到 bg_saved"
  echo quit >&3; exec 3>&-
  wait $E; [[ $? -eq 0 ]] && ok "quit → exit 0" || fail "quit 後 exit code 非 0"
else
  fail "引擎沒有 ready"; exec 3>&-
fi
PIDS=()
tail -3 $TMP/ev.log

echo "== 5. vcam_busy：別的引擎在用虛擬鏡頭時不得殺它 =="
D5=$TMP/busy; mkdir -p $D5; mkbg $D5
$PY -u instant_transmission.py --video-file $REEL --crop $CROP --no-preview --hold 999 </dev/null >$TMP/first.log 2>&1 &
F=$!; PIDS+=($F)
if waitev "虛擬鏡頭輸出中" $TMP/first.log 240; then
  ${=$(engine $D5)} </dev/null >$TMP/busy.log 2>/dev/null; RC=$?
  [[ $RC -eq 3 ]] && ok "第二個引擎 exit 3" || fail "第二個引擎 exit $RC（預期 3）"
  command grep -q '"vcam_busy"' $TMP/busy.log && ok "送出 error vcam_busy" || fail "沒有 vcam_busy 事件"
  [[ "$(tail -1 $TMP/busy.log)" == *'"bye"'* ]] && ok "最後一行是 bye" || fail "最後一行不是 bye"
  kill -0 $F 2>/dev/null && ok "第一個引擎還活著" || fail "第一個引擎被殺了"
  sleep 1
  kill -0 $F 2>/dev/null && ok "一秒後仍活著（虛擬鏡頭子程序沒被殺）" || fail "第一個引擎後來掛了"
  command grep -c "沒有畫面\|Traceback" $TMP/first.log | command grep -qx 0 && ok "第一個引擎沒有錯誤輸出" || fail "第一個引擎有錯誤輸出"
  kill -TERM $F; wait $F 2>/dev/null  # 背景工作的 SIGINT 在非互動 shell 會被忽略，所以用 SIGTERM
else
  fail "第一個（CLI）引擎沒起來"
fi
PIDS=()

echo "== 殘留檢查 =="
sleep 1
LEFT=$(pgrep -fl '^[^ ]*ython.*(instant_transmission\.py|multiprocessing\.(spawn|resource_tracker))')
if [[ -n "$LEFT" ]]; then fail "有殘留程序：$LEFT"; else ok "沒有殘留的引擎程序"; fi

if [[ $FAILS -eq 0 ]]; then echo "CONTROL E2E PASS"; else echo "CONTROL E2E FAIL ($FAILS)"; exit 1; fi
