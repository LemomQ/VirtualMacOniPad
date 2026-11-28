#!/usr/bin/env python3
"""test-ncc-wifi.py - end-to-end test for modules/ncc_wifi.m.

Builds nativecc.dylib with the real build.sh, compiles a small arm64e harness
that dlopens CoreWiFi/CoreWLAN/CoreWLANKit, then runs it with the dylib
inserted and a mock unix-socket daemon answering the Wi-Fi bridge ops.  The
test never talks to the real vmhostd, never injects into the live
ControlCenter and never touches the real Wi-Fi hardware.

What is verified
  1. build.sh exits 0 and the dylib is arm64e.
  2. The module installs its ObjC swizzles (trace log + live IMP equality for
     CWFInterface / CWInterface / CWWiFiUIProxyClient).
  3. The async worker receives {"op":"wifi.snapshot"} and caches it.
  4. Read hooks are served from the snapshot (power/SSID/BSSID/RSSI/channel/
     security/lastNetworkJoined/cachedScanResults/configuration).
  5. performScanWithParameters:reply: sends exactly {"op":"wifi.scan"} and
     invokes the reply block with CWFScanResult objects.
  6. associateWithParameters:reply: sends {"op":"wifi.associate","ssid":…,
     "password":…} and invokes the reply block.
  7. setPower:error: sends {"op":"wifi.setPower","enabled":true/false}.
  8. CWWiFiUIProxyClient.startScanning delivers CWDisplayedScanResult objects
     through the delegate's didFindScanResults: and queryWiFiUIState /
     queryCachedScanResultsAndReturnError: answer from the snapshot.

Usage:  ./modules/test-ncc-wifi.py [-v]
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
BUILD_DIR = "/tmp/ncc-wifi-build"
HARNESS_DIR = "/tmp/ncc-wifi-harness"

NETWORKS = [
    {"ssid": "MockNet", "bssid": "aa:bb:cc:dd:ee:ff", "rssi": -48,
     "security": "wpa2", "channel": 6},
    {"ssid": "Cafe-Guest", "bssid": "11:22:33:44:55:66", "rssi": -67,
     "security": "open", "channel": 11},
    {"ssid": "Lab-5G", "bssid": "de:ad:be:ef:00:01", "rssi": -72,
     "security": "wpa3", "channel": 36},
]
KNOWN = [
    {"ssid": "MockNet", "security": "wpa2"},
    {"ssid": "OldOffice", "security": "wpa"},
]

SNAPSHOT = {
    "enabled": True,
    "ssid": "MockNet",
    "bssid": "aa:bb:cc:dd:ee:ff",
    "current": {
        "ssid": "MockNet",
        "bssid": "aa:bb:cc:dd:ee:ff",
        "rssi": -48,
        "noise": -92,
        "security": "wpa2",
        "channel": 6,
    },
    "networks": NETWORKS,
    "known": KNOWN,
    "interfaceName": "en0",
    "capabilities": 7,
    "countryCode": "US",
}


# ---------------------------------------------------------------------------
# mock vmhostd (wifi ops; brightness ops kept quiet for nativecc's worker)
# ---------------------------------------------------------------------------
class MockDaemon:
    def __init__(self, socket_path, log_path):
        self.socket_path = socket_path
        self.log_path = log_path
        self.stop = False
        self.sock = None
        self.lock = threading.Lock()
        self.scan_count = 0
        self.log = open(log_path, "a", encoding="utf-8")

    def respond(self, request):
        op = request.get("op")
        with self.lock:
            self.log.write(json.dumps(request, sort_keys=True) + "\n")
            self.log.flush()
        if op in ("brightness.get", "brightness.status"):
            return {"value": 0.5}
        if op == "brightness.set":
            return {"value": request.get("value", 0.5),
                    "requested": request.get("value", 0.5)}
        if op in ("wifi.snapshot", "wifi.status", "wifi.get"):
            return dict(SNAPSHOT)
        if op == "wifi.scan":
            with self.lock:
                self.scan_count += 1
            return {"networks": [dict(n) for n in NETWORKS],
                    "scanCompleted": True}
        if op == "wifi.setPower":
            enabled = request.get("enabled")
            if not isinstance(enabled, bool):
                return {"error": "invalid_power_request"}
            return {"enabled": enabled, "requested": enabled,
                    "ssid": "" if not enabled else SNAPSHOT["ssid"],
                    "current": SNAPSHOT["current"]}
        if op == "wifi.associate":
            ssid = request.get("ssid")
            if not isinstance(ssid, str) or not ssid:
                return {"error": "bad_request"}
            return {"enabled": True, "ssid": ssid,
                    "current": {"ssid": ssid,
                                "bssid": "aa:bb:cc:dd:ee:ff",
                                "rssi": -48, "security": "wpa2",
                                "channel": 6},
                    "associated": True}
        if op == "wifi.disassociate":
            return {"enabled": True, "ssid": "", "associated": False}
        if op == "wifi.known":
            return {"networks": KNOWN}
        if op == "ping":
            return {"ok": True}
        return {"error": "unknown_op"}

    def serve_client(self, conn):
        try:
            conn.settimeout(10.0)
            pending = b""
            while not self.stop:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                pending += chunk
                while b"\n" in pending:
                    line, pending = pending.split(b"\n", 1)
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        request = json.loads(line.decode("utf-8"))
                    except ValueError:
                        reply = {"error": "bad_json"}
                    else:
                        reply = self.respond(request)
                    conn.sendall((json.dumps(reply,
                                             separators=(",", ":")) + "\n")
                                 .encode("utf-8"))
        except (OSError, socket.timeout):
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def run(self):
        try:
            os.unlink(self.socket_path)
        except FileNotFoundError:
            pass
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.socket_path)
        os.chmod(self.socket_path, 0o666)
        self.sock.listen(16)
        self.sock.settimeout(0.2)
        while not self.stop:
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self.serve_client, args=(conn,),
                             daemon=True).start()

    def shutdown(self):
        self.stop = True
        try:
            if self.sock is not None:
                self.sock.close()
        except OSError:
            pass
        try:
            os.unlink(self.socket_path)
        except FileNotFoundError:
            pass
        self.log.close()


# ---------------------------------------------------------------------------
# harness source (generated into a temp dir; .m files in modules/ would be
# compiled into the dylib by build.sh, so the harness cannot live there)
# ---------------------------------------------------------------------------
HARNESS_SOURCE = r"""
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static id msg0(id o, const char *sel) {
    return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel));
}
static id msg1(id o, const char *sel, id a) {
    return ((id (*)(id, SEL, id))objc_msgSend)(o, sel_registerName(sel), a);
}
static BOOL msgb(id o, const char *sel) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel));
}
static long long msgq(id o, const char *sel) {
    return ((long long (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel));
}

static id new_instance(const char *name) {
    Class cls = objc_getClass(name);
    if (!cls) return nil;
    id object = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("alloc"));
    if (!object) return nil;
    SEL init = sel_registerName("init");
    if ([object respondsToSelector:init])
        object = ((id (*)(id, SEL))objc_msgSend)(object, init);
    return object;
}

static void pump_run_loop(void) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
}

static int wait_for(volatile int *flag, int timeout_ms) {
    int waited = 0;
    while (!*flag && waited < timeout_ms) {
        pump_run_loop();
        usleep(20 * 1000);
        waited += 20;
    }
    return *flag ? 0 : 1;
}

static int (*g_ready_fn)(void);

static int wait_ready(int timeout_ms) {
    if (!g_ready_fn)
        return 1;
    int waited = 0;
    while (!g_ready_fn() && waited < timeout_ms) {
        usleep(20 * 1000);
        waited += 20;
    }
    return g_ready_fn() ? 0 : 1;
}

/* ---- fake objects used to drive the swizzled categories ---- */
@interface NWFakeScanResult : NSObject
{
    NSString *_ssid;
    NSString *_bssid;
}
- (void)setFakeSSID:(NSString *)ssid;
- (void)setFakeBSSID:(NSString *)bssid;
@end
@implementation NWFakeScanResult
- (void)setFakeSSID:(NSString *)ssid { _ssid = [ssid retain]; }
- (void)setFakeBSSID:(NSString *)bssid { _bssid = [bssid retain]; }
- (NSString *)SSID { return _ssid; }
- (NSString *)networkName { return _ssid; }
- (NSString *)BSSID { return _bssid; }
@end

@interface NWFakeAssocParameters : NSObject
{
    NWFakeScanResult *_scanResult;
    NSString *_password;
}
- (void)setFakeScanResult:(NWFakeScanResult *)result;
- (void)setFakePassword:(NSString *)password;
@end
@implementation NWFakeAssocParameters
- (void)setFakeScanResult:(NWFakeScanResult *)result { _scanResult = [result retain]; }
- (void)setFakePassword:(NSString *)password { _password = [password retain]; }
- (id)scanResult { return _scanResult; }
- (NSString *)password { return _password; }
@end

@interface NWFakeUIDelegate : NSObject
{
@public
    int scanDelivered;
    int stateDelivered;
    unsigned long long lastState;
    unsigned long long lastPrevious;
    NSUInteger lastScanCount;
    NSString *lastSSID;
}
@end
@implementation NWFakeUIDelegate
- (void)didFindScanResults:(NSArray *)results {
    scanDelivered++;
    lastScanCount = [results count];
    if ([results count]) {
        id first = [results objectAtIndex:0];
        id network = msg0(first, "network");
        id ssid = network ? msg0(network, "ssid") : nil;
        if ([ssid isKindOfClass:[NSString class]]) {
            [lastSSID release];
            lastSSID = [ssid copy];
        }
    }
    printf("UIDELEGATE_SCAN count=%lu ssid=%s\n",
           (unsigned long)lastScanCount,
           lastSSID ? [lastSSID UTF8String] : "(nil)");
    fflush(stdout);
}
- (void)didUpdateUIState:(unsigned long long)state previous:(unsigned long long)previous {
    stateDelivered++;
    lastState = state;
    lastPrevious = previous;
    printf("UIDELEGATE_STATE state=%llu previous=%llu\n", state, previous);
    fflush(stdout);
}
@end

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool {
        if (argc < 2) {
            printf("MODE_REQUIRED\n");
            return 2;
        }
        dlopen("/System/Library/PrivateFrameworks/CoreWiFi.framework/CoreWiFi",
               RTLD_LAZY | RTLD_GLOBAL);
        dlopen("/System/Library/Frameworks/CoreWLAN.framework/CoreWLAN",
               RTLD_LAZY | RTLD_GLOBAL);
        dlopen("/System/Library/PrivateFrameworks/CoreWLANKit.framework/CoreWLANKit",
               RTLD_LAZY | RTLD_GLOBAL);

        int (*ready_fn)(void) = (int (*)(void))dlsym(RTLD_DEFAULT,
                                                     "NCCWiFiTestSnapshotReady");
        int (*state_fn)(void) = (int (*)(void))dlsym(RTLD_DEFAULT,
                                                     "NCCWiFiTestUIState");
        g_ready_fn = ready_fn;
        (void)state_fn;

        if (strcmp(argv[1], "hooks") == 0) {
            int (*installed_fn)(void) =
                (int (*)(void))dlsym(RTLD_DEFAULT, "NCCWiFiTestInstalledCount");
            void *(*address_fn)(const char *) =
                (void *(*)(const char *))dlsym(RTLD_DEFAULT,
                                               "NCCWiFiTestHookAddress");
            if (!installed_fn || !address_fn) {
                printf("HOOKS_MISSING_EXPORTS\n");
                return 1;
            }
            printf("INSTALLED=%d\n", installed_fn());
            struct { const char *cls; const char *sel; const char *hook; } table[] = {
                {"CWFInterface", "activate", "CWFInterface.activate"},
                {"CWFInterface", "powerOn", "CWFInterface.powerOn"},
                {"CWFInterface", "setPower:error:", "CWFInterface.setPower:error:"},
                {"CWFInterface", "SSID", "CWFInterface.SSID"},
                {"CWFInterface", "performScanWithParameters:reply:",
                 "CWFInterface.performScanWithParameters:reply:"},
                {"CWFInterface", "associateWithParameters:reply:",
                 "CWFInterface.associateWithParameters:reply:"},
                {"CWFInterface", "knownNetworkProfilesWithProperties:",
                 "CWFInterface.knownNetworkProfilesWithProperties:"},
                {"CWInterface", "power", "CWInterface.power"},
                {"CWInterface", "ssid", "CWInterface.ssid"},
                {"CWInterface", "scanForNetworksWithName:error:",
                 "CWInterface.scanForNetworksWithName:error:"},
                {"CWInterface", "associateToNetwork:password:error:",
                 "CWInterface.associateToNetwork:password:error:"},
                {"CWWiFiUIProxyClient",
                 "queryCachedScanResultsAndReturnError:",
                 "CWWiFiUIProxyClient.queryCachedScanResultsAndReturnError:"},
                {"CWWiFiUIProxyClient", "queryWiFiUIState",
                 "CWWiFiUIProxyClient.queryWiFiUIState"},
                {"CWWiFiUIProxyClient", "startScanning",
                 "CWWiFiUIProxyClient.startScanning"},
            };
            int ok = 0;
            int total = 0;
            for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
                Class cls = objc_getClass(table[i].cls);
                Method method = cls ? class_getInstanceMethod(
                    cls, sel_registerName(table[i].sel)) : NULL;
                IMP expected = (IMP)address_fn(table[i].hook);
                total++;
                BOOL match = (method && expected &&
                              method_getImplementation(method) == expected);
                printf("HOOK %s%s.%s=%s\n", match ? "OK " : "MISS ",
                       table[i].cls, table[i].sel, match ? "1" : "0");
                if (match) ok++;
            }
            printf("HOOKMATCH=%d/%d\n", ok, total);
            return ok == total ? 0 : 1;
        }

        if (strcmp(argv[1], "ready") == 0) {
            if (!ready_fn) {
                printf("READY_MISSING_EXPORT\n");
                return 1;
            }
            int waited = 0;
            while (!ready_fn() && waited < 5000) {
                usleep(50 * 1000);
                waited += 50;
            }
            printf("READY=%d waited_ms=%d\n", ready_fn(), waited);
            return ready_fn() ? 0 : 1;
        }

        if (strcmp(argv[1], "reads") == 0) {
            if (wait_ready(5000) != 0) {
                printf("READS_NOT_READY\n");
                return 1;
            }
            id cwf = class_createInstance(objc_getClass("CWFInterface"), 0);
            if (cwf) {
                ((void (*)(id, SEL))objc_msgSend)(
                    cwf, sel_registerName("activate"));
                printf("CWF_ACTIVATE=done\n");
            }
            id iface = new_instance("NCCWiFiCWInterface");
            if (!iface) {
                printf("READS_NO_SYNTHETIC_INTERFACE\n");
                return 1;
            }
            printf("IFACE_CLASS=%s\n", object_getClassName(iface));
            printf("POWER=%d\n", msgb(iface, "power"));
            id ssid = msg0(iface, "ssid");
            printf("SSID=%s\n", [ssid isKindOfClass:[NSString class]]
                ? [ssid UTF8String] : "(nil)");
            id bssid = msg0(iface, "bssid");
            printf("BSSID=%s\n", [bssid isKindOfClass:[NSString class]]
                ? [bssid UTF8String] : "(nil)");
            printf("RSSI=%lld SECURITYTYPE=%lld\n", msgq(iface, "rssiValue"),
                   msgq(iface, "securityType"));
            id channel = msg0(iface, "channel");
            printf("CHANNEL=%s\n", channel ? "present" : "(nil)");
            id last = msg0(iface, "lastNetworkJoined");
            id lastSSID = last ? msg0(last, "ssid") : nil;
            printf("LAST_JOINED=%s\n", [lastSSID isKindOfClass:[NSString class]]
                ? [lastSSID UTF8String] : "(nil)");
            id cached = msg0(iface, "cachedScanResults");
            printf("CACHED=%lu\n", (unsigned long)[cached count]);
            id configuration = msg0(iface, "configuration");
            NSUInteger profiles = 0;
            if (configuration) {
                id list = msg0(configuration, "networkProfiles");
                profiles = [list count];
            }
            printf("CONFIGURATION=%s PROFILES=%lu\n",
                   configuration ? object_getClassName(configuration) : "(nil)",
                   (unsigned long)profiles);
            NSError *error = nil;
            id scanned = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
                iface, sel_registerName("scanForNetworksWithName:error:"),
                @"MockNet", &error);
            printf("SCAN_NAME_COUNT=%lu\n", (unsigned long)[scanned count]);
            BOOL powerOK = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(
                iface, sel_registerName("setPower:error:"), NO, &error);
            printf("SETPOWER=%d\n", powerOK);
            id network = [scanned count] ? [scanned objectAtIndex:0] : nil;
            BOOL assocOK = ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                iface, sel_registerName("associateToNetwork:password:error:"),
                network, @"secret", &error);
            printf("ASSOCIATE=%d\n", assocOK);
            ((void (*)(id, SEL))objc_msgSend)(iface,
                                              sel_registerName("disassociate"));
            pump_run_loop();
            usleep(700 * 1000);
            return 0;
        }

        if (strcmp(argv[1], "scan") == 0) {
            if (wait_ready(5000) != 0) {
                printf("SCAN_NOT_READY\n");
                return 1;
            }
            id iface = class_createInstance(objc_getClass("CWFInterface"), 0);
            if (!iface) {
                printf("SCAN_NO_INTERFACE\n");
                return 1;
            }
            __block int done = 0;
            __block NSUInteger count = 0;
            __block NSString *first = nil;
            void (^reply)(NSArray *, NSError *) = ^(NSArray *results,
                                                    NSError *error) {
                done = 1;
                count = [results count];
                if ([results count]) {
                    id result = [results objectAtIndex:0];
                    id ssid = msg0(result, "SSID");
                    if ([ssid isKindOfClass:[NSString class]])
                        first = [ssid copy];
                }
                printf("SCANBLOCK count=%lu first=%s error=%s\n",
                       (unsigned long)count,
                       first ? [first UTF8String] : "(nil)",
                       error ? [[error localizedDescription] UTF8String] : "nil");
                fflush(stdout);
            };
            ((void (*)(id, SEL, id, id))objc_msgSend)(
                iface, sel_registerName("performScanWithParameters:reply:"),
                (id)@{}, (id)reply);
            (void)wait_for(&done, 8000);
            printf("SCANDONE=%d\n", done);
            return done ? 0 : 1;
        }

        if (strcmp(argv[1], "associate") == 0) {
            if (wait_ready(5000) != 0) {
                printf("ASSOC_NOT_READY\n");
                return 1;
            }
            id iface = class_createInstance(objc_getClass("CWFInterface"), 0);
            NWFakeAssocParameters *parameters = [[NWFakeAssocParameters alloc] init];
            NWFakeScanResult *scanResult = [[NWFakeScanResult alloc] init];
            [scanResult setFakeSSID:@"Cafe-Guest"];
            [scanResult setFakeBSSID:@"11:22:33:44:55:66"];
            [parameters setFakeScanResult:scanResult];
            [parameters setFakePassword:@"hunter2"];
            __block int done = 0;
            __block BOOL success = NO;
            __block NSString *errorText = nil;
            void (^reply)(NSError *) = ^(NSError *error) {
                done = 1;
                success = (error == nil);
                errorText = [error ? [error localizedDescription] : nil copy];
                printf("ASSOCBLOCK error=%s\n",
                       errorText ? [errorText UTF8String] : "nil");
                fflush(stdout);
            };
            ((void (*)(id, SEL, id, id))objc_msgSend)(
                iface, sel_registerName("associateWithParameters:reply:"),
                parameters, (id)reply);
            pump_run_loop();
            int waited = 0;
            while (!done && waited < 8000) {
                usleep(50 * 1000);
                waited += 50;
                pump_run_loop();
            }
            printf("ASSOCDONE=%d success=%d\n", done, success ? 1 : 0);
            return done ? 0 : 1;
        }

        if (strcmp(argv[1], "power") == 0) {
            if (wait_ready(5000) != 0) {
                printf("POWER_NOT_READY\n");
                return 1;
            }
            id iface = class_createInstance(objc_getClass("CWFInterface"), 0);
            NSError *error = nil;
            BOOL on = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(
                iface, sel_registerName("setPower:error:"), YES, &error);
            usleep(600 * 1000);
            BOOL off = ((BOOL (*)(id, SEL, BOOL, NSError **))objc_msgSend)(
                iface, sel_registerName("setPower:error:"), NO, &error);
            usleep(600 * 1000);
            printf("POWER_SET on=%d off=%d\n", on, off);
            return (on && off) ? 0 : 1;
        }

        if (strcmp(argv[1], "uiproxy") == 0) {
            if (wait_ready(5000) != 0) {
                printf("UI_NOT_READY\n");
                return 1;
            }
            id proxy = class_createInstance(
                objc_getClass("CWWiFiUIProxyClient"), 0);
            if (!proxy) {
                printf("UI_NO_PROXY\n");
                return 1;
            }
            NWFakeUIDelegate *delegate = [[NWFakeUIDelegate alloc] init];
            ((void (*)(id, SEL, id))objc_msgSend)(
                proxy, sel_registerName("setDelegate:"), delegate);
            ((void (*)(id, SEL))objc_msgSend)(
                proxy, sel_registerName("startScanning"));
            int waited = 0;
            while (delegate->scanDelivered == 0 && waited < 8000) {
                pump_run_loop();
                usleep(20 * 1000);
                waited += 20;
            }
            ((void (*)(id, SEL))objc_msgSend)(
                proxy, sel_registerName("startMonitoringEvents"));
            waited = 0;
            while (delegate->stateDelivered == 0 && waited < 3000) {
                pump_run_loop();
                usleep(20 * 1000);
                waited += 20;
            }
            NSError *error = nil;
            id cached = ((id (*)(id, SEL, NSError **))objc_msgSend)(
                proxy,
                sel_registerName("queryCachedScanResultsAndReturnError:"),
                &error);
            unsigned long long state =
                ((unsigned long long (*)(id, SEL))objc_msgSend)(
                    proxy, sel_registerName("queryWiFiUIState"));
            printf("UIPROXY scan_delivered=%d count=%lu state=%llu cached=%lu\n",
                   delegate->scanDelivered,
                   (unsigned long)delegate->lastScanCount, state,
                   (unsigned long)[cached count]);
            return (delegate->scanDelivered > 0 && delegate->stateDelivered > 0 &&
                    [cached count] > 0) ? 0 : 1;
        }

        printf("UNKNOWN_MODE %s\n", argv[1]);
        return 2;
    }
}
"""


def log(message):
    print(message)
    sys.stdout.flush()


def run(cmd, **kwargs):
    return subprocess.run(cmd, capture_output=True, text=True, **kwargs)


def build_dylib():
    env = dict(os.environ)
    env["OUT"] = BUILD_DIR
    result = subprocess.run(["./build.sh"], cwd=NATIVECC_DIR, env=env,
                            capture_output=True, text=True, timeout=600)
    return result


def compile_harness(harness_dir):
    os.makedirs(harness_dir, exist_ok=True)
    source = os.path.join(harness_dir, "ncc-wifi-harness.m")
    with open(source, "w", encoding="utf-8") as handle:
        handle.write(HARNESS_SOURCE)
    sdk = run(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()
    binary = os.path.join(harness_dir, "ncc-wifi-harness")
    result = run(["xcrun", "--sdk", "macosx", "clang",
                  "-target", "arm64e-apple-macos12.0",
                  "-isysroot", sdk, "-O1", "-g", "-fblocks", "-fno-objc-arc",
                  "-o", binary, source,
                  "-framework", "Foundation",
                  "-Wl,-undefined,dynamic_lookup"])
    return result, binary


def arm64e_check():
    result = run(["lipo", "-archs", os.path.join(BUILD_DIR, "nativecc.dylib")])
    return "arm64e" in result.stdout


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args()

    checks = []

    def check(name, condition, detail=""):
        checks.append((name, bool(condition), detail))
        log(("PASS " if condition else "FAIL ") + name +
            (("  [" + detail + "]") if detail and not condition else ""))

    log("== test-ncc-wifi: build ==")
    build = build_dylib()
    if build.returncode != 0:
        log(build.stdout[-4000:])
        log(build.stderr[-4000:])
    check("build.sh exit 0", build.returncode == 0,
          f"exit={build.returncode}")
    dylib = os.path.join(BUILD_DIR, "nativecc.dylib")
    check("dylib exists", os.path.isfile(dylib), dylib)
    check("dylib arm64e", arm64e_check())
    symbols = run(["nm", "-gU", dylib]).stdout
    check("module exports NCCInstallWiFiHooks",
          "NCCInstallWiFiHooks" in symbols)
    check("module exports test hooks", "NCCWiFiTestHookAddress" in symbols)

    log("\n== test-ncc-wifi: harness ==")
    compile_result, harness = compile_harness(HARNESS_DIR)
    if compile_result.returncode != 0:
        log(compile_result.stderr[-4000:])
    check("harness compiles", compile_result.returncode == 0,
          f"exit={compile_result.returncode}")
    if compile_result.returncode != 0:
        return 1

    socket_path = "/tmp/ncc-wifi-mock.sock"
    log_path = "/tmp/ncc-wifi-requests.jsonl"
    trace_path = "/tmp/ncc-wifi-trace.log"
    for path in (log_path, trace_path):
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
    daemon = MockDaemon(socket_path, log_path)
    thread = threading.Thread(target=daemon.run, daemon=True)
    thread.start()
    for _ in range(100):
        if os.path.exists(socket_path):
            break
        time.sleep(0.02)

    env = dict(os.environ)
    env["DYLD_INSERT_LIBRARIES"] = dylib
    env["NATIVECC_FORCE"] = "1"
    env["NATIVECC_DEBUG"] = "1"
    env["NATIVECC_TRACE"] = trace_path
    env["VMHOSTD_SOCKET"] = socket_path
    env["NATIVECC_WIFI_UI_STATE"] = "0,1,2"

    outputs = {}

    def run_mode(mode, timeout=30):
        result = subprocess.run([harness, mode], capture_output=True, text=True,
                                env=env, timeout=timeout)
        outputs[mode] = result.stdout
        if args.verbose or result.returncode != 0:
            log(f"--- harness {mode} (exit {result.returncode}) ---")
            log(result.stdout.strip() or "(no stdout)")
            if result.stderr.strip():
                log("stderr: " + result.stderr[-2000:])
        return result

    try:
        hooks = run_mode("hooks")
        check("harness hooks exit 0", hooks.returncode == 0,
              f"exit={hooks.returncode}")
        installed = -1
        for line in hooks.stdout.splitlines():
            if line.startswith("INSTALLED="):
                installed = int(line.split("=", 1)[1])
        check("swizzle count >= 60", installed >= 60, f"installed={installed}")
        check("all expected hooks matched",
              "HOOKMATCH=" in hooks.stdout and
              f"HOOKMATCH=" in hooks.stdout and
              hooks.stdout.count("HOOK OK") == hooks.stdout.count("HOOK "),
              hooks.stdout.strip().splitlines()[-1]
              if hooks.stdout.strip() else "")

        ready = run_mode("ready")
        check("snapshot ready", "READY=1" in ready.stdout, ready.stdout.strip())

        reads = run_mode("reads")
        check("reads exit 0", reads.returncode == 0, f"exit={reads.returncode}")
        for expected in ("POWER=1", "SSID=MockNet", "BSSID=aa:bb:cc:dd:ee:ff",
                         "RSSI=-48", "LAST_JOINED=MockNet", "CACHED=3",
                         "PROFILES=2"):
            check(f"reads: {expected}", expected in reads.stdout)

        trace = ""
        if os.path.exists(trace_path):
            with open(trace_path, encoding="utf-8", errors="replace") as handle:
                trace = handle.read()
        check("trace: module installed", "[wifi] installed prog=" in trace)
        check("trace: wifi worker started", "[wifi] worker started" in trace)
        check("trace: CWFInterface activate proxied",
              "CWFInterface activate (proxied)" in trace)
        check("trace: no 'inactive' from wrong gate",
              "inactive: prog=" not in trace)

        scan = run_mode("scan")
        check("scan exit 0", scan.returncode == 0, f"exit={scan.returncode}")
        check("scan reply block invoked", "SCANDONE=1" in scan.stdout)
        check("scan reply has 3 results", "SCANBLOCK count=3" in scan.stdout)
        check("scan first SSID", "SCANBLOCK count=3 first=MockNet"
              in scan.stdout)

        assoc = run_mode("associate")
        check("associate exit 0", assoc.returncode == 0,
              f"exit={assoc.returncode}")
        check("associate reply block invoked", "ASSOCDONE=1" in assoc.stdout)
        check("associate reply success", "success=1" in assoc.stdout)

        power = run_mode("power")
        check("power exit 0", power.returncode == 0, f"exit={power.returncode}")
        check("power returns YES", "POWER_SET on=1 off=1" in power.stdout)

        uiproxy = run_mode("uiproxy")
        check("uiproxy exit 0", uiproxy.returncode == 0,
              f"exit={uiproxy.returncode}")
        for expected in ("UIDELEGATE_SCAN count=3", "UIDELEGATE_STATE",
                         "scan_delivered=1"):
            check(f"uiproxy: {expected}", expected in uiproxy.stdout)

        # ---- request shape assertions against the mock daemon log ----
        requests = []
        with open(log_path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if line:
                    requests.append(json.loads(line))
        ops = [request.get("op") for request in requests]
        check("request wifi.snapshot", "wifi.snapshot" in ops)
        check("request wifi.scan", "wifi.scan" in ops)
        check("request wifi.setPower", "wifi.setPower" in ops)
        check("request wifi.associate", "wifi.associate" in ops)
        check("request wifi.disassociate", "wifi.disassociate" in ops)

        scan_requests = [r for r in requests if r.get("op") == "wifi.scan"]
        check("wifi.scan request is op-only",
              bool(scan_requests) and
              all(set(r.keys()) == {"op"} for r in scan_requests),
              str(scan_requests[:1]))
        power_requests = [r for r in requests if r.get("op") == "wifi.setPower"]
        check("wifi.setPower carries boolean enabled",
              any(r.get("enabled") is True for r in power_requests) and
              any(r.get("enabled") is False for r in power_requests),
              str(power_requests[:2]))
        assoc_requests = [r for r in requests
                          if r.get("op") == "wifi.associate"]
        check("wifi.associate ssid+password",
              any(r.get("ssid") == "Cafe-Guest" and
                  r.get("password") == "hunter2" for r in assoc_requests),
              str(assoc_requests[:2]))
        check("wifi.snapshot request is op-only",
              any(r.get("op") == "wifi.snapshot" and set(r.keys()) == {"op"}
                  for r in requests))

        # ---- host ext static check (macOS/iOS SDK syntax only) ----
        log("\n== test-ncc-wifi: host extension syntax ==")
        iphoneos = run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"])
        host_file = os.path.join(
            os.path.dirname(os.path.dirname(NATIVECC_DIR)),
            "host", "VZControlBridgeWiFiExt.m")
        # NATIVECC_DIR is .../vz/guest/controlbridge/nativecc
        host_file = os.path.normpath(os.path.join(
            NATIVECC_DIR, "..", "..", "..", "host", "VZControlBridgeWiFiExt.m"))
        syntax = run(["xcrun", "--sdk", "iphoneos", "clang", "-arch", "arm64",
                      "-miphoneos-version-min=14.5", "-isysroot",
                      iphoneos.stdout.strip(), "-fblocks", "-fsyntax-only",
                      host_file])
        check("host ext passes -fsyntax-only", syntax.returncode == 0,
              syntax.stderr[-1500:])
    finally:
        daemon.shutdown()

    passed = sum(1 for _, ok, _ in checks if ok)
    log(f"\n== test-ncc-wifi: {passed}/{len(checks)} checks passed ==")
    failures = [name for name, ok, _ in checks if not ok]
    if failures:
        log("failed: " + ", ".join(failures))
        return 1
    log("all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
