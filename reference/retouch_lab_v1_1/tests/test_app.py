"""App window smoke tests (run without a screen: QT_QPA_PLATFORM=offscreen).

Open a photo, apply each preset, export JPEG and TIFF, batch and watch-folder settings."""
import os
import shutil
import time

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
PHOTOS = os.environ.get("RETOUCH_TEST_PHOTOS", "")


def _photo():
    if not os.path.isdir(PHOTOS):
        return None
    for f in sorted(os.listdir(PHOTOS)):
        if f.lower().endswith((".jpg", ".jpeg")):
            return os.path.join(PHOTOS, f)
    return None


@pytest.fixture(scope="module")
def app():
    from PySide6.QtWidgets import QApplication
    a = QApplication.instance() or QApplication(["Colour Store Finish"])
    yield a


def _wait(app, cond, timeout=120):
    t = time.time()
    while not cond():
        app.processEvents()
        time.sleep(0.05)
        if time.time() - t > timeout:
            raise TimeoutError("app did not finish in time")


@pytest.mark.skipif(_photo() is None, reason="no test photos")
def test_open_presets_export(app, tmp_path):
    from PIL import Image

    from retouch_lab.app import MainWindow
    from retouch_lab.engine import PRESETS, save_image
    w = MainWindow()
    w.show()
    src = shutil.copy(_photo(), tmp_path / "in.jpg")
    w.open_path(str(src))
    _wait(app, lambda: w.job is not None and w.b_export.isEnabled())
    for name in PRESETS:
        w.apply_preset(name)
        app.processEvents()
        assert w.settings.global_intensity >= 0
    # export at full size (same path the Export button uses, without the file dialog)
    out = w.job.render_full(w.settings.copy())
    for fmt, ext in (("jpeg", "jpg"), ("tiff", "tif")):
        p = str(tmp_path / f"out.{ext}")
        save_image(w.photo, out, p, fmt)
        assert Image.open(p).size == w.photo.size
    w.close()


@pytest.mark.skipif(_photo() is None, reason="no test photos")
def test_batch_settings_drop_manual_strokes(app):
    from retouch_lab.app import MainWindow
    w = MainWindow()
    w.settings.heals = [(10.0, 10.0, 5.0)]
    w.settings.protects = [(10.0, 10.0, 5.0)]
    s = w._batch_settings()
    assert s.heals == [] and s.protects == []          # strokes belong to one photo only
    assert w.settings.heals                             # the open photo keeps its own
    w.close()


@pytest.mark.skipif(_photo() is None, reason="no test photos")
def test_watch_folder(tmp_path):
    from retouch_lab.engine import Settings
    from retouch_lab.watch import FolderWatcher
    src, dst = tmp_path / "in", tmp_path / "out"
    src.mkdir()
    w = FolderWatcher(str(src), str(dst), Settings, poll=0.5).start()
    shutil.copy(_photo(), src / "a.jpg")
    t = time.time()
    while not (dst / "a_CSF.jpg").exists():
        time.sleep(0.3)
        assert time.time() - t < 120, "watch folder did not process the photo"
    time.sleep(2)
    w.stop()
    assert w.done == 1 and w.failed == 0
    assert not (dst / "a_CSF_CSF.jpg").exists()
