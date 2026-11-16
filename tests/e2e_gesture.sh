#!/bin/zsh
# 手勢端到端：原片當鏡頭 → 真的手勢偵測觸發 → OBS Virtual Camera → 讀回。
# 背景圖加了一塊洋紅色標記：手勢前讀回的畫面不該有標記，觸發消失後應該要有。
# 用法：./tests/e2e_gesture.sh <reel.mp4>
cd "${0:A:h}/.."
REEL=$1; TMP=$(mktemp -d); LOG=$TMP/app.log; CROP=267,920,986,587
.venv/bin/python - "$REEL" $TMP/plate.png <<'PY'
import cv2, sys
cap = cv2.VideoCapture(sys.argv[1]); cap.set(cv2.CAP_PROP_POS_MSEC, 4000); ok, f = cap.read()
f = cv2.resize(f[920:1507, 267:1253], (1280, 720))
cv2.rectangle(f, (40, 40), (240, 240), (255, 0, 255), -1)   # 標記
cv2.imwrite(sys.argv[2], f)
PY
grab() { timeout -s KILL 12 ffmpeg -hide_banner -loglevel error -f avfoundation -framerate 60 -video_size 1920x1080 \
  -pixel_format uyvy422 -i "OBS Virtual Camera" -frames:v 1 -update 1 -y "$1"; }
.venv/bin/python -u instant_transmission.py --no-preview --video-file "$REEL" --crop $CROP --bg $TMP/plate.png >"$LOG" 2>&1 &
APP=$!
for i in {1..80}; do command grep -q "🫵" "$LOG" && break; sleep 0.25; done
sleep 0.6; grab $TMP/before.jpg                      # 影片 ~0.6–1s：人還在、還沒手勢
for i in {1..40}; do command grep -q "瞬間移動！" "$LOG" && break; sleep 0.25; done
sleep 1.3; grab $TMP/after.jpg                       # 特效 0.9s 結束後
kill -INT $APP; sleep 1; kill -9 $APP 2>/dev/null
command grep -E "📷|🎥|⚡|⚠️|Traceback" "$LOG"
.venv/bin/python - $TMP/before.jpg $TMP/after.jpg <<'PY'
import cv2, sys
def marker(p):
    f = cv2.imread(p); h, w = f.shape[:2]
    b, g, r = f[int(h*60/720):int(h*220/720), int(w*60/1280):int(w*220/1280)].reshape(-1, 3).mean(0)
    return b > 180 and r > 180 and g < 90, (round(b), round(g), round(r))
mb, cb = marker(sys.argv[1]); ma, ca = marker(sys.argv[2])
print("手勢前 標記區 BGR", cb, "→ 有標記" if mb else "→ 沒標記（正確：人還在）")
print("手勢後 標記區 BGR", ca, "→ 有標記（正確：只剩背景）" if ma else "→ 沒標記")
ok = (not mb) and ma
print("GESTURE E2E", "PASS" if ok else "FAIL"); sys.exit(0 if ok else 1)
PY
