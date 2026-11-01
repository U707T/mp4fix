#!/usr/bin/env python3
"""图标一致性校验：res 里的图标必须和 tool/ 母版 + 41% 口径对得上。

放进 CI 的 test job 里跑。防的是 2026-11-01 那次事故：
v2.7.0 换了 res 里的 PNG 却没同步生成器素材，v2.9.5 首版照着旧插画重跑，
把图标退回两代之前（层叠卡片插画），而且 CI 全绿 —— 因为没人量过。

v2.9.7 起母版由 `tool/make_icon_masters.py` 参数化出图（SVG → PNG），
这里的 IoU 校验因此还兼着「res 没跟着重跑」的报警作用。
"""
import os, sys
import numpy as np
from PIL import Image

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RES = os.path.join(ROOT, "android", "app", "src", "main", "res")
ALPHA_THR = 8
RATIO = 0.41
CANVAS_DP, VISIBLE_DP = 108.0, 72.0
DENS = {"mdpi": 1.0, "hdpi": 1.5, "xhdpi": 2.0, "xxhdpi": 3.0, "xxxhdpi": 4.0}
TOL = 0.015   # ±1.5 个百分点


def bbox_w(rgba):
    a = np.asarray(rgba)[:, :, 3]
    ys, xs = np.where(a > ALPHA_THR)
    if len(xs) == 0:
        raise SystemExit("标记层是空的")
    return xs.max() - xs.min() + 1


def main():
    master_p = os.path.join(ROOT, "tool", "icon_mark_432.png")
    plate_p = os.path.join(ROOT, "tool", "icon_plate_432.png")
    if not os.path.exists(master_p) or not os.path.exists(plate_p):
        raise SystemExit("缺少母版 tool/icon_mark_432.png 或 tool/icon_plate_432.png")

    master = Image.open(master_p).convert("RGBA")
    plate = Image.open(plate_p).convert("RGB")
    if plate.size != (432, 432):
        raise SystemExit(f"底板母版应为 432×432，实际 {plate.size}")

    fails = []
    for name, scale in DENS.items():
        canvas = int(round(CANVAS_DP * scale))
        visible = VISIBLE_DP * scale
        d = os.path.join(RES, f"mipmap-{name}")

        fg_p = os.path.join(d, "ic_launcher_foreground.png")
        bg_p = os.path.join(d, "ic_launcher_background.png")
        for p in (fg_p, bg_p):
            if not os.path.exists(p):
                fails.append(f"{name}: 缺 {os.path.basename(p)}")
                continue
        if not os.path.exists(fg_p):
            continue

        fg = Image.open(fg_p).convert("RGBA")
        if fg.size != (canvas, canvas):
            fails.append(f"{name}: 前景 {fg.size} != {canvas}×{canvas}")
            continue

        # 1) 比例
        w = bbox_w(fg)
        r = w / visible
        if abs(r - RATIO) > TOL:
            fails.append(f"{name}: 标记 {w}px / 可见区 {visible:.0f}px = {r*100:.1f}%"
                         f"，应 ≈ {RATIO*100:.0f}%")

        # 2) 形状必须来自母版（不是旧插画）：把母版缩到同样 bbox 宽，比 alpha 遮罩 IoU。
        #    正确的约 0.92~1.00；v2.9.5 首版那张旧插画是 0.23，一眼可分。
        a = np.asarray(fg)[:, :, 3]
        ys, xs = np.where(a > ALPHA_THR)
        cur = fg.crop((xs.min(), ys.min(), xs.max() + 1, ys.max() + 1))
        mw, mh = master.size
        k = w / mw
        ref = master.resize((max(1, round(mw * k)), max(1, round(mh * k))), Image.LANCZOS)
        if ref.size != cur.size:
            ref = ref.resize(cur.size, Image.LANCZOS)
        A = np.asarray(ref)[:, :, 3] > 128
        B = np.asarray(cur)[:, :, 3] > 128
        iou = (A & B).sum() / max(1, (A | B).sum())
        if iou < 0.85:
            fails.append(f"{name}: 标记形状与母版不符（IoU={iou:.2f}）"
                         f"—— 素材可能又是过期的")

        # 3) 背景必须是母版底板，不是别的插画
        bg = Image.open(bg_p).convert("RGB").resize((432, 432), Image.LANCZOS)
        db = np.abs(np.asarray(bg, dtype=int) - np.asarray(plate, dtype=int))
        if db.mean() > 6:
            fails.append(f"{name}: 背景与母版底板不符（mean={db.mean():.1f}）")

        print(f"  {name:<8} {canvas:3d}px  标记 {w:3d}px = {r*100:5.1f}%  "
              f"形状IoU {iou:.2f}  底板差 {db.mean():4.1f}")

    if fails:
        print("\n❌ 图标校验失败：")
        for f in fails:
            print("   -", f)
        raise SystemExit(1)
    print("\n✅ 图标与母版一致，比例 41%")


if __name__ == "__main__":
    main()
