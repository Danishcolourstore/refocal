"""Colour Store Finish: desktop interface (PySide6).

Run:  python -m retouch_lab.app [optional image path]
"""
from __future__ import annotations

import os
import sys
import time
import traceback

import numpy as np
from PySide6.QtCore import QObject, QPointF, QRectF, QRunnable, QSize, Qt, QThreadPool, QTimer, Signal
from PySide6.QtGui import QAction, QBrush, QColor, QIcon, QImage, QKeySequence, QPainter, QPen, QPixmap
from PySide6.QtWidgets import (QApplication, QCheckBox, QFileDialog, QFrame, QGraphicsPixmapItem,
                               QGraphicsScene, QGraphicsView, QHBoxLayout, QLabel, QMainWindow,
                               QMessageBox, QProgressDialog, QPushButton, QScrollArea, QSlider,
                               QVBoxLayout, QWidget, QComboBox, QMenu, QListWidget, QListWidgetItem,
                               QListView, QAbstractItemView)

from .batch import SUFFIX
from .engine import PRESETS, RetouchJob, Settings, load_image, save_image
from .engine.io import to_display_8bit

SUPPORTED = "*.jpg *.jpeg *.png *.tif *.tiff *.arw *.cr2 *.cr3 *.nef *.nrw *.dng *.raf *.orf *.rw2 *.pef *.srw"   # the macOS dialog matches these case-insensitively
OPEN_FILTER = f"Photos ({SUPPORTED});;All files (*)"

STYLE = """
* { font-family: -apple-system, 'SF Pro Text', 'Helvetica Neue', Arial; color: #EDEDED; }
QMainWindow, QWidget#root { background: #0E0E0E; }
QWidget#panel { background: #141414; }
QScrollArea { border: none; background: #141414; }
QLabel#brand { color: #8A8A8A; font-size: 10px; font-weight: 500; letter-spacing: 4px; }
QLabel#title { font-size: 30px; font-weight: 300; letter-spacing: 9px; }
QLabel#group { color: #8A8A8A; font-size: 10px; letter-spacing: 2px; padding-top: 14px; }
QLabel#value { color: #8A8A8A; font-size: 11px; }
QLabel#info { color: #8A8A8A; font-size: 11px; padding: 6px 10px; background: #0A0A0A; }
QPushButton { background: #1E1E1E; border: 1px solid #2A2A2A; padding: 7px 10px; border-radius: 4px; }
QPushButton:hover { border-color: #5A5A5A; }
QPushButton:checked { background: #EDEDED; color: #0E0E0E; }
QListWidget#strip { background: #0A0A0A; border: none; border-top: 1px solid #1E1E1E; color: #8A8A8A; font-size: 10px; }
QListWidget#strip::item { border: 2px solid transparent; border-radius: 3px; padding: 2px; }
QListWidget#strip::item:selected { border: 2px solid #EDEDED; background: transparent; color: #EDEDED; }
QPushButton#ba { font-weight: 600; letter-spacing: 2px; padding: 9px; }
QPushButton#ba:checked { background: #EDEDED; color: #0E0E0E; }
QPushButton#eye { background: transparent; border: 1px solid #3A3A3A; border-radius: 9px; padding: 0; font-size: 9px; color: #EDEDED; }
QPushButton#eye:checked { background: transparent; color: #5A5A5A; border-color: #2A2A2A; }
QPushButton#primary { background: #EDEDED; color: #0E0E0E; font-weight: 600; border: none; }
QPushButton#primary:hover { background: #FFFFFF; }
QPushButton:disabled { color: #555; }
QSlider::groove:horizontal { height: 2px; background: #333; }
QSlider::sub-page:horizontal { background: #BDBDBD; }
QSlider::handle:horizontal { background: #EDEDED; width: 12px; height: 12px; margin: -5px 0; border-radius: 6px; }
QCheckBox { color: #CFCFCF; }
QComboBox { background: #1E1E1E; border: 1px solid #2A2A2A; padding: 5px; border-radius: 4px; }
QGraphicsView { background: #0E0E0E; border: none; }
QScrollBar { background: #0E0E0E; width: 8px; height: 8px; }
QScrollBar::handle { background: #3A3A3A; border-radius: 4px; min-height: 30px; min-width: 30px; }
QScrollBar::add-line, QScrollBar::sub-line { width: 0; height: 0; }
QScrollBar::add-page, QScrollBar::sub-page { background: none; }
"""

SLIDERS = [
    ("SKIN", [("blemish", "Blemishes"), ("ai_skin", "AI skin"), ("smoothing", "Smoothing"),
              ("texture", "Texture  (50 = original)")]),
    ("TONE", [("even_tone", "Even tone"), ("even_colour", "Even colour"), ("dodge_burn", "Dodge & burn")]),
    ("EYES, TEETH & SHINE", [("under_eye", "Dark circles"), ("eyes", "Eye clarity"), ("teeth", "Teeth whitening"),
                             ("shine", "Shine")]),
    ("BODY", [("neck_match", "Match neck to face")]),
]


# ---------------------------------------------------------------- workers
class _Signals(QObject):
    done = Signal(object)
    failed = Signal(str)
    progress = Signal(int, int)
    item = Signal(int, object)


class Worker(QRunnable):
    def __init__(self, fn, *args, **kw):
        super().__init__()
        self.fn, self.args, self.kw = fn, args, kw
        self.signals = _Signals()

    def run(self):
        try:
            self.signals.done.emit(self.fn(*self.args, **self.kw))
        except Exception:
            self.signals.failed.emit(traceback.format_exc())


def np_to_pixmap(rgb8: np.ndarray) -> QPixmap:
    h, w = rgb8.shape[:2]
    img = QImage(rgb8.data, w, h, 3 * w, QImage.Format_RGB888)
    return QPixmap.fromImage(img.copy())


# ---------------------------------------------------------------- viewer
class Viewer(QGraphicsView):
    zoomChanged = Signal(float)
    brushed = Signal(str, float, float, float, bool)   # tool, x, y, radius (image px), stroke start

    def __init__(self):
        super().__init__()
        self.setScene(QGraphicsScene(self))
        self.setRenderHints(QPainter.Antialiasing | QPainter.SmoothPixmapTransform)
        self.setDragMode(QGraphicsView.ScrollHandDrag)
        self.setTransformationAnchor(QGraphicsView.AnchorUnderMouse)
        self.setHorizontalScrollBarPolicy(Qt.ScrollBarAsNeeded)
        self.item = QGraphicsPixmapItem()
        self.item.setTransformationMode(Qt.SmoothTransformation)
        self.scene().addItem(self.item)
        self.full_size = (1, 1)
        self.spot_items = []
        self.split_x = None          # fraction 0..1 when split view is on
        self.before_pix = None
        self.tool = None             # None | "heal" | "protect"
        self.brush_px = 22           # brush radius on screen
        self._last_brush = None
        pen = QPen(QColor(255, 255, 255))
        pen.setCosmetic(True)
        self.cursor_item = self.scene().addEllipse(0, 0, 1, 1, pen, QBrush(Qt.NoBrush))
        self.cursor_item.setZValue(10)
        self.cursor_item.setVisible(False)
        self.setMouseTracking(True)

    def set_tool(self, tool):
        self.tool = tool
        self.setDragMode(QGraphicsView.NoDrag if tool else QGraphicsView.ScrollHandDrag)
        self.cursor_item.setVisible(False)

    def _brush_r(self) -> float:
        return self.brush_px / max(self.zoom(), 1e-6)

    def _update_cursor(self, p):
        r = self._brush_r()
        self.cursor_item.setRect(p.x() - r, p.y() - r, 2 * r, 2 * r)
        self.cursor_item.setVisible(True)

    def set_image(self, pix: QPixmap, full_size: tuple):
        self.full_size = full_size
        self.item.setPixmap(pix)
        self.item.setScale(full_size[0] / max(1, pix.width()))
        self.scene().setSceneRect(QRectF(0, 0, *full_size))

    def zoom(self) -> float:
        return self.transform().m11()

    def fit(self):
        self.fitInView(QRectF(0, 0, *self.full_size), Qt.KeepAspectRatio)
        self.zoomChanged.emit(self.zoom())

    def set_zoom(self, z: float, center: QPointF | None = None):
        c = center or self.mapToScene(self.viewport().rect().center())
        self.resetTransform()
        self.scale(z, z)
        self.centerOn(c)
        self.zoomChanged.emit(self.zoom())

    def wheelEvent(self, e):
        f = 1.25 if e.angleDelta().y() > 0 else 0.8
        z = min(8.0, max(0.02, self.zoom() * f))
        self.scale(z / self.zoom(), z / self.zoom())
        self.zoomChanged.emit(self.zoom())

    def show_spots(self, spots):
        for it in self.spot_items:
            self.scene().removeItem(it)
        self.spot_items = []
        pen = QPen(QColor(0, 255, 120))
        pen.setCosmetic(True)
        for (x, y, r) in spots:
            rr = r + 3
            it = self.scene().addEllipse(x - rr, y - rr, 2 * rr, 2 * rr, pen, QBrush(Qt.NoBrush))
            self.spot_items.append(it)

    def drawForeground(self, painter, rect):
        if getattr(self, "show_before_label", False):
            painter.save()
            painter.resetTransform()
            painter.setPen(Qt.NoPen)
            painter.setBrush(QColor(14, 14, 14, 200))
            painter.drawRoundedRect(QRectF(14, 14, 86, 26), 4, 4)
            painter.setPen(QColor(237, 237, 237))
            f = painter.font()
            f.setPixelSize(11)
            f.setBold(True)
            f.setLetterSpacing(f.SpacingType.AbsoluteSpacing, 2)
            painter.setFont(f)
            painter.drawText(QRectF(14, 14, 86, 26), Qt.AlignCenter, "BEFORE")
            painter.restore()
        if self.split_x is not None and self.before_pix is not None:
            w, h = self.full_size
            x = self.split_x * w
            painter.save()
            painter.setClipRect(QRectF(0, 0, x, h))
            painter.drawPixmap(QRectF(0, 0, w, h), self.before_pix, QRectF(self.before_pix.rect()))
            painter.restore()
            pen = QPen(QColor(237, 237, 237))
            pen.setCosmetic(True)
            pen.setWidth(1)
            painter.setPen(pen)
            painter.drawLine(QPointF(x, 0), QPointF(x, h))

    def mousePressEvent(self, e):
        if self.tool and e.button() == Qt.LeftButton:
            p = self.mapToScene(e.position().toPoint())
            self._last_brush = p
            self.brushed.emit(self.tool, p.x(), p.y(), self._brush_r(), True)
            return
        if self.split_x is not None and e.modifiers() & Qt.AltModifier:
            p = self.mapToScene(e.position().toPoint())
            self.split_x = min(1, max(0, p.x() / self.full_size[0]))
            self.viewport().update()
            return
        super().mousePressEvent(e)

    def mouseMoveEvent(self, e):
        if self.tool:
            p = self.mapToScene(e.position().toPoint())
            self._update_cursor(p)
            if self.tool == "protect" and e.buttons() & Qt.LeftButton and self._last_brush is not None:
                r = self._brush_r()
                if (p - self._last_brush).manhattanLength() > r * 0.6:
                    self._last_brush = p
                    self.brushed.emit(self.tool, p.x(), p.y(), r, False)
            return
        if self.split_x is not None and e.modifiers() & Qt.AltModifier and e.buttons():
            p = self.mapToScene(e.position().toPoint())
            self.split_x = min(1, max(0, p.x() / self.full_size[0]))
            self.viewport().update()
            return
        super().mouseMoveEvent(e)


    def mouseReleaseEvent(self, e):
        if self.tool and e.button() == Qt.LeftButton:
            self._last_brush = None
            self.brushed.emit(self.tool, -1, -1, 0, False)   # stroke end
            return
        super().mouseReleaseEvent(e)

    def leaveEvent(self, e):
        self.cursor_item.setVisible(False)
        super().leaveEvent(e)


# ---------------------------------------------------------------- main window
class MainWindow(QMainWindow):
    def __init__(self):
        super().__init__()
        self.setWindowTitle("Finish — Colour Store")
        self.resize(1500, 950)
        self.setAcceptDrops(True)
        self.pool = QThreadPool.globalInstance()
        self.photo = None
        self.job: RetouchJob | None = None
        self.settings = Settings()
        self.full_ready = False
        self.full_pix = None
        self.preview_rgb = None
        self.showing_before = False
        self._full_token = 0

        root = QWidget(objectName="root")
        lay = QHBoxLayout(root)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setSpacing(0)
        left = QVBoxLayout()
        left.setSpacing(0)
        self.viewer = Viewer()
        self.viewer.zoomChanged.connect(self._zoom_changed)
        self.viewer.brushed.connect(self._brushed)
        self._strokes = []        # undo stack: ("heal"|"protect", count)
        left.addWidget(self.viewer, 1)
        self.strip = QListWidget(objectName="strip")
        self.strip.setViewMode(QListView.IconMode)
        self.strip.setFlow(QListView.LeftToRight)
        self.strip.setWrapping(False)
        self.strip.setMovement(QListView.Static)
        self.strip.setIconSize(QSize(120, 90))
        self.strip.setGridSize(QSize(134, 124))
        self.strip.setFixedHeight(142)
        self.strip.setHorizontalScrollBarPolicy(Qt.ScrollBarAsNeeded)
        self.strip.setVerticalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        self.strip.setSelectionMode(QAbstractItemView.SingleSelection)
        self.strip.setFocusPolicy(Qt.NoFocus)
        self.strip.itemClicked.connect(lambda it: self._strip_open(it.data(Qt.UserRole)))
        self.strip.hide()
        left.addWidget(self.strip)
        self.strip_folder = None
        self.dirty = False         # this photo's edits changed since it was opened
        self.info = QLabel("Drop a photo here, or press ⌘O", objectName="info")
        left.addWidget(self.info)
        lw = QWidget()
        lw.setLayout(left)
        lay.addWidget(lw, 1)
        lay.addWidget(self._build_panel())
        self.setCentralWidget(root)

        self.debounce = QTimer(self, singleShot=True, interval=40)
        self.debounce.timeout.connect(self._render_preview)
        self.full_timer = QTimer(self, singleShot=True, interval=700)
        self.full_timer.timeout.connect(self._render_full_display)
        self._menus()
        QApplication.instance().installEventFilter(self)

    # ---------- UI construction
    def _build_panel(self):
        panel = QWidget(objectName="panel")
        panel.setFixedWidth(330)
        outer = QVBoxLayout(panel)
        outer.setContentsMargins(0, 0, 0, 0)
        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        inner = QWidget(objectName="panel")
        v = QVBoxLayout(inner)
        v.setContentsMargins(20, 20, 20, 20)
        v.setSpacing(6)
        v.addWidget(QLabel("COLOUR STORE", objectName="brand"))
        v.addWidget(QLabel("FINISH", objectName="title"))
        sub = QLabel("Natural portrait retouching", objectName="value")
        v.addWidget(sub)
        v.addSpacing(6)
        row = QHBoxLayout()
        b_open = QPushButton("Open…")
        b_open.clicked.connect(self.open_dialog)
        row.addWidget(b_open)
        self.b_export = QPushButton("Export…", objectName="primary")
        self.b_export.clicked.connect(self.export_dialog)
        self.b_export.setEnabled(False)
        row.addWidget(self.b_export)
        v.addLayout(row)
        self.b_ba = QPushButton("BEFORE  /  AFTER", objectName="ba")
        self.b_ba.setCheckable(True)
        self.b_ba.setToolTip("Tap to see the original, tap again for the retouch. Or hold Space.")
        self.b_ba.toggled.connect(self._before_toggled)
        v.addWidget(self.b_ba)
        self.b_import = QPushButton("Import from Drive · iCloud · card")
        self.import_menu = QMenu(self)
        self.import_menu.aboutToShow.connect(self._fill_import_menu)
        self.b_import.setMenu(self.import_menu)
        v.addWidget(self.b_import)
        self.b_watch = QPushButton("Watch folder (Lightroom)…")
        self.b_watch.setCheckable(True)
        self.b_watch.clicked.connect(self.toggle_watch)
        v.addWidget(self.b_watch)
        self.watch_status = QLabel("", objectName="value")
        self.watch_status.setWordWrap(True)
        self.watch_status.hide()
        v.addWidget(self.watch_status)

        v.addWidget(QLabel("ONE-CLICK", objectName="group"))
        self.preset = QComboBox()
        self.preset.addItems(list(PRESETS.keys()))
        self.preset.currentTextChanged.connect(self.apply_preset)
        v.addWidget(self.preset)
        b_nat = QPushButton("Natural retouch", objectName="primary")
        b_nat.clicked.connect(lambda: (self.preset.setCurrentText("Natural"), self.apply_preset("Natural")))
        v.addWidget(b_nat)
        self.sliders = {}
        self.eyes = {}
        self.off = set()          # features switched off for comparing
        self._add_slider(v, "global_intensity", "Overall intensity")

        for group, items in SLIDERS:
            v.addWidget(QLabel(group, objectName="group"))
            for key, label in items:
                self._add_slider(v, key, label)

        from .engine import abpn
        self.cb_ai = QCheckBox("Use AI" if abpn.available() else "AI not installed")
        self.cb_ai.setChecked(abpn.available())
        self.cb_ai.setEnabled(abpn.available())
        self.settings.use_ai = abpn.available()
        self.cb_ai.toggled.connect(self._ai_changed)
        v.addWidget(self.cb_ai)
        self.cb_moles = QCheckBox("Keep moles and beauty marks")
        self.cb_moles.setChecked(True)
        self.cb_moles.toggled.connect(self._moles_changed)
        v.addWidget(self.cb_moles)

        v.addWidget(QLabel("BRUSHES", objectName="group"))
        row = QHBoxLayout()
        self.b_heal = QPushButton("Heal")
        self.b_heal.setCheckable(True)
        self.b_heal.setToolTip("Click a spot the AI missed (H)")
        self.b_prot = QPushButton("Protect")
        self.b_prot.setCheckable(True)
        self.b_prot.setToolTip("Paint over anything that must stay untouched (P)")
        self.b_heal.toggled.connect(lambda on: self._tool_toggled("heal", on))
        self.b_prot.toggled.connect(lambda on: self._tool_toggled("protect", on))
        row.addWidget(self.b_heal)
        row.addWidget(self.b_prot)
        b_undo = QPushButton("Undo")
        b_undo.clicked.connect(self._undo_brush)
        row.addWidget(b_undo)
        b_clear = QPushButton("Clear")
        b_clear.clicked.connect(self._clear_brush)
        row.addWidget(b_clear)
        v.addLayout(row)
        row = QHBoxLayout()
        row.addWidget(QLabel("Brush size"))
        row.addStretch(1)
        self.brush_val = QLabel("22", objectName="value")
        row.addWidget(self.brush_val)
        v.addLayout(row)
        self.brush_slider = QSlider(Qt.Horizontal)
        self.brush_slider.setRange(4, 120)
        self.brush_slider.setValue(22)
        self.brush_slider.valueChanged.connect(self._brush_size)
        v.addWidget(self.brush_slider)

        v.addWidget(QLabel("VIEW", objectName="group"))
        row = QHBoxLayout()
        for text, fn in (("Fit", self.viewer.fit), ("100%", lambda: self.viewer.set_zoom(1.0)),
                         ("200%", lambda: self.viewer.set_zoom(2.0))):
            b = QPushButton(text)
            b.clicked.connect(fn)
            row.addWidget(b)
        v.addLayout(row)
        row = QHBoxLayout()
        self.b_split = QPushButton("Split view")
        self.b_split.setCheckable(True)
        self.b_split.toggled.connect(self._toggle_split)
        row.addWidget(self.b_split)
        v.addLayout(row)
        self.cb_mask = QCheckBox("Show skin mask")
        self.cb_mask.toggled.connect(lambda _: self._refresh())
        v.addWidget(self.cb_mask)
        self.cb_spots = QCheckBox("Show detected blemishes")
        self.cb_spots.toggled.connect(lambda _: self._update_spots())
        v.addWidget(self.cb_spots)
        tip = QLabel("Hold Space to compare. ON/OFF next to a feature turns only that one off. In split view, Option-drag moves the divider.\n"
                     "Export always keeps the original pixel size, colour profile and EXIF.", objectName="value")
        tip.setWordWrap(True)
        v.addWidget(tip)
        v.addStretch(1)
        scroll.setWidget(inner)
        outer.addWidget(scroll)
        return panel

    def _add_slider(self, v, key, label):
        row = QHBoxLayout()
        lab = QLabel(label)
        val = QLabel(str(int(getattr(self.settings, key))), objectName="value")
        if key != "global_intensity":
            eye = QPushButton("ON", objectName="eye")
            eye.setCheckable(True)
            eye.setFixedSize(30, 18)
            eye.setToolTip("Turn only this feature off and on, to see what it does")
            eye.toggled.connect(lambda off, k=key, b=eye, l=lab: self._feature_off(k, off, b, l))
            row.addWidget(eye)
            self.eyes[key] = eye
        row.addWidget(lab)
        row.addStretch(1)
        row.addWidget(val)
        v.addLayout(row)
        s = QSlider(Qt.Horizontal)
        s.setRange(0, 100)
        s.setValue(int(getattr(self.settings, key)))
        s.valueChanged.connect(lambda x, k=key, l=val: self._slider(k, x, l))
        s.sliderReleased.connect(self._schedule_full)
        v.addWidget(s)
        self.sliders[key] = (s, val)

    def _menus(self):
        m = self.menuBar().addMenu("File")
        for text, key, fn in (("Open…", QKeySequence.Open, self.open_dialog),
                              ("Export…", QKeySequence("Ctrl+E"), self.export_dialog),
                              ("Batch retouch a folder…", QKeySequence("Ctrl+B"), self.batch_dialog),
                              ("Watch a folder (Lightroom)…", QKeySequence("Ctrl+Shift+W"),
                               lambda: (self.b_watch.setChecked(not self.b_watch.isChecked()), self.toggle_watch()))):
            a = QAction(text, self)
            a.setShortcut(key)
            a.triggered.connect(fn)
            m.addAction(a)
        sub = m.addMenu("Import from")
        sub.aboutToShow.connect(lambda: self._fill_import_menu(sub))
        for text, key, fn in (("Fit", "F", self.viewer.fit), ("100%", "1", lambda: self.viewer.set_zoom(1.0))):
            a = QAction(text, self)
            a.setShortcut(QKeySequence(key))
            a.triggered.connect(fn)
            self.addAction(a)

    # ---------- events
    def keyPressEvent(self, e):
        if e.key() == Qt.Key_H:
            self.b_heal.toggle()
        elif e.key() == Qt.Key_P:
            self.b_prot.toggle()
        elif e.key() == Qt.Key_Escape:
            self.b_heal.setChecked(False)
            self.b_prot.setChecked(False)
        if e.key() == Qt.Key_Backslash and not e.isAutoRepeat():
            self._show_before(True)
        super().keyPressEvent(e)

    def eventFilter(self, obj, e):
        """Space anywhere in the app: hold to see the original, let go to see the retouch."""
        from PySide6.QtCore import QEvent
        if (e.type() == QEvent.KeyPress and e.key() in (Qt.Key_Left, Qt.Key_Right) and self.isActiveWindow()
                and not isinstance(QApplication.focusWidget(), QSlider)):
            self._strip_step(-1 if e.key() == Qt.Key_Left else 1)
            return True
        if e.type() in (QEvent.KeyPress, QEvent.KeyRelease) and e.key() == Qt.Key_Space:
            if self.isActiveWindow():
                if not e.isAutoRepeat():
                    self._show_before(e.type() == QEvent.KeyPress or self.b_ba.isChecked())
                return True
        return super().eventFilter(obj, e)

    def keyReleaseEvent(self, e):
        if e.key() == Qt.Key_Backslash and not e.isAutoRepeat():
            self._show_before(self.b_ba.isChecked())
        super().keyReleaseEvent(e)

    def dragEnterEvent(self, e):
        if e.mimeData().hasUrls():
            e.acceptProposedAction()

    def dropEvent(self, e):
        urls = e.mimeData().urls()
        if urls:
            self.open_path(urls[0].toLocalFile())

    # ---------- open / analyse
    def open_dialog(self, start: str | None = None):
        from PySide6.QtCore import QSettings
        qs = QSettings("ColourStore", "RetouchLab")
        start = start or qs.value("lastDir", os.path.expanduser("~/Pictures"))
        p, _ = QFileDialog.getOpenFileName(self, "Open photo", start, OPEN_FILTER)
        if p:
            qs.setValue("lastDir", os.path.dirname(p))
            self.open_path(p)

    def open_path(self, path):
        self._save_current()
        self._fill_strip(path)
        self.info.setText(f"Opening {os.path.basename(path)} …")
        self.b_export.setEnabled(False)
        self.settings.heals, self.settings.protects = [], []
        self._strokes = []
        self.full_ready = False
        self.full_pix = None
        self._full_token += 1

        def work():
            t = time.time()
            ph = load_image(path)
            job = RetouchJob(ph)
            job.prepare(job.preview_scale, self.settings.keep_moles)
            before = to_display_8bit(job.base(job.preview_scale), ph.icc)
            return ph, job, before, time.time() - t

        w = Worker(work)
        w.signals.done.connect(self._opened)
        w.signals.failed.connect(self._error)
        self.pool.start(w)

    def _opened(self, res):
        self.photo, self.job, before, secs = res
        self.before_pix = np_to_pixmap(before)
        self.viewer.before_pix = self.before_pix
        self.b_export.setEnabled(True)
        self._restore_edit(self.photo.path)
        self._render_preview()
        self.viewer.fit()
        ph = self.photo
        nf = len(self.job.faces)
        self.base_info = (f"{os.path.basename(ph.path)}   ·   {ph.size[0]} × {ph.size[1]} px  "
                          f"({ph.megapixels:.1f} MP, {ph.bit_depth}-bit)   ·   {ph.profile_name()}   ·   "
                          f"{nf} face{'s' if nf != 1 else ''}")
        self.info.setText(self.base_info + f"   ·   preview {secs:.1f}s   ·   preparing full resolution…")
        if nf == 0:
            self.info.setText(self.base_info + "   ·   no faces found — nothing to retouch")
        self._prepare_full()

    def _prepare_full(self):
        token = self._full_token
        job = self.job

        def work():
            t = time.time()
            job.prepare(1.0, self.settings.keep_moles)
            return token, time.time() - t

        w = Worker(work)
        w.signals.done.connect(self._full_prepared)
        w.signals.failed.connect(self._error)
        self.pool.start(w)

    def _full_prepared(self, res):
        token, secs = res
        if token != self._full_token:
            return
        self.full_ready = True
        self.full_secs = secs
        self._render_full_display()

    # ---------- rendering
    def _effective(self) -> Settings:
        """The sliders as set, with any feature switched off by its ON/OFF button at zero."""
        s = self.settings.copy()
        for k in self.off:
            setattr(s, k, 50.0 if k == "texture" else 0.0)
        return s

    def _feature_off(self, key, off, button, label):
        if not getattr(self, "_restoring", False):
            self.dirty = True
        if off:
            self.off.add(key)
        else:
            self.off.discard(key)
        button.setText("OFF" if off else "ON")
        label.setStyleSheet("color: #5A5A5A;" if off else "")
        self.sliders[key][0].setEnabled(not off)
        self.full_pix = None
        self._render_preview()

    def _slider(self, key, value, label):
        self.dirty = True
        setattr(self.settings, key, float(value))
        label.setText(str(value))
        self.full_pix = None          # show the live preview while dragging
        self.debounce.start()

    def apply_preset(self, name):
        self.dirty = True
        p = PRESETS[name]
        keep, ai = self.settings.keep_moles, self.settings.use_ai
        heals, prots = self.settings.heals, self.settings.protects
        self.settings = p.copy()
        self.settings.keep_moles, self.settings.use_ai = keep, ai
        self.settings.heals, self.settings.protects = heals, prots
        for key, (s, lab) in self.sliders.items():
            s.blockSignals(True)
            s.setValue(int(getattr(self.settings, key)))
            s.blockSignals(False)
            lab.setText(str(int(getattr(self.settings, key))))
        # a one-click look means every feature on: clear any ON/OFF comparisons
        self._restoring = True
        for eye in self.eyes.values():
            eye.setChecked(False)
        self._restoring = False
        self.off.clear()
        if self.b_ba.isChecked():
            self.b_ba.setChecked(False)          # show the result, not the original
        self._render_preview()
        self._schedule_full()
        if self.job:
            self.info.setText(self.base_info + f"   ·   {name} applied — tap BEFORE / AFTER to compare")

    def _ai_changed(self, on):
        self.settings.use_ai = on
        self.full_pix = None
        self._render_preview()

    def _moles_changed(self, on):
        self.settings.keep_moles = on
        if self.job:
            self.full_ready = False
            self.full_pix = None
            self._full_token += 1
            self.job.prepare(self.job.preview_scale, on)
            self._render_preview()
            self._prepare_full()

    # ---------- brushes
    def _tool_toggled(self, tool, on):
        other = self.b_prot if tool == "heal" else self.b_heal
        if on:
            other.blockSignals(True)
            other.setChecked(False)
            other.blockSignals(False)
            self.viewer.set_tool(tool)
        elif self.viewer.tool == tool:
            self.viewer.set_tool(None)

    def _brush_size(self, v):
        self.viewer.brush_px = v
        self.brush_val.setText(str(v))

    def _brushed(self, tool, x, y, r, start):
        if not self.job:
            return
        self.dirty = True
        if x < 0:                                  # stroke finished
            self.full_pix = None
            self._render_preview()
            return
        lst = self.settings.heals if tool == "heal" else self.settings.protects
        lst.append([float(x), float(y), float(r)])
        if start:
            self._strokes.append([tool, 1])
        elif self._strokes:
            self._strokes[-1][1] += 1
        if tool == "heal":
            self.full_pix = None
            self._render_preview()

    def _undo_brush(self):
        if not self._strokes:
            return
        tool, n = self._strokes.pop()
        lst = self.settings.heals if tool == "heal" else self.settings.protects
        del lst[-n:]
        self.full_pix = None
        self._render_preview()

    def _clear_brush(self):
        self.settings.heals.clear()
        self.settings.protects.clear()
        self._strokes.clear()
        self.full_pix = None
        self._render_preview()

    def _render_preview(self):
        if not self.job:
            return
        s = self.job.preview_scale
        self.preview_rgb = self.job.render(self._effective(), s)
        self._refresh()
        self._update_spots()
        if self.full_ready:
            self._schedule_full()

    def _schedule_full(self):
        if self.full_ready:
            self.full_timer.start()

    def _render_full_display(self):
        if not (self.job and self.full_ready):
            return
        token = self._full_token
        settings = self._effective()
        job, icc = self.job, self.photo.icc

        def work():
            out = job.render(settings, 1.0)
            return token, to_display_8bit(out, icc)

        w = Worker(work)
        w.signals.done.connect(self._full_displayed)
        w.signals.failed.connect(self._error)
        self.pool.start(w)

    def _full_displayed(self, res):
        token, rgb8 = res
        if token != self._full_token:
            return
        self.full_pix = np_to_pixmap(rgb8)
        self.info.setText(self.base_info + f"   ·   full resolution ready ({self.full_secs:.1f}s)")
        self._refresh()

    def _refresh(self):
        if not self.job:
            return
        if self.showing_before:
            self.viewer.set_image(self.before_pix, self.photo.size)
            return
        if self.cb_mask.isChecked():
            s = self.job.preview_scale
            base = self.job.base(s)
            m = self.job.overlay(s, self.settings.keep_moles)[..., None]
            vis = base * 0.35 + np.concatenate([m, m * 0.15, m * 0.15], axis=2) * 0.65 * (m > 0) + \
                base * 0.65 * (m == 0)
            self.viewer.set_image(np_to_pixmap(to_display_8bit(vis, None)), self.photo.size)
            return
        use_full = self.full_pix is not None and self.viewer.zoom() * self.photo.size[0] > \
            self.before_pix.width() * 1.05
        if use_full:
            self.viewer.set_image(self.full_pix, self.photo.size)
        else:
            self.viewer.set_image(np_to_pixmap(to_display_8bit(self.preview_rgb, self.photo.icc)), self.photo.size)
        self.viewer.viewport().update()

    def _zoom_changed(self, z):
        if self.job:
            self._refresh()

    def _update_spots(self):
        if self.job and self.cb_spots.isChecked():
            s = self.job.preview_scale
            spots = [(x / s, y / s, r / s) for (x, y, r) in self.job.spots(s, self.settings.keep_moles)]
            self.viewer.show_spots(spots)
        else:
            self.viewer.show_spots([])

    def _before_toggled(self, on):
        self.b_ba.setText("BEFORE  ·  tap for after" if on else "BEFORE  /  AFTER")
        self._show_before(on)

    def _show_before(self, on):
        self.showing_before = on
        self.viewer.show_before_label = on
        self._refresh()
        self.viewer.viewport().update()

    def _toggle_split(self, on):
        self.viewer.split_x = 0.5 if on else None
        self.viewer.viewport().update()

    # ---------- export
    def export_dialog(self):
        if not self.job:
            return
        base = os.path.splitext(os.path.basename(self.photo.path))[0]
        default_ext = "tif" if self.photo.bit_depth == 16 else "jpg"
        path, filt = QFileDialog.getSaveFileName(
            self, "Export retouched photo", os.path.join(os.path.dirname(self.photo.path), f"{base}{SUFFIX}.{default_ext}"),
            "JPEG, quality 95 (*.jpg);;16-bit TIFF (*.tif)")
        if not path:
            return
        fmt = "tiff" if path.lower().endswith((".tif", ".tiff")) or "TIFF" in filt else "jpeg"
        if fmt == "tiff" and not path.lower().endswith((".tif", ".tiff")):
            path += ".tif"
        if fmt == "jpeg" and not path.lower().endswith((".jpg", ".jpeg")):
            path += ".jpg"
        settings = self._effective()
        job, photo = self.job, self.photo
        self.info.setText(self.base_info + "   ·   exporting at full resolution…")

        def work():
            out = job.render_full(settings)
            save_image(photo, out, path, fmt)
            with open(os.path.splitext(path)[0] + ".retouch.json", "w") as f:
                f.write(settings.to_json())
            return path

        w = Worker(work)
        self.dirty = True
        self._save_current()
        w.signals.done.connect(lambda p: self.info.setText(
            self.base_info + f"   ·   exported {os.path.basename(p)} at {photo.size[0]} × {photo.size[1]} px"))
        w.signals.failed.connect(self._error)
        self.pool.start(w)

    def batch_dialog(self):
        src = QFileDialog.getExistingDirectory(self, "Folder of photos to retouch", self._start_dir())
        if not src:
            return
        dst = QFileDialog.getExistingDirectory(self, "Save retouched photos to")
        if not dst:
            return
        from .batch import list_images, process_one
        files = list_images(src)
        if not files:
            QMessageBox.information(self, "Batch", "No JPEG, PNG, TIFF or RAW files in that folder.")
            return
        settings = self._batch_settings()
        dlg = QProgressDialog("Retouching…", "Cancel", 0, len(files), self)
        dlg.setWindowModality(Qt.WindowModal)
        dlg.setMinimumDuration(0)
        state = {"cancel": False}
        dlg.canceled.connect(lambda: state.update(cancel=True))

        def work(signals=None):
            done = 0
            for i, f in enumerate(files):
                if state["cancel"]:
                    break
                process_one(f, dst, settings)
                done += 1
                w.signals.progress.emit(i + 1, len(files))
            return done

        w = Worker(work)
        w.signals.progress.connect(lambda i, n: dlg.setValue(i))
        w.signals.done.connect(lambda n: (dlg.close(), QMessageBox.information(
            self, "Batch finished", f"{n} photos saved to\n{dst}")))
        w.signals.failed.connect(lambda e: (dlg.close(), self._error(e)))
        self.pool.start(w)

    def _batch_settings(self) -> Settings:
        """Current sliders for other photos: manual heal/protect strokes belong to this photo only."""
        s = self._effective()
        s.heals, s.protects = [], []
        return s

    # ---------- filmstrip: every photo of the folder, edited ones marked
    def _fill_strip(self, path):
        from .library import folder_photos, is_edited
        folder = os.path.dirname(os.path.abspath(path))
        if folder != self.strip_folder:
            self.strip_folder = folder
            self.strip.clear()
            photos = folder_photos(folder)
            ph_icon = QPixmap(120, 90)
            ph_icon.fill(QColor("#1A1A1A"))
            for p in photos:
                it = QListWidgetItem(QIcon(ph_icon), self._strip_label(p, is_edited(p)))
                it.setData(Qt.UserRole, p)
                it.setToolTip(os.path.basename(p))
                self.strip.addItem(it)
            self.strip.setVisible(len(photos) > 1)
            self._load_thumbs(photos)
        for i in range(self.strip.count()):
            if os.path.abspath(self.strip.item(i).data(Qt.UserRole)) == os.path.abspath(path):
                self.strip.setCurrentRow(i)
                self.strip.scrollToItem(self.strip.item(i))
                break

    @staticmethod
    def _strip_label(path, edited):
        name = os.path.splitext(os.path.basename(path))[0]
        name = name if len(name) <= 14 else name[:13] + "…"
        return ("✓ " if edited else "") + name

    def _load_thumbs(self, photos):
        from .library import make_thumb
        token = object()
        self._thumb_token = token

        def work():
            for i, p in enumerate(photos):
                if self._thumb_token is not token:
                    return None
                rgb = make_thumb(p)
                if rgb is not None:
                    w.signals.item.emit(i, (p, rgb))
            return None

        w = Worker(work)
        w.signals.item.connect(self._thumb_ready)
        self.pool.start(w)

    def _thumb_ready(self, i, payload):
        p, rgb = payload
        if i < self.strip.count() and self.strip.item(i).data(Qt.UserRole) == p:
            self.strip.item(i).setIcon(QIcon(np_to_pixmap(rgb)))

    def _strip_open(self, path):
        if path and (self.photo is None or os.path.abspath(path) != os.path.abspath(self.photo.path)):
            self.open_path(path)

    def _strip_step(self, step):
        n = self.strip.count()
        if n < 2:
            return
        i = max(0, min(n - 1, self.strip.currentRow() + step))
        if i != self.strip.currentRow():
            self._strip_open(self.strip.item(i).data(Qt.UserRole))

    def _save_current(self):
        """Remember the open photo's sliders, ON/OFF switches and brush strokes, with an
        edited thumbnail for the filmstrip. Only photos you actually changed get saved."""
        if not (self.photo and self.job and self.dirty):
            return
        from .library import save_edit
        thumb = None
        if self.preview_rgb is not None:
            thumb = to_display_8bit(self.preview_rgb, self.photo.icc)
        try:
            save_edit(self.photo.path, self.settings, self.off, thumb)
        except OSError:
            return
        self.dirty = False
        for i in range(self.strip.count()):
            it = self.strip.item(i)
            if os.path.abspath(it.data(Qt.UserRole)) == os.path.abspath(self.photo.path):
                it.setText(self._strip_label(self.photo.path, True))
                if thumb is not None:
                    from PIL import Image
                    im = Image.fromarray(thumb)
                    im.thumbnail((240, 240))
                    it.setIcon(QIcon(np_to_pixmap(np.ascontiguousarray(np.asarray(im)))))

    def _restore_edit(self, path):
        """Bring back the sliders, switches and strokes saved for this photo, if any."""
        from .library import load_edit
        self.dirty = False
        saved = load_edit(path)
        if not saved:
            return
        s, off = saved
        s.use_ai, s.keep_moles = self.settings.use_ai, self.settings.keep_moles   # app-wide switches stay
        self._restoring = True
        try:
            self.settings = s
            for key, (sl, lab) in self.sliders.items():
                sl.blockSignals(True)
                sl.setValue(int(getattr(s, key)))
                sl.blockSignals(False)
                lab.setText(str(int(getattr(s, key))))
            for key, eye in self.eyes.items():
                eye.setChecked(key in off)
            self.off = set(k for k in off if k in self.eyes)
            self._strokes = [["heal", len(s.heals)]] if s.heals else []
            if s.protects:
                self._strokes.append(["protect", len(s.protects)])
        finally:
            self._restoring = False
        self.dirty = False

    # ---------- import from Google Drive, iCloud, Dropbox, cards
    def _fill_import_menu(self, menu=None):
        from .sources import import_locations
        menu = menu or self.import_menu
        menu.clear()
        locs = import_locations()
        if not any(l.startswith("Google Drive") for l, _ in locs):
            a = menu.addAction("Google Drive — install Google Drive for desktop to use it here")
            a.setEnabled(False)
        for label, path in locs:
            menu.addAction(label).triggered.connect(lambda _=False, p=path: self.open_dialog(p))
        menu.addSeparator()
        menu.addAction("Batch a cloud or card folder…").triggered.connect(self.batch_dialog)

    def _start_dir(self) -> str:
        from PySide6.QtCore import QSettings
        return QSettings("ColourStore", "RetouchLab").value("lastDir", os.path.expanduser("~/Pictures"))

    # ---------- watch folder (Lightroom)
    def toggle_watch(self):
        from .watch import FolderWatcher
        if getattr(self, "watcher", None) and self.watcher.running:
            self.watcher.stop()
            self.b_watch.setChecked(False)
            self.b_watch.setText("Watch folder (Lightroom)…")
            self.watch_status.setText(f"Stopped. {self.watcher.done} photos retouched.")
            return
        src = QFileDialog.getExistingDirectory(self, "Folder to watch: a Lightroom export folder, or a Google Drive folder", self._start_dir())
        if not src:
            self.b_watch.setChecked(False)
            return
        dst = QFileDialog.getExistingDirectory(self, "Save retouched photos to")
        if not dst:
            self.b_watch.setChecked(False)
            return
        self.watcher = FolderWatcher(src, dst, self._batch_settings).start()
        self.b_watch.setChecked(True)
        self.b_watch.setText("Stop watching")
        self.watch_status.show()
        self._watch_paths = (src, dst)
        if not hasattr(self, "_watch_timer"):
            self._watch_timer = QTimer(self, interval=1000)
            self._watch_timer.timeout.connect(self._watch_tick)
        self._watch_timer.start()
        self._watch_tick()

    def _watch_tick(self):
        w = getattr(self, "watcher", None)
        if not w:
            return
        if not w.running:
            self._watch_timer.stop()
            return
        src, dst = self._watch_paths
        now = f"   Working on {w.current}" if w.current else "   Waiting for new photos…"
        fail = f"   {w.failed} failed." if w.failed else ""
        self.watch_status.setText(f"Watching {os.path.basename(src)} → {os.path.basename(dst)}\n"
                                  f"{w.done} retouched.{fail}{now}")

    def closeEvent(self, e):
        self._save_current()
        if getattr(self, "watcher", None):
            self.watcher.stop()
        super().closeEvent(e)

    def _error(self, msg):
        self.info.setText("Something went wrong — details in the message box.")
        QMessageBox.critical(self, "Colour Store Finish", msg[-3000:])


class _App(QApplication):
    def __init__(self, argv):
        super().__init__(argv)
        self.window = None

    def event(self, e):
        from PySide6.QtCore import QEvent
        if e.type() == QEvent.FileOpen and self.window is not None:
            self.window.open_path(e.file())
            return True
        return super().event(e)


def main():
    app = _App(["Colour Store Finish"] + sys.argv[1:])   # name shown in the macOS menu ("Quit Colour Store Finish")
    app.setApplicationName("Colour Store Finish")
    app.setApplicationDisplayName("Colour Store Finish")
    icon = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "assets", "icon.png")
    if os.path.isfile(icon):
        from PySide6.QtGui import QIcon
        app.setWindowIcon(QIcon(icon))
    app.setStyleSheet(STYLE)
    w = MainWindow()
    app.window = w
    app.aboutToQuit.connect(w._save_current)      # never lose the open photo's edits on Quit
    w.show()
    if len(sys.argv) > 1 and os.path.isfile(sys.argv[1]):
        w.open_path(sys.argv[1])
    sys.exit(app.exec())


if __name__ == "__main__":
    main()
