#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "Usage: $0 dimhop.app output-directory" >&2
    exit 2
fi
app="$1"
out="$2"
root="$(cd "$(dirname "$0")/.." && pwd -P)"
provider="Contents/PlugIns/DimhopFileProvider.appex"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Expected a three-part release version, got $version" >&2
    exit 1
fi
for key in CFBundleShortVersionString CFBundleVersion; do
    if [[ "$(/usr/libexec/PlistBuddy -c "Print $key" "$app/Contents/Info.plist")" != \
          "$(/usr/libexec/PlistBuddy -c "Print $key" "$app/$provider/Contents/Info.plist")" ]]; then
        echo "The app and its File Provider have different $key values" >&2
        exit 1
    fi
done

mkdir -p "$out"
stage="$(mktemp -d "$out/.package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
archive="dimhop-$version-universal.zip"
ditto -c -k --keepParent --norsrc --noextattr --noqtn "$app" "$stage/$archive"
ditto -x -k "$stage/$archive" "$stage/verify"
unpacked="$stage/verify/dimhop.app"
codesign --verify --all-architectures --deep --strict "$unpacked"
for binary in Contents/MacOS/dimhop Contents/MacOS/rclone "$provider/Contents/MacOS/DimhopFileProvider"; do
    lipo "$unpacked/$binary" -verify_arch arm64
    lipo "$unpacked/$binary" -verify_arch x86_64
done
cmp "$root/LICENSE" "$unpacked/Contents/Resources/Licenses/dimhop.txt"
cmp "$root/Sources/Dimhop/Resources/config.toml" "$unpacked/Contents/Resources/Dimhop_Dimhop.bundle/config.toml"
test -s "$unpacked/Contents/Resources/Licenses/rclone.txt"
(cd "$stage" && shasum -a 256 "$archive" > SHA256SUMS)
mv "$stage/$archive" "$stage/SHA256SUMS" "$out/"
printf '%s\n' "$version"
