#!/bin/bash
#
# build.sh - build the native Control Center brightness hook + vmhostcc helper.
#
# Usage:
#   ./build.sh                 # builds into ./build/
#   OUT=/some/dir ./build.sh   # builds into /some/dir
#
# Produces:
#   $OUT/nativecc.dylib  - arm64e dylib injected into ControlCenter /
#                          DisplaysExt / System Settings (interposes the seven
#                          DisplayServices brightness symbols and forwards them
#                          to vmhostd over the unix control socket)
#   $OUT/vmhostcc        - root CLI: status | enable | disable.  enable copies
#                          /System/Library/LaunchAgents/com.apple.controlcenter.plist
#                          with EnvironmentVariables.DYLD_INSERT_LIBRARIES=<dylib>
#                          into /Library/VirtualMac/ControlBridge/nativecc/ and
#                          bootout+bootstraps gui/<console-uid>; disable restores
#                          the system plist.  Refuses when SIP is enabled.
#
# Why arm64e: the injected processes (ControlCenter, DisplaysExt, System
# Settings) are arm64e platform binaries; dyld cannot load an arm64 slice into
# them.  The guest kernel/userland on Virtual Mac is arm64e-capable and its
# boot-args already contain -arm64e_preview_abi.
#
# vmhostcc is a plain arm64 CLI (root helper, no injection); it runs on any
# arm64 guest.
#
# Both outputs are ad-hoc codesigned (no developer identity needed; the guest's
# AMFI is permissive once the documented SIP-off mode is enabled).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/build}"

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
PRIVATE_FRAMEWORKS="$SDK_PATH/System/Library/PrivateFrameworks"

# Universal dylib: injected into arm64e system processes (ControlCenter,
# ControlCenterHelper, Sound.appex) *and* into the GUI-domain environment,
# where arm64-only apps must also be able to load it without aborting.
DYLIB_ARCHS=(-arch arm64 -arch arm64e)
CLI_TARGET="arm64-apple-macos12.0"

echo "Virtual Mac native Control Center hook - guest build"
echo "  source dir : $HERE"
echo "  output dir : $OUT"
echo "  SDK        : $SDK_PATH"
echo "  dylib      : arm64 + arm64e, macOS 12.0+ (interpose + ObjC swizzles)"
echo "  helper     : arm64, macOS 12.0+ (vmhostcc)"
echo

mkdir -p "$OUT"

# The volume proxy is opt-in: shipping builds must never let the guest's
# sound slider drive the iPad host volume. Only the volume module's own tests
# build with NCC_VOLUME_PROXY=1. The Wi-Fi/Bluetooth/AirDrop/brightness hooks
# are unaffected.
VOLUME_PROXY="${NCC_VOLUME_PROXY:-0}"
echo "==> clang -o $OUT/nativecc.dylib $HERE/nativecc.m (volume proxy=$VOLUME_PROXY)"
xcrun --sdk macosx clang \
    "${DYLIB_ARCHS[@]}" \
    -mmacosx-version-min=12.0 \
    -isysroot "$SDK_PATH" \
    -O2 -g \
    -fblocks \
    -fno-objc-arc \
    -Wall -Wextra \
    -Wno-unused-parameter \
    -DNCC_VOLUME_PROXY="$VOLUME_PROXY" \
    -dynamiclib \
    -Wl,-install_name,/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib \
    -o "$OUT/nativecc.dylib" \
    "$HERE/nativecc.m" \
    "$HERE"/modules/*.m \
    -F "$PRIVATE_FRAMEWORKS" \
    -framework DisplayServices \
    -framework Foundation \
    -framework CoreGraphics \
    -framework CoreAudio

echo "==> clang -o $OUT/vmhostcc $HERE/vmhostcc.m"
xcrun --sdk macosx clang \
    -target "$CLI_TARGET" \
    -isysroot "$SDK_PATH" \
    -O2 -g \
    -fblocks \
    -fobjc-arc \
    -Wall -Wextra \
    -o "$OUT/vmhostcc" \
    "$HERE/vmhostcc.m" \
    -framework Foundation

echo
if command -v codesign >/dev/null 2>&1; then
    for bin in "$OUT/nativecc.dylib" "$OUT/vmhostcc"; do
        echo "==> codesign --force --sign - $bin"
        codesign --force --sign - "$bin"
    done
    echo "==> codesign --verify"
    codesign --verify --verbose "$OUT/nativecc.dylib" "$OUT/vmhostcc"
else
    echo "codesign not found; skipping ad-hoc signing"
fi

echo
echo "Built:"
ls -l "$OUT/nativecc.dylib" "$OUT/vmhostcc"
echo
echo "Architectures:"
lipo -archs "$OUT/nativecc.dylib" 2>/dev/null || file "$OUT/nativecc.dylib"
file "$OUT/vmhostcc"
echo
echo "Verify the dylib loads and interposes (see README.md / test-nativecc.py):"
echo "  OUT=$OUT ./test-nativecc.py"
