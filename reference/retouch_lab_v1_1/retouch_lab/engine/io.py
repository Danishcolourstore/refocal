"""Image import/export at original resolution, with ICC profile and EXIF kept.

Pixels are held as float32 RGB in 0..1, in the file's own colour space.
Nothing is ever resized on export: save_image() refuses if the size changed.
"""
from __future__ import annotations

import io as _io
import os
from dataclasses import dataclass, field

import numpy as np
import tifffile
from PIL import Image, ImageOps

Image.MAX_IMAGE_PIXELS = None  # allow 100 MP+ files

EXIF_ORIENTATION = 0x0112


@dataclass
class Photo:
    path: str
    rgb: np.ndarray                 # HxWx3 float32 0..1 (orientation already applied)
    bit_depth: int                  # 8 or 16 (source)
    icc: bytes | None = None
    exif: bytes | None = None       # raw EXIF block (orientation will be reset on save)
    exif_basic: dict = field(default_factory=dict)  # Make/Model/DateTime for TIFF files

    @property
    def size(self) -> tuple[int, int]:
        return self.rgb.shape[1], self.rgb.shape[0]

    @property
    def megapixels(self) -> float:
        return self.rgb.shape[0] * self.rgb.shape[1] / 1e6

    def profile_name(self) -> str:
        if not self.icc:
            return "No profile (treated as sRGB)"
        try:
            from PIL import ImageCms
            prof = ImageCms.ImageCmsProfile(_io.BytesIO(self.icc))
            return ImageCms.getProfileDescription(prof).strip() or "Embedded profile"
        except Exception:
            return "Embedded profile"


def _orient(arr: np.ndarray, orientation: int) -> np.ndarray:
    ops = {
        2: lambda a: a[:, ::-1],
        3: lambda a: a[::-1, ::-1],
        4: lambda a: a[::-1, :],
        5: lambda a: np.transpose(a, (1, 0, 2)),
        6: lambda a: np.rot90(a, -1),
        7: lambda a: np.transpose(a, (1, 0, 2))[::-1, ::-1],
        8: lambda a: np.rot90(a, 1),
    }
    if orientation in ops:
        return np.ascontiguousarray(ops[orientation](arr))
    return arr


RAW_EXTS = (".arw", ".cr2", ".cr3", ".nef", ".nrw", ".dng", ".raf", ".orf", ".rw2", ".pef", ".srw", ".3fr", ".iiq")


def is_raw(path: str) -> bool:
    return os.path.splitext(path)[1].lower() in RAW_EXTS


def _srgb_icc() -> bytes | None:
    try:
        from PIL import ImageCms
        return ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
    except Exception:
        return None


def _load_raw(path: str) -> Photo:
    """Camera RAW (Sony ARW, Canon CR2/CR3, Nikon NEF, DNG, Fuji RAF...) via LibRaw.
    Developed neutrally: camera white balance, no auto-brighten, 16-bit, sRGB.
    Note: Lightroom edits are not in the RAW file, so this is the plain camera look."""
    import rawpy
    with rawpy.imread(path) as raw:
        rgb16 = raw.postprocess(use_camera_wb=True, no_auto_bright=True, output_bps=16,
                                output_color=rawpy.ColorSpace.sRGB, gamma=(2.222, 4.5),
                                demosaic_algorithm=rawpy.DemosaicAlgorithm.AHD)
    basic = {}
    try:
        with Image.open(path) as im:      # many RAWs are TIFF-like: read make/model/date if possible
            ex = im.getexif()
            for code, name in ((271, "Make"), (272, "Model"), (306, "DateTime")):
                if code in ex:
                    basic[name] = str(ex[code])
    except Exception:
        pass
    arr = rgb16.astype(np.float32) / 65535.0
    return Photo(path, np.ascontiguousarray(arr), 16, _srgb_icc(), None, basic)


def load_image(path: str) -> Photo:
    ext = os.path.splitext(path)[1].lower()
    if ext in (".tif", ".tiff"):
        return _load_tiff(path)
    if ext in RAW_EXTS:
        return _load_raw(path)
    with Image.open(path) as im:
        icc = im.info.get("icc_profile")
        exif = im.info.get("exif")
        im = ImageOps.exif_transpose(im)
        mode = im.mode
        if mode in ("I;16", "I;16B", "I"):
            arr = np.asarray(im, dtype=np.float32) / 65535.0
            arr = np.repeat(arr[..., None], 3, axis=2)
            depth = 16
        else:
            if mode != "RGB":
                im = im.convert("RGB")
            arr = np.asarray(im, dtype=np.float32) / 255.0
            depth = 8
    # 16-bit PNG: Pillow can't hold RGB16, so re-read with OpenCV
    if ext == ".png":
        import cv2
        raw = cv2.imread(path, cv2.IMREAD_UNCHANGED)
        if raw is not None and raw.dtype == np.uint16 and raw.ndim == 3:
            arr = cv2.cvtColor(raw[..., :3], cv2.COLOR_BGR2RGB).astype(np.float32) / 65535.0
            depth = 16
    return Photo(path, np.ascontiguousarray(arr, dtype=np.float32), depth, icc, exif)


def _load_tiff(path: str) -> Photo:
    with tifffile.TiffFile(path) as tf:
        page = tf.pages[0]
        data = page.asarray()
        tags = page.tags
        icc = tags[34675].value if 34675 in tags else None
        orientation = int(tags[274].value) if 274 in tags else 1
        basic = {}
        for code, name in ((271, "Make"), (272, "Model"), (306, "DateTime")):
            if code in tags:
                basic[name] = str(tags[code].value)
    if data.ndim == 2:
        data = np.repeat(data[..., None], 3, axis=2)
    data = data[..., :3]
    if data.dtype == np.uint16:
        arr, depth = data.astype(np.float32) / 65535.0, 16
    elif data.dtype == np.uint8:
        arr, depth = data.astype(np.float32) / 255.0, 8
    else:
        arr, depth = np.clip(data.astype(np.float32), 0, 1), 16
    arr = _orient(arr, orientation)
    if isinstance(icc, (tuple, list)):
        icc = bytes(icc)
    return Photo(path, np.ascontiguousarray(arr), depth, icc, None, basic)


def _exif_for_save(photo: Photo) -> bytes | None:
    try:
        ex = Image.Exif()
        if photo.exif:
            ex.load(photo.exif)
        else:
            for tag, key in ((0x010F, "Make"), (0x0110, "Model"), (0x0132, "DateTime")):
                if key in photo.exif_basic:
                    ex[tag] = photo.exif_basic[key]
        ex[EXIF_ORIENTATION] = 1          # pixels are already upright
        return ex.tobytes()
    except Exception:
        return None


def save_image(photo: Photo, rgb: np.ndarray, out_path: str, fmt: str = "jpeg", quality: int = 95) -> str:
    h, w = photo.rgb.shape[:2]
    if rgb.shape[:2] != (h, w):
        raise ValueError(f"Refusing to export: size changed from {w}x{h} to {rgb.shape[1]}x{rgb.shape[0]}")
    rgb = np.clip(rgb, 0.0, 1.0)
    if fmt == "jpeg":
        out = (rgb * 255.0 + 0.5).astype(np.uint8)
        im = Image.fromarray(out, "RGB")
        kw = dict(quality=quality, subsampling=0, optimize=True)
        if photo.icc:
            kw["icc_profile"] = photo.icc
        exif = _exif_for_save(photo)
        if exif:
            kw["exif"] = exif
        im.save(out_path, "JPEG", **kw)
    elif fmt == "tiff":
        out = (rgb * 65535.0 + 0.5).astype(np.uint16)
        extratags = []
        if photo.icc:
            extratags.append((34675, "B", len(photo.icc), photo.icc, True))
        for code, key in ((271, "Make"), (272, "Model"), (306, "DateTime")):
            if key in photo.exif_basic:
                extratags.append((code, "s", 0, photo.exif_basic[key], True))
        if photo.exif and not photo.exif_basic:
            try:
                ex = Image.Exif(); ex.load(photo.exif)
                for code, tag in ((271, 0x010F), (272, 0x0110), (306, 0x0132)):
                    if tag in ex:
                        extratags.append((code, "s", 0, str(ex[tag]), True))
            except Exception:
                pass
        tifffile.imwrite(out_path, out, photometric="rgb", compression="zlib", extratags=extratags)
    else:
        raise ValueError(fmt)
    # Final guard: read the size back.
    with Image.open(out_path) as chk:
        if chk.size != (w, h):
            raise RuntimeError("Export size check failed")
    return out_path


def to_display_8bit(rgb: np.ndarray, icc: bytes | None) -> np.ndarray:
    """8-bit sRGB copy for the screen (converts from the embedded profile if needed)."""
    out = (np.clip(rgb, 0, 1) * 255.0 + 0.5).astype(np.uint8)
    if icc:
        try:
            from PIL import ImageCms
            src = ImageCms.ImageCmsProfile(_io.BytesIO(icc))
            name = ImageCms.getProfileDescription(src).lower()
            if "srgb" not in name:
                im = Image.fromarray(out, "RGB")
                im = ImageCms.profileToProfile(im, src, ImageCms.createProfile("sRGB"), outputMode="RGB")
                out = np.asarray(im)
        except Exception:
            pass
    return np.ascontiguousarray(out)
