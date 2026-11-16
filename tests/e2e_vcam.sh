#!/bin/zsh
# 端到端：主程式 → OBS Virtual Camera → 讀回畫面。
# 用綠色測試背景 + kill -USR1 觸發消失，讀回來必須是綠色才算過（避免把 OBS 待機圖誤判成功）。
cd "${0:A:h}/.."
TMP=$(mktemp -d); LOG=$TMP/app.log
[[ -f background.png ]] && mv background.png $TMP/bg.bak
.venv/bin/python -c "import cv2,numpy as np;b=np.zeros((720,1280,3),np.uint8);b[:]=(40,170,40);cv2.imwrite('background.png',b)"
.venv/bin/python -u instant_transmission.py --no-preview >"$LOG" 2>&1 &
APP=$!
for i in {1..60}; do command grep -q "虛擬鏡頭輸出中" "$LOG" && break; sleep 0.5; done
sleep 2; kill -USR1 $APP; sleep 3
timeout -s KILL 12 ffmpeg -hide_banner -loglevel error -f avfoundation -framerate 60 -video_size 1920x1080 \
  -pixel_format uyvy422 -i "OBS Virtual Camera" -frames:v 1 -update 1 -y $TMP/out.jpg
kill -INT $APP; sleep 1; kill -9 $APP 2>/dev/null
rm -f background.png; [[ -f $TMP/bg.bak ]] && mv $TMP/bg.bak background.png
command grep -E "📷|🎥|⚡|⚠️|Traceback" "$LOG"
.venv/bin/python -c "
import cv2,sys
f=cv2.imread(sys.argv[1]); b,g,r=f.reshape(-1,3).mean(0)
ok = g > 120 and g > b + 60 and g > r + 60
print('E2E', 'PASS' if ok else 'FAIL', 'BGR mean', [round(b),round(g),round(r)])
sys.exit(0 if ok else 1)" $TMP/out.jpg
