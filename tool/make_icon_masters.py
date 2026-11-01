#!/usr/bin/env python3
"""重绘 mp4fix 图标母版（Claude 美学版）。

**只改画法，不改色。** 底板仍是深蓝→品牌蓝线性渐变
（#162453 → #2F5CEF），强调色仍是原标记里的青色 #7AECFF。

形态语言（对齐 MetaRikka-icon-claude 那套）
------------------------------------------
  · 单一线宽、一笔到底 —— 旧的「两段粗框 + 合拢箭头 + 音轨波形」信息太密，
    改成**一个开口方框**，只留一道竖缝；
  · 大留白 —— 框内只放一枚四角星芒（修复/合拢的抽象），其余全空；
  · 少而准的重笔 —— 全图只有一个强调色落点，星芒填青、不描边；
  · 有机圆角 —— 圆角半径取框边长的 27%，比原来的 22% 更松弛；
  · 小尺寸可读 —— 笔宽 36/512（≈7%）。实测 48dp 传统图标上框笔为 2px
    （理论 1.67px），mdpi 前景层 3px，最密的一档也不至于糊成一片。

产物（覆盖旧母版，供 generate_app_icons.py 读取）
------------------------------------------------
  tool/icon_mark_432.png   标记：透明底，白色开口框 + 青色星芒，已裁 alpha bbox
  tool/icon_plate_432.png  底板：满幅渐变，432×432
  tool/icon_mark.svg       标记矢量源（编辑用）
  tool/icon_plate.svg      底板矢量源（编辑用）

用法：
    python3 tool/make_icon_masters.py      # 需要 cairosvg，仅改素材时跑
    python3 tool/generate_app_icons.py     # 再出各密度 PNG / ico / 预览
"""
from __future__ import annotations

import io
import math
import os

import cairosvg
from PIL import Image

# ── 原始色调，一个字节都不改 ─────────────────────────────
NAVY = "#162453"     # 渐变深蓝端
BLUE = "#2F5CEF"     # 渐变品牌蓝端
CYAN = "#7AECFF"     # 强调色（原标记里的青色）
WHITE = "#FFFFFF"

BOX = 512            # 设计坐标系
INSET = 62           # 框到画布边
RADIUS = 106         # 圆角半径
STROKE = 36          # 笔宽
GAP = 100            # 中间开口宽度
SPARK_RX = 84        # 星芒横向半径
SPARK_RY = 90        # 星芒纵向半径（略长，竖向呼吸感）

HERE = os.path.dirname(os.path.abspath(__file__))


def frame_paths() -> str:
    """开口方框：左右两段 C，中间一道竖缝。"""
    a, b = INSET, BOX - INSET
    c = BOX / 2
    g0, g1 = c - GAP / 2, c + GAP / 2
    r, w = RADIUS, STROKE
    left = (f"M{g0:.1f},{a:.1f} H{a+r:.1f} A{r},{r} 0 0 0 {a:.1f},{a+r:.1f} "
            f"V{b-r:.1f} A{r},{r} 0 0 0 {a+r:.1f},{b:.1f} H{g0:.1f}")
    right = (f"M{g1:.1f},{a:.1f} H{b-r:.1f} A{r},{r} 0 0 1 {b:.1f},{a+r:.1f} "
             f"V{b-r:.1f} A{r},{r} 0 0 1 {b-r:.1f},{b:.1f} H{g1:.1f}")
    out = ""
    for d in (left, right):
        out += (f'<path d="{d}" fill="none" stroke="{WHITE}" stroke-width="{w}" '
                f'stroke-linecap="round" stroke-linejoin="round"/>')
    return out


def spark_path() -> str:
    """四角星芒：超椭圆 n≈0.52，四臂收尖。"""
    cx = cy = BOX / 2
    n, k = 0.58, 96   # 96 点足够平滑，SVG 体积减到 1/4
    pts = []
    for i in range(k):
        t = 2 * math.pi * i / k
        c, s = math.cos(t), math.sin(t)
        base = (abs(c) ** n + abs(s) ** n) ** (1.0 / n)
        pts.append((cx + SPARK_RX * c / base, cy + SPARK_RY * s / base))
    d = "M" + " L".join(f"{x:.2f},{y:.2f}" for x, y in pts) + " Z"
    return f'<path d="{d}" fill="{CYAN}"/>'


def mark_svg() -> str:
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{BOX}" height="{BOX}" '
            f'viewBox="0 0 {BOX} {BOX}">{frame_paths()}{spark_path()}</svg>')


def plate_svg() -> str:
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="432" height="432" '
            'viewBox="0 0 432 432"><defs>'
            '<linearGradient id="g" x1="0" y1="0" x2="0" y2="1">'
            f'<stop offset="0" stop-color="{NAVY}"/>'
            f'<stop offset="1" stop-color="{BLUE}"/>'
            '</linearGradient></defs>'
            '<rect width="432" height="432" fill="url(#g)"/></svg>')


def render(svg: str, px: int) -> Image.Image:
    png = cairosvg.svg2png(bytestring=svg.encode(), output_width=px, output_height=px)
    return Image.open(io.BytesIO(png)).convert("RGBA")


def main() -> None:
    mark_src = mark_svg()
    plate_src = plate_svg()
    open(os.path.join(HERE, "icon_mark.svg"), "w").write(mark_src)
    open(os.path.join(HERE, "icon_plate.svg"), "w").write(plate_src)
    mark = render(mark_src, BOX)
    bb = mark.getchannel("A").point(lambda v: 255 if v > 8 else 0).getbbox()
    mark.crop(bb).save(os.path.join(HERE, "icon_mark_432.png"))
    render(plate_src, 432).convert("RGB").save(os.path.join(HERE, "icon_plate_432.png"))
    print("icon_mark_432.png / icon_plate_432.png / *.svg")


if __name__ == "__main__":
    main()
