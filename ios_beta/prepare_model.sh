#!/usr/bin/env bash
set -euo pipefail
DEST="${1:?destination app}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl --fail --silent --show-error --location --retry 3 'https://github.com/Cat-Ling/CatML/releases/download/0.1/RealESRGAN-x4plus.mlpackage.zip' -o "$TMP/model.zip"
echo '61d44a58bb8549a0c0485c95d2b384c598b48a648231206b3e7c2ac221e64599  '"$TMP/model.zip" | shasum -a 256 -c -
unzip -q "$TMP/model.zip" -d "$TMP/unpacked"
MODEL="$(find "$TMP/unpacked" -type d -name 'RealESRGAN-x4plus.mlpackage' -print -quit)"
test -n "$MODEL"
mkdir -p "$DEST/assets/models"
xcrun coremlcompiler compile "$MODEL" "$DEST/assets/models"
test -d "$DEST/assets/models/RealESRGAN-x4plus.mlmodelc"
# Flutter includes only direct children of an asset directory. Register all
# directories containing files, preserving the compiled model hierarchy.
python3 - "$DEST" <<'PY'
import pathlib,sys
root=pathlib.Path(sys.argv[1])
dirs=sorted({p.parent.relative_to(root).as_posix() for p in (root/'assets/models').rglob('*') if p.is_file()})
assert dirs
with (root/'pubspec.yaml').open('a') as f:
    f.write('  assets:\n')
    for d in dirs: f.write('    - '+d+'/\n')
PY
