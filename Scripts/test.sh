#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")/.."

options=(test)
if ! xcrun metal --version >/dev/null 2>&1; then
    options+=(--build-system native --scratch-path .build/native)
fi

developer="$(xcode-select -p)"
frameworks="$developer/Library/Developer/Frameworks"
macros="$developer/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [[ -d "$frameworks/Testing.framework" && -f "$macros" ]]; then
    # Standalone Command Line Tools install Swift Testing outside SwiftPM's framework search path.
    export DYLD_FRAMEWORK_PATH="$frameworks${DYLD_FRAMEWORK_PATH:+:$DYLD_FRAMEWORK_PATH}"
    options+=(--disable-xctest --enable-swift-testing -Xswiftc -F -Xswiftc "$frameworks"
              -Xlinker -F -Xlinker "$frameworks" -Xswiftc -load-plugin-library -Xswiftc "$macros")
fi
test_home="$(mktemp -d "${TMPDIR:-/tmp}/dimhop-test-home.XXXXXX")"
trap 'rm -rf "$test_home"' EXIT
mkdir -p "$test_home/zoxide"
# Exercise the release helper when a packaged app is available.
app_bin="$PWD/dist/dimhop.app/Contents/MacOS"
if [[ -x "$app_bin/rclone" ]]; then export PATH="$app_bin:$PATH"; fi
CFFIXED_USER_HOME="$test_home" _ZO_DATA_DIR="$test_home/zoxide" swift "${options[@]}" "$@"
