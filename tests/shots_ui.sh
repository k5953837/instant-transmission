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
TMP=$(mktemp -d "${TMPDIR:-/tmp}/it-shots.XXXXXX")
STATUS="$TMP/status"

OWNED=0
cleanup() {
  ((OWNED)) || { rm -rf "$TMP"; return; }
  kill_owned_app
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

preflight_app
screen_locked && { echo "螢幕鎖定中，沒辦法截圖"; exit 2; }
swift -e 'import CoreGraphics; exit(CGPreflightScreenCaptureAccess() ? 0 : 1)' 2>/dev/null || { echo "沒有螢幕錄製權限，無法用 screencapture -l 截視窗"; exit 2; }
WINLIST="$TMP/winlist"   # lib.sh 的 menu_cancel 靠它判斷 popUp 選單還在不在
build_winlist "$WINLIST" || { echo "swiftc 編 winlist 失敗：$(cat "$WINLIST.err")"; exit 2; }
OWNED=1
ln -s "$REEL" "$TMP/reel.mp4"
mkdir -p "$TMP/data-bg" "$TMP/data-empty"
mkbg "$TMP/data-bg/background.png" 40 170 40

# 取視窗 ID（第一欄）：視窗查詢（menu_win／hud_win／hud_up／menu_win_up／no_menu_win）、popup_count 都在 lib.sh
hud_id() { hud_win "$1" | awk '{print $1; exit}'; }
menu_id() { menu_win "$1" | awk '{print $1; exit}'; }

# launch <標籤> <資料夾> <引擎參數> <外觀> [App 參數…]
launch() {
  local tag=$1 data=$2 eargs=$3 look=$4; shift 4
  STATUS="$TMP/status-$tag"; : > "$STATUS"
  local appargs=(); (($#)) && appargs=(--args "$@")
  open -n --env "IT_DATA_DIR=$data" --env "IT_TEST_STATUS=$STATUS" --env "IT_TEST_HUD_HOLD=40" --env "IT_TEST_APPEARANCE=$look" --env IT_TEST_ONBOARDING=skip \
       --env "IT_ENGINE_ARGS=$eargs" "$APP" "${appargs[@]}"
  poll 120 0.25 has_app || return 1
  PID=$(app_pids | head -1)
}
shoot() { # shoot <id> <檔名>：只截這個視窗
  screencapture -x -o -l "$1" "$OUT/$2" && echo "  已存 $2（$(stat -f %z "$OUT/$2") bytes）" || echo "  截圖失敗 $2"
}
# shot_hud <名稱後綴>：等 HUD 出現後截它
shot_hud() {
  poll 40 0.25 hud_up $PID || { echo "  沒看到 HUD 視窗（$1）"; return 1; }
  shoot "$(hud_id $PID)" "$1-hud$SUF.png"
}
# shot_menu <名稱>：按 ⌃⌥⌘M → 等選單出現在螢幕上 → 截 → Esc 關掉
shot_menu() {
  local rc
  open_popup_menu $PID; rc=$?
  case $rc in
    0) ;;
    2) echo "  按 ⌃⌥⌘M 的按鍵送不出去（$1）：$(cat "$TMP/chord.err")"; return 1 ;;
    3) echo "  按 ⌃⌥⌘M 沒有 EVENT popup（$1）"; return 1 ;;
    *) echo "  沒看到選單視窗（$1）"; menu_cancel; return 1 ;;
  esac
  sleep 0.3   # 選單淡入動畫（視窗已在螢幕上，但截圖要等畫面畫完；沒有可輪詢的條件）
  shoot "$(menu_id $PID)" "$1-menu$SUF.png"
  key_esc
  poll 20 0.25 no_menu_win $PID || { echo "  Esc 後選單還在"; menu_cancel; }
}
quit_it() { scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" >/dev/null 2>&1; wait_all_gone; }
wait_run() { waitlog "^PHASE running" "$STATUS" 120; }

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
    chord 17   # ⌃⌥⌘T 消失
    wait_count gone $b 8 && wait_row1 已消失 5 && shot_menu gone
    b=$(state_count live); chord 17; wait_count live $b 8 && wait_row1 輸出中 5
    # 重拍背景：AX 點選單項目（只點這個 App 的選單），倒數期間叫出選單
    menu_click "重拍背景…"
    wait_row1 倒數 5 && shot_menu countdown
  else echo "  live 沒起來：$(tail -3 "$STATUS" | tr '\n' ';')"; fi
  quit_it
  # 沒拍過背景
  launch needbg "$TMP/data-empty" "$VID" $look || { echo "App 沒起來"; return; }
  if wait_run && waitlog '^EVENT hud' "$STATUS" 40; then shot_hud live-needbg; shot_menu live-needbg
  else echo "  needbg 沒起來"; fi
  quit_it
  # 待命
  launch standby "$TMP/data-bg" "$VID" $look --login || { echo "App 沒起來"; return; }
  wait_row1 待命 10; shot_menu standby
  quit_it
  # 錯誤：沒有 --video-file、鏡頭名稱不存在
  launch error "$TMP/data-bg" "--camera-name NoSuchCam" $look || { echo "App 沒起來"; return; }
  if waitlog '^PHASE error' "$STATUS" 120 && waitlog '^EVENT hud' "$STATUS" 20; then shot_hud error; shot_menu error
  else echo "  error 沒起來：$(tail -3 "$STATUS" | tr '\n' ';')"; fi
  quit_it
}
[[ $MODES == light || $MODES == both ]] && run_mode light
[[ $MODES == dark || $MODES == both ]] && run_mode dark
echo "---- 完成：$OUT"
ls -la "$OUT"
