#!/usr/bin/env bash
# Fetch OpenCV 4.10.0 source (Apache-2.0) into native/third_party/opencv for the shared retouch core.
set -euo pipefail
cd "$(dirname "$0")/../.."
dst=native/third_party/opencv
[ -f "$dst/CMakeLists.txt" ] && exit 0
git clone -q --depth 1 -b 4.10.0 https://github.com/opencv/opencv.git "$dst"
test "$(git -C "$dst" rev-parse HEAD)" = "71d3237a093b60a27601c20e9ee6c3e52154e8b1" || { echo "OpenCV 4.10.0 commit mismatch" >&2; exit 1; }
rm -rf "$dst/.git"
