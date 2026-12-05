"""Optional AI engine: Alibaba DAMO ABPN skin-retouching models (Apache 2.0, ModelScope
damo/cv_unet_skin_retouching_torch), converted to ONNX.

Used two ways, both under Retouch Lab's own masks (eyes, lips, jewellery, hair are still protected):
  1. retouch_generator.onnx  -> a smooth "blend layer" predicted at 512 px and applied to the
     full-resolution face, so pores stay (the layer itself carries no texture).
  2. local_detection.onnx    -> a learned blemish map. Retouch Lab heals those spots with its own
     texture-preserving healing instead of Alibaba's lower-resolution inpainting.
Alibaba's whitening model is NOT used.
"""
from __future__ import annotations

import os

import cv2
import numpy as np

from . import analysis as A

MODEL_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "models")
GENERATOR = "abpn_retouch_generator.onnx"
DETECTOR = "abpn_local_detection.onnx"

_sessions: dict = {}
_cache: dict = {}            # (key, model) -> (raw model output, input crop side in px)
MIN_FACE_SIDE = 220          # full-resolution crop side below which the AI adds nothing visible


def _cached_run(name: str, crop: np.ndarray, size: int, key, tol: float = 1.0):
    """Run a model, reusing an earlier result for the same face when it was computed from an
    input at least as detailed (preview -> export without running the model twice)."""
    side = max(crop.shape[:2])
    if key is not None:
        hit = _cache.get((key, name))
        if hit is not None and hit[1] >= tol * min(size, side):
            return hit[0]
    out = _run(name, _to_nchw(crop, size))
    if key is not None:
        if len(_cache) > 400:
            _cache.clear()
        _cache[(key, name)] = (out, side)
    return out


def available() -> bool:
    return all(os.path.isfile(os.path.join(MODEL_DIR, f)) for f in (GENERATOR, DETECTOR))


def _session(name: str):
    if name not in _sessions:
        import onnxruntime as ort
        providers = ["CPUExecutionProvider"]
        try:
            if "CoreMLExecutionProvider" in ort.get_available_providers():
                providers = ["CoreMLExecutionProvider", "CPUExecutionProvider"]
        except Exception:
            pass
        try:
            _sessions[name] = ort.InferenceSession(os.path.join(MODEL_DIR, name), providers=providers)
        except Exception:
            _sessions[name] = ort.InferenceSession(os.path.join(MODEL_DIR, name),
                                                   providers=["CPUExecutionProvider"])
    return _sessions[name]


def _run(name: str, x: np.ndarray) -> np.ndarray:
    s = _session(name)
    return s.run(None, {s.get_inputs()[0].name: x.astype(np.float32)})[0]


def crop_box(face: A.Face, w: int, h: int) -> tuple[int, int, int, int]:
    """Square crop around the face, 1.5x the face box: the framing ABPN was trained on."""
    pts = face.pts(A.FACE_OVAL)
    x1, y1 = pts.min(axis=0)
    x2, y2 = pts.max(axis=0)
    side = max(x2 - x1, y2 - y1) * 1.5
    cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
    return (int(round(cx - side / 2)), int(round(cy - side / 2)),
            int(round(cx + side / 2)), int(round(cy + side / 2)))


def _to_nchw(rgb01: np.ndarray, size: int) -> np.ndarray:
    small = cv2.resize(rgb01, (size, size), interpolation=cv2.INTER_AREA)
    return (small * 2.0 - 1.0).transpose(2, 0, 1)[None]


def _diffuse(h: int, w: int, border_frac: float = 0.04) -> np.ndarray:
    """Soft fade to neutral at the crop border (as Alibaba's pipeline does)."""
    by, bx = max(1, int(h * border_frac)), max(1, int(w * border_frac))
    ry = np.clip(np.minimum(np.arange(h), np.arange(h)[::-1]) / by, 0, 1)
    rx = np.clip(np.minimum(np.arange(w), np.arange(w)[::-1]) / bx, 0, 1)
    return np.minimum(ry[:, None], rx[None, :]).astype(np.float32)


def skin_layer(crop: np.ndarray, key=None) -> np.ndarray:
    """Full-strength ABPN correction for a face crop (float32 RGB 0..1), as a delta."""
    h, w = crop.shape[:2]
    # the blend layer is smooth (no texture), so a slightly smaller preview input is fine to reuse
    mg = _cached_run(GENERATOR, crop, 512, key, tol=0.6)[0].transpose(1, 2, 0)      # 512x512x3, 0.5 = no change
    mg = np.clip(mg, 0.0, 1.0)
    mg = cv2.resize(mg, (w, h), interpolation=cv2.INTER_LINEAR)
    mg = (mg - 0.5) * _diffuse(h, w)[..., None] + 0.5
    pred = (1.0 - 2.0 * mg) * crop * crop + 2.0 * mg * crop
    return (pred - crop).astype(np.float32)


def blemish_map(crop: np.ndarray, key=None) -> np.ndarray:
    """Probability (0..1) that each pixel of the crop is a blemish, at crop size."""
    h, w = crop.shape[:2]
    logits = _cached_run(DETECTOR, crop, 768, key)[0, 0]
    prob = 1.0 / (1.0 + np.exp(-logits))
    return cv2.resize(prob.astype(np.float32), (w, h), interpolation=cv2.INTER_LINEAR)
