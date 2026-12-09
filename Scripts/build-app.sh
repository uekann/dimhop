#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$root"
configuration="${1:-release}"
usage() { printf 'Usage: %s [debug|release] [native|arm64|x86_64|universal]\n' "$0" >&2; exit 2; }
[[ $# -le 2 && ( "$configuration" == debug || "$configuration" == release ) ]] || usage
case "${2:-native}" in
    native) architectures=("$(uname -m)") ;;
    arm64|x86_64) architectures=("$2") ;;
    universal) architectures=(arm64 x86_64) ;;
    *) usage ;;
esac

# Some Apple Silicon Command Line Tools omit the Intel Swift compatibility libraries.
# Use a full Xcode for this build only when those slices are needed and unavailable.
developer="$(xcode-select -p)"
xcode="/Applications/Xcode.app/Contents/Developer"
if [[ -z "${DEVELOPER_DIR:-}" && "$developer" == */CommandLineTools && -d "$xcode" &&
      " ${architectures[*]} " == *" x86_64 "* ]] &&
   ! lipo -verify_arch x86_64 "$developer/usr/lib/swift/macosx/libswiftCompatibility56.a" 2>/dev/null; then
    export DEVELOPER_DIR="$xcode"
    printf 'Building Intel code with %s\n' "$DEVELOPER_DIR" >&2
fi

# The AppKit terminal uses Core Graphics. Command Line Tools can build it without the optional Metal compiler.
build_options=(-c "$configuration" -Xswiftc -DDIMHOP_APP_BUNDLE)
if ! xcrun metal --version >/dev/null 2>&1; then
    build_options+=(--build-system native)
fi
mkdir -p dist
stage="$(mktemp -d "$root/dist/.build-app.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
for arch in "${architectures[@]}"; do
    swift build "${build_options[@]}" --arch "$arch"
    bin="$(swift build "${build_options[@]}" --arch "$arch" --show-bin-path)"
    # Swift Build uses the same Products directory for successive architectures.
    mkdir "$stage/$arch"
    install -m 755 "$bin/dimhop" "$bin/DimhopFileProvider" "$stage/$arch/"
    if [[ "$configuration" == release ]]; then
        # The Mach-O debug map records the build machine's absolute object paths.
        xcrun strip -S "$stage/$arch/dimhop" "$stage/$arch/DimhopFileProvider"
    fi
done
install_product() {
    local product="$1" target="$2"
    if [[ ${#architectures[@]} -eq 1 ]]; then
        mv "$stage/${architectures[0]}/$product" "$target"
    else
        lipo -create "$stage/arm64/$product" "$stage/x86_64/$product" -output "$target"
        chmod 755 "$target"
    fi
}
app="$stage/dimhop.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/Licenses"
install -m 644 "$root/LICENSE" "$app/Contents/Resources/Licenses/dimhop.txt"
install_product dimhop "$app/Contents/MacOS/dimhop"
ditto "$bin/Dimhop_Dimhop.bundle" "$app/Contents/Resources/Dimhop_Dimhop.bundle"
ditto "$bin/SwiftTerm_SwiftTerm.bundle" "$app/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
python3 "$root/Scripts/bundle-rclone.py" "$app"
cp "$root/Scripts/Info.plist" "$app/Contents/Info.plist"
swift "$root/Scripts/DrawIcon.swift" "$stage"
iconutil -c icns "$stage/dimhop.iconset" -o "$app/Contents/Resources/dimhop.icns"
provider="$app/Contents/PlugIns/DimhopFileProvider.appex"
mkdir -p "$provider/Contents/MacOS"
install_product DimhopFileProvider "$provider/Contents/MacOS/DimhopFileProvider"
cp "$root/Scripts/FileProvider-Info.plist" "$provider/Contents/Info.plist"
if [[ "$configuration" == release ]]; then
    # SwiftPM resource accessors and linker debug maps can both embed checkout paths.
    python3 - "$root" "$app/Contents/MacOS/dimhop" "$provider/Contents/MacOS/DimhopFileProvider" <<'PY'
import os
from pathlib import Path
import sys

directories = [Path(sys.argv[1]), Path.home()]
prefixes = [os.fsencode(str(path) + "/") for path in directories if path.parent != path]
for binary in map(Path, sys.argv[2:]):
    data = binary.read_bytes()
    if any(prefix in data for prefix in prefixes):
        raise SystemExit(f"{binary.name} contains an absolute path from the build machine")
PY
fi
identity="${DIMHOP_SIGN_IDENTITY:--}"
plutil -create xml1 "$stage/provider.entitlements"
plutil -insert 'com\.apple\.security\.app-sandbox' -bool YES "$stage/provider.entitlements"
codesign --force --sign "$identity" --options runtime "$app/Contents/MacOS/rclone"
codesign --force --sign "$identity" --options runtime --entitlements "$stage/provider.entitlements" "$provider"
codesign --force --sign "$identity" --options runtime "$app"
codesign --verify --deep --strict "$app"

# File Provider authenticates the running host against the bundle on disk.
# Replacing that bundle mid-session breaks both XPC and the running app's resources.
target="$root/dist/dimhop.app"
if [[ -d "$target" ]]; then
    if ! swift - "$target" <<'SWIFT'
import AppKit
let target = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath().standardizedFileURL
let running = NSWorkspace.shared.runningApplications.contains {
    $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == target.path
}
exit(running ? 1 : 0)
SWIFT
    then
        archive="$root/dist/dimhop-update.zip"
        ditto -c -k --keepParent --norsrc --noextattr --noqtn "$app" "$stage/update.zip"
        mv -f "$stage/update.zip" "$archive"
        printf 'The running app is still in place. Quit dimhop before installing the update.\n%s\n' "$archive"
        exit 0
    fi
fi

if [[ -e "$root/dist/dimhop.app" ]]; then
    mv "$root/dist/dimhop.app" "$stage/Previous.app"
fi
if ! mv "$app" "$root/dist/dimhop.app"; then
    if [[ -e "$stage/Previous.app" ]]; then mv "$stage/Previous.app" "$root/dist/dimhop.app"; fi
    exit 1
fi
printf '%s\n' "$root/dist/dimhop.app"
