#!/usr/bin/env python3
"""產生瞬間移動 logo 的 SVG 母版與選單列字形（幾何的唯一來源）。

用法：.venv/bin/python assets/logo/build_logo.py
輸出（都在本資料夾）：mark.svg、mark-simple.svg、menubar/*.svg
- SVG 是母版；app 圖示在建置時由 assets/logo/render.swift（icns）直接讀 SVG 渲染（CoreSVG），不會再重畫一份。
- 這支腳本只是「把集中線的隨機抖動固定下來」的產生器：改 SEED／參數後重跑，SVG 才會變。
- 只用到 CoreSVG 吃得下的語法：polygon／path／rect／circle／clipPath，不用 CSS、filter、paint-order。
- SFX 的字形輪廓從系統的 Hiragino Sans W9 取出轉成 path，所以 SVG 不依賴字型。
"""

from __future__ import annotations

import math
import random
from pathlib import Path

HERE = Path(__file__).resolve().parent
INK, PAPER = "#000000", "#FFFFFF"  # 與 fx_manga.py 的 INK／PAPER 同值
SFX_FONT = "/System/Library/Fonts/ヒラギノ角ゴシック W9.ttc"
SEED = 7


def f(x: float) -> str:
    return f"{x:.1f}".rstrip("0").rstrip(".")


def pts(points) -> str:
    return " ".join(f"{f(x)},{f(y)}" for x, y in points)


# ------------------------------------------------------------ 集中線

def focus_rays(cx, cy, n, r_clear, base_r, w_lo, w_hi, jitter, seed=SEED):
    """集中線：每條是「外寬內尖」的楔形，尖端停在淨空圈外，長短不齊（跟 fx_manga._focus_lines 同法）。"""
    rng = random.Random(seed)
    out = []
    for i in range(n):
        th = (i + rng.uniform(-0.28, 0.28)) / n * 2 * math.pi
        r_in = r_clear * rng.uniform(1.0, jitter)
        w = rng.uniform(w_lo, w_hi)
        c, s = math.cos(th), math.sin(th)
        tip = (cx + c * r_in, cy + s * r_in)
        bx, by = cx + c * base_r, cy + s * base_r
        px, py = -s * w / 2, c * w / 2
        out.append(((bx + px, by + py), (bx - px, by - py), tip))
    return out


def rays_svg(rays):
    return "\n".join(f'    <polygon points="{pts(t)}"/>' for t in rays)


# ------------------------------------------------------------ 人像＋白縫

# 完整版（≥128 px）與簡化版（≤64 px）各自一組人像／白縫幾何；簡化版人像放大、白縫加寬，16 px 才看得到縫
GEOM = {
    "full": dict(
        shoulders="M296 730 C296 616 390 566 512 566 C634 566 728 616 728 730 Z", head=(512, 456, 92),
        slit="M512 214 Q580 500 512 826 Q444 500 512 214 Z", slit_ink=20, frame=34, half=True,
        halo=30, rays=dict(n=40, r_clear=170, w_lo=60, w_hi=150, jitter=2.6)),
    "simple": dict(
        shoulders="M200 790 C200 610 340 536 512 536 C684 536 824 610 824 790 Z", head=(512, 398, 138),
        slit="M512 160 Q660 500 512 880 Q364 500 512 160 Z", slit_ink=28, frame=52, half=False,
        halo=30, rays=dict(n=10, r_clear=240, w_lo=210, w_hi=300, jitter=1.5)),
}


def bust(g: dict):
    """完整版：左半實心墨黑、右半只剩線稿＝人被白縫切開、右邊正在消失。簡化版：整個實心。"""
    cx, cy, r = g["head"]
    shape = f'<circle cx="{cx}" cy="{cy}" r="{r}"/><path d="{g["shoulders"]}"/>'
    halo = f'  <g fill="{PAPER}" stroke="{PAPER}" stroke-width="{2 * g["halo"]}" stroke-linejoin="round">{shape}</g>\n'
    if not g["half"]:
        return halo + f'  <g fill="{INK}">{shape}</g>'
    return halo + f"""  <defs>
    <clipPath id="half-l"><rect x="0" y="0" width="512" height="1024"/></clipPath>
    <clipPath id="half-r"><rect x="512" y="0" width="512" height="1024"/></clipPath>
  </defs>
  <g clip-path="url(#half-l)" fill="{INK}">{shape}</g>
  <g clip-path="url(#half-r)" fill="{PAPER}" stroke="{INK}" stroke-width="12" stroke-linejoin="round">{shape}</g>"""


# ------------------------------------------------------------ SFX 字形

def sfx_paths(text: str, size: float):
    """回傳 (path d, 寬, 高)：以 Hiragino W9 字形輪廓排版，原點在左上、y 向下。"""
    from fontTools.pens.svgPathPen import SVGPathPen
    from fontTools.pens.transformPen import TransformPen
    from fontTools.ttLib import TTCollection

    font = TTCollection(SFX_FONT).fonts[0]
    gs, cmap = font.getGlyphSet(), font.getBestCmap()
    upm = font["head"].unitsPerEm
    k = size / upm
    asc = font["hhea"].ascent
    x, d = 0.0, []
    for ch in text:
        name = cmap[ord(ch)]
        pen = SVGPathPen(gs, ntos=lambda v: f"{v:.1f}")
        gs[name].draw(TransformPen(pen, (k, 0, 0, -k, x, asc * k)))
        d.append(pen.getCommands())
        x += gs[name].width * k
    return " ".join(d), x, (asc - font["hhea"].descent) * k


# ------------------------------------------------------------ 母版

BODY = '<rect x="100" y="100" width="824" height="824" rx="184"/>'


def body_open():
    # 描邊畫在 clip 內側：外框 = 漫畫格的粗黑框
    return f"""  <defs><clipPath id="body">{BODY}</clipPath></defs>
  <g fill="{PAPER}">{BODY}</g>"""


# SFX 三層（不靠 paint-order）：白色外暈（把集中線／白縫從字周圍清掉）→ 黑邊（字形 + 描邊）→ 白字填色
SFX = dict(text="シュン！", size=150, tx=268, ty=712, tilt=8,
           ink=8, halo=16)  # ink／halo ＝ 黑邊／白暈「向外」多出的寬度（px）


def sfx_layers():
    c = SFX
    d, w, h = sfx_paths(c["text"], c["size"])
    gg = f'transform="translate({c["tx"]} {c["ty"]}) rotate({c["tilt"]} {f(w/2)} {f(h/2)})"'
    return [f'  <g {gg} stroke-linejoin="round">',
            # 白暈要夠寬（ink+halo ≥ 24）才能把「ユ」中間的開口整個蓋住，否則會漏出 1 px 的黑點（後面的集中線）
            f'    <path d="{d}" fill="{PAPER}" stroke="{PAPER}" stroke-width="{2 * (c["ink"] + c["halo"])}"/>',
            f'    <path d="{d}" fill="{INK}" stroke="{INK}" stroke-width="{2 * c["ink"]}"/>',
            f'    <path d="{d}" fill="{PAPER}"/>',
            "  </g>"]


def mark(simple: bool) -> str:
    g = GEOM["simple" if simple else "full"]
    rays = focus_rays(512, 512, seed=SEED, base_r=760, **g["rays"])
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">',
             f"  <title>瞬間移動 {'簡化版（小尺寸）' if simple else '完整版'}</title>",
             body_open(),
             f'  <g clip-path="url(#body)" fill="{INK}">', rays_svg(rays), "  </g>",
             bust(g),
             f'  <path d="{g["slit"]}" fill="{PAPER}" stroke="{INK}" stroke-width="{g["slit_ink"]}" stroke-linejoin="round"/>']
    if not simple:
        parts.extend(sfx_layers())
    # 外框：粗黑邊（漫畫格）
    parts.append(f'  <g clip-path="url(#body)"><rect x="100" y="100" width="824" height="824" rx="184" fill="none" stroke="{INK}" stroke-width="{2 * g['frame']}"/></g>')
    parts.append("</svg>")
    return "\n".join(parts) + "\n"


# ------------------------------------------------------------ 選單列字形（18x18 pt，黑色＋透明＝template）

def mb(body: str, title: str) -> str:
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 18 18">\n'
            f"  <title>{title}</title>\n  <g fill=\"#000000\">\n{body}\n  </g>\n</svg>\n")


def tick(x0, y0, x1, y1, w):
    """寬端在 (x0,y0)、尖端在 (x1,y1) 的刺線。"""
    d = math.hypot(x1 - x0, y1 - y0)
    px, py = -(y1 - y0) / d * w / 2, (x1 - x0) / d * w / 2
    return f'    <polygon points="{pts([(x0+px,y0+py),(x0-px,y0-py),(x1,y1)])}"/>'


def menubar():
    head = '<circle cx="9" cy="5.6" r="3.1"/>'
    sh = '<path d="M3.6 16.2 C3.6 12.2 6 10.6 9 10.6 C12 10.6 14.4 12.2 14.4 16.2 Z"/>'
    standby = f"""    <g fill="none" stroke="#000000" stroke-width="1.5" stroke-linejoin="round">
      <circle cx="9" cy="5.4" r="2.9"/>
      <path d="M3.7 16 C3.7 12.3 6 10.6 9 10.6 C12 10.6 14.3 12.3 14.3 16 Z"/>
    </g>"""
    live = "\n".join([f"    {head}", f"    {sh}",
                      tick(0.3, 3.4, 3.3, 5.9, 2.2), tick(0.3, 8.8, 3.3, 8.9, 2.2),
                      tick(17.7, 3.4, 14.7, 5.9, 2.2), tick(17.7, 8.8, 14.7, 8.9, 2.2)])
    # 消失：沒有人了，只剩白縫（細長透鏡）＋兩側往內收的速度線
    gone = "\n".join([
        '    <path d="M9 1 Q11.6 9 9 17 Q6.4 9 9 1 Z"/>',
        tick(0.3, 5.6, 5.6, 6.4, 1.5), tick(0.3, 9, 6.0, 9, 1.5), tick(0.3, 12.4, 5.6, 11.6, 1.5),
        tick(17.7, 5.6, 12.4, 6.4, 1.5), tick(17.7, 9, 12.0, 9, 1.5), tick(17.7, 12.4, 12.4, 11.6, 1.5)])
    # 錯誤：氣的刺線爆框（12 角星）＋鏤空驚嘆號，evenodd
    star = []
    for i in range(24):
        a = -math.pi / 2 + i * math.pi / 12
        r = 8.8 if i % 2 == 0 else 5.4
        star.append((9 + r * math.cos(a), 9 + r * math.sin(a)))
    err = (f'    <path fill-rule="evenodd" d="M{pts(star)} Z '
           f'M8.1 4.2 L9.9 4.2 L9.5 10 L8.5 10 Z M9 11.1 a1.05 1.05 0 1 0 0.001 0 Z"/>')
    return {
        "standby": mb(standby, "待機"),
        "live": mb(live, "輸出中"),
        "gone": mb(gone, "已消失"),
        "error": mb(err, "錯誤"),
    }


def write_if_changed(path: Path, text: str) -> None:
    """內容沒變就不重寫，避免無謂地更新 mtime（build_shell.sh 以 SVG 的 mtime 判斷 icns 要不要重做）。"""
    if path.exists() and path.read_text(encoding="utf-8") == text:
        return
    path.write_text(text, encoding="utf-8")


if __name__ == "__main__":
    write_if_changed(HERE / "mark.svg", mark(simple=False))
    write_if_changed(HERE / "mark-simple.svg", mark(simple=True))
    (HERE / "menubar").mkdir(exist_ok=True)
    for k, v in menubar().items():
        write_if_changed(HERE / "menubar" / f"{k}.svg", v)
    print("OK")
