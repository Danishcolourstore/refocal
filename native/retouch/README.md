# cs_retouch — shared retouch core

One C++ engine for Grains on Android, Mac, iOS and Windows. It is a port of the Retouch Lab
Python engine, frozen in `reference/retouch_lab_v1_1/` as the photographic reference (v1 kept for history).

## Rules

- `reference/retouch_lab_v1_1` is not edited. A change in look starts there (or in a new reference
  version), is approved on photographs, and is then ported here.
- Every function in `src/` mirrors a function in the reference with the same constants.
- `tools/retouch/parity.py` must pass before a commit: inside retouched skin, mean difference
  < 0.5 and 99.9th percentile < 3 (8-bit code values) versus the reference.
- The core is image maths only. Platforms supply MediaPipe landmarks (478 points per face) and an
  optional ABPN runner (ONNX Runtime). No network, no generative face models.

## Build (Linux/macOS)

```
cmake -S native/retouch -B build-retouch -DOpenCV_DIR=<opencv>/lib/cmake/opencv4 \
      -DCS_RETOUCH_PYTHON=ON -Dpybind11_DIR=$(python -c "import pybind11;print(pybind11.get_cmake_dir())")
cmake --build build-retouch -j
```

OpenCV 4.10.0, `BUILD_LIST=core,imgproc`, static, IPP off (Apple Silicon and Android have no IPP).

## Parity

```
python tools/retouch/parity.py --ref <retouch-lab folder with models/> --core build-retouch \
       --crops parity-crops --full photos/*.jpg
```

## Status (milestone 1, 5 Dec 2026)

Ported: filters, skin/protection masks, frequency-band layers (texture, smoothing, even tone, dodge &
burn), even colour, blemish detection + texture-preserving heal, AI blemish + ABPN skin layer
(runner supplied by the platform), shine, under-eye, teeth, eyes, neck match, compositor, manual
heal spots, protect discs, region rendering.

Bride-test.jpg (4660×2512, 2 faces): preview max difference 0.003, full resolution max 0.005,
with manual heal/protect max 0.005; zero intensity returns the original exactly.

Not yet: Android NDK build and JNI/FFI hookup, brush engine (painted dodge & burn, clone, masks),
grain in the core, tiled per-face full-resolution memory limits.

## Status (milestone 1.1, 5 Dec 2026)

Ported the v1.1 reference: new dodge & burn (micro + volumes, ratio layer), new shine, eye-by-eye
under-eye, sunglasses guard, beard/shadow-robust skin sampling, black-and-white photos, pearl rule,
larger minimum blemish, face size from face height for profiles, AI crop from the full-resolution
photo with preview/export reuse, 220 px minimum face for the AI. Defaults: dodge & burn 45,
under-eye 45, shine 45.

Bride-test.jpg parity vs v1.1: preview mean 0.003, 99.9th pct 0.32, max 2.3 code values (small
threshold flips in the skin mask near jewellery); full resolution mean 0.001, max 0.43. Pass.
