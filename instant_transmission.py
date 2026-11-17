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
import fcntl
import json
import mmap
import os
import queue
import select
import signal
import struct
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

import cv2
import numpy as np

import fx
import fx_manga
from vcam_worker import VCAM_LOCK, _vcam_worker, shm_size, shm_views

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


def _median_bg(frames):
    """多張畫面逐像素取中位數（濾掉路過的人），回傳 uint8 背景圖。"""
    return np.median(np.stack(frames), axis=0).astype(np.uint8)


def _draw_leave_frame(view, left: float | None):
    """在預覽畫面上畫「請離開畫面」倒數；left=None 表示倒數結束、正在擷取。"""
    msg = "Capturing..." if left is None else f"Leave the frame: {left:0.1f}s"
    cv2.putText(view, msg, (40, 80), cv2.FONT_HERSHEY_SIMPLEX, 1.6, (0, 255, 255), 4)


def capture_background(cap, seconds, show, dest=DEFAULT_BG):
    print(f"📸 {seconds} 秒後拍背景，請離開鏡頭畫面…")
    t0 = time.time()
    while time.time() - t0 < seconds:
        ok, f = cap.read()
        if ok and show:
            v = f.copy()
            _draw_leave_frame(v, seconds - (time.time() - t0))
            cv2.imshow(PREVIEW_WIN, v)
            cv2.waitKey(1)
    frames = []
    for _ in range(20):
        ok, f = cap.read()
        if ok:
            frames.append(f)
    bg = _median_bg(frames)
    cv2.imwrite(str(dest), bg)
    print(f"✅ 背景已存到 {dest}")
    return bg


def _try_lock(fd) -> bool:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return False
    return True


def _kill_stale_worker(protect_live: bool = False):
    """上次沒收乾淨的虛擬鏡頭子程序會跟這次搶 OBS Virtual Camera（Meet 會變成沒畫面），先清掉。

    判斷靠 vcam_worker 的 flock：能拿到鎖＝沒有子程序活著（立刻放掉）；拿不到＝有。
    protect_live=True（控制模式）：拿不到就丟 VcamBusy，什麼都不殺；
    否則（CLI）殺掉鎖檔裡記的 pid，最多等 3 秒讓核心放鎖——CLI 一向是後來者把前一個的子程序擠掉。
    """
    fd = os.open(VCAM_LOCK, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        if _try_lock(fd):
            return
        if protect_live:
            raise VcamBusy("虛擬鏡頭正被另一個執行中的引擎佔用")
        killed = None
        deadline = time.time() + 3
        while time.time() < deadline:
            # 子程序剛拿到鎖、pid 還沒寫進去時讀到空字串：下一輪再讀
            pid = int(os.pread(fd, 32, 0).decode().strip() or 0)
            if pid > 1 and pid != killed:
                try:
                    os.kill(pid, signal.SIGKILL)
                    print(f"🧹 清掉上次殘留的虛擬鏡頭程序 pid {pid}")
                except ProcessLookupError:
                    pass
                killed = pid
            time.sleep(0.05)
            if _try_lock(fd):
                return
    finally:
        os.close(fd)  # 關檔同時放掉我們剛拿到的鎖


class Output:
    def __init__(self, w, h, fps, virtual: bool, first_frame=None, protect_live: bool = False):
        self.proc = None
        self.shm = None
        self.stop = self.seq = self.slots = None  # 共享記憶體上的 numpy 視圖（_start 才建）
        if not virtual:
            return
        _kill_stale_worker(protect_live)
        try:
            self._start(w, h, fps, first_frame)
        except BaseException:  # 含 SIGTERM 轉成的 KeyboardInterrupt：不留下子程序與共享記憶體
            self.close()
            raise

    def _start(self, w, h, fps, first_frame):
        import multiprocessing as mp
        from multiprocessing import shared_memory

        ctx = mp.get_context("spawn")
        self.shm = shared_memory.SharedMemory(create=True, size=shm_size(w, h))
        self.stop, self.seq, self.slots = shm_views(self.shm.buf, w, h)
        self.stop[0], self.seq[0] = 0, 0
        if first_frame is not None:
            self.slots[0] = first_frame  # seq=0 → 最新幀在槽 0

        kind, msg = "err", "虛擬鏡頭子程序沒有回應"
        for attempt in range(3):  # 偶爾子程序啟動會卡住，重試
            status = ctx.Queue()
            self.proc = ctx.Process(target=_vcam_worker, args=(self.shm.name, w, h, fps, status), daemon=True)
            self.proc.start()
            try:
                kind, msg = status.get(timeout=15)
                break
            except queue.Empty:
                print(f"⚠️ 虛擬鏡頭啟動逾時，重試（{attempt + 1}/3）…")
                self.proc.kill()
                self.proc.join(timeout=2)
        if kind != "ok":
            raise VcamFailed(
                "開不了 OBS Virtual Camera：\n  "
                + msg
                + "\n→ 系統設定 → 一般 → 登入項目與延伸功能 → 相機延伸功能，打開 OBS Virtual Camera；並確認 OBS 本身沒在開虛擬攝影機。"
            )
        print(f"🎥 虛擬鏡頭輸出中：{msg}（在 Google Meet 選這個）")

    def alive(self) -> bool:
        """沒開虛擬鏡頭（--no-virtual）視為正常；有開就看子程序還在不在。"""
        return self.proc is None or self.proc.is_alive()

    def send(self, frame):
        """把最新畫面放進共享記憶體；不會阻塞（沒有鎖）。子程序死了也照寫，由呼叫端用 alive() 發現。"""
        if self.proc is None:
            return
        n = int(self.seq[0])
        np.copyto(self.slots[(n + 1) & 1], frame)  # 寫進「不是最新」的那一槽，寫完才發佈
        self.seq[0] = n + 1

    def close(self):
        if self.proc is not None:
            self.stop[0] = 1  # 子程序每幀都會看這個旗標；它已經死了也沒關係（沒有鎖可卡）
            self.proc.join(timeout=3)
            if self.proc.is_alive():
                self.proc.kill()
                self.proc.join(timeout=2)
            try:
                self.proc.close()  # 放掉 Process 內部資源，也不再被 multiprocessing 的 _children 抓著
            except ValueError:  # 子程序 kill 後仍沒結束：留給 daemon 機制處理，別讓收尾失敗
                pass
            self.proc = None
        if self.shm is not None:
            self.stop = self.seq = self.slots = None  # numpy 視圖還抓著 shm.buf，先放掉才能 close
            self.shm.close()
            try:
                self.shm.unlink()
            except FileNotFoundError:
                pass
            self.shm = None


PREVIEW_WIN = "Instant Transmission (preview)"  # 只有 CLI 版的 OpenCV 預覽視窗用；控制模式不開任何視窗
FX_CHOICES = ("manga", "goku", "classic")

# ---------------------------------------------------------------- 預覽共享檔（控制模式；排版見 docs/PROTOCOL.md「預覽共享檔」）
# 外殼自己畫原生預覽視窗，引擎只負責把縮小後的輸出畫面寫進記憶體映射檔。全部 little-endian：
#   [0..64)   檔頭：magic "ITPV"、version、w、h、stride、format(1=BGRA)、slot_size、header_size；seq(u64)@32；寫入端 pid(u32)@40
#   槽 k（k=0,1）在 64 + k*slot_size：先 32 bytes 中繼資料（state u32、progress f32、countdown u32、保留 u32、時間戳 u64 ms），再是像素
# 雙槽＋seq 的作法與 vcam_worker 的共享記憶體一樣：幀 s（s≥1）放在槽 s&1，寫入端把新幀寫進「不是最新」的那一槽，寫完才把 seq 設成 s；
# 讀取端複製前後各讀一次 seq，不相等就丟掉重讀。所以中繼資料與像素一定是同一幀，也沒有任何跨程序的鎖。
PV_MAGIC = b"ITPV"
PV_VERSION = 1
PV_FORMAT_BGRA = 1
PV_HEADER = 64
PV_SLOT_HEADER = 32
PV_WIDTH = 640  # 預覽寬度；高度依輸出比例（1280x720 → 640x360）
PV_FPS = 15  # 預覽寫入上限（外殼只是給人看，不需要 30fps，也省 CPU）
PV_STATE = {"live": 0, "charging": 1, "vanishing": 2, "gone": 3, "returning": 4}
PV_COUNTDOWN = 5  # 重拍背景倒數（含擷取）期間的狀態碼；不是 state 事件的值


class PreviewFeed:
    """預覽共享檔的寫入端。建構時 unlink 舊檔再建新檔（絕不在原檔上截斷：舊讀取端的映射會 SIGBUS）；
    檔案在 close() 時刪除（只刪自己建的那個 inode）。建不起來丟例外，呼叫端回 error preview_failed。"""

    def __init__(self, path, out_w, out_h):
        self.path = str(path)
        self.w = min(PV_WIDTH, out_w)
        self.h = max(1, round(self.w * out_h / out_w))
        self.stride = self.w * 4
        self.slot_size = PV_SLOT_HEADER + self.stride * self.h
        self.mm = self.seqv = self.pix = None
        self.ino = None  # 自己建的檔（st_dev, st_ino）：close() 只刪自己的檔，不會刪到之後別的引擎在同路徑新建的檔
        try:
            os.unlink(self.path)
        except FileNotFoundError:
            pass
        fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o644)
        try:
            st = os.fstat(fd)
            self.ino = (st.st_dev, st.st_ino)
            # 真的寫滿 0，不用 ftruncate 開稀疏檔：磁碟滿時在這裡就丟 OSError（→ preview_failed），
            # 而不是之後寫映射頁時才配置失敗、被 SIGBUS 直接殺掉（except 攔不到，會議輸出跟著斷）
            left = memoryview(bytes(PV_HEADER + 2 * self.slot_size))
            while left:
                left = left[os.write(fd, left):]
            self.mm = mmap.mmap(fd, 0)
            struct.pack_into("<4s7I", self.mm, 0, PV_MAGIC, PV_VERSION, self.w, self.h, self.stride, PV_FORMAT_BGRA, self.slot_size, PV_HEADER)
            struct.pack_into("<I", self.mm, 40, os.getpid())
            self.seqv = np.ndarray((1,), np.uint64, buffer=self.mm, offset=32)  # 8 bytes 對齊，一次寫入
            self.seqv[0] = 0  # 0＝還沒有任何一幀
            self.pix = [
                np.ndarray((self.h, self.w, 4), np.uint8, buffer=self.mm, offset=PV_HEADER + k * self.slot_size + PV_SLOT_HEADER)
                for k in (0, 1)
            ]
        except BaseException:
            self.close()
            raise
        finally:
            os.close(fd)
        self.seq = 0

    def write(self, frame_bgr, state: int, progress: float, countdown: int):
        """frame_bgr：任意尺寸的 BGR 輸出畫面，縮小後轉 BGRA（alpha=255）直接寫進映射檔，最後才發佈 seq。"""
        s = self.seq + 1
        k = s & 1
        small = cv2.resize(frame_bgr, (self.w, self.h), interpolation=cv2.INTER_AREA)
        cv2.cvtColor(small, cv2.COLOR_BGR2BGRA, dst=self.pix[k])
        struct.pack_into(
            "<IfIIQ", self.mm, PV_HEADER + k * self.slot_size, state, min(1.0, max(0.0, float(progress))), countdown, 0, int(time.time() * 1000)
        )
        self.seqv[0] = s  # 像素與中繼資料都寫完才發佈
        self.seq = s

    def close(self):
        # numpy 視圖還抓著 mmap 的緩衝，先放掉才能 close（否則 BufferError）
        self.seqv = self.pix = None
        if self.mm is not None:
            self.mm.close()
            self.mm = None
        if self.ino is None:
            return
        try:
            st = os.stat(self.path)
            if (st.st_dev, st.st_ino) == self.ino:
                os.unlink(self.path)
        except OSError:  # 不只 FileNotFoundError：權限等錯誤若往外丟，run_engine 收尾會跳過 out.close()，虛擬鏡頭子程序殘留
            pass
        self.ino = None


class Control:
    """控制模式（docs/PROTOCOL.md）：stdin 讀指令、stdout 送 `@ ` 事件。

    事件走另一條複製出來的檔案描述子，原本的 stdout（fd 1）改接到 stderr，
    這樣 print 與 C 函式庫的雜訊都不會混進事件流。
    """

    def __init__(self, initial=()):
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
        # 啟動參數轉成的指令（例如 --preview）排在最前面、讀取緒開始之前：外殼在 ready 前送的指令（例如使用者把預覽關掉）
        # 排在它後面，代表較新的意圖，最後生效的才會是外殼的設定
        for c in initial:
            self.cmds.put(c)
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


def _watch_usr1():
    """外部觸發：kill -USR1 <pid> 等於按 v（方便測試，或綁快捷鍵）。只有 CLI 模式用。

    不用 signal handler：MacBook 內建鏡頭開始出畫面約 1 秒後，macOS 的人像／反應特效（VFX 框架）會對「整個行程」
    sigaction(SIGUSR1/SIGUSR2, SIG_IGN)，把處理常式蓋掉。改用 kqueue 的 EVFILT_SIGNAL：它在訊號被忽略時仍會記錄「送達」，
    所以行程要先 SIG_IGN（main() 做；預設動作是終止行程），再由主迴圈每圈非阻塞輪詢 kqueue 即可，不必重複重裝。
    回傳 kqueue；系統不支援時回傳 None（外部觸發失效，其他功能不受影響）。"""
    try:
        kq = select.kqueue()
        kq.control([select.kevent(signal.SIGUSR1, filter=select.KQ_FILTER_SIGNAL, flags=select.KQ_EV_ADD)], 0, 0)
        return kq
    except (AttributeError, OSError):
        return None


def run_engine(args, ctl: Control | None, remote_toggle) -> None:
    """主流程。ctl 為 None＝CLI 版（行為與加入控制模式前相同）。"""
    bg_path = (Path(args.data_dir).expanduser() / "background.png") if args.data_dir else DEFAULT_BG
    if ctl:
        bg_path.parent.mkdir(parents=True, exist_ok=True)
        if not args.no_virtual:
            _kill_stale_worker(protect_live=True)  # 有別的引擎在用虛擬鏡頭 → VcamBusy，什麼都不動

    cap = out = feed = None  # feed：控制模式的預覽共享檔寫入端（preview on 才建立）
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
        show = (not ctl) and not args.no_preview  # 只有 CLI 版開 OpenCV 預覽視窗；控制模式的預覽畫面走共享檔（PreviewFeed）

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
        feed_path = Path(os.path.abspath(bg_path.parent / "preview.bin"))
        next_pv = 0.0  # 下一次可以寫預覽的時間（節流到 PV_FPS）
        last_state = None
        last_ok = time.time()
        stalled = False

        def charging():  # 集氣中：撐住手勢、身體發光（合成與 state 事件共用同一個判斷）
            return progress > 0.05 and args.fx != "classic" and rebg is None

        def _emit_preview():  # 預覽開關的唯一回報點：on／off 由 feed 狀態決定，一次指令只會送出一個 preview 事件
            if feed is not None:
                ctl.emit("preview", on=True, path=feed.path, w=feed.w, h=feed.h, format="BGRA")
            else:
                ctl.emit("preview", on=False)

        def _drop_preview(msg):  # 預覽建立／寫入失敗：停掉預覽（輸出不受影響）、先送 error 再送 preview on=false
            nonlocal feed
            if feed is not None:
                feed.close()
                feed = None
            ctl.error("preview_failed", msg)
            _emit_preview()

        if isinstance(cap, FileCamera):  # 模型載入花的時間不要吃掉影片開頭
            cap.cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
            cap.t0 = None
        if ctl:
            ctl.emit("ready", camera=cap.name, pid=os.getpid(), has_bg=bg is not None, fx=args.fx)
            if bg is None:
                ctl.emit("need_bg")
        print("🫵  兩指併攏放眉心 → 瞬間移動。再做一次 → 回來。按 v 手動切換、b 重拍背景、q 離開。")
        last_alive = time.time()
        usr1_kq = None if ctl else _watch_usr1()  # 控制模式不監聽 SIGUSR1（外殼走 stdin；main() 已設成忽略）
        while True:
            now = time.time()
            if usr1_kq is not None and usr1_kq.control(None, 4, 0):
                remote_toggle[0] = True
            if ctl:
                if ctl.quit.is_set():
                    break
                # 虛擬鏡頭子程序死了（例如 ./run.sh 啟動時把我們的子程序當殘留清掉）就不能繼續假裝「輸出中」。
                # 用時間而不是幀數檢查，且放在讀鏡頭之前：鏡頭讀不到畫面、迴圈一直 continue 或幀率掉下來時，
                # 也能在約 0.5 秒內偵測到。
                if now - last_alive >= 0.5:
                    last_alive = now
                    if not out.alive():
                        raise VcamFailed("虛擬鏡頭子程序意外結束")
                for c in ctl.drain():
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
                        if c[1] and feed is None:
                            try:
                                feed = PreviewFeed(feed_path, W, H)
                                next_pv = 0.0
                            except Exception as e:  # noqa: BLE001 — 預覽建不起來不能讓引擎（會議輸出）跟著結束
                                print("⚠️ 預覽共享檔建立失敗：", e)
                                _drop_preview("預覽畫面建立失敗")  # 已送出 error＋on=false，不再重複回報
                                continue
                        elif not c[1] and feed is not None:
                            feed.close()  # 先停止寫入並刪檔，再回報 on=false
                            feed = None
                        _emit_preview()  # 重複 on 也只是回報同一個 path
                    elif c[0] == "fx":
                        args.fx = c[1]
                        ctl.emit("fx", fx=c[1])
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
                                img = _median_bg(frames)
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

            out.send(composed)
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
                if feed is not None and now >= next_pv:
                    # 累加式節流：30fps 的來源也能穩定落在 ~15fps；落後超過一個週期（剛開預覽、鏡頭卡頓）就從現在重新起算，不連寫兩幀補進度
                    next_pv = (next_pv if now - next_pv < 1.0 / PV_FPS else now) + 1.0 / PV_FPS
                    if rebg is not None:  # 重拍期間：狀態碼固定倒數，數字沿用上面已算好的 rebg["n"]（拍背景那段為 0）
                        pv_state, cd = PV_COUNTDOWN, (rebg["n"] if now - rebg["t0"] < 5 else 0)
                    else:
                        pv_state, cd = PV_STATE[state], 0
                    try:
                        feed.write(composed, pv_state, progress, cd)
                    except Exception as e:  # noqa: BLE001 — 預覽壞了不能讓會議的輸出跟著停
                        print("⚠️ 預覽寫入失敗，關閉預覽：", e)
                        _drop_preview("預覽畫面寫入失敗，已關閉預覽")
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
                if progress > 0 and anim is None:
                    cv2.rectangle(view, (0, H - 8), (int(W * progress), H), (0, 200, 255), -1)
                cv2.imshow(PREVIEW_WIN, view)
                key = cv2.waitKey(1) & 0xFF
                if key == ord("q"):
                    break
                if key == ord("d"):
                    debug = not debug
                if key == ord("v") and anim is None:
                    anim = (now, "in" if gone else "out")
                if key == ord("b"):
                    bg = cv2.resize(capture_background(cap, 5, show, bg_path), (W, H))
                    bg_use, gain_for = bg, None
    finally:
        # 收尾期間（含 quit 指令觸發的正常收尾）不讓 SIGTERM／SIGHUP 轉成的 KeyboardInterrupt 打斷清理；
        # 真的卡住時外殼會再送 SIGKILL。
        for _s in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(_s, signal.SIG_IGN)
        if feed is not None:
            feed.close()  # 刪掉預覽共享檔（kill -9 時才會殘留，下次 preview on 會先 unlink 再建）
        if out is not None:
            out.close()
        if cap is not None:
            cap.release()
        if not ctl:
            cv2.destroyAllWindows()  # 控制模式沒開過 OpenCV 視窗，不碰 highgui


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
    ap.add_argument("--preview", action="store_true", help="控制模式下一開始就開預覽畫面（寫共享檔，由外殼顯示；見 docs/PROTOCOL.md）")
    args = ap.parse_args()

    fx.set_palette(args.glow)
    if args.list_cameras:
        list_cameras()
        return 0

    quitting = [False]

    def _quit(*_):
        if quitting[0]:
            return  # 已經在收尾，重複的訊號不再打斷清理
        quitting[0] = True
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, _quit)
    signal.signal(signal.SIGHUP, _quit)
    remote_toggle = [False]
    signal.signal(signal.SIGUSR1, signal.SIG_IGN)  # 預設動作是終止行程：CLI 由 _watch_usr1 用 kqueue 接，控制模式（stdin）直接忽略

    # --preview：一開始就開預覽（第一圈迴圈處理，ready 之後送出含 path 的 preview 事件）
    ctl = Control(initial=[("preview", True)] if args.preview and not args.no_preview else []) if args.control else None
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
    except Exception:  # noqa: BLE001
        import traceback

        traceback.print_exc()  # 例外原文只進 stderr（engine.log），給人看的 msg 不放開發者文字
        ctl.error("internal", "瞬間移動意外停止，詳細內容已寫入記錄檔")
        code = 1
    ctl.emit("bye")
    return code


if __name__ == "__main__":
    sys.exit(main())
