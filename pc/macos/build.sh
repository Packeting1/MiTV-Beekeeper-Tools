#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

project_dir="$PWD"
build_dir="$project_dir/.build"
release_dir="$project_dir/dist"
app="$release_dir/MiTvMic for Mac.app"
mkdir -p "$build_dir" "$release_dir"
work_dir="$(mktemp -d "$build_dir/package.XXXXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

sdk="$(xcrun --sdk macosx --show-sdk-path)"
export CLANG_MODULE_CACHE_PATH="$build_dir/module-cache"
staged="$work_dir/MiTvMic for Mac.app"
mkdir -p "$staged/Contents/MacOS" "$staged/Contents/Resources"
for arch in arm64 x86_64; do
    xcrun swiftc -O -swift-version 5 -sdk "$sdk" -target "$arch-apple-macos13.0" \
        Sources/*.swift -o "$work_dir/MiTvMicMac-$arch"
done
xcrun lipo -create "$work_dir/MiTvMicMac-arm64" "$work_dir/MiTvMicMac-x86_64" \
    -output "$staged/Contents/MacOS/MiTvMicMac"
cp Resources/Info.plist "$staged/Contents/Info.plist"
cp "$project_dir/../../LICENSE" "$staged/Contents/Resources/LICENSE"
codesign --force --sign "${MITVMIC_SIGN_IDENTITY:--}" "$staged"
codesign --verify --strict "$staged"

if [[ -e "$app" ]]; then
    mv "$app" "$work_dir/previous.app"
fi
if ! mv "$staged" "$app"; then
    if [[ -e "$work_dir/previous.app" ]]; then
        mv "$work_dir/previous.app" "$app"
    fi
    exit 1
fi
printf '%s\n' "$app"
