#!/usr/bin/env python3
"""瞬間移動 引擎的假替身：照 docs/PROTOCOL.md 說話，但完全不碰鏡頭。

環境變數：
  MOCK_FAIL=no_camera|vcam_busy|vcam_failed  啟動即送 error + bye 並以 2/3/3 結束
  MOCK_LOG=<檔案>                             把收到的啟動參數與每個指令附加寫入
  MOCK_IGNORE_QUIT=1                         忽略 quit 指令與 SIGTERM（用來測外殼的 SIGKILL 升級路徑）
  MOCK_STEP=<秒>                              倒數每一步的秒數（預設 1.0）
  MOCK_READY_DELAY=<秒>                       開鏡頭到送 ready 的時間（預設 0.4）
  MOCK_FAIL_DELAY=<秒>                        MOCK_FAIL 時，啟動後等多久才送 error（預設 0；等待期間不讀 stdin）
  MOCK_EXIT_DELAY=<秒>                        MOCK_FAIL 時，送完 error + bye 後等多久才真的結束（預設 0）
  MOCK_FAIL_ONCE=<檔案>                       搭配 MOCK_FAIL：只有該檔案不存在時才失敗（失敗時建立它），第二次啟動就正常
  MOCK_QUIT_DELAY=<秒>                        收到 quit 後等多久才 bye（預設 0）
  MOCK_RUN_FAIL=vcam_failed                  ready 之後（約 0.6 秒）才送該 error（msg 同引擎真實的「虛擬鏡頭子程序意外結束」）+ bye，結束代碼 3
  MOCK_EMIT_ERROR=<code>                      ready 後主動送一個 error 事件（例如 bad_command，不會結束）
"""
import argparse
import json
import os
import signal
import sys
import threading
import time

LOCK = threading.Lock()
LOG = os.environ.get("MOCK_LOG")
STEP = float(os.environ.get("MOCK_STEP", "1.0"))
IGNORE_QUIT = os.environ.get("MOCK_IGNORE_QUIT") == "1"
SHUTTING_DOWN = threading.Event()
READY_DELAY = float(os.environ.get("MOCK_READY_DELAY", "0.4"))
FAIL_DELAY = float(os.environ.get("MOCK_FAIL_DELAY", "0"))
EXIT_DELAY = float(os.environ.get("MOCK_EXIT_DELAY", "0"))
QUIT_DELAY = float(os.environ.get("MOCK_QUIT_DELAY", "0"))


def log(line):
    if not LOG:
        return
    with LOCK:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")


def emit(event, **fields):
    payload = {"event": event}
    payload.update(fields)
    with LOCK:
        sys.stdout.write("@ " + json.dumps(payload, ensure_ascii=True) + "\n")
        sys.stdout.flush()


FAILS = {  # MOCK_FAIL 的值 -> (error.msg, 結束代碼)
    "no_camera": ("找不到有畫面的鏡頭", 2),
    "vcam_busy": ("虛擬鏡頭被另一個引擎佔用", 3),
    "vcam_failed": ("OBS Virtual Camera 開不起來", 3),
}


def parse_args(argv):
    ap = argparse.ArgumentParser(add_help=False)
    ap.add_argument("--control", action="store_true")
    ap.add_argument("--data-dir")
    ap.add_argument("--camera-name")
    ap.add_argument("--fx", default="manga")
    ap.add_argument("--preview", action="store_true")
    opts, _unknown = ap.parse_known_args(argv)  # 測試用參數（--tag 等）不認得也沒關係
    return vars(opts)


class Mock:
    def __init__(self, opts):
        self.opts = opts
        self.state = "live"
        self.fx = opts["fx"]
        self.data_dir = opts["data_dir"] or os.getcwd()
        self.bg_path = os.path.join(self.data_dir, "background.png")
        self.counting = False

    def has_bg(self):
        return os.path.exists(self.bg_path)

    def set_state(self, s):
        self.state = s
        emit("state", state=s)

    def later(self, delay, fn):
        t = threading.Timer(delay, fn)
        t.daemon = True
        t.start()

    def handle(self, line):
        cmd = line.strip()
        log("CMD " + cmd)
        if cmd == "toggle":
            if not self.has_bg():
                emit("error", code="no_bg", msg="還沒拍背景，無法消失")
            elif self.state == "live":
                self.set_state("vanishing")
                self.later(0.9, lambda: self.set_state("gone"))
            elif self.state == "gone":
                self.set_state("returning")
                self.later(0.9, lambda: self.set_state("live"))
            # 動畫中忽略
        elif cmd == "rebg":
            if not self.counting:
                self.counting = True
                threading.Thread(target=self.countdown, daemon=True).start()
        elif cmd in ("preview on", "preview off"):
            emit("preview", on=(cmd == "preview on"))
        elif cmd.startswith("fx ") and cmd[3:] in ("manga", "goku", "classic"):
            self.fx = cmd[3:]
            emit("fx", fx=self.fx)
        elif cmd == "quit":
            if not IGNORE_QUIT:
                if QUIT_DELAY > 0:
                    self.later(QUIT_DELAY, lambda: self.bye(0))
                else:
                    self.bye(0)
        else:
            emit("error", code="bad_command", msg="不認得的指令：" + cmd)

    def countdown(self):
        for n in (5, 4, 3, 2, 1):
            emit("countdown", n=n)
            time.sleep(STEP)
        os.makedirs(self.data_dir, exist_ok=True)
        with open(self.bg_path, "wb") as f:
            f.write(b"MOCK-BACKGROUND")
        self.counting = False
        emit("bg_saved", path=self.bg_path)

    def bye(self, code):
        if SHUTTING_DOWN.is_set():
            return
        SHUTTING_DOWN.set()
        emit("bye")
        os._exit(code)


def main():
    opts = parse_args(sys.argv[1:])
    log("PID %d" % os.getpid())
    log("ARGS " + " ".join(sys.argv[1:]))
    if not opts["control"]:
        sys.stderr.write("mock_engine 只支援 --control\n")
        sys.exit(1)

    mock = Mock(opts)
    if IGNORE_QUIT:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    else:
        signal.signal(signal.SIGTERM, lambda *_: mock.bye(0))
    sys.stderr.write("mock_engine started pid=%d\n" % os.getpid())
    sys.stderr.flush()

    fail = os.environ.get("MOCK_FAIL")
    once = os.environ.get("MOCK_FAIL_ONCE")
    if fail and once:
        if os.path.exists(once):
            fail = None
        else:
            open(once, "w").close()
    if fail:
        time.sleep(FAIL_DELAY)
    if fail in FAILS:
        msg, status = FAILS[fail]
        emit("error", code=fail, msg=msg)
        emit("bye")
        time.sleep(EXIT_DELAY)
        os._exit(status)

    time.sleep(READY_DELAY)  # 模擬開鏡頭的時間
    emit("ready", camera=opts["camera_name"] or "Mock 鏡頭", pid=os.getpid(),
         has_bg=mock.has_bg(), fx=mock.fx)
    emit("state", state="live")
    if not mock.has_bg():
        emit("need_bg")
    run_fail = os.environ.get("MOCK_RUN_FAIL")
    if run_fail:
        def die():
            emit("error", code=run_fail, msg="虛擬鏡頭子程序意外結束")
            emit("bye")
            os._exit(3)
        mock.later(0.6, die)
    extra = os.environ.get("MOCK_EMIT_ERROR")
    if extra:
        emit("error", code=extra, msg="不認得的指令：模擬的舊錯誤" if extra == "bad_command" else "模擬的錯誤")

    for line in sys.stdin:  # EOF 會自然結束迴圈
        mock.handle(line)
    log("EOF")
    mock.bye(0)


if __name__ == "__main__":
    main()
