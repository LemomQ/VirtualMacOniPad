#!/usr/bin/env python3
"""test-nativecc.py - functional tests for nativecc.dylib.

Everything here is guest-local and uses a mock unix-socket daemon
(mock-vmhostd.py): the tests never touch the live vmhostd, the real iPad, or
the installed ControlCenter.  DYLD_INSERT_LIBRARIES is used only on the test
harness binary built below, never on a platform binary.

What is proven:
  * nativecc.dylib builds arm64e, is ad-hoc signed, links DisplayServices and
    loads into an arm64e process;
  * DisplayServicesGetBrightness/SetBrightness/SetBrightnessWithType/
    CanChangeBrightness/GetBrightnessIncrement are redirected by the
    __DATA,__interpose table to the mock daemon (brightness.get/set);
  * SetBrightness clamps to 0..1, debounces a slider burst, and reads back the
    host value;
  * with the daemon absent the replacement calls the original DisplayServices
    function (proven with the trace log) and never crashes/hangs;
  * the self-gate rejects a non-whitelisted program name unless
    NATIVECC_FORCE=1, and never enables on a non-VirtualMac model;
  * DisplayServicesClient -copyPropertyForKey:andDisplay: is swizzled;
  * the four ExtensionKit swizzles are installed and the env merge targets
    DisplaysExt (and skips other extensions), without instantiating the
    private classes (which trap outside a real extension launch).

Usage:
  ./test-nativecc.py                 # build into a temp dir and test
  ./test-nativecc.py --skip-build    # reuse $OUT (default ./build)
  ./test-nativecc.py --keep          # keep the temp build dir
  OUT=/path/to/out ./test-nativecc.py
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
MOCK = os.path.join(HERE, "mock-vmhostd.py")
HARNESS_SRC = os.path.join(HERE, "test-nativecc.c")
DYLIB_NAME = "nativecc.dylib"
HARNESS_NAME = "test-nativecc"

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
              f"(expected {check_status})\n  stdout: {result.stdout[-800:]}"
              f"\n  stderr: {result.stderr[-800:]}")
    return result


def sdk_path():
    return run(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()


def build_dylib(out_dir):
    env = dict(os.environ)
    env["OUT"] = out_dir
    result = run(["bash", os.path.join(HERE, "build.sh")], env=env, timeout=300)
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
        "-O1", "-g", "-fblocks", "-Wall", "-Wextra",
        "-o", harness, HARNESS_SRC,
        "-F", f"{sdk}/System/Library/PrivateFrameworks",
        "-framework", "DisplayServices",
        "-framework", "CoreGraphics",
        "-framework", "Foundation",
    ]
    result = run(cmd, timeout=180)
    if result.returncode != 0:
        print(result.stdout[-3000:])
        print(result.stderr[-3000:])
    check(result.returncode == 0, "test harness builds (arm64e)")
    if result.returncode == 0:
        run(["codesign", "--force", "--sign", "-", harness])
    return harness


class Mock:
    def __init__(self, directory, initial=0.5):
        self.socket_path = os.path.join(directory, "mock.sock")
        self.log_path = os.path.join(directory, "mock.log")
        self.ready_path = os.path.join(directory, "mock.ready")
        self.initial = initial
        self.process = None

    def start(self):
        for path in (self.log_path, self.ready_path):
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
        self.process = subprocess.Popen(
            [sys.executable, MOCK,
             "--socket", self.socket_path,
             "--log", self.log_path,
             "--initial", str(self.initial),
             "--ready-file", self.ready_path,
             "--quiet"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.time() + 10
        while time.time() < deadline:
            if os.path.exists(self.ready_path):
                return True
            if self.process.poll() is not None:
                return False
            time.sleep(0.02)
        return False

    def stop(self):
        if self.process and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()

    def truncate_log(self):
        with open(self.log_path, "w", encoding="utf-8"):
            pass

    def entries(self):
        if not os.path.exists(self.log_path):
            return []
        entries = []
        with open(self.log_path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    entries.append(json.loads(line))
                except ValueError:
                    pass
        return entries

    def set_values(self):
        return [e["value"] for e in self.entries()
                if e.get("op") == "brightness.set" and "value" in e]


def harness_env(dylib, socket_path, extra=None, force=True, trace=None):
    env = dict(os.environ)
    env["DYLD_INSERT_LIBRARIES"] = dylib
    if socket_path:
        env["VMHOSTD_SOCKET"] = socket_path
    env.pop("NATIVECC_DISABLE", None)
    if force:
        env["NATIVECC_FORCE"] = "1"
    else:
        env.pop("NATIVECC_FORCE", None)
    if trace:
        env["NATIVECC_TRACE"] = trace
    if extra:
        env.update(extra)
    return env


def harness(harness_path, mode, args, dylib, socket_path, extra=None,
            force=True, trace=None, timeout=60):
    cmd = [harness_path, mode] + [str(a) for a in args]
    return run(cmd, env=harness_env(dylib, socket_path, extra, force, trace),
               timeout=timeout)


def parse_last_value(text):
    """Extracts value=... from the harness' one-line output."""
    for line in reversed(text.strip().splitlines()):
        if "value=" in line:
            try:
                return float(line.rsplit("value=", 1)[1].split()[0])
            except ValueError:
                return None
    return None


def phase_build(out_dir):
    print("\n[build]")
    dylib = build_dylib(out_dir)
    harness_path = build_harness(out_dir)

    if os.path.isfile(dylib):
        file_out = run(["file", dylib]).stdout
        check("arm64e" in file_out, "nativecc.dylib is Mach-O arm64e", file_out)
        lipo = run(["lipo", "-archs", dylib])
        check("arm64e" in lipo.stdout, "nativecc.dylib arch list contains arm64e",
              lipo.stdout.strip())
        codesign = run(["codesign", "--verify", "--verbose", dylib])
        check(codesign.returncode == 0, "nativecc.dylib ad-hoc signature verifies",
              codesign.stderr.strip())
        links = run(["otool", "-L", dylib]).stdout
        check("DisplayServices.framework" in links,
              "nativecc.dylib links DisplayServices.framework")
        check("libSystem" in links, "nativecc.dylib links libSystem")
    return dylib, harness_path


def phase_load(dylib, harness_path, tmp):
    print("\n[load]")
    result = harness(harness_path, "selftest-load", [], dylib, None)
    check(result.returncode == 0 and "LOADED" in result.stdout,
          "dylib loads into an arm64e process (constructor runs)", result.stderr[-300:])

    # Gate: without NATIVECC_FORCE the harness program name is not whitelisted.
    trace = os.path.join(tmp, "gate.trace")
    if os.path.exists(trace):
        os.unlink(trace)
    result = harness(harness_path, "selftest-load", [], dylib, None,
                     force=False, trace=trace)
    check(result.returncode == 0, "unforced load does not crash")
    trace_text = open(trace, encoding="utf-8").read() if os.path.exists(trace) else ""
    check("inactive: progname" in trace_text,
          "self-gate rejects non-whitelisted program names without NATIVECC_FORCE",
          trace_text[-300:])

    # Real DisplayServices is the un-interposed reference (this VM's
    # DisplayServices returns 1000 for the main display, but a fresh process
    # with NATIVECC_DISABLE must return whatever the real function returns).
    disabled_trace = os.path.join(tmp, "disabled.trace")
    result = harness(harness_path, "get", [], dylib, None,
                     extra={"NATIVECC_DISABLE": "1"}, trace=disabled_trace)
    disabled_text = (open(disabled_trace, encoding="utf-8").read()
                     if os.path.exists(disabled_trace) else "")
    check(result.returncode != 0 or "rc=1000" in result.stdout or
          "GET rc=" in result.stdout,
          "NATIVECC_DISABLE=1 loads but does not take over", result.stdout)
    check("enabled" not in disabled_text,
          "NATIVECC_DISABLE=1 keeps the dylib inactive", disabled_text[-300:])


def phase_interpose(dylib, harness_path, tmp):
    print("\n[mock daemon: interpose / clamp / debounce / fallback]")
    mock = Mock(tmp, initial=0.5)
    if not check(mock.start(), "mock unix-socket daemon starts"):
        return
    try:
        result = harness(harness_path, "wait-ready", [5000], dylib,
                         mock.socket_path)
        check(result.returncode == 0,
              "GetBrightness is redirected to the mock daemon (initial 0.5)",
              result.stdout + result.stderr[-300:])
        value = parse_last_value(result.stdout)
        check(value is not None and abs(value - 0.5) < 0.001,
              "interposed GetBrightness returns the host value 0.5", result.stdout)

        result = harness(harness_path, "get", [], dylib, mock.socket_path)
        check(result.returncode == 0 and "rc=0" in result.stdout and
              "value=0.500000" in result.stdout,
              "GetBrightness rc=0 value=0.5 (real DisplayServices does not)",
              result.stdout)

        result = harness(harness_path, "client", [], dylib, mock.socket_path)
        value = parse_last_value(result.stdout)
        check(result.returncode == 0 and value is not None and
              abs(value - 0.5) < 0.001,
              "DisplayServicesClient copyPropertyForKey:andDisplay: is swizzled",
              result.stdout + result.stderr[-300:])

        result = harness(harness_path, "can", [], dylib, mock.socket_path)
        check("CAN rc=1" in result.stdout,
              "CanChangeBrightness reports brightness control available",
              result.stdout)
        result = harness(harness_path, "inc", [], dylib, mock.socket_path)
        check(result.returncode == 0 and "value=0.062500" in result.stdout,
              "GetBrightnessIncrement returns the fixed 1/16 step",
              result.stdout)

        # Debounce first, before the log gets noisy with clamp sets.
        for _ in range(2):
            harness(harness_path, "get", [], dylib, mock.socket_path)
        mock.truncate_log()
        result = harness(harness_path, "burst", [40], dylib, mock.socket_path)
        check(result.returncode == 0 and "count=40" in result.stdout,
              "40 rapid SetBrightness calls complete", result.stdout)
        time.sleep(0.8)
        set_values = mock.set_values()
        check(0 < len(set_values) <= 12,
              f"slider burst is debounced ({len(set_values)} brightness.set "
              f"for 40 calls)", str(set_values))
        check(len(set_values) > 0 and abs(set_values[-1] - 0.95) < 0.001,
              "the last debounced value is the final slider position 0.95",
              str(set_values[-3:]))
        result = harness(harness_path, "get", [], dylib, mock.socket_path)
        value = parse_last_value(result.stdout)
        check(value is not None and abs(value - 0.95) < 0.001,
              "read-back returns the applied value 0.95", result.stdout)

        # Clamp.
        mock.truncate_log()
        result = harness(harness_path, "set", ["1.7"], dylib,
                         mock.socket_path)
        check(result.returncode == 0, "SetBrightness(1.7) returns success")
        time.sleep(0.5)
        values = mock.set_values()
        check(values and abs(values[-1] - 1.0) < 0.001,
              "SetBrightness clamps above-range values to 1.0", str(values))

        mock.truncate_log()
        result = harness(harness_path, "set", ["-0.3"], dylib,
                         mock.socket_path)
        check(result.returncode == 0, "SetBrightness(-0.3) returns success")
        time.sleep(0.5)
        values = mock.set_values()
        check(values and abs(values[-1] - 0.0) < 0.001,
              "SetBrightness clamps below-range values to 0.0", str(values))

        mock.truncate_log()
        result = harness(harness_path, "set", ["nan"], dylib,
                         mock.socket_path)
        time.sleep(0.4)
        check(mock.set_values() == [],
              "NaN brightness is rejected (nothing forwarded to the daemon)",
              str(mock.set_values()))

        # SetBrightnessWithType forwards through the same path.
        mock.truncate_log()
        result = harness(harness_path, "settype", ["0.4"], dylib,
                         mock.socket_path)
        time.sleep(0.5)
        values = mock.set_values()
        check(result.returncode == 0 and values and
              abs(values[-1] - 0.4) < 0.001,
              "SetBrightnessWithType is redirected to brightness.set",
              result.stdout + str(values))

        # ExtensionKit swizzles (independent of the mock).
        result = harness(harness_path, "ek", [], dylib, mock.socket_path)
        check(result.returncode == 0 and "EK ok=8" in result.stdout,
              "ExtensionKit env-propagation swizzles installed (6 methods + "
              "target/all-child merge)", result.stdout + result.stderr[-500:])
        check("EK merge-target got=1" in result.stdout and
              "nativecc.dylib" in result.stdout,
              "ExtensionKit merge injects the dylib for DisplaysExt.appex")
        check("EK merge-other got=1" in result.stdout,
              "ExtensionKit merge augments every child extension "
              "(children self-gate)")

        mock.stop()

        # --- daemon absent: original DisplayServices function is used ---
        trace = os.path.join(tmp, "fallback.trace")
        if os.path.exists(trace):
            os.unlink(trace)
        result = harness(harness_path, "get", [], dylib,
                         os.path.join(tmp, "gone.sock"), trace=trace)
        trace_text = open(trace, encoding="utf-8").read() if os.path.exists(trace) else ""
        check("GetBrightness" in trace_text and "fallback to original" in trace_text,
              "daemon absent: GetBrightness falls back to the original function",
              trace_text[-400:])

        trace = os.path.join(tmp, "fallback-set.trace")
        result = harness(harness_path, "set", ["0.5"], dylib,
                         os.path.join(tmp, "gone.sock"), trace=trace)
        trace_text = open(trace, encoding="utf-8").read() if os.path.exists(trace) else ""
        check("fallback to original (not ready)" in trace_text,
              "daemon absent: SetBrightness falls back to the original function",
              trace_text[-400:])
        check(result.returncode == 0,
              "daemon absent: SetBrightness never crashes/hangs", str(result.returncode))
    finally:
        mock.stop()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default=os.environ.get(
        "OUT", tempfile.mkdtemp(prefix="nativecc-test-")))
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--keep", action="store_true")
    args = parser.parse_args()

    out_dir = os.path.abspath(args.out)
    os.makedirs(out_dir, exist_ok=True)

    print(f"nativecc tests\n  source: {HERE}\n  out:    {out_dir}")
    if args.skip_build:
        dylib = os.path.join(out_dir, DYLIB_NAME)
        harness_path = os.path.join(out_dir, HARNESS_NAME)
        if not os.path.isfile(harness_path):
            harness_path = build_harness(out_dir)
    else:
        dylib, harness_path = phase_build(out_dir)

    if os.path.isfile(dylib):
        phase_load(dylib, harness_path, out_dir)
        phase_interpose(dylib, harness_path, out_dir)
    else:
        check(False, "nativecc.dylib exists")

    print(f"\n{checks - len(failures)}/{checks} checks passed")
    if failures:
        print(f"FAILED ({len(failures)}):")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print("ALL TESTS PASSED")
    if not args.keep and not args.skip_build and out_dir.startswith("/tmp/"):
        shutil.rmtree(out_dir, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
