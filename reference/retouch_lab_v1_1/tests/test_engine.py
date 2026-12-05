"""Run with:  python -m pytest -q tests

Set RETOUCH_TEST_PHOTOS to a folder of portraits to run the face tests on your
own pictures (the first 6 JPEGs are used)."""
import glob
import os

import numpy as np
import pytest
from PIL import Image, ImageCms

from retouch_lab.engine import RetouchJob, Settings, load_image, save_image
from retouch_lab.engine.filters import rgb_to_lab

PHOTOS = os.environ.get("RETOUCH_TEST_PHOTOS", "")


def _photos():
    files = sorted(glob.glob(os.path.join(PHOTOS, "*.JPG")) + glob.glob(os.path.join(PHOTOS, "*.jpg")))
    return files[:6]


def _synthetic(tmp_path, mp, ext="jpg"):
    w = int((mp * 1e6 * 1.5) ** 0.5)
    h = int(mp * 1e6 / w)
    rng = np.random.default_rng(0)
    arr = (rng.random((h, w, 3)) * 255).astype(np.uint8)
    p = tmp_path / f"syn_{mp}.{ext}"
    srgb = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
    ex = Image.Exif()
    ex[0x010F] = "SONY"; ex[0x0110] = "ILCE-7M4"; ex[0x0112] = 1
    Image.fromarray(arr).save(p, quality=95, icc_profile=srgb, exif=ex.tobytes())
    return str(p), (w, h)


@pytest.mark.parametrize("mp", [12, 24, 45, 61])
def test_dimensions_preserved(tmp_path, mp):
    path, (w, h) = _synthetic(tmp_path, mp)
    ph = load_image(path)
    job = RetouchJob(ph)
    out = job.render_full(Settings())
    for fmt, ext in (("jpeg", "jpg"), ("tiff", "tif")):
        dst = str(tmp_path / f"out_{mp}.{ext}")
        save_image(ph, out, dst, fmt)
        with Image.open(dst) as im:
            assert im.size == (w, h)


def test_icc_and_exif_preserved(tmp_path):
    path, _ = _synthetic(tmp_path, 2)
    ph = load_image(path)
    dst = str(tmp_path / "o.jpg")
    save_image(ph, ph.rgb, dst, "jpeg")
    with Image.open(dst) as im:
        assert im.info.get("icc_profile") == ph.icc
        ex = im.getexif()
        assert ex.get(0x010F) == "SONY" and ex.get(0x0110) == "ILCE-7M4"
    tif = str(tmp_path / "o.tif")
    save_image(ph, ph.rgb, tif, "tiff")
    back = load_image(tif)
    assert back.icc == ph.icc and back.bit_depth == 16


def test_zero_intensity_is_identity(tmp_path):
    path, _ = _synthetic(tmp_path, 1)
    ph = load_image(path)
    job = RetouchJob(ph)
    out = job.render_full(Settings(global_intensity=0))
    assert np.array_equal(out, ph.rgb)


@pytest.mark.skipif(not PHOTOS, reason="set RETOUCH_TEST_PHOTOS")
@pytest.mark.parametrize("path", _photos() or ["none"])
def test_no_whitening_and_protection(path):
    if path == "none":
        pytest.skip()
    ph = load_image(path)
    job = RetouchJob(ph)
    if not job.faces:
        pytest.skip("no face")
    out = job.render_full(Settings())
    ls = job.prepare(1.0)
    for fl in ls.faces:
        x0, y0, x1, y1 = fl.box
        m = fl.skin.astype(np.float32)
        if m.sum() < 200:
            continue
        a = rgb_to_lab(ph.rgb[y0:y1, x0:x1])
        b = rgb_to_lab(out[y0:y1, x0:x1])
        w = m / m.sum()
        dL = float(((b[..., 0] - a[..., 0]) * w).sum())
        ha = np.degrees(np.arctan2((a[..., 2] * w).sum(), (a[..., 1] * w).sum()))
        hb = np.degrees(np.arctan2((b[..., 2] * w).sum(), (b[..., 1] * w).sum()))
        assert abs(dL) <= 1.0, f"skin lightness moved by {dL:.2f} L*"
        assert abs(ha - hb) <= 2.0, f"skin hue moved by {ha - hb:.2f} deg"
    # pixels outside every face region are untouched
    untouched = np.ones(ph.rgb.shape[:2], bool)
    for fl in ls.faces:
        x0, y0, x1, y1 = fl.box
        untouched[y0:y1, x0:x1] = False
    assert np.array_equal(out[untouched], ph.rgb[untouched])


RAW_SAMPLE = os.environ.get("RETOUCH_RAW_SAMPLE", "/home/claude/rawtest/sample.NEF")


@pytest.mark.skipif(not os.path.exists(RAW_SAMPLE), reason="no RAW sample")
def test_raw_roundtrip(tmp_path):
    from retouch_lab.engine.io import load_image, save_image, is_raw
    assert is_raw(RAW_SAMPLE)
    ph = load_image(RAW_SAMPLE)
    assert ph.bit_depth == 16 and ph.icc
    out = str(tmp_path / "r.tif")
    save_image(ph, ph.rgb, out, "tiff")
    from PIL import Image
    assert Image.open(out).size == (ph.rgb.shape[1], ph.rgb.shape[0])
