#!/bin/bash
#
# test-vmhostd-nativecc.sh - integration test for the local nativecc.* ops.
#
# Runs the *repo-built* vmhostd as uid 501 with an explicit /tmp unix socket and
# a non-conflicting vsock port (never 9960 while the installed daemon owns it),
# then drives it with the repo-built vmhostctl.  Also uses the repo-built
# vmhostcc through $VMHOSTCC_PATH, so the daemon -> helper contract is tested
# end to end.  No host app is connected, so every relay op returns
# host_unavailable: the real iPad and the installed ControlCenter are never
# touched.
#
# Covered:
#   * nativecc.status shape (4 fields) through the vmhostcc helper;
#   * nativecc.enable -> {"error":"sip_enabled"} (forced SIP-on test hook)
#     while the helper is present, and not_root on the real permissive policy
#     for uid 501;
#   * nativecc.disable -> {"injected":false};
#   * inline status fallback when vmhostcc is missing;
#   * nativecc.* ops are never relayed (ping/brightness.get still return
#     host_unavailable with no host);
#   * unix socket mode 0666 for a non-root daemon (0660 root:staff when root);
#   * vmhostd --self-test still passes.
#
# Usage:
#   ./test-vmhostd-nativecc.sh
#   OUT=/some/dir ./test-vmhostd-nativecc.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTROLBRIDGE="$(cd "$HERE/.." && pwd)"
OUT="${OUT:-/tmp/nativecc-vmhostd-test}"
CB="$OUT/cb"
NCC="$OUT/nativecc"
RUN="$OUT/run"
SOCKET="$RUN/control.sock"
PIDFILE="$RUN/control.pid"
LOG="$RUN/vmhostd.log"
PORT=$(( (RANDOM % 20000) + 24000 ))
DAEMON_PID=""
PASS=0
FAIL=0
# A real install can already have a marker in the production directory; take a
# snapshot so the safety check asserts "unchanged" rather than "absent".
PROD_MARKER=/Library/VirtualMac/ControlBridge/nativecc/.injected
PRE_PROD_MARKER=$(md5 -q "$PROD_MARKER" 2>/dev/null || echo absent)

pass() { printf 'PASS: %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$*"; FAIL=$((FAIL + 1)); }

json_field() {
    python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get(sys.argv[2], ""))' "$1" "$2"
}

json_is_object() {
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if isinstance(d, dict) else 1)' "$1"
}

ctl() { # ctl <json>
    VMHOSTD_SOCKET="$SOCKET" "$CB/vmhostctl" --raw "$1" 2>/dev/null
}

start_daemon() { # start_daemon <env assignments...>
    rm -f "$SOCKET" "$PIDFILE"
    env "$@" "$CB/vmhostd" --socket "$SOCKET" --pidfile "$PIDFILE" \
        --log "$LOG" --port "$PORT" >"$RUN/daemon.stdout" 2>&1 &
    DAEMON_PID=$!
    for _ in $(seq 1 200); do
        [ -S "$SOCKET" ] && return 0
        if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
            break
        fi
        sleep 0.05
    done
    echo "vmhostd failed to start; log:"
    tail -20 "$LOG" 2>/dev/null || cat "$RUN/daemon.stdout"
    return 1
}

stop_daemon() {
    if [ -n "$DAEMON_PID" ] && kill -0 "$DAEMON_PID" 2>/dev/null; then
        kill -TERM "$DAEMON_PID" 2>/dev/null
        for _ in $(seq 1 100); do
            kill -0 "$DAEMON_PID" 2>/dev/null || break
            sleep 0.05
        done
        kill -KILL "$DAEMON_PID" 2>/dev/null
        wait "$DAEMON_PID" 2>/dev/null
    fi
    DAEMON_PID=""
}
trap 'stop_daemon' EXIT

mkdir -p "$RUN"
echo "vmhostd nativecc local-op tests"
echo "  source: $CONTROLBRIDGE"
echo "  out:    $OUT"
echo "  socket: $SOCKET"
echo "  port:   $PORT (vsock, non-conflicting)"
echo

echo "[build]"
if ! OUT="$CB" "$CONTROLBRIDGE/build.sh" >"$OUT/cb-build.log" 2>&1; then
    tail -30 "$OUT/cb-build.log"
    fail "controlbridge build.sh"
    echo; echo "$FAIL failure(s)"; exit 1
fi
pass "controlbridge build.sh builds vmhostd + vmhostctl"

if ! OUT="$NCC" "$HERE/build.sh" >"$OUT/ncc-build.log" 2>&1; then
    tail -30 "$OUT/ncc-build.log"
    fail "nativecc build.sh"
    echo; echo "$FAIL failure(s)"; exit 1
fi
pass "nativecc build.sh builds nativecc.dylib + vmhostcc"

echo
echo "[vmhostd --self-test]"
if "$CB/vmhostd" --self-test >"$OUT/vmhostd-selftest.log" 2>&1; then
    pass "vmhostd --self-test exits 0"
else
    fail "vmhostd --self-test exits non-zero"
    tail -40 "$OUT/vmhostd-selftest.log"
fi
if grep -q "SELF-TEST PASSED" "$OUT/vmhostd-selftest.log"; then
    pass "vmhostd --self-test reports SELF-TEST PASSED"
else
    fail "vmhostd --self-test did not report success"
fi
if grep -q "nativecc.status: inline fallback returns the 5-field JSON shape" \
        "$OUT/vmhostd-selftest.log"; then
    pass "vmhostd self-test covers nativecc local ops"
else
    fail "vmhostd self-test does not cover nativecc local ops"
fi

echo
echo "[phase 1: helper present, SIP forced enabled]"
if ! start_daemon VMHOSTCC_PATH="$NCC/vmhostcc" VMHOSTCC_FAKE_SIP=enabled; then
    fail "vmhostd starts (helper present, fake SIP enabled)"
else
    pass "vmhostd starts (helper present, fake SIP enabled)"
    MODE=$(stat -f '%Lp' "$SOCKET" 2>/dev/null)
    if [ "$MODE" = "666" ]; then
        pass "non-root daemon socket mode is 0666 (root daemon uses 0660 root:staff)"
    else
        fail "socket mode is $MODE, expected 666 for a non-root daemon"
    fi

    STATUS=$(ctl '{"op":"nativecc.status"}')
    if json_is_object "$STATUS"; then
        pass "nativecc.status returns a JSON object"
        SIP=$(json_field "$STATUS" sip)
        DYLIB=$(json_field "$STATUS" dylib)
        HINT=$(json_field "$STATUS" hint)
        if [ "$SIP" = "protected" ]; then
            pass "nativecc.status sip=protected (helper + forced SIP)"
        else
            fail "nativecc.status sip=$SIP, expected protected"
        fi
        if [ "$DYLIB" = "/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib" ]; then
            pass "nativecc.status dylib is the production path"
        else
            fail "nativecc.status dylib=$DYLIB"
        fi
        check_python=$(python3 -c 'import json,sys
d = json.loads(sys.argv[1])
assert isinstance(d.get("injected"), bool), d
assert isinstance(d.get("hint"), str) and d["hint"], d
assert d.get("csrutil") in ("enabled", "disabled", "unknown"), d' "$STATUS" 2>&1)
        if [ $? -eq 0 ]; then
            pass "nativecc.status injected/hint/csrutil field types are valid"
        else
            fail "nativecc.status field types: $check_python"
        fi
    else
        fail "nativecc.status JSON object (got: ${STATUS:0:120})"
    fi

    ENABLE=$(ctl '{"op":"nativecc.enable"}')
    ENABLE_RC=$?
    ENABLE_ERROR=$(json_field "$ENABLE" error)
    if [ "$ENABLE_ERROR" = "sip_enabled" ]; then
        pass "nativecc.enable is refused locally with sip_enabled"
    else
        fail "nativecc.enable error is '$ENABLE_ERROR' (reply: ${ENABLE:0:160})"
    fi
    if [ "$ENABLE_RC" -eq 1 ]; then
        pass "vmhostctl exits 1 on the sip_enabled error reply"
    else
        fail "vmhostctl exit code for sip_enabled is $ENABLE_RC"
    fi
    if json_field "$ENABLE" hint | grep -q .; then
        pass "nativecc.enable sip_enabled reply carries a hint"
    else
        fail "nativecc.enable sip_enabled reply has no hint"
    fi

    DISABLE=$(ctl '{"op":"nativecc.disable"}')
    if [ "$(json_field "$DISABLE" injected)" = "False" ]; then
        pass "nativecc.disable replies {\"injected\":false}"
    else
        fail "nativecc.disable reply is ${DISABLE:0:160}"
    fi

    UNKNOWN=$(ctl '{"op":"nativecc.bogus"}')
    if [ "$(json_field "$UNKNOWN" error)" = "nativecc_unknown_op" ]; then
        pass "unknown nativecc.* op is rejected locally"
    else
        fail "unknown nativecc.* op reply is ${UNKNOWN:0:160}"
    fi

    PING=$(ctl '{"op":"ping"}')
    if [ "$(json_field "$PING" error)" = "host_unavailable" ]; then
        pass "relay unchanged: ping still returns host_unavailable locally"
    else
        fail "relay changed: ping reply is ${PING:0:160}"
    fi

    BRIGHT=$(ctl '{"op":"brightness.get"}')
    if [ "$(json_field "$BRIGHT" error)" = "host_unavailable" ]; then
        pass "relay unchanged: brightness.get is not answered locally"
    else
        fail "brightness.get reply is ${BRIGHT:0:160}"
    fi

    stop_daemon
fi

echo
echo "[phase 2: helper present, real runtime SIP policy]"
if ! start_daemon VMHOSTCC_PATH="$NCC/vmhostcc"; then
    fail "vmhostd starts (real SIP policy)"
else
    pass "vmhostd starts (real SIP policy)"
    STATUS=$(ctl '{"op":"nativecc.status"}')
    SIP=$(json_field "$STATUS" sip)
    EXPECTED_SIP=$(python3 - <<'PY'
import ctypes
lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
lib.csr_check.argtypes = [ctypes.c_uint32]
lib.csr_check.restype = ctypes.c_int
relaxed = lib.csr_check(0x2) == 0 and lib.csr_check(0x4) == 0
print("disabled" if relaxed else "protected")
PY
)
    if [ "$SIP" = "$EXPECTED_SIP" ]; then
        pass "nativecc.status sip=$SIP matches the csr_check enforcement value"
    else
        fail "nativecc.status sip=$SIP, expected $EXPECTED_SIP"
    fi

    ENABLE=$(ctl '{"op":"nativecc.enable"}')
    ENABLE_ERROR=$(json_field "$ENABLE" error)
    if [ "$EXPECTED_SIP" = "protected" ]; then
        if [ "$ENABLE_ERROR" = "sip_enabled" ]; then
            pass "nativecc.enable refused with sip_enabled (SIP protected)"
        else
            fail "nativecc.enable error is '$ENABLE_ERROR'"
        fi
    else
        if [ "$ENABLE_ERROR" = "not_root" ] || [ "$ENABLE_ERROR" = "dylib_missing" ]; then
            pass "nativecc.enable on permissive policy stays unprivileged-safe for uid 501 (error '$ENABLE_ERROR')"
        else
            fail "nativecc.enable as uid 501 error is '$ENABLE_ERROR'"
        fi
    fi
    stop_daemon
fi

echo
echo "[phase 3: inline status fallback (no helper)]"
if ! start_daemon VMHOSTCC_PATH=/nonexistent/vmhostcc; then
    fail "vmhostd starts (missing helper)"
else
    pass "vmhostd starts (missing helper)"
    STATUS=$(ctl '{"op":"nativecc.status"}')
    if json_is_object "$STATUS"; then
        pass "inline fallback still returns a JSON object"
        SIP=$(json_field "$STATUS" sip)
        if [ "$SIP" = "disabled" ] || [ "$SIP" = "protected" ] || [ "$SIP" = "unknown" ]; then
            pass "inline fallback sip=$SIP (valid enforcement value)"
        else
            fail "inline fallback sip=$SIP"
        fi
        if [ "$(json_field "$STATUS" csrutil)" != "" ]; then
            pass "inline fallback includes the csrutil diagnostic field"
        else
            fail "inline fallback is missing the csrutil field"
        fi
        if json_field "$STATUS" dylib | grep -q "nativecc.dylib"; then
            pass "inline fallback reports the dylib path"
        else
            fail "inline fallback dylib: ${STATUS:0:160}"
        fi
        if [ "$(json_field "$STATUS" error)" = "" ]; then
            pass "inline fallback is not an error reply"
        else
            fail "inline fallback replied with an error"
        fi
    else
        fail "inline fallback JSON object (got: ${STATUS:0:120})"
    fi

    ENABLE=$(ctl '{"op":"nativecc.enable"}')
    if [ "$(json_field "$ENABLE" error)" = "nativecc_unavailable" ]; then
        pass "nativecc.enable without helper replies nativecc_unavailable"
    else
        fail "nativecc.enable without helper reply: ${ENABLE:0:160}"
    fi
    stop_daemon
fi

echo
echo "[phase 4: user-owned enable through vmhostd (safe dummy job)]"
SJ_LABEL="com.mac.virtual.nativecc.daemontest.$$"
SJ_DIR="$RUN/safejob"
SJ_ENV=(VMHOSTCC_TEST_SAFE_JOB=1 VMHOSTCC_TEST_LABEL="$SJ_LABEL"
        VMHOSTCC_DIR="$SJ_DIR" VMHOSTCC_DYLIB="$NCC/nativecc.dylib")
rm -rf "$SJ_DIR"
if [ "$EXPECTED_SIP" != "disabled" ]; then
    pass "skip phase 4: enforcement policy is protected on this guest"
else
    if ! start_daemon VMHOSTCC_PATH="$NCC/vmhostcc" "${SJ_ENV[@]}"; then
        fail "vmhostd starts with the user-owned safe-job environment"
    else
        pass "vmhostd starts with the user-owned safe-job environment"
        ENABLE=$(ctl '{"op":"nativecc.enable"}')
        ENABLE_RC=$?
        if [ "$ENABLE_RC" -eq 0 ] && [ "$(json_field "$ENABLE" injected)" = "True" ]; then
            pass "nativecc.enable through vmhostd performs the user-owned injection"
        else
            fail "nativecc.enable through vmhostd: rc=$ENABLE_RC ${ENABLE:0:160}"
        fi
        STATUS=$(ctl '{"op":"nativecc.status"}')
        if [ "$(json_field "$STATUS" injected)" = "True" ]; then
            pass "nativecc.status reports injected=true through vmhostd"
        else
            fail "nativecc.status after enable: ${STATUS:0:200}"
        fi
        if [ "$(json_field "$STATUS" dylib)" = "$NCC/nativecc.dylib" ]; then
            pass "nativecc.status reports the user-owned dylib path"
        else
            fail "nativecc.status dylib: ${STATUS:0:200}"
        fi
        if VMHOSTD_SOCKET="$SOCKET" "$CB/vmhostctl" --raw '{"op":"nativecc.disable"}' 2>/dev/null | grep -q '"injected":false'; then
            pass "nativecc.disable through vmhostd restores the dummy job"
        else
            fail "nativecc.disable through vmhostd"
        fi
        STATUS=$(ctl '{"op":"nativecc.status"}')
        if [ "$(json_field "$STATUS" injected)" = "False" ]; then
            pass "nativecc.status reports injected=false after disable"
        else
            fail "nativecc.status after disable: ${STATUS:0:200}"
        fi
        stop_daemon
        if launchctl print "gui/$(id -u)/$SJ_LABEL" >/dev/null 2>&1; then
            fail "dummy job still loaded after disable"
            launchctl bootout "gui/$(id -u)/$SJ_LABEL" >/dev/null 2>&1 || true
        else
            pass "dummy job removed after disable"
        fi
        rm -rf "$SJ_DIR"
    fi
fi

echo
echo "[safety]"
if [ "$PRE_PROD_MARKER" = "$(md5 -q "$PROD_MARKER" 2>/dev/null || echo absent)" ]; then
    pass "the production marker was left unchanged"
else
    fail "test modified /Library/VirtualMac/ControlBridge/nativecc/.injected"
fi
if grep -q "9960" "$RUN/daemon.stdout" 2>/dev/null; then
    fail "daemon bound the production vsock port"
else
    pass "daemon never bound the production vsock port 9960"
fi

echo
echo "$PASS passed, $FAIL failed"
if [ "$FAIL" -ne 0 ]; then
    echo "TESTS FAILED"
    exit 1
fi
echo "ALL TESTS PASSED"
