#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
configuration="${1:-release}"
case "$configuration" in
    debug|release) ;;
    *) printf 'Usage: %s [debug|release]\n' "$0" >&2; exit 2 ;;
esac

# The AppKit terminal uses Core Graphics. Command Line Tools can build it without the optional Metal compiler.
build_options=(-c "$configuration")
if ! xcrun metal --version >/dev/null 2>&1; then
    build_options+=(--build-system native)
fi
swift build "${build_options[@]}"
bin="$(swift build "${build_options[@]}" --show-bin-path)"
mkdir -p dist
stage="$(mktemp -d "$root/dist/.build-app.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/dimhop.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/dimhop" "$app/Contents/MacOS/dimhop"
ditto "$bin/Dimhop_Dimhop.bundle" "$app/Contents/Resources/Dimhop_Dimhop.bundle"
ditto "$bin/SwiftTerm_SwiftTerm.bundle" "$app/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
cp "$root/Scripts/Info.plist" "$app/Contents/Info.plist"
swift "$root/Scripts/DrawIcon.swift" "$stage"
iconutil -c icns "$stage/dimhop.iconset" -o "$app/Contents/Resources/dimhop.icns"
provider="$app/Contents/PlugIns/DimhopFileProvider.appex"
mkdir -p "$provider/Contents/MacOS"
install -m 755 "$bin/DimhopFileProvider" "$provider/Contents/MacOS/DimhopFileProvider"
cp "$root/Scripts/FileProvider-Info.plist" "$provider/Contents/Info.plist"
identity="${DIMHOP_SIGN_IDENTITY:--}"
plutil -create xml1 "$stage/provider.entitlements"
plutil -insert 'com\.apple\.security\.app-sandbox' -bool YES "$stage/provider.entitlements"
codesign --force --sign "$identity" --options runtime --entitlements "$stage/provider.entitlements" "$provider"
codesign --force --sign "$identity" --options runtime "$app"
codesign --verify --deep --strict "$app"

if [[ -e "$root/dist/dimhop.app" ]]; then
    mv "$root/dist/dimhop.app" "$stage/Previous.app"
fi
if ! mv "$app" "$root/dist/dimhop.app"; then
    if [[ -e "$stage/Previous.app" ]]; then mv "$stage/Previous.app" "$root/dist/dimhop.app"; fi
    exit 1
fi
printf '%s\n' "$root/dist/dimhop.app"
