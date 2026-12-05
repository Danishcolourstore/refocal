"""Filmstrip support: remembers each photo's edits and makes thumbnails.

Edits are kept in Finish's own folder (not next to the photos), so Google Drive or client
folders never fill up with extra files:
    macOS: ~/Library/Application Support/Colour Store Finish/edits/
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import sys

import numpy as np
from PIL import Image, ImageOps

from .batch import EXTS, OUR_SUFFIXES
from .engine import Settings


def _root() -> str:
    if sys.platform == "darwin":
        base = os.path.expanduser("~/Library/Application Support/Colour Store Finish")
    else:
        base = os.path.expanduser("~/.colourstore-finish")
    d = os.path.join(base, "edits")
    os.makedirs(d, exist_ok=True)
    return d


def _key(path: str) -> str:
    return hashlib.sha1(os.path.abspath(path).encode("utf-8")).hexdigest()[:20]


def folder_photos(folder: str) -> list[str]:
    """Photos in a folder, in name order, without Finish's own exports."""
    try:
        names = os.listdir(folder)
    except OSError:
        return []
    out = []
    for n in sorted(names, key=str.lower):
        if n.startswith(".") or not n.lower().endswith(EXTS):
            continue
        if os.path.splitext(n)[0].endswith(OUR_SUFFIXES):
            continue
        out.append(os.path.join(folder, n))
    return out


# ------------------------------------------------------------------ edits
def save_edit(path: str, settings: Settings, off: set, thumb_rgb8: np.ndarray | None = None) -> None:
    k = _key(path)
    data = {"photo": os.path.abspath(path), "settings": json.loads(settings.to_json()), "off": sorted(off)}
    with open(os.path.join(_root(), k + ".json"), "w") as f:
        json.dump(data, f)
    if thumb_rgb8 is not None:
        im = Image.fromarray(thumb_rgb8)
        im.thumbnail((320, 320))
        im.save(os.path.join(_root(), k + ".jpg"), quality=85)


def load_edit(path: str):
    """(Settings, off-set) saved for this photo, or None if never edited."""
    p = os.path.join(_root(), _key(path) + ".json")
    if not os.path.exists(p):
        return None
    try:
        with open(p) as f:
            data = json.load(f)
        s = Settings.from_json(json.dumps(data["settings"]))
        return s, set(data.get("off", []))
    except Exception:
        return None


def edited_thumb_path(path: str) -> str | None:
    p = os.path.join(_root(), _key(path) + ".jpg")
    return p if os.path.exists(p) else None


def exported_path(path: str) -> str | None:
    base = os.path.splitext(path)[0]
    for sfx in OUR_SUFFIXES:
        for e in ("jpg", "tif"):
            if os.path.exists(f"{base}{sfx}.{e}"):
                return f"{base}{sfx}.{e}"
    return None


def is_edited(path: str) -> bool:
    return load_edit(path) is not None or exported_path(path) is not None


# ------------------------------------------------------------------ thumbnails
def make_thumb(path: str, size: int = 240) -> np.ndarray | None:
    """Small RGB8 preview: the edited version if there is one, else the original. Fast:
    JPEGs decode at reduced size, RAWs use their embedded preview."""
    src = edited_thumb_path(path)
    try:
        if src:
            im = Image.open(src)
        elif os.path.splitext(path)[1].lower() in (".jpg", ".jpeg", ".png", ".tif", ".tiff"):
            im = Image.open(path)
            im.draft("RGB", (size * 2, size * 2))
            im = ImageOps.exif_transpose(im)
        else:
            import rawpy
            with rawpy.imread(path) as raw:
                t = raw.extract_thumb()
            if t.format == rawpy.ThumbFormat.JPEG:
                im = ImageOps.exif_transpose(Image.open(io.BytesIO(t.data)))
            else:
                im = Image.fromarray(t.data)
        im = im.convert("RGB")
        im.thumbnail((size, size))
        return np.ascontiguousarray(np.asarray(im))
    except Exception:
        return None
