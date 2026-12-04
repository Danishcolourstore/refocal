"""Retouch layers for one face. Each function returns a correction ("delta")
that the compositor adds to the original, scaled by its slider.

No pixel is ever invented by a neural network. Everything is frequency
separation, healing and local tone/colour maths:

  Y = luminance, split into bands (sizes in IOD units, see settings.py)
    pores    = Y - blur(Y, PORE)           kept (texture slider)
    fine     = blur(PORE) - blur(FINE)     reduced by "smoothing"
    blotch   = blur(FINE) - blur(BLOTCH)   reduced by "even tone", compressed by "dodge & burn"
    shape    = blur(BLOTCH)                never touched (face shape and light)
"""
from __future__ import annotations

import cv2
import numpy as np

from . import analysis as A
from . import settings as S
from .filters import feather, gauss, lab_to_rgb, luminance, masked_gauss, rgb_to_lab
from .masks import FaceMasks


def _px(iod: float, k: float, lo: float = 0.6) -> float:
    return max(lo, k * iod)


def _robust_std(x: np.ndarray) -> float:
    if x.size == 0:
        return 0.0
    return 1.4826 * float(np.median(np.abs(x - np.median(x))))


def _lock_mean(dy: np.ndarray, m: np.ndarray) -> np.ndarray:
    """Anti-whitening: the average lightness over the skin may not change."""
    sm = float(m.sum())
    if sm < 1:
        return dy
    c = float((dy * m).sum()) / sm
    return dy - c * m * (sm / max(float((m * m).sum()), 1e-6))


def luminance_layers(Y: np.ndarray, m: np.ndarray, iod: float) -> dict:
    g_p = gauss(Y, _px(iod, S.PORE_SIGMA))
    g_f = gauss(Y, _px(iod, S.FINE_SIGMA))
    g_b = gauss(Y, _px(iod, S.BLOTCH_SIGMA, 2.0))
    pores = Y - g_p
    fine = g_p - g_f
    blotch = g_f - g_b
    core = m > 0.5
    t = max(1e-3, 1.3 * _robust_std(blotch[core]))
    compressed = t * np.tanh(blotch / t)
    return {
        "texture": (0.5 * pores * m).astype(np.float32),
        "smoothing": _lock_mean(-0.65 * fine * m, m).astype(np.float32),
        "even_tone": _lock_mean(-0.70 * blotch * m, m).astype(np.float32),
        "dodge_burn": _lock_mean((compressed - blotch) * 1.2 * m, m).astype(np.float32),
    }


def even_colour_layer(rgb: np.ndarray, lab: np.ndarray, m: np.ndarray, iod: float) -> np.ndarray:
    """Pull redness/blotchy colour toward the person's own local skin colour.
    The mean a*/b* over the skin is locked, so overall skin tone cannot drift."""
    ab = lab[..., 1:3]
    local = gauss(ab, _px(iod, S.FINE_SIGMA))
    ref = masked_gauss(ab, (m > 0.3).astype(np.float32) * m, _px(iod, S.COLOUR_SIGMA, 2.0))
    d = -(local - ref) * 0.85 * m[..., None]
    d = np.clip(d, -12, 12)
    for c in range(2):
        d[..., c] = _lock_mean(d[..., c], m)
    new = lab.copy()
    new[..., 1:3] += d
    return (lab_to_rgb(new) - lab_to_rgb(lab)).astype(np.float32)


def blemish_layer(rgb: np.ndarray, Y: np.ndarray, lab: np.ndarray, m: np.ndarray, iod: float,
                  keep_moles: bool = True, max_spots: int = 250, ai_prob: np.ndarray | None = None):
    """Find compact dark/red spots and heal them like a healing brush:
    tone and colour from the surrounding ring, pores copied from nearby clean skin."""
    H, W = Y.shape
    b_small = gauss(Y, _px(iod, S.SPOT_SMALL, 0.5))
    b_large = gauss(Y, _px(iod, S.SPOT_LARGE, 1.5))
    band = b_small - b_large
    # stay away from the mask edge: hairline, beard line, jaw edge
    core = cv2.erode((m > 0.65).astype(np.uint8),
                     cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * int(0.06 * iod) + 1,) * 2)) > 0
    if core.sum() < 50:
        return np.zeros_like(rgb), []
    sd = _robust_std(band[core])
    dark = band < -max(0.018, 4.5 * sd)
    a = lab[..., 1]
    ra = gauss(a, _px(iod, S.SPOT_SMALL, 0.5)) - masked_gauss(a, core.astype(np.float32), _px(iod, S.SPOT_LARGE, 1.5))
    sda = _robust_std(ra[core])
    red = (ra > max(5.0, 4.5 * sda)) & (band < 0.5 * sd)
    cand = ((dark | red) & core).astype(np.uint8)
    use_ai = ai_prob is not None
    if use_ai:
        # spots the AI detector found that the classic detector did not
        k_ex = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * max(1, int(0.01 * iod)) + 1,) * 2)
        classic = cv2.dilate(cand, k_ex) > 0
        cand = ((ai_prob >= 0.4) & core & ~classic).astype(np.uint8)
    n, lbl, stats, cent = cv2.connectedComponentsWithStats(cand, connectivity=8)
    rmin, rmax = _px(iod, S.SPOT_MIN_R * 1.4, 0.8), _px(iod, S.SPOT_MAX_R, 2.0)
    amin, amax = np.pi * rmin ** 2 * 0.5, np.pi * rmax ** 2
    # shading edges (smile lines, jaw shadow, nose side) light up a band-pass filter: skip them
    lf = gauss(Y, _px(iod, 0.03, 1.0))
    gy, gx = np.gradient(lf)
    grad = np.hypot(gx, gy)
    g_ref = float(np.median(grad[core])) + 1e-6
    spots = []
    for i in range(1, n):
        x, y, w, h, area = stats[i]
        if area < amin or area > amax:
            continue
        if area / float(w * h) < 0.3 or max(w, h) / max(1, min(w, h)) > 3.2:
            continue   # thin lines: hair strands, wrinkles, lash shadows
        cx, cy = int(cent[i][0]), int(cent[i][1])
        if not use_ai and grad[cy, cx] > 3.0 * g_ref:
            continue
        sl = (slice(y, y + h), slice(x, x + w))
        comp = lbl[sl] == i
        contrast = float(band[sl][comp].mean())
        if keep_moles and contrast < -0.09:
            continue   # very dark and defined: a mole / beauty mark, keep it
        spots.append((i, x, y, w, h, area, contrast))
    spots.sort(key=lambda t: t[6])
    spots = spots[:max_spots]

    work = rgb.copy()
    sig_t = _px(iod, S.PORE_SIGMA * 1.2, 0.7)
    found = []
    for (i, x, y, w, h, area, _) in spots:
        r = float(np.sqrt(area / np.pi))
        grow = 0.6 * r + _px(iod, 0.002, 0.7)
        pad = int(np.ceil(3.2 * r + grow + 3))
        x0, y0, x1, y1 = max(0, x - pad), max(0, y - pad), min(W, x + w + pad), min(H, y + h + pad)
        comp = (lbl[y0:y1, x0:x1] == i).astype(np.uint8)
        k = max(1, int(round(grow)))
        mk = cv2.dilate(comp, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * k + 1, 2 * k + 1))).astype(np.float32)
        ms = np.clip(cv2.GaussianBlur(mk, (0, 0), max(0.6, 0.35 * r)) * 1.25, 0, 1)
        P = work[y0:y1, x0:x1]
        LF = cv2.GaussianBlur(P, (0, 0), sig_t)
        HF = P - LF
        valid = 1.0 - mk
        fill = cv2.GaussianBlur(LF * valid[..., None], (0, 0), max(1.0, r)) / \
            np.maximum(cv2.GaussianBlur(valid, (0, 0), max(1.0, r)), 1e-4)[..., None]
        # texture donor: nearby clean skin
        best, best_cost = None, 1e9
        dist = 2.6 * r + grow
        target_tone = float((fill.mean(axis=2) * mk).sum() / max(mk.sum(), 1))
        for ang in np.linspace(0, 2 * np.pi, 8, endpoint=False):
            dx, dy = int(round(np.cos(ang) * dist)), int(round(np.sin(ang) * dist))
            sx0, sy0, sx1, sy1 = x0 + dx, y0 + dy, x1 + dx, y1 + dy
            if sx0 < 0 or sy0 < 0 or sx1 > W or sy1 > H:
                continue
            msrc = m[sy0:sy1, sx0:sx1]
            if float((msrc * mk).sum() / max(mk.sum(), 1)) < 0.85:
                continue
            if (cand[sy0:sy1, sx0:sx1] * mk).sum() > 0:
                continue
            src = work[sy0:sy1, sx0:sx1]
            tone = float((cv2.GaussianBlur(src, (0, 0), sig_t).mean(axis=2) * mk).sum() / max(mk.sum(), 1))
            cost = abs(tone - target_tone)
            if cost < best_cost:
                best, best_cost = (sx0, sy0, sx1, sy1), cost
        if best is not None:
            src = work[best[1]:best[3], best[0]:best[2]]
            HF_src = src - cv2.GaussianBlur(src, (0, 0), sig_t)
        else:
            HF_src = HF * 0.6
        m3 = ms[..., None]
        work[y0:y1, x0:x1] = LF * (1 - m3) + fill * m3 + HF * (1 - m3) + HF_src * m3
        found.append((float(cent[i][0]), float(cent[i][1]), r))
    return (work - rgb).astype(np.float32), found


def _eye_crescents(face: A.Face, shape, depth: float, offset: float = 0.0) -> np.ndarray:
    mask = np.zeros(shape, np.float32)
    for lid in (A.RIGHT_LOWER_LID, A.LEFT_LOWER_LID):
        top = face.pts(lid) + np.array([0, offset], np.float32)
        # deeper in the middle, thin at the corners
        n = len(top)
        prof = np.sin(np.linspace(0, np.pi, n)) ** 0.7
        bot = top + np.stack([np.zeros(n), depth * (0.35 + 0.65 * prof)], axis=1).astype(np.float32)
        poly = np.concatenate([top, bot[::-1]])
        cv2.fillPoly(mask, [np.round(poly).astype(np.int32)], 1.0)
    return mask


def under_eye_layer(rgb, Y, lab, m, face: A.Face, protect) -> np.ndarray:
    iod = face.iod
    depth = S.UNDER_EYE_DEPTH * iod
    zone = _eye_crescents(face, Y.shape, depth, offset=0.02 * iod)
    zone = feather(zone, 0.05 * iod) * (1 - protect) * np.clip(m * 1.5, 0, 1)
    cheek = _eye_crescents(face, Y.shape, 0.25 * iod, offset=depth + 0.12 * iod) * (m > 0.5)
    if zone.sum() < 5 or cheek.sum() < 5:
        return np.zeros_like(rgb)
    lf = gauss(Y, _px(iod, 0.025))
    ref = float(np.median(lf[cheek > 0]))
    lift = np.clip(ref - lf, 0, 0.25) * zone * 0.9
    ab = gauss(lab[..., 1:3], _px(iod, 0.03))
    ref_ab = np.array([np.median(ab[..., 0][cheek > 0]), np.median(ab[..., 1][cheek > 0])], np.float32)
    dab = (ref_ab - ab) * (zone * 0.6)[..., None]
    new = lab.copy()
    new[..., 1:3] += dab
    d = lab_to_rgb(new) - lab_to_rgb(lab)
    return (d + lift[..., None]).astype(np.float32)


def shine_layer(rgb, Y, lab, m, iod: float) -> np.ndarray:
    core = m > 0.5
    if core.sum() < 50:
        return np.zeros_like(rgb)
    lf = gauss(Y, _px(iod, S.SHINE_SIGMA))
    ref = float(np.median(lf[core]))
    p90 = float(np.percentile(lf[core], 92))
    thr = ref + 0.55 * (p90 - ref) + 0.015
    excess = np.clip(lf - thr, 0, None)
    abg = gauss(lab[..., 1:3], _px(iod, S.SHINE_SIGMA))
    chroma = np.sqrt((abg ** 2).sum(axis=2))
    cmed = float(np.median(chroma[core]))
    specular = np.clip((cmed - chroma) / max(cmed, 1e-3) * 2.0 + 0.6, 0, 1)
    w = specular * m
    dy = -0.75 * excess * w
    amed = np.array([np.median(abg[..., 0][core]), np.median(abg[..., 1][core])], np.float32)
    k = (np.clip(excess / 0.08, 0, 1) * w * 0.5)[..., None]
    new = lab.copy()
    new[..., 1:3] += (amed - abg) * k
    d = lab_to_rgb(new) - lab_to_rgb(lab)
    return (d + dy[..., None]).astype(np.float32)


def build_face_layers(roi: np.ndarray, face: A.Face, masks: FaceMasks, keep_moles: bool = True,
                      use_ai: bool = True) -> tuple[dict, list]:
    """All layers for one face ROI. Luminance-only layers are HxW; colour layers HxWx3."""
    iod = face.iod
    m = masks.skin
    Y = luminance(roi)
    lab = rgb_to_lab(roi)
    bl, spots = blemish_layer(roi, Y, lab, m, iod, keep_moles=keep_moles)
    # Tone layers are measured on the healed skin, so a healed spot is not corrected twice.
    healed = roi + bl
    Yh = luminance(healed)
    labh = rgb_to_lab(healed)
    layers = luminance_layers(Yh, m, iod)
    layers["blemish"] = bl
    layers["even_colour"] = even_colour_layer(healed, labh, m, iod)
    from . import features as F
    layers["under_eye"] = F.under_eye_layer(healed, Yh, labh,
                                            masks.skin_raw if masks.skin_raw is not None else m, face)
    layers["teeth"] = F.teeth_layer(roi, lab, face)
    layers["eyes"] = F.eyes_layer(roi, lab, face)
    layers["neck_match"] = F.neck_match_layer(healed, labh, m, masks.face_area, masks.neck_area, iod)
    layers["shine"] = shine_layer(healed, Yh, labh, m, iod)
    if use_ai:
        from . import abpn
        if abpn.available():
            H, W = roi.shape[:2]
            cx0, cy0, cx1, cy1 = abpn.crop_box(face, W, H)
            cx0, cy0, cx1, cy1 = max(0, cx0), max(0, cy0), min(W, cx1), min(H, cy1)
            if cx1 - cx0 > 32 and cy1 - cy0 > 32:
                crop = roi[cy0:cy1, cx0:cx1]
                # AI blemish detection, healed with Retouch Lab's texture-preserving healing
                prob = np.zeros((H, W), np.float32)
                prob[cy0:cy1, cx0:cx1] = abpn.blemish_map(crop)
                bl_ai, spots_ai = blemish_layer(roi, Y, lab, m, iod, keep_moles=keep_moles, ai_prob=prob)
                layers["blemish_ai"] = bl_ai
                spots = spots + spots_ai
                # AI skin layer, computed on the healed skin, kept inside the skin mask, mean locked
                healed_ai = roi + bl + bl_ai
                d = np.zeros_like(roi)
                d[cy0:cy1, cx0:cx1] = abpn.skin_layer(np.clip(healed_ai[cy0:cy1, cx0:cx1], 0, 1))
                d *= m[..., None]
                for c in range(3):
                    d[..., c] = _lock_mean(d[..., c], m)
                layers["ai_skin"] = d
    return {k: v.astype(np.float16) for k, v in layers.items()}, spots
