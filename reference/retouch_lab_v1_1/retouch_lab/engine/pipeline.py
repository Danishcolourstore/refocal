"""Engine entry points.

    job = RetouchJob(photo)              # loads faces once
    job.prepare(scale)                   # builds correction layers (preview or full res)
    out = job.render(settings, scale)    # mixes layers by slider values (fast)

The original pixels are never modified. Output size always equals input size.
"""
from __future__ import annotations

import itertools
import time
from dataclasses import dataclass, field

import cv2
import numpy as np

from . import analysis as A
from .io import Photo
from .layers import build_face_layers
from .masks import build_masks, face_roi
from .settings import LAYERS, Settings


@dataclass
class FaceLayers:
    box: tuple                      # x0, y0, x1, y1 in the image at this scale
    layers: dict                    # name -> float16 delta (HxW or HxWx3)
    skin: np.ndarray                # float16 skin mask (for overlay)
    spots: list                     # detected blemishes (x, y, r) in image coords


@dataclass
class LayerSet:
    scale: float
    size: tuple                     # (w, h)
    base: np.ndarray                # float32 image at this scale
    faces: list = field(default_factory=list)
    keep_moles: bool = True
    seconds: float = 0.0


_job_counter = itertools.count(1)


class RetouchJob:
    def __init__(self, photo: Photo, preview_edge: int = 2048):
        self.photo = photo
        self.uid = next(_job_counter)        # unique per job: AI results are cached under it
        t = time.time()
        self.faces: list[A.Face] = A.find_faces(photo.rgb)
        self.analysis_seconds = time.time() - t
        h, w = photo.rgb.shape[:2]
        self.preview_scale = min(1.0, preview_edge / max(h, w))
        self._sets: dict[float, LayerSet] = {}

    def base(self, scale: float) -> np.ndarray:
        if scale >= 1.0:
            return self.photo.rgb
        h, w = self.photo.rgb.shape[:2]
        return cv2.resize(self.photo.rgb, (max(1, int(round(w * scale))), max(1, int(round(h * scale)))),
                          interpolation=cv2.INTER_AREA)

    def prepare(self, scale: float, keep_moles: bool = True, progress=None) -> LayerSet:
        key = round(scale, 6)
        cached = self._sets.get(key)
        if cached is not None and cached.keep_moles == keep_moles:
            return cached
        t = time.time()
        img = self.base(scale)
        h, w = img.shape[:2]
        sx = w / self.photo.rgb.shape[1]
        ls = LayerSet(scale, (w, h), img, keep_moles=keep_moles)
        scaled = [fc.scaled(sx) for fc in self.faces]
        for n, face in enumerate(self.faces):
            f = scaled[n]
            if f.iod < 10:          # too small to retouch meaningfully at this scale
                continue
            x0, y0, x1, y1 = face_roi(f, w, h)
            if x1 - x0 < 8 or y1 - y0 < 8:
                continue
            roi = img[y0:y1, x0:x1]
            fl = f.shifted(x0, y0)
            others = [g.shifted(x0, y0) for j, g in enumerate(scaled) if j != n]
            masks = build_masks(roi, fl, others)
            layers, spots = build_face_layers(roi, fl, masks, keep_moles=keep_moles, scale=sx,
                                              cache_key=(self.uid, n), full=(self.photo.rgb, x0, y0))
            ls.faces.append(FaceLayers((x0, y0, x1, y1), layers, masks.skin.astype(np.float16),
                                       [(x + x0, y + y0, r) for (x, y, r) in spots]))
            if progress:
                progress(n + 1, len(self.faces))
        ls.seconds = time.time() - t
        self._sets[key] = ls
        return ls

    def render(self, settings: Settings, scale: float, region: tuple | None = None) -> np.ndarray:
        """Mix layers with the slider values. region=(x0,y0,x1,y1) renders only that window."""
        ls = self.prepare(scale, settings.keep_moles)
        g = settings.global_intensity / 100.0
        if region is None:
            out = ls.base.copy()
            ox, oy = 0, 0
        else:
            rx0, ry0, rx1, ry1 = region
            out = ls.base[ry0:ry1, rx0:rx1].copy()
            ox, oy = rx0, ry0
        H, W = out.shape[:2]
        for fl in ls.faces:
            x0, y0, x1, y1 = fl.box
            ix0, iy0 = max(x0, ox), max(y0, oy)
            ix1, iy1 = min(x1, ox + W), min(y1, oy + H)
            if ix0 >= ix1 or iy0 >= iy1:
                continue
            src = (slice(iy0 - y0, iy1 - y0), slice(ix0 - x0, ix1 - x0))
            dst = (slice(iy0 - oy, iy1 - oy), slice(ix0 - ox, ix1 - ox))
            acc = np.zeros((iy1 - iy0, ix1 - ix0, 3), np.float32)
            for name in LAYERS:
                wgt = settings.weight(name) * g
                if wgt == 0 or name not in fl.layers:
                    continue
                d = fl.layers[name][src].astype(np.float32)
                if d.ndim == 2:
                    acc += (wgt * d)[..., None]
                else:
                    acc += wgt * d
            out[dst] += acc
        np.clip(out, 0.0, 1.0, out=out)
        self._apply_manual(out, settings, ls, ox, oy)
        return out

    def _apply_manual(self, out, settings: Settings, ls: "LayerSet", ox: int, oy: int) -> None:
        """Manual heal spots, then protect areas (original pixels restored)."""
        from . import features as F
        sc = ls.base.shape[1] / self.photo.rgb.shape[1]
        H, W = out.shape[:2]
        for (x, y, r) in settings.heals:
            xs, ys, rs = x * sc - ox, y * sc - oy, r * sc
            if -3 * rs < xs < W + 3 * rs and -3 * rs < ys < H + 3 * rs:
                F.heal_disc(out, xs, ys, rs)
        if settings.protects:
            base = ls.base[oy:oy + H, ox:ox + W]
            F.apply_protect(out, base, settings.protects, sc, ox, oy)
        np.clip(out, 0.0, 1.0, out=out)

    def render_full(self, settings: Settings) -> np.ndarray:
        out = self.render(settings, 1.0)
        assert out.shape == self.photo.rgb.shape, "output size must equal input size"
        return out

    def overlay(self, scale: float, keep_moles: bool = True) -> np.ndarray:
        """Skin mask (0..1) at this scale, for the 'show mask' view."""
        ls = self.prepare(scale, keep_moles)
        h, w = ls.base.shape[:2]
        mask = np.zeros((h, w), np.float32)
        for fl in ls.faces:
            x0, y0, x1, y1 = fl.box
            mask[y0:y1, x0:x1] = np.maximum(mask[y0:y1, x0:x1], fl.skin.astype(np.float32))
        return mask

    def spots(self, scale: float, keep_moles: bool = True) -> list:
        ls = self.prepare(scale, keep_moles)
        return [s for fl in ls.faces for s in fl.spots]
