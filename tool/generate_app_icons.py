#!/usr/bin/env python3
"""生成 mp4fix 的全套应用图标（Android 自适应 + 传统 + Windows .ico）。

素材：`tool/icon_source.png` —— 一张 1060×1060 的方形图（浅蓝渐变底 + 层叠的视频卡片/播放键）。
       拆成两层用：
         * 底板 = 渐变背景（镜像延拓成满幅）
         * 标记 = 视频卡片那组图形（带 alpha 的图形层）

缩放口径（2026-11-01 与 MetaRikka 统一的 41%）
--------------------------------------------
**标记 bbox 宽度 ÷ 可见区(72dp) = 41%；传统图标 ÷ 图标边长 也是 41%。**
不是「50–55%」那套官方建议 —— 真机桌面上那个区间明显偏挤。

⚠️ 注意这个比例是**量出来的**，不是参数：图形层自己带着留白与投影，
   把 PNG 整体缩 0.41 并不等于 bbox 占 0.41。改完跑 `--report` 看实测值。
   `MARK_W_RATIO` 是唯一需要调的数；`_fit_to` 会按真实 alpha bbox 反解缩放。

产物：
  android/app/src/main/res/mipmap-*/ic_launcher.png            传统图标（圆角）
  android/app/src/main/res/mipmap-*/ic_launcher_background.png 自适应背景（满幅渐变）
  android/app/src/main/res/mipmap-*/ic_launcher_foreground.png 自适应前景（透明底 + 居中标记）
  android/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml   自适应图标描述
  windows/runner/resources/app_icon.ico                        Windows 多尺寸图标
  tool/icon_preview.png                                        预览（人工确认用）

用法：
    python3 tool/generate_app_icons.py
    python3 tool/generate_app_icons.py --report    # 只打印实测比例，不写文件
"""
from __future__ import annotations

import argparse
import io
import os
import sys

import cv2
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

# ── 口径 ────────────────────────────────────────────────────────────────────
MARK_W_RATIO = float(os.environ.get("MARK_W_RATIO", "0.41"))
CANVAS_DP = 108.0            # 自适应画布
VISIBLE_DP = 72.0            # 启动器可见区（外圈 18dp 被裁掉）
LEGACY_DP = 48.0             # 传统图标边长
ALPHA_THR = 8                # 量 bbox 时的 alpha 阈值（LANCZOS 会留极淡振铃）

DENS = {"mdpi": 1.0, "hdpi": 1.5, "xhdpi": 2.0, "xxhdpi": 3.0, "xxxhdpi": 4.0}


# ── 素材 → 底板 / 标记 两层 ─────────────────────────────────────────────────
def load_layers(root: str):
    """把 icon_source.png 拆成 (底板 RGB, 标记 RGBA)。

    底板用 Coons 曲面（四条边拟合）重建渐变；差值大的像素即标记。
    这样得到的标记边缘和原图一致，且底板不会带着标记的残影。
    """
    path = os.path.join(root, "tool", "icon_source.png")
    if not os.path.exists(path):
        raise SystemExit(f"缺少素材：{path}")
    src = np.asarray(Image.open(path).convert("RGB")).astype(np.float32)
    plate = coons_plate(src, band=max(4, src.shape[1] // 120))
    diff = np.abs(src - plate).max(2)

    # 遮罩：先用阈值找出主体，**填掉内部空洞**（卡片内部渐变接近底色，
    # 只看差值会把中间挖空成一只空框），再把外缘羽化 1.5px。
    hard = (diff > 12).astype(np.uint8)
    hard = cv2.morphologyEx(hard, cv2.MORPH_CLOSE, np.ones((7, 7), np.uint8))
    hard = fill_holes(hard)
    hard = cv2.morphologyEx(hard, cv2.MORPH_OPEN, np.ones((3, 3), np.uint8))
    solid = Image.fromarray((hard * 255).astype(np.uint8), "L")
    feather = solid.filter(ImageFilter.GaussianBlur(1.5))
    alpha = Image.composite(Image.new("L", solid.size, 255), feather,
                            solid.point(lambda v: 255 if v > 0 else 0))
    alpha = Image.fromarray(
        np.minimum(np.asarray(alpha), np.asarray(
            Image.fromarray((np.clip((diff - 4.0) / 18.0, 0, 1) * 255).astype(np.uint8), "L"))))

    motif = Image.fromarray(np.clip(src, 0, 255).astype(np.uint8), "RGB").convert("RGBA")
    motif.putalpha(alpha)
    motif = trim_matte(motif)
    return Image.fromarray(np.clip(plate, 0, 255).astype(np.uint8), "RGB"), motif


def fill_holes(mask: np.ndarray) -> np.ndarray:
    """填掉被 mask 完全包住的洞（从四角外部泛洪）。"""
    m = (mask * 255).astype(np.uint8)
    ff = np.zeros((m.shape[0] + 2, m.shape[1] + 2), np.uint8)
    cv2.floodFill(m, ff, (0, 0), 255)
    return np.clip(mask * 255 + (255 - m), 0, 255) // 255


def coons_plate(img: np.ndarray, band: int) -> np.ndarray:
    """用四条边的均值做 Coons 曲面，重建平滑渐变底板（不依赖任何外部模型）。"""
    h, w = img.shape[:2]
    top, bot = img[:band].mean(0), img[-band:].mean(0)            # (W,3)
    left, right = img[:, :band].mean(1), img[:, -band:].mean(1)   # (H,3)
    u = (np.arange(w) + 0.5) / w
    v = (np.arange(h) + 0.5) / h
    U, V = np.meshgrid(u, v)
    tl, tr, bl, br = top[0], top[-1], bot[0], bot[-1]
    return ((1 - V)[..., None] * top[None] + V[..., None] * bot[None]
            + (1 - U)[..., None] * left[:, None] + U[..., None] * right[:, None]
            - ((1 - U) * (1 - V))[..., None] * tl - (U * (1 - V))[..., None] * tr
            - ((1 - U) * V)[..., None] * bl - (U * V)[..., None] * br)


def trim_matte(rgba: Image.Image) -> Image.Image:
    """裁到 alpha bbox，避免图形层自带的留白影响后续按比例缩放。"""
    bbox = rgba.getchannel("A").point(lambda v: 255 if v > 1 else 0).getbbox()
    return rgba.crop(bbox) if bbox else rgba


# ── 缩放与合成 ──────────────────────────────────────────────────────────────
def mark_width(rgba: Image.Image) -> int:
    box = rgba.getchannel("A").point(lambda v: 255 if v > ALPHA_THR else 0).getbbox()
    if not box:
        raise SystemExit("标记层是空的，检查 icon_source.png 的对比度")
    return box[2] - box[0]


def fit_to(rgba: Image.Image, target_w: float) -> Image.Image:
    """把标记缩放到「实测 bbox 宽度 == target_w」，并裁到 bbox。"""
    w, h = rgba.size
    k = target_w / mark_width(rgba)
    out = rgba.resize((max(1, round(w * k)), max(1, round(h * k))), Image.LANCZOS)
    return trim_matte(out)


def centred(canvas_px: int, rgba: Image.Image) -> Image.Image:
    layer = Image.new("RGBA", (canvas_px, canvas_px), (0, 0, 0, 0))
    layer.alpha_composite(rgba, ((canvas_px - rgba.width) // 2,
                                 (canvas_px - rgba.height) // 2))
    return layer


def plate_square(plate: Image.Image, size: int, radius_ratio: float | None = None) -> Image.Image:
    """底板铺满 size×size；可选套圆角/圆形遮罩（传统图标用）。"""
    im = plate.resize((size, size), Image.LANCZOS).convert("RGBA")
    if radius_ratio is not None:
        mask = Image.new("L", (size * 4, size * 4), 0)
        d = ImageDraw.Draw(mask)
        if radius_ratio >= 0.5:
            d.ellipse((0, 0, size * 4 - 1, size * 4 - 1), fill=255)
        else:
            d.rounded_rectangle((0, 0, size * 4 - 1, size * 4 - 1),
                                radius=int(size * 4 * radius_ratio), fill=255)
        im.putalpha(mask.resize((size, size), Image.LANCZOS))
    return im


def legacy_icon(plate: Image.Image, motif: Image.Image, size: int, circle: bool = False) -> Image.Image:
    """传统图标：底板 + 居中标记（41% 图标边长），最后套形状遮罩。"""
    base = plate_square(plate, size * 4, radius_ratio=None)
    mark = fit_to(motif, MARK_W_RATIO * size * 4)
    base.alpha_composite(mark, ((base.width - mark.width) // 2,
                                (base.height - mark.height) // 2))
    return plate_square(base.convert("RGB"), size, radius_ratio=0.5 if circle else 0.223)


def adaptive_background(plate: Image.Image, size: int) -> Image.Image:
    """满幅渐变底板；底板本身是平滑渐变，直接放大即可（不烘焙任何图形）。"""
    return plate.resize((size, size), Image.LANCZOS).convert("RGB")


# ── 输出 ────────────────────────────────────────────────────────────────────
def build(root: str, report_only: bool) -> None:
    res = os.path.join(root, "android", "app", "src", "main", "res")
    plate, motif = load_layers(root)
    print(f"底板 {plate.size[0]}×{plate.size[1]}  标记 {motif.size[0]}×{motif.size[1]}")

    rows = []
    for name, scale in DENS.items():
        canvas = int(round(CANVAS_DP * scale))
        leg = int(round(LEGACY_DP * scale))
        visible = VISIBLE_DP * scale

        fg = centred(canvas, fit_to(motif, MARK_W_RATIO * visible))
        bg = adaptive_background(plate, canvas)
        ic = legacy_icon(plate, motif, leg, circle=False)

        # 实测：自适应用 alpha bbox，传统图标用「与底板色的差异」找标记
        fg_w = mark_width(fg)
        base_leg = plate_square(plate, leg * 4, radius_ratio=None).convert("RGB")
        d = np.abs(np.asarray(ic.convert("RGB")).astype(int)
                   - np.asarray(plate_square(plate, leg, radius_ratio=None).convert("RGB")).astype(int)).max(2)
        ys, xs = np.nonzero(d > 6)
        leg_w = int(xs.max() - xs.min() + 1)

        rows.append((name, canvas, fg_w, fg_w / visible, leg_w, leg_w / leg))

        if not report_only:
            d_out = os.path.join(res, f"mipmap-{name}")
            os.makedirs(d_out, exist_ok=True)
            fg.save(os.path.join(d_out, "ic_launcher_foreground.png"))
            bg.save(os.path.join(d_out, "ic_launcher_background.png"))
            ic.save(os.path.join(d_out, "ic_launcher.png"))  # 清单只声明了 icon，不出 roundIcon

    print("\n标记 bbox 宽度 ÷ 可见区(72dp) 与 ÷ 传统图标边长：")
    for name, canvas, fw, fr, lw, lr in rows:
        print(f"  {name:<8} canvas={canvas:3d}px  前景 {fw:3d}px = {fr*100:5.1f}%"
              f"   传统 {lw:3d}px = {lr*100:5.1f}%")
    print(f"目标 {MARK_W_RATIO*100:.1f}% → 实测 自适应 {rows[-1][3]*100:.1f}%"
          f" / 传统 {rows[-1][5]*100:.1f}%（xxxhdpi）")

    if report_only:
        return

    # Windows .ico（用传统图标，圆角方）
    ico = os.path.join(root, "windows", "runner", "resources", "app_icon.ico")
    os.makedirs(os.path.dirname(ico), exist_ok=True)
    legacy_icon(plate, motif, 256, circle=False).save(
        ico, format="ICO",
        sizes=[(16, 16), (24, 24), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])

    write_preview(root, plate, motif)
    print("windows app_icon.ico / tool/icon_preview.png")


def write_preview(root: str, plate: Image.Image, motif: Image.Image) -> None:
    """预览：传统图标尺寸阶梯 + 自适应可见区模拟（圆角方 / 圆形）。"""
    S = 220
    sheet = Image.new("RGB", (8 * (S + 12) + 12, S + 24), (245, 245, 248))
    x = 12
    for px in (48, 72, 96, 144, 192):
        ic = legacy_icon(plate, motif, px, circle=False)
        sheet.paste(ic, (x + (S - px) // 2, 8), ic)
        x += S + 12
    # 自适应：108dp 合成后裁可见区，套圆形
    canvas = int(CANVAS_DP * 8)
    comp = Image.new("RGBA", (canvas, canvas), (0, 0, 0, 0))
    comp.alpha_composite(adaptive_background(plate, canvas).convert("RGBA"))
    comp.alpha_composite(centred(canvas, fit_to(motif, MARK_W_RATIO * VISIBLE_DP * 8)))
    side = int(canvas * VISIBLE_DP / CANVAS_DP)
    off = (canvas - side) // 2
    view = comp.crop((off, off, off + side, off + side)).resize((S, S), Image.LANCZOS)
    for circle in (False, True):
        v = view.copy()
        mask = Image.new("L", (S * 4, S * 4), 0)
        d = ImageDraw.Draw(mask)
        if circle:
            d.ellipse((0, 0, S * 4 - 1, S * 4 - 1), fill=255)
        else:
            d.rounded_rectangle((0, 0, S * 4 - 1, S * 4 - 1), radius=int(S * 4 * 0.223), fill=255)
        v.putalpha(mask.resize((S, S), Image.LANCZOS))
        sheet.paste(v, (x, 8), v)
        x += S + 12
    sheet.save(os.path.join(root, "tool", "icon_preview.png"))


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--report", action="store_true", help="只打印实测比例，不写文件")
    args = ap.parse_args()
    build(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), args.report)
