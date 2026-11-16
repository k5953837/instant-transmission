#!/bin/zsh
# 端到端：主程式 → OBS Virtual Camera → 讀回畫面。
# 用綠色測試背景 + kill -USR1 觸發消失，讀回來必須是綠色才算過（避免把 OBS 待機圖誤判成功）。
cd "${0:A:h}/.."
source tests/lib.sh
TMP=$(mktemp -d); LOG=$TMP/app.log
[[ -f background.png ]] && mv background.png $TMP/bg.bak
mkbg background.png
.venv/bin/python -u instant_transmission.py --no-preview >"$LOG" 2>&1 &
APP=$!
waitlog "虛擬鏡頭輸出中" "$LOG" 60 0.5
sleep 2; kill -USR1 $APP; sleep 3
grab $TMP/out.jpg
kill -INT $APP; sleep 1; kill -9 $APP 2>/dev/null
rm -f background.png; [[ -f $TMP/bg.bak ]] && mv $TMP/bg.bak background.png
command grep -E "📷|🎥|⚡|⚠️|Traceback" "$LOG"
if M=$(is_green $TMP/out.jpg 2>&1); then echo "E2E PASS $M"; else echo "E2E FAIL $M"; exit 1; fi
