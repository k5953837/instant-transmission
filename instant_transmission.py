"""瞬間移動 (Instant Transmission) 虛擬鏡頭。

把食指＋中指併攏放在眉心、停留 --hold 秒 → 你從鏡頭裡「咻」一聲消失，只剩空房間。
再做一次同樣手勢 → 你瞬間移動回來。

輸出到 OBS Virtual Camera，在 Google Meet 選「OBS Virtual Camera」即可。

按鍵（焦點在預覽視窗時）：
  b  重新拍背景（倒數 5 秒，請離開畫面）
  v  手動切換 消失／出現（保險用）
  d  顯示／隱藏偵錯資訊（只在預覽視窗，不會送進會議）
  q  離開
"""

from __future__ import annotations

import argparse
import json
import os
import queue
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

import cv2
import numpy as np

import fx
import fx_manga

HERE = Path(__file__).resolve().parent
MODELS = HERE / "models"
DEFAULT_BG = HERE / "background.png"

# ---------------------------------------------------------------- 手勢偵測


@dataclass
class GestureState:
    since: float | None = None      # 手勢開始成立的時間
    last_true: float = 0.0          # 最後一次偵測成立
    armed: bool = True              # 放下手才能再次觸發
    last_false_start: float | None = None
    last_fire: float = 0.0
    face_pts: dict | None = None    # 最後一次看到的臉（手擋住臉時沿用）
    face_seen: float = 0.0
    debug: dict = field(default_factory=dict)


# Face mesh landmark index
GLABELLA = 9       # 眉心
NOSE_BRIDGE = 168  # 鼻樑上端
FOREHEAD_TOP = 10  # 額頭上緣
EYE_L, EYE_R = 33, 263


def _xy(lm, w, h):
    return np.array([lm.x * w, lm.y * h], dtype=np.float32)


def _dist_point_segment(p, a, b):
    ab = b - a
    t = float(np.clip(np.dot(p - a, ab) / (np.dot(ab, ab) + 1e-6), 0.0, 1.0))
    return float(np.linalg.norm(p - (a + t * ab)))


def two_finger_pose(hand, w, h):
    """食指、中指伸直；無名指、小指彎曲。回傳 (成立?, 兩指尖中點, 細節)。"""
    P = [_xy(l, w, h) for l in hand]
    wrist = P[0]
    palm = np.linalg.norm(P[9] - wrist) + 1e-6

    def ext(tip, pip):
        return np.linalg.norm(P[tip] - wrist) > np.linalg.norm(P[pip] - wrist) * 1.05

    def curled(tip, pip):
        # 寬鬆：指尖沒有明顯比 PIP 更遠
        return np.linalg.norm(P[tip] - wrist) < np.linalg.norm(P[pip] - wrist) * 1.12

    index_ext = ext(8, 6)
    middle_ext = ext(12, 10)
    ring_c = curled(16, 14)
    pinky_c = curled(20, 18)
    together = np.linalg.norm(P[8] - P[12]) < palm * 0.75
    ok = index_ext and middle_ext and ring_c and pinky_c and together
    tips = (P[8] + P[12]) / 2
    return ok, tips, dict(idx=index_ext, mid=middle_ext, ring=ring_c, pinky=pinky_c, tog=together)


class Detector:
    def __init__(self, hold: float, radius: float):
        import mediapipe as mp
        from mediapipe.tasks.python import BaseOptions, vision

        self.mp = mp
        self.hold = hold
        self.radius = radius
        self.hand = vision.HandLandmarker.create_from_options(
            vision.HandLandmarkerOptions(
                base_options=BaseOptions(model_asset_path=str(MODELS / "hand_landmarker.task")),
                running_mode=vision.RunningMode.VIDEO,
                num_hands=2,
                min_hand_detection_confidence=0.4,
                min_hand_presence_confidence=0.4,
                min_tracking_confidence=0.4,
            )
        )
        self.face = vision.FaceLandmarker.create_from_options(
            vision.FaceLandmarkerOptions(
                base_options=BaseOptions(model_asset_path=str(MODELS / "face_landmarker.task")),
                running_mode=vision.RunningMode.VIDEO,
                num_faces=1,
                min_face_detection_confidence=0.4,
                min_face_presence_confidence=0.4,
                min_tracking_confidence=0.4,
            )
        )
        self.st = GestureState()
        self._ts = 0

    def pose_now(self, rgb_small, now: float) -> bool:
        """這一幀是否為『兩指在眉心』。"""
        h, w = rgb_small.shape[:2]
        self._ts = max(self._ts + 1, int(now * 1000))
        img = self.mp.Image(image_format=self.mp.ImageFormat.SRGB, data=rgb_small)
        fr = self.face.detect_for_video(img, self._ts)
        hr = self.hand.detect_for_video(img, self._ts)
        st = self.st
        if fr.face_landmarks:
            lm = fr.face_landmarks[0]
            st.face_pts = {k: _xy(lm[k], w, h) for k in (GLABELLA, NOSE_BRIDGE, FOREHEAD_TOP, EYE_L, EYE_R)}
            st.face_seen = now
        face = st.face_pts if (st.face_pts is not None and now - st.face_seen < 1.5) else None
        st.debug = {"face": face is not None, "hands": len(hr.hand_landmarks)}
        if face is None:
            return False
        eye_w = float(np.linalg.norm(face[EYE_L] - face[EYE_R])) + 1e-6
        best = None
        for hand in hr.hand_landmarks:
            ok, tips, det = two_finger_pose(hand, w, h)
            d = _dist_point_segment(tips, face[NOSE_BRIDGE], face[FOREHEAD_TOP]) / eye_w
            cand = (ok and d < self.radius, d, det)
            if best is None or (cand[0], -cand[1]) > (best[0], -best[1]):
                best = cand
        if best is None:
            return False
        st.debug.update(dist=round(best[1], 2), **best[2])
        return bool(best[0])

    def update(self, rgb_small, now: float) -> tuple[bool, float]:
        """回傳 (是否觸發切換, 目前按住進度 0..1)。"""
        st = self.st
        pose = self.pose_now(rgb_small, now)
        if pose:
            st.last_true = now
            st.last_false_start = None
            if st.since is None:
                st.since = now
        else:
            # 容忍 250ms 的追蹤中斷
            if st.since is not None and now - st.last_true > 0.25:
                st.since = None
            if st.last_false_start is None:
                st.last_false_start = now
            if not st.armed and now - st.last_false_start > 0.4:
                st.armed = True  # 手放下了，可以再觸發
        progress = 0.0
        if st.since is not None and st.armed:
            progress = min(1.0, (now - st.since) / self.hold)
            # 只在「這一幀」手勢仍成立時觸發，容錯時間不算進按住時間
            if progress >= 1.0 and pose and now - st.last_fire > 1.5:
                st.last_fire = now
                st.armed = False
                st.since = None
                return True, 1.0
        return False, progress


# ---------------------------------------------------------------- 人像遮罩


class Segmenter:
    def __init__(self):
        import mediapipe as mp
        from mediapipe.tasks.python import BaseOptions, vision

        self.mp = mp
        self.seg = vision.ImageSegmenter.create_from_options(
            vision.ImageSegmenterOptions(
                base_options=BaseOptions(model_asset_path=str(MODELS / "selfie_segmenter.tflite")),
                running_mode=vision.RunningMode.IMAGE,
                output_confidence_masks=True,
                output_category_mask=False,
            )
        )

    def mask(self, rgb, out_wh):
        small = cv2.resize(rgb, (256, 256))
        img = self.mp.Image(image_format=self.mp.ImageFormat.SRGB, data=small)
        conf = self.seg.segment(img).confidence_masks[0].numpy_view()
        if conf.ndim == 3:
            conf = conf[..., 0]
        m = cv2.resize(conf.astype(np.float32), out_wh)
        m = cv2.GaussianBlur(m, (0, 0), 3)
        return np.clip((m - 0.3) / 0.4, 0, 1)


# ---------------------------------------------------------------- 特效


def person_bbox(mask):
    ys, xs = np.where(mask > 0.5)
    if len(xs) < 50:
        h, w = mask.shape
        return w // 2, 0, h
    return int(np.median(xs)), int(ys.min()), int(ys.max())


def transmission_frame(live, bg, mask, t, rng):
    """t: 0=完全在場, 1=完全消失。孫悟空式：閃爍＋垂直速度線＋水平壓縮成一道光。"""
    h, w = live.shape[:2]
    cx, y0, y1 = person_bbox(mask)
    out = bg.astype(np.float32).copy()
    livef = live.astype(np.float32)

    # 1) 壓縮：前 0~0.25 抖動閃爍，0.25~0.85 水平收縮到中線
    if t < 0.25:
        s = 1.0
    else:
        s = max(0.0, 1.0 - (t - 0.25) / 0.6) ** 1.6
    if s > 0.01:
        M = np.float32([[s, 0, cx * (1 - s)], [0, 1, 0]])
        jitter = rng.integers(-4, 5) if t < 0.85 else 0
        M[0, 2] += jitter
        pl = cv2.warpAffine(livef, M, (w, h), borderMode=cv2.BORDER_REPLICATE)
        pm = cv2.warpAffine(mask, M, (w, h))
        flicker = 1.0 if t >= 0.25 else (0.55 + 0.45 * (rng.random() > 0.35))
        # 越縮越亮
        glow = 1.0 + 1.2 * (1 - s) if t >= 0.25 else 1.0
        pl = np.clip(pl * glow + (glow - 1) * 60, 0, 255)
        a = (pm * flicker)[..., None]
        out = out * (1 - a) + pl * a

        # 2) 垂直速度線（漫畫效果）
        n = int(18 + 40 * min(1, t * 2))
        lines = np.zeros((h, w), np.float32)
        xs = np.where(pm.max(axis=0) > 0.3)[0]
        if len(xs):
            for _ in range(n):
                x = int(rng.choice(xs))
                thick = int(rng.integers(1, 4))
                ya = int(rng.integers(0, max(1, y0 + 1)))
                yb = int(rng.integers(min(h - 1, y1), h))
                cv2.line(lines, (x, ya), (x, yb), float(rng.uniform(0.4, 1.0)), thick)
            lines = cv2.GaussianBlur(lines, (0, 0), 1.2) * min(1, t * 3) * (0.3 + 0.7 * s)
            out = out * (1 - lines[..., None]) + 255 * lines[..., None]

    # 3) 收成一道光 → 消散
    if t > 0.7:
        k = 1 - abs(t - 0.88) / 0.18  # 0.7~1.06 之間的光脈衝
        if k > 0:
            beam = np.zeros((h, w), np.float32)
            thick = max(3, int(16 * k))
            cv2.line(beam, (cx, max(0, y0 - 30)), (cx, h), 1.0, thick)
            beam = cv2.GaussianBlur(beam, (0, 0), 4 + 8 * k) * 4.0 * k
            beam = np.clip(beam, 0, 1)
            out = out * (1 - beam[..., None]) + 255 * beam[..., None]
    return np.clip(out, 0, 255).astype(np.uint8)


# ---------------------------------------------------------------- 主程式


def camera_names():
    import AVFoundation as AV

    return [str(d.localizedName()) for d in AV.AVCaptureDevice.devicesWithMediaType_(AV.AVMediaTypeVideo)]


def list_cameras():
    print("鏡頭清單（用 --camera-name 指定名稱的一部分）：")
    for nm in camera_names():
        print(f"  - {nm}")


class NoCamera(Exception):
    """找不到任何有畫面的鏡頭（含沒有相機權限）。"""


class VcamFailed(Exception):
    """OBS Virtual Camera 開不起來。"""


class VcamBusy(Exception):
    """另一個仍在執行的引擎正在佔用虛擬鏡頭。"""


def _is_input_candidate(nm: str) -> bool:
    low = nm.lower()
    return "obs" not in low and "virtual" not in low and "桌上" not in nm and "desk view" not in low


class FileCamera:
    """測試用：把影片檔當鏡頭（照影片 fps 播放，可裁切），播完停在最後一幀。"""

    def __init__(self, path, crop=None):
        self.cap = cv2.VideoCapture(path)
        self.fps = self.cap.get(cv2.CAP_PROP_FPS) or 30
        self.crop = crop
        self.name = f"影片檔 {path}"
        self.t0 = None
        self.last = None

    def read(self, timeout=2.0):
        now = time.time()
        if self.t0 is None:
            self.t0 = now
        target = int((now - self.t0) * self.fps)
        while self.cap.get(cv2.CAP_PROP_POS_FRAMES) <= target:
            ok, f = self.cap.read()
            if not ok:  # 播完就從頭循環
                self.cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
                self.t0 = now
                break
            if self.crop:
                x, y, w, h = self.crop
                f = f[y : y + h, x : x + w]
            self.last = f
        time.sleep(1 / self.fps)
        return (self.last is not None), self.last

    def release(self):
        self.cap.release()


def open_camera(name: str | None, w: int, h: int):
    """依名稱開鏡頭；沒指定就依序試 MacBook 內建 → iPhone → 其他，挑第一台真的有出畫面的。

    不用 OpenCV 的編號：裝了 OBS 後編號會亂，曾經開到 OBS 自己（自己拍自己）。
    MacBook 螢幕蓋著時內建鏡頭不出畫面，所以要實際讀到畫面才算數。
    """
    from avcam import AVCamera

    names = [n for n in camera_names() if _is_input_candidate(n)]
    if name:
        order = [n for n in names if name.lower() in n.lower()]
        if not order:
            raise NoCamera(f"找不到名稱含「{name}」的鏡頭。--list-cameras 看清單。")
    else:
        rank = lambda n: 0 if ("macbook" in n.lower() or "facetime" in n.lower() or "內建" in n) else (1 if "iphone" in n.lower() else 2)
        order = sorted(names, key=rank)
    for nm in order:
        try:
            cap = AVCamera(nm, w, h)
        except RuntimeError as e:
            print(f"  ✗ {nm}：{e}")
            continue
        ok, f = cap.read(timeout=4.0)
        if ok and f is not None and f.mean() > 3:
            return cap, f
        print(f"  ✗ {nm}：沒有畫面（MacBook 螢幕蓋著？iPhone 沒靠近？）")
        cap.release()
    raise NoCamera("沒有任何鏡頭有畫面。請確認相機權限（系統設定 → 隱私權與安全性 → 相機）。")


def capture_background(cap, seconds, show, dest=DEFAULT_BG):
    print(f"📸 {seconds} 秒後拍背景，請離開鏡頭畫面…")
    t0 = time.time()
    while time.time() - t0 < seconds:
        ok, f = cap.read()
        if ok and show:
            left = seconds - (time.time() - t0)
            v = f.copy()
            cv2.putText(v, f"Leave the frame: {left:0.1f}s", (40, 80), cv2.FONT_HERSHEY_SIMPLEX, 1.6, (0, 255, 255), 4)
            cv2.imshow(PREVIEW_WIN, v)
            cv2.waitKey(1)
    frames = []
    for _ in range(20):
        ok, f = cap.read()
        if ok:
            frames.append(f.astype(np.float32))
    bg = np.median(np.stack(frames), axis=0).astype(np.uint8)
    cv2.imwrite(str(dest), bg)
    print(f"✅ 背景已存到 {dest}")
    return bg


WORKER_PIDFILE = Path("/tmp/instant_transmission_vcam.pid")


def _parent_alive(ppid: int) -> bool:
    """父程序 ppid 還活著嗎？父程序死掉後子程序會被 launchd（pid 1）收養，ppid 變成 1。"""
    if ppid <= 1:
        return False
    try:
        os.kill(ppid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def _kill_stale_worker(protect_live: bool = False):
    """上次沒收乾淨的虛擬鏡頭子程序會跟這次搶 OBS Virtual Camera（Meet 會變成沒畫面），先清掉。

    protect_live=True（控制模式）：子程序的父引擎還活著 → 不殺，丟 VcamBusy；只清父程序已死的殘留。
    """
    import signal as _sig
    import subprocess

    try:
        pid = int(WORKER_PIDFILE.read_text().strip())
    except (OSError, ValueError):
        return
    try:
        # 一次 ps 同時拿 ppid 與指令列
        info = subprocess.run(["ps", "-o", "ppid=,command=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        ppid_s, _, cmd = info.partition(" ")
        if "multiprocessing" in cmd:
            if protect_live and _parent_alive(int(ppid_s)):
                raise VcamBusy(f"虛擬鏡頭正被另一個執行中的引擎佔用（子程序 pid {pid}）")
            os.kill(pid, _sig.SIGKILL)
            print(f"🧹 清掉上次殘留的虛擬鏡頭程序 pid {pid}")
    except ProcessLookupError:
        pass
    WORKER_PIDFILE.unlink(missing_ok=True)


def _vcam_worker(shm_name, w, h, fps, lock, stop, status):
    """獨立程序：從共享記憶體拿最新畫面送進 OBS Virtual Camera。

    送畫面的節奏（sleep_until_next_frame）跟鏡頭擷取、手勢偵測分開，主迴圈偶爾慢一點也不會讓 Meet 掉幀。
    """
    from multiprocessing import shared_memory

    import pyvirtualcam

    WORKER_PIDFILE.write_text(str(os.getpid()))
    shm = shared_memory.SharedMemory(name=shm_name)
    buf = np.ndarray((h, w, 3), np.uint8, buffer=shm.buf)
    frame = np.empty_like(buf)
    try:
        cam = pyvirtualcam.Camera(w, h, fps, fmt=pyvirtualcam.PixelFormat.BGR, backend="obs")
    except Exception as e:  # noqa: BLE001
        status.put(("err", str(e)))
        shm.close()
        return
    status.put(("ok", cam.device))
    parent = os.getppid()
    with cam:
        # 主程式掛掉（關終端機、被 kill）就自己結束，避免 Meet 上卡著一張凍結畫面
        while not stop.is_set() and os.getppid() == parent:
            # 有逾時：主程式若在握著鎖時被 kill -9，這裡才不會永遠卡住、跑不到上面的存活檢查
            if lock.acquire(timeout=0.2):
                try:
                    np.copyto(frame, buf)
                finally:
                    lock.release()
            cam.send(frame)
            cam.sleep_until_next_frame()
    shm.close()


class Output:
    def __init__(self, w, h, fps, virtual: bool, first_frame=None, protect_live: bool = False):
        self.proc = None
        self.shm = None
        if not virtual:
            return
        import multiprocessing as mp
        from multiprocessing import shared_memory

        _kill_stale_worker(protect_live)
        try:
            self._start(mp, shared_memory, w, h, fps, first_frame)
        except BaseException:  # 含 SIGTERM 轉成的 KeyboardInterrupt：不留下子程序與共享記憶體
            self.close()
            raise

    def _start(self, mp, shared_memory, w, h, fps, first_frame):
        ctx = mp.get_context("spawn")
        self.shm = shared_memory.SharedMemory(create=True, size=w * h * 3)
        self.buf = np.ndarray((h, w, 3), np.uint8, buffer=self.shm.buf)
        if first_frame is not None:
            self.buf[:] = first_frame

        kind, msg = "err", "虛擬鏡頭子程序沒有回應"
        for attempt in range(3):  # 偶爾子程序啟動會卡住，重試
            self.lock, self.stop, status = ctx.Lock(), ctx.Event(), ctx.Queue()
            self.proc = ctx.Process(
                target=_vcam_worker, args=(self.shm.name, w, h, fps, self.lock, self.stop, status), daemon=True
            )
            self.proc.start()
            try:
                kind, msg = status.get(timeout=15)
                break
            except queue.Empty:
                print(f"⚠️ 虛擬鏡頭啟動逾時，重試（{attempt + 1}/3）…")
                self.proc.kill()
                self.proc.join(timeout=2)
        if kind != "ok":
            self.close()
            raise VcamFailed(
                "開不了 OBS Virtual Camera：\n  "
                + msg
                + "\n→ 系統設定 → 一般 → 登入項目與延伸功能 → 相機延伸功能，打開 OBS Virtual Camera；並確認 OBS 本身沒在開虛擬攝影機。"
            )
        print(f"🎥 虛擬鏡頭輸出中：{msg}（在 Google Meet 選這個）")

    def alive(self) -> bool:
        """沒開虛擬鏡頭（--no-virtual）視為正常；有開就看子程序還在不在。"""
        return self.proc is None or self.proc.is_alive()

    def send(self, frame) -> bool:
        """回傳 False＝0.2 秒內拿不到鎖，這一幀沒送（呼叫端該檢查子程序還在不在）。"""
        if self.proc is None:
            return True
        # 有逾時：子程序若握著鎖時被 kill -9（例如 ./run.sh 清殘留），鎖永遠不會釋放，主迴圈不能卡死在這裡
        if not self.lock.acquire(timeout=0.2):
            return False
        try:
            np.copyto(self.buf, frame)
        finally:
            self.lock.release()
        return True

    def close(self):
        if self.proc is not None:
            self.stop.set()
            self.proc.join(timeout=3)
            if self.proc.is_alive():
                self.proc.kill()
                self.proc.join(timeout=2)
            self.proc = None
        if self.shm is not None:
            self.shm.close()
            try:
                self.shm.unlink()
            except FileNotFoundError:
                pass
            self.shm = None


PREVIEW_WIN = "Instant Transmission (preview)"
FX_CHOICES = ("manga", "goku", "classic")


class Control:
    """控制模式（docs/PROTOCOL.md）：stdin 讀指令、stdout 送 `@ ` 事件。

    事件走另一條複製出來的檔案描述子，原本的 stdout（fd 1）改接到 stderr，
    這樣 print 與 C 函式庫的雜訊都不會混進事件流。
    """

    def __init__(self):
        try:
            sys.stderr.reconfigure(encoding="utf-8")
        except (AttributeError, ValueError):
            pass
        self._out = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8", errors="replace")
        os.dup2(2, 1)
        sys.stdout = sys.stderr
        self._lock = threading.Lock()
        self._closed = False  # 已送 bye：之後（例如讀取緒回 bad_command）一律不再送，bye 必須是最後一行
        self.quit = threading.Event()
        self.cmds: queue.Queue = queue.Queue()
        threading.Thread(target=self._read_stdin, daemon=True).start()

    def emit(self, event: str, **fields):
        # ensure_ascii：不管外殼給的 locale 是什麼，事件行都是純 ASCII，不會編碼出錯
        line = "@ " + json.dumps({"event": event, **fields}, ensure_ascii=True)
        with self._lock:
            if self._closed:
                return
            self._closed = event == "bye"
            try:
                self._out.write(line + "\n")
                self._out.flush()
            except (BrokenPipeError, OSError, ValueError):
                self.quit.set()  # 外殼讀不到事件了，等同外殼已死

    def error(self, code: str, msg: str):
        self.emit("error", code=code, msg=msg)

    def drain(self) -> list:
        out = []
        while True:
            try:
                out.append(self.cmds.get_nowait())
            except queue.Empty:
                return out

    def _read_stdin(self):
        # 直接 os.read(0)：不用帶鎖的 sys.stdin，直譯器結束時不會跟這條 daemon 執行緒互卡
        buf = b""
        while True:
            try:
                chunk = os.read(0, 4096)
            except OSError:
                chunk = b""
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                self._handle(line.decode("utf-8", "replace"))
        if buf.strip():
            self._handle(buf.decode("utf-8", "replace"))
        self.quit.set()  # stdin EOF＝外殼結束

    def _handle(self, line: str):
        parts = line.split()
        if not parts:
            return
        c = parts[0]
        if c == "quit" and len(parts) == 1:
            self.quit.set()
        elif c in ("toggle", "rebg") and len(parts) == 1:
            self.cmds.put((c,))
        elif c == "preview" and len(parts) == 2 and parts[1] in ("on", "off"):
            self.cmds.put(("preview", parts[1] == "on"))
        elif c == "fx" and len(parts) == 2 and parts[1] in FX_CHOICES:
            self.cmds.put(("fx", parts[1]))
        else:
            self.error("bad_command", f"不認得的指令：{' '.join(parts)}")


def _load_bg(path, w, h):
    img = cv2.imread(str(path)) if path else None
    return None if img is None else cv2.resize(img, (w, h))


def _close_preview():
    """真的把預覽視窗關掉：destroyWindow 之後要讓事件迴圈多跑幾輪，視窗才會在畫面上消失。"""
    try:
        cv2.destroyWindow(PREVIEW_WIN)
    except cv2.error:
        pass
    for _ in range(5):
        cv2.waitKey(1)


def run_engine(args, ctl: Control | None, remote_toggle) -> None:
    """主流程。ctl 為 None＝CLI 版（行為與加入控制模式前相同）。"""
    bg_path = (Path(args.data_dir).expanduser() / "background.png") if args.data_dir else DEFAULT_BG
    if ctl:
        bg_path.parent.mkdir(parents=True, exist_ok=True)
        if not args.no_virtual:
            _kill_stale_worker(protect_live=True)  # 有別的引擎在用虛擬鏡頭 → VcamBusy，什麼都不動

    def emit(event, **fields):
        if ctl:
            ctl.emit(event, **fields)

    cap = out = None
    try:
        if args.video_file:
            crop = tuple(int(v) for v in args.crop.split(",")) if args.crop else None
            cap = FileCamera(args.video_file, crop)
            first = cap.read()[1] if cap.cap.isOpened() else None
            if first is None:
                raise NoCamera(f"讀不到影片檔 {args.video_file}")
        else:
            cap, first = open_camera(args.camera_name, args.width, args.height)
        print(f"📷 使用鏡頭：{cap.name}（pid {os.getpid()}）")
        H, W = first.shape[:2]
        if (W, H) != (args.width, args.height):
            print(f"ℹ️  鏡頭實際解析度 {W}x{H}，輸出會縮放成 {args.width}x{args.height}")
        W, H = args.width, args.height
        show = args.preview if ctl else not args.no_preview
        if args.no_preview:
            show = False

        bg = None
        if args.bg:
            bg = cv2.resize(cv2.imread(args.bg), (W, H))
        elif bg_path.exists() and (ctl or not args.new_bg):
            bg = _load_bg(bg_path, W, H)
            if bg is not None:
                print(f"🖼  使用既有背景 {bg_path}（按 b 或 --new-bg 重拍）")
        if bg is None and not ctl:
            bg = cv2.resize(capture_background(cap, 5, show, bg_path), (W, H))
        # 控制模式沒有背景：bg 維持 None，等外殼送 rebg

        det = Detector(args.hold, args.radius)
        seg = Segmenter()
        out = Output(W, H, args.fps, not args.no_virtual, first_frame=cv2.resize(first, (W, H)), protect_live=bool(ctl))
        rng = np.random.default_rng()

        gone = False
        anim = None  # (start_time, direction 'out'|'in')
        bg_use, gain_for = bg, None  # 曝光校正後的背景
        anchor, anchor_for = None, None  # 動畫鎖定的人物位置
        stat_n, stat_t = 0, time.time()
        debug = False
        det_every = 2  # 每兩幀偵測一次省 CPU
        n = 0
        progress = 0.0
        rebg = None  # 控制模式的非阻塞重拍：{"t0", "n", "frames"}
        pending: list = []  # 預覽視窗按鍵轉成的指令（控制模式），下一輪迴圈處理
        last_state = None
        last_ok = time.time()
        stalled = False

        def charging():  # 集氣中：撐住手勢、身體發光（合成與 state 事件共用同一個判斷）
            return progress > 0.05 and args.fx != "classic" and rebg is None

        if isinstance(cap, FileCamera):  # 模型載入花的時間不要吃掉影片開頭
            cap.cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
            cap.t0 = None
        emit("ready", camera=cap.name, pid=os.getpid(), has_bg=bg is not None, fx=args.fx)
        if ctl and bg is None:
            emit("need_bg")
        print("🫵  兩指併攏放眉心 → 瞬間移動。再做一次 → 回來。按 v 手動切換、b 重拍背景、q 離開。")
        while True:
            now = time.time()
            if ctl:
                if ctl.quit.is_set():
                    break
                pending += ctl.drain()
                for c in pending:
                    if c[0] == "toggle":
                        if rebg is not None:
                            pass  # 倒數拍背景時不消失
                        elif bg is None:
                            ctl.error("no_bg", "還沒有背景圖，請先重拍背景")
                        elif anim is None:
                            remote_toggle[0] = True
                    elif c[0] == "rebg":
                        if rebg is None:
                            rebg = {"t0": now, "n": 6, "frames": []}
                            anim, gone, remote_toggle[0] = None, False, False
                            progress = 0.0  # 重拍期間不偵測手勢：舊進度留著的話，拍完第一幀會誤報 charging、閃一下光暈
                    elif c[0] == "preview":
                        if c[1]:
                            show = True
                        else:
                            show = False
                            _close_preview()
                        ctl.emit("preview", on=c[1])
                    elif c[0] == "fx":
                        args.fx = c[1]
                        ctl.emit("fx", fx=c[1])
                pending = []
            ok, frame = cap.read()
            if not ok:
                if ctl and not stalled and time.time() - last_ok > 5:
                    stalled = True
                    ctl.error("no_frames", "鏡頭超過 5 秒沒有畫面")
                continue
            now = time.time()
            last_ok = now
            if stalled:
                stalled, last_state = False, None  # 恢復後重送目前狀態
            raw = frame
            frame = cv2.resize(frame, (W, H))
            n += 1
            try:
                if rebg is not None:
                    el = now - rebg["t0"]
                    if el < 5:
                        left = 5 - int(el)
                        if left != rebg["n"]:
                            rebg["n"] = left
                            ctl.emit("countdown", n=left)
                    else:
                        rebg["frames"].append(raw)
                        if len(rebg["frames"]) >= 20:
                            frames, rebg = rebg["frames"], None  # 先結束重拍：失敗也不會每幀重試、frames 越堆越多
                            try:
                                img = np.median(np.stack(frames), axis=0).astype(np.uint8)
                                saved = cv2.imwrite(str(bg_path), img)
                            except Exception as e:  # noqa: BLE001 — 一定要回 bg_saved 或 bg_save_failed，外殼倒數才不會卡住
                                print("⚠️ 背景處理失敗：", e)
                                saved = False
                            if saved:
                                bg = cv2.resize(img, (W, H))
                                bg_use, gain_for = bg, None
                                ctl.emit("bg_saved", path=str(bg_path))
                            else:
                                ctl.error("bg_save_failed", f"背景圖存不進 {bg_path}")
                fire = False
                if remote_toggle[0] and anim is None:
                    remote_toggle[0] = False
                    fire = bg is not None and rebg is None  # 沒背景（控制模式）或重拍中不消失
                if anim is None and n % det_every == 0 and bg is not None and rebg is None:
                    small = cv2.cvtColor(cv2.resize(frame, (640, int(640 * H / W))), cv2.COLOR_BGR2RGB)
                    g_fire, progress = det.update(small, now)
                    fire = fire or g_fire
                if fire:
                    anim = (now, "in" if gone else "out")
                    progress = 0.0  # 集氣結束，免得動畫後殘留的進度讓畫面多閃一幀光暈
                    print(("⚡ 瞬間移動！" if not gone else "⚡ 回來了！") + f" t={now:.2f}", flush=True)

                if anim is not None:
                    t = (now - anim[0]) / args.duration
                    mask = seg.mask(cv2.cvtColor(frame, cv2.COLOR_BGR2RGB), (W, H))
                    if anim[0] != anchor_for:
                        # 鎖定位置：整段動畫都用第一幀的人物位置（消失後遮罩會抓到別的東西，光會跑掉）
                        anchor_for, anchor = anim[0], fx_manga.make_anchor(mask)
                    if anim[1] == "out" and anim[0] != gain_for:
                        # 曝光校正：用「人以外」的像素把背景亮度對齊現場，切換時才不會一閃
                        gain_for = anim[0]
                        room = mask < 0.15
                        if room.sum() > 1000:
                            g = frame[room].mean(axis=0) / (bg[room].mean(axis=0) + 1e-6)
                            bg_use = np.clip(bg.astype(np.float32) * np.clip(g, 0.8, 1.25), 0, 255).astype(np.uint8)
                        else:
                            bg_use = bg
                    tt = min(1.0, t) if anim[1] == "out" else max(0.0, 1.0 - t)
                    if args.fx == "classic":
                        composed = transmission_frame(frame, bg_use, mask, tt, rng)
                    elif args.fx == "goku":
                        composed = fx.transmission_v2(frame, bg_use, mask, tt, rng, anchor=anchor)
                    else:
                        composed = fx_manga.transmission(frame, bg_use, mask, tt, anchor, n)
                    if t >= 1.0:
                        gone = anim[1] == "out"
                        anim = None
                elif gone:
                    composed = bg_use
                elif charging():
                    # 集氣：撐住手勢期間身體發光（會議裡看得到）
                    mask = seg.mask(cv2.cvtColor(frame, cv2.COLOR_BGR2RGB), (W, H))
                    composed = fx.aura(frame, mask, progress, now) if args.fx == "goku" else fx_manga.charge(frame, mask, progress, n)
                else:
                    composed = frame
            except Exception as e:  # noqa: BLE001 — 任何錯誤都退回原始畫面，不讓會議卡住
                print("⚠️ 處理錯誤，暫時輸出原始畫面：", e)
                composed, anim, gone = frame, None, False

            sent = out.send(composed)
            if ctl and (not sent or n % 30 == 0) and not out.alive():
                # 例如 ./run.sh 啟動時把我們的子程序當殘留清掉：不能繼續假裝「輸出中」
                raise VcamFailed("虛擬鏡頭子程序意外結束")
            if ctl:
                if anim is not None:
                    state = "vanishing" if anim[1] == "out" else "returning"
                elif gone:
                    state = "gone"
                elif charging():
                    state = "charging"
                else:
                    state = "live"
                if state != last_state:
                    last_state = state
                    ctl.emit("state", state=state)
            if args.stats:
                stat_n += 1
                if now - stat_t >= 3:
                    print(f"📊 {stat_n / (now - stat_t):.1f} fps, gone={gone}", flush=True)
                    stat_n, stat_t = 0, now

            if show:
                view = composed.copy()
                if debug:
                    d = det.st.debug
                    cv2.putText(view, f"{d} hold={progress:.2f} gone={gone}", (10, 30), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (0, 255, 0), 2)
                if rebg is not None:
                    msg = f"Leave the frame: {max(0, 5 - (now - rebg['t0'])):0.1f}s" if now - rebg["t0"] < 5 else "Capturing..."
                    cv2.putText(view, msg, (40, 80), cv2.FONT_HERSHEY_SIMPLEX, 1.6, (0, 255, 255), 4)
                if progress > 0 and anim is None:
                    cv2.rectangle(view, (0, H - 8), (int(W * progress), H), (0, 200, 255), -1)
                cv2.imshow(PREVIEW_WIN, view)
                key = cv2.waitKey(1) & 0xFF
                if key == ord("q") and not ctl:
                    break
                if key == ord("d"):
                    debug = not debug
                if key == ord("v"):
                    if ctl:
                        pending.append(("toggle",))
                    elif anim is None:
                        anim = (now, "in" if gone else "out")
                if key == ord("b"):
                    if ctl:
                        pending.append(("rebg",))
                    else:
                        bg = cv2.resize(capture_background(cap, 5, show, bg_path), (W, H))
                        bg_use, gain_for = bg, None
    finally:
        # 收尾期間（含 quit 指令觸發的正常收尾）不讓 SIGTERM／SIGHUP 轉成的 KeyboardInterrupt 打斷清理；
        # 真的卡住時外殼會再送 SIGKILL。
        import signal

        for _s in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(_s, signal.SIG_IGN)
        if out is not None:
            out.close()
        if cap is not None:
            cap.release()
        cv2.destroyAllWindows()


def main() -> int:
    ap = argparse.ArgumentParser(description="孫悟空瞬間移動虛擬鏡頭")
    ap.add_argument("--camera-name", default=None, help="輸入鏡頭名稱的一部分，例如 iPhone、MacBook（預設自動挑有畫面的）")
    ap.add_argument("--list-cameras", action="store_true")
    ap.add_argument("--width", type=int, default=1280)
    ap.add_argument("--height", type=int, default=720)
    ap.add_argument("--fps", type=int, default=30)
    ap.add_argument("--hold", type=float, default=0.8, help="手勢要維持幾秒才觸發")
    ap.add_argument("--radius", type=float, default=0.9, help="指尖離眉心多近才算（以眼距為單位）")
    ap.add_argument("--duration", type=float, default=0.9, help="消失特效長度（秒）")
    ap.add_argument("--fx", choices=list(FX_CHOICES), default="manga", help="manga=漫畫集中線＋シュン！（預設）；goku=金色光暈＋衝擊波；classic=第一版")
    ap.add_argument("--glow", choices=list(fx.PALETTES), default="gold", help="光暈顏色：gold（預設）或 blue")
    ap.add_argument("--new-bg", action="store_true", help="啟動時重拍背景")
    ap.add_argument("--no-virtual", action="store_true", help="只開預覽，不輸出虛擬鏡頭")
    ap.add_argument("--no-preview", action="store_true")
    ap.add_argument("--stats", action="store_true", help="每 3 秒印出輸出 FPS")
    ap.add_argument("--video-file", help="測試用：用影片檔當鏡頭輸入")
    ap.add_argument("--crop", help="配合 --video-file：x,y,w,h")
    ap.add_argument("--bg", help="指定背景圖檔（預設 background.png）")
    ap.add_argument("--control", action="store_true", help="控制模式：stdin 收指令、stdout 送 @ 事件（見 docs/PROTOCOL.md）")
    ap.add_argument("--data-dir", help="background.png 的讀寫資料夾（預設：程式所在資料夾）")
    ap.add_argument("--preview", action="store_true", help="控制模式下一開始就顯示預覽視窗")
    args = ap.parse_args()

    fx.set_palette(args.glow)
    if args.list_cameras:
        list_cameras()
        return 0

    import signal

    quitting = [False]

    def _quit(*_):
        if quitting[0]:
            return  # 已經在收尾，重複的訊號不再打斷清理
        quitting[0] = True
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, _quit)
    signal.signal(signal.SIGHUP, _quit)
    # 外部觸發：kill -USR1 <pid> 等於按 v（方便測試，或綁快捷鍵）
    remote_toggle = [False]
    signal.signal(signal.SIGUSR1, lambda *_: remote_toggle.__setitem__(0, True))

    ctl = Control() if args.control else None
    if ctl is None:
        try:
            run_engine(args, None, remote_toggle)
        except KeyboardInterrupt:
            pass
        except (NoCamera, VcamFailed) as e:
            sys.exit(str(e))
        return 0

    code = 0
    try:
        run_engine(args, ctl, remote_toggle)
    except KeyboardInterrupt:
        pass
    except NoCamera as e:
        ctl.error("no_camera", str(e))
        code = 2
    except VcamBusy as e:
        ctl.error("vcam_busy", str(e))
        code = 3
    except VcamFailed as e:
        ctl.error("vcam_failed", str(e))
        code = 3
    except Exception as e:  # noqa: BLE001
        import traceback

        traceback.print_exc()
        ctl.error("internal", f"引擎內部錯誤：{e}")
        code = 1
    ctl.emit("bye")
    return code


if __name__ == "__main__":
    sys.exit(main())
