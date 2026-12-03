"""Fetch pinned model bytes and execute real CPU inference before APK packaging.
Synthetic numeric input verifies execution, not aesthetic quality."""
import gzip
import hashlib
from pathlib import Path
import urllib.request
import numpy as np
from ai_edge_litert.interpreter import Interpreter

ROOT = Path(__file__).resolve().parents[2]
DEST = ROOT / "app/android/app/src/main/assets/grains"
DEST.mkdir(parents=True, exist_ok=True)
BASE = "https://huggingface.co/ellyxeo/skin-retouch-gpu/resolve/main/"
with urllib.request.urlopen(BASE + "skin-smooth-512-gpu.tflite.gz", timeout=120) as r:
    packed = r.read()
data = gzip.decompress(packed)
assert hashlib.sha256(data).hexdigest() == "c50b14b594f5136bccbf35ff11ea20c075f681ad4d088ecbc24466cdab52b043"
path = DEST / "skin-smooth-512-gpu.tflite"
path.write_bytes(data)
with urllib.request.urlopen(BASE + "LICENSE", timeout=30) as r:
    (DEST / "ABPN-LICENSE.txt").write_bytes(r.read())
(DEST / "ABPN-NOTICE.txt").write_text("Alibaba DAMO Academy pretrained ABPN skin retouching; mobile conversion ellyxeo/skin-retouch-gpu. Source: " + BASE + "\nExperimental use.\n")
model = Interpreter(model_path=str(path), num_threads=4)
model.allocate_tensors()
i, o = model.get_input_details()[0], model.get_output_details()[0]
assert tuple(i["shape"]) == (1,512,512,3) and i["dtype"] == np.float32
assert tuple(o["shape"]) == (1,512,512,3) and o["dtype"] == np.float32
x = np.zeros((1,512,512,3), dtype=np.float32)
x[0,:,:,0] = .45
x[0,:,:,1] = .30
x[0,:,:,2] = .24
x[0,150:250,180:230,0] = .7
model.set_tensor(i["index"], x)
model.invoke()
y = model.get_tensor(o["index"])
assert np.isfinite(y).all() and y.min() >= -.01 and y.max() <= 1.01
assert np.max(np.abs(y-.5)) > 1e-4, "no learned correction on smoke input"
print("REAL ABPN inference completed; output range", float(y.min()), float(y.max()), "shape", y.shape)
