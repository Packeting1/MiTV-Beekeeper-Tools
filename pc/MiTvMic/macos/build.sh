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

# 和 Windows 版共用 AssemblyInfo.cs 的版本号（年.月.日，同一天再次发布时追加第四位序号）。
# 显示版本与 Windows 的 Update.Format 一致：第四位大于 0 时才显示。
version_file="$project_dir/../windows/AssemblyInfo.cs"
if [[ ! -f "$version_file" ]]; then
    echo "找不到 Windows 版本文件：$version_file" >&2
    exit 1
fi
version="$(sed -n 's/.*AssemblyVersion("\([^"]*\)").*/\1/p' "$version_file" | head -n1)"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "无法从 $version_file 读取有效的 Windows 版本号" >&2
    exit 1
fi
IFS=. read -r major minor patch revision <<< "$version"
minor=$((10#$minor))
patch=$((10#$patch))
revision=$((10#${revision:-0}))
short_version="$major.$minor.$patch"
if (( revision > 0 )); then
    short_version="$short_version.$revision"
fi
build_version="$(printf '%s%02d%02d%02d' "$major" "$minor" "$patch" "$revision")"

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
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $short_version" "$staged/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build_version" "$staged/Contents/Info.plist"
cp "$project_dir/../../../LICENSE" "$staged/Contents/Resources/LICENSE"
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
