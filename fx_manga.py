"""漫畫版瞬間移動：墨線描邊＋氣的刺線 → 集中線 → 速度線收縮 → 白縫＋「シュン！」。

設計：只用墨黑與紙白；整段唯一的大膽元素是集中線，其他都收斂。
位置一律用動畫開始時鎖定的 anchor，不跟著每幀遮罩跑（人消失後遮罩會抓到別的東西）。
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

import cv2
import numpy as np

INK = (0, 0, 0)
PAPER = (255, 255, 255)
SFX_FONT = Path("/System/Library/Fonts/ヒラギノ角ゴシック W9.ttc")


@dataclass
class Anchor:
    cx: int
    cy: int
    y0: int
    y1: int
    half_w: int


def person_only(mask):
    """只留最大的一塊（人），旁邊的公仔、椅子不要。"""
    m = (mask > 0.5).astype(np.uint8)
    n, lab, stats, _ = cv2.connectedComponentsWithStats(m, connectivity=8)
    if n <= 2:
        return mask
    big = 1 + int(np.argmax(stats[1:, cv2.CC_STAT_AREA]))
    keep = cv2.dilate((lab == big).astype(np.uint8), np.ones((9, 9), np.uint8))
    return mask * keep


def make_anchor(mask) -> Anchor:
    h, w = mask.shape
    ys, xs = np.where(person_only(mask) > 0.5)
    if len(xs) < 50:
        return Anchor(w // 2, h // 2, h // 4, h, w // 6)
    x_lo, x_hi = np.percentile(xs, [5, 95])
    return Anchor(int(np.median(xs)), int(np.median(ys)), int(ys.min()), int(ys.max()), max(20, int((x_hi - x_lo) / 2)))


# ---------------------------------------------------------------- 小工具


def _contours(mask):
    m = (mask > 0.5).astype(np.uint8)
    cs, _ = cv2.findContours(m, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_NONE)
    cs = [c for c in cs if cv2.contourArea(c) > 400]
    return [max(cs, key=cv2.contourArea)] if cs else []


def _keyline(img, mask, ink_w, paper_w):
    """漫畫描邊：外白內黑。"""
    cs = _contours(mask)
    if cs:
        cv2.drawContours(img, cs, -1, PAPER, paper_w, cv2.LINE_AA)
        cv2.drawContours(img, cs, -1, INK, ink_w, cv2.LINE_AA)
    return cs


def _tapered(img, p_wide, p_tip, width, color=INK):
    """一頭粗一頭尖的筆觸（集中線、速度線、氣的刺線都用它）。"""
    d = np.array(p_tip, np.float32) - np.array(p_wide, np.float32)
    n = np.linalg.norm(d) + 1e-6
    perp = np.array([-d[1], d[0]]) / n * (width / 2)
    pw = np.array(p_wide, np.float32)
    poly = np.array([pw + perp, pw - perp, p_tip], np.int32)
    cv2.fillConvexPoly(img, poly, color, cv2.LINE_AA)


def _ki_spikes(img, contours, strength, frame_no, rng_seed=0):
    """氣的刺線：沿輪廓往外冒的短黑刺，每 3 幀重抽一次＝漫畫的「抖動線」。"""
    if not contours or strength <= 0:
        return
    rng = np.random.default_rng(rng_seed + frame_no // 3)
    pts = np.concatenate([c[:, 0, :] for c in contours]).astype(np.float32)
    center = pts.mean(axis=0)
    n = int(18 + 50 * strength)
    for i in rng.choice(len(pts), size=min(n, len(pts)), replace=False):
        p = pts[i]
        out = p - center
        out /= np.linalg.norm(out) + 1e-6
        ang = rng.uniform(-0.35, 0.35)
        c, s = np.cos(ang), np.sin(ang)
        out = np.array([out[0] * c - out[1] * s, out[0] * s + out[1] * c])
        gap = rng.uniform(6, 14)
        length = rng.uniform(14, 46) * (0.4 + 0.6 * strength)
        a = p + out * gap
        _tapered(img, a, a + out * length, rng.uniform(3, 7))


def _focus_lines(h, w, a: Anchor, amount, retract=0.0, seed=11):
    """集中線遮罩（1=墨）。amount 0..1 控制線往內伸多少；retract 0..1 線往外退。"""
    layer = np.zeros((h, w), np.uint8)
    if amount <= 0:
        return layer
    rng = np.random.default_rng(seed)
    n = 190
    angles = np.sort(rng.uniform(0, 2 * np.pi, n))
    far = np.hypot(w, h)
    fx_, fy_ = a.cx, a.y0 + int((a.y1 - a.y0) * 0.3)  # 焦點：臉／胸口
    ex, ey = a.half_w * 0.55 + 30, (a.y1 - a.y0) * 0.32 + 30  # 淨空橢圓（只留臉跟上半身）
    for th in angles:
        jitter = rng.uniform(1.0, 1.9)
        r_in_full = np.hypot(ex * np.cos(th), ey * np.sin(th)) * jitter
        c_, s_ = np.cos(th), np.sin(th)
        # 這條線碰到畫面邊框的距離：從邊框開始往內收，第一幀就看得到
        edge = min((w - fx_) / c_ if c_ > 1e-6 else (-fx_ / c_ if c_ < -1e-6 else far),
                   (h - fy_) / s_ if s_ > 1e-6 else (-fy_ / s_ if s_ < -1e-6 else far))
        r_in = edge - (edge - r_in_full) * amount
        r_in = r_in + (far - r_in) * retract
        tip = (fx_ + np.cos(th) * r_in, fy_ + np.sin(th) * r_in)
        base = (fx_ + np.cos(th) * far, fy_ + np.sin(th) * far)
        _tapered(layer, base, tip, rng.uniform(4, 20), 255)
    return layer


_SFX_CACHE: dict = {}


def _sfx(text, height):
    """「シュン！」：白字＋粗黑邊，回傳 (BGR, alpha)。"""
    key = (text, height)
    if key in _SFX_CACHE:
        return _SFX_CACHE[key]
    from PIL import Image, ImageDraw, ImageFont

    font = ImageFont.truetype(str(SFX_FONT), height)
    stroke = max(4, height // 9)
    l, t, r, b = font.getbbox(text, stroke_width=stroke)
    img = Image.new("RGBA", (r - l + 20, b - t + 20), (0, 0, 0, 0))
    ImageDraw.Draw(img).text((10 - l, 10 - t), text, font=font, fill=(255, 255, 255, 255),
                             stroke_width=stroke, stroke_fill=(0, 0, 0, 255))
    img = img.rotate(8, resample=Image.BICUBIC, expand=True)
    arr = np.array(img)
    out = (cv2.cvtColor(arr[..., :3], cv2.COLOR_RGB2BGR), arr[..., 3].astype(np.float32) / 255)
    _SFX_CACHE[key] = out
    return out


def _paste(dst, src, alpha, x, y, opacity=1.0):
    h, w = src.shape[:2]
    H, W = dst.shape[:2]
    x0, y0, x1, y1 = max(0, x), max(0, y), min(W, x + w), min(H, y + h)
    if x0 >= x1 or y0 >= y1:
        return
    s = src[y0 - y : y1 - y, x0 - x : x1 - x].astype(np.float32)
    a = alpha[y0 - y : y1 - y, x0 - x : x1 - x, None] * opacity
    roi = dst[y0:y1, x0:x1].astype(np.float32)
    dst[y0:y1, x0:x1] = (roi * (1 - a) + s * a).astype(np.uint8)


def _ink(img, layer):
    """把墨的遮罩疊上去（純黑）。"""
    a = (layer.astype(np.float32) / 255)[..., None]
    return (img.astype(np.float32) * (1 - a)).astype(np.uint8)


# ---------------------------------------------------------------- 對外


def charge(frame, mask, strength, frame_no):
    """集氣（手勢撐住時）：描邊＋氣的刺線。"""
    if strength <= 0.02:
        return frame
    out = frame.copy()
    cs = _keyline(out, person_only(mask), ink_w=max(2, int(2 + 3 * strength)), paper_w=int(6 + 6 * strength))
    _ki_spikes(out, cs, strength, frame_no)
    return out


def transmission(live, bg, mask, t, anchor: Anchor, frame_no):
    """t: 0=在場, 1=消失（倒著播＝出現）。"""
    h, w = live.shape[:2]
    a = anchor
    out = bg.copy()
    mask = person_only(mask)

    # 1) 身體：0~0.4 原樣＋描邊＋刺線；0.4~0.7 水平收縮
    if t < 0.7:
        s = 1.0 if t < 0.4 else max(0.0, 1 - (t - 0.4) / 0.3) ** 1.6
        M = np.float32([[s, 0, a.cx * (1 - s)], [0, 1, 0]])
        pl = cv2.warpAffine(live, M, (w, h), borderMode=cv2.BORDER_REPLICATE)
        pm = cv2.warpAffine(mask, M, (w, h))
        al = pm[..., None]
        out = (out * (1 - al) + pl * al).astype(np.uint8)
        cs = _keyline(out, pm, ink_w=5, paper_w=12)
        if t < 0.4:
            _ki_spikes(out, cs, 1.0, frame_no)

    # 2) 集中線：0.12 起往內收，0.82 後往外退
    if 0.12 <= t < 1.0:
        amt = min(1.0, (t - 0.12) / 0.14) ** 0.6
        ret = 0.0 if t < 0.82 else (t - 0.82) / 0.18
        out = _ink(out, _focus_lines(h, w, a, amt, ret))

    # 3) 速度線：收縮期間在人物範圍內往下拉的黑線
    if 0.38 <= t < 0.78:
        rng = np.random.default_rng(frame_no)
        span = max(6, int(a.half_w * (1.2 if t < 0.55 else 0.6)))
        layer = np.zeros((h, w), np.uint8)
        for _ in range(26):
            x = int(a.cx + rng.uniform(-span, span))
            top = int(rng.uniform(0, a.y0 + 30))
            _tapered(layer, (x, top), (x, int(rng.uniform(a.y1 - 60, h + 40))), rng.uniform(2, 6), 255)
        out = _ink(out, layer)

    # 4) 白縫：0.6~0.84 在原位置的一道白色細縫（黑邊）
    if 0.6 <= t < 0.84:
        k = 1 - abs(t - 0.7) / 0.14
        half = max(2, int(3 + 10 * k))
        top, bot = max(0, a.y0 - 50), h
        cv2.rectangle(out, (a.cx - half - 4, top), (a.cx + half + 4, bot), INK, -1)
        cv2.rectangle(out, (a.cx - half, top), (a.cx + half, bot), PAPER, -1)

    # 5) 殘線：0.84~1.0 原位置留三條細墨線，漸淡
    if 0.84 <= t <= 1.0:
        f = 1 - (t - 0.84) / 0.16
        layer = np.zeros((h, w), np.uint8)
        for dx, ln in ((-14, 0.55), (0, 0.8), (12, 0.45)):
            x = a.cx + dx
            y_top = int(a.y0 + (a.y1 - a.y0) * (1 - ln))
            _tapered(layer, (x, h), (x, y_top), 5, int(255 * f))
        out = _ink(out, layer)

    # 6) 狀聲詞「シュン！」：0.62 彈出，0.95 前淡出
    if 0.62 <= t < 0.98:
        pop = 1.0 + 0.35 * max(0.0, 1 - (t - 0.62) / 0.08)
        hgt = int(min(h * 0.17, 130) * pop)
        rgb, al = _sfx("シュン！", hgt)
        op = 1.0 if t < 0.88 else max(0.0, 1 - (t - 0.88) / 0.1)
        x = a.cx + a.half_w // 3
        y = max(10, a.y0 - rgb.shape[0] // 3)
        _paste(out, rgb, al, min(x, w - rgb.shape[1] - 10), y, op)

    return out
