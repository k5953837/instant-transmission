#!/bin/bash
# 外殼引擎生命週期測試：用 mock 引擎 + 外殼的測試控制通道（IT_TEST_CONTROL / IT_TEST_STATUS），不碰真鏡頭、真 OBS。
# 用法：app/tests/lifecycle_test.sh            （先跑 app/build_shell.sh）
# 環境變數：IT_APP=<.app 路徑> 測別的建置；IT_SRC=<AppDelegate.swift 路徑> 給結構檢查用。
# 每個案例印 PASS／FAIL，任一 FAIL 則結束碼非 0；結束時清掉自己開的所有行程與暫存。
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
APP="${IT_APP:-$ROOT/build/瞬間移動.app}"
SRC="${IT_SRC:-$ROOT/app/Sources/AppDelegate.swift}"
BIN="$APP/Contents/MacOS/瞬間移動"
MOCK="$HERE/mock_engine.py"
PY=/usr/bin/python3
TAG="lt$$"                       # 放在引擎參數裡，用 pgrep -f 只數自己開的引擎
WORK="$(mktemp -d "${TMPDIR:-/tmp}/it-lifecycle.XXXXXX")"
SUITE="local.instant-transmission.test"
FAILS=0
SHELL_PID=""

cleanup() {
    [[ -n "$SHELL_PID" ]] && kill -9 "$SHELL_PID" 2>/dev/null
    pkill -9 -f -- "--tag $TAG" 2>/dev/null
    exec 9>&- 2>/dev/null
    defaults delete "$SUITE" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

[[ -x "$BIN" ]] || { echo "找不到外殼 ${BIN}，先跑 app/build_shell.sh"; exit 2; }

# ---------- 小工具 ----------

pass() { echo "PASS $1"; }
fail() { echo "FAIL $1${2:+ — $2}"; FAILS=$((FAILS + 1)); }
check() { # check <描述> <失敗時才顯示的細節（可空字串）> <條件指令…>
    local desc="$1" detail="$2"; shift 2
    if "$@"; then pass "$desc"; else fail "$desc" "$detail"; fi
}

alive() { # alive <pid>：殭屍不算活著
    local s
    s=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')
    [[ -n "$s" && "$s" != Z* ]]
}
engines() { pgrep -f -- "--tag $TAG" | wc -l | tr -d ' '; }
phase() { grep '^PHASE ' "$STATUS" 2>/dev/null | tail -1 | awk '{print $2}'; }
status_last() { grep '^PHASE ' "$STATUS" 2>/dev/null | tail -1; }
history_has() { grep -q -- "$1" "$STATUS" 2>/dev/null; }
# 檔案不存在時 grep -c 不印任何東西：一律補成 0（否則 `== 0` 比對會落空）
count_lines() { local n; n=$(grep -c -- "$1" "$2" 2>/dev/null); echo "${n:-0}"; }
waitlog() { # waitlog <pattern> <檔案> <次數>：每 0.25 秒看一次檔案有沒有符合的行
    local i
    for ((i = 0; i < $3; i++)); do
        grep -q -- "$1" "$2" 2>/dev/null && return 0
        sleep 0.25
    done
    return 1
}

wait_phase() { # wait_phase <階段> <逾時秒>
    local want="$1" limit=$(($2 * 10)) i=0
    while ((i < limit)); do
        [[ "$(phase)" == "$want" ]] && return 0
        sleep 0.1; i=$((i + 1))
    done
    return 1
}
now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }
wait_dead() { # wait_dead <pid> <逾時秒>：用真實時間計，實際花的秒數放在 $ELAPSED
    local pid="$1" limit="$2" t0 t
    t0=$(now)
    while :; do
        t=$(now)
        ELAPSED=$(echo "scale=1; ($t - $t0) / 1" | bc)
        alive "$pid" || return 0
        (( $(echo "$t - $t0 >= $limit" | bc) )) && return 1
        sleep 0.1
    done
}

# new_case <名稱>：開一個全新的 FIFO／狀態檔／mock 記錄；mock 的行為用呼叫前 export 的 MOCK_* 控制
new_case() {
    CASE_DIR="$WORK/$1"
    mkdir -p "$CASE_DIR"
    FIFO="$CASE_DIR/ctl"
    STATUS="$CASE_DIR/status"
    MOCK_LOG="$CASE_DIR/mock.log"
    export MOCK_LOG
    mkfifo "$FIFO"
    : > "$STATUS"
    exec 9<>"$FIFO"            # 自己也持有 FIFO，外殼死了寫入不會卡住
    defaults delete "$SUITE" 2>/dev/null
}
launch_shell() { # launch_shell [App 參數…]（例如 --login）；IT_TEST_HUD_HOLD 這類額外環境變數由呼叫端 export
    # 第一次使用引導：預設明確傳 skip（既有案例不被引導視窗干擾）；ONBOARD_MODE=force 強制顯示、=unset 傳 unset（走真正的「第一次啟動」判斷）、
    # =omit 完全不傳（驗證「測試模式沒設就是 skip」，見 p5）。外殼在測試模式沒設時預設 skip，所以要走第一次啟動判斷一定要傳 unset。
    # 相機權限：預設 authorized（引導第 1 步自動跳過）；CAMERA_AUTH=denied|notDetermined 模擬其他狀態（只在測試鉤子啟用時生效，不會跳系統視窗）。
    local ob=()
    [[ "${ONBOARD_MODE:-skip}" != omit ]] && ob=("IT_TEST_ONBOARDING=${ONBOARD_MODE:-skip}")
    env ${ob[@]+"${ob[@]}"} IT_TEST_CAMERA_AUTH="${CAMERA_AUTH:-authorized}" \
    IT_TEST_CONTROL="$FIFO" IT_TEST_STATUS="$STATUS" \
    IT_ENGINE="$PY" IT_ENGINE_ARGS="-u $MOCK --tag $TAG" \
        "$BIN" "$@" >"$CASE_DIR/shell.out" 2>&1 &
    SHELL_PID=$!
}
ctl() { echo "$1" >&9; }
mock_pid() { grep '^PID ' "$MOCK_LOG" 2>/dev/null | tail -1 | awk '{print $2}'; }
end_case() { # 收掉這個案例殘留的外殼與引擎，清掉 MOCK_* 設定
    if [[ -n "$SHELL_PID" ]] && alive "$SHELL_PID"; then
        ctl quit
        wait_dead "$SHELL_PID" 9 || kill -9 "$SHELL_PID" 2>/dev/null
    fi
    [[ -n "$SHELL_PID" ]] && wait "$SHELL_PID" 2>/dev/null
    SHELL_PID=""
    pkill -9 -f -- "--tag $TAG" 2>/dev/null
    exec 9>&-
    unset MOCK_FAIL MOCK_FAIL_ONCE MOCK_FAIL_DELAY MOCK_EXIT_DELAY MOCK_READY_DELAY MOCK_QUIT_DELAY \
          MOCK_IGNORE_QUIT MOCK_EMIT_ERROR MOCK_RUN_FAIL MOCK_LOG MOCK_STEP MOCK_PREVIEW_FAIL MOCK_BG_FAIL \
          IT_DATA_DIR ONBOARD_MODE CAMERA_AUTH
}

# ---------- 案例 ----------

case_a() { # 啟動中按停止，遲到的 ready 不能把狀態拉回執行中
    new_case a; export MOCK_READY_DELAY=2
    launch_shell
    wait_phase starting 5 || fail "a 前置：沒進入啟動中" "$(status_last)"
    sleep 0.5
    ctl stop
    wait_phase standby 8 || fail "a 前置：沒回到待命" "$(status_last)"
    sleep 2.5                                   # 讓遲到的 ready（約第 2 秒送出）有機會作怪
    local ok=0
    [[ "$(phase)" == standby ]] && ! history_has '^PHASE running' && [[ "$(engines)" == 0 ]] && ok=1
    check "a 啟動中停止：ready 到了仍是待命、沒有引擎" \
        "最後=$(status_last) 引擎數=$(engines) 曾 running=$(history_has '^PHASE running' && echo 是 || echo 否)" \
        [ "$ok" = 1 ]
    end_case
}

case_b() { # 致命錯誤後立刻重新開始（舊引擎結束得很快／很慢）
    local delay
    for delay in 0 1.5; do
        new_case "b$delay"; export MOCK_FAIL=vcam_failed MOCK_FAIL_ONCE="$CASE_DIR/failed-once" MOCK_EXIT_DELAY=$delay
        launch_shell
        wait_phase error 5 || fail "b($delay) 前置：沒進入錯誤" "$(status_last)"
        ctl start
        local ok=0
        if wait_phase running 12; then
            sleep 2.5                           # 舊引擎的遲到結束事件若會誤傷新的一次，這段時間內會出現
            [[ "$(phase)" == running && "$(engines)" == 1 ]] && ok=1
        fi
        check "b 錯誤後立刻重新開始（舊引擎結束延遲 ${delay}s）：新引擎執行中、剛好一個引擎" \
            "最後=$(status_last) 引擎數=$(engines)" [ "$ok" = 1 ]
        end_case
    done
}

case_c() { # 換鏡頭（停止後重啟）途中立刻結束：不得再啟動引擎、不得去關 OBS
    new_case c; export MOCK_QUIT_DELAY=1
    launch_shell
    wait_phase running 8 || fail "c 前置：沒進入執行中" "$(status_last)"
    local obs_before
    obs_before=$(count_lines 'EVENT obs_quit_invoked' "$STATUS")
    ctl "camera Foo"
    ctl quit
    local ok=1 why=""
    wait_dead "$SHELL_PID" 7 || { ok=0; why="外殼 7 秒內沒結束;"; }
    [[ "$(engines)" == 0 ]] || { ok=0; why="$why 殘留引擎 $(engines);"; }
    [[ "$(count_lines 'EVENT obs_quit_invoked' "$STATUS")" == "$obs_before" ]] || { ok=0; why="$why 結束途中又走了 OBS 路徑;"; }
    [[ "$(count_lines '^ARGS ' "$MOCK_LOG")" == 1 ]] || { ok=0; why="$why 引擎被啟動了 $(count_lines '^ARGS ' "$MOCK_LOG") 次;"; }
    check "c 換鏡頭後立刻結束：外殼結束、零引擎、沒有再開引擎／碰 OBS" "$why" [ "$ok" = 1 ]
    end_case
}

case_d() { # 停止中收到致命錯誤：不能翻成錯誤
    new_case d; export MOCK_FAIL=vcam_failed MOCK_FAIL_DELAY=1.5
    launch_shell
    wait_phase starting 5 || fail "d 前置：沒進入啟動中" "$(status_last)"
    sleep 0.3
    ctl stop
    wait_phase standby 8 || fail "d 前置：沒回到待命" "$(status_last)"
    sleep 1
    local ok=0
    [[ "$(phase)" == standby ]] && ! history_has '^PHASE error' && [[ "$(engines)" == 0 ]] && ok=1
    check "d 停止中收到致命錯誤：最後待命、從未進入錯誤" \
        "最後=$(status_last) 曾 error=$(history_has '^PHASE error' && echo 是 || echo 否)" [ "$ok" = 1 ]
    end_case
}

case_e() { # 結束矩陣：FIFO quit／SIGTERM／SIGINT × 正常／引擎忽略 quit，7 秒內外殼與引擎都要消失
    local how mode
    for how in quit TERM INT; do
        for mode in normal ignore; do
            new_case "e-$how-$mode"
            [[ $mode == ignore ]] && export MOCK_IGNORE_QUIT=1
            launch_shell
            if ! wait_phase running 8; then
                fail "e $how/$mode 前置：沒進入執行中" "$(status_last)"; end_case; continue
            fi
            case $how in
                quit) ctl quit ;;
                *) kill -"$how" "$SHELL_PID" ;;
            esac
            local ok=0
            wait_dead "$SHELL_PID" 7 && [[ "$(engines)" == 0 ]] && ok=1
            check "e 結束 $how / 引擎 ${mode}：外殼與引擎 7 秒內消失（實際 ${ELAPSED}s）" \
                "外殼存活=$(alive "$SHELL_PID" && echo 是 || echo 否) 引擎數=$(engines)" [ "$ok" = 1 ]
            end_case
        done
    done
}

case_f() { # 舊的 bad_command 不能被當成之後引擎被殺的原因
    new_case f; export MOCK_EMIT_ERROR=bad_command
    launch_shell
    wait_phase running 8 || fail "f 前置：沒進入執行中" "$(status_last)"
    sleep 0.7                                   # 讓 bad_command 事件送達
    local pid; pid=$(mock_pid)
    [[ -n "$pid" ]] && kill -9 "$pid"
    wait_phase error 5 || fail "f 前置：引擎被殺後沒進入錯誤" "$(status_last)"
    local last ok=0
    last=$(status_last)
    [[ "$last" != *不認得的指令* && "$last" == *意外停止* && "$last" != *代碼* ]] && ok=1
    check "f 舊 bad_command 不會出現在後來的結束原因（白話說明、沒有結束代碼）" "$last" [ "$ok" = 1 ]
    end_case
}

case_g() { # 結構：phase 只在 transition(to:) 一處被賦值
    local n
    n=$(grep -v '^[[:space:]]*//' "$SRC" | grep -cE '(^|[^A-Za-z_.])(self\.)?phase = ')
    check "g phase 只在一處賦值（transition）" "目前 $n 處" [ "$n" = 1 ]
}

case_h() { # 執行中收到 vcam_failed：顯示白話原因與「另一個程式搶走」的下一步（不放引擎的原文），不是啟動失敗的文字
    new_case h; export MOCK_RUN_FAIL=vcam_failed
    launch_shell
    wait_phase running 8 || fail "h 前置：沒進入執行中" "$(status_last)"
    wait_phase error 8 || fail "h 前置：沒進入錯誤" "$(status_last)"
    local last ok=0
    last=$(status_last)
    [[ "$last" == *虛擬鏡頭意外結束* && "$last" == *另一個程式搶走了虛擬鏡頭* && "$last" == *"關掉它後按「重新開始」"* \
        && "$last" != *子程序* && "$last" != *"OBS Virtual Camera 開不起來"* ]] && ok=1
    check "h 執行中 vcam_failed：白話原因與搶走虛擬鏡頭的下一步（沒有引擎原文）" "$last" [ "$ok" = 1 ]
    end_case
}

# err_restart <案例名> <控制指令> [額外要出現在 mock 記錄的 pattern]：引擎在 no_camera 錯誤後，送控制指令要讓新引擎啟動並進入執行中
# （剛好一個引擎、mock 共啟動兩次）；有給 pattern 時，mock 記錄（新引擎的參數）還要符合它。
err_restart() {
    local name="$1" cmd="$2" extra="${3:-}" ok=0
    new_case "$name"; export MOCK_FAIL=no_camera MOCK_FAIL_ONCE="$CASE_DIR/failed-once"
    launch_shell
    wait_phase error 5 || fail "$name 前置：沒進入錯誤" "$(status_last)"
    ctl "$cmd"
    if wait_phase running 12; then
        sleep 1
        [[ "$(phase)" == running && "$(engines)" == 1 && "$(count_lines '^ARGS ' "$MOCK_LOG")" == 2 ]] && ok=1
        [[ -z "$extra" ]] || grep -q -- "$extra" "$MOCK_LOG" || ok=0
    fi
    check "$name 錯誤後「$cmd」：新引擎啟動並進入執行中${extra:+（mock 記錄含 $extra）}" \
        "最後=$(status_last) 引擎數=$(engines) 啟動次數=$(count_lines '^ARGS ' "$MOCK_LOG")" [ "$ok" = 1 ]
    end_case
}

case_i() { # 錯誤（引擎已消失）時選鏡頭：要用新鏡頭重啟引擎，即使選的是跟目前設定相同的「自動」；手動再開 App（reopen）也一樣
    err_restart i "camera auto"
    err_restart i2 "camera Foo" '--camera-name Foo'
    # 手動再開 App（雙擊／Spotlight → applicationShouldHandleReopen）：錯誤時也要重新開始輸出
    err_restart i3 reopen
}

case_j() { # IT_DATA_DIR 覆蓋資料夾；IT_ENGINE_ARGS 在沒設 IT_ENGINE 時也要生效（接在標準參數後面）
    new_case j
    local fake="$CASE_DIR/fake-app"
    mkdir -p "$fake/Contents/MacOS" "$fake/Contents/Resources/engine"
    cp "$APP/Contents/Info.plist" "$fake/Contents/"
    cp "$BIN" "$fake/Contents/MacOS/"
    cp "$MOCK" "$fake/Contents/Resources/engine/mock.py"
    printf '#!/usr/bin/python3\nimport os,sys\nos.execv("/usr/bin/python3",["python3","-u",os.path.join(os.path.dirname(__file__),"mock.py")]+sys.argv[1:])\n' > "$fake/Contents/Resources/engine/engine"
    chmod +x "$fake/Contents/Resources/engine/engine"
    IT_TEST_ONBOARDING=skip IT_TEST_CONTROL="$FIFO" IT_TEST_STATUS="$STATUS" IT_DATA_DIR="$CASE_DIR/data" IT_ENGINE_ARGS="--tag $TAG --marker-x" \
        "$fake/Contents/MacOS/瞬間移動" >"$CASE_DIR/shell.out" 2>&1 &
    SHELL_PID=$!
    wait_phase running 8 || fail "j 前置：沒進入執行中" "$(status_last)"
    local args ok=0
    args=$(grep '^ARGS ' "$MOCK_LOG" | tail -1)
    [[ "$args" == *"--data-dir $CASE_DIR/data/"* && "$args" == *"--fx manga --tag $TAG --marker-x" ]] && ok=1
    check "j IT_DATA_DIR 生效、IT_ENGINE_ARGS 接在標準參數後（內建引擎）" "$args" [ "$ok" = 1 ]
    end_case
}

case_k() { # 啟動提示（HUD）與 ⌃⌥⌘M 選單：ready 後出現 HUD、--login 待命不出現、FIFO popup 與熱鍵走同一個動作
    new_case k; export IT_DATA_DIR="$CASE_DIR/data"   # k1b 的「使用教學…」會開引導（第 2 步要求預覽檔）：用案例自己的資料夾，不碰使用者的
    launch_shell
    wait_phase running 8 || fail "k 前置：沒進入執行中" "$(status_last)"
    local hud ok=0
    waitlog '^EVENT hud 瞬間移動：輸出中' "$STATUS" 20
    hud=$(grep '^EVENT hud ' "$STATUS" | head -1)
    [[ "$hud" == *瞬間移動：輸出中* && "$hud" == *"⌃⌥⌘T"* && "$hud" == *"⌃⌥⌘M"* ]] && ok=1
    check "k1 ready 後顯示 HUD（輸出中＋兩個熱鍵）" "$hud" [ "$ok" = 1 ]
    ctl onboarding   # 選單「使用教學…」：記錄 EVENT onboarding_requested，並開引導視窗（相機已授權 → 直接第 2 步）
    check "k1b 「使用教學…」→ EVENT onboarding_requested、引導視窗開在第 2 步（相機已授權就跳過第 1 步）" "$(tail -4 "$STATUS")" \
        waitlog '^EVENT onboarding step 2' "$STATUS" 20
    ctl "onboarding close"
    check "k1c 引導視窗可關（EVENT onboarding close）、關掉不影響執行中" "$(tail -3 "$STATUS") 階段=$(phase)" \
        waitlog '^EVENT onboarding close' "$STATUS" 20
    ctl popup
    check "k2 FIFO popup → EVENT popup" "$(tail -3 "$STATUS")" waitlog '^EVENT popup' "$STATUS" 20
    ctl popup                                   # 選單開著時再按一次＝收起來，不會開第二個
    # 先確認選單真的是被第二次 popup 收起來的（menuDidClose 寫的 EVENT menu_closed），之後才送 cancelmenu；
    # 否則 cancelmenu 會把「第二次 popup 沒收起來」的 bug 蓋掉。cancelmenu 只當保險，免得前面失敗時選單一直開著。
    local closed=0
    waitlog '^EVENT menu_closed' "$STATUS" 20 && closed=1
    ctl cancelmenu
    sleep 0.3
    ok=0
    [[ "$closed" == 1 && "$(count_lines '^EVENT popup' "$STATUS")" == 1 \
        && "$(count_lines '^EVENT menu_closed' "$STATUS")" == 1 && "$(phase)" == running ]] && ok=1
    check "k3 選單開著再按一次是收起來（先看到 menu_closed、才送 cancelmenu；只記一次 popup）、外殼仍在執行中" \
        "menu_closed（cancelmenu 之前）=$closed popup 次數=$(count_lines '^EVENT popup' "$STATUS") menu_closed 次數=$(count_lines '^EVENT menu_closed' "$STATUS") 階段=$(phase)" [ "$ok" = 1 ]
    end_case

    new_case k2
    launch_shell --login
    sleep 1.5
    ok=0
    [[ ( -z "$(phase)" || "$(phase)" == standby ) && "$(count_lines '^EVENT hud' "$STATUS")" == 0 ]] && ok=1
    check "k4 --login 待命：沒有 HUD" "階段=$(phase) HUD 次數=$(count_lines '^EVENT hud' "$STATUS")" [ "$ok" = 1 ]
    ctl start
    wait_phase running 8 || fail "k4 前置：按開始後沒進入執行中" "$(status_last)"
    check "k5 按開始之後 ready → 顯示 HUD" "$(tail -3 "$STATUS")" waitlog '^EVENT hud 瞬間移動：輸出中' "$STATUS" 20
    end_case

    new_case k3; export MOCK_FAIL=no_camera
    launch_shell
    wait_phase error 5 || fail "k6 前置：沒進入錯誤" "$(status_last)"
    check "k6 致命錯誤 → HUD 顯示簡短原因與下一步" "$(grep '^EVENT hud' "$STATUS" | head -1)" \
        waitlog '^EVENT hud 瞬間移動：找不到有畫面的鏡頭 | 確認 iPhone.* | ⌃⌥⌘M 叫出選單 → 重新開始' "$STATUS" 20
    end_case
}

# ---------- 預覽視窗與第一次使用引導（mock 引擎的合成畫面；資料夾一律用案例自己的，不碰使用者的背景圖與預覽檔）----------

poll() { # poll <次數> <間隔秒> <指令…>：最多試這麼多次，成功回 0
    local n=$1 s=$2 i
    shift 2
    for ((i = 0; i < n; i++)); do
        "$@" && return 0
        sleep "$s"
    done
    return 1
}
# 狀態檔（$STATUS）與 mock 記錄（$MOCK_LOG）的小查詢
frame_seqs() { grep '^EVENT preview_frame ' "$STATUS" | awk '{print $3}' | tr '\n' ' '; }
frame_count() { count_lines '^EVENT preview_frame ' "$STATUS"; }
st_count() { count_lines "$1" "$STATUS"; }                       # st_count <pattern>
st_is() { [[ "$(st_count "$1")" == "$2" ]]; }                    # st_is <pattern> <次數>
mock_cmds() { count_lines "^CMD $1\$" "$MOCK_LOG"; }
mock_is() { [[ "$(mock_cmds "$1")" == "$2" ]]; }                 # mock_is <指令> <次數>
has_st() { grep -q -- "$1" "$STATUS" 2>/dev/null; }
has_mock() { grep -q -- "$1" "$MOCK_LOG" 2>/dev/null; }
frames_advanced() { # 至少兩筆 preview_frame，而且最後一筆的 seq 比第一筆大
    (( $(frame_count) >= 2 )) && awk '/^EVENT preview_frame /{a[++i]=$3} END{exit !(a[i]>a[1])}' "$STATUS"
}
frames_above() { (( $(frame_count) > $1 )); }
no_engine_args() { [[ "$(count_lines '^ARGS ' "$MOCK_LOG")" == 0 ]]; }
is_standby_or_none() { [[ -z "$(phase)" || "$(phase)" == standby ]]; }

case_l() { # 預覽視窗：顯示預覽 → 視窗開、畫面更新（seq 遞增）；使用者關視窗 → 送 preview off；再開能重新連上
    new_case l; export IT_DATA_DIR="$CASE_DIR/data"
    launch_shell
    wait_phase running 8 || fail "l 前置：沒進入執行中" "$(status_last)"
    ctl preview                                 # 等於選單「顯示預覽」
    check "l1 顯示預覽 → 外殼開預覽視窗（EVENT preview_window open）" "$(tail -4 "$STATUS")" \
        poll 80 0.25 has_st '^EVENT preview_window open'
    check "l1b 引擎收到 preview on 並回 preview 事件" "mock=$(grep '^CMD preview' "$MOCK_LOG" | tr '\n' ';')" \
        poll 40 0.25 has_st '^EVENT preview 1'
    check "l2 畫面更新：preview_frame 的 seq 遞增（至少兩筆、最後一筆比第一筆大；mock 15 fps、每 15 幀記一次）" "seq=$(frame_seqs)" \
        poll 40 0.25 frames_advanced
    ctl "preview close"                          # 等於使用者按預覽視窗的關閉鈕
    check "l3 關預覽視窗 → 引擎收到 preview off" "mock=$(grep '^CMD preview' "$MOCK_LOG" | tr '\n' ';')" \
        poll 40 0.25 has_mock '^CMD preview off'
    check "l3b 視窗關閉事件（EVENT preview_window close）與引擎的 preview off 確認" "$(grep -E 'preview' "$STATUS" | tail -4 | tr '\n' ';')" \
        poll 40 0.25 st_is '^EVENT preview 0' 1
    check "l3c preview_window close 已記錄一次" "$(grep preview_window "$STATUS" | tr '\n' ';')" st_is '^EVENT preview_window close' 1
    sleep 1.5                                    # 關了之後不該再有新畫面事件（負面檢查，沒有可輪詢的條件）
    local n0 n1 ok=0
    n0=$(frame_count)
    sleep 1.5
    n1=$(frame_count)
    [[ "$n1" == "$n0" && ! -e "$IT_DATA_DIR/preview.bin" ]] && ok=1
    check "l4 關掉之後畫面不再更新（preview_frame 筆數 $n0→$n1 不變）、共享檔已刪" "筆數 $n0→$n1 檔案=$(ls "$IT_DATA_DIR" 2>&1 | tr '\n' ' ')" [ "$ok" = 1 ]
    ctl preview                                  # 再開：引擎換新檔、外殼重新 mmap
    check "l5 再開預覽：視窗第二次開、畫面又開始更新（重新連上新檔）" "open 次數=$(st_count '^EVENT preview_window open') 畫面筆數=$(frame_count)" \
        poll 40 0.25 frames_above "$n1"
    check "l5b 視窗第二次開" "open 次數=$(st_count '^EVENT preview_window open')" st_is '^EVENT preview_window open' 2
    ctl preview                                  # 用選單取消勾選（程式端收起）
    check "l6 取消勾選 → 視窗收起（第二次 preview_window close）、引擎第二次收到 preview off" \
        "close=$(st_count '^EVENT preview_window close') off=$(mock_cmds 'preview off')" \
        poll 40 0.25 mock_is 'preview off' 2
    check "l6b 第二次 preview_window close" "close=$(st_count '^EVENT preview_window close')" st_is '^EVENT preview_window close' 2
    end_case
}

case_m() { # 第一次使用引導（強制顯示、相機已授權）：第 1 步自動跳過 → 第 2 步拍背景（rebg 倒數）→ 第 3 步 mock 送 gone → 完成
    new_case m; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=force MOCK_STEP=0.2
    launch_shell
    check "m1 強制顯示：相機已授權 → 第 1 步自動跳過、直接第 2 步" "$(grep onboarding "$STATUS" | tr '\n' ';')" \
        poll 120 0.25 has_st '^EVENT onboarding step 2'
    wait_phase running 8 || fail "m 前置：沒進入執行中" "$(status_last)"
    check "m1b 沒有出現第 1 步" "$(grep onboarding "$STATUS" | tr '\n' ';')" st_is '^EVENT onboarding step 1' 0
    check "m2 第 2 步要求預覽：引擎收到 preview on 並回事件" "mock=$(grep '^CMD' "$MOCK_LOG" | tr '\n' ';')" \
        poll 40 0.25 has_st '^EVENT preview 1'
    check "m2b 沒勾選「顯示預覽」→ 不開預覽視窗（引導內嵌的預覽不是獨立視窗）" "視窗 open 次數=$(st_count '^EVENT preview_window open')" \
        st_is '^EVENT preview_window open' 0
    check "m2c 引導內嵌預覽讀得到畫面（preview_frame 有紀錄）" "seq=$(frame_seqs)" poll 40 0.25 has_st '^EVENT preview_frame '
    ctl "onboarding next"                        # 第 2 步主要按鈕＝開始倒數（送 rebg）
    check "m3 拍背景：rebg → mock 倒數 5→1 → bg_saved → 進入第 3 步" "$(grep -E 'onboarding|row1' "$STATUS" | tail -8 | tr '\n' ';')" \
        poll 160 0.25 has_st '^EVENT onboarding step 3'
    local ok=0
    [[ "$(mock_cmds rebg)" == 1 && -s "$IT_DATA_DIR/background.png" ]] && ok=1
    check "m3b mock 收到 rebg、背景檔存好" "mock=$(grep '^CMD' "$MOCK_LOG" | tr '\n' ';')" [ "$ok" = 1 ]
    check "m3c 倒數事件經外殼出現在第一行（倒數 5…1，至少 5 筆）" "$(grep '^EVENT row1 倒數' "$STATUS" | tr '\n' ';')" \
        [ "$(st_count '^EVENT row1 倒數')" -ge 5 ]
    ctl "onboarding next"                        # 還沒成功就按「完成」：沒有作用
    sleep 0.5
    check "m4 第 3 步還沒消失時按完成沒有作用（沒有 done）" "$(grep onboarding "$STATUS" | tail -3 | tr '\n' ';')" st_is '^EVENT onboarding done' 0
    ctl toggle                                   # 等於使用者做手勢：mock 走 vanishing → gone
    check "m5 第 3 步：state gone → 成功（EVENT onboarding success）" "$(grep -E 'state|onboarding' "$STATUS" | tail -5 | tr '\n' ';')" \
        poll 80 0.25 has_st '^EVENT onboarding success'
    ctl "onboarding next"                        # 完成
    check "m6 完成 → EVENT onboarding done，接著視窗關閉（onboarding close）" "$(grep onboarding "$STATUS" | tail -4 | tr '\n' ';')" \
        poll 80 0.25 has_st '^EVENT onboarding close'
    check "m6b 有 done、而且 done 在 close 之前" "$(grep -n 'onboarding' "$STATUS" | tail -4 | tr '\n' ';')" \
        awk '/^EVENT onboarding done/{d=NR} /^EVENT onboarding close/{c=NR} END{exit !(d && c && d<c)}' "$STATUS"
    check "m7 引導結束不再需要預覽 → 引擎收到 preview off" "mock=$(grep '^CMD preview' "$MOCK_LOG" | tr '\n' ';')" \
        poll 40 0.25 has_mock '^CMD preview off'
    check "m7b 外殼仍在執行中" "階段=$(phase)" [ "$(phase)" = running ]
    end_case
}

case_n() { # 引導中途關閉：不算完成、不影響輸出、預覽需求收回、可重開
    new_case n; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=force
    launch_shell
    poll 120 0.25 has_st '^EVENT onboarding step 2' || fail "n 前置：沒有第 2 步" "$(grep onboarding "$STATUS" | tr '\n' ';')"
    wait_phase running 8 || fail "n 前置：沒進入執行中" "$(status_last)"
    poll 40 0.25 has_st '^EVENT preview 1'
    ctl "onboarding close"
    check "n1 中途關閉：預覽需求收回（引擎收到 preview off）" "$(grep onboarding "$STATUS" | tr '\n' ';') mock=$(grep '^CMD preview' "$MOCK_LOG" | tr '\n' ';')" \
        poll 40 0.25 has_mock '^CMD preview off'
    local ok=0
    [[ "$(st_count '^EVENT onboarding close')" == 1 && "$(st_count '^EVENT onboarding done')" == 0 && "$(phase)" == running ]] && ok=1
    check "n1b 有 onboarding close、沒有 done、外殼仍在執行中" "$(grep onboarding "$STATUS" | tr '\n' ';') 階段=$(phase)" [ "$ok" = 1 ]
    ctl toggle                                   # 外殼其餘功能照常（沒有背景檔：mock 回 no_bg 不消失，這裡只確認指令送得到、外殼沒事）
    sleep 0.5
    ok=0
    [[ "$(phase)" == running ]] && has_mock '^CMD toggle' && ok=1
    check "n2 關掉引導後外殼仍在執行中、引擎收到 toggle" "階段=$(phase) toggle=$(mock_cmds toggle)" [ "$ok" = 1 ]
    ctl "onboarding"                             # 「使用教學…」可以再開
    check "n3 關掉之後選單「使用教學…」可重開（第二次 step 2）" "$(grep 'onboarding step' "$STATUS" | tr '\n' ';')" \
        poll 40 0.25 st_is '^EVENT onboarding step 2' 2
    end_case
}

case_o() { # 相機權限：notDetermined → 按「允許相機」→ 授權後才啟動引擎、進第 2 步；denied → 停在第 1 步、「打開系統設定」只記錄
    new_case o; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=force CAMERA_AUTH=notDetermined
    launch_shell
    poll 120 0.25 has_st '^EVENT onboarding step 1' || fail "o 前置：沒有第 1 步" "$(tail -3 "$STATUS")"
    sleep 1.5                                    # 負面檢查：授權前引擎不該啟動（沒有可輪詢的條件）
    local ok=0
    no_engine_args && is_standby_or_none && ok=1
    check "o1 notDetermined：第 1 步顯示、授權前引擎沒有啟動（沒有 ARGS 記錄、仍是待命）" "階段=$(phase) ARGS=$(count_lines '^ARGS ' "$MOCK_LOG")" [ "$ok" = 1 ]
    ctl "onboarding next"                        # 「允許相機」（模擬授權）
    check "o2 按「允許相機」→ 授權 → 第 2 步" "$(grep onboarding "$STATUS" | tr '\n' ';')" poll 120 0.25 has_st '^EVENT onboarding step 2'
    check "o2b 引擎在授權之後才啟動、進入執行中" "階段=$(phase)" wait_phase running 12
    end_case

    new_case o3; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=force CAMERA_AUTH=denied
    launch_shell
    poll 120 0.25 has_st '^EVENT onboarding step 1' || fail "o3 前置：沒有第 1 步" "$(tail -3 "$STATUS")"
    ctl "onboarding next"                        # 「打開系統設定」（測試中只記錄、不真的開）
    poll 40 0.25 has_st '^EVENT onboarding open_settings'
    sleep 1.5
    ok=0
    [[ "$(st_count '^EVENT onboarding open_settings')" == 1 && "$(st_count '^EVENT onboarding step 2')" == 0 ]] && no_engine_args && ok=1
    check "o3 denied：停在第 1 步、按「打開系統設定」只記錄 open_settings、引擎仍沒啟動" "$(grep onboarding "$STATUS" | tr '\n' ';') ARGS=$(count_lines '^ARGS ' "$MOCK_LOG")" [ "$ok" = 1 ]
    end_case
}

case_p() { # 第一次啟動判斷：沒設 IT_TEST_ONBOARDING 時，乾淨網域的手動啟動會顯示、記下之後不再顯示；--login 不顯示
    new_case p; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=unset
    launch_shell
    check "p1 第一次手動啟動（乾淨網域、沒設 IT_TEST_ONBOARDING）→ 自動顯示引導（正向對照）" "$(tail -3 "$STATUS")" \
        poll 120 0.25 has_st '^EVENT onboarding step 2'
    ctl "onboarding close"
    waitlog '^EVENT onboarding close' "$STATUS" 20
    ctl quit
    wait_dead "$SHELL_PID" 9 || kill -9 "$SHELL_PID" 2>/dev/null
    wait "$SHELL_PID" 2>/dev/null
    : > "$STATUS"                                # 同一個網域再啟動一次（不清 defaults）
    launch_shell
    wait_phase running 8 || fail "p2 前置：第二次啟動沒進入執行中" "$(status_last)"
    sleep 2                                      # 負面檢查：記下之後不再自動出現
    check "p2 同一網域第二次啟動 → 不再自動顯示（onboardingDone 已記）" "$(grep onboarding "$STATUS" | tr '\n' ';')" \
        st_is '^EVENT onboarding step' 0
    end_case

    new_case p3; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=unset
    launch_shell --login
    sleep 2.5                                    # 負面檢查：--login 待命，不該跳引導
    local ok=0
    [[ "$(st_count '^EVENT onboarding')" == 0 ]] && is_standby_or_none && ok=1
    check "p3 --login（乾淨網域）→ 不顯示引導、仍是待命" "$(grep onboarding "$STATUS" | tr '\n' ';') 階段=$(phase)" [ "$ok" = 1 ]
    end_case

    new_case p4; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=force
    launch_shell --login
    sleep 2.5
    check "p4 --login 即使強制顯示也不顯示（登入時啟動不打擾）" "$(grep onboarding "$STATUS" | tr '\n' ';')" st_is '^EVENT onboarding step' 0
    end_case

    new_case p5; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=omit
    launch_shell
    wait_phase running 8 || fail "p5 前置：沒進入執行中" "$(status_last)"
    sleep 1.5                                    # 負面檢查：不該自動跳引導
    check "p5 測試模式沒設 IT_TEST_ONBOARDING（乾淨網域＝第一次）→ 預設 skip、不顯示引導" "$(grep onboarding "$STATUS" | tr '\n' ';')" \
        st_is '^EVENT onboarding' 0
    end_case
}

case_q() { # 第 2 步背景存檔失敗：顯示一行提示、主要按鈕仍可按（重按＝重試，mock 收到第二次 rebg）、不會跳到第 3 步
    new_case q; export IT_DATA_DIR="$CASE_DIR/data" ONBOARD_MODE=force MOCK_STEP=0.1 MOCK_BG_FAIL=1
    launch_shell
    poll 120 0.25 has_st '^EVENT onboarding step 2' || fail "q 前置：沒有第 2 步" "$(grep onboarding "$STATUS" | tr '\n' ';')"
    wait_phase running 8 || fail "q 前置：沒進入執行中" "$(status_last)"
    ctl "onboarding next"                        # 開始倒數（送 rebg）；mock 倒數結束後回 bg_save_failed
    check "q1 背景沒存成功 → 第 2 步出現提示（EVENT onboarding bg_save_failed）" "$(grep -E 'onboarding|row1' "$STATUS" | tail -6 | tr '\n' ';')" \
        poll 80 0.25 has_st '^EVENT onboarding bg_save_failed'
    sleep 0.5
    local ok=0
    [[ "$(st_count '^EVENT onboarding step 3')" == 0 && ! -e "$IT_DATA_DIR/background.png" && "$(phase)" == running ]] && ok=1
    check "q1b 留在第 2 步（沒有第 3 步、沒有背景檔）、外殼仍在執行中" "$(grep onboarding "$STATUS" | tr '\n' ';') 階段=$(phase)" [ "$ok" = 1 ]
    ctl "onboarding next"                        # 主要按鈕仍可按：重試
    check "q2 重按「開始倒數」＝重試：mock 第二次收到 rebg" "mock=$(grep '^CMD' "$MOCK_LOG" | tr '\n' ';')" \
        poll 40 0.25 mock_is rebg 2
    check "q2b 再失敗時提示再出現一次（倒數開始時舊提示已清掉）" "bg_save_failed 次數=$(st_count '^EVENT onboarding bg_save_failed')" \
        poll 80 0.25 st_is '^EVENT onboarding bg_save_failed' 2
    end_case
}

case_a; case_b; case_c; case_d; case_e; case_f; case_g; case_h; case_i; case_j; case_k; case_l; case_m; case_n; case_o; case_p; case_q

echo "----"
if ((FAILS == 0)); then echo "ALL PASS"; else echo "$FAILS FAIL"; fi
exit $((FAILS > 0))
