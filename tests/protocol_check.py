#!/usr/bin/env python3
"""控制協定（docs/PROTOCOL.md）一致性檢查，對任何「引擎指令」都能跑（真引擎、Swift 端的 mock 引擎皆可）。

用法：
  python tests/protocol_check.py [--bg-present|--no-bg] [--eof] -- <引擎指令 …>

- 引擎指令的所有參數由呼叫端提供（本程式不會加任何參數）。
- --bg-present / --no-bg：宣告引擎啟動時資料夾有／沒有背景圖，檢查 ready.has_bg 與對應行為；
  兩者都沒給時以 ready.has_bg 為準。
- --eof：結尾不送 quit，改關閉 stdin，檢查引擎自行結束。
事件格式：stdout 一行 `@ ` + 單行 JSON，事件名稱放在 "event" 欄位。
每項檢查印 PASS/FAIL，有任何 FAIL 就以非 0 結束。
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import threading
import time

READY_TIMEOUT = 60
QUIT_TIMEOUT = 6

results: list[tuple[str, bool, str]] = []


def check(name: str, ok: bool, detail: str = "") -> bool:
    results.append((name, ok, detail))
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  — {detail}" if detail and not ok else ""), flush=True)
    return ok


class Engine:
    def __init__(self, cmd: list[str]):
        self.proc = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0
        )
        self.events: list[dict] = []
        self.bad_lines: list[str] = []
        self.cv = threading.Condition()
        self.eof = False
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for raw in iter(self.proc.stdout.readline, b""):
            line = raw.decode("utf-8", "replace").rstrip("\r\n")
            if not line.startswith("@ "):
                continue  # 非事件行一律忽略（協定規定）
            try:
                ev = json.loads(line[2:])
                assert isinstance(ev, dict) and isinstance(ev.get("event"), str)
            except Exception:  # noqa: BLE001
                self.bad_lines.append(line)
                continue
            with self.cv:
                self.events.append(ev)
                self.cv.notify_all()
        with self.cv:
            self.eof = True
            self.cv.notify_all()

    def send(self, line: str):
        try:
            self.proc.stdin.write((line + "\n").encode())
            self.proc.stdin.flush()
        except (BrokenPipeError, OSError):
            pass

    def mark(self) -> int:
        with self.cv:
            return len(self.events)

    def wait(self, pred, timeout: float, start: int = 0):
        """從事件序號 start 起等第一個符合 pred 的事件；回 (事件, 序號) 或 (None, start)。"""
        end = time.time() + timeout
        i = start
        with self.cv:
            while True:
                while i < len(self.events):
                    if pred(self.events[i]):
                        return self.events[i], i
                    i += 1
                left = end - time.time()
                if left <= 0 or self.eof:
                    return None, start
                self.cv.wait(min(left, 0.2))

    def wait_ev(self, name: str, timeout: float, start: int = 0, **fields):
        return self.wait(lambda e: e["event"] == name and all(e.get(k) == v for k, v in fields.items()), timeout, start)

    def wait_exit(self, timeout: float):
        try:
            return self.proc.wait(timeout)
        except subprocess.TimeoutExpired:
            return None


def descendants(pid: int) -> list[int]:
    out: list[int] = []
    todo = [pid]
    while todo:
        p = todo.pop()
        r = subprocess.run(["pgrep", "-P", str(p)], capture_output=True, text=True)
        kids = [int(x) for x in r.stdout.split()]
        out += kids
        todo += kids
    return out


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    st = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(st) and not st.startswith("Z")


def run(args, cmd: list[str]) -> int:
    eng = Engine(cmd)
    try:
        return _run(args, eng)
    finally:
        if eng.proc.poll() is None:  # 檢查失敗時不留殘餘程序
            eng.proc.kill()
            eng.proc.wait()
            for p in descendants(eng.proc.pid):
                try:
                    os.kill(p, 9)
                except OSError:
                    pass
        fails = [r for r in results if not r[1]]
        print(f"\n{len(results) - len(fails)}/{len(results)} 項通過", "— PROTOCOL PASS" if not fails else "— PROTOCOL FAIL")


def _run(args, eng: Engine) -> int:
    # 1. ready
    ev, _ = eng.wait_ev("ready", READY_TIMEOUT)
    if not check("ready 在 60 秒內出現", ev is not None, "逾時或引擎提前結束"):
        return finish(eng)
    miss = [k for k in ("camera", "pid", "has_bg", "fx") if k not in ev]
    check("ready 含 camera/pid/has_bg/fx", not miss, f"缺 {miss}")
    check("ready.pid 是整數", isinstance(ev.get("pid"), int))
    check("ready.has_bg 是 bool", isinstance(ev.get("has_bg"), bool))
    has_bg = bool(ev.get("has_bg"))
    if args.bg_present:
        check("ready.has_bg == true（--bg-present）", has_bg)
    elif args.no_bg:
        check("ready.has_bg == false（--no-bg）", not has_bg)
    has_bg = True if args.bg_present else (False if args.no_bg else has_bg)
    root_pid = eng.proc.pid

    if not has_bg:
        e, _ = eng.wait_ev("need_bg", 5)
        check("沒背景時送 need_bg", e is not None)

    # 2. 不認得的指令
    m = eng.mark()
    eng.send("bogus_command_xyz")
    e, _ = eng.wait_ev("error", 5, m, code="bad_command")
    check("不認得的指令 → error bad_command", e is not None)
    check("bad_command 附 msg", bool(e and e.get("msg")))

    # 3. fx
    m = eng.mark()
    eng.send("fx goku")
    e, _ = eng.wait_ev("fx", 5, m, fx="goku")
    check("fx goku → fx 事件", e is not None)

    # 4. preview
    m = eng.mark()
    eng.send("preview on")
    e, _ = eng.wait_ev("preview", 8, m, on=True)
    check("preview on → preview on=true", e is not None)
    m = eng.mark()
    eng.send("preview off")
    e, _ = eng.wait_ev("preview", 8, m, on=False)
    check("preview off → preview on=false", e is not None)

    kids_before = descendants(root_pid)

    # 5. toggle
    def toggle_round(label: str):
        m = eng.mark()
        eng.send("toggle")
        e1, i1 = eng.wait_ev("state", 10, m, state="vanishing")
        check(f"{label}：toggle → vanishing", e1 is not None)
        e2, _ = eng.wait_ev("state", 10, i1 if e1 else m, state="gone") if e1 else (None, 0)
        check(f"{label}：→ gone", e2 is not None)
        m = eng.mark()
        eng.send("toggle")
        e3, i3 = eng.wait_ev("state", 10, m, state="returning")
        check(f"{label}：再 toggle → returning", e3 is not None)
        e4, _ = eng.wait_ev("state", 10, i3 if e3 else m, state="live") if e3 else (None, 0)
        check(f"{label}：→ live", e4 is not None)

    def rebg():
        m = eng.mark()
        eng.send("rebg")
        pos = m
        seq_ok = True
        for n in (5, 4, 3, 2, 1):
            e, pos = eng.wait_ev("countdown", 8, pos, n=n)
            if e is None:
                seq_ok = False
                break
            pos += 1
        check("rebg → countdown 5,4,3,2,1 依序", seq_ok)
        e, _ = eng.wait_ev("bg_saved", 20, m)
        check("→ bg_saved", e is not None)
        path = e.get("path") if e else None
        check("bg_saved.path 檔案存在且非空", bool(path) and os.path.isfile(path) and os.path.getsize(path) > 0, str(path))

    if has_bg:
        toggle_round("有背景")
        rebg()
    else:
        m = eng.mark()
        eng.send("toggle")
        e, _ = eng.wait_ev("error", 5, m, code="no_bg")
        check("沒背景 toggle → error no_bg", e is not None)
        bad, _ = eng.wait_ev("state", 1.5, m, state="vanishing")
        check("沒背景 toggle 不會消失", bad is None)
        rebg()
        toggle_round("rebg 後")

    # 6. 結束
    kids = sorted(set(kids_before) | set(descendants(root_pid)))
    if args.eof:
        eng.proc.stdin.close()
        label = "關閉 stdin（EOF）"
    else:
        eng.send("quit")
        label = "quit"
    t0 = time.time()
    code = eng.wait_exit(QUIT_TIMEOUT)
    check(f"{label} → {QUIT_TIMEOUT} 秒內結束", code is not None, f"{time.time() - t0:.1f}s 仍未結束")
    if code is None:
        return finish(eng)
    check(f"{label} → exit code 0", code == 0, f"exit {code}")
    time.sleep(0.3)  # 讓讀取緒收完最後的輸出
    with eng.cv:
        last = eng.events[-1]["event"] if eng.events else None
    check("最後一個事件是 bye", last == "bye", f"最後是 {last}")
    deadline = time.time() + 4
    left = [p for p in kids if alive(p)]
    while left and time.time() < deadline:
        time.sleep(0.2)
        left = [p for p in kids if alive(p)]
    check(f"結束後沒有殘留子程序（結束前有 {len(kids)} 個）", not left, f"仍存活 {left}")
    return finish(eng)


def finish(eng: Engine) -> int:
    check("所有 @ 行都是合法 JSON 且有 event 欄位", not eng.bad_lines, f"{eng.bad_lines[:3]}")
    return 0 if all(r[1] for r in results) else 1


def main():
    ap = argparse.ArgumentParser(add_help=True, usage="%(prog)s [--bg-present|--no-bg] [--eof] -- <engine command ...>")
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--bg-present", action="store_true")
    g.add_argument("--no-bg", action="store_true")
    ap.add_argument("--eof", action="store_true", help="結尾關閉 stdin 取代送 quit")
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    args = ap.parse_args()
    cmd = args.cmd[1:] if args.cmd and args.cmd[0] == "--" else args.cmd
    if not cmd:
        ap.error("需要在 -- 之後給引擎指令")
    code = run(args, cmd)
    sys.exit(code if all(r[1] for r in results) else 1)


if __name__ == "__main__":
    main()
