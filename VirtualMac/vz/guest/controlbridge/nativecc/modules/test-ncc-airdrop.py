#!/usr/bin/env python3
"""test-ncc-airdrop.py - functional tests for the nativecc AirDrop module.

Everything here is guest-local: the tests build nativecc.dylib, load it into a
throwaway arm64e harness, and talk to an in-process mock of the vmhostd unix
socket.  They never touch the live vmhostd, the live ControlCenter, or a real
AirDrop radio.

What is proven:
  * nativecc.dylib builds arm64e and the AirDrop module's swizzles are installed
    in SFAirDropDiscoveryController (discoverableMode get/set) and
    SFWirelessSettingsController (isWifiEnabled / isBluetoothEnabled);
  * airdrop.get is sent to the daemon and the reply drives
    -discoverableMode (mock reports contactsOnly -> guest reads 1);
  * -setDiscoverableMode:2 is forwarded as
    {"op":"airdrop.set","discoverable":"everyone"} and the read-back observes 2;
  * with the daemon absent the module logs the failure and returns the original
    Sharing value instead of hanging or crashing.

Usage:
  ./test-ncc-airdrop.py              # build into a temp dir and test
  OUT=/path/to/out ./test-ncc-airdrop.py --skip-build
  ./test-ncc-airdrop.py --keep
"""

import argparse
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
NATIVECC_DIR = os.path.dirname(HERE)
BUILD_SH = os.path.join(NATIVECC_DIR, "build.sh")
HARNESS_SRC = os.path.join(HERE, "test-ncc-airdrop-harness.mm")
DYLIB_NAME = "nativecc.dylib"
HARNESS_NAME = "test-ncc-airdrop"

failures = []
checks = 0


def check(condition, description, detail=""):
    global checks
    checks += 1
    if condition:
        print(f"PASS: {description}")
        return True
    print(f"FAIL: {description}" + (f" ({detail})" if detail else ""))
    failures.append(description)
    return False


def run(command, env=None, timeout=300):
    return subprocess.run(command, env=env, timeout=timeout,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True)


def sdk_path():
    return run(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()


def build_dylib(out_dir):
    env = dict(os.environ)
    env["OUT"] = out_dir
    result = run(["bash", BUILD_SH], env=env)
    if result.returncode != 0:
        print(result.stdout[-3000:])
        print(result.stderr[-3000:])
    check(result.returncode == 0, "build.sh produces nativecc.dylib (arm64e)")
    dylib = os.path.join(out_dir, DYLIB_NAME)
    if not check(os.path.isfile(dylib), f"{DYLIB_NAME} exists"):
        return dylib
    archs = run(["lipo", "-archs", dylib]).stdout.strip()
    check("arm64e" in archs, "nativecc.dylib is arm64e", archs)
    return dylib


def build_harness(out_dir):
    sdk = sdk_path()
    harness = os.path.join(out_dir, HARNESS_NAME)
    command = [
        "xcrun", "--sdk", "macosx", "clang",
        "-x", "objective-c",
        "-target", "arm64e-apple-macos12.0",
        "-isysroot", sdk,
        "-O1", "-g", "-fblocks", "-fno-objc-arc", "-Wall", "-Wextra",
        "-Wno-unused-parameter",
        "-o", harness, HARNESS_SRC,
        "-F", f"{sdk}/System/Library/PrivateFrameworks",
        "-framework", "Sharing",
        "-framework", "DisplayServices",
        "-framework", "Foundation",
    ]
    result = run(command)
    if result.returncode != 0:
        print(result.stdout[-3000:])
        print(result.stderr[-3000:])
    check(result.returncode == 0, "AirDrop test harness builds (arm64e)")
    if result.returncode == 0:
        run(["codesign", "--force", "--sign", "-", harness])
    return harness


class MockDaemon:
    """Minimal vmhostd mock: airdrop.get/set + brightness.get + ping."""

    def __init__(self, socket_path):
        self.socket_path = socket_path
        self.state = {"discoverable": "contactsOnly",
                      "available": True, "wifi": True, "bluetooth": True}
        self.requests = []
        self.lock = threading.Lock()
        self.stopping = False
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(socket_path)
        self.server.listen(8)
        self.server.settimeout(0.2)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while not self.stopping:
            try:
                connection, _ = self.server.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(connection,),
                             daemon=True).start()

    def _handle(self, connection):
        buffer = b""
        with connection:
            while True:
                try:
                    chunk = connection.recv(65536)
                except OSError:
                    return
                if not chunk:
                    return
                buffer += chunk
                while b"\n" in buffer:
                    line, buffer = buffer.split(b"\n", 1)
                    try:
                        request = json.loads(line.decode("utf-8"))
                    except ValueError:
                        request = None
                    reply = self._reply(request)
                    connection.sendall(
                        (json.dumps(reply) + "\n").encode("utf-8"))

    def _reply(self, request):
        if not isinstance(request, dict):
            return {"error": "bad_json"}
        op = request.get("op")
        with self.lock:
            self.requests.append(request)
            if op == "airdrop.get":
                return dict(self.state)
            if op == "airdrop.set":
                mode = request.get("discoverable")
                if mode not in ("off", "contactsOnly", "everyone"):
                    return {"error": "bad_request"}
                self.state["discoverable"] = mode
                return dict(self.state)
            if op == "brightness.get":
                return {"value": 0.5}
            if op == "ping":
                return {"ok": True, "bridge": 1}
            return {"error": "unsupported_operation"}

    def ops(self):
        with self.lock:
            return [request.get("op") for request in self.requests]

    def requests_for(self, op):
        with self.lock:
            return [request for request in self.requests
                    if request.get("op") == op]

    def stop(self):
        self.stopping = True
        try:
            self.server.close()
        except OSError:
            pass
        try:
            os.unlink(self.socket_path)
        except OSError:
            pass


def harness_env(dylib, trace_path, socket_path):
    env = dict(os.environ)
    env["DYLD_INSERT_LIBRARIES"] = dylib
    env["NATIVECC_FORCE"] = "1"
    env["NATIVECC_DEBUG"] = "1"
    env["NATIVECC_TRACE"] = trace_path
    env["NATIVECC_TIMEOUT_MS"] = "2000"
    if socket_path:
        env["VMHOSTD_SOCKET"] = socket_path
    else:
        env.pop("VMHOSTD_SOCKET", None)
    return env


def run_harness(harness, args, env):
    return run([harness] + args, env=env, timeout=60)


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        return ""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--keep", action="store_true")
    args = parser.parse_args()

    workdir = os.environ.get("OUT") or tempfile.mkdtemp(prefix="ncc-airdrop-")
    if args.skip_build and os.environ.get("OUT") is None:
        parser.error("--skip-build requires OUT")
    workdir = os.path.abspath(workdir)
    os.makedirs(workdir, exist_ok=True)
    print(f"work dir: {workdir}")

    try:
        if args.skip_build:
            dylib = os.path.join(workdir, DYLIB_NAME)
            check(os.path.isfile(dylib), f"{DYLIB_NAME} exists")
        else:
            dylib = build_dylib(workdir)
        harness = build_harness(workdir)

        # ---- 1. hooks installed + host-driven get/set --------------------
        socket_path = os.path.join(workdir, "mock-ad.sock")
        trace_path = os.path.join(workdir, "airdrop-trace.log")
        mock = MockDaemon(socket_path)
        try:
            env = harness_env(dylib, trace_path, socket_path)

            hooks = run_harness(harness, ["hooks"], env)
            print(hooks.stdout.strip())
            check("CLASS PRESENT" in hooks.stdout,
                  "SFAirDropDiscoveryController exists in the harness")
            check("HOOK discovery discoverableMode present=1 installed=1"
                  in hooks.stdout, "discoverableMode swizzled")
            check("HOOK discovery setDiscoverableMode: present=1 installed=1"
                  in hooks.stdout, "setDiscoverableMode: swizzled")
            check("HOOK wireless isWifiEnabled present=1 installed=1"
                  in hooks.stdout, "SFWirelessSettingsController.isWifiEnabled "
                                   "swizzled")
            check("HOOK wireless isBluetoothEnabled present=1 installed=1"
                  in hooks.stdout, "SFWirelessSettingsController."
                                   "isBluetoothEnabled swizzled")

            got = run_harness(harness, ["get"], env)
            print(got.stdout.strip())
            check("MODE 1 contactsOnly" in got.stdout,
                  "airdrop.get drives discoverableMode=contactsOnly",
                  got.stdout.strip())
            check(len(mock.requests_for("airdrop.get")) >= 1,
                  "airdrop.get request reached the daemon")

            set_result = run_harness(harness, ["set", "2"], env)
            print(set_result.stdout.strip())
            check("SET 2 OBSERVED 2 everyone" in set_result.stdout,
                  "airdrop.set everyone is forwarded and read back",
                  set_result.stdout.strip())
            set_requests = mock.requests_for("airdrop.set")
            check(len(set_requests) >= 1, "airdrop.set request reached daemon")
            if set_requests:
                check(set_requests[-1].get("discoverable") == "everyone",
                      "airdrop.set carries discoverable=everyone",
                      json.dumps(set_requests[-1]))

            selftest = run_harness(harness, ["selftest"], env)
            print(selftest.stdout.strip())
            check("SELFTEST called=1" in selftest.stdout,
                  "NCCAirDropSelfTest is exported")
        finally:
            mock.stop()

        trace = read_text(trace_path)
        check("swizzled -[SFAirDropDiscoveryController discoverableMode]"
              in trace, "trace log records the discoverableMode swizzle")
        check("swizzled -[SFAirDropDiscoveryController setDiscoverableMode:]"
              in trace, "trace log records the setter swizzle")
        check("hooks installed in" in trace,
              "trace log records the module installation")
        check("AirDrop: host state discoverable=" in trace,
              "trace log records the host state")
        check("AirDrop: self-test" in trace,
              "trace log records the self-test")

        # ---- 2. daemon absent -> original implementation -----------------
        fallback_trace = os.path.join(workdir, "airdrop-fallback.log")
        missing_socket = os.path.join(workdir, "no-such-daemon.sock")
        fallback_env = harness_env(dylib, fallback_trace, missing_socket)
        fallback = run_harness(harness, ["get"], fallback_env)
        print(fallback.stdout.strip())
        check("MODE 0 off" in fallback.stdout,
              "without a daemon the original discoverableMode is returned",
              fallback.stdout.strip())
        fallback_text = read_text(fallback_trace)
        check("Host poll failed" in fallback_text or
              "host poll failed" in fallback_text,
              "falls back to the original after a failed host poll")
    finally:
        if not args.keep and os.environ.get("OUT") is None:
            shutil.rmtree(workdir, ignore_errors=True)

    print()
    if failures:
        print(f"FAILED {len(failures)}/{checks} checks")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print(f"PASS: all {checks} AirDrop module checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
