#!/usr/bin/env python3
"""生成 mp4fix 的全套应用图标（Android 自适应 + 传统 + Windows .ico）。

**母版**（两个文件，权威来源；由 `tool/make_icon_masters.py` 出图）
------------------------------------------------------------------
  tool/icon_plate_432.png  底板：深蓝→品牌蓝线性渐变，432×432（108dp@xxxhdpi）
  tool/icon_mark_432.png   标记：白色「开口视频框」+ 青色四角星芒（v2.9.7 重绘，
                           Claude 美学的单线大留白画法），已裁到 alpha bbox，透明底

⚠️ 不要再从 `icon_source.png` 之类的插画重绘。v2.7.0 换图标时只改了 res 里的
   PNG，没同步生成器，历史上遗留的 `icon_source.png` 还是 v2.6 之前那版层叠卡片 ——
   照着它重跑生成器会把图标退回两代之前。母版就是上面这两张。

⚠️ 母版别再手工修图：`tool/make_icon_masters.py` 是从 SVG 参数化出图的（配色、
   笔宽、开口、圆角都是常量），改动一律改那个脚本再重跑，否则 SVG 与 PNG 会脱节。

缩放口径（2026-11-01 与 MetaRikka 统一的 41%）
--------------------------------------------
**标记 bbox 宽度 ÷ 可见区(72dp) = 41%；传统图标 ÷ 图标边长 也是 41%。**
不是「50–55%」那套官方建议 —— 真机桌面上那个区间明显偏挤。

⚠️ 比例是**量出来的**，不是参数：`MARK_W_RATIO` 是目标值，`fit_to` 按真实
   alpha bbox 反解缩放，改完跑 `--report` 看实测值。

产物：
  android/app/src/main/res/mipmap-*/ic_launcher.png            传统图标（圆角）
  android/app/src/main/res/mipmap-*/ic_launcher_background.png 自适应背景（满幅渐变）
  android/app/src/main/res/mipmap-*/ic_launcher_foreground.png 自适应前景（透明底 + 居中标记）
  windows/runner/resources/app_icon.ico                        Windows 多尺寸图标
  tool/icon_preview.png                                        预览（人工确认用）

用法：
    python3 tool/generate_app_icons.py
    python3 tool/generate_app_icons.py --report    # 只打印实测比例，不写文件
"""
from __future__ import annotations

import argparse
import os

import numpy as np
from PIL import Image, ImageDraw

MARK_W_RATIO = float(os.environ.get("MARK_W_RATIO", "0.41"))
CANVAS_DP = 108.0            # 自适应画布
VISIBLE_DP = 72.0            # 启动器可见区（外圈 18dp 被裁掉）
LEGACY_DP = 48.0             # 传统图标边长
ALPHA_THR = 8                # 量 bbox 时的 alpha 阈值
MASTER_PX = 432              # 母版边长 = 108dp * 4（xxxhdpi）

DENS = {"mdpi": 1.0, "hdpi": 1.5, "xhdpi": 2.0, "xxhdpi": 3.0, "xxxhdpi": 4.0}


def load_masters(root: str):
    plate_p = os.path.join(root, "tool", "icon_plate_432.png")
    mark_p = os.path.join(root, "tool", "icon_mark_432.png")
    for p in (plate_p, mark_p):
        if not os.path.exists(p):
            raise SystemExit(f"缺少母版：{p}")
    plate = Image.open(plate_p).convert("RGB")
    mark = Image.open(mark_p).convert("RGBA")
    if plate.size != (MASTER_PX, MASTER_PX):
        raise SystemExit(f"母版底板尺寸应为 {MASTER_PX}×{MASTER_PX}，实际 {plate.size}")
    return plate, trim(mark)


def trim(rgba: Image.Image) -> Image.Image:
    box = rgba.getchannel("A").point(lambda v: 255 if v > ALPHA_THR else 0).getbbox()
    return rgba.crop(box) if box else rgba


def mark_width(rgba: Image.Image) -> int:
    box = rgba.getchannel("A").point(lambda v: 255 if v > ALPHA_THR else 0).getbbox()
    if not box:
        raise SystemExit("标记层是空的")
    return box[2] - box[0]


def fit_to(rgba: Image.Image, target_w: float) -> Image.Image:
    """把标记缩放到「实测 bbox 宽度 == target_w」，并裁到 bbox。"""
    w, h = rgba.size
    k = target_w / mark_width(rgba)
    out = rgba.resize((max(1, round(w * k)), max(1, round(h * k))), Image.LANCZOS)
    return trim(out)


def centred(canvas_px: int, rgba: Image.Image) -> Image.Image:
    layer = Image.new("RGBA", (canvas_px, canvas_px), (0, 0, 0, 0))
    layer.alpha_composite(rgba, ((canvas_px - rgba.width) // 2,
                                 (canvas_px - rgba.height) // 2))
    return layer


def squircle_mask(size: int, circle: bool = False) -> Image.Image:
    ss = 4
    m = Image.new("L", (size * ss, size * ss), 0)
    d = ImageDraw.Draw(m)
    if circle:
        d.ellipse((0, 0, size * ss - 1, size * ss - 1), fill=255)
    else:
        d.rounded_rectangle((0, 0, size * ss - 1, size * ss - 1),
                            radius=int(size * ss * 0.223), fill=255)
    return m.resize((size, size), Image.LANCZOS)


def legacy_icon(plate: Image.Image, mark: Image.Image, size: int, circle: bool = False):
    """传统图标：满幅渐变底板 + 居中标记（41% 图标边长）。"""
    big = size * 4
    base = plate.resize((big, big), Image.LANCZOS).convert("RGBA")
    m = fit_to(mark, MARK_W_RATIO * big)
    base.alpha_composite(m, ((big - m.width) // 2, (big - m.height) // 2))
    ic = base.convert("RGB").resize((size, size), Image.LANCZOS).convert("RGBA")
    ic.putalpha(squircle_mask(size, circle))
    return ic


def build(root: str, report_only: bool) -> None:
    res = os.path.join(root, "android", "app", "src", "main", "res")
    plate, mark = load_masters(root)
    print(f"母版 底板 {plate.size[0]}×{plate.size[1]}  标记 {mark.size[0]}×{mark.size[1]}")

    rows = []
    for name, scale in DENS.items():
        canvas = int(round(CANVAS_DP * scale))
        leg = int(round(LEGACY_DP * scale))
        visible = VISIBLE_DP * scale

        fg = centred(canvas, fit_to(mark, MARK_W_RATIO * visible))
        bg = plate.resize((canvas, canvas), Image.LANCZOS)
        ic = legacy_icon(plate, mark, leg)

        fg_w = mark_width(fg)
        # 传统图标量的是同一枚标记（合成前的那层），与前景层同一把尺子；
        # 不拿成图和底板比差值 —— 重采样后的软边会多算 1~2px。
        leg_w = mark_width(fit_to(mark, MARK_W_RATIO * leg * 4)) / 4.0
        leg_w = int(round(leg_w))
        rows.append((name, canvas, fg_w, fg_w / visible, leg_w, leg_w / leg))

        if report_only:
            continue
        d_out = os.path.join(res, f"mipmap-{name}")
        os.makedirs(d_out, exist_ok=True)
        fg.save(os.path.join(d_out, "ic_launcher_foreground.png"))
        bg.save(os.path.join(d_out, "ic_launcher_background.png"))
        ic.save(os.path.join(d_out, "ic_launcher.png"))

    print("\n标记 bbox 宽度 ÷ 可见区(72dp) 与 ÷ 传统图标边长：")
    for name, canvas, fw, fr, lw, lr in rows:
        print(f"  {name:<8} canvas={canvas:3d}px  前景 {fw:3d}px = {fr*100:5.1f}%"
              f"   传统 {lw:3d}px = {lr*100:5.1f}%")
    print(f"目标 {MARK_W_RATIO*100:.1f}% → 实测 自适应 {rows[-1][3]*100:.1f}%"
          f" / 传统 {rows[-1][5]*100:.1f}%（xxxhdpi）")

    if report_only:
        return

    ico = os.path.join(root, "windows", "runner", "resources", "app_icon.ico")
    os.makedirs(os.path.dirname(ico), exist_ok=True)
    legacy_icon(plate, mark, 256).save(
        ico, format="ICO",
        sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])

    write_preview(root, plate, mark)
    print("windows app_icon.ico / tool/icon_preview.png")


def write_preview(root: str, plate: Image.Image, mark: Image.Image) -> None:
    S = 220
    # 5 档传统图标 + 2 档自适应（方形 / 圆形）＝ 7 格；以前写死 8 格，右侧多出一条空白
    sheet = Image.new("RGB", (7 * (S + 12) + 12, S + 24), (245, 245, 248))
    x = 12
    for px in (48, 72, 96, 144, 192):
        ic = legacy_icon(plate, mark, px)
        sheet.paste(ic, (x + (S - px) // 2, 8), ic)
        x += S + 12
    canvas = int(CANVAS_DP * 8)
    comp = Image.new("RGBA", (canvas, canvas), (0, 0, 0, 0))
    comp.alpha_composite(plate.resize((canvas, canvas), Image.LANCZOS).convert("RGBA"))
    comp.alpha_composite(centred(canvas, fit_to(mark, MARK_W_RATIO * VISIBLE_DP * 8)))
    side = int(canvas * VISIBLE_DP / CANVAS_DP)
    off = (canvas - side) // 2
    view = comp.crop((off, off, off + side, off + side)).resize((S, S), Image.LANCZOS)
    for circle in (False, True):
        v = view.copy()
        v.putalpha(squircle_mask(S, circle))
        sheet.paste(v, (x, 8), v)
        x += S + 12
    sheet.save(os.path.join(root, "tool", "icon_preview.png"))


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--report", action="store_true", help="只打印实测比例，不写文件")
    args = ap.parse_args()
    build(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), args.report)
