#!/bin/bash
#
# build.sh - build the Virtual Mac guest-side control bridge binaries.
#
# Usage:
#   ./build.sh                 # builds into ./build/
#   OUT=/some/dir ./build.sh   # builds into /some/dir
#
# Produces:
#   $OUT/vmhostd    - root LaunchDaemon (vsock relay + unix control socket)
#   $OUT/vmhostctl  - CLI client
#
# Target: arm64, macOS 12.0+ guest.  Ad-hoc codesigns the outputs when
# codesign is available (no developer identity needed for a jailbroken guest
# payload, but an ad-hoc signature keeps AMFI happy on some boot-args).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$HERE/build}"

SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"

CFLAGS=(
    -arch arm64
    -mmacosx-version-min=12.0
    -O2
    -g
    -fblocks
    -Wall
    -Wextra
)
LDFLAGS=(
    -framework Foundation
)

echo "Virtual Mac control bridge - guest build"
echo "  source dir : $HERE"
echo "  output dir : $OUT"
echo "  SDK        : $SDK_PATH"
echo "  target     : arm64, macOS 12.0+"
echo

mkdir -p "$OUT"

build_one() {
    local name="$1"
    local src="$2"
    echo "==> clang -o $OUT/$name $src"
    xcrun --sdk macosx clang "${CFLAGS[@]}" -o "$OUT/$name" "$src" "${LDFLAGS[@]}"
}

build_one vmhostd   "$HERE/vmhostd.m"
build_one vmhostctl "$HERE/vmhostctl.m"

echo
if command -v codesign >/dev/null 2>&1; then
    for bin in "$OUT/vmhostd" "$OUT/vmhostctl"; do
        echo "==> codesign --force --sign - $bin"
        codesign --force --sign - "$bin"
    done
    echo "==> codesign --verify"
    codesign --verify --verbose "$OUT/vmhostd" "$OUT/vmhostctl"
else
    echo "codesign not found; skipping ad-hoc signing"
fi

echo
echo "Built:"
ls -l "$OUT/vmhostd" "$OUT/vmhostctl"
echo
echo "Run the self-test with:"
echo "  $OUT/vmhostd --self-test"
