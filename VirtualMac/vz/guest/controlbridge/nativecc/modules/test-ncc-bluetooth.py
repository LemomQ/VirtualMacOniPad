#!/usr/bin/env python3
"""test-ncc-bluetooth.py - functional tests for the nativecc Bluetooth module.

Guest-local only: builds nativecc.dylib arm64e, builds an arm64e harness named
"ControlCenter", starts a mock vmhostd unix socket (no vsock, no real
Bluetooth hardware, no live ControlCenter), then runs the harness under
DYLD_INSERT_LIBRARIES with NATIVECC_FORCE=1 and asserts:

  * the dylib loads and the Bluetooth module reports installed hooks;
  * CBController -bluetoothState reflects the mock host power state;
  * -setPowerState:completion: -> {"op":"bluetooth.setPower","enabled":true}
    and the completion fires without error;
  * -getDevicesWithFlags:completionHandler: -> synthetic CBDevice list built
    from the mock snapshot (2 devices, first named "Test Headset");
  * +getAllowedToPowerOffBluetoothState returns 1 while the host is known;
  * CBDiscovery -activateWithCompletion: / -discoveredDevices return the
    synthetic list;
  * CBConnection -disconnectWithCompletion: / -activateWithCompletion: send
    bluetooth.disconnect / bluetooth.connect with the device address;
  * NCCBluetoothSelfTest() sends the bluetooth.snapshot / setPower / scan /
    connect / disconnect request shapes.

Usage:
  ./modules/test-ncc-bluetooth.py              # build into a temp dir + test
  ./modules/test-ncc-bluetooth.py --keep       # keep the temp dir
  OUT=/path ./modules/test-ncc-bluetooth.py    # custom build dir
"""

import argparse
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
NATIVECC_DIR = os.path.dirname(HERE)
DYLIB_NAME = "nativecc.dylib"
HARNESS_NAME = "ControlCenter"
HARNESS_SRC = os.path.join(HERE, "test-ncc-bluetooth.c")

MOCK_DEVICES = [
    {
        "name": "Test Headset",
        "address": "AA:BB:CC:DD:EE:FF",
        "connected": True,
        "paired": True,
        "rssi": -55,
    },
    {
        "name": "Keyboard",
        "address": "11:22:33:44:55:66",
        "connected": False,
        "paired": True,
        "rssi": -70,
    },
]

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


def run(cmd, env=None, timeout=120, check_status=None):
    result = subprocess.run(
        cmd, env=env, timeout=timeout, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True)
    if check_status is not None and result.returncode != check_status:
        print(f"FAIL: command {cmd[0]} exited {result.returncode} "
              f"(expected {check_status})\n  stdout: {result.stdout[-1000:]}"
              f"\n  stderr: {result.stderr[-1000:]}")
    return result


def sdk_path():
    return run(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()


def build_dylib(out_dir):
    env = dict(os.environ)
    env["OUT"] = out_dir
    result = run(["bash", os.path.join(NATIVECC_DIR, "build.sh")], env=env,
                 timeout=300)
    if result.returncode != 0:
        print(result.stdout[-3000:])
        print(result.stderr[-3000:])
    check(result.returncode == 0, "build.sh produces nativecc.dylib + vmhostcc",
          f"rc={result.returncode}")
    dylib = os.path.join(out_dir, DYLIB_NAME)
    check(os.path.isfile(dylib), f"{DYLIB_NAME} exists")
    return dylib


def build_harness(out_dir):
    sdk = sdk_path()
    harness = os.path.join(out_dir, HARNESS_NAME)
    cmd = [
        "xcrun", "--sdk", "macosx", "clang",
        "-x", "objective-c",
        "-target", "arm64e-apple-macos12.0",
        "-isysroot", sdk,
        "-O1", "-g", "-fblocks", "-fobjc-arc", "-Wall", "-Wextra",
        "-o", harness, HARNESS_SRC,
        "-framework", "Foundation",
    ]
    result = run(cmd, timeout=180)
    if result.returncode != 0:
        print(result.stdout[-3000:])
        print(result.stderr[-3000:])
    check(result.returncode == 0, "Bluetooth harness builds (arm64e)")
    if result.returncode == 0:
        run(["codesign", "--force", "--sign", "-", harness])
    return harness


class MockDaemon(threading.Thread):
    """One JSON object per line over a unix socket, like vmhostd."""

    def __init__(self, path):
        super().__init__(daemon=True)
        self.path = path
        self.requests = []
        self.stop_event = threading.Event()
        self.ready = threading.Event()
        self.server = None

    def run(self):
        try:
            try:
                os.unlink(self.path)
            except FileNotFoundError:
                pass
            server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            server.bind(self.path)
            server.listen(16)
            server.settimeout(0.2)
            self.server = server
            self.ready.set()
            while not self.stop_event.is_set():
                try:
                    connection, _ = server.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                with connection:
                    connection.settimeout(2.0)
                    buffer = b""
                    try:
                        while b"\n" not in buffer:
                            chunk = connection.recv(4096)
                            if not chunk:
                                break
                            buffer += chunk
                    except socket.timeout:
                        continue
                    if b"\n" not in buffer:
                        continue
                    line = buffer.split(b"\n", 1)[0]
                    raw = line.decode("utf-8", "replace")
                    try:
                        request = json.loads(raw)
                    except json.JSONDecodeError:
                        request = {}
                    self.requests.append(request)
                    reply = self.reply(request)
                    connection.sendall(
                        json.dumps(reply, separators=(",", ":")).encode()
                        + b"\n")
        finally:
            if self.server is not None:
                self.server.close()
            try:
                os.unlink(self.path)
            except FileNotFoundError:
                pass

    @staticmethod
    def reply(request):
        op = request.get("op", "")
        if op == "brightness.get":
            return {"value": 0.5}
        if op == "bluetooth.snapshot":
            return {"enabled": True, "devices": MOCK_DEVICES}
        if op == "bluetooth.setPower":
            return {"enabled": bool(request.get("enabled", True)),
                    "requested": bool(request.get("enabled", True))}
        if op == "bluetooth.scan":
            return {"enabled": bool(request.get("enabled", True)),
                    "requested": bool(request.get("enabled", True))}
        if op == "bluetooth.connect":
            return {"connected": True, "address": request.get("address", "")}
        if op == "bluetooth.disconnect":
            return {"connected": False, "address": request.get("address", "")}
        return {"ok": True}

    def stop(self):
        self.stop_event.set()
        self.join(timeout=3)
        if self.server is not None:
            try:
                self.server.close()
            except OSError:
                pass
        try:
            os.unlink(self.path)
        except FileNotFoundError:
            pass

    def ops(self):
        return [request.get("op", "") for request in self.requests]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    args = parser.parse_args()

    build_dir = os.environ.get("OUT")
    temp_dir = None
    if build_dir is None:
        temp_dir = tempfile.mkdtemp(prefix="ncc-bt-test-")
        build_dir = temp_dir
    else:
        os.makedirs(build_dir, exist_ok=True)

    try:
        if args.skip_build:
            dylib = os.path.join(build_dir, DYLIB_NAME)
        else:
            dylib = build_dylib(build_dir)
        check(os.path.isfile(dylib), "nativecc.dylib present")
        harness = build_harness(build_dir)
        check(os.path.isfile(harness), "harness present")

        mock = MockDaemon(os.path.join(build_dir, "mock-bt.sock"))
        mock.start()
        if not mock.ready.wait(5):
            check(False, "mock daemon starts")
            return 1
        check(True, "mock daemon listening on unix socket")

        env = dict(os.environ)
        env["DYLD_INSERT_LIBRARIES"] = dylib
        env["NATIVECC_FORCE"] = "1"
        env["NATIVECC_DEBUG"] = "1"
        env["VMHOSTD_SOCKET"] = mock.path
        result = run([harness], env=env, timeout=60)
        mock.stop()

        stdout = result.stdout
        stderr = result.stderr
        if result.returncode != 0:
            print(f"harness stdout:\n{stdout[-4000:]}")
            print(f"harness stderr:\n{stderr[-4000:]}")
        check(result.returncode == 0, "harness exits 0",
              f"rc={result.returncode}")
        check("LOADED" in stdout, "dylib loaded (LOADED)")
        check("DONE" in stdout, "harness completed (DONE)")
        check("SELFTEST_SYMBOL=yes" in stdout,
              "NCCBluetoothSelfTest exported and found")

        install = re.search(r"Bluetooth: installed hooks=(\d+)", stderr)
        check(install is not None, "hooks installed trace present",
              stderr[-600:])
        if install:
            hooks = int(install.group(1))
            check(hooks >= 16, f"installed hooks >= 16 (got {hooks})")
        check("helper=" in stderr, "helper confirm probe logged")

        check("STATE_AFTER=5" in stdout,
              "host power state reflected (STATE_AFTER=5)", stdout[-800:])
        check("SETPOWER_DONE=1" in stdout,
              "setPowerState completion fired")
        check("SETPOWER_CB info=yes err=nil" in stdout,
              "setPowerState completion reported success")
        check("DEVICES_DONE=1" in stdout,
              "getDevicesWithFlags completion fired")
        check("DEVICES_DONE=1 count=2 name=Test Headset" in stdout,
              "synthetic device list has 2 devices, first Test Headset")
        check("ALLOWED_POWER_OFF=1" in stdout,
              "getAllowedToPowerOffBluetoothState returns 1")
        check("ACTIVATE_CB err=nil" in stdout,
              "CBDiscovery activate completion fired")
        check("DISCOVERED count=2" in stdout,
              "CBDiscovery discoveredDevices returns 2 synthetic devices")
        check("DISCONNECT_DONE=1" in stdout,
              "CBConnection disconnect completion fired")
        check("DISCONNECT_CB err=nil" in stdout,
              "CBConnection disconnect reported success")
        check("CONNECT_DONE=1" in stdout,
              "CBConnection connect completion fired")
        check("CONNECT_CB err=nil" in stdout,
              "CBConnection connect reported success")

        ops = mock.ops()
        requests = mock.requests
        check("bluetooth.snapshot" in ops,
              "request shape: bluetooth.snapshot sent")
        check("bluetooth.setPower" in ops,
              "request shape: bluetooth.setPower sent")
        check("bluetooth.scan" in ops, "request shape: bluetooth.scan sent")
        check("bluetooth.connect" in ops,
              "request shape: bluetooth.connect sent")
        check("bluetooth.disconnect" in ops,
              "request shape: bluetooth.disconnect sent")

        set_power = [r for r in requests
                     if r.get("op") == "bluetooth.setPower"]
        check(any(r.get("enabled") is True for r in set_power),
              "bluetooth.setPower carries enabled:true")
        connect = [r for r in requests if r.get("op") == "bluetooth.connect"]
        check(any(str(r.get("address", "")).upper() == "AA:BB:CC:DD:EE:FF"
                  for r in connect),
              "bluetooth.connect carries the device address")
        disconnect = [r for r in requests
                      if r.get("op") == "bluetooth.disconnect"]
        check(any(str(r.get("address", "")).upper() == "AA:BB:CC:DD:EE:FF"
                  for r in disconnect),
              "bluetooth.disconnect carries the device address")

        print(f"\n{checks - len(failures)}/{checks} checks passed")
        if failures:
            print("FAILURES:")
            for failure in failures:
                print(f"  - {failure}")
            return 1
        print("ALL CHECKS PASSED")
        return 0
    finally:
        if temp_dir is not None and not args.keep:
            shutil.rmtree(temp_dir, ignore_errors=True)
        elif temp_dir is not None:
            print(f"kept build dir: {temp_dir}")


if __name__ == "__main__":
    sys.exit(main())
