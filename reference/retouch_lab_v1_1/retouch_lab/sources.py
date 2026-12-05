"""Places to import photos from: cloud drives synced to the Mac, memory cards, Downloads.

Google Drive, Dropbox and OneDrive (via their desktop apps) and iCloud Drive appear as normal
folders on macOS, so Finish opens them like any folder. Files kept "online only" download
automatically when opened. No sign-in or API keys needed."""
from __future__ import annotations

import glob
import os

SKIP_VOLUMES = {"Macintosh HD", "Macintosh HD - Data", "Recovery", "Preboot", "VM", "Update", "com.apple.TimeMachine.localsnapshots"}


def _first(*cands):
    for c in cands:
        if c and os.path.isdir(c):
            return c
    return None


def import_locations(home: str | None = None, volumes: str = "/Volumes") -> list[tuple[str, str]]:
    """[(label, folder)] for every import place found on this Mac, best first."""
    home = home or os.path.expanduser("~")
    cs = os.path.join(home, "Library", "CloudStorage")
    out: list[tuple[str, str]] = []

    for root in sorted(glob.glob(os.path.join(cs, "GoogleDrive-*"))):
        account = os.path.basename(root)[len("GoogleDrive-"):]
        my = _first(os.path.join(root, "My Drive"), os.path.join(root, "Mein Ablage"), root)
        out.append((f"Google Drive — {account}", my))
        shared = os.path.join(root, "Shared drives")
        if os.path.isdir(shared):
            out.append((f"Google Drive shared drives — {account}", shared))
    legacy = os.path.join(home, "Google Drive")
    if not any(l.startswith("Google Drive") for l, _ in out) and os.path.isdir(legacy):
        out.append(("Google Drive", legacy))

    icloud = os.path.join(home, "Library", "Mobile Documents", "com~apple~CloudDocs")
    if os.path.isdir(icloud):
        out.append(("iCloud Drive", icloud))

    for root in sorted(glob.glob(os.path.join(cs, "Dropbox*"))) or ([os.path.join(home, "Dropbox")]
                                                                     if os.path.isdir(os.path.join(home, "Dropbox")) else []):
        out.append(("Dropbox", root))
    for root in sorted(glob.glob(os.path.join(cs, "OneDrive*"))):
        out.append(("OneDrive" + (" — " + os.path.basename(root)[9:] if len(os.path.basename(root)) > 9 else ""), root))

    if os.path.isdir(volumes):
        for v in sorted(os.listdir(volumes)):
            p = os.path.join(volumes, v)
            if v in SKIP_VOLUMES or v.startswith(".") or not os.path.isdir(p) or os.path.islink(p):
                continue
            dcim = os.path.join(p, "DCIM")
            out.append((f"Card / drive — {v}", dcim if os.path.isdir(dcim) else p))

    for label, sub in (("Downloads", "Downloads"), ("Pictures", "Pictures"), ("Desktop", "Desktop")):
        p = os.path.join(home, sub)
        if os.path.isdir(p):
            out.append((label, p))
    return out
