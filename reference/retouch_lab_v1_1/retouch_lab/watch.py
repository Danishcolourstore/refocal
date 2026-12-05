"""Watch folder: every new photo that lands in a folder is retouched automatically.

Made for Lightroom: export to the watched folder (or point a Lightroom export preset at it),
and the retouched copies appear in the output folder as <name>_CSF.jpg / .tif.

    python -m retouch_lab.watch IN_FOLDER OUT_FOLDER [--preset Natural]
"""
from __future__ import annotations

import argparse
import os
import threading
import time
import traceback

from .batch import EXTS, OUR_SUFFIXES, process_one
from .engine import PRESETS, Settings


def _out_exists(path: str, out_dir: str) -> bool:
    base = os.path.splitext(os.path.basename(path))[0]
    return any(os.path.exists(os.path.join(out_dir, f"{base}{sfx}.{e}"))
               for sfx in OUR_SUFFIXES for e in ("jpg", "tif"))


class FolderWatcher:
    """Polls a folder; a file is processed once its size has stopped changing (export finished)."""

    def __init__(self, in_dir: str, out_dir: str, get_settings, poll: float = 2.0, on_event=None):
        self.in_dir, self.out_dir = in_dir, out_dir
        self.get_settings = get_settings          # callable -> Settings (so slider changes apply)
        self.poll = poll
        self.on_event = on_event or (lambda kind, msg: None)
        self.done = 0
        self.failed = 0
        self.current = ""
        self._stop = threading.Event()
        self._sizes: dict[str, tuple] = {}
        self._handled: set[str] = set()
        self._thread = threading.Thread(target=self._loop, daemon=True)

    def start(self):
        os.makedirs(self.out_dir, exist_ok=True)
        self._thread.start()
        return self

    def stop(self):
        self._stop.set()

    @property
    def running(self) -> bool:
        return self._thread.is_alive() and not self._stop.is_set()

    def _candidates(self):
        try:
            names = os.listdir(self.in_dir)
        except OSError:
            return []
        out = []
        for n in sorted(names):
            if n.startswith(".") or not n.lower().endswith(EXTS):
                continue
            if os.path.splitext(n)[0].endswith(OUR_SUFFIXES):
                continue                               # never retouch our own output
            out.append(os.path.join(self.in_dir, n))
        return out

    def _loop(self):
        while not self._stop.is_set():
            for p in self._candidates():
                if self._stop.is_set():
                    break
                if p in self._handled or _out_exists(p, self.out_dir):
                    self._handled.add(p)
                    continue
                try:
                    st = os.stat(p)
                except OSError:
                    continue
                sig = (st.st_size, st.st_mtime)
                if self._sizes.get(p) != sig or st.st_size == 0:
                    self._sizes[p] = sig                # still being written: check next round
                    continue
                self.current = os.path.basename(p)
                self.on_event("start", self.current)
                try:
                    dst = process_one(p, self.out_dir, self.get_settings())
                    self.done += 1
                    self.on_event("done", os.path.basename(dst))
                except Exception:
                    self.failed += 1
                    self.on_event("error", f"{self.current}: {traceback.format_exc(limit=1)}")
                self._handled.add(p)
                self.current = ""
            self._stop.wait(self.poll)


def main():
    ap = argparse.ArgumentParser(description="Colour Store Finish watch folder")
    ap.add_argument("input")
    ap.add_argument("output")
    ap.add_argument("--preset", default="Natural", choices=list(PRESETS))
    a = ap.parse_args()
    s: Settings = PRESETS[a.preset]
    w = FolderWatcher(a.input, a.output, lambda: s,
                      on_event=lambda k, m: print(f"[{time.strftime('%H:%M:%S')}] {k}: {m}", flush=True))
    w.start()
    print(f"Watching {a.input} -> {a.output}  (Ctrl+C to stop)", flush=True)
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        w.stop()


if __name__ == "__main__":
    main()
