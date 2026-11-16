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
check() { # check <描述> <條件指令…>
    local desc="$1"; shift
    if "$@"; then pass "$desc"; else fail "$desc"; fi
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
count_lines() { grep -c -- "$1" "$2" 2>/dev/null || true; }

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
launch_shell() {
    IT_TEST_CONTROL="$FIFO" IT_TEST_STATUS="$STATUS" \
    IT_ENGINE="$PY" IT_ENGINE_ARGS="-u $MOCK --tag $TAG" \
        "$BIN" >"$CASE_DIR/shell.out" 2>&1 &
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
          MOCK_IGNORE_QUIT MOCK_EMIT_ERROR MOCK_LOG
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
    if [[ "$(phase)" == standby ]] && ! history_has '^PHASE running' && [[ "$(engines)" == 0 ]]; then
        pass "a 啟動中停止：ready 到了仍是待命、沒有引擎"
    else
        fail "a 啟動中停止：ready 到了仍是待命、沒有引擎" "最後=$(status_last) 引擎數=$(engines) 曾 running=$(history_has '^PHASE running' && echo 是 || echo 否)"
    fi
    end_case
}

case_b() { # 致命錯誤後立刻重新開始（舊引擎結束得很快／很慢）
    local delay
    for delay in 0 1.5; do
        new_case "b$delay"; export MOCK_FAIL=vcam_failed MOCK_FAIL_ONCE="$CASE_DIR/failed-once" MOCK_EXIT_DELAY=$delay
        launch_shell
        wait_phase error 5 || fail "b($delay) 前置：沒進入錯誤" "$(status_last)"
        ctl start
        if wait_phase running 12; then
            sleep 2.5                           # 舊引擎的遲到結束事件若會誤傷新的一次，這段時間內會出現
            if [[ "$(phase)" == running && "$(engines)" == 1 ]]; then
                pass "b 錯誤後立刻重新開始（舊引擎結束延遲 ${delay}s）：新引擎執行中、剛好一個引擎"
            else
                fail "b 錯誤後立刻重新開始（舊引擎結束延遲 ${delay}s）" "最後=$(status_last) 引擎數=$(engines)"
            fi
        else
            fail "b 錯誤後立刻重新開始（舊引擎結束延遲 ${delay}s）：沒進入執行中" "最後=$(status_last) 引擎數=$(engines)"
        fi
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
    ((ok)) && pass "c 換鏡頭後立刻結束：外殼結束、零引擎、沒有再開引擎／碰 OBS" || fail "c 換鏡頭後立刻結束" "$why"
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
    if [[ "$(phase)" == standby ]] && ! history_has '^PHASE error' && [[ "$(engines)" == 0 ]]; then
        pass "d 停止中收到致命錯誤：最後待命、從未進入錯誤"
    else
        fail "d 停止中收到致命錯誤：最後待命、從未進入錯誤" "最後=$(status_last) 曾 error=$(history_has '^PHASE error' && echo 是 || echo 否)"
    fi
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
            if wait_dead "$SHELL_PID" 7 && [[ "$(engines)" == 0 ]]; then
                pass "e 結束 $how / 引擎 ${mode}：外殼與引擎 ${ELAPSED}s 內消失"
            else
                fail "e 結束 $how / 引擎 $mode" "外殼存活=$(alive "$SHELL_PID" && echo 是 || echo 否) 引擎數=$(engines) 等了 ${ELAPSED}s"
            fi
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
    local last; last=$(status_last)
    if [[ "$last" != *不認得的指令* && "$last" == *引擎已結束* ]]; then
        pass "f 舊 bad_command 不會出現在後來的結束原因"
    else
        fail "f 舊 bad_command 不會出現在後來的結束原因" "$last"
    fi
    end_case
}

case_g() { # 結構：phase 只在 transition(to:) 一處被賦值
    local n
    n=$(grep -v '^[[:space:]]*//' "$SRC" | grep -cE '(^|[^A-Za-z_.])(self\.)?phase = ')
    check "g phase 只在一處賦值（transition）— 目前 $n 處" [ "$n" = 1 ]
}

case_a; case_b; case_c; case_d; case_e; case_f; case_g

echo "----"
if ((FAILS == 0)); then echo "ALL PASS"; else echo "$FAILS FAIL"; fi
exit $((FAILS > 0))
