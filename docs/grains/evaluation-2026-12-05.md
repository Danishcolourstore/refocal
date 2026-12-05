# Grains photographic evaluation — 5 Dec 2026

Engine: Mac Retouch Lab as of 5 Dec 2026 07:00 UTC, preset Natural. Run locally on the owner's Mac
(Linux VM, MediaPipe 0.10.18). Photos never left the Mac; only the numbers below are recorded here.

Set: 300 graded wedding photographs (2880×1920) from one real wedding, folders getting ready,
couples, ceremony, families and groups. Full-resolution files (33 MP) could not run: the Python
engine holds the whole photo in float32 and exceeded the 4 GB evaluation VM. This confirms the need
for the tiled native core on phones.

| | v1 (MediaPipe detector only) | v1.1 (+ YuNet detector) |
|---|---|---|
| Photos with at least one retouched face | 92 / 300 | 295 / 300 |
| Faces retouched | 115 | 1,364 |
| Skin lightness change, median / max | +0.11 / 0.75 L* | +0.10 / 0.91 L* |
| Skin hue change, max | 1.08° | 1.93° |
| Faces over the limit (1 L*, 2° hue) | 0 | 0 |
| Pixels changed outside faces | 0 | 0 |
| Eyes, lips, jewellery inside face box: mean change | 0.22 levels | 0.21 levels |
| Skin fine-detail kept (out/in high-frequency), median | 0.76 | 0.79 (range 0.60–0.92) |

Findings
1. Face finding was the main failure: MediaPipe's face detectors missed faces of 100–250 px, i.e.
   most couple, ceremony and group photographs. Adding OpenCV YuNet (MIT; already shipped in Grains
   Android) as a second detector fixed it. The landmark stage is unchanged, so the C++ core contract
   (platform supplies landmarks) is unaffected.
2. Colour safety holds on every face: no whitening, no hue shift beyond the limits.
3. Nothing outside faces changes.
4. Skin keeps 60–92 % of its fine detail. Whether 0.60–0.70 reads as too smooth needs a visual
   judgement from the 100 % crops (owner's Mac: `retouch-lab/_evaluation/REVIEW-*.jpg`).

Open issue: the Mac engine has been edited since the v1 freeze (abpn, analysis, features, io,
layers, masks, pipeline, settings). `native/retouch` matches the 4 Dec snapshot, not the current Mac
engine. Re-freeze and re-port before Android integration.
