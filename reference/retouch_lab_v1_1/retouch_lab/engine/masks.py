"""Skin and protection masks for one face.

Skin = face region (from landmarks) x the person's own skin colour (sampled on
cheeks, forehead, chin) - protected areas.

Protected (never retouched): eyes + lash line/kajal, brows, lips, nostrils,
strongly coloured spots (bindi, sindoor, stick-on stones, lipstick spill),
bright yellow speculars (gold jewellery, nath), hair (by colour).
Masks are built at a working scale (~160 px between the pupils), then snapped
to real edges at full resolution with a guided filter.
"""
from __future__ import annotations

from dataclasses import dataclass

import cv2
import numpy as np

from . import analysis as A
from .filters import dilate, feather, guided_filter, luminance, rgb_to_lab


@dataclass
class FaceMasks:
    skin: np.ndarray        # HxW float32 0..1, the area that may be retouched
    protect: np.ndarray     # HxW float32 0..1, never touched
    skin_lab_median: tuple  # (L, a, b) of this person's skin
    skin_raw: np.ndarray = None    # skin before eye/lip/jewellery protection (for under-eye work)
    face_area: np.ndarray = None   # 0..1 inside the face oval
    neck_area: np.ndarray = None   # 0..1 neck region below the jaw


def face_roi(face: A.Face, w: int, h: int) -> tuple[int, int, int, int]:
    """Region around a face incl. forehead and neck."""
    iod = face.iod
    pts = face.pts(A.FACE_OVAL)
    x0 = pts[:, 0].min() - 0.45 * iod
    x1 = pts[:, 0].max() + 0.45 * iod
    y0 = pts[:, 1].min() - 0.55 * iod
    y1 = pts[:, 1].max() + 1.40 * iod
    return (int(max(0, x0)), int(max(0, y0)), int(min(w, x1)), int(min(h, y1)))


def _poly(mask: np.ndarray, pts: np.ndarray, val: float = 1.0):
    cv2.fillPoly(mask, [np.round(pts).astype(np.int32)], val)


def _expand(pts: np.ndarray, k: float) -> np.ndarray:
    c = pts.mean(axis=0)
    return c + (pts - c) * k


def build_masks(roi: np.ndarray, face: A.Face, others: list | None = None) -> FaceMasks:
    """roi: full-resolution crop (float32 RGB); face: landmarks in roi coordinates.
    others: other faces (roi coordinates) whose area must never be taken as this face's skin."""
    H, W = roi.shape[:2]
    iod_full = face.iod
    s = min(1.0, 160.0 / iod_full)
    ws, hs = max(8, int(round(W * s))), max(8, int(round(H * s)))
    small = cv2.resize(roi, (ws, hs), interpolation=cv2.INTER_AREA) if s < 1 else roi
    f = face.scaled(s)
    iod = f.iod
    lab = rgb_to_lab(small)
    L, a, b = lab[..., 0], lab[..., 1], lab[..., 2]

    # 1. Face region prior: oval, forehead raised toward the hairline
    oval = f.pts(A.FACE_OVAL).copy()
    for i, idx in enumerate(A.FACE_OVAL):
        if idx in A.FOREHEAD_TOP:
            oval[i, 1] -= 0.18 * iod
    oval = _expand(oval, 1.03)
    face_prior = np.zeros((hs, ws), np.float32)
    _poly(face_prior, oval)
    jaw = f.pts(A.JAW)
    eyes_mid = (f.landmarks[A.RIGHT_IRIS] + f.landmarks[A.LEFT_IRIS]) / 2
    down = f.landmarks[152] - eyes_mid
    down = down / max(1e-6, float(np.linalg.norm(down)))
    neck = np.concatenate([jaw, (jaw + down * 1.0 * iod)[::-1]])
    neck_prior = np.zeros((hs, ws), np.float32)
    _poly(neck_prior, neck)
    prior = np.maximum(face_prior, 0.85 * neck_prior * (1 - face_prior))
    for o in (others or []):
        oo = o.scaled(s)
        excl = np.zeros((hs, ws), np.float32)
        _poly(excl, _expand(oo.pts(A.FACE_OVAL), 1.12))
        prior *= (1.0 - excl)
    prior = feather(prior, 0.04 * iod)

    # 2. This person's skin colour
    sample = np.zeros((hs, ws), np.uint8)
    for p in f.pts(A.SKIN_SAMPLES):
        cv2.circle(sample, (int(p[0]), int(p[1])), max(1, int(0.07 * iod)), 1, -1)
    eyes_lips = np.zeros((hs, ws), np.float32)
    for loop in (A.RIGHT_EYE, A.LEFT_EYE, A.LIPS_OUTER):
        _poly(eyes_lips, f.pts(loop))
    sel = (sample > 0) & (eyes_lips == 0)
    if sel.sum() < 20:
        sel = face_prior > 0
    # Beard, stubble, hair or deep shadow can sit on the sample points (profiles, bearded men).
    # Skin is the brighter part of the face: drop sample pixels far below the face's typical brightness.
    face_px = (face_prior > 0.5) & (eyes_lips == 0)
    if face_px.sum() > 50:
        ref = float(np.percentile(L[face_px], 70))
        keep = sel & (L > ref - 22)
        if keep.sum() >= 20:
            sel = keep
        else:
            sel = face_px & (L > ref - 22) & (L < ref + 15)
    mL, ma, mb = (float(np.median(c[sel])) for c in (L, a, b))
    chroma = np.sqrt(a * a + b * b)
    cmed = float(np.median(chroma[sel]))
    # Hue, not absolute colour: highlights and shadows keep the skin's hue but change its chroma.
    hue = np.arctan2(b, a)
    hsel = hue[sel]
    mh = float(np.arctan2(np.median(np.sin(hsel)), np.median(np.cos(hsel))))
    dh = np.abs(np.angle(np.exp(1j * (hue - mh))))
    sh = max(np.radians(7), 1.4826 * float(np.median(np.abs(np.angle(np.exp(1j * (hsel - mh)))))) * 1.8)
    colour = np.exp(-0.5 * (dh / sh) ** 2)
    # Lightness: allow deep shadows and highlights, reject hair/dark fabric
    colour *= np.clip((L - (mL - 38)) / 10, 0, 1)
    # Chroma floor rejects beige turbans, white cloth, grey hair at the face edges. Inside the
    # face core a bright pixel may lose colour (that is a skin highlight / shine, not cloth).
    core0 = cv2.erode(face_prior, cv2.getStructuringElement(cv2.MORPH_ELLIPSE,
                      (2 * max(1, int(0.15 * iod)) + 1,) * 2)) > 0.5
    bright = np.clip((L - mL) / 18.0, 0, 1)
    floor = np.where(core0, 0.55 * cmed * (1 - 0.95 * bright), 0.55 * cmed)
    colour *= np.clip((chroma - floor) / max(0.2 * cmed, 1.0), 0, 1)
    # Low-chroma pixels have unreliable hue: inside the core trust brightness instead
    weak_hue = np.clip(1 - chroma / max(0.4 * cmed, 1.0), 0, 1) * core0 * bright
    colour = np.maximum(colour, weak_hue)
    mono = cmed < 3.0
    if mono:
        # Black-and-white photo: there is no hue to go on. Use the face shape plus a brightness
        # window around the skin; jewellery and hair are still caught by the texture rules below.
        colour = np.clip((L - (mL - 30)) / 10, 0, 1) * np.clip(((mL + 30) - L) / 10, 0, 1)
    colour = cv2.GaussianBlur(colour, (0, 0), max(0.6, 0.01 * iod))

    skin = prior * colour

    # 3. Protection
    prot = np.zeros((hs, ws), np.float32)
    for loop in (A.RIGHT_EYE, A.LEFT_EYE):
        _poly(prot, _expand(f.pts(loop), 1.15))
    prot = dilate(prot, 0.06 * iod)
    brows = np.zeros((hs, ws), np.float32)
    for loop in (A.RIGHT_BROW, A.LEFT_BROW):
        hull = cv2.convexHull(np.round(f.pts(loop)).astype(np.int32))
        cv2.fillConvexPoly(brows, hull, 1.0)
    prot = np.maximum(prot, dilate(brows, 0.045 * iod))
    lips = np.zeros((hs, ws), np.float32)
    _poly(lips, f.pts(A.LIPS_OUTER))
    prot = np.maximum(prot, dilate(lips, 0.025 * iod))
    nb = cv2.convexHull(np.round(f.pts(A.NOSE_BASE)).astype(np.int32))
    nose = np.zeros((hs, ws), np.float32)
    cv2.fillConvexPoly(nose, nb, 1.0)
    prot = np.maximum(prot, dilate(nose, 0.02 * iod))
    for p in f.pts(A.NOSTRILS):
        cv2.circle(prot, (int(p[0]), int(p[1])), max(1, int(0.035 * iod)), 1.0, -1)
    vivid = ((chroma > cmed + 18) & (prior > 0)).astype(np.float32)          # bindi, sindoor, stones
    gold = ((L > mL + 22) & (b > mb + 12) & (prior > 0)).astype(np.float32)   # gold jewellery
    # busy fine detail: jewellery, embroidery, sequins. Skin is smooth at this scale.
    lw = L / 100.0
    hp = np.abs(lw - cv2.GaussianBlur(lw, (0, 0), max(0.8, 0.02 * iod)))
    energy = cv2.GaussianBlur(hp, (0, 0), max(1.0, 0.03 * iod))
    e_ref = float(np.median(energy[sel])) + 1e-4
    core = cv2.erode(face_prior, cv2.getStructuringElement(cv2.MORPH_ELLIPSE,
                     (2 * max(1, int(0.15 * iod)) + 1,) * 2)) > 0.5
    outside = (prior > 0) & ~core
    inside = (prior > 0) & core
    busy = (outside & (energy > 3.5 * e_ref)) | (inside & (energy > 6.0 * e_ref))
    # pearls, kundan, white stones: bright and colourless AND detailed (smooth skin highlights are not)
    bright = (L > mL + 12) & ((chroma < 0.6 * cmed) | mono)
    # inside the face a smooth bright spot is skin shine, not a stone: needs strong fine detail
    pearl = bright & (outside | (energy > 4.5 * e_ref)) & (prior > 0)
    busy = busy.astype(np.float32)
    pearl = pearl.astype(np.float32)
    jewel = np.maximum.reduce([vivid, gold, pearl, busy])
    prot = np.maximum(prot, dilate(jewel, 0.03 * iod))
    prot_soft = feather(prot, 0.012 * iod)

    skin_raw = skin.copy()
    skin = skin * (1.0 - prot_soft)

    # 4. Full resolution: snap to edges
    if s < 1:
        skin_full = cv2.resize(skin, (W, H), interpolation=cv2.INTER_LINEAR)
        prot_full = cv2.resize(prot_soft, (W, H), interpolation=cv2.INTER_LINEAR)
    else:
        skin_full, prot_full = skin, prot_soft
    guide = luminance(roi)
    skin_full = guided_filter(guide, skin_full.astype(np.float32), radius=max(2.0, 0.02 * iod_full), eps=2e-3)
    skin_full = np.clip(skin_full, 0, 1) * (1.0 - prot_full)
    skin_full[skin_full < 0.02] = 0
    def up(x):
        return cv2.resize(x.astype(np.float32), (W, H), interpolation=cv2.INTER_LINEAR) if s < 1 else x.astype(np.float32)
    face_area = up(feather(face_prior, 0.05 * iod))
    neck_area = up(feather(neck_prior * (1 - face_prior), 0.05 * iod))
    return FaceMasks(skin_full.astype(np.float32), prot_full.astype(np.float32), (mL, ma, mb),
                     np.clip(up(skin_raw), 0, 1), face_area, neck_area)
