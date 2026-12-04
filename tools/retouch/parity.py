"""Parity check: shared C++ retouch core vs the frozen Python reference (Retouch Lab v1).

Both engines get the same photo, the same MediaPipe landmarks and the same ABPN network outputs,
so any difference is in the ported image maths.

    python tools/retouch/parity.py --ref /path/to/retouch-lab --core /path/to/build PHOTO [PHOTO ...]

Writes a JSON report (and optional side-by-side crops) and exits non-zero if a photo fails.
Thresholds (8-bit code values, inside the retouched skin): mean < 0.5, 99.9th percentile < 3.
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time

import numpy as np

MEAN_LIMIT = 0.5
P999_LIMIT = 3.0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--ref", required=True, help="folder that contains retouch_lab/ and models/")
    ap.add_argument("--core", required=True, help="folder that contains the cs_retouch Python module")
    ap.add_argument("--out", default="parity-report.json")
    ap.add_argument("--crops", default="", help="folder for before/reference/core comparison crops")
    ap.add_argument("--full", action="store_true", help="also compare at full resolution (slow)")
    ap.add_argument("photos", nargs="+")
    a = ap.parse_args()
    sys.path.insert(0, a.ref)
    sys.path.insert(0, a.core)
    import cv2
    cv2.ipp.setUseIPP(False)          # Apple Silicon and Android have no IPP: match them
    import cs_retouch
    from retouch_lab.engine import RetouchJob, Settings, load_image
    from retouch_lab.engine import abpn
    from dataclasses import asdict

    def ai(model: int, x: np.ndarray) -> np.ndarray:
        nchw = x.transpose(2, 0, 1)[None].astype(np.float32)
        if model == 0:
            return abpn._run(abpn.GENERATOR, nchw)[0].transpose(1, 2, 0).copy()
        return abpn._run(abpn.DETECTOR, nchw)[0, 0][..., None].copy()

    report, failed = [], 0
    for path in a.photos:
        ph = load_image(path)
        ref = RetouchJob(ph)
        faces = [(f.landmarks.astype(np.float32), float(f.score)) for f in ref.faces]
        core = cs_retouch.RetouchJob(ph.rgb, faces, 2048, ai if abpn.available() else None)
        s = Settings()
        sd = asdict(s)
        entry = {"photo": os.path.basename(path), "size": list(ph.size), "faces": len(faces)}
        scales = [("preview", ref.preview_scale)] + ([("full", 1.0)] if a.full else [])
        for label, sc in scales:
            t = time.time(); r_out = ref.render(s, sc); t_ref = time.time() - t
            t = time.time(); c_out = core.render(sd, sc); t_core = time.time() - t
            skin = np.clip(ref.overlay(sc), 0, 1) > 0.02
            d = np.abs(r_out - c_out).max(axis=2) * 255.0
            ds = d[skin] if skin.any() else d.ravel()
            r_delta = np.abs(r_out - ref.base(sc)).max(axis=2)[skin] * 255.0 if skin.any() else np.zeros(1)
            layer_stats = {}
            r_ls = ref.prepare(sc)
            c_faces = core.layers(sc)
            for i, (rf, cf) in enumerate(zip(r_ls.faces, c_faces)):
                for name, rl in rf.layers.items():
                    if name in cf:
                        dd = np.abs(rl.astype(np.float32) - cf[name]) * 255.0
                        layer_stats[f"f{i}.{name}"] = [round(float(dd.mean()), 4), round(float(dd.max()), 3)]
                dm = np.abs(rf.skin.astype(np.float32) - cf["skin"])
                layer_stats[f"f{i}.skin_mask"] = [round(float(dm.mean()), 5), round(float(dm.max()), 4)]
            r_sp, c_sp = ref.spots(sc), core.spots(sc)
            res = {
                "mean": round(float(ds.mean()), 4),
                "p999": round(float(np.percentile(ds, 99.9)), 3),
                "max": round(float(ds.max()), 3),
                "retouch_strength_mean": round(float(r_delta.mean()), 3),
                "spots_ref": len(r_sp), "spots_core": len(c_sp),
                "seconds_ref": round(t_ref, 2), "seconds_core": round(t_core, 2),
                "layers": layer_stats,
            }
            res["pass"] = res["mean"] < MEAN_LIMIT and res["p999"] < P999_LIMIT
            entry[label] = res
            failed += 0 if res["pass"] else 1
            if a.crops and label == "preview" and faces:
                os.makedirs(a.crops, exist_ok=True)
                fb = r_ls.faces[0].box if r_ls.faces else (0, 0, r_out.shape[1], r_out.shape[0])
                x0, y0, x1, y1 = fb
                tiles = [ref.base(sc)[y0:y1, x0:x1], r_out[y0:y1, x0:x1], c_out[y0:y1, x0:x1],
                         np.clip(np.abs(r_out - c_out)[y0:y1, x0:x1] * 20, 0, 1)]
                strip = np.concatenate(tiles, axis=1)
                out = cv2.cvtColor((strip * 255 + 0.5).astype(np.uint8), cv2.COLOR_RGB2BGR)
                cv2.imwrite(os.path.join(a.crops, os.path.splitext(entry["photo"])[0] + "_parity.jpg"), out,
                            [cv2.IMWRITE_JPEG_QUALITY, 92])
        report.append(entry)
        print(json.dumps({k: v for k, v in entry.items()}, default=str)[:600], flush=True)
    with open(a.out, "w") as f:
        json.dump(report, f, indent=1)
    print(f"{len(report)} photos, {failed} failed checks")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
