#!/bin/zsh
# 已安裝 App 的畫面截圖（給 UI 評審看）：只截 App 自己的視窗（screencapture -l <視窗ID>），絕不截整個螢幕。
# 用法：tests/shots_ui.sh <reel.mp4> <輸出資料夾> [light|dark|both]    （先跑 scripts/build_app.sh；測試期間不要用 OBS Virtual Camera）
# 輸出：<資料夾>/<狀態>-menu.png、<狀態>-hud.png（淺色）；深色加 -dark 後綴（用 IT_TEST_APPEARANCE，只改 App 自己的視窗，不動系統外觀）。
# 狀態：live、live-needbg（空資料夾＝尚未拍背景）、gone（⌃⌥⌘T 之後）、countdown（重拍背景之後）、standby（--login）、error（找不到鏡頭）。
# HUD 只有 live／live-needbg／error 會出現（執行中與錯誤的啟動提示），其他狀態只截選單。
# 選單用真的 ⌃⌥⌘M 叫出來（選單列圖示在使用者的 Mac 上會被擠出螢幕）。資料都用暫存資料夾（IT_DATA_DIR），不碰使用者的背景。
cd "${0:A:h}/.."
source tests/lib.sh
zmodload zsh/datetime

REEL=${1:?用法：tests/shots_ui.sh <reel.mp4> <輸出資料夾> [light|dark|both]}
OUT=${2:?用法：tests/shots_ui.sh <reel.mp4> <輸出資料夾> [light|dark|both]}
MODES=${3:-both}
[[ -f $REEL ]] || { echo "找不到影片 $REEL"; exit 2; }
REEL=${REEL:A}
mkdir -p "$OUT"; OUT=${OUT:A}
BUNDLE_ID="local.instant-transmission"
APP="/Applications/瞬間移動.app"
APP_BIN="$APP/Contents/MacOS/瞬間移動"
ENGINE_PATH="$APP/Contents/Resources/engine/engine"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/it-shots.XXXXXX")
STATUS="$TMP/status"

OWNED=0
cleanup() {
  ((OWNED)) || { rm -rf "$TMP"; return; }
  has_app && menu_cancel
  scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" --kill >/dev/null 2>&1
  [[ -n "$(engine_pids)" ]] && engine_pids | xargs kill -9 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

[[ -d $APP ]] || { echo "沒有安裝 $APP"; exit 2; }
[[ -z "$(app_pids)" ]] || { echo "$APP 已經在執行，先結束它再截圖"; exit 2; }
bundle_running && { echo "有另一份 瞬間移動 正在執行"; exit 2; }
[[ -z "$(engine_pids)" ]] || { echo "已有包內引擎行程在跑"; exit 2; }
vcam_locked && { echo "OBS Virtual Camera 正被別的程式使用"; exit 2; }
[[ "$(osascript -e 'application id "com.obsproject.obs-studio" is running' 2>/dev/null)" == true ]] && { echo "OBS Studio 正在執行（App 啟動時會請它結束）"; exit 2; }
screen_locked && { echo "螢幕鎖定中，沒辦法截圖"; exit 2; }
swift -e 'import CoreGraphics; exit(CGPreflightScreenCaptureAccess() ? 0 : 1)' 2>/dev/null || { echo "沒有螢幕錄製權限，無法用 screencapture -l 截視窗"; exit 2; }
WINLIST="$TMP/winlist"   # lib.sh 的 menu_cancel 靠它判斷 popUp 選單還在不在
build_winlist "$WINLIST" || { echo "swiftc 編 winlist 失敗：$(cat "$WINLIST.err")"; exit 2; }
OWNED=1
ln -s "$REEL" "$TMP/reel.mp4"
mkdir -p "$TMP/data-bg" "$TMP/data-empty"
mkbg "$TMP/data-bg/background.png" 40 170 40

wins() { "$TMP/winlist" "$1"; }
# 取視窗 ID（第一欄）：HUD＝layer 25、選單＝layer >= 100；都要在螢幕上且與顯示器相交
hud_id() { wins "$1" | awk '$2 == 25 && $3 == 1 && $4 == 1 && $7 >= 200 {print $1; exit}'; }
menu_id() { wins "$1" | awk '$2 >= 100 && $3 == 1 && $4 == 1 {print $1; exit}'; }
have_hud() { [[ -n "$(hud_id "$1")" ]]; }
have_menu() { [[ -n "$(menu_id "$1")" ]]; }
no_menu() { [[ -z "$(menu_id "$1")" ]]; }
popup_count() { count_lines "^EVENT popup" "$STATUS"; }
popup_above() { (( $(popup_count) > $1 )); }

# launch <標籤> <資料夾> <引擎參數> <外觀> [App 參數…]
launch() {
  local tag=$1 data=$2 eargs=$3 look=$4; shift 4
  STATUS="$TMP/status-$tag"; : > "$STATUS"
  local appargs=(); (($#)) && appargs=(--args "$@")
  open -n --env "IT_DATA_DIR=$data" --env "IT_TEST_STATUS=$STATUS" --env "IT_TEST_HUD_HOLD=40" --env "IT_TEST_APPEARANCE=$look" \
       --env "IT_ENGINE_ARGS=$eargs" "$APP" "${appargs[@]}"
  poll 120 0.25 has_app || return 1
  PID=$(app_pids | head -1)
}
shoot() { # shoot <id> <檔名>：只截這個視窗
  screencapture -x -o -l "$1" "$OUT/$2" && echo "  已存 $2（$(stat -f %z "$OUT/$2") bytes）" || echo "  截圖失敗 $2"
}
# shot_hud <名稱後綴>：等 HUD 出現後截它
shot_hud() {
  poll 40 0.25 have_hud $PID || { echo "  沒看到 HUD 視窗（$1）"; return 1; }
  shoot "$(hud_id $PID)" "$1-hud$SUF.png"
}
# shot_menu <名稱>：按 ⌃⌥⌘M → 等選單出現在螢幕上 → 截 → Esc 關掉
shot_menu() {
  local base; base=$(popup_count)
  osascript -e 'tell application "System Events" to key code 46 using {control down, option down, command down}'
  poll 20 0.25 popup_above $base || { echo "  按 ⌃⌥⌘M 沒有 EVENT popup（$1）"; return 1; }
  poll 20 0.25 have_menu $PID || { echo "  沒看到選單視窗（$1）"; menu_cancel; return 1; }
  sleep 0.3
  shoot "$(menu_id $PID)" "$1-menu$SUF.png"
  osascript -e 'tell application "System Events" to key code 53'
  poll 20 0.25 no_menu $PID || { echo "  Esc 後選單還在"; menu_cancel; }
}
quit_it() { scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" >/dev/null 2>&1; poll 40 0.2 no_app; poll 40 0.2 no_engine; poll 40 0.2 lock_free; }
wait_run() { waitlog "^PHASE running" "$STATUS" 120; }
hot() { osascript -e "tell application \"System Events\" to key code $1 using {control down, option down, command down}"; }

VID="--video-file $TMP/reel.mp4 --crop $CROP --hold 999"
run_mode() {
  local look=$1
  SUF=""; [[ $look == dark ]] && SUF="-dark"
  echo "== $look"
  # live＋gone＋countdown 共用一次啟動
  launch live "$TMP/data-bg" "$VID" $look || { echo "App 沒起來"; return; }
  if wait_run && waitlog '^EVENT hud' "$STATUS" 40; then
    shot_hud live
    shot_menu live
    local b=$(state_count gone)
    hot 17   # ⌃⌥⌘T 消失
    wait_count gone $b 8 && { sleep 0.5; shot_menu gone; }
    b=$(state_count live); hot 17; wait_count live $b 8
    # 重拍背景：AX 點選單項目（只點這個 App 的選單），倒數期間叫出選單
    menu_click_rebg
    poll 40 0.1 in_countdown && shot_menu countdown
  else echo "  live 沒起來：$(tail -3 "$STATUS" | tr '\n' ';')"; fi
  quit_it
  # 沒拍過背景
  launch needbg "$TMP/data-empty" "$VID" $look || { echo "App 沒起來"; return; }
  if wait_run && waitlog '^EVENT hud' "$STATUS" 40; then shot_hud live-needbg; shot_menu live-needbg
  else echo "  needbg 沒起來"; fi
  quit_it
  # 待命
  launch standby "$TMP/data-bg" "$VID" $look --login || { echo "App 沒起來"; return; }
  sleep 2; shot_menu standby
  quit_it
  # 錯誤：沒有 --video-file、鏡頭名稱不存在
  launch error "$TMP/data-bg" "--camera-name NoSuchCam" $look || { echo "App 沒起來"; return; }
  if waitlog '^PHASE error' "$STATUS" 120 && waitlog '^EVENT hud' "$STATUS" 20; then shot_hud error; shot_menu error
  else echo "  error 沒起來：$(tail -3 "$STATUS" | tr '\n' ';')"; fi
  quit_it
}
in_countdown() { [[ "$(osascript -e 'tell application "System Events" to get name of menu item 1 of menu 1 of menu bar item 1 of menu bar 1 of process "瞬間移動"' 2>/dev/null)" == 倒數* ]]; }
menu_click_rebg() {
  osascript <<'OSA' >/dev/null 2>&1
tell application "System Events"
  tell process "瞬間移動"
    set bar to menu bar item 1 of menu bar 1
    click bar
    delay 0.4
    click menu item "重拍背景…" of menu 1 of bar
  end tell
end tell
OSA
}

[[ $MODES == light || $MODES == both ]] && run_mode light
[[ $MODES == dark || $MODES == both ]] && run_mode dark
echo "---- 完成：$OUT"
ls -la "$OUT"
