#!/bin/zsh
# 控制協定端到端：真引擎（影片檔當鏡頭）+ protocol_check，另加 OBS Virtual Camera 讀回與 vcam_busy。
# 用法：./tests/test_control.sh <reel.mp4>
# 環境變數 ENGINE：要測的引擎指令（預設 .venv/bin/python -u instant_transmission.py）；
#   測凍結版：ENGINE=build/engine-dist/engine/engine ./tests/test_control.sh <reel.mp4>
# 所有引擎（含第 5 節當佔用者的 CLI 引擎）都用 ENGINE 啟動；指令不可含空白路徑。
REEL=${1:?用法: tests/test_control.sh <reel.mp4>}
REEL=${REEL:A}   # 先轉成絕對路徑，下面 cd 之後才不會找不到
cd "${0:A:h}/.."
source tests/lib.sh
zmodload zsh/datetime   # $EPOCHREALTIME（第 6 節量測偵測時間）
TMP=$(mktemp -d)
PIDS=()
cleanup() { for p in $PIDS; do kill -9 $p 2>/dev/null; done; exec 3>&- 2>/dev/null; rm -rf $TMP; }
trap cleanup EXIT
FAILS=0
fail() { echo "FAIL  $1"; FAILS=$((FAILS+1)); }
ok() { echo "PASS  $1"; }

# --hold 999：影片裡本來就有手勢，關掉自動偵測，狀態才不會被影片自己觸發；切換一律用 toggle 指令
ENGINE=${ENGINE:-.venv/bin/python -u instant_transmission.py}
engine() { echo ${=ENGINE} --control --data-dir $1 --video-file $REEL --crop $CROP --hold 999 }

echo "== 1. 沒有背景 (--no-bg) =="
D1=$TMP/nobg; mkdir -p $D1
$PY tests/protocol_check.py --no-bg -- ${=$(engine $D1)} || fail "protocol_check --no-bg"

echo "== 2. 有背景 (--bg-present) =="
D2=$TMP/bg; mkdir -p $D2; mkbg $D2/background.png
$PY tests/protocol_check.py --bg-present -- ${=$(engine $D2)} || fail "protocol_check --bg-present"

echo "== 3. stdin EOF 結束 (--eof) =="
D3=$TMP/eof; mkdir -p $D3; mkbg $D3/background.png
$PY tests/protocol_check.py --bg-present --eof -- ${=$(engine $D3)} || fail "protocol_check --eof"

echo "== 4. OBS Virtual Camera 讀回：toggle 後 = 綠色背景；rebg 倒數期間 = 即時畫面 =="
D4=$TMP/obs; mkdir -p $D4; mkbg $D4/background.png
mkfifo $TMP/in
${=$(engine $D4)} <$TMP/in >$TMP/ev.log 2>$TMP/err.log &
E=$!; PIDS+=($E)
exec 3>$TMP/in
if waitlog '"ready"' $TMP/ev.log 240; then
  sleep 1; echo toggle >&3
  if waitlog '"gone"' $TMP/ev.log 40; then
    sleep 0.5; grab $TMP/gone.jpg
    is_green $TMP/gone.jpg && ok "toggle 後讀回是綠色背景" || fail "toggle 後讀回不是綠色"
  else fail "沒等到 state gone"; fi
  echo rebg >&3
  if waitlog '"n": 4' $TMP/ev.log 60 || waitlog '"n":4' $TMP/ev.log 5; then
    grab $TMP/live.jpg
    is_green $TMP/live.jpg && fail "rebg 倒數期間讀回仍是綠色（虛擬鏡頭沒送即時畫面）" || ok "rebg 倒數期間讀回是即時畫面（非綠色）"
  else fail "沒等到 countdown 4"; fi
  waitlog bg_saved $TMP/ev.log 120 || fail "沒等到 bg_saved"
  echo quit >&3; exec 3>&-
  wait $E; [[ $? -eq 0 ]] && ok "quit → exit 0" || fail "quit 後 exit code 非 0"
  command grep -q "leaked semaphore" $TMP/err.log && fail "quit 後 stderr 有 leaked semaphore 警告" || ok "quit 後沒有 leaked semaphore 警告"
else
  fail "引擎沒有 ready"; exec 3>&-
fi
PIDS=()
tail -3 $TMP/ev.log

echo "== 5. vcam_busy：別的引擎在用虛擬鏡頭時不得殺它 =="
D5=$TMP/busy; mkdir -p $D5; mkbg $D5/background.png
${=ENGINE} --video-file $REEL --crop $CROP --no-preview --hold 999 </dev/null >$TMP/first.log 2>&1 &
F=$!; PIDS+=($F)
# 不能等 first.log 出現「虛擬鏡頭輸出中」：凍結版沒有 -u，stdout 導到檔案是區塊緩衝，那行要到結束才寫出；
# 改看虛擬鏡頭子程序的 flock（vcam_locked），再多等一下讓它開完 OBS Virtual Camera。
if waitlog_cmd vcam_locked 240 && sleep 2; then
  ${=$(engine $D5)} </dev/null >$TMP/busy.log 2>/dev/null; RC=$?
  [[ $RC -eq 3 ]] && ok "第二個引擎 exit 3" || fail "第二個引擎 exit $RC（預期 3）"
  command grep -q '"vcam_busy"' $TMP/busy.log && ok "送出 error vcam_busy" || fail "沒有 vcam_busy 事件"
  [[ "$(tail -1 $TMP/busy.log)" == *'"bye"'* ]] && ok "最後一行是 bye" || fail "最後一行不是 bye"
  kill -0 $F 2>/dev/null && ok "第一個引擎還活著" || fail "第一個引擎被殺了"
  sleep 1
  kill -0 $F 2>/dev/null && ok "一秒後仍活著（虛擬鏡頭子程序沒被殺）" || fail "第一個引擎後來掛了"
  command grep -c "沒有畫面\|Traceback" $TMP/first.log | command grep -qx 0 && ok "第一個引擎沒有錯誤輸出" || fail "第一個引擎有錯誤輸出"
  kill -TERM $F; wait $F 2>/dev/null  # 背景工作的 SIGINT 在非互動 shell 會被忽略，所以用 SIGTERM
  command grep -q "leaked semaphore" $TMP/first.log && fail "CLI 引擎 SIGTERM 後有 leaked semaphore 警告" || ok "CLI 引擎 SIGTERM 後沒有 leaked semaphore 警告"
else
  fail "第一個（CLI）引擎沒起來"
  kill -TERM $F 2>/dev/null; wait $F 2>/dev/null
fi
PIDS=()

echo "== 6. 結束代碼：no_camera → 2、虛擬鏡頭子程序被 kill -9 → vcam_failed + bye + exit 3（3 秒內）=="
# vcam_busy → exit 3 已在第 5 節斷言。
D6=$TMP/nocam; mkdir -p $D6
${=ENGINE} --control --data-dir $D6 --video-file $TMP/no_such_video.mp4 --hold 999 </dev/null >$TMP/nocam.log 2>/dev/null; RC=$?
[[ $RC -eq 2 ]] && ok "找不到鏡頭 exit 2" || fail "找不到鏡頭 exit $RC（預期 2）"
command grep -q '"no_camera"' $TMP/nocam.log && ok "送出 error no_camera" || fail "沒有 no_camera 事件"
[[ "$(tail -1 $TMP/nocam.log)" == *'"bye"'* ]] && ok "no_camera 最後一行是 bye" || fail "no_camera 最後一行不是 bye"

D7=$TMP/killw; mkdir -p $D7; mkbg $D7/background.png
mkfifo $TMP/in7
${=$(engine $D7)} <$TMP/in7 >$TMP/ev7.log 2>$TMP/err7.log &
E=$!; PIDS+=($E)
exec 3>$TMP/in7
if waitlog '"ready"' $TMP/ev7.log 240 && waitlog "虛擬鏡頭輸出中" $TMP/err7.log 40; then
  sleep 1
  WPID=$(cat /tmp/instant_transmission_vcam.lock 2>/dev/null)   # 虛擬鏡頭子程序把自己的 pid 寫在鎖檔
  if [[ "$WPID" == <-> ]] && kill -0 $WPID 2>/dev/null; then
    T0=$EPOCHREALTIME; kill -9 $WPID
    # 偵測要在 3 秒內：先等 vcam_failed 事件，再等引擎自己結束
    if waitlog '"vcam_failed"' $TMP/ev7.log 30 0.1; then
      for i in {1..30}; do kill -0 $E 2>/dev/null || break; sleep 0.1; done
      DT=$(( EPOCHREALTIME - T0 ))
      if kill -0 $E 2>/dev/null; then
        fail "vcam_failed 之後引擎沒有結束"
      else
        wait $E; RC=$?
        [[ $RC -eq 3 ]] && ok "worker 被 kill -9 → exit 3" || fail "worker 被 kill -9 後 exit $RC（預期 3）"
        (( DT < 3.0 )) && ok "kill -9 到引擎結束 ${DT[1,4]} 秒（< 3）" || fail "kill -9 到引擎結束 ${DT[1,4]} 秒（預期 < 3）"
        [[ "$(tail -1 $TMP/ev7.log)" == *'"bye"'* ]] && ok "最後一行是 bye" || fail "最後一行不是 bye"
        command grep -q "leaked semaphore" $TMP/err7.log && fail "vcam_failed 收尾有 leaked semaphore 警告" || ok "vcam_failed 收尾沒有 leaked semaphore 警告"
      fi
    else fail "worker 被 kill -9 後 3 秒內沒有 vcam_failed"; fi
  else fail "讀不到虛擬鏡頭子程序 pid（鎖檔內容：$WPID）"; fi
else
  fail "引擎沒有 ready／沒開虛擬鏡頭"
fi
exec 3>&-; kill -9 $E 2>/dev/null; PIDS=()

echo "== 殘留檢查 =="
sleep 1
LEFT=$(pgrep -fl '^[^ ]*ython.*(instant_transmission\.py|multiprocessing\.(spawn|resource_tracker))')
# ENGINE 是凍結版時，它本身與 spawn 出來的子程序命令列都是該執行檔，上面的 python 樣式抓不到
EXE=(${=ENGINE}); EXE=$EXE[1]   # 先成陣列再取第一個字（單字時 ${${=ENGINE}[1]} 會取到第一個字元）
[[ $EXE != *python* ]] && LEFT+=$(pgrep -fl -- "${EXE#./}")
if [[ -n "$LEFT" ]]; then fail "有殘留程序：$LEFT"; else ok "沒有殘留的引擎程序"; fi

if [[ $FAILS -eq 0 ]]; then echo "CONTROL E2E PASS"; else echo "CONTROL E2E FAIL ($FAILS)"; exit 1; fi
