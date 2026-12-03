# REFINE by Colour Store — personal Android build

This is an unofficial, modified fork of [Refocal](https://github.com/sleepe229/refocal) for private, non-commercial evaluation. The original LICENSE, NOTICE and third-party model notices are retained. No inference code, model manifest, weights, download sources or license acceptance controls were modified. Optional restricted face models must remain separately downloaded under their original terms. Do not distribute or use commercially without verifying model rights.

Changes: Android application ID, launcher label and icon, localized application title, dark theme, letter-spaced wordmark and About attribution. Uses the upstream F-Droid flavor to avoid the original app's self-updater. Internal package names and model compatibility strings intentionally remain unchanged.

The personal workflow builds ARM64 using the upstream pinned toolchain and verifies the APK signature and package ID. Because this fork is public, the APK is not published to releases and the build artifact is AES-encrypted using the repository Actions secret PERSONAL_APK_PASSWORD. Set a strong password in GitHub; do not commit it. A temporary signing key is generated and included only in the encrypted archive for future personal updates. Subsequent builds will not upgrade the installed APK unless signed with the same key. No optional restricted weights are bundled.

Initial build is not yet validated on a physical phone. Keep the original Refocal installed and compare results.
