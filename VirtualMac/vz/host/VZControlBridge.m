#import "VZControlBridge.h"
#import "VZControlBridgeExtensions.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <pthread.h>

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

// The guest half of this bridge lives in the Virtual Mac Guest Tools payload:
// /Library/VirtualMac/ControlBridge/vmhostd listens on VZ_CONTROL_BRIDGE_PORT
// and exposes /var/run/com.mac.virtual.controlbridge.sock to local tools.
//
// Direction of the cross-VM connection mirrors the Apple Pencil relay and the
// fork's AccountBridge: the host (iPad) is the vsock client and connects to a
// guest listener.  Nothing in the guest is modified apart from the payload that
// Guest Tools already installs as root.

typedef struct {
    int fd;
    uint64_t generation;
} VZControlBridgeThreadContext;

static pthread_mutex_t gControlBridgeLock = PTHREAD_MUTEX_INITIALIZER;
static id gControlBridgeVirtualMachine = nil; // retained while attached
static id gControlBridgeConnection = nil;     // retained while fd is open
static int gControlBridgeFd = -1;
static uint64_t gControlBridgeGeneration = 0;
static BOOL gControlBridgeConnecting = NO;
static NSUInteger gControlBridgeAttempt = 0;

// No attempt cap: a brand-new VM can sit in Setup Assistant for well over
// ten minutes before the guest daemon exists. Retries stop only when
// VZControlBridgeReset() detaches the VM.
static const size_t kControlBridgeMaxFrame = 8192;
static const uint8_t kControlBridgeHello[8] = {
    'V', 'M', 'H', 'B', 0x01, 0x00, 0x00, 0x00
};

static SEL CBSel(const char *name) { return sel_registerName(name); }
static id CBMsg(id object, const char *selector) {
    return ((id(*)(id, SEL))objc_msgSend)(object, CBSel(selector));
}

static uint64_t CBNowMilliseconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000);
}

static void CBRunOnMainSync(dispatch_block_t block) {
    if (pthread_main_np()) block();
    else dispatch_sync(dispatch_get_main_queue(), block);
}

static BOOL CBConnectionIsCurrent(int fd) {
    pthread_mutex_lock(&gControlBridgeLock);
    BOOL current = (gControlBridgeFd >= 0 && gControlBridgeFd == fd);
    pthread_mutex_unlock(&gControlBridgeLock);
    return current;
}

static NSString *CBJSONString(id object) {
    if (![NSJSONSerialization isValidJSONObject:object])
        return @"{\"error\":\"encode_failed\"}";
    NSData *data = [NSJSONSerialization dataWithJSONObject:object
                                                   options:0
                                                     error:NULL];
    if (!data) return @"{\"error\":\"encode_failed\"}";
    return [[[NSString alloc] initWithData:data
                                  encoding:NSUTF8StringEncoding] autorelease];
}

static NSDictionary *CBError(NSString *code) {
    return @{ @"error": code };
}

// --- Host capabilities: brightness -----------------------------------------

typedef float (*CBBrightnessGetFn)(void);
typedef void (*CBBrightnessSetFn)(float);

static BOOL gBrightnessLoaded;
static CBBrightnessGetFn gBrightnessGet;
static CBBrightnessSetFn gBrightnessSet;

static void CBLoadBrightness(void) {
    if (gBrightnessLoaded) return;
    gBrightnessLoaded = YES;
    void *handle = dlopen(
        "/System/Library/PrivateFrameworks/BackBoardServices.framework/"
        "BackBoardServices", RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        printf("[ControlBridge] BackBoardServices unavailable: %s\n", dlerror());
        return;
    }
    gBrightnessGet = (CBBrightnessGetFn)dlsym(handle,
        "BKSDisplayBrightnessGetCurrent");
    gBrightnessSet = (CBBrightnessSetFn)dlsym(handle, "BKSDisplayBrightnessSet");
    if (!gBrightnessSet)
        printf("[ControlBridge] BKSDisplayBrightnessSet missing\n");
}

static NSDictionary *CBBrightnessOperation(NSString *operation,
                                           NSDictionary *request) {
    CBLoadBrightness();
    if ([operation isEqualToString:@"brightness.get"]) {
        if (!gBrightnessGet) return CBError(@"brightness_unavailable");
        return @{ @"value": @(gBrightnessGet()) };
    }
    NSNumber *value = request[@"value"];
    if (![value isKindOfClass:NSNumber.class]) return CBError(@"bad_request");
    if (!gBrightnessSet) return CBError(@"brightness_unavailable");
    float requested = value.floatValue;
    if (requested < 0.0f) requested = 0.0f;
    if (requested > 1.0f) requested = 1.0f;
    gBrightnessSet(requested);
    // Read back so the guest slider reflects what the display controller
    // actually applied, not what was requested.
    float applied = gBrightnessGet ? gBrightnessGet() : requested;
    return @{ @"value": @(applied), @"requested": @(requested) };
}

// --- Host capabilities: Wi-Fi power ----------------------------------------

typedef void *(*CBWiFiManagerCreateFn)(CFAllocatorRef, uint32_t);
typedef CFArrayRef (*CBWiFiManagerCopyDevicesFn)(void *);
typedef int (*CBWiFiDeviceGetPowerFn)(void *);
typedef void (*CBWiFiManagerSetPropertyFn)(void *, CFStringRef, CFTypeRef);
typedef void (*CBWiFiDeviceSetPropertyFn)(void *, CFStringRef, CFTypeRef);
typedef CFTypeRef (*CBWiFiDeviceCopyPropertyFn)(void *, CFStringRef);

static BOOL gWiFiLoaded;
static CBWiFiManagerCreateFn gWiFiManagerCreate;
static CBWiFiManagerCopyDevicesFn gWiFiManagerCopyDevices;
static CBWiFiDeviceGetPowerFn gWiFiDeviceGetPower;
static CBWiFiManagerSetPropertyFn gWiFiManagerSetProperty;
static CBWiFiDeviceSetPropertyFn gWiFiDeviceSetProperty;
static CBWiFiDeviceCopyPropertyFn gWiFiDeviceCopyProperty;
static void *gWiFiManager;

static void CBLoadWiFi(void) {
    if (gWiFiLoaded) return;
    gWiFiLoaded = YES;
    void *handle = dlopen(
        "/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi",
        RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        printf("[ControlBridge] MobileWiFi unavailable: %s\n", dlerror());
        return;
    }
    gWiFiManagerCreate =
        (CBWiFiManagerCreateFn)dlsym(handle, "WiFiManagerClientCreate");
    gWiFiManagerCopyDevices =
        (CBWiFiManagerCopyDevicesFn)dlsym(handle, "WiFiManagerClientCopyDevices");
    gWiFiDeviceGetPower =
        (CBWiFiDeviceGetPowerFn)dlsym(handle, "WiFiDeviceClientGetPower");
    gWiFiManagerSetProperty =
        (CBWiFiManagerSetPropertyFn)dlsym(handle, "WiFiManagerClientSetProperty");
    gWiFiDeviceSetProperty =
        (CBWiFiDeviceSetPropertyFn)dlsym(handle, "WiFiDeviceClientSetProperty");
    gWiFiDeviceCopyProperty = (CBWiFiDeviceCopyPropertyFn)dlsym(handle,
        "WiFiDeviceClientCopyProperty");
    printf("[ControlBridge] MobileWiFi symbols create=%p devices=%p power=%p "
           "set=%p deviceSet=%p copy=%p\n",
           (void *)gWiFiManagerCreate, (void *)gWiFiManagerCopyDevices,
           (void *)gWiFiDeviceGetPower, (void *)gWiFiManagerSetProperty,
           (void *)gWiFiDeviceSetProperty, (void *)gWiFiDeviceCopyProperty);
}

static void *CBWiFiManager(void) {
    CBLoadWiFi();
    if (gWiFiManager) return gWiFiManager;
    if (!gWiFiManagerCreate) return NULL;
    gWiFiManager = gWiFiManagerCreate(NULL, 0);
    return gWiFiManager;
}

static void *CBWiFiDevice(void) {
    void *manager = CBWiFiManager();
    if (!manager || !gWiFiManagerCopyDevices) return NULL;
    CFArrayRef devices = gWiFiManagerCopyDevices(manager);
    void *device = NULL;
    if (devices) {
        if (CFArrayGetCount(devices) > 0)
            device = (void *)CFArrayGetValueAtIndex(devices, 0);
        // The device pointer is owned by the framework; the array is not
        // needed past this point.
        CFRelease(devices);
    }
    return device;
}

static NSDictionary *CBWiFiRead(void) {
    void *device = CBWiFiDevice();
    if (!device || !gWiFiDeviceGetPower) return CBError(@"wifi_unavailable");
    BOOL powered = gWiFiDeviceGetPower(device) != 0;
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"enabled"] = @(powered);
    if (gWiFiDeviceCopyProperty) {
        CFTypeRef value = gWiFiDeviceCopyProperty(device, CFSTR("SSID_STR"));
        if (value) {
            if (CFGetTypeID(value) == CFStringGetTypeID())
                result[@"ssid"] = (NSString *)value;
            else if (CFGetTypeID(value) == CFDataGetTypeID()) {
                NSString *text = [[[NSString alloc] initWithData:
                    (NSData *)value encoding:NSUTF8StringEncoding] autorelease];
                if (text.length) result[@"ssid"] = text;
            }
            CFRelease(value);
        }
    }
    return result;
}

static NSDictionary *CBWiFiOperation(NSString *operation,
                                     NSDictionary *request) {
    if ([operation isEqualToString:@"wifi.get"]) return CBWiFiRead();
    NSNumber *enabled = request[@"enabled"];
    if (![enabled isKindOfClass:NSNumber.class]) return CBError(@"bad_request");
    CBLoadWiFi();
    void *manager = CBWiFiManager();
    if (!manager || !gWiFiManagerSetProperty)
        return CBError(@"wifi_power_api_unavailable");
    BOOL wanted = enabled.boolValue;
    CFTypeRef value = wanted ? kCFBooleanTrue : kCFBooleanFalse;
    // MobileWiFi gates the per-user power switch behind AllowEnable. Set it
    // best-effort: older releases accept the request without it.
    gWiFiManagerSetProperty(manager, CFSTR("AllowEnable"), kCFBooleanTrue);
    // The property name differs between iPadOS generations ("powerOn" on the
    // releases the fork documented, "Power" on others). Try both and trust
    // only the read-back state, never the synchronous call.
    static CFStringRef const keys[] = { CFSTR("powerOn"), CFSTR("Power") };
    BOOL observed = NO;
    for (NSUInteger keyIndex = 0;
         keyIndex < sizeof(keys) / sizeof(keys[0]) && !observed; ++keyIndex) {
        if (gWiFiManagerSetProperty)
            gWiFiManagerSetProperty(manager, keys[keyIndex], value);
        void *device = CBWiFiDevice();
        if (device && gWiFiDeviceSetProperty)
            gWiFiDeviceSetProperty(device, keys[keyIndex], value);
        for (NSUInteger attempt = 0; attempt < 10; ++attempt) {
            usleep(100 * 1000);
            device = CBWiFiDevice();
            if (!device || !gWiFiDeviceGetPower) break;
            if ((gWiFiDeviceGetPower(device) != 0) == wanted) {
                observed = YES;
                break;
            }
        }
    }
    if (!observed) return CBError(@"power_change_not_observed");
    NSMutableDictionary *result =
        [NSMutableDictionary dictionaryWithDictionary:CBWiFiRead()];
    result[@"requested"] = @(wanted);
    return result;
}

// --- Host capabilities: Bluetooth power ------------------------------------
//
// BluetoothManager is the private classic-Bluetooth stack used by Settings and
// Control Center.  Only the on/off switch is exposed here; scanning/pairing use
// the same object but need CoreBluetooth and a run loop, which the bridge does
// not need for the panel toggle.
typedef id (*CBBluetoothSharedInstanceFn)(id, SEL);

static BOOL gBluetoothLoaded;
static Class gBluetoothManagerClass;
static id gBluetoothManager;

static void CBLoadBluetooth(void) {
    if (gBluetoothLoaded) return;
    gBluetoothLoaded = YES;
    void *handle = dlopen(
        "/System/Library/PrivateFrameworks/BluetoothManager.framework/"
        "BluetoothManager", RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        printf("[ControlBridge] BluetoothManager unavailable: %s\n", dlerror());
        return;
    }
    gBluetoothManagerClass = objc_getClass("BluetoothManager");
    printf("[ControlBridge] BluetoothManager class=%p\n",
           (void *)gBluetoothManagerClass);
}

static id CBBluetoothManager(void) {
    CBLoadBluetooth();
    if (gBluetoothManager) return gBluetoothManager;
    if (!gBluetoothManagerClass) return nil;
    SEL shared = CBSel("sharedInstance");
    if (![gBluetoothManagerClass respondsToSelector:shared]) return nil;
    __block id manager = nil;
    CBRunOnMainSync(^{
        manager = [(id)gBluetoothManagerClass performSelector:shared];
        gBluetoothManager = [manager retain];
    });
    return gBluetoothManager;
}

static BOOL CBBluetoothPowered(id manager, BOOL *ok) {
    SEL powered = CBSel("powered");
    if (!manager || ![manager respondsToSelector:powered]) {
        if (ok) *ok = NO;
        return NO;
    }
    __block BOOL value = NO;
    CBRunOnMainSync(^{
        value = ((BOOL(*)(id, SEL))objc_msgSend)(manager, powered);
    });
    if (ok) *ok = YES;
    return value;
}

static NSDictionary *CBBluetoothOperation(NSString *operation,
                                          NSDictionary *request) {
    id manager = CBBluetoothManager();
    if (!manager) return CBError(@"bluetooth_unavailable");
    BOOL ok = NO;
    if ([operation isEqualToString:@"bluetooth.get"]) {
        BOOL enabled = CBBluetoothPowered(manager, &ok);
        if (!ok) return CBError(@"bluetooth_power_api_unavailable");
        return @{ @"enabled": @(enabled) };
    }
    NSNumber *enabled = request[@"enabled"];
    if (![enabled isKindOfClass:NSNumber.class]) return CBError(@"bad_request");
    SEL setter = CBSel("setPowered:");
    if (![manager respondsToSelector:setter])
        return CBError(@"bluetooth_power_api_unavailable");
    BOOL wanted = enabled.boolValue;
    CBRunOnMainSync(^{
        ((void(*)(id, SEL, BOOL))objc_msgSend)(manager, setter, wanted);
    });
    // Do not trust the synchronous setter; poll the property like the Wi-Fi
    // path, because BluetoothManager updates the controller asynchronously.
    for (NSUInteger attempt = 0; attempt < 20; ++attempt) {
        usleep(100 * 1000);
        BOOL observed = CBBluetoothPowered(manager, &ok);
        if (ok && observed == wanted)
            return @{ @"enabled": @(observed), @"requested": @(wanted) };
    }
    return CBError(@"power_change_not_observed");
}

// --- Host capabilities: clipboard, URLs, device information -----------------

// The guest protocol caps one response at 8192 bytes.  Large clipboard text
// would otherwise make clipboard.get fail with response_too_large and the
// guest would never see the new changeCount either, so the automatic
// clipboard sync in the guest panel would keep polling a broken reply.
// Truncate the text to fit and tell the guest (truncated=YES); the panel then
// records changeCount without applying the partial text.
static NSString *CBClipboardUTF8Prefix(NSString *text, NSUInteger maxBytes) {
    if (!text.length) return @"";
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length <= maxBytes) return text;
    NSUInteger length = MIN(maxBytes, data.length);
    while (length > 0) {
        NSData *slice = [data subdataWithRange:NSMakeRange(0, length)];
        NSString *candidate = [[[NSString alloc] initWithData:slice
                                                      encoding:NSUTF8StringEncoding]
            autorelease];
        if (candidate) return candidate;
        length--;
    }
    return @"";
}

static NSDictionary *CBClipboardGetResult(NSString *text,
                                          NSInteger changeCount) {
    NSString *source = text ?: @"";
    NSUInteger budget = 6000;
    if ([source lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > budget) {
        source = CBClipboardUTF8Prefix(text, budget);
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (;;) {
        result[@"text"] = source ?: @"";
        result[@"hasText"] = @(source.length > 0);
        result[@"changeCount"] = @(changeCount);
        result[@"truncated"] = @((text.length > 0 && source.length < text.length));
        NSData *encoded = [NSJSONSerialization dataWithJSONObject:result
                                                          options:0
                                                            error:NULL];
        if (encoded.length <= kControlBridgeMaxFrame || budget <= 256)
            return result;
        budget = budget > 1024 ? budget - 512 : budget / 2;
        source = CBClipboardUTF8Prefix(text, budget);
        if (!source.length) return result;
    }
}

static NSDictionary *CBClipboardOperation(NSString *operation,
                                          NSDictionary *request) {
    // Metadata-only poll used by the guest's automatic clipboard sync.
    //
    // iOS 14+ shows a "Pasted from <app>" banner every time an app reads the
    // pasteboard *contents* ([UIPasteboard string], dataForPasteboardType:,
    // items ...).  The guest used to poll clipboard.get every 0.5 s, so the
    // banner kept popping up even when nothing had changed.  changeCount is
    // metadata and does not trigger the banner, so the guest polls this and
    // only calls clipboard.get once per real change.
    if ([operation isEqualToString:@"clipboard.info"]) {
        __block NSInteger changeCount = 0;
        CBRunOnMainSync(^{
            changeCount = (NSInteger)[UIPasteboard generalPasteboard].changeCount;
        });
        return @{ @"changeCount": @(changeCount) };
    }
    if ([operation isEqualToString:@"clipboard.get"]) {
        __block NSString *text = nil;
        __block NSInteger changeCount = 0;
        CBRunOnMainSync(^{
            UIPasteboard *pasteboard = [UIPasteboard generalPasteboard];
            // Snapshot changeCount *before* reading the string: if a copy
            // lands mid-read the guest sees a mismatch on its next poll and
            // fetches once more instead of applying text bound to the wrong
            // change count.
            changeCount = (NSInteger)pasteboard.changeCount;
            text = [[pasteboard string] copy];
        });
        NSDictionary *result = CBClipboardGetResult(text, changeCount);
        [text release];
        return result;
    }
    NSString *text = request[@"text"];
    if (![text isKindOfClass:NSString.class]) return CBError(@"bad_request");
    __block NSInteger changeCount = 0;
    CBRunOnMainSync(^{
        UIPasteboard *pasteboard = [UIPasteboard generalPasteboard];
        [pasteboard setString:text];
        changeCount = (NSInteger)pasteboard.changeCount;
    });
    return @{ @"changeCount": @(changeCount), @"length": @(text.length) };
}

static NSDictionary *CBOpenURLOperation(NSDictionary *request) {
    NSString *urlString = request[@"url"];
    if (![urlString isKindOfClass:NSString.class] || !urlString.length)
        return CBError(@"bad_request");
    __block BOOL opened = NO;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURL *url = [NSURL URLWithString:urlString];
        if (!url || !url.scheme.length) {
            dispatch_semaphore_signal(semaphore);
            return;
        }
        UIApplication *application = [UIApplication sharedApplication];
        [application openURL:url options:@{} completionHandler:^(BOOL success) {
            opened = success;
            dispatch_semaphore_signal(semaphore);
        }];
    });
    long waited = dispatch_semaphore_wait(semaphore,
        dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC));
    dispatch_release(semaphore);
    if (waited != 0) return CBError(@"open_url_timeout");
    return @{ @"opened": @(opened) };
}

static NSDictionary *CBHostInfo(void) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    __block NSString *systemVersion = nil;
    __block NSString *deviceName = nil;
    __block NSString *deviceModel = nil;
    __block double batteryLevel = -1.0;
    __block NSInteger batteryState = -1;
    __block BOOL lowPowerMode = NO;
    __block NSInteger thermalState = 0;
    CBRunOnMainSync(^{
        UIDevice *device = [UIDevice currentDevice];
        systemVersion = [[device systemVersion] copy];
        deviceName = [[device name] copy];
        deviceModel = [[device model] copy];
        if (!device.batteryMonitoringEnabled)
            device.batteryMonitoringEnabled = YES;
        batteryLevel = (double)device.batteryLevel;
        batteryState = (NSInteger)device.batteryState;
        lowPowerMode = [NSProcessInfo processInfo].lowPowerModeEnabled;
        thermalState = (NSInteger)[NSProcessInfo processInfo].thermalState;
    });
    char machine[128] = {0};
    size_t machineSize = sizeof(machine);
    if (sysctlbyname("hw.machine", machine, &machineSize, NULL, 0) == 0)
        info[@"modelIdentifier"] =
            [NSString stringWithUTF8String:machine] ?: @"";
    info[@"ipados"] = systemVersion ?: @"";
    info[@"deviceName"] = deviceName ?: @"";
    info[@"deviceModel"] = deviceModel ?: @"";
    if (batteryLevel >= 0.0)
        info[@"batteryLevel"] = @(batteryLevel);
    info[@"batteryState"] = @(batteryState);
    info[@"lowPowerMode"] = @(lowPowerMode);
    info[@"thermalState"] = @(thermalState);
    info[@"bridgeVersion"] = @(1);
    info[@"uptime"] = @([NSProcessInfo processInfo].systemUptime);
    [systemVersion release];
    [deviceName release];
    [deviceModel release];
    return info;
}

// --- Request dispatch -------------------------------------------------------

NSArray<NSString *> *VZControlBridgeSupportedOperations(void) {
    return @[ @"ping", @"host.info",
              @"brightness.get", @"brightness.set",
              @"wifi.get", @"wifi.set", @"wifi.snapshot", @"wifi.scan",
              @"wifi.associate", @"wifi.disassociate", @"wifi.known",
              @"bluetooth.get", @"bluetooth.set", @"bluetooth.snapshot",
              @"bluetooth.scan", @"bluetooth.connect", @"bluetooth.disconnect",
              @"volume.get", @"volume.set",
              @"airdrop.get", @"airdrop.set",
              @"clipboard.get", @"clipboard.set", @"clipboard.info",
              @"open.url" ];
}

static NSDictionary *CBPerformOperation(NSString *operation,
                                        NSDictionary *request) {
    // Capability extensions first (Wi-Fi scan/join, Bluetooth devices, volume,
    // AirDrop); they return nil for operations they do not implement.
    NSDictionary *extension = CBExtensionPerform(operation, request);
    if (extension) return extension;
    if ([operation isEqualToString:@"ping"])
        return @{ @"pong": @YES, @"bridge": @1, @"port": @(VZ_CONTROL_BRIDGE_PORT) };
    if ([operation isEqualToString:@"host.info"]) return CBHostInfo();
    if ([operation hasPrefix:@"brightness."])
        return CBBrightnessOperation(operation, request);
    if ([operation hasPrefix:@"wifi."])
        return CBWiFiOperation(operation, request);
    if ([operation hasPrefix:@"bluetooth."])
        return CBBluetoothOperation(operation, request);
    if ([operation hasPrefix:@"clipboard."])
        return CBClipboardOperation(operation, request);
    if ([operation isEqualToString:@"open.url"])
        return CBOpenURLOperation(request);
    return CBError(@"unsupported_operation");
}

static NSData *CBHandleRequest(NSData *payload) {
    NSError *error = nil;
    id object = [NSJSONSerialization JSONObjectWithData:payload
                                                options:0
                                                  error:&error];
    if (![object isKindOfClass:NSDictionary.class]) {
        printf("[ControlBridge] malformed request: %s\n",
               error.localizedDescription.UTF8String ?: "invalid JSON");
        return [CBJSONString(CBError(@"bad_request")) dataUsingEncoding:
            NSUTF8StringEncoding];
    }
    NSDictionary *request = object;
    NSString *operation = request[@"op"];
    if (![operation isKindOfClass:NSString.class] || !operation.length)
        return [CBJSONString(CBError(@"bad_request")) dataUsingEncoding:
            NSUTF8StringEncoding];
    NSDictionary *response = nil;
    @try {
        response = CBPerformOperation(operation, request);
    } @catch (NSException *exception) {
        printf("[ControlBridge] %s threw %s: %s\n", operation.UTF8String,
               exception.name.UTF8String,
               exception.reason.UTF8String ?: "(no reason)");
        response = CBError(@"internal_error");
    }
    NSData *encoded = [CBJSONString(response) dataUsingEncoding:
        NSUTF8StringEncoding];
    if (encoded.length > kControlBridgeMaxFrame)
        encoded = [CBJSONString(CBError(@"response_too_large"))
            dataUsingEncoding:NSUTF8StringEncoding];
    return encoded;
}

// --- Socket helpers ---------------------------------------------------------

static BOOL CBSendAll(int fd, const void *bytes, size_t length) {
    const uint8_t *cursor = bytes;
    uint64_t deadline = CBNowMilliseconds() + 5000;
    while (length > 0) {
        ssize_t sent = send(fd, cursor, length, 0);
        if (sent > 0) {
            cursor += sent;
            length -= (size_t)sent;
            continue;
        }
        if (sent < 0 && errno == EINTR) continue;
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (CBNowMilliseconds() >= deadline) return NO;
            usleep(2000);
            continue;
        }
        return NO;
    }
    return YES;
}

// timeoutMilliseconds <= 0 means block until data, EOF or a shutdown from
// VZControlBridgeReset().
static BOOL CBRecvAll(int fd, void *bytes, size_t length,
                      int timeoutMilliseconds) {
    uint8_t *cursor = bytes;
    uint64_t deadline = timeoutMilliseconds > 0
        ? CBNowMilliseconds() + (uint64_t)timeoutMilliseconds : 0;
    while (length > 0) {
        if (!CBConnectionIsCurrent(fd)) return NO;
        ssize_t received = recv(fd, cursor, length, 0);
        if (received > 0) {
            cursor += received;
            length -= (size_t)received;
            continue;
        }
        if (received == 0) return NO;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (deadline && CBNowMilliseconds() >= deadline) return NO;
            usleep(2000);
            continue;
        }
        return NO;
    }
    return YES;
}

// --- Request execution watchdog --------------------------------------------
//
// A private framework call inside one of the capability extensions can block
// indefinitely (for example an XPC/runloop callback that never arrives on
// iPadOS).  Running such a request inline in the read loop wedges the whole
// bridge: the guest daemon gives up after its timeout, drops the vsock
// connection and the host never reconnects, so every later request (Wi-Fi,
// Bluetooth, brightness...) fails with host_unavailable and the injected
// Control Center tiles appear to do nothing.
//
// Every request therefore runs on its own worker thread.  The read loop waits
// for it with a bounded deadline and answers host_op_timeout when the worker
// overruns, so a single bad operation can no longer take the bridge down with
// it.  The abandoned worker keeps running (there is no portable way to cancel
// an arbitrary framework call) but can no longer write a response.
static const int kControlBridgeRequestWatchdogMs = 6000;

typedef struct {
    NSData *payload;
    NSData *response;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    int done;
    int abandoned;
    int refcount;
} CBRequestContext;

static void CBRequestContextRelease(CBRequestContext *context) {
    if (!context) return;
    pthread_mutex_lock(&context->lock);
    int remaining = --context->refcount;
    pthread_mutex_unlock(&context->lock);
    if (remaining > 0) return;
    [context->payload release];
    [context->response release];
    pthread_cond_destroy(&context->cond);
    pthread_mutex_destroy(&context->lock);
    free(context);
}

static void *CBRequestWorkerMain(void *opaque) {
    CBRequestContext *context = opaque;
    @autoreleasepool {
        NSData *response = CBHandleRequest(context->payload);
        pthread_mutex_lock(&context->lock);
        if (!context->abandoned) {
            context->response = [response retain];
        }
        context->done = 1;
        pthread_cond_broadcast(&context->cond);
        pthread_mutex_unlock(&context->lock);
    }
    CBRequestContextRelease(context);
    return NULL;
}

static NSString *CBRequestOperationName(NSData *payload) {
    id object = [NSJSONSerialization JSONObjectWithData:payload
                                                options:0
                                                  error:NULL];
    if (![object isKindOfClass:NSDictionary.class]) return nil;
    id operation = ((NSDictionary *)object)[@"op"];
    return [operation isKindOfClass:NSString.class] ? operation : nil;
}

static NSData *CBErrorPayload(NSDictionary *error) {
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:error
                                                       options:0
                                                         error:NULL];
    if (!encoded)
        encoded = [@"{\"error\":\"encode_failed\"}"
            dataUsingEncoding:NSUTF8StringEncoding];
    return encoded;
}

// Runs one request with a bounded deadline.  Never returns nil.
static NSData *CBExecuteRequestWithWatchdog(NSData *payload) {
    NSString *operation = CBRequestOperationName(payload);
    CBRequestContext *context = calloc(1, sizeof(*context));
    if (!context) return CBErrorPayload(CBError(@"out_of_memory"));
    context->payload = [payload copy];
    context->refcount = 2;
    pthread_mutex_init(&context->lock, NULL);
    pthread_cond_init(&context->cond, NULL);

    pthread_t worker;
    if (pthread_create(&worker, NULL, CBRequestWorkerMain, context) != 0) {
        pthread_mutex_lock(&context->lock);
        context->refcount = 1;
        pthread_mutex_unlock(&context->lock);
        CBRequestContextRelease(context);
        printf("[ControlBridge] could not spawn request worker\n");
        return CBErrorPayload(CBError(@"internal_error"));
    }
    pthread_detach(worker);

    struct timespec wait = {
        kControlBridgeRequestWatchdogMs / 1000,
        (long)(kControlBridgeRequestWatchdogMs % 1000) * 1000000L
    };
    pthread_mutex_lock(&context->lock);
    BOOL timedOut = NO;
    while (!context->done) {
        int waited = pthread_cond_timedwait_relative_np(&context->cond,
                                                        &context->lock, &wait);
        if (waited == ETIMEDOUT) {
            timedOut = !context->done;
            break;
        }
    }
    NSData *response = nil;
    if (timedOut) {
        context->abandoned = 1;
        printf("[ControlBridge] op %s exceeded %d ms; replying "
               "host_op_timeout\n",
               (operation ?: @"?").UTF8String,
               kControlBridgeRequestWatchdogMs);
    } else {
        response = [context->response retain];
    }
    pthread_mutex_unlock(&context->lock);

    if (timedOut) {
        response = [CBErrorPayload(@{
            @"error": @"host_op_timeout",
            @"op": operation ?: @"",
            @"timeoutMs": @(kControlBridgeRequestWatchdogMs)
        }) retain];
    } else if (!response) {
        response = [CBErrorPayload(CBError(@"internal_error")) retain];
    }
    CBRequestContextRelease(context);
    return [response autorelease];
}

// --- Connection lifecycle ---------------------------------------------------

static void VZControlBridgeAttemptConnect(void);
static void VZControlBridgeScheduleRetry(uint64_t generation,
                                         NSUInteger attempt);
static void *VZControlBridgeThreadMain(void *opaque);

static void VZControlBridgeDidReceiveConnection(id connection,
                                                NSError *error,
                                                uint64_t generation) {
    pthread_mutex_lock(&gControlBridgeLock);
    BOOL stale = (generation != gControlBridgeGeneration);
    gControlBridgeConnecting = NO;
    pthread_mutex_unlock(&gControlBridgeLock);
    if (stale) return;
    if (error || !connection) {
        pthread_mutex_lock(&gControlBridgeLock);
        NSUInteger attempt = ++gControlBridgeAttempt;
        pthread_mutex_unlock(&gControlBridgeLock);
        if (attempt == 1 || attempt % 10 == 0)
            printf("[ControlBridge] guest daemon not ready (attempt %lu): %s\n",
                   (unsigned long)attempt,
                   error.localizedDescription.UTF8String ?: "nil connection");
        VZControlBridgeScheduleRetry(generation, attempt);
        return;
    }
    int fd = (int)((NSInteger(*)(id, SEL))objc_msgSend)(connection,
                                                       CBSel("fileDescriptor"));
    int noSigPipe = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
    int receiveTimeoutMs = 15000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &(struct timeval){0,
        receiveTimeoutMs * 1000}, sizeof(struct timeval));
    int sendTimeoutMs = 5000;
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &(struct timeval){
        sendTimeoutMs / 1000, (sendTimeoutMs % 1000) * 1000},
        sizeof(struct timeval));
    pthread_mutex_lock(&gControlBridgeLock);
    [gControlBridgeConnection release];
    gControlBridgeConnection = [connection retain];
    gControlBridgeFd = fd;
    gControlBridgeAttempt = 0;
    uint64_t currentGeneration = gControlBridgeGeneration;
    pthread_mutex_unlock(&gControlBridgeLock);
    printf("[ControlBridge] connected to guest daemon on vsock port %u fd=%d\n",
           VZ_CONTROL_BRIDGE_PORT, fd);
    VZControlBridgeThreadContext *context = calloc(1,
                                                   sizeof(*context));
    if (!context) return;
    context->fd = fd;
    context->generation = currentGeneration;
    pthread_t thread;
    if (pthread_create(&thread, NULL, (void *(*)(void *))
            VZControlBridgeThreadMain, context) != 0) {
        printf("[ControlBridge] could not spawn bridge thread\n");
        free(context);
        return;
    }
    pthread_detach(thread);
}

static void VZControlBridgeAttemptConnect(void) {
    if (!pthread_main_np()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            VZControlBridgeAttemptConnect();
        });
        return;
    }
    pthread_mutex_lock(&gControlBridgeLock);
    if (gControlBridgeConnecting || gControlBridgeFd >= 0 ||
        !gControlBridgeVirtualMachine) {
        pthread_mutex_unlock(&gControlBridgeLock);
        return;
    }
    id virtualMachine = [gControlBridgeVirtualMachine retain];
    uint64_t generation = gControlBridgeGeneration;
    pthread_mutex_unlock(&gControlBridgeLock);

    NSArray *devices = nil;
    if ([virtualMachine respondsToSelector:CBSel("socketDevices")])
        devices = CBMsg(virtualMachine, "socketDevices");
    else if ([virtualMachine respondsToSelector:CBSel("_socketDevices")])
        devices = CBMsg(virtualMachine, "_socketDevices");
    id device = devices.count ? devices.firstObject : nil;
    if (!device) {
        [virtualMachine release];
        printf("[ControlBridge] no Virtio socket device on this VM; retrying\n");
        VZControlBridgeScheduleRetry(generation, 1);
        return;
    }
    pthread_mutex_lock(&gControlBridgeLock);
    gControlBridgeConnecting = YES;
    pthread_mutex_unlock(&gControlBridgeLock);
    void (^handler)(id, NSError *) = ^(id connection, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            VZControlBridgeDidReceiveConnection(connection, error, generation);
        });
    };
    ((void(*)(id, SEL, uint32_t, id))objc_msgSend)(
        device, CBSel("connectToPort:completionHandler:"),
        VZ_CONTROL_BRIDGE_PORT, handler);
    // Watchdog: VZ may drop a connect completion (for example while iPadOS
    // suspends the app for a moment). Without this the "connecting" flag
    // stays set and the bridge never retries until the app is relaunched.
    uint64_t watchedGeneration = generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC),
        dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&gControlBridgeLock);
        BOOL stalled = gControlBridgeConnecting &&
            gControlBridgeFd < 0 &&
            watchedGeneration == gControlBridgeGeneration;
        if (stalled) {
            gControlBridgeConnecting = NO;
            gControlBridgeAttempt++;
        }
        pthread_mutex_unlock(&gControlBridgeLock);
        if (!stalled) return;
        printf("[ControlBridge] connect attempt stalled; retrying\n");
        VZControlBridgeAttemptConnect();
    });
    [virtualMachine release];
}

static void VZControlBridgeScheduleRetry(uint64_t generation,
                                         NSUInteger attempt) {
    if (attempt > 100000) return;
    uint64_t delayMilliseconds = 2000;
    if (attempt > 3) delayMilliseconds = MIN((uint64_t)attempt * 1000, 8000);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(delayMilliseconds * NSEC_PER_MSEC)),
        dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&gControlBridgeLock);
        BOOL stale = (generation != gControlBridgeGeneration);
        pthread_mutex_unlock(&gControlBridgeLock);
        if (!stale) VZControlBridgeAttemptConnect();
    });
}

static void *VZControlBridgeThreadMain(void *opaque) {
    VZControlBridgeThreadContext *context = opaque;
    int fd = context->fd;
    uint64_t generation = context->generation;
    free(context);
    @autoreleasepool {
        uint8_t reply[sizeof(kControlBridgeHello)];
        BOOL handshake =
            CBSendAll(fd, kControlBridgeHello, sizeof(kControlBridgeHello)) &&
            CBRecvAll(fd, reply, sizeof(reply), 15000) &&
            memcmp(reply, kControlBridgeHello, sizeof(reply)) == 0;
        if (!handshake) {
            printf("[ControlBridge] guest handshake failed\n");
        } else {
            // Switch to blocking reads; VZControlBridgeReset() shuts the
            // socket down to wake this thread.
            struct timeval blocking = {0, 0};
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &blocking,
                       sizeof(blocking));
            while (CBConnectionIsCurrent(fd)) {
                @autoreleasepool {
                    uint8_t header[5];
                    if (!CBRecvAll(fd, header, sizeof(header), 0)) break;
                    if (header[0] != 'J') {
                        printf("[ControlBridge] unexpected opcode 0x%02x\n",
                               header[0]);
                        break;
                    }
                    uint32_t length = ((uint32_t)header[1] << 24) |
                                      ((uint32_t)header[2] << 16) |
                                      ((uint32_t)header[3] << 8) |
                                      (uint32_t)header[4];
                    if (length == 0 || length > kControlBridgeMaxFrame) {
                        printf("[ControlBridge] bad frame length %u\n", length);
                        break;
                    }
                    NSMutableData *payload = [NSMutableData dataWithLength:
                        length];
                    if (!CBRecvAll(fd, payload.mutableBytes, length, 0)) break;
                    NSData *response = CBExecuteRequestWithWatchdog(payload);
                    if (!response.length) break;
                    uint32_t responseLength = (uint32_t)response.length;
                    // Response frames carry only the big-endian length:
                    // [BE u32][JSON].  Sending a 5-byte header here shifts
                    // every response by one byte and the guest rejects it as
                    // invalid JSON.
                    uint8_t out[4] = {
                        (uint8_t)(responseLength >> 24),
                        (uint8_t)(responseLength >> 16),
                        (uint8_t)(responseLength >> 8),
                        (uint8_t)responseLength
                    };
                    if (!CBSendAll(fd, out, sizeof(out)) ||
                        !CBSendAll(fd, response.bytes, response.length))
                        break;
                }
            }
        }
    }
    printf("[ControlBridge] guest connection ended\n");
    pthread_mutex_lock(&gControlBridgeLock);
    BOOL owned = (gControlBridgeFd == fd);
    if (owned) {
        gControlBridgeFd = -1;
        [gControlBridgeConnection release];
        gControlBridgeConnection = nil;
    }
    BOOL attached = (gControlBridgeVirtualMachine != nil) &&
        (generation == gControlBridgeGeneration);
    pthread_mutex_unlock(&gControlBridgeLock);
    shutdown(fd, SHUT_RDWR);
    if (owned == NO) return NULL;
    if (attached) {
        // The guest may still be rebooting; keep trying while the VM is
        // attached. Reset() clears the generation and stops this loop.
        dispatch_async(dispatch_get_main_queue(), ^{
            VZControlBridgeScheduleRetry(generation, 1);
        });
    }
    return NULL;
}

// --- Public API -------------------------------------------------------------

void VZControlBridgeAttachToVirtualMachine(id virtualMachine) {
    if (!virtualMachine) return;
    pthread_mutex_lock(&gControlBridgeLock);
    [gControlBridgeVirtualMachine release];
    gControlBridgeVirtualMachine = [virtualMachine retain];
    gControlBridgeAttempt = 0;
    BOOL alreadyConnected = (gControlBridgeFd >= 0);
    pthread_mutex_unlock(&gControlBridgeLock);
    if (alreadyConnected) return;
    printf("[ControlBridge] attaching host bridge on vsock port %u\n",
           VZ_CONTROL_BRIDGE_PORT);
    VZControlBridgeAttemptConnect();
}

void VZControlBridgeReset(void) {
    pthread_mutex_lock(&gControlBridgeLock);
    gControlBridgeGeneration++;
    int fd = gControlBridgeFd;
    gControlBridgeFd = -1;
    id connection = gControlBridgeConnection;
    gControlBridgeConnection = nil;
    id virtualMachine = gControlBridgeVirtualMachine;
    gControlBridgeVirtualMachine = nil;
    gControlBridgeConnecting = NO;
    gControlBridgeAttempt = 0;
    pthread_mutex_unlock(&gControlBridgeLock);
    if (fd >= 0) shutdown(fd, SHUT_RDWR);
    [connection release];
    [virtualMachine release];
}
