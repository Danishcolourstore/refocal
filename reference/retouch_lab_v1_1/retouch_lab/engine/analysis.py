"""Find every face and its 478 landmarks, in full-resolution pixel coordinates.

Models: Google MediaPipe face detection (full-range) and Face Mesh with
attention (478 points incl. irises). Both are Apache-2.0 and ship inside the
mediapipe Python package, so nothing is downloaded and everything runs offline.

Strategy: detect faces on a small copy, then run the landmark model on a
full-resolution crop around each face. Small faces in group shots get
accurate landmarks this way.
"""
from __future__ import annotations

import os

from dataclasses import dataclass

import cv2
import threading

import numpy as np

# Ordered landmark loops (MediaPipe Face Mesh topology)
FACE_OVAL = [10, 338, 297, 332, 284, 251, 389, 356, 454, 323, 361, 288, 397, 365, 379, 378, 400, 377, 152,
             148, 176, 149, 150, 136, 172, 58, 132, 93, 234, 127, 162, 21, 54, 103, 67, 109]
JAW = [454, 323, 361, 288, 397, 365, 379, 378, 400, 377, 152, 148, 176, 149, 150, 136, 172, 58, 132, 93, 234]
FOREHEAD_TOP = {10, 338, 297, 332, 284, 109, 67, 103, 54, 21, 251, 162}
RIGHT_EYE = [33, 7, 163, 144, 145, 153, 154, 155, 133, 173, 157, 158, 159, 160, 161, 246]
LEFT_EYE = [263, 249, 390, 373, 374, 380, 381, 382, 362, 398, 384, 385, 386, 387, 388, 466]
RIGHT_LOWER_LID = [33, 7, 163, 144, 145, 153, 154, 155, 133]
LEFT_LOWER_LID = [362, 382, 381, 380, 374, 373, 390, 249, 263]
RIGHT_BROW = [70, 63, 105, 66, 107, 55, 65, 52, 53, 46]
LEFT_BROW = [300, 293, 334, 296, 336, 285, 295, 282, 283, 276]
LIPS_OUTER = [61, 146, 91, 181, 84, 17, 314, 405, 321, 375, 291, 409, 270, 269, 267, 0, 37, 39, 40, 185]
NOSTRILS = [64, 98, 240, 294, 327, 460, 79, 309]
NOSE_BASE = [98, 97, 2, 326, 327, 294, 278, 48, 64, 240, 460]
SKIN_SAMPLES = [205, 50, 187, 123, 425, 280, 411, 352, 151, 108, 337, 199, 200, 4]
RIGHT_IRIS, LEFT_IRIS = 468, 473


@dataclass
class Face:
    landmarks: np.ndarray       # (478, 2) float32, x/y in image pixels
    score: float

    @property
    def iod(self) -> float:
        # Eye distance, but never less than face height / 2.9: in profiles and turned heads the
        # eyes look close together and every size based on them would come out too small.
        L = self.landmarks
        eyes = float(np.linalg.norm(L[RIGHT_IRIS] - L[LEFT_IRIS]))
        return max(eyes, float(np.linalg.norm(L[10] - L[152])) / 2.9)

    def scaled(self, s: float) -> "Face":
        return Face(self.landmarks * s, self.score)

    def shifted(self, dx: float, dy: float) -> "Face":
        return Face(self.landmarks - np.array([dx, dy], np.float32), self.score)

    def pts(self, idx) -> np.ndarray:
        return self.landmarks[idx]


_mp_cache: dict = {}


def _models():
    if not _mp_cache:
        import mediapipe as mp
        _mp_cache["det_full"] = mp.solutions.face_detection.FaceDetection(model_selection=1,
                                                                          min_detection_confidence=0.45)
        _mp_cache["det_near"] = mp.solutions.face_detection.FaceDetection(model_selection=0,
                                                                          min_detection_confidence=0.5)
        _mp_cache["mesh"] = mp.solutions.face_mesh.FaceMesh(static_image_mode=True, max_num_faces=1,
                                                            refine_landmarks=True, min_detection_confidence=0.35)
    return _mp_cache


def _to_u8(rgb: np.ndarray) -> np.ndarray:
    return np.ascontiguousarray((np.clip(rgb, 0, 1) * 255 + 0.5).astype(np.uint8))


def _iou(a, b) -> float:
    x0, y0 = max(a[0], b[0]), max(a[1], b[1])
    x1, y1 = min(a[2], b[2]), min(a[3], b[3])
    inter = max(0, x1 - x0) * max(0, y1 - y0)
    ua = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - inter
    return inter / ua if ua > 0 else 0.0


def _detect_boxes(rgb: np.ndarray, proxy_edge: int = 1600) -> list[tuple]:
    h, w = rgb.shape[:2]
    s = min(1.0, proxy_edge / max(h, w))
    small = cv2.resize(rgb, (int(w * s), int(h * s)), interpolation=cv2.INTER_AREA) if s < 1 else rgb
    u8 = _to_u8(small)
    m = _models()
    boxes = []
    for key in ("det_full", "det_near"):
        res = m[key].process(u8)
        for d in (res.detections or []):
            bb = d.location_data.relative_bounding_box
            kp = d.location_data.relative_keypoints
            box = (bb.xmin * w, bb.ymin * h, (bb.xmin + bb.width) * w, (bb.ymin + bb.height) * h, d.score[0],
                   (kp[0].x * w, kp[0].y * h), (kp[1].x * w, kp[1].y * h))
            if all(_iou(box, b) < 0.3 for b in boxes):
                boxes.append(box)
    # Second detector (YuNet, MIT): MediaPipe's short/full-range detectors miss many faces of
    # 100-250 px in wedding groups and couple shots (305-photo evaluation, 5 Dec 2026).
    for box in _yunet_boxes(small, s):
        if all(_iou(box, b) < 0.3 for b in boxes):
            boxes.append(box)
    # Tiles for large group photos: faces under ~30 px in the proxy are missed otherwise
    if max(h, w) * s >= 1200:
        th, tw = small.shape[:2]
        for ty in range(2):
            for tx in range(2):
                y0, x0 = ty * th // 2, tx * tw // 2
                tile = small[max(0, y0 - th // 8): y0 + th // 2 + th // 8, max(0, x0 - tw // 8): x0 + tw // 2 + tw // 8]
                oy, ox = max(0, y0 - th // 8), max(0, x0 - tw // 8)
                res = m["det_full"].process(_to_u8(tile))
                for d in (res.detections or []):
                    bb = d.location_data.relative_bounding_box
                    kp = d.location_data.relative_keypoints
                    tl_h, tl_w = tile.shape[:2]
                    box = ((ox + bb.xmin * tl_w) / s, (oy + bb.ymin * tl_h) / s,
                           (ox + (bb.xmin + bb.width) * tl_w) / s, (oy + (bb.ymin + bb.height) * tl_h) / s, d.score[0],
                           ((ox + kp[0].x * tl_w) / s, (oy + kp[0].y * tl_h) / s),
                           ((ox + kp[1].x * tl_w) / s, (oy + kp[1].y * tl_h) / s))
                    if all(_iou(box, b) < 0.3 for b in boxes):
                        boxes.append(box)
    return boxes


_YUNET = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "models",
                      "face_detection_yunet_2023mar.onnx")


def _yunet_boxes(small: np.ndarray, s: float, score: float = 0.7) -> list[tuple]:
    """Faces from OpenCV YuNet on the proxy, in full-resolution coordinates (same tuple as MediaPipe)."""
    if not os.path.exists(_YUNET):
        return []
    bgr = cv2.cvtColor(_to_u8(small), cv2.COLOR_RGB2BGR)
    det = cv2.FaceDetectorYN.create(_YUNET, "", (bgr.shape[1], bgr.shape[0]), score)
    _, faces = det.detect(bgr)
    out = []
    for f in (faces if faces is not None else []):
        x, y, w, h = (float(v) / s for v in f[:4])
        out.append((x, y, x + w, y + h, float(f[14]), (f[4] / s, f[5] / s), (f[6] / s, f[7] / s)))
    return out


def _mesh_at(rgb: np.ndarray, center, angle: float, side: float):
    """Run Face Mesh on an upright crop: rotate by `angle` about `center`, `side` px of image -> 640 px.
    Returns landmarks in image coordinates, or None."""
    target = 640
    k = target / max(side, 1.0)
    cx, cy = float(center[0]), float(center[1])
    M = cv2.getRotationMatrix2D((cx, cy), float(angle), float(k))
    M[0, 2] += target * 0.5 - cx
    M[1, 2] += target * 0.42 - cy
    crop = cv2.warpAffine(rgb, M, (target, target), flags=cv2.INTER_AREA if k < 1 else cv2.INTER_CUBIC,
                          borderMode=cv2.BORDER_REPLICATE)
    res = _models()["mesh"].process(_to_u8(crop))
    if not res.multi_face_landmarks:
        return None
    lm = res.multi_face_landmarks[0].landmark
    pts_c = np.array([[p.x * target, p.y * target] for p in lm], np.float64)
    Minv = cv2.invertAffineTransform(M)
    return (np.c_[pts_c, np.ones(len(pts_c))] @ Minv.T).astype(np.float32)


def _upright(pts):
    a, b = pts[RIGHT_IRIS].astype(np.float64), pts[LEFT_IRIS].astype(np.float64)
    if a[0] > b[0]:
        a, b = b, a
    return (a + b) / 2, float(np.degrees(np.arctan2(b[1] - a[1], b[0] - a[0])))


def _mesh_on_crop(rgb: np.ndarray, box) -> Face | None:
    """Find landmarks for one detected face.

    Pass 1 gets a rough mesh (detector eyes for the angle when they look sane, else no rotation).
    Pass 2 re-centres and straightens the crop using pass 1's own pupils. The face is accepted only
    when both passes agree and the face sits inside the detector box, so wrong fits are skipped."""
    x0, y0, x1, y1, score, reye, leye = box
    bw, bh = x1 - x0, y1 - y0
    bc = np.array([(x0 + x1) / 2, y0 + 0.42 * bh])
    side = 2.4 * max(bw, bh)
    e1, e2 = np.array(reye, np.float64), np.array(leye, np.float64)
    if e1[0] > e2[0]:
        e1, e2 = e2, e1
    starts = []
    d_eye = float(np.linalg.norm(e2 - e1))
    if 0.2 * bw < d_eye < 0.8 * bw:
        starts.append(((e1 + e2) / 2, float(np.degrees(np.arctan2(e2[1] - e1[1], e2[0] - e1[0])))))
    starts.append((bc, 0.0))
    for center, angle in starts:
        p1 = _mesh_at(rgb, center, angle, side)
        if p1 is None:
            continue
        mid, ang = _upright(p1)
        span = float(np.ptp(p1[FACE_OVAL], axis=0).max())
        p2 = _mesh_at(rgb, mid, ang, max(2.0 * span, 1.0))
        if p2 is None:
            continue
        face = Face(p2, float(score))
        if face.iod < 8:
            continue
        agree = max(np.linalg.norm(p1[RIGHT_IRIS] - p2[RIGHT_IRIS]), np.linalg.norm(p1[LEFT_IRIS] - p2[LEFT_IRIS]),
                    np.linalg.norm(p1[1] - p2[1]))
        nose = p2[1]
        inside = (x0 - 0.25 * bw < nose[0] < x1 + 0.25 * bw) and (y0 - 0.25 * bh < nose[1] < y1 + 0.25 * bh)
        size_ok = 0.25 < np.ptp(p2[FACE_OVAL], axis=0).max() / max(bw, bh) < 2.5
        if agree < 0.25 * max(face.iod, 0.25 * bw) and inside and size_ok:
            return face
    return None


_mp_lock = threading.Lock()   # MediaPipe graphs are not thread-safe (app + watch folder)


def find_faces(rgb: np.ndarray, max_faces: int = 30) -> list[Face]:
    with _mp_lock:
        return _find_faces(rgb, max_faces)


def _find_faces(rgb: np.ndarray, max_faces: int = 30) -> list[Face]:
    faces: list[Face] = []
    for box in sorted(_detect_boxes(rgb), key=lambda b: -b[4])[: max_faces * 2]:
        f = _mesh_on_crop(rgb, box)
        if f is None:
            continue
        if any(np.linalg.norm(f.landmarks[1] - g.landmarks[1]) < 0.6 * max(f.iod, g.iod) for g in faces):
            continue
        faces.append(f)
        if len(faces) >= max_faces:
            break
    return faces
