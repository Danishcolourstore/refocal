"""Batch retouching from the command line.

    python -m retouch_lab.batch INPUT_FOLDER OUTPUT_FOLDER [--preset Natural] [--tiff]
"""
from __future__ import annotations

import argparse
import os
import time

from .engine import PRESETS, RetouchJob, Settings, load_image, save_image

SUFFIX = "_CSF"                  # Colour Store Finish (older versions wrote _CSR)
OUR_SUFFIXES = ("_CSF", "_CSR")

EXTS = (".jpg", ".jpeg", ".png", ".tif", ".tiff") + (".arw", ".cr2", ".cr3", ".nef", ".nrw", ".dng", ".raf", ".orf", ".rw2", ".pef", ".srw")


def list_images(folder: str) -> list[str]:
    return sorted(os.path.join(folder, f) for f in os.listdir(folder)
                  if f.lower().endswith(EXTS) and not f.startswith("."))


def process_one(path: str, out_dir: str, settings: Settings, tiff: bool | None = None) -> str:
    ph = load_image(path)
    job = RetouchJob(ph)
    out = job.render_full(settings)
    base = os.path.splitext(os.path.basename(path))[0]
    use_tiff = (ph.bit_depth == 16) if tiff is None else tiff
    dst = os.path.join(out_dir, f"{base}{SUFFIX}.{'tif' if use_tiff else 'jpg'}")
    save_image(ph, out, dst, "tiff" if use_tiff else "jpeg")
    return dst


def main():
    ap = argparse.ArgumentParser(description="Colour Store Finish batch")
    ap.add_argument("input")
    ap.add_argument("output")
    ap.add_argument("--preset", default="Natural", choices=list(PRESETS))
    ap.add_argument("--tiff", action="store_true", help="always save 16-bit TIFF")
    a = ap.parse_args()
    os.makedirs(a.output, exist_ok=True)
    files = list_images(a.input)
    s = PRESETS[a.preset]
    for i, f in enumerate(files, 1):
        t = time.time()
        dst = process_one(f, a.output, s, True if a.tiff else None)
        print(f"[{i}/{len(files)}] {os.path.basename(f)} -> {os.path.basename(dst)}  {time.time() - t:.1f}s", flush=True)


if __name__ == "__main__":
    main()
