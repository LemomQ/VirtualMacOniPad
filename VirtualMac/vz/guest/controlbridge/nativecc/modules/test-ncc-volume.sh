#!/bin/bash
#
# test-ncc-volume.sh - functional tests for the nativecc volume module.
#
# Everything is guest-local and uses modules/mock-volume-vmhostd.py on a /tmp
# unix socket: the tests never talk to the real vmhostd/iPad, never restart
# ControlCenter, and (thanks to NATIVECC_VOLUME_NO_FALLBACK=1) never change the
# guest's actual system volume.  The real guest volume/mute value is recorded
# before the tests and re-checked at the end.
#
# Proven:
#   * OUT=... ./build.sh exits 0 and nativecc.dylib is arm64e with the
#     __DATA,__interpose section carrying 7 DisplayServices + 5 CoreAudio
#     entries (size 0xc0 = 12 * 16);
#   * an arm64e harness calling the real AudioObject* APIs has its volume
#     properties redirected to the mock daemon:
#       vmvc -> 0.5, volm -> 0.5, vold -> -6.0206 dB, mute -> 0,
#       HasProperty/IsPropertySettable/GetPropertyDataSize -> 1/1/4;
#   * writes: set 0.73 forwards volume.set 0.73 and read-back returns 0.73;
#     out-of-range writes are clamped (1.5 -> 1.0, -0.2 -> 0.0); mute is a
#     UInt32 property mapped to {"muted":true/false};
#   * non-volume properties are forwarded untouched (device name via 'lnam');
#   * with the daemon absent, Get falls back to the original CoreAudio value
#     and Set is rejected (never forwarded) under the test safety hook;
#   * without NATIVECC_FORCE the dylib self-gate rejects the harness program
#     name, so nothing is intercepted.
#
# Usage:
#   ./test-ncc-volume.sh
#   OUT=/some/dir ./test-ncc-volume.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NCC="$(cd "$HERE/.." && pwd)"
OUT="${OUT:-/tmp/ncc-vol-build}"
HARNESS="$OUT/test-ncc-volume"
SOCK="$OUT/mock-vol.sock"
MOCKLOG="$OUT/mock-vol.log"
MOCKREADY="$OUT/mock-vol.ready"
PASS=0
FAIL=0
MOCK_PID=""

pass() { printf 'PASS: %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$*"; FAIL=$((FAIL + 1)); }

json_field() {
    python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get(sys.argv[2], ""))' "$1" "$2"
}

mock_entries() {
    python3 - "$MOCKLOG" <<'PY'
import json, sys
try:
    lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
except FileNotFoundError:
    lines = []
for line in lines:
    if not line.strip():
        continue
    try:
        entry = json.loads(line)
    except ValueError:
        continue
    if str(entry.get("op", "")).startswith("volume."):
        print(json.dumps(entry))
PY
}

last_set_value() {
    mock_entries | python3 -c '
import json, sys
values = [json.loads(line).get("value") for line in sys.stdin if "value" in json.loads(line)]
print(values[-1] if values else "")'
}

last_set_muted() {
    mock_entries | python3 -c '
import json, sys
values = [json.loads(line).get("muted") for line in sys.stdin if "muted" in json.loads(line)]
print(values[-1] if values else "")'
}

start_mock() {
    rm -f "$SOCK" "$MOCKLOG" "$MOCKREADY"
    "$HERE/mock-volume-vmhostd.py" \
        --socket "$SOCK" --log "$MOCKLOG" --initial 0.5 \
        --ready-file "$MOCKREADY" --quiet >/dev/null 2>&1 &
    MOCK_PID=$!
    for _ in $(seq 1 200); do
        [ -f "$MOCKREADY" ] && return 0
        sleep 0.05
    done
    return 1
}

stop_mock() {
    if [ -n "$MOCK_PID" ] && kill -0 "$MOCK_PID" 2>/dev/null; then
        kill -TERM "$MOCK_PID" 2>/dev/null
        for _ in $(seq 1 100); do
            kill -0 "$MOCK_PID" 2>/dev/null || break
            sleep 0.02
        done
        kill -KILL "$MOCK_PID" 2>/dev/null
        wait "$MOCK_PID" 2>/dev/null
    fi
    MOCK_PID=""
}
trap 'stop_mock' EXIT

real_run() { # real_run <harness args...> (no injection at all)
    env -u DYLD_INSERT_LIBRARIES -u NATIVECC_FORCE -u NATIVECC_DEBUG \
        -u NATIVECC_TRACE -u VMHOSTD_SOCKET -u NATIVECC_VOLUME_NO_FALLBACK \
        "$HARNESS" "$@"
}

interposed_run() { # interposed_run <trace-file|""> <harness args...>
    local trace="${1:-/dev/null}"
    shift
    if [ "$trace" != "/dev/null" ]; then
        rm -f "$trace"
        env DYLD_INSERT_LIBRARIES="$OUT/nativecc.dylib" \
            NATIVECC_FORCE=1 NATIVECC_VOLUME_NO_FALLBACK=1 NATIVECC_DEBUG=1 \
            NATIVECC_TRACE="$trace" \
            VMHOSTD_SOCKET="$SOCK" "$HARNESS" "$@"
    else
        env DYLD_INSERT_LIBRARIES="$OUT/nativecc.dylib" \
            NATIVECC_FORCE=1 NATIVECC_VOLUME_NO_FALLBACK=1 \
            VMHOSTD_SOCKET="$SOCK" "$HARNESS" "$@"
    fi
}

approx() { # approx <actual> <expected> [tolerance]
    python3 -c '
import sys
try:
    actual = float(sys.argv[1]); expected = float(sys.argv[2])
    tolerance = float(sys.argv[3]) if len(sys.argv) > 3 else 1e-3
    sys.exit(0 if abs(actual - expected) <= tolerance else 1)
except (TypeError, ValueError):
    sys.exit(1)' "$@"
}

value_of() { # value_of <harness output>
    python3 -c '
import re, sys
text = sys.argv[1]
m = re.search(r"value=([-0-9.]+)", text)
print(m.group(1) if m else "")' "$1"
}

echo "nativecc volume module tests"
echo "  source:  $NCC"
echo "  out:     $OUT"
echo

echo "[build]"
if ! NCC_VOLUME_PROXY=1 OUT="$OUT" "$NCC/build.sh" >"$OUT/build.log" 2>&1; then
    tail -40 "$OUT/build.log"
    fail "build.sh"
    echo; echo "$FAIL failure(s)"; exit 1
fi
pass "OUT=$OUT ./build.sh exits 0"

if [ ! -f "$OUT/nativecc.dylib" ]; then
    fail "nativecc.dylib missing"
    echo; echo "$FAIL failure(s)"; exit 1
fi
file "$OUT/nativecc.dylib" | grep -q "arm64e" \
    && pass "nativecc.dylib is arm64e" \
    || fail "nativecc.dylib is not arm64e"
codesign --verify "$OUT/nativecc.dylib" >/dev/null 2>&1 \
    && pass "nativecc.dylib ad-hoc signature verifies" \
    || fail "nativecc.dylib signature"

INTERPOSE_SIZE=$(otool -l "$OUT/nativecc.dylib" | \
    awk '/sectname __interpose/{f=1} f && /size 0x/{print $2; exit}')
if [ "$INTERPOSE_SIZE" = "0x00000000000000c0" ]; then
    pass "__interpose section is 0xc0 (7 DisplayServices + 5 CoreAudio entries)"
else
    fail "__interpose section size is $INTERPOSE_SIZE, expected 0xc0"
fi
# The shipped dylib is universal (arm64 + arm64e), so dyld_info lists the
# CoreAudio binds once per slice: 5 per slice.
AUDIO_SLICES=$(lipo -archs "$OUT/nativecc.dylib" 2>/dev/null | wc -w | tr -d ' ')
[ -n "$AUDIO_SLICES" ] || AUDIO_SLICES=1
AUDIO_BINDS=$(dyld_info -fixups "$OUT/nativecc.dylib" 2>/dev/null | \
    grep -c "bind  CoreAudio/")
if [ "$AUDIO_BINDS" -eq $((5 * AUDIO_SLICES)) ]; then
    pass "CoreAudio interpose binds: 5 per slice (total $AUDIO_BINDS, slices=$AUDIO_SLICES)"
else
    fail "CoreAudio interpose binds: $AUDIO_BINDS, expected $((5 * AUDIO_SLICES))"
fi

echo
echo "[harness build]"
SDK=$(xcrun --sdk macosx --show-sdk-path)
if xcrun --sdk macosx clang -target arm64e-apple-macos12.0 -isysroot "$SDK" \
        -O1 -g -fblocks -Wall -Wextra -o "$HARNESS" "$HERE/test-ncc-volume.c" \
        -framework CoreAudio -framework CoreFoundation \
        >"$OUT/harness-build.log" 2>&1; then
    codesign --force --sign - "$HARNESS" >/dev/null 2>&1
    pass "volume harness builds (arm64e, links CoreAudio)"
else
    tail -20 "$OUT/harness-build.log"
    fail "volume harness build"
    echo; echo "$FAIL failure(s)"; exit 1
fi

echo
echo "[baseline: real CoreAudio, no injection]"
BASELINE=$(real_run get vmvc)
BASELINE_MUTE=$(real_run get mute)
REAL_VMVC=$(value_of "$BASELINE")
REAL_MUTE=$(real_run get mute | sed -n 's/.*value=\([0-9]*\).*/\1/p')
echo "  real guest volume=$REAL_VMVC mute=$REAL_MUTE"
if [ -n "$REAL_VMVC" ]; then
    pass "real default output device exposes 'vmvc' ($REAL_VMVC)"
else
    fail "real default output device has no 'vmvc' value"
fi

if ! start_mock; then
    fail "mock volume daemon starts"
    echo; echo "$FAIL failure(s)"; exit 1
fi
pass "mock volume daemon listens on $SOCK"

echo
echo "[read path: redirected to mock]"
OUTPUT=$(interposed_run "" get vmvc)
VMVC=$(value_of "$OUTPUT")
if [ "$VMVC" = "0.500000" ]; then
    pass "get 'vmvc' returns the mock host value 0.5 (was $REAL_VMVC natively)"
else
    fail "get 'vmvc' returned '$VMVC' (expected 0.500000); output: $OUTPUT"
fi
OUTPUT=$(interposed_run "" get volm)
[ "$(value_of "$OUTPUT")" = "0.500000" ] \
    && pass "get 'volm' (kAudioDevicePropertyVolumeScalar) -> 0.5" \
    || fail "get 'volm': $OUTPUT"
OUTPUT=$(interposed_run "" get vold)
DB=$(value_of "$OUTPUT")
python3 -c "import sys; db=float('${DB:-0}'); sys.exit(0 if abs(db - (-6.0206)) < 0.01 else 1)" \
    && pass "get 'vold' (decibels) -> 20*log10(0.5) = -6.0206 dB (got $DB)" \
    || fail "get 'vold': $DB"
OUTPUT=$(interposed_run "" get mute)
[ "$(value_of "$OUTPUT")" = "0" ] \
    && pass "get 'mute' -> 0" \
    || fail "get 'mute': $OUTPUT"

OUTPUT=$(interposed_run "" has vmvc)
case "$OUTPUT" in
    *"value=1"*) pass "AudioObjectHasProperty('vmvc') -> true" ;;
    *) fail "AudioObjectHasProperty('vmvc'): $OUTPUT" ;;
esac
OUTPUT=$(interposed_run "" settable vmvc)
case "$OUTPUT" in
    *"st=0"*"value=1"*) pass "AudioObjectIsPropertySettable('vmvc') -> true" ;;
    *) fail "AudioObjectIsPropertySettable('vmvc'): $OUTPUT" ;;
esac
OUTPUT=$(interposed_run "" size vmvc)
case "$OUTPUT" in
    *"st=0"*"size=4"*) pass "AudioObjectGetPropertyDataSize('vmvc') -> 4" ;;
    *) fail "AudioObjectGetPropertyDataSize('vmvc'): $OUTPUT" ;;
esac

echo
echo "[write path: clamping + read-back through the mock]"
OUTPUT=$(interposed_run "" set vmvc 0.73)
case "$OUTPUT" in
    *"st=0"*) pass "set 'vmvc' 0.73 returns noErr" ;;
    *) fail "set 'vmvc' 0.73: $OUTPUT" ;;
esac
sleep 0.3
SET_VALUE=$(last_set_value)
if approx "$SET_VALUE" 0.73 1e-4; then
    pass "mock received volume.set value=0.73"
else
    fail "mock last volume.set value='$SET_VALUE' (expected 0.73): $(mock_entries | tail -3)"
fi
OUTPUT=$(interposed_run "" get vmvc)
[ "$(value_of "$OUTPUT")" = "0.730000" ] \
    && pass "read-back after set returns 0.73" \
    || fail "read-back after set: $OUTPUT"

OUTPUT=$(interposed_run "" set vmvc 1.5)
sleep 0.3
SET_VALUE=$(last_set_value)
if approx "$SET_VALUE" 1.0 1e-4; then
    pass "out-of-range set 1.5 is clamped to 1.0 before forwarding"
else
    fail "clamp high: mock got '$SET_VALUE' (expected 1.0)"
fi
OUTPUT=$(interposed_run "" set vmvc -0.2)
sleep 0.3
SET_VALUE=$(last_set_value)
if approx "$SET_VALUE" 0.0 1e-4; then
    pass "out-of-range set -0.2 is clamped to 0.0 before forwarding"
else
    fail "clamp low: mock got '$SET_VALUE' (expected 0.0)"
fi

OUTPUT=$(interposed_run "" setmute 1)
sleep 0.3
MUTED=$(last_set_muted | tr 'A-Z' 'a-z')
if [ "$MUTED" = "true" ] || [ "$MUTED" = "1" ]; then
    pass "setmute 1 forwards volume.set muted=true"
else
    fail "setmute 1: mock muted='$MUTED'"
fi
OUTPUT=$(interposed_run "" get mute)
[ "$(value_of "$OUTPUT")" = "1" ] \
    && pass "get 'mute' after setmute 1 -> 1" \
    || fail "get 'mute' after setmute 1: $OUTPUT"
interposed_run "" setmute 0 >/dev/null
sleep 0.3
OUTPUT=$(interposed_run "" get mute)
[ "$(value_of "$OUTPUT")" = "0" ] \
    && pass "get 'mute' after setmute 0 -> 0" \
    || fail "get 'mute' after setmute 0: $OUTPUT"

echo
echo "[pass-through: non-volume properties stay native]"
OUTPUT=$(interposed_run "" forward)
case "$OUTPUT" in
    *"st=0"*"name=Apple Virtual Sound Device"*) pass "device name property 'lnam' forwarded to real CoreAudio" ;;
    *"st=0"*"name="*) pass "device name property 'lnam' forwarded (name=$(echo "$OUTPUT" | sed -n 's/.*name=//p'))" ;;
    *) fail "forward: $OUTPUT" ;;
esac

echo
echo "[daemon absent: original CoreAudio is used]"
stop_mock
TRACE="$OUT/fallback.trace"
OUTPUT=$(interposed_run "$TRACE" get vmvc)
FALLBACK_VALUE=$(value_of "$OUTPUT")
if [ -n "$REAL_VMVC" ] && [ "$FALLBACK_VALUE" = "$REAL_VMVC" ]; then
    pass "daemon absent: get returns the real CoreAudio value ($REAL_VMVC)"
else
    fail "daemon absent: get '$FALLBACK_VALUE', real was $REAL_VMVC"
fi
if grep -q "Volume: get vmvc fallback (no host value)" "$TRACE" 2>/dev/null; then
    pass "daemon absent: trace shows fallback to the original function"
else
    fail "daemon absent: no fallback trace"
fi
OUTPUT=$(interposed_run "" set vmvc 0.5)
case "$OUTPUT" in
    *"st=0"*) fail "daemon absent: set was forwarded to real CoreAudio (would change guest volume)" ;;
    *) pass "daemon absent: set is rejected by the no-fallback test hook" ;;
esac

echo
echo "[self-gate: NATIVECC_FORCE is required for the harness program name]"
TRACE="$OUT/gate.trace"
rm -f "$TRACE"
env DYLD_INSERT_LIBRARIES="$OUT/nativecc.dylib" \
    NATIVECC_DEBUG=1 NATIVECC_TRACE="$TRACE" \
    VMHOSTD_SOCKET="$SOCK" "$HARNESS" get vmvc >/dev/null 2>&1
if grep -q "inactive: progname" "$TRACE" 2>/dev/null; then
    pass "without NATIVECC_FORCE the self-gate rejects the harness program name"
else
    fail "self-gate did not reject the harness program name"
fi
if grep -q "Volume: hooks installed" "$TRACE" 2>/dev/null; then
    fail "volume hooks installed despite the self-gate"
else
    pass "volume hooks are not installed when the self-gate rejects the process"
fi

echo
echo "[safety: real guest volume/mute untouched]"
AFTER=$(real_run get vmvc)
AFTER_VMVC=$(value_of "$AFTER")
AFTER_MUTE=$(real_run get mute | sed -n 's/.*value=\([0-9]*\).*/\1/p')
if [ "$AFTER_VMVC" = "$REAL_VMVC" ] && [ "$AFTER_MUTE" = "$REAL_MUTE" ]; then
    pass "guest system volume/mute unchanged ($AFTER_VMVC / $AFTER_MUTE)"
else
    fail "guest volume changed: was $REAL_VMVC/$REAL_MUTE, now $AFTER_VMVC/$AFTER_MUTE"
fi

echo
echo "$PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then
    echo "TESTS FAILED"
    exit 1
fi
echo "ALL TESTS PASSED"
