"""Low-level image filters. All functions take/return float32 numpy arrays.

Large Gaussian blurs are computed on a downscaled copy and scaled back up:
a blurred image is smooth, so nothing is lost, and it is 10-100x faster
and far lighter on memory at 45-61 MP.
"""
from __future__ import annotations

import cv2
import numpy as np


def gauss(img: np.ndarray, sigma: float) -> np.ndarray:
    """Gaussian blur with sigma in pixels. Uses a pyramid shortcut for big sigmas."""
    if sigma <= 0.3:
        return img.astype(np.float32, copy=True)
    h, w = img.shape[:2]
    if sigma <= 6.0:
        return cv2.GaussianBlur(img, (0, 0), sigma, borderType=cv2.BORDER_REFLECT)
    f = sigma / 3.0                      # shrink so the remaining sigma is ~3 px
    sw, sh = max(4, int(round(w / f))), max(4, int(round(h / f)))
    small = cv2.resize(img, (sw, sh), interpolation=cv2.INTER_AREA)
    real_f = w / sw
    small = cv2.GaussianBlur(small, (0, 0), sigma / real_f, borderType=cv2.BORDER_REFLECT)
    return cv2.resize(small, (w, h), interpolation=cv2.INTER_LINEAR)


def masked_gauss(img: np.ndarray, weight: np.ndarray, sigma: float, eps: float = 1e-4) -> np.ndarray:
    """Normalised convolution: blur `img` using only pixels where weight > 0.

    Used to get the person's *own* local skin colour/tone without lips, hair or
    background bleeding in, and to fill blemishes from the surrounding skin.
    """
    if img.ndim == 3:
        w3 = weight[..., None]
        num = gauss(img * w3, sigma)
        den = gauss(weight, sigma)[..., None]
    else:
        num = gauss(img * weight, sigma)
        den = gauss(weight, sigma)
    return num / np.maximum(den, eps)


def box(img: np.ndarray, r: int) -> np.ndarray:
    return cv2.boxFilter(img, -1, (2 * r + 1, 2 * r + 1), borderType=cv2.BORDER_REFLECT)


def guided_filter(guide: np.ndarray, src: np.ndarray, radius: float, eps: float = 1e-3,
                  subsample: int | None = None) -> np.ndarray:
    """Fast guided filter (He et al.). Snaps a soft mask to real image edges.

    guide: HxW gray float32; src: HxW float32 mask. Coefficients are computed on a
    subsampled grid and upsampled, so cost is small even at full resolution.
    """
    h, w = guide.shape
    if subsample is None:
        subsample = max(1, int(radius / 4))
    if subsample > 1:
        gs = cv2.resize(guide, (max(2, w // subsample), max(2, h // subsample)), interpolation=cv2.INTER_AREA)
        ss = cv2.resize(src, (gs.shape[1], gs.shape[0]), interpolation=cv2.INTER_AREA)
    else:
        gs, ss = guide, src
    r = max(1, int(round(radius / subsample)))
    mean_i = box(gs, r)
    mean_p = box(ss, r)
    corr_ip = box(gs * ss, r)
    var_i = box(gs * gs, r) - mean_i * mean_i
    a = (corr_ip - mean_i * mean_p) / (var_i + eps)
    b = mean_p - a * mean_i
    mean_a = box(a, r)
    mean_b = box(b, r)
    if subsample > 1:
        mean_a = cv2.resize(mean_a, (w, h), interpolation=cv2.INTER_LINEAR)
        mean_b = cv2.resize(mean_b, (w, h), interpolation=cv2.INTER_LINEAR)
    return mean_a * guide + mean_b


def luminance(rgb: np.ndarray) -> np.ndarray:
    """Rec.709 weights on the encoded (gamma) values: a perceptual working luminance."""
    return (0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]).astype(np.float32)


def rgb_to_lab(rgb: np.ndarray) -> np.ndarray:
    return cv2.cvtColor(np.clip(rgb, 0, 1).astype(np.float32), cv2.COLOR_RGB2Lab)


def lab_to_rgb(lab: np.ndarray) -> np.ndarray:
    return cv2.cvtColor(lab.astype(np.float32), cv2.COLOR_Lab2RGB)


def feather(mask: np.ndarray, sigma: float) -> np.ndarray:
    return np.clip(gauss(mask.astype(np.float32), sigma), 0.0, 1.0)


def dilate(mask: np.ndarray, r: float) -> np.ndarray:
    r = max(1, int(round(r)))
    k = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * r + 1, 2 * r + 1))
    return cv2.dilate(mask, k)


def erode(mask: np.ndarray, r: float) -> np.ndarray:
    r = max(1, int(round(r)))
    k = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2 * r + 1, 2 * r + 1))
    return cv2.erode(mask, k)
