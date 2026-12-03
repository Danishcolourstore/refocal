#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${1:?Provide a new destination directory outside the source repository}"
test ! -e "$DEST"
flutter create --no-pub --platforms=ios --org com.colourstore --project-name refine_retouch "$DEST"
cp "$ROOT/ios_beta/pubspec.yaml" "$DEST/pubspec.yaml"
cp "$ROOT/ios_beta/lib/"*.dart "$DEST/lib/"
cp "$ROOT/app/lib/features/retouch/retouch_engine.dart" "$DEST/lib/"
rm -f "$DEST/test/widget_test.dart"
sed 's@package:refocal/features/retouch/retouch_engine.dart@package:refine_retouch/retouch_engine.dart@' "$ROOT/app/test/refine_retouch_test.dart" > "$DEST/test/retouch_engine_test.dart"
cp "$ROOT/LICENSE" "$ROOT/NOTICE" "$DEST/"
python3 - "$DEST" <<'PY'
import pathlib, plistlib, sys
root=pathlib.Path(sys.argv[1])
p=root/'ios/Runner/Info.plist'
with p.open('rb') as f: d=plistlib.load(f)
d.update(CFBundleDisplayName='REFINE', CFBundleName='REFINE',
 NSPhotoLibraryUsageDescription='Select photographs to retouch locally on your device.',
 NSPhotoLibraryAddUsageDescription='Save a retouched copy when you choose to export.')
with p.open('wb') as f: plistlib.dump(d,f)
# Generate the approved optical mark as a raster asset with macOS CoreGraphics via Swift.
PY
# Keep standard Flutter placeholder icon for this initial compile check; replace before TestFlight.
