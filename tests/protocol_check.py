#!/usr/bin/env python3
"""控制協定（docs/PROTOCOL.md）一致性檢查，對任何「引擎指令」都能跑（真引擎、Swift 端的 mock 引擎皆可）。

用法：
  python tests/protocol_check.py [--bg-present|--no-bg] [--eof] -- <引擎指令 …>

- 引擎指令的所有參數由呼叫端提供（本程式不會加任何參數）。
- --bg-present / --no-bg：宣告引擎啟動時資料夾有／沒有背景圖，檢查 ready.has_bg 與對應行為；
  兩者都沒給時以 ready.has_bg 為準。
- --eof：結尾不送 quit，改關閉 stdin，檢查引擎自行結束。
事件格式：stdout 一行 `@ ` + 單行 JSON，事件名稱放在 "event" 欄位。
預覽畫面走記憶體映射檔（docs/PROTOCOL.md「預覽共享檔」），本檔內的 PreviewReader 就是讀取端的參考實作（只用標準函式庫）。
每項檢查印 PASS/FAIL，有任何 FAIL 就以非 0 結束。
"""
from __future__ import annotations

import argparse
import json
import mmap
import os
import struct
import subprocess
import sys
import threading
import time

READY_TIMEOUT = 60
QUIT_TIMEOUT = 6

results: list[tuple[str, bool, str]] = []

# toggle 一輪：(要送的指令；空字串＝接著上一步等下一個狀態, 預期狀態, 檢查名稱)
TOGGLE_STEPS = (
    ("toggle", "vanishing", "toggle → vanishing"),
    ("", "gone", "→ gone"),
    ("toggle", "returning", "再 toggle → returning"),
    ("", "live", "→ live"),
)


# 預覽共享檔排版（docs/PROTOCOL.md「預覽共享檔」）：全部 little-endian
PV_MAGIC = b"ITPV"
PV_HEADER = 64  # 檔頭固定 64 bytes；seq 在 offset 32
PV_SLOT_HEADER = 32  # 每個槽先有 32 bytes 的中繼資料，接著才是像素
PV_STATE_NAMES = {0: "live", 1: "charging", 2: "vanishing", 3: "gone", 4: "returning", 5: "countdown"}


class PreviewReader:
    """預覽共享檔的讀取端（唯讀映射）。read() 回傳一幀完整不撕裂的資料，或 None（還沒有幀／連續撕裂）。
    meta_only=True 只讀中繼資料、不複製像素（輪詢狀態碼用，省掉每次 ~900 KB 的拷貝）；seq 前後再驗證的流程不變。"""

    def __init__(self, path: str):
        self.f = open(path, "rb")
        self.mm = mmap.mmap(self.f.fileno(), 0, access=mmap.ACCESS_READ)
        (self.magic, self.version, self.w, self.h, self.stride, self.fmt, self.slot_size, self.header_size) = struct.unpack_from(
            "<4s7I", self.mm, 0
        )
        self.size = len(self.mm)

    def seq(self) -> int:
        return struct.unpack_from("<Q", self.mm, 32)[0]

    def read(self, meta_only: bool = False):
        for _ in range(5):  # seq 在複製前後不一致＝寫入端繞回來蓋到這一槽，重讀
            s1 = self.seq()
            if s1 == 0:
                return None
            off = self.header_size + (s1 & 1) * self.slot_size
            state, progress, countdown, _r, ts = struct.unpack_from("<IfIIQ", self.mm, off)
            pix = None if meta_only else self.mm[off + PV_SLOT_HEADER : off + PV_SLOT_HEADER + self.stride * self.h]
            if self.seq() == s1:
                return {"seq": s1, "state": state, "progress": progress, "countdown": countdown, "ts": ts, "pixels": pix}
        return None

    def wait_settled(self, quiet: float = 0.3, timeout: float = 2.0) -> bool:
        """輪詢到 seq 連續 quiet 秒沒有變動（寫入端已停）就回 True；timeout 內一直在增加回 False。"""
        last, t_change, end = self.seq(), time.time(), time.time() + timeout
        while time.time() < end:
            time.sleep(0.05)
            cur = self.seq()
            if cur != last:
                last, t_change = cur, time.time()
            elif time.time() - t_change >= quiet:
                return True
        return False

    def close(self):
        self.mm.close()
        self.f.close()


class StateSampler(threading.Thread):
    """背景輪詢預覽檔，記下看過的狀態碼與倒數值（驗證狀態碼跟著 toggle／rebg 走）。"""

    def __init__(self, rd: PreviewReader):
        super().__init__(daemon=True)
        self.rd, self.states, self.countdowns, self.stop = rd, set(), set(), threading.Event()

    def run(self):
        while not self.stop.is_set():
            fr = self.rd.read(meta_only=True)
            if fr:
                self.states.add(fr["state"])
                if fr["state"] == 5:
                    self.countdowns.add(fr["countdown"])
            time.sleep(0.03)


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


def check_preview_on(ev: dict):
    """驗證 preview on 事件與預覽共享檔；全部通過回傳 PreviewReader（呼叫端負責 close），否則回 None。"""
    path = ev.get("path")
    check("preview 事件含 path/w/h/format", isinstance(path, str) and isinstance(ev.get("w"), int) and isinstance(ev.get("h"), int)
          and ev.get("format") == "BGRA", f"{ev}")
    if not isinstance(path, str) or not os.path.isfile(path):
        check("預覽檔存在", False, str(path))
        return None
    check("預覽檔存在", True)
    w, h = ev["w"], ev["h"]
    rd = PreviewReader(path)
    check("檔頭 magic=ITPV、version=1、header_size=64", (rd.magic, rd.version, rd.header_size) == (PV_MAGIC, 1, PV_HEADER),
          f"{rd.magic} v{rd.version} hdr{rd.header_size}")
    check("檔頭 w/h/stride 與事件一致（stride=w*4、format=1 BGRA）", (rd.w, rd.h, rd.stride, rd.fmt) == (w, h, w * 4, 1),
          f"{(rd.w, rd.h, rd.stride, rd.fmt)} vs {(w, h)}")
    check("檔案大小 = 64 + 2*slot_size", rd.slot_size == PV_SLOT_HEADER + rd.stride * rd.h and rd.size == PV_HEADER + 2 * rd.slot_size,
          f"size {rd.size} slot {rd.slot_size}")
    end = time.time() + 8
    while rd.seq() == 0 and time.time() < end:
        time.sleep(0.05)
    s0, t0 = rd.seq(), time.time()
    check("第一幀在 8 秒內發佈（seq ≥ 1）", s0 >= 1, f"seq={s0}")
    last, n_frames, all_full, all_valid = None, 0, True, True  # 只留最後一幀與計數，不累積整秒的像素
    while time.time() - t0 < 1.0:
        fr = rd.read()
        if fr:
            last, n_frames = fr, n_frames + 1
            all_full &= len(fr["pixels"]) == rd.stride * rd.h
            all_valid &= fr["state"] in PV_STATE_NAMES and 0.0 <= fr["progress"] <= 1.0
        time.sleep(0.02)
    s1 = rd.seq()
    check("約 1 秒內 seq 增加 5～25 幀（節流在 ~15–20 fps）", 5 <= s1 - s0 <= 25, f"{s0} → {s1}")
    check("讀到完整幀（不撕裂）", n_frames > 0 and all_full)
    pix = last["pixels"] if last else b""
    check("畫面不是單色", len(set(pix[::4099])) > 3, f"取樣不同值 {len(set(pix[::4099]))}")
    check("alpha 一律 255", bool(pix) and pix[3::4].count(255) == len(pix) // 4)
    check("狀態碼在 0..5、progress 在 0..1", n_frames > 0 and all_valid)
    return rd


def run(args, cmd: list[str]) -> None:
    """跑完所有檢查；結束代碼由 finish() 直接 sys.exit。"""
    eng = Engine(cmd)
    try:
        _run(args, eng)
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


def _run(args, eng: Engine) -> None:
    # 1. ready
    ev, _ = eng.wait_ev("ready", READY_TIMEOUT)
    if not check("ready 在 60 秒內出現", ev is not None, "逾時或引擎提前結束"):
        return finish(eng)
    miss = [k for k in ("camera", "pid", "has_bg", "fx") if k not in ev]
    check("ready 含 camera/pid/has_bg/fx", not miss, f"缺 {miss}")
    check("ready.pid 是整數", isinstance(ev.get("pid"), int))
    check("ready.has_bg 是 bool", isinstance(ev.get("has_bg"), bool))
    has_bg = bool(ev.get("has_bg"))
    if args.bg_present or args.no_bg:  # 有宣告就以宣告為準（兩者都沒給才看 ready.has_bg）
        expect = args.bg_present
        check(f"ready.has_bg == {str(expect).lower()}（--{'bg-present' if expect else 'no-bg'}）", has_bg == expect)
        has_bg = expect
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

    # 4. preview：引擎不開任何視窗，只把縮小的畫面寫進記憶體映射檔
    m = eng.mark()
    eng.send("preview on")
    e, _ = eng.wait_ev("preview", 8, m, on=True)
    check("preview on → preview on=true", e is not None)
    rd = sampler = None
    rd_path = e.get("path") if e else None
    if e is not None:
        rd = check_preview_on(e)
    if rd is not None:
        sampler = StateSampler(rd)
        sampler.start()

    kids_before = descendants(root_pid)

    # 5. toggle
    def toggle_round(label: str):
        start, found = 0, True
        for cmd, state, desc in TOGGLE_STEPS:
            if cmd:
                start = eng.mark()
                eng.send(cmd)
            # 上一步沒等到就不用再等這一步（直接記失敗）
            e, i = eng.wait_ev("state", 10, start, state=state) if (cmd or found) else (None, start)
            found = e is not None
            start = i if found else start
            check(f"{label}：{desc}", found)
            if found and state == "gone":
                time.sleep(0.5)  # 停一下：預覽檔 ~15 fps，gone 太短會來不及寫進去讓取樣看到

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

    # 5b. 預覽狀態碼：上面 toggle／rebg 期間一路開著預覽，狀態碼要跟著走
    if sampler is not None:
        sampler.stop.set()
        sampler.join(1)
        seen = {PV_STATE_NAMES.get(c, c) for c in sampler.states}
        need = {"vanishing", "gone", "returning", "countdown"}
        check("預覽檔狀態碼涵蓋 vanishing/gone/returning/countdown", need <= seen, f"看到 {sorted(map(str, seen))}")
        check("預覽檔倒數值含 5（且都在 0..5）", 5 in sampler.countdowns and sampler.countdowns <= set(range(6)), f"{sorted(sampler.countdowns)}")
    m = eng.mark()
    eng.send("preview off")
    e, _ = eng.wait_ev("preview", 8, m, on=False)
    check("preview off → preview on=false", e is not None)
    if rd is not None:
        check("preview off 後預覽檔已刪除", not os.path.exists(rd_path), rd_path)
        # 讀取端的映射在檔案被刪後仍有效，seq 應凍結：輪詢到連續 0.3 秒沒變動（15 fps 的話至少會漏看 4 幀）
        s0 = rd.seq()
        check("preview off 後 seq 不再增加", rd.wait_settled(0.3, 2.0), f"{s0} → {rd.seq()}")
        rd.close()
    m = eng.mark()
    eng.send("preview on")
    e, _ = eng.wait_ev("preview", 8, m, on=True)
    ok2 = False
    pv_path = e.get("path") if e else None
    if pv_path and os.path.isfile(pv_path):
        rd2 = PreviewReader(pv_path)
        end = time.time() + 5
        while rd2.seq() < 3 and time.time() < end:
            time.sleep(0.05)
        ok2 = rd2.seq() >= 3
        rd2.close()
    check("preview 再開 → 新的檔案 seq 又開始增加", ok2)
    # 預覽開著就結束（下面第 6 節）：引擎收尾要把預覽檔刪掉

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
    check("結束後預覽檔已刪除", not (pv_path and os.path.exists(pv_path)), str(pv_path))
    deadline = time.time() + 4
    left = [p for p in kids if alive(p)]
    while left and time.time() < deadline:
        time.sleep(0.2)
        left = [p for p in kids if alive(p)]
    check(f"結束後沒有殘留子程序（結束前有 {len(kids)} 個）", not left, f"仍存活 {left}")
    finish(eng)


def finish(eng: Engine):
    """補最後一項檢查並以 sys.exit 結束（run() 的 finally 仍會印總結、清殘餘程序）。"""
    check("所有 @ 行都是合法 JSON 且有 event 欄位", not eng.bad_lines, f"{eng.bad_lines[:3]}")
    sys.exit(0 if all(r[1] for r in results) else 1)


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
    run(args, cmd)


if __name__ == "__main__":
    main()
