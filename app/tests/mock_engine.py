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
  MOCK_PREVIEW_FAIL=1                        preview on 時假裝預覽檔建不起來：回 error preview_failed + preview on=false
  MOCK_BG_FAIL=1                             重拍背景倒數結束後假裝背景圖寫不進 data-dir：不寫檔、回 error bg_save_failed（沒有 bg_saved）

preview on 時會照 docs/PROTOCOL.md「預覽共享檔」把合成畫面（漸層＋會移動的白色直條，640x360 BGRA）以約 15 fps 寫進
<data-dir>/preview.bin，狀態碼跟著假狀態走（倒數時是 5 並帶 countdown n），讓外殼不接真引擎也能開發預覽視窗。
只用標準函式庫（mmap／struct），系統 python3 就能跑。
"""
import argparse
import json
import mmap
import os
import signal
import struct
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


# ---------------------------------------------------------------- 預覽共享檔（排版見 docs/PROTOCOL.md）
PV_W, PV_H, PV_FPS = 640, 360, 15
PV_HEADER, PV_SLOT_HEADER = 64, 32
PV_STRIDE = PV_W * 4
PV_SLOT_SIZE = PV_SLOT_HEADER + PV_STRIDE * PV_H
PV_STATE = {"live": 0, "charging": 1, "vanishing": 2, "gone": 3, "returning": 4}
PV_COUNTDOWN = 5


def _synthetic_frames(n=8):
    """預先做好 n 張 BGRA 畫面（垂直漸層 + 每張往右移的白色直條），之後只複製，不在每幀用純 Python 重算。"""
    frames = []
    for k in range(n):
        rows = []
        for y in range(PV_H):
            row = bytearray(PV_STRIDE)
            for x in range(0, PV_W, 8):  # 8 個像素一塊，夠不均勻又算得快
                px = bytes((x * 255 // PV_W, y * 255 // PV_H, 120, 255)) * 8
                row[x * 4 : x * 4 + 32] = px
            bar = (k * 70) % (PV_W - 40)
            row[bar * 4 : (bar + 40) * 4] = b"\xff\xff\xff\xff" * 40
            rows.append(bytes(row))
        frames.append(b"".join(rows))
    return frames


class PreviewFeed:
    """假的預覽寫入端：每次 start 都換一個新檔（先 unlink 再建，舊讀取端的映射不會被截斷）；close 停止寫入並刪檔（preview off／結束時）。"""

    def __init__(self, path):
        self.path = path
        self.mm = None
        self.stop = threading.Event()
        self.thread = None
        self.frames = None

    def start(self, get_meta):
        try:
            os.unlink(self.path)
        except FileNotFoundError:
            pass
        fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o644)
        try:
            os.ftruncate(fd, PV_HEADER + 2 * PV_SLOT_SIZE)
            self.mm = mmap.mmap(fd, 0)
        except BaseException:
            os.unlink(self.path)  # 建到一半失敗：不留半個檔
            raise
        finally:
            os.close(fd)
        struct.pack_into("<4s7I", self.mm, 0, b"ITPV", 1, PV_W, PV_H, PV_STRIDE, 1, PV_SLOT_SIZE, PV_HEADER)
        struct.pack_into("<QI", self.mm, 32, 0, os.getpid())  # seq=0（還沒有幀）、寫入端 pid
        self.frames = self.frames or _synthetic_frames()
        self.stop.clear()
        self.thread = threading.Thread(target=self._loop, args=(get_meta,), daemon=True)
        self.thread.start()

    def _loop(self, get_meta):
        seq, i = 0, 0
        while not self.stop.is_set():
            state, progress, countdown = get_meta()
            seq += 1
            off = PV_HEADER + (seq & 1) * PV_SLOT_SIZE  # 寫進「不是最新」的那一槽，寫完才發佈 seq
            struct.pack_into("<IfIIQ", self.mm, off, state, progress, countdown, 0, int(time.time() * 1000))
            self.mm[off + PV_SLOT_HEADER : off + PV_SLOT_SIZE] = self.frames[i % len(self.frames)]
            struct.pack_into("<Q", self.mm, 32, seq)
            i += 1
            self.stop.wait(1.0 / PV_FPS)

    def close(self):
        self.stop.set()
        if self.thread:
            self.thread.join(2)  # 寫入緒真的結束之後才關映射、刪檔
            self.thread = None
        if self.mm is not None:
            self.mm.close()
            self.mm = None
        try:
            os.unlink(self.path)
        except FileNotFoundError:
            pass


class Mock:
    def __init__(self, opts):
        self.opts = opts
        self.state = "live"
        self.fx = opts["fx"]
        self.data_dir = opts["data_dir"] or os.getcwd()
        self.bg_path = os.path.join(self.data_dir, "background.png")
        self.counting = False
        self.count_n = 0  # 倒數目前的 n；0＝不在倒數
        self.feed = PreviewFeed(os.path.join(self.data_dir, "preview.bin"))
        self.preview_on = False

    def preview_meta(self):
        """預覽檔的 (狀態碼, progress, countdown)：倒數期間是 5 並帶 n（對照 docs/PROTOCOL.md 的狀態碼表）。"""
        if self.counting:
            return PV_COUNTDOWN, 0.0, self.count_n
        return PV_STATE[self.state], 0.0, 0

    def set_preview(self, on):
        """on／off 只決定一次，且只送出一個 preview 事件（建立失敗時先送 error）；重複 on 只回報同一個 path。"""
        if on and not self.preview_on:
            try:
                if os.environ.get("MOCK_PREVIEW_FAIL"):
                    raise OSError("模擬建不起預覽檔")
                os.makedirs(self.data_dir, exist_ok=True)
                self.feed.start(self.preview_meta)
                self.preview_on = True
            except OSError:
                emit("error", code="preview_failed", msg="預覽畫面建立失敗")
        elif not on and self.preview_on:
            self.feed.close()  # 先停止寫入並刪檔，再回報 on=false
            self.preview_on = False
        if self.preview_on:
            emit("preview", on=True, path=self.feed.path, w=PV_W, h=PV_H, format="BGRA")
        else:
            emit("preview", on=False)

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
            self.set_preview(cmd == "preview on")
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
            self.count_n = n
            emit("countdown", n=n)
            time.sleep(STEP)
        self.count_n = 0
        if os.environ.get("MOCK_BG_FAIL"):
            self.counting = False
            emit("error", code="bg_save_failed", msg="背景圖寫不進資料夾")
            return
        os.makedirs(self.data_dir, exist_ok=True)
        with open(self.bg_path, "wb") as f:
            f.write(b"MOCK-BACKGROUND")
        self.counting = False
        emit("bg_saved", path=self.bg_path)

    def bye(self, code):
        if SHUTTING_DOWN.is_set():
            return
        SHUTTING_DOWN.set()
        self.feed.close()  # 預覽檔在 bye 之前刪掉（kill -9 時才會殘留）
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
    if opts["preview"]:
        mock.set_preview(True)  # --preview：一開始就開預覽（ready 之後送完整的 preview 事件，外殼才拿得到 path）
    run_fail = os.environ.get("MOCK_RUN_FAIL")
    if run_fail:
        def die():
            emit("error", code=run_fail, msg="虛擬鏡頭子程序意外結束")
            mock.feed.close()  # 同真引擎：收尾（刪預覽檔）在 bye 之前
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
