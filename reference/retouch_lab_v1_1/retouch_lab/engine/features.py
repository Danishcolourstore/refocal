"""Finishing features: dark circles, teeth, eyes, face-to-neck colour match, and the manual
heal / protect brushes. Each returns a full-strength correction ("delta") or edits in place.
Sizes are in IOD units (distance between pupils), like the rest of the engine."""
from __future__ import annotations

import cv2
import numpy as np

from . import analysis as A
from .filters import dilate, erode, feather, gauss, lab_to_rgb, rgb_to_lab

INNER_LIPS = [78, 191, 80, 81, 82, 13, 312, 311, 310, 415, 308, 324, 318, 402, 317, 14, 87, 178, 88, 95]
RIGHT_IRIS_RING = [469, 470, 471, 472]
LEFT_IRIS_RING = [474, 475, 476, 477]


def _px(iod, k, lo=0.6):
    return max(lo, k * iod)


def _poly_mask(shape, pts, expand=1.0):
    m = np.zeros(shape, np.float32)
    c = pts.mean(axis=0)
    p = c + (pts - c) * expand
    cv2.fillPoly(m, [np.round(p).astype(np.int32)], 1.0)
    return m


def _lab_delta(lab, dL=None, da=None, db=None):
    new = lab.copy()
    if dL is not None:
        new[..., 0] += dL
    if da is not None:
        new[..., 1] += da
    if db is not None:
        new[..., 2] += db
    return (lab_to_rgb(new) - lab_to_rgb(lab)).astype(np.float32)


# --------------------------------------------------------------------------- dark circles
def _crescents(face, shape, depth, offset):
    mask = np.zeros(shape, np.float32)
    for lid in (A.RIGHT_LOWER_LID, A.LEFT_LOWER_LID):
        top = face.pts(lid) + np.array([0, offset], np.float32)
        n = len(top)
        prof = np.sin(np.linspace(0, np.pi, n)) ** 0.6
        bot = top + np.stack([np.zeros(n), depth * (0.3 + 0.7 * prof)], axis=1).astype(np.float32)
        cv2.fillPoly(mask, [np.round(np.concatenate([top, bot[::-1]])).astype(np.int32)], 1.0)
    return mask


def under_eye_layer(rgb, Y, lab, skin_raw, face: A.Face) -> np.ndarray:
    """Dark circles, eye by eye: the dark crescent under each eye is lifted toward the cheek just
    below THAT eye (so side light is respected), as a brightness ratio (natural on every skin tone),
    with its colour (purple, blue, brown) pulled toward the cheek. Only the low-frequency tone
    changes: fine lines, pores and smile creases stay. Kajal and lashes are protected by darkness
    and shape, so the band right under the lashes (where circles are darkest) is still treated.
    15% of the natural shadow is kept, so the eye socket keeps its depth."""
    iod = face.iod
    shape = Y.shape
    out = np.zeros_like(rgb)
    lf = gauss(Y, _px(iod, 0.03))
    lfL = gauss(lab[..., 0], _px(iod, 0.03))
    ab = gauss(lab[..., 1:3], _px(iod, 0.035))
    total = np.zeros(shape, np.float32)
    dL = np.zeros(shape, np.float32)
    dab = np.zeros(shape + (2,), np.float32)
    for eye, lid in ((A.RIGHT_EYE, A.RIGHT_LOWER_LID), (A.LEFT_EYE, A.LEFT_LOWER_LID)):
        eye_m = _poly_mask(shape, face.pts(eye))
        lid_pts = face.pts(lid)
        depth = 0.40 * iod
        top = lid_pts + np.array([0, 0.012 * iod], np.float32)
        n = len(top)
        prof = np.sin(np.linspace(0, np.pi, n)) ** 0.6
        bot = top + np.stack([np.zeros(n), depth * (0.3 + 0.7 * prof)], axis=1).astype(np.float32)
        zone = np.zeros(shape, np.float32)
        cv2.fillPoly(zone, [np.round(np.concatenate([top, bot[::-1]])).astype(np.int32)], 1.0)
        ctop = bot + np.array([0, 0.08 * iod], np.float32)
        cbot = ctop + np.array([0, 0.22 * iod], np.float32)
        cheek = np.zeros(shape, np.float32)
        cv2.fillPoly(cheek, [np.round(np.concatenate([ctop, cbot[::-1]])).astype(np.int32)], 1.0)
        cheek *= (skin_raw > 0.5)
        if zone.sum() < 5 or cheek.sum() < 5:
            continue
        ref = float(np.percentile(lf[cheek > 0], 55))
        refL = float(np.percentile(lfL[cheek > 0], 55))
        ref_ab = np.array([np.median(ab[..., 0][cheek > 0]), np.median(ab[..., 1][cheek > 0])], np.float32)
        # protect lashes and kajal: the eye itself, a thin rim, and anything much darker than the cheek
        rim = dilate(eye_m, _px(iod, 0.012))
        kohl = ((Y < 0.45 * ref) & (dilate(eye_m, _px(iod, 0.07)) > 0)).astype(np.float32)
        protect = np.clip(rim + dilate(kohl, _px(iod, 0.006)), 0, 1)
        protect = feather(protect, _px(iod, 0.008))
        z = feather(zone, _px(iod, 0.05)) * (1 - protect) * np.clip(skin_raw * 1.6, 0, 1)
        # lightness lift in Lab (keeps the skin's own colour strength: no grey, no orange);
        # keep 15% of the shadow, at most +18 L
        dL = np.maximum(dL, np.clip(refL - lfL, 0, 18) * 0.85 * z)
        # colour: half way toward the cheek's hue, never more saturated than the cheek
        tgt = ab + (ref_ab - ab) * 0.5
        c_ref = float(np.hypot(*ref_ab))
        c_t = np.sqrt((tgt ** 2).sum(-1, keepdims=True)) + 1e-6
        tgt = tgt * np.minimum(1.0, c_ref / c_t)
        dab += (tgt - ab) * z[..., None]
        total = np.maximum(total, z)
    if total.max() <= 0:
        return out
    return _lab_delta(lab, dL=dL, da=dab[..., 0], db=dab[..., 1]).astype(np.float32)


# --------------------------------------------------------------------------- teeth
def teeth_layer(rgb, lab, face: A.Face) -> np.ndarray:
    """Natural whitening: take out the yellow, lift a little light. Never pure white, gums untouched."""
    iod = face.iod
    shape = lab.shape[:2]
    mouth = _poly_mask(shape, face.pts(INNER_LIPS))
    if mouth.sum() < max(30, (0.05 * iod) ** 2):
        return np.zeros_like(rgb)                     # mouth closed
    mouth = erode(mouth, _px(iod, 0.006))
    L, a, b = lab[..., 0], lab[..., 1], lab[..., 2]
    inside = mouth > 0
    if inside.sum() < 20:
        return np.zeros_like(rgb)
    lthr = max(45.0, float(np.percentile(L[inside], 45)))
    teeth = (inside & (L > lthr) & (a < 14)).astype(np.float32)
    teeth = cv2.morphologyEx(teeth, cv2.MORPH_OPEN, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3)))
    teeth = feather(teeth, _px(iod, 0.004)) * mouth
    if teeth.sum() < 10:
        return np.zeros_like(rgb)
    db = -0.65 * np.clip(b - 3.0, 0, None) * teeth
    da = -0.35 * np.clip(a - 1.0, 0, None) * teeth
    dL = np.clip((92.0 - L) * 0.22, 0, 6.0) * teeth
    return _lab_delta(lab, dL=dL, da=da, db=db)


# --------------------------------------------------------------------------- eyes
def eyes_layer(rgb, lab, face: A.Face) -> np.ndarray:
    """Clearer eye whites (less red, a touch brighter) and a little iris clarity. Eye colour unchanged."""
    iod = face.iod
    shape = lab.shape[:2]
    L, a, b = lab[..., 0], lab[..., 1], lab[..., 2]
    dL = np.zeros(shape, np.float32)
    da = np.zeros(shape, np.float32)
    db = np.zeros(shape, np.float32)
    for loop, centre, ring in ((A.RIGHT_EYE, A.RIGHT_IRIS, RIGHT_IRIS_RING), (A.LEFT_EYE, A.LEFT_IRIS, LEFT_IRIS_RING)):
        eye = erode(_poly_mask(shape, face.pts(loop)), _px(iod, 0.004))
        if eye.sum() < 30:
            continue
        c = face.landmarks[centre]
        r = float(np.mean(np.linalg.norm(face.landmarks[ring] - c, axis=1)))
        if r < 2:
            continue
        iris = np.zeros(shape, np.float32)
        cv2.circle(iris, (int(round(c[0])), int(round(c[1]))), int(round(r * 1.08)), 1.0, -1)
        inside = eye > 0
        sclera = (inside & (iris == 0) & (L > np.percentile(L[inside], 40))).astype(np.float32)
        sclera = feather(sclera, max(0.6, r * 0.08)) * eye
        da += -0.55 * np.clip(a, 0, None) * sclera
        db += -0.3 * np.clip(b, 0, None) * sclera
        dL += np.clip((88.0 - L) * 0.2, 0, 5.0) * sclera
        iris_in = feather(iris * eye, max(0.6, r * 0.08)) * eye
        detail = L - gauss(L, max(0.8, r * 0.18))
        dL += 0.6 * detail * iris_in
    return _lab_delta(lab, dL=dL, da=da, db=db)


# --------------------------------------------------------------------------- face / neck match
def neck_match_layer(rgb, lab, skin, face_area, neck_area, iod) -> np.ndarray:
    """Bring the neck's tone and colour toward the face (bridal foundation often differs)."""
    if face_area is None or neck_area is None:
        return np.zeros_like(rgb)
    face_w = skin * (face_area > 0.8)
    neck_w = skin * neck_area
    if face_w.sum() < 200 or neck_w.sum() < 200:
        return np.zeros_like(rgb)
    lf = gauss(lab, _px(iod, 0.08, 2.0))
    fm = [(lf[..., i] * face_w).sum() / face_w.sum() for i in range(3)]
    nm = [(lf[..., i] * neck_w).sum() / neck_w.sum() for i in range(3)]
    d = np.clip(np.array(fm) - np.array(nm), [-8, -6, -6], [8, 6, 6]) * 0.85
    w = feather(neck_w, _px(iod, 0.05))
    return _lab_delta(lab, dL=d[0] * w, da=d[1] * w, db=d[2] * w)


# --------------------------------------------------------------------------- manual brushes
def heal_disc(img: np.ndarray, x: float, y: float, r: float) -> None:
    """Heal one spot in place, like a healing brush: tone and colour from the surrounding ring,
    texture copied from nearby clean skin."""
    H, W = img.shape[:2]
    r = max(2.0, float(r))
    pad = int(np.ceil(3.4 * r + 4))
    x0, y0, x1, y1 = int(max(0, x - pad)), int(max(0, y - pad)), int(min(W, x + pad)), int(min(H, y + pad))
    if x1 - x0 < 6 or y1 - y0 < 6:
        return
    P = img[y0:y1, x0:x1].copy()
    mk = np.zeros(P.shape[:2], np.float32)
    cv2.circle(mk, (int(round(x - x0)), int(round(y - y0))), int(round(r)), 1.0, -1)
    ms = np.clip(cv2.GaussianBlur(mk, (0, 0), max(0.6, 0.3 * r)) * 1.3, 0, 1)
    sig_t = max(0.8, r / 7.0)
    LF = cv2.GaussianBlur(P, (0, 0), sig_t)
    HF = P - LF
    valid = 1.0 - mk
    fill = cv2.GaussianBlur(LF * valid[..., None], (0, 0), r) / \
        np.maximum(cv2.GaussianBlur(valid, (0, 0), r), 1e-4)[..., None]
    target = float((fill.mean(axis=2) * mk).sum() / max(mk.sum(), 1))
    best, cost_best = None, 1e9
    dist = 2.4 * r
    for ang in np.linspace(0, 2 * np.pi, 12, endpoint=False):
        dx, dy = int(round(np.cos(ang) * dist)), int(round(np.sin(ang) * dist))
        sx0, sy0, sx1, sy1 = x0 + dx, y0 + dy, x1 + dx, y1 + dy
        if sx0 < 0 or sy0 < 0 or sx1 > W or sy1 > H:
            continue
        src = img[sy0:sy1, sx0:sx1]
        slf = cv2.GaussianBlur(src, (0, 0), sig_t)
        tone = float((slf.mean(axis=2) * mk).sum() / max(mk.sum(), 1))
        tex = float(np.std((src - slf)[mk > 0]))
        cost = abs(tone - target) + 0.5 * abs(tex - float(np.std(HF[mk == 0])))
        if cost < cost_best:
            best, cost_best = (sx0, sy0, sx1, sy1), cost
    if best is not None:
        src = img[best[1]:best[3], best[0]:best[2]]
        HF_src = src - cv2.GaussianBlur(src, (0, 0), sig_t)
    else:
        HF_src = HF * 0.5
    m3 = ms[..., None]
    img[y0:y1, x0:x1] = LF * (1 - m3) + fill * m3 + HF * (1 - m3) + HF_src * m3


def apply_protect(out: np.ndarray, base: np.ndarray, discs: list, scale: float, ox: int = 0, oy: int = 0) -> None:
    """Put the original back inside painted protect discs (soft edges)."""
    if not discs:
        return
    H, W = out.shape[:2]
    m = np.zeros((H, W), np.float32)
    for (x, y, r) in discs:
        cv2.circle(m, (int(round(x * scale - ox)), int(round(y * scale - oy))), max(1, int(round(r * scale))), 1.0, -1)
    rmin = min(max(1.0, d[2] * scale) for d in discs)
    m = np.clip(cv2.GaussianBlur(m, (0, 0), max(0.8, rmin * 0.35)), 0, 1)[..., None]
    out[:] = out * (1 - m) + base * m
