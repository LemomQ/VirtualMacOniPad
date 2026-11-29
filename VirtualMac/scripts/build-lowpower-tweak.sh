#!/bin/bash
# Build the VZLowPower SpringBoard tweak.
#
# Lock + blank screen -> enable system low power mode.  v5 dropped the
# 30-second re-assert timer: re-opening is event driven (battery level/state
# changes, NSProcessInfo power-state changes, lock/blank notifications) and
# only happens while locked+blanked with battery >= BatteryMinPercent (iOS
# drops low power mode on its own once the device charges past 80%, which is
# what let nightly maintenance tasks run and reset memory with a large VM
# resident).  Unlock -> disable only if this tweak enabled it.
#
# v6 fixes "still on after the first unlock the next morning": the tweak's
# forced/user ownership flags used to live only in memory, so any SpringBoard
# restart during the night (userspace reboot / jetsam, both seen on this
# device) made the fresh instance treat the still-enabled low power mode as
# user-owned and keep it.  Ownership is now persisted to
# /var/mobile/Library/Logs/VZLowPower.owner.plist, and the unlock release is
# verified and retried (CoreDuet's connection may be cold after a long
# standby).

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
OUT="$VZ_BUILD_ROOT/ipad-tweak"
DYLIB="$OUT/VZLowPower.dylib"
PLIST="$OUT/VZLowPower.plist"

need_command ldid
need_command xcrun
need_file "$VZ_REPO_ROOT/vz/tweak/VZLowPower.m"
need_file "$VZ_REPO_ROOT/vz/tweak/VZLowPower.plist"

mkdir -p "$OUT"
xcrun --sdk iphoneos clang -arch arm64e \
    -miphoneos-version-min="$VZ_IPADOS_MIN_VERSION" \
    -isysroot "$SDK" -dynamiclib -fblocks \
    -framework Foundation -framework UIKit \
    -Wl,-undefined,dynamic_lookup \
    -install_name /var/jb/Library/MobileSubstrate/DynamicLibraries/VZLowPower.dylib \
    "$VZ_REPO_ROOT/vz/tweak/VZLowPower.m" -o "$DYLIB"
cp "$VZ_REPO_ROOT/vz/tweak/VZLowPower.plist" "$PLIST"
ldid -S "$DYLIB"
echo "SpringBoard low-power tweak built: $OUT"
