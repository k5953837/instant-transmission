#!/bin/bash
# 請一個 macOS App 結束，並等到它的行程真的消失。
# 用法：scripts/quit_app.sh <bundle-id> <執行檔路徑> [--kill]
#   流程：osascript quit（最多等 2 秒）→ SIGTERM（外殼會走正常的結束流程，最多等 12 秒）→ 加了 --kill 才送 SIGKILL。
#   為什麼 2 秒就改送 SIGTERM：App 的選單開著時（選單追蹤迴圈不處理 Apple Event）quit 會一直卡著，實測 SIGTERM 才走得通
#   （外殼的訊號處理排在 .common 模式的 run loop 上，追蹤迴圈裡也會跑）；SIGTERM 與 quit 進的是同一條 NSApp.terminate 結束流程，早送沒有副作用。
#   沒加 --kill 又還沒結束：印出剩下的 pid、結束碼 1（強制 SIGKILL 會留下孤兒引擎，只有自己開的測試實例才該用）。
# 「執行檔路徑」用來找行程（pgrep -f 比對整條命令列），所以包內引擎與 multiprocessing 子程序只要命令列以這個路徑開頭也算。
set -u

BUNDLE_ID=${1:?用法: quit_app.sh <bundle-id> <執行檔路徑> [--kill]}
EXE=${2:?用法: quit_app.sh <bundle-id> <執行檔路徑> [--kill]}
KILL=0; [[ ${3:-} == --kill ]] && KILL=1

# 只比對「命令列開頭就是這個路徑」：本腳本自己的命令列（bash scripts/quit_app.sh … <路徑>）也含這個路徑，不錨定會把自己算進去
pids() { pgrep -f -- "^$EXE" || true; }
# wait_gone <秒>：每 0.1 秒看一次，行程全消失回 0
wait_gone() {
  local i
  for ((i = 0; i < $1 * 10; i++)); do
    [[ -z "$(pids)" ]] && return 0
    sleep 0.1
  done
  return 1
}

[[ -z "$(pids)" ]] && exit 0
echo "結束正在執行的 $EXE"
# osascript 放背景：App 的選單開著時（選單追蹤迴圈不處理 Apple Event）它會一直卡著不返回（實測超過 2 分鐘），不能讓它拖長「最多等 2 秒」
osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 &
OSA_PID=$!
if ! wait_gone 2; then
  kill "$OSA_PID" 2>/dev/null || true
  wait "$OSA_PID" 2>/dev/null || true   # 收掉背景工作，免得 bash 在輸出裡印 Terminated
  echo "2 秒內沒結束（選單開著時 Apple Event 不會被處理），改送 SIGTERM"
  pids | xargs kill -TERM 2>/dev/null || true
  if ! wait_gone 12; then
    if ((KILL)); then
      echo "12 秒內沒結束，送 SIGKILL"
      pids | xargs kill -9 2>/dev/null || true
      wait_gone 3 || { echo "SIGKILL 後仍有行程：$(pids | tr '\n' ' ')" >&2; exit 1; }
    else
      echo "沒有結束（pid $(pids | tr '\n' ' ')），先手動結束；不強制 SIGKILL 以免留下孤兒引擎" >&2
      exit 1
    fi
  fi
fi
echo "已結束"
