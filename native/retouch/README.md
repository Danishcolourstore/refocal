# cs_retouch — shared retouch core

One C++ engine for Grains on Android, Mac, iOS and Windows. It is a port of the Retouch Lab
Python engine, frozen in `reference/retouch_lab_v1/` as the photographic reference.

## Rules

- `reference/retouch_lab_v1` is not edited. A change in look starts there (or in a new reference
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
