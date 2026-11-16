"""瞬間移動特效 v2：集氣光暈 → 殘影色散 → 收成一道光 → 閃光＋衝擊波＋火花。

所有函式都吃 BGR uint8 畫面與 0..1 的人像遮罩，回傳 BGR uint8。
"""

from __future__ import annotations

import cv2
import numpy as np

PALETTES = {  # BGR：(光暈, 火花)
    "gold": (np.array([60, 205, 255], np.float32), np.array([120, 230, 255], np.float32)),  # 超級賽亞人金
    "blue": (np.array([255, 235, 190], np.float32), np.array([200, 245, 255], np.float32)),  # 偏藍的白光
}
GLOW, SPARK = PALETTES["gold"]


def set_palette(name: str):
    global GLOW, SPARK
    GLOW, SPARK = PALETTES[name]


def _bbox(mask):
    ys, xs = np.where(mask > 0.5)
    h, w = mask.shape
    if len(xs) < 50:
        return w // 2, h // 2, 0, h
    return int(np.median(xs)), int(np.median(ys)), int(ys.min()), int(ys.max())


def _soft(img, sigma):
    """大範圍模糊在 1/4 解析度做再放大：光暈本來就是糊的，看不出差別，但快很多。"""
    h, w = img.shape[:2]
    if sigma < 4:
        return cv2.GaussianBlur(img, (0, 0), sigma)
    small = cv2.resize(img, (w // 4, h // 4), interpolation=cv2.INTER_AREA)
    small = cv2.GaussianBlur(small, (0, 0), sigma / 4)
    return cv2.resize(small, (w, h), interpolation=cv2.INTER_LINEAR)


def _edge_glow(mask, width):
    h, w = mask.shape
    m = cv2.resize(mask, (w // 4, h // 4), interpolation=cv2.INTER_AREA)
    k = max(3, int(width / 4) | 1)
    ker = np.ones((k, k), np.uint8)
    edge = np.clip(cv2.dilate(m, ker) - cv2.erode(m, ker), 0, 1)
    edge = cv2.GaussianBlur(edge, (0, 0), max(1.0, width * 0.2))
    return cv2.resize(edge, (w, h), interpolation=cv2.INTER_LINEAR)


def _add(out, alpha, color):
    a = np.clip(alpha, 0, 1)[..., None]
    return out * (1 - a) + color * a


def aura(frame, mask, strength, t_now):
    """集氣：手勢撐住期間的身體光暈。strength 0..1（= 按住進度），t_now 用來做脈動。"""
    if strength <= 0.02:
        return frame
    pulse = 0.75 + 0.25 * np.sin(t_now * 22)
    g = _edge_glow(mask, 6 + 18 * strength) * (1.6 * strength * pulse)
    out = _add(frame.astype(np.float32), g, GLOW)
    return np.clip(out, 0, 255).astype(np.uint8)


def _shift(img, dx):
    M = np.float32([[1, 0, dx], [0, 1, 0]])
    return cv2.warpAffine(img, M, (img.shape[1], img.shape[0]), borderMode=cv2.BORDER_REPLICATE)


def transmission_v2(live, bg, mask, t, rng, seed=7, work_width=960, anchor=None):
    """t: 0=完全在場, 1=完全消失（倒著播就是出現）。

    在 work_width 寬度下算再放大：轉場只有 0.9 秒、畫面很亂，看不出差別，但 720p 下能穩在 30fps。
    """
    h0, w0 = live.shape[:2]
    if w0 > work_width:
        sz = (work_width, int(h0 * work_width / w0))
        small = _transmission(cv2.resize(live, sz, interpolation=cv2.INTER_AREA),
                              cv2.resize(bg, sz, interpolation=cv2.INTER_AREA),
                              cv2.resize(mask, sz, interpolation=cv2.INTER_AREA), t, rng, seed, w0 / work_width, anchor)
        return cv2.resize(small, (w0, h0), interpolation=cv2.INTER_LINEAR)
    return _transmission(live, bg, mask, t, rng, seed, 1.0, anchor)


def _transmission(live, bg, mask, t, rng, seed, px, anchor=None):
    """px：像素尺寸比例（縮小計算時，位移、半徑等跟著縮）。"""
    h, w = live.shape[:2]
    if anchor is not None:  # 動畫開始時鎖定的位置（人消失後遮罩會抓到別的東西）
        cx, cy, y0, y1 = (int(v / px) for v in (anchor.cx, anchor.cy, anchor.y0, anchor.y1))
    else:
        cx, cy, y0, y1 = _bbox(mask)
    out = bg.astype(np.float32).copy()
    livef = live.astype(np.float32)
    prng = np.random.default_rng(seed)  # 火花用固定亂數，動畫才連貫

    # ── 1) 身體層：0~0.2 集氣，0.2~0.38 殘影色散，0.38~0.72 收縮成光
    if t < 0.72:
        s = 1.0 if t < 0.38 else max(0.0, 1 - (t - 0.38) / 0.34) ** 1.5
        M = np.float32([[s, 0, cx * (1 - s)], [0, 1, 0]])
        pl = cv2.warpAffine(livef, M, (w, h), borderMode=cv2.BORDER_REPLICATE)
        pm = cv2.warpAffine(mask, M, (w, h))

        # 越縮越亮，最後接近純白
        white = 0.0 if t < 0.38 else min(1.0, (t - 0.38) / 0.3)
        pl = pl * (1 - white) + 255 * white

        if 0.2 <= t < 0.45:
            # 色散：B、R 通道往反方向錯開，加上 2 道殘影
            k = 1 - abs(t - 0.32) / 0.13
            d = int((6 + 22 * max(0, k)) / px)
            b, g, r = cv2.split(pl)
            pl = cv2.merge([_shift(b, -d), g, _shift(r, d)])
            for gdx, ga in ((-int((40 * k + 10) / px), 0.35), (int((55 * k + 10) / px), 0.25)):
                gm = _shift(pm, gdx) * ga * max(0, k)
                out = _add(out, gm, _shift(pl, gdx))
            flick = 0.55 if rng.random() < 0.3 else 1.0
        else:
            flick = 1.0
        out = _add(out, pm * flick, pl)

        # 身體邊緣的氣（集氣階段最強）
        gs = 1.0 if t < 0.25 else max(0.0, 1 - (t - 0.25) / 0.35)
        if gs > 0:
            pulse = 0.8 + 0.2 * np.sin(t * 60)
            out = _add(out, _edge_glow(pm, 24 / px) * 1.7 * gs * pulse, GLOW)  # 跟集氣光暈同粗細，接得上

        # 垂直速度線
        if t >= 0.25:
            lines = np.zeros((h, w), np.float32)
            xs = np.where(pm.max(axis=0) > 0.3)[0]
            if len(xs):
                for _ in range(int(25 + 35 * min(1, (t - 0.25) * 4))):
                    x = int(rng.choice(xs))
                    cv2.line(lines, (x, int(rng.integers(0, max(1, y0)))), (x, int(rng.integers(min(h - 1, max(0, y1 - int(40 / px))), h))),
                             float(rng.uniform(0.3, 0.9)), int(rng.integers(1, 3)))
                out = _add(out, cv2.GaussianBlur(lines, (0, 0), 1.0) * 0.8, GLOW)

    # ── 2) 一道光：0.6~0.86
    if 0.6 <= t < 0.86:
        k = 1 - abs(t - 0.73) / 0.13
        beam = np.zeros((h, w), np.float32)
        cv2.line(beam, (cx, 0), (cx, h), 1.0, max(2, int((6 + 14 * k) / px)))
        core = cv2.GaussianBlur(beam, (0, 0), 3) * 3.0 * k
        bloom = _soft(beam, 30 / px) * 3.0 * k
        out = _add(out, bloom, GLOW)
        out = _add(out, core, np.array([255, 255, 255], np.float32))

    # ── 3) 閃光：0.72~0.82 全畫面一閃
    if 0.72 <= t < 0.80:  # 短而不刺眼：約 2 幀
        f = 1 - abs(t - 0.75) / 0.05
        out = out + 85 * max(0, f)

    # ── 4) 衝擊波環＋火花：0.74~1.0
    if t >= 0.74:
        p = (t - 0.74) / 0.26  # 0..1
        fade = (1 - p) ** 1.3
        ring = np.zeros((h, w), np.float32)
        rx, ry = int((40 + 700 * p ** 0.7) / px), int((25 + 260 * p ** 0.7) / px)
        cv2.ellipse(ring, (cx, cy), (rx, ry), 0, 0, 360, 1.0, max(2, int(16 * fade / px)))
        ring = np.clip(_soft(ring, 2 + 4 * p) * 3.5 * fade, 0, 1)
        out = _add(out, ring, GLOW)

        sparks = np.zeros((h, w), np.float32)
        n = 70
        ang = prng.uniform(0, 2 * np.pi, n)
        spd = prng.uniform(150, 650, n) / px
        ys0 = prng.uniform(y0, y1, n)
        for a_, v_, sy in zip(ang, spd, ys0):
            d = v_ * p
            x = int(cx + np.cos(a_) * d)
            y = int(sy + np.sin(a_) * d * 0.5 + 300 * p * p / px)  # 一點重力
            tail = (int(x - np.cos(a_) * 18 * fade / px), int(y - np.sin(a_) * 9 * fade / px))
            cv2.line(sparks, tail, (x, y), 1.0, 2)
        sparks = np.clip(cv2.GaussianBlur(sparks, (0, 0), 1.0) * 2.5 * fade, 0, 1)
        out = _add(out, sparks, SPARK)

    return np.clip(out, 0, 255).astype(np.uint8)
