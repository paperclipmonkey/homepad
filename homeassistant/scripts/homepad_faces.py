"""Tiny face finder for the photo frame: OpenCV's Haar cascade, evaluated with numpy (no OpenCV needed).

faces(img) -> list of (x, y, w, h) boxes in the image's pixels. Good enough to keep heads inside a crop;
it only looks for roughly frontal faces, which covers most selfies and group photos.
The cascade (haarcascade_frontalface_default.xml) comes from OpenCV (Intel License Agreement).
"""
import os
import xml.etree.ElementTree as ET

import numpy as np
from PIL import Image, ImageOps

_CASCADE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "haarcascade_frontalface_default.xml")
_c = None


def _load():
    global _c
    if _c:
        return _c
    root = ET.parse(_CASCADE).getroot()[0]
    win = (int(root.find("width").text), int(root.find("height").text))
    feats = []
    for f in root.find("features"):
        rects = []
        for r in f.find("rects"):
            v = r.text.split()
            rects.append((int(v[0]), int(v[1]), int(v[2]), int(v[3]), float(v[4])))
        feats.append(rects)
    stages = []
    for s in root.find("stages"):
        thr = float(s.find("stageThreshold").text)
        weak = []
        for wc in s.find("weakClassifiers"):
            n = wc.find("internalNodes").text.split()
            leaf = wc.find("leafValues").text.split()
            weak.append((int(n[2]), float(n[3]), float(leaf[0]), float(leaf[1])))
        stages.append((thr, weak))
    _c = (win, feats, stages)
    return _c


def _detect(gray, step):
    (ww, wh), feats, stages = _load()
    g = gray.astype(np.float64)
    ii = np.zeros((g.shape[0] + 1, g.shape[1] + 1))
    ii[1:, 1:] = g.cumsum(0).cumsum(1)
    sq = np.zeros_like(ii)
    sq[1:, 1:] = (g * g).cumsum(0).cumsum(1)
    ys, xs = np.mgrid[0:g.shape[0] - wh + 1:step, 0:g.shape[1] - ww + 1:step]
    ys, xs = ys.ravel(), xs.ravel()

    def rsum(t, x, y, w, h):
        return t[ys + y + h, xs + x + w] - t[ys + y, xs + x + w] - t[ys + y + h, xs + x] + t[ys + y, xs + x]

    area = (ww - 2) * (wh - 2)  # OpenCV normalises over the window inset by one pixel
    s, q = rsum(ii, 1, 1, ww - 2, wh - 2), rsum(sq, 1, 1, ww - 2, wh - 2)
    nf = area * q - s * s
    nf = np.where(nf > 0, np.sqrt(np.maximum(nf, 0)), 1.0)
    for thr, weak in stages:
        if not len(ys):
            break
        tot = np.zeros(len(ys))
        for fi, t, lv0, lv1 in weak:
            val = sum(wt * rsum(ii, x, y, w, h) for x, y, w, h, wt in feats[fi])
            tot += np.where(val < t * nf, lv0, lv1)
        keep = tot >= thr - 1e-5
        ys, xs, nf = ys[keep], xs[keep], nf[keep]
    return [(int(x), int(y)) for x, y in zip(xs, ys)]


def faces(img, size=480, min_frac=0.07, neighbours=4):
    """Find faces at least min_frac of the image's shorter side wide."""
    (ww, wh), _, _ = _load()
    gray = ImageOps.grayscale(img)
    k = size / max(gray.size)
    gray = gray.resize((max(1, round(gray.width * k)), max(1, round(gray.height * k))), Image.BILINEAR)
    smallest = max(ww, min(gray.size) * min_frac)
    hits = []
    scale = smallest / ww
    while ww * scale < min(gray.size):
        g = np.asarray(gray.resize((round(gray.width / scale), round(gray.height / scale)), Image.BILINEAR))
        for x, y in _detect(g, 1 if scale < 2 else 2):
            hits.append((x * scale, y * scale, ww * scale, wh * scale))
        scale *= 1.15
    # group overlapping hits; keep groups with enough of them (like OpenCV's minNeighbors)
    groups = []
    for h in hits:
        for gr in groups:
            a = gr[0]
            if abs(a[0] - h[0]) < 0.3 * a[2] and abs(a[1] - h[1]) < 0.3 * a[3] and 0.7 < h[2] / a[2] < 1.4:
                gr.append(h)
                break
        else:
            groups.append([h])
    out = []
    for gr in groups:
        if len(gr) >= neighbours:
            m = np.mean(np.array(gr), axis=0) / k
            out.append(tuple(float(v) for v in m))
    # drop boxes inside bigger ones
    out.sort(key=lambda b: -b[2])
    res = []
    for b in out:
        if not any(b[0] >= r[0] - 0.1 * r[2] and b[0] + b[2] <= r[0] + 1.1 * r[2] and b[1] >= r[1] - 0.1 * r[3]
                   and b[1] + b[3] <= r[1] + 1.1 * r[3] for r in res):
            res.append(b)
    # specks much smaller than the biggest face are almost always patterns in clothes or scenery
    return [b for b in res if b[2] >= 0.4 * res[0][2]] if res else res
