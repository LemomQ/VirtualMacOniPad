#!/bin/bash
#
# build.sh - build the "Virtual Mac Host Controls" menu-bar app.
#
# Usage:
#   ./build.sh                  # builds into ./build/
#   OUT=/some/dir ./build.sh    # builds into /some/dir
#
# Produces:
#   $OUT/VMHostControls.app/Contents/Info.plist
#   $OUT/VMHostControls.app/Contents/MacOS/VMHostControls
#   $OUT/VMHostControls.app/Contents/Resources/
#
# Target: arm64, macOS 12.0+ guest.  The app is ad-hoc codesigned so it loads
# from the guest-tools payload without a developer identity (the guest is a
# jailbroken Virtual Mac VM whose boot-args relax AMFI).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/build}"
APP="$OUT/VMHostControls.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"

echo "Virtual Mac Host Controls - menu-bar app build"
echo "  source dir : $HERE"
echo "  output dir : $OUT"
echo "  SDK        : $SDK_PATH"
echo "  target     : arm64, macOS 12.0+"
echo

rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"

echo "==> clang -o $MACOS/VMHostControls"
xcrun --sdk macosx clang \
    -arch arm64 \
    -mmacosx-version-min=12.0 \
    -fblocks \
    -fobjc-arc \
    -O2 \
    -Wall \
    -Wextra \
    -o "$MACOS/VMHostControls" \
    "$HERE/VMHostControls.m" \
    -framework AppKit \
    -framework Foundation

echo "==> cp Info.plist"
cp "$HERE/Info.plist" "$CONTENTS/Info.plist"
plutil -lint "$CONTENTS/Info.plist"

if command -v codesign >/dev/null 2>&1; then
    echo "==> codesign --force --sign - $APP"
    codesign --force --sign - "$APP"
    echo "==> codesign --verify $APP"
    codesign --verify --verbose=2 "$APP"
else
    echo "codesign not found; skipping ad-hoc signing"
fi

echo
echo "Built: $APP"
echo "Run:   open \"$APP\""
echo "Probe: \"$MACOS/VMHostControls\" --probe"
