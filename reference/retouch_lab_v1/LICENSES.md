# Third-party licences

Retouch Lab's own code: © Colour Store. All rights reserved.

| Component | Use | Licence |
| --- | --- | --- |
| MediaPipe 0.10.21 (incl. bundled face detection and Face Mesh models) | Face finding, 478 landmarks | Apache 2.0 |
| NumPy | Arrays | BSD-3-Clause |
| OpenCV (opencv-contrib-python, pulled in by MediaPipe) | Image maths | Apache 2.0 |
| Pillow (with Little CMS) | JPEG/PNG, ICC, EXIF | MIT-CMU (HPND) / MIT |
| tifffile | 16-bit TIFF | BSD-3-Clause |
| PySide6 / Qt | Interface | LGPL-3.0 (used as an unmodified dynamic library) |
| ONNX Runtime | Runs the optional AI models | MIT |
| Alibaba DAMO ABPN skin retouching (ModelScope damo/cv_unet_skin_retouching_torch), converted to ONNX | Optional AI skin layer and blemish detection | Apache 2.0 |
| pytest | Tests only | MIT |

Not used, on purpose: RapidRetouch/RapidOne code (AGPL), models trained on CelebAMask-HQ or FFHQ/FFHQR (non-commercial data), Ultralytics YOLO (AGPL), generative face models (GFPGAN, CodeFormer, GPEN, diffusion).

Before selling a product built on this, have the final dependency list checked; LGPL requires that users can replace the Qt libraries (normal dynamic linking satisfies this).
