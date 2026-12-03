# REFINE iOS — experimental native integration

This branch adds an Enhance workspace with Core ML Real-ESRGAN x4plus, tiled RGB inference with overlap, 2x derived from 4x, Apple Vision largest-face selection in Retouch, and the approved charcoal/ivory/champagne branding. No external application UI is copied. The Android branch is untouched. Source-only; no release or customer distribution.

Model provenance: xinntao/Real-ESRGAN (BSD-3-Clause; see REAL-ESRGAN-LICENSE), Core ML conversion published at Cat-Ling/CatML release 0.1, asset SHA256 pinned in prepare_model.sh. The conversion repository has no verified standalone LICENSE file, so confirm redistribution terms before TestFlight. No restricted face restoration models are bundled. Build is for internal evaluation only. The first model load requests Core ML .all; actual Neural Engine placement is not guaranteed.

Limitations: 1 MP input for AI upscale (max 16 MP 4x output), opaque RGB, PNG in sRGB without source EXIF/ICC, no automatic skin mask or GFPGAN, no full-resolution professional color validation, no model inference/device tests yet. Apple Vision rectangle suggests a circular mask, not segmentation. The model is compiled into Flutter assets; model shape/range and app bundle paths require real-device validation. No face recovery or LocalSR yet. Retouch retains 12 MP cap. Use original images for comparison. iOS icon is a placeholder, and Apple signing/TestFlight remains unconfigured.

Build: follow ios_beta/prepare.sh with Flutter/Xcode. macOS workflow compiles and runs retouch unit tests, not actual iPhone neural inference. No APK/IPA release is published.
