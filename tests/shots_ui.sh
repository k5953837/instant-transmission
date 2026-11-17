#!/bin/zsh
# 已安裝 App 的畫面截圖（給 UI 評審看）：只截 App 自己的視窗（screencapture -l <視窗ID>），絕不截整個螢幕。
# 用法：tests/shots_ui.sh <reel.mp4> <輸出資料夾> [light|dark|both]    （先跑 scripts/build_app.sh；測試期間不要用 OBS Virtual Camera）
# 輸出：<資料夾>/<狀態>-menu.png、<狀態>-hud.png（淺色）；深色加 -dark 後綴（用 IT_TEST_APPEARANCE，只改 App 自己的視窗，不動系統外觀）。
# 狀態：live、live-needbg（空資料夾＝尚未拍背景）、gone（⌃⌥⌘T 之後）、countdown（重拍背景之後）、standby（--login）、error（找不到鏡頭）。
# 另外（同樣淺色＋深色）：預覽視窗 preview-live／preview-gone／preview-countdown（只有視窗本身，沒有 -menu／-hud）、
# 引導 onboarding-1-notdetermined／onboarding-1-denied／onboarding-2-ready／onboarding-2-countdown／onboarding-3-try／onboarding-3-success、
# 引擎崩潰 crash-menu／crash-hud（假引擎送 ready 就 exit 1）、選單列字形 glyph-<狀態>.png。
# 選單列圖示視窗在擠滿的選單列上是被擠出螢幕的（x 負幾千、截不到），那時改用 app/tests/render_ui.swift 的字形條（menubar-glyphs-light／dark.png，離屏渲染、不是真的選單列）。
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

TEST_DOMAIN="local.instant-transmission.test"   # 測試用 UserDefaults 網域（設了 IT_DATA_DIR 就用它；onboardingDone、顯示預覽會留在裡面，每次啟動前清掉）
OWNED=0
cleanup() {
  exec 9>&-
  ((OWNED)) || { rm -rf "$TMP"; return; }
  kill_owned_app
  defaults delete $TEST_DOMAIN 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

preflight_app
screen_locked && { echo "螢幕鎖定中，沒辦法截圖"; exit 2; }
swift -e 'import CoreGraphics; exit(CGPreflightScreenCaptureAccess() ? 0 : 1)' 2>/dev/null || { echo "沒有螢幕錄製權限，無法用 screencapture -l 截視窗"; exit 2; }
WINLIST="$TMP/winlist"   # lib.sh 的 menu_cancel 靠它判斷 popUp 選單還在不在
build_winlist "$WINLIST" || { echo "swiftc 編 winlist 失敗：$(cat "$WINLIST.err")"; exit 2; }
build_items() { swiftc -O tests/itemlist.swift -o "$1" 2>"$1.err"; }
ITEMS="$TMP/itemlist"
build_items "$ITEMS" || { echo "swiftc 編 itemlist 失敗：$(cat "$ITEMS.err")"; exit 2; }
OWNED=1
defaults delete $TEST_DOMAIN 2>/dev/null
ln -s "$REEL" "$TMP/reel.mp4"
mkdir -p "$TMP/data-bg" "$TMP/data-empty"
mkbg "$TMP/data-bg/background.png" 40 170 40

# 取視窗 ID（第一欄）：視窗查詢（menu_win／hud_win／hud_up／menu_win_up／no_menu_win）、popup_count 都在 lib.sh
hud_id() { hud_win "$1" | awk '{print $1; exit}'; }
menu_id() { menu_win "$1" | awk '{print $1; exit}'; }

# launch <標籤> <資料夾> <引擎參數> <外觀> [App 參數…]
# 呼叫前可設（launch 結束後自動還原）：ONB（IT_TEST_ONBOARDING，預設 skip）、CAMAUTH（IT_TEST_CAMERA_AUTH）、ENGINE（IT_ENGINE：換引擎，引擎參數變成直譯器參數）、
# CTL=1（開控制通道 FIFO，之後用 ctl "<指令>" 驅動：toggle／preview／onboarding next…）。
# 啟動前清掉測試網域（上一次的 onboardingDone／顯示預覽不會漏到這一次）；也記下這次多出來的選單列圖示視窗 ID（ITEM_ID）。
# 只比「視窗 ID」：整行比對時，別的 App 的圖示只要位置、寬度或在不在螢幕上變了（時鐘、網速計、被新圖示擠動）也會被當成「新的」，會截到別人的圖示。
# 剛好多出一個新 ID 才認；零個或多個（同時有別的 App 加圖示、多螢幕各一份）就留空，shot_item 改用字形條。
new_item_ids() { "$ITEMS" | awk '{print $1}' | sort | comm -13 "$TMP/items-before" -; }
new_item_seen() { [[ -n "$(new_item_ids)" ]]; }
launch() {
  local tag=$1 data=$2 eargs=$3 look=$4; shift 4
  STATUS="$TMP/status-$tag"; : > "$STATUS"
  defaults delete $TEST_DOMAIN 2>/dev/null
  [[ $data == "$TMP/data-empty" ]] && { rm -rf "$data"; mkdir -p "$data"; }   # 「沒有背景」的資料夾每次重來：引導第 2 步會拍背景進去，不清掉就污染後面的 needbg／引導畫面
  local appargs=(); (($#)) && appargs=(--args "$@")
  local xenv=(--env "IT_TEST_ONBOARDING=${ONB:-skip}")
  [[ -n ${CAMAUTH:-} ]] && xenv+=(--env "IT_TEST_CAMERA_AUTH=$CAMAUTH")
  [[ -n ${ENGINE:-} ]] && xenv+=(--env "IT_ENGINE=$ENGINE")
  if [[ ${CTL:-0} == 1 ]]; then
    exec 9>&-
    FIFO="$TMP/ctl-$tag"; rm -f "$FIFO"; mkfifo "$FIFO"; exec 9<>"$FIFO"   # 自己也持有 FIFO：App 死了寫入不會卡住
    xenv+=(--env "IT_TEST_CONTROL=$FIFO")
  fi
  ONB=; CAMAUTH=; ENGINE=; CTL=0
  ITEM_ID=
  "$ITEMS" | awk '{print $1}' | sort > "$TMP/items-before"
  open -n --env "IT_DATA_DIR=$data" --env "IT_TEST_STATUS=$STATUS" --env "IT_TEST_HUD_HOLD=40" --env "IT_TEST_APPEARANCE=$look" "${xenv[@]}" \
       --env "IT_ENGINE_ARGS=$eargs" "$APP" "${appargs[@]}"
  poll 120 0.25 has_app || return 1
  PID=$(app_pids | head -1)
  local fresh=()
  poll 12 0.25 new_item_seen && { sleep 0.5; fresh=(${(f)"$(new_item_ids)"}); }   # 等一下再數：多螢幕時其他份可能稍後才出現
  (( ${#fresh} == 1 )) && ITEM_ID=$fresh[1]
  return 0
}
ctl() { print -r -- "$1" >&9; }
shoot() { # shoot <id> <檔名>：只截這個視窗。偶爾會截成 1x 的縮小圖（視窗剛換螢幕縮放時）：寬度不到視窗點數寬的 2 倍就重截（最多 4 次）
  local w px try
  # 沒有視窗 ID（例如 hud_id／menu_id 在視窗剛好消失時印空字串）就不截：絕不讓 screencapture 拿到空的或非數字的 -l
  [[ $1 == <1-> ]] || { echo "  沒有視窗 ID，不截 $2"; return 1; }
  w=$(app_wins "$PID" | awk -v id="$1" '$1 == id {print $7; exit}')
  for try in 1 2 3 4; do
    screencapture -x -o -l "$1" "$OUT/$2" || { echo "  截圖失敗 $2"; return 1; }
    px=$(sips -g pixelWidth "$OUT/$2" 2>/dev/null | awk '/pixelWidth/ {print $2}')
    [[ -z $w || ${px:-0} -ge $(( w * 2 - 4 )) ]] && break
    echo "  $2 只有 ${px}px（視窗 ${w}pt），重截"; sleep 0.6
  done
  echo "  已存 $2（$(stat -f %z "$OUT/$2") bytes）"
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
# shot_item <狀態>：截選單列圖示本身（ITEM_ID 的視窗）。圖示在螢幕上才截；被擠出螢幕（onscreen=0 或 x<0）就回 1、記下要用字形條代替。
GLYPH_FALLBACK=0
item_on() { "$ITEMS" | awk -v id="$1" '$1 == id && $7 == 1 && $3 >= 0 {f = 1} END {exit !f}'; }   # 圖示視窗現在在螢幕上（選單列上的位置會隨其他圖示增減變動，所以每次都重查）
shot_item() {
  local id=$ITEM_ID
  if [[ -n $id ]] && poll 8 0.25 item_on $id; then shoot "$id" "glyph-$1$SUF.png"
  else GLYPH_FALLBACK=1; echo "  選單列圖示不在螢幕上（$1：$("$ITEMS" | awk -v id="${id:-0}" '$1 == id' | head -1)），改用字形條"; return 1; fi
}
# 一般層級（layer 0）的視窗 id：win_id <pid> <標題片段>（預覽視窗＝「瞬間移動 預覽」、引導＝「瞬間移動 使用教學」；螢幕錄製權限上面已確認，標題讀得到）
win_id() { app_wins "$1" "$2" | awk '$2 == 0 && $3 == 1 && $7 >= 300 {print $1; exit}'; }
pv_up() { [[ -n "$(win_id $1 '瞬間移動 預覽')" ]]; }
onb_up() { [[ -n "$(win_id $1 '瞬間移動 使用教學')" ]]; }
pv_or_onb_up() { [[ -n "$(win_id $PID "$1")" ]]; }
# shot_win <標題片段> <檔名後綴>：視窗出現後等一下（淡入、畫面更新）再截
shot_win() {
  local id; poll 12 0.25 pv_or_onb_up "$1"; id=$(win_id $PID "$1")
  [[ -n $id ]] || { echo "  沒看到視窗（$1）→ $2"; return 1; }
  sleep 0.4
  shoot "$id" "$2$SUF.png"
}
# preview_advanced：等預覽畫面在更新（上一次截圖之後又有新的 preview_frame）
PV_BASE=0
preview_advanced() { frames_advanced $PV_BASE; }

quit_it() { exec 9>&-; scripts/quit_app.sh "$BUNDLE_ID" "$APP_BIN" >/dev/null 2>&1; wait_all_gone; }
wait_run() { waitlog "^PHASE running" "$STATUS" 120; }
hud_after_error() { awk '/^PHASE error/ {e = 1} e && /^EVENT hud/ {f = 1} END {exit !f}' "$STATUS"; }   # 錯誤 HUD 已顯示（PHASE error 之後才記的 EVENT hud）

CRASH_PY=$(command -v python3)
cat > "$TMP/crash.py" <<'PYEOF'
import json, os, sys, time
for ev in ({"event": "ready", "camera": "Mock 鏡頭", "pid": os.getpid(), "has_bg": True, "fx": "manga"}, {"event": "state", "state": "live"}):
    print("@ " + json.dumps(ev), flush=True)
time.sleep(1.5)
sys.exit(1)
PYEOF
VID="--video-file $TMP/reel.mp4 --crop $CROP --hold 999"
run_mode() {
  local look=$1
  SUF=""; [[ $look == dark ]] && SUF="-dark"
  echo "== $look"
  # live＋gone＋countdown 共用一次啟動
  launch live "$TMP/data-bg" "$VID" $look || { echo "App 沒起來"; return; }
  if wait_run && waitlog '^EVENT hud' "$STATUS" 40; then
    shot_hud live
    shot_menu live; shot_item live
    local b=$(state_count gone)
    chord 17   # ⌃⌥⌘T 消失
    wait_count gone $b 8 && wait_row1 已消失 5 && { shot_menu gone; shot_item gone; }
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
  # 預覽視窗（顯示預覽）：live → gone → 倒數。用控制通道的 preview／toggle（等於選單項目），倒數用 AX 點「重拍背景…」
  CTL=1; launch preview "$TMP/data-bg" "$VID" $look || { echo "App 沒起來"; return; }
  if wait_run && waitlog '^EVENT hud' "$STATUS" 40; then
    ctl preview
    if waitlog '^EVENT preview_window open' "$STATUS" 40 && poll 40 0.25 pv_up $PID && PV_BASE=0 poll 60 0.25 preview_advanced; then
      shot_win "瞬間移動 預覽" preview-live
      local b=$(state_count gone)
      ctl toggle
      if wait_count gone $b 8; then
        PV_BASE=$(count_lines "^EVENT preview_frame " "$STATUS"); poll 40 0.25 preview_advanced   # gone 之後預覽畫面要換成合成後的
        shot_win "瞬間移動 預覽" preview-gone
        b=$(state_count live); ctl toggle; wait_count live $b 8 && wait_row1 輸出中 5
      else echo "  preview：toggle 之後沒變 gone"; fi
      menu_click "重拍背景…"
      wait_row1 倒數 5 && shot_win "瞬間移動 預覽" preview-countdown || echo "  preview：沒進倒數"
    else echo "  預覽視窗沒出來：$(command grep -E 'preview' "$STATUS" | tail -3 | tr '\n' ';')"; fi
  else echo "  preview 沒起來"; fi
  quit_it
  # 第一次使用引導：第 1 步（相機權限未決定／已拒絕）
  local auth
  for auth in notDetermined denied; do
    ONB=force CAMAUTH=$auth CTL=1 launch onb1 "$TMP/data-empty" "$VID" $look || { echo "App 沒起來"; return; }
    if waitlog '^EVENT onboarding step 1' "$STATUS" 80 && poll 40 0.25 onb_up $PID; then shot_win "瞬間移動 使用教學" "onboarding-1-${auth:l}"
    else echo "  引導第 1 步（$auth）沒出現：$(command grep -E 'onboarding' "$STATUS" | tail -3 | tr '\n' ';')"; fi
    quit_it
  done
  # 第 2 步（相機已授權：直接從第 2 步開始；空資料夾＝沒有背景）→ 開始倒數 → 第 3 步 → 手勢（toggle）成功
  ONB=force CAMAUTH=authorized CTL=1 launch onb2 "$TMP/data-empty" "$VID" $look || { echo "App 沒起來"; return; }
  if waitlog '^EVENT onboarding step 2' "$STATUS" 80 && wait_run && poll 40 0.25 onb_up $PID; then
    PV_BASE=0; poll 60 0.25 preview_advanced
    shot_win "瞬間移動 使用教學" onboarding-2-ready
    ctl "onboarding next"
    wait_row1 倒數 10 && { sleep 1; shot_win "瞬間移動 使用教學" onboarding-2-countdown; } || echo "  引導第 2 步沒進倒數"
    if waitlog '^EVENT onboarding step 3' "$STATUS" 240; then
      PV_BASE=$(count_lines "^EVENT preview_frame " "$STATUS"); poll 40 0.25 preview_advanced
      shot_win "瞬間移動 使用教學" onboarding-3-try
      ctl toggle
      waitlog '^EVENT onboarding success' "$STATUS" 40 && { sleep 0.8; shot_win "瞬間移動 使用教學" onboarding-3-success; } || echo "  引導第 3 步沒偵測到成功"
    else echo "  沒進第 3 步：$(command grep -E 'onboarding|row1' "$STATUS" | tail -4 | tr '\n' ';')"; fi
  else echo "  引導第 2 步沒出現：$(command grep -E 'onboarding' "$STATUS" | tail -3 | tr '\n' ';')"; fi
  quit_it
  # 引擎崩潰：假引擎（python）送 ready、state live 之後 exit 1（沒有 error／bye 事件）
  # 要等「PHASE error 之後」的 EVENT hud：ready 時已經記過一筆執行中的 HUD，只 grep '^EVENT hud' 會立刻成立，截到換 panel 前的舊 HUD（或已 orderOut 的視窗 ID）
  ENGINE=$CRASH_PY launch crash "$TMP/data-bg" "-u $TMP/crash.py" $look || { echo "App 沒起來"; return; }
  if waitlog '^PHASE error' "$STATUS" 120 && poll 20 0.25 hud_after_error; then shot_hud crash; shot_menu crash; shot_item crash
  else echo "  crash 沒起來：$(tail -3 "$STATUS" | tr '\n' ';')"; fi
  quit_it
  # 待命
  launch standby "$TMP/data-bg" "$VID" $look --login || { echo "App 沒起來"; return; }
  wait_row1 待命 10; shot_menu standby; shot_item standby
  quit_it
  # 錯誤：沒有 --video-file、鏡頭名稱不存在
  launch error "$TMP/data-bg" "--camera-name NoSuchCam" $look || { echo "App 沒起來"; return; }
  if waitlog '^PHASE error' "$STATUS" 120 && waitlog '^EVENT hud' "$STATUS" 20; then shot_hud error; shot_menu error; shot_item error
  else echo "  error 沒起來：$(tail -3 "$STATUS" | tr '\n' ';')"; fi
  quit_it
}
[[ $MODES == light || $MODES == both ]] && run_mode light
[[ $MODES == dark || $MODES == both ]] && run_mode dark
if ((GLYPH_FALLBACK)); then
  # 選單列圖示不在螢幕上：用 render_ui 的字形條（離屏渲染 MenubarGlyph 的四個 PDF，淺／深色各一張；不是真的選單列）
  echo "== 選單列圖示被擠出螢幕 → 字形條（render_ui.swift 離屏渲染）"
  if swiftc -parse-as-library -target arm64-apple-macos26.0 -framework AppKit -framework AVFoundation -framework Carbon \
       $(ls app/Sources/*.swift | command grep -v main.swift) app/tests/render_ui.swift -o "$TMP/render_ui" 2>"$TMP/render_ui.err" \
     && "$TMP/render_ui" "$TMP/render" assets/logo/menubar >/dev/null; then
    cp "$TMP"/render/menubar-glyphs-*.png "$OUT/" && echo "  已存 menubar-glyphs-light／dark.png"
  else echo "  render_ui 編譯或執行失敗：$(tail -3 "$TMP/render_ui.err")"; fi
fi
echo "---- 完成：$OUT"
ls -la "$OUT"
