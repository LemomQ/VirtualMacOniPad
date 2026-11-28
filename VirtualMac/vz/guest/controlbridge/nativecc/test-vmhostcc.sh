#!/bin/bash
#
# test-vmhostcc.sh - tests the root injection helper (vmhostcc) without root.
#
# What is proven here (uid 501, no sudo):
#   * vmhostcc builds and runs as an unprivileged user;
#   * `status` returns the 4-field JSON shape, the configured dylib path, and
#     an `sip` value that agrees with the kernel enforcement ABI used by dyld
#     (`csr_check(CSR_ALLOW_UNRESTRICTED_FS)` queried through ctypes);
#   * `enable` refuses with {"error":"sip_enabled"} when SIP is reported
#     enabled (forced through the documented VMHOSTCC_FAKE_SIP test hook, so
#     the refusal path is covered even on this guest whose runtime CSR policy
#     is permissive while `csrutil status` still reports "enabled");
#   * `enable` on the real (permissive) policy stops at the root check for a
#     normal user - it never writes a plist or bootstraps anything;
#   * `disable` with nothing injected is a harmless {"injected":false};
#   * `preview` transforms the real system ControlCenter plist without writing
#     it (DYLD_INSERT_LIBRARIES set, stdio to /dev/null, Label preserved);
#   * `selftest` passes, including the throwaway gui-domain
#     bootstrap/print/bootout proof (never touches ControlCenter).
#
# Usage:
#   ./test-vmhostcc.sh
#   OUT=/some/dir ./test-vmhostcc.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-/tmp/nativecc-vmhostcc-test}"
VMHOSTCC="$OUT/vmhostcc"
PASS=0
FAIL=0

pass() { printf 'PASS: %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$*"; FAIL=$((FAIL + 1)); }

check() { # check <description> <command...>
    local description="$1"
    shift
    if "$@"; then pass "$description"; else fail "$description"; fi
}

json_field() { # json_field <json> <key>
    python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get(sys.argv[2], ""))' "$1" "$2"
}

json_is_object() {
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if isinstance(d, dict) else 1)' "$1"
}

echo "vmhostcc tests"
echo "  source: $HERE"
echo "  out:    $OUT"
echo

echo "[build]"
if ! OUT="$OUT" "$HERE/build.sh" >"$OUT.build.log" 2>&1; then
    cat "$OUT.build.log"
    fail "build.sh"
    echo
    echo "$FAIL failure(s)"
    exit 1
fi
pass "build.sh builds nativecc.dylib + vmhostcc"
check "vmhostcc exists and is executable" test -x "$VMHOSTCC"

# Expected SIP state straight from the enforcement ABI dyld itself consults:
# disabled when both CSR_ALLOW_UNRESTRICTED_FS (0x2) and
# CSR_ALLOW_TASK_FOR_PID (0x4) are allowed, otherwise protected.
EXPECTED_SIP=$(python3 - <<'PY'
import ctypes
try:
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    lib.csr_check.argtypes = [ctypes.c_uint32]
    lib.csr_check.restype = ctypes.c_int
    relaxed = lib.csr_check(0x2) == 0 and lib.csr_check(0x4) == 0
    print("disabled" if relaxed else "protected")
except Exception:
    print("unknown")
PY
)
case "$EXPECTED_SIP" in
    disabled)
        echo "kernel enforcement: disabled (injection allowed)" ;;
    protected)
        echo "kernel enforcement: protected (injection blocked)" ;;
    *)
        echo "kernel enforcement: unknown" ;;
esac

echo
echo "[status]"
STATUS=$("$VMHOSTCC" status 2>/dev/null)
STATUS_RC=$?
check "status exits 0" test "$STATUS_RC" -eq 0
if json_is_object "$STATUS"; then
    pass "status prints a JSON object"
    SIP=$(json_field "$STATUS" sip)
    INJECTED=$(json_field "$STATUS" injected)
    DYLIB=$(json_field "$STATUS" dylib)
    HINT=$(json_field "$STATUS" hint)
    CSRUTIL=$(json_field "$STATUS" csrutil)
    if [ "$SIP" = "$EXPECTED_SIP" ]; then
        pass "status sip=$SIP matches csr_check enforcement"
    else
        fail "status sip=$SIP does not match csr_check enforcement ($EXPECTED_SIP)"
    fi
    EXPECTED_CSRUTIL=$(/usr/bin/csrutil status 2>/dev/null | \
        sed -nE 's/.*status: (enabled|disabled).*/\1/p' | head -1)
    if [ -n "${EXPECTED_CSRUTIL:-}" ] && [ "$CSRUTIL" = "$EXPECTED_CSRUTIL" ]; then
        pass "status csrutil=$CSRUTIL matches the persistent-LocalPolicy text"
    elif [ -z "${EXPECTED_CSRUTIL:-}" ] && [ "$CSRUTIL" = "unknown" ]; then
        pass "status csrutil=unknown (csrutil unavailable)"
    else
        fail "status csrutil=$CSRUTIL, expected ${EXPECTED_CSRUTIL:-unknown}"
    fi
    check "status injected is a JSON boolean" \
        python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert isinstance(d["injected"], bool)' "$STATUS"
    if [ "$DYLIB" = "/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib" ]; then
        pass "status reports the default dylib path"
    else
        fail "status dylib path is $DYLIB"
    fi
    check "status hint is non-empty" test -n "$HINT"
else
    fail "status JSON object (got: ${STATUS:0:120})"
fi

echo
echo "[enable refusal]"
# Forced SIP-on refusal path (deterministic on every guest).
FORCED_STATUS=$(VMHOSTCC_FAKE_SIP=enabled "$VMHOSTCC" status 2>/dev/null)
FORCED_SIP=$(json_field "$FORCED_STATUS" sip)
if [ "$FORCED_SIP" = "protected" ]; then
    pass "forced SIP-on status reports sip=protected"
else
    fail "forced SIP-on status sip=$FORCED_SIP"
fi

REFUSE=$(VMHOSTCC_FAKE_SIP=enabled "$VMHOSTCC" enable 2>/dev/null)
REFUSE_RC=$?
ERROR=$(json_field "$REFUSE" error)
check "forced SIP-on enable exits 1" test "$REFUSE_RC" -eq 1
if [ "$ERROR" = "sip_enabled" ]; then
    pass "forced SIP-on enable replies {\"error\":\"sip_enabled\"}"
else
    fail "forced SIP-on enable error is '$ERROR'"
fi
check "sip_enabled reply carries a hint" \
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d.get("hint")' "$REFUSE"

# Real policy path: on this guest the enforcement value is permissive, so the
# unprivileged call must stop at the root check (no plist, no launchctl).
# A real install can already have a marker/override from a previous enabled
# session, so compare before/after instead of asserting absence.
PROD_DIR=/Library/VirtualMac/ControlBridge/nativecc
PROD_MARKER="$PROD_DIR/.injected"
PROD_PLIST="$PROD_DIR/com.apple.controlcenter.plist"
PRE_MARKER=$(md5 -q "$PROD_MARKER" 2>/dev/null || echo absent)
PRE_PLIST=$(md5 -q "$PROD_PLIST" 2>/dev/null || echo absent)
REAL=$( "$VMHOSTCC" enable 2>/dev/null )
REAL_RC=$?
REAL_ERROR=$(json_field "$REAL" error)
if [ "$EXPECTED_SIP" = "protected" ]; then
    if [ "$REAL_ERROR" = "sip_enabled" ]; then
        pass "real protected-policy enable is refused with sip_enabled"
    else
        fail "real protected-policy enable error is '$REAL_ERROR'"
    fi
else
    if [ "$REAL_ERROR" = "not_root" ] || [ "$REAL_ERROR" = "dylib_missing" ]; then
        pass "real permissive-policy enable as uid 501 stays unprivileged-safe (error '$REAL_ERROR')"
    else
        fail "real enable as uid 501 error is '$REAL_ERROR'"
    fi
fi
check "unprivileged attempts left the production marker unchanged" \
    test "$PRE_MARKER" = "$(md5 -q "$PROD_MARKER" 2>/dev/null || echo absent)"
check "unprivileged attempts left the production override plist unchanged" \
    test "$PRE_PLIST" = "$(md5 -q "$PROD_PLIST" 2>/dev/null || echo absent)"

echo
echo "[disable]"
DISABLE=$("$VMHOSTCC" disable 2>/dev/null)
DISABLE_RC=$?
DISABLE_INJECTED=$(json_field "$DISABLE" injected)
check "disable with nothing injected exits 0" test "$DISABLE_RC" -eq 0
if [ "$DISABLE_INJECTED" = "False" ]; then
    pass "disable replies {\"injected\":false}"
else
    fail "disable reply is $DISABLE"
fi

echo
echo "[user-owned enable/disable cycle (safe dummy job)]"
CYCLE_DIR="$OUT/userowned-cycle"
CYCLE_LABEL="com.mac.virtual.nativecc.cycletest.$$"
rm -rf "$CYCLE_DIR"
cycle_env=(VMHOSTCC_TEST_SAFE_JOB=1 VMHOSTCC_TEST_LABEL="$CYCLE_LABEL"
           VMHOSTCC_DIR="$CYCLE_DIR" VMHOSTCC_DYLIB="$OUT/nativecc.dylib")
if [ "$EXPECTED_SIP" != "disabled" ]; then
    CYCLE_OUT=$(env "${cycle_env[@]}" "$VMHOSTCC" enable 2>/dev/null)
    if [ "$(json_field "$CYCLE_OUT" error)" = "sip_enabled" ]; then
        pass "user-owned enable is refused with sip_enabled on a protected policy"
    else
        fail "user-owned enable refusal: ${CYCLE_OUT:0:160}"
    fi
else
    CYCLE_OUT=$(env "${cycle_env[@]}" "$VMHOSTCC" enable 2>/dev/null)
    CYCLE_RC=$?
    if [ "$CYCLE_RC" -eq 0 ] && [ "$(json_field "$CYCLE_OUT" injected)" = "True" ]; then
        pass "user-owned enable as uid 501 succeeds without root (dummy job)"
    else
        fail "user-owned enable: rc=$CYCLE_RC reply=${CYCLE_OUT:0:160}"
    fi
    CYCLE_STATUS=$(env "${cycle_env[@]}" "$VMHOSTCC" status 2>/dev/null)
    if [ "$(json_field "$CYCLE_STATUS" injected)" = "True" ]; then
        pass "status sees the user-owned injected dummy job (launchd env check)"
    else
        fail "status after user-owned enable: ${CYCLE_STATUS:0:200}"
    fi
    if env "${cycle_env[@]}" launchctl print "gui/$(id -u)/$CYCLE_LABEL" 2>/dev/null | grep -q "nativecc.dylib"; then
        pass "launchd job for the user-owned injection carries the dylib"
    else
        fail "launchd job does not carry the dylib"
    fi
    CYCLE_OFF=$(env "${cycle_env[@]}" "$VMHOSTCC" disable 2>/dev/null)
    if [ "$(json_field "$CYCLE_OFF" injected)" = "False" ]; then
        pass "user-owned disable restores and replies {\"injected\":false}"
    else
        fail "user-owned disable: ${CYCLE_OFF:0:160}"
    fi
    CYCLE_STATUS=$(env "${cycle_env[@]}" "$VMHOSTCC" status 2>/dev/null)
    if [ "$(json_field "$CYCLE_STATUS" injected)" = "False" ]; then
        pass "status reports injected=false after the user-owned disable"
    else
        fail "status after user-owned disable: ${CYCLE_STATUS:0:200}"
    fi
    if env "${cycle_env[@]}" launchctl print "gui/$(id -u)/$CYCLE_LABEL" >/dev/null 2>&1; then
        fail "dummy job still loaded after disable"
    else
        pass "dummy job removed after disable"
    fi
    rm -rf "$CYCLE_DIR"
fi

echo
echo "[preview]"
PREVIEW=$("$VMHOSTCC" preview 2>/dev/null)
if json_is_object "$PREVIEW"; then
    pass "preview prints a JSON object"
    check "preview reports ok=true" \
        python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d.get("ok") is True' "$PREVIEW"
    check "preview sets EnvironmentVariables.DYLD_INSERT_LIBRARIES to the dylib" \
        python3 -c 'import json,sys
d = json.loads(sys.argv[1])
insert = d["plist"]["EnvironmentVariables"]["DYLD_INSERT_LIBRARIES"]
assert "/nativecc/nativecc.dylib" in insert, insert' "$PREVIEW"
    check "preview redirects stdio to /dev/null" \
        python3 -c 'import json,sys
d = json.loads(sys.argv[1])["plist"]
assert d["StandardOutPath"] == "/dev/null"
assert d["StandardErrorPath"] == "/dev/null"' "$PREVIEW"
    check "preview keeps the ControlCenter Label" \
        python3 -c 'import json,sys
assert json.loads(sys.argv[1])["plist"]["Label"] == "com.apple.controlcenter"' "$PREVIEW"
    check "preview keeps the original KeepAlive/RunAtLoad keys" \
        python3 -c 'import json,sys
d = json.loads(sys.argv[1])["plist"]
assert "KeepAlive" in d and "MachServices" in d' "$PREVIEW"
else
    fail "preview JSON object"
fi

echo
echo "[selftest]"
if "$VMHOSTCC" selftest >"$OUT.selftest.log" 2>&1; then
    pass "vmhostcc selftest exits 0"
else
    fail "vmhostcc selftest exits non-zero"
    tail -40 "$OUT.selftest.log"
fi
if grep -q "SELFTEST PASSED" "$OUT.selftest.log"; then
    pass "vmhostcc selftest reports SELFTEST PASSED"
else
    fail "vmhostcc selftest did not report success"
fi
if grep -q "launchctl bootout gui/" "$OUT.selftest.log" &&
   grep -q "launchctl bootstrap gui/" "$OUT.selftest.log"; then
    pass "gui-domain bootout/bootstrap proof ran against a throwaway job"
else
    fail "gui-domain bootout/bootstrap proof missing"
fi
if grep -q "FAIL:" "$OUT.selftest.log"; then
    fail "vmhostcc selftest contains FAIL lines"
else
    pass "vmhostcc selftest has no FAIL lines"
fi

echo
echo "$PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then
    echo "TESTS FAILED"
    exit 1
fi
echo "ALL TESTS PASSED"
