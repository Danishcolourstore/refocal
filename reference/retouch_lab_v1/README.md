# Retouch Lab — Colour Store

Natural portrait retouching that runs entirely on your Mac. No internet after setup, no paid services, no AI repainting of faces.

## Start

Double-click **Retouch Lab** (the app with the half-filled circle icon). Drag it to your Dock to keep it there.
(The very first time ever, it opens **Retouch Lab.command** in Terminal for a one-time setup.)

- First start: it installs what it needs (2–5 minutes, internet needed once).
- If macOS says it can't verify the file: right-click it → **Open** → **Open**. That happens only once.
- Then drop a photo onto the window, or press ⌘O.

## Using it

| Control | What it does |
| --- | --- |
| Natural retouch | One-click conservative look (the default sliders) |
| Pro (preset menu) | Stronger, clearly retouched look |
| AI skin | Alibaba ABPN AI skin layer: professional finish, pores kept |
| Dark circles | Lifts the under-eye crescent toward the cheek tone |
| Eye clarity | Cleaner eye whites, a little iris clarity (eye colour unchanged) |
| Teeth whitening | Takes out yellow, never pure white; gums untouched |
| Match neck to face | Brings neck tone and colour toward the face |
| Heal brush (H) | Click any spot that was missed |
| Protect brush (P) | Paint over anything that must stay exactly as shot |
| Overall intensity | Scales everything, 0 = original |
| Blemishes | Heals spots and acne; pores are copied back from nearby skin |
| Smoothing | Softens rough micro-texture (pores stay) |
| Texture | 50 = original pores; lower = softer, higher = crisper |
| Even tone | Evens blotchy light/dark patches; face shape and light stay |
| Even colour | Reduces redness and patches toward the person's own skin colour |
| Dodge & burn | Calms small bumps and dips in the skin's light |
| Under-eye | Lifts dark circles toward the cheek tone |
| Shine | Reduces sweat and oil highlights |
| Keep moles | On: moles, beauty marks and black bindis stay |

- Hold **\\** (or the "Hold: before" button) to see the original.
- **Split view**: Option-drag to move the divider.
- **F** = fit, **1** = 100%. The view sharpens to full resolution a moment after you stop moving a slider.
- **Show skin mask** shows exactly which pixels may change. **Show detected blemishes** circles what will be healed.
- **Export** (⌘E): JPEG quality 95 or 16-bit TIFF. Always the original pixel size, colour profile and EXIF. A small `.retouch.json` file with your slider settings is saved next to it.
- **Batch** (⌘B): retouch a whole folder with the current sliders.

Command-line batch:

```
.venv/bin/python -m retouch_lab.batch "/path/to/photos" "/path/to/output" --preset Natural
```

## What is never touched

Eyes and lash line, brows, lips, nostrils, hair, clothes, jewellery (gold and stones), bindi and sindoor (strongly coloured spots), hands (so mehendi is safe), background. Only face and neck skin is retouched.

## Checks

```
.venv/bin/python -m pytest -q tests
RETOUCH_TEST_PHOTOS="/path/to/portraits" .venv/bin/python -m pytest -q tests
```

The second run also checks, on your own photos, that skin lightness moves by at most 1 L* and hue by at most 2° (no whitening), and that everything outside the faces is pixel-identical.

## How it works (short)

1. Google MediaPipe (Apache 2.0, bundled, offline) finds faces and 478 landmarks.
2. A skin mask is built from the landmarks and the person's own skin colour, then snapped to real edges.
3. The skin is split into frequency bands (pores / fine texture / blotches / shape). Each slider works on one band.
4. Each correction is a layer; sliders are layer opacities. Output = original + layers.

Files: `retouch_lab/engine/` is the engine (no interface code; later ported to C++), `retouch_lab/app.py` is the window.
