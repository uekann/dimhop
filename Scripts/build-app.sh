#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
configuration="${1:-release}"
case "$configuration" in
    debug|release) ;;
    *) printf 'Usage: %s [debug|release]\n' "$0" >&2; exit 2 ;;
esac

swift build -c "$configuration"
bin="$(swift build -c "$configuration" --show-bin-path)"
mkdir -p dist
stage="$(mktemp -d "$root/dist/.build-app.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/dimhop.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/dimhop" "$app/Contents/MacOS/dimhop"
ditto "$bin/Dimhop_Dimhop.bundle" "$app/Contents/Resources/Dimhop_Dimhop.bundle"
cp "$root/Scripts/Info.plist" "$app/Contents/Info.plist"
swift "$root/Scripts/DrawIcon.swift" "$stage"
iconutil -c icns "$stage/dimhop.iconset" -o "$app/Contents/Resources/dimhop.icns"
codesign --force --sign - --identifier app.dimhop.browser "$app"
codesign --verify --strict "$app"

if [[ -e "$root/dist/dimhop.app" ]]; then
    mv "$root/dist/dimhop.app" "$stage/Previous.app"
fi
if ! mv "$app" "$root/dist/dimhop.app"; then
    if [[ -e "$stage/Previous.app" ]]; then mv "$stage/Previous.app" "$root/dist/dimhop.app"; fi
    exit 1
fi
printf '%s\n' "$root/dist/dimhop.app"
