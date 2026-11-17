#!/bin/bash
# 預覽共享檔讀取端的非 GUI 檢查（不開任何視窗、不碰虛擬鏡頭／相機）：
# 啟動真引擎（--no-virtual、影片當鏡頭、--hold 999 不觸發手勢）→ stdin 送 `preview on` → 從 `preview` 事件拿 path →
# 用外殼真正的 PreviewReader（preview_reader_check.swift）讀：seq 遞增、畫面非純色、存 PNG → 送 `preview off` → 檔案消失後讀取端不當。
# 用法：app/tests/preview_reader_check.sh <reel.mp4> [輸出 png 路徑]
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 2
REEL=${1:?用法：preview_reader_check.sh <reel.mp4> [輸出 png]}
PNG=${2:-}
WORK="$(mktemp -d "${TMPDIR:-/tmp}/it-reader.XXXXXX")"
ENGINE_PID=""
cleanup() {
    exec 3>&- 2>/dev/null
    [[ -n "$ENGINE_PID" ]] && kill -9 "$ENGINE_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p build
swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos26.0" -framework AppKit \
    $(ls app/Sources/*.swift | grep -v main.swift) app/tests/preview_reader_check.swift \
    -o build/preview_reader_check 2>"$WORK/swiftc.err" || { echo "FAIL 編譯：$(cat "$WORK/swiftc.err")"; exit 2; }

mkfifo "$WORK/in"
exec 3<>"$WORK/in"                       # 自己持有，引擎讀不到 EOF
mkdir -p "$WORK/data"
.venv/bin/python -u instant_transmission.py --control --data-dir "$WORK/data/" --no-virtual \
    --video-file "$REEL" --crop 267,920,986,587 --hold 999 <"$WORK/in" >"$WORK/out" 2>"$WORK/err" &
ENGINE_PID=$!

wait_for() { # wait_for <pattern> <檔案> <逾時秒>
    local i
    for ((i = 0; i < $3 * 4; i++)); do
        grep -q -- "$1" "$2" 2>/dev/null && return 0
        kill -0 "$ENGINE_PID" 2>/dev/null || return 1
        sleep 0.25
    done
    return 1
}
wait_for '"event": "ready"' "$WORK/out" 60 || { echo "FAIL 引擎 60 秒內沒 ready"; tail -5 "$WORK/err"; exit 1; }
echo "preview on" >&3
wait_for '"event": "preview"' "$WORK/out" 10 || { echo "FAIL 沒收到 preview 事件"; exit 1; }
EV=$(grep '"event": "preview"' "$WORK/out" | head -1)
PATH_BIN=$(printf '%s' "${EV#@ }" | jq -r '.path')
echo "EVENT $EV"
[[ -f "$PATH_BIN" ]] || { echo "FAIL 事件的 path 不存在：$PATH_BIN"; exit 1; }

build/preview_reader_check "$PATH_BIN" 20 ${PNG:+"$PNG"} >"$WORK/check.out" 2>&1 &
CHECK_PID=$!
# 等到讀取端說畫面都讀好了，才送 preview off（它會接著等檔案消失）
for ((i = 0; i < 80; i++)); do
    grep -qE '^(FRAMES_OK|FAIL)' "$WORK/check.out" && break
    sleep 0.25
done
echo "preview off" >&3
wait "$CHECK_PID"; RC=$?
cat "$WORK/check.out"
[[ ! -e "$PATH_BIN" ]] || { echo "FAIL preview off 之後 $PATH_BIN 還在"; RC=1; }
echo "quit" >&3
sleep 1
((RC == 0)) && echo "READER CHECK PASS" || echo "READER CHECK FAIL"
exit $RC
