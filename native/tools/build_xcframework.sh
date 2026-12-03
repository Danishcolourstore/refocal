#!/usr/bin/env bash
# Build the native iOS device and Apple Silicon simulator frameworks locally.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ "$(uname -s)" == Darwin ]] || { echo "Xcode on macOS is required"; exit 1; }
git submodule update --init --recursive
out="$PWD/native/build-ios"
dest="$PWD/packages/refocal_ffi/ios/Frameworks"
mkdir -p "$out" "$dest"
for sdk in iphoneos iphonesimulator; do
  cmake -S native -B "$out/$sdk" -G Xcode \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sdk" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DENH_VULKAN=OFF -DENH_BUILD_TESTS=OFF \
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO
  cmake --build "$out/$sdk" --config Release --target enh --parallel
done
device="$(find "$out/iphoneos" -name enh.framework -type d -print -quit)"
simulator="$(find "$out/iphonesimulator" -name enh.framework -type d -print -quit)"
test -n "$device" && test -n "$simulator"
rm -rf "$dest/enh.xcframework"
xcodebuild -create-xcframework -framework "$device" -framework "$simulator" -output "$dest/enh.xcframework"
