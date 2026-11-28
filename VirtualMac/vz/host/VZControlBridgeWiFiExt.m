#import "VZControlBridgeExtensions.h"

#import <CoreFoundation/CoreFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <pthread.h>

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// WiFi host capability extension (iOS/iPadOS host side of the control bridge).
//
// The guest's native Wi-Fi UI (ControlCenter / ControlCenterHelper / Wi-Fi.appex
// / System Settings, see vz/guest/controlbridge/nativecc/modules/ncc_wifi.m) is
// served by this file over the existing unix-socket bridge:
//
//   {"op":"wifi.snapshot"}                              -> status + cached networks
//   {"op":"wifi.scan"}                                  -> fresh MobileWiFi scan
//   {"op":"wifi.setPower","enabled":<bool>}             -> status after read-back
//   {"op":"wifi.associate","ssid":…,"password":…,…}     -> status after join
//   {"op":"wifi.disassociate"}                          -> status
//   {"op":"wifi.known"}                                 -> known networks
//
// All private APIs are resolved at runtime (dlopen/dlsym/objc_class); when a
// framework/symbol/class is absent the operation answers
// {"error":"wifi_*_unavailable"} instead of crashing or touching stock state.
//
// Threading contract (inherited from VZControlBridgeExtensions.h): called on
// the bridge's request thread, never on the UI main thread.  The MobileWiFi
// scan below spins a private CFRunLoop on that thread for at most ~5 s.
//
// This file is compiled as MRC (the app target has no -fobjc-arc).

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

static NSDictionary *CBWError(NSString *code)
{
    return @{ @"error": code ?: @"wifi_unavailable" };
}

static NSNumber *CBWNumber(id value)
{
    return [value isKindOfClass:NSNumber.class] ? (NSNumber *)value : nil;
}

static NSString *CBWString(id value)
{
    if ([value isKindOfClass:NSString.class])
        return (NSString *)value;
    if ([value isKindOfClass:NSData.class]) {
        NSString *text = [[[NSString alloc] initWithData:(NSData *)value
                                                encoding:NSUTF8StringEncoding]
            autorelease];
        return text;
    }
    return nil;
}

static uint64_t CBWNowMilliseconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000);
}

static NSString *CBWFormatBSSID(CFTypeRef value)
{
    if (!value)
        return nil;
    if (CFGetTypeID(value) == CFStringGetTypeID())
        return (NSString *)value;
    if (CFGetTypeID(value) == CFDataGetTypeID()) {
        NSData *data = (NSData *)value;
        if (data.length != 6)
            return nil;
        const unsigned char *bytes = (const unsigned char *)data.bytes;
        return [NSString stringWithFormat:@"%02x:%02x:%02x:%02x:%02x:%02x",
                                          bytes[0], bytes[1], bytes[2], bytes[3],
                                          bytes[4], bytes[5]];
    }
    return nil;
}

// ---------------------------------------------------------------------------
// MobileWiFi.framework (private) - power / status / scan / known networks
// ---------------------------------------------------------------------------

typedef void *CBWWiFiManagerRef;
typedef void *CBWWiFiDeviceRef;
typedef void *CBWWiFiNetworkRef;

typedef CBWWiFiManagerRef (*CBWManagerCreateFn)(CFAllocatorRef, uint32_t);
typedef CFArrayRef (*CBWManagerCopyDevicesFn)(CBWWiFiManagerRef);
typedef CFArrayRef (*CBWManagerCopyNetworksFn)(CBWWiFiManagerRef);
typedef int (*CBWDeviceGetPowerFn)(CBWWiFiDeviceRef);
typedef void (*CBWManagerSetPropertyFn)(CBWWiFiManagerRef, CFStringRef, CFTypeRef);
typedef void (*CBWDeviceSetPropertyFn)(CBWWiFiDeviceRef, CFStringRef, CFTypeRef);
typedef CFTypeRef (*CBWDeviceCopyPropertyFn)(CBWWiFiDeviceRef, CFStringRef);
typedef CFTypeRef (*CBWDeviceCopyCurrentNetworkFn)(CBWWiFiDeviceRef);
typedef CFStringRef (*CBWDeviceGetInterfaceNameFn)(CBWWiFiDeviceRef);
typedef CFDictionaryRef (*CBWNetworkCopyRecordFn)(CBWWiFiNetworkRef);
typedef void (*CBWManagerScheduleFn)(CBWWiFiManagerRef, CFRunLoopRef,
                                     CFStringRef);
typedef void (*CBWManagerUnscheduleFn)(CBWWiFiManagerRef, CFRunLoopRef,
                                       CFStringRef);
typedef void (*CBWScanCallbackFn)(CBWWiFiDeviceRef, CFArrayRef, CFErrorRef,
                                  void *);
typedef void (*CBWScanAsyncFn)(CBWWiFiDeviceRef, CFDictionaryRef,
                               CBWScanCallbackFn, void *);

static pthread_mutex_t gCBWLock = PTHREAD_MUTEX_INITIALIZER;
typedef BOOL (*CBWManagerSetPowerFn)(void *, BOOL);
typedef int  (*CBWManagerGetPowerFn)(void *);
typedef void (*CBWManagerEnableDisableFn)(void *);
typedef BOOL (*CBWDeviceSetPowerFn)(void *, BOOL);

static BOOL gCBWLoaded;
static BOOL gCBWAvailable;
static CBWManagerCreateFn gCBWManagerCreate;
static CBWManagerCopyDevicesFn gCBWManagerCopyDevices;
static CBWManagerCopyNetworksFn gCBWManagerCopyNetworks;
static CBWDeviceGetPowerFn gCBWDeviceGetPower;
static CBWManagerSetPropertyFn gCBWManagerSetProperty;
static CBWDeviceSetPropertyFn gCBWDeviceSetProperty;
static CBWDeviceCopyPropertyFn gCBWDeviceCopyProperty;
static CBWDeviceCopyCurrentNetworkFn gCBWDeviceCopyCurrentNetwork;
static CBWDeviceGetInterfaceNameFn gCBWDeviceGetInterfaceName;
static CBWNetworkCopyRecordFn gCBWNetworkCopyRecord;
static CBWManagerScheduleFn gCBWManagerSchedule;
static CBWManagerUnscheduleFn gCBWManagerUnschedule;
static CBWScanAsyncFn gCBWScanAsync;
static CBWManagerSetPowerFn gCBWManagerSetPower;
static CBWManagerGetPowerFn gCBWManagerGetPower;
static CBWManagerEnableDisableFn gCBWManagerEnable;
static CBWManagerEnableDisableFn gCBWManagerDisable;
static CBWDeviceSetPowerFn gCBWDeviceSetPower;

// Latest scan cache, shared between wifi.snapshot and wifi.scan.  Both are
// called on the bridge request thread; the mutex keeps this safe if the
// bridge is ever made concurrent.
static pthread_mutex_t gCBWCacheLock = PTHREAD_MUTEX_INITIALIZER;
static NSArray *gCBWCacheNetworks;      // retained array of NSDictionary
static uint64_t gCBWCacheTimestamp;     // ms

static BOOL CBWLoadMobileWiFi(void)
{
    pthread_mutex_lock(&gCBWLock);
    if (gCBWLoaded) {
        BOOL available = gCBWAvailable;
        pthread_mutex_unlock(&gCBWLock);
        return available;
    }
    gCBWLoaded = YES;

    void *handle = dlopen(
        "/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi",
        RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        printf("[CBWiFiExt] MobileWiFi unavailable: %s\n", dlerror());
        pthread_mutex_unlock(&gCBWLock);
        return NO;
    }
    gCBWManagerCreate =
        (CBWManagerCreateFn)dlsym(handle, "WiFiManagerClientCreate");
    gCBWManagerCopyDevices =
        (CBWManagerCopyDevicesFn)dlsym(handle, "WiFiManagerClientCopyDevices");
    gCBWManagerCopyNetworks =
        (CBWManagerCopyNetworksFn)dlsym(handle, "WiFiManagerClientCopyNetworks");
    gCBWDeviceGetPower =
        (CBWDeviceGetPowerFn)dlsym(handle, "WiFiDeviceClientGetPower");
    gCBWManagerSetProperty = (CBWManagerSetPropertyFn)dlsym(
        handle, "WiFiManagerClientSetProperty");
    gCBWDeviceSetProperty = (CBWDeviceSetPropertyFn)dlsym(
        handle, "WiFiDeviceClientSetProperty");
    gCBWDeviceCopyProperty = (CBWDeviceCopyPropertyFn)dlsym(
        handle, "WiFiDeviceClientCopyProperty");
    gCBWDeviceCopyCurrentNetwork = (CBWDeviceCopyCurrentNetworkFn)dlsym(
        handle, "WiFiDeviceClientCopyCurrentNetwork");
    gCBWDeviceGetInterfaceName = (CBWDeviceGetInterfaceNameFn)dlsym(
        handle, "WiFiDeviceClientGetInterfaceName");
    gCBWNetworkCopyRecord = (CBWNetworkCopyRecordFn)dlsym(
        handle, "WiFiNetworkCopyRecord");
    gCBWManagerSchedule = (CBWManagerScheduleFn)dlsym(
        handle, "WiFiManagerClientScheduleWithRunLoop");
    gCBWManagerUnschedule = (CBWManagerUnscheduleFn)dlsym(
        handle, "WiFiManagerClientUnscheduleFromRunLoop");
    gCBWScanAsync = (CBWScanAsyncFn)dlsym(handle, "WiFiDeviceClientScanAsync");
    gCBWManagerSetPower = (CBWManagerSetPowerFn)dlsym(
        handle, "WiFiManagerClientSetPower");
    gCBWManagerGetPower = (CBWManagerGetPowerFn)dlsym(
        handle, "WiFiManagerClientGetPower");
    gCBWManagerEnable = (CBWManagerEnableDisableFn)dlsym(
        handle, "WiFiManagerClientEnable");
    gCBWManagerDisable = (CBWManagerEnableDisableFn)dlsym(
        handle, "WiFiManagerClientDisable");
    gCBWDeviceSetPower = (CBWDeviceSetPowerFn)dlsym(
        handle, "WiFiDeviceClientSetPower");

    gCBWAvailable = (gCBWManagerCreate && gCBWManagerCopyDevices) ? YES : NO;
    printf("[CBWiFiExt] MobileWiFi handle=%p ok=%d create=%p devices=%p "
           "power=%p set=%p devset=%p copy=%p "
           "current=%p networks=%p record=%p scan=%p\n",
           handle, gCBWAvailable, (void *)gCBWManagerCreate,
           (void *)gCBWManagerCopyDevices, (void *)gCBWDeviceGetPower,
           (void *)gCBWManagerSetProperty, (void *)gCBWDeviceSetProperty,
           (void *)gCBWDeviceCopyProperty, (void *)gCBWDeviceCopyCurrentNetwork,
           (void *)gCBWManagerCopyNetworks, (void *)gCBWNetworkCopyRecord,
           (void *)gCBWScanAsync);
    pthread_mutex_unlock(&gCBWLock);
    return gCBWAvailable;
}

// The manager object is cached for the lifetime of the host app; WiFiManager
// reference counting in MobileWiFi is effectively process-wide.
static CBWWiFiManagerRef gCBWManager;
static BOOL gCBWManagerAttempted;

static CBWWiFiManagerRef CBWManager(void)
{
    if (!CBWLoadMobileWiFi())
        return NULL;
    if (gCBWManagerAttempted)
        return gCBWManager;
    gCBWManagerAttempted = YES;
    if (gCBWManagerCreate)
        gCBWManager = gCBWManagerCreate(NULL, 0);
    return gCBWManager;
}

static CBWWiFiDeviceRef CBWDevice(void)
{
    CBWWiFiManagerRef manager = CBWManager();
    if (!manager || !gCBWManagerCopyDevices)
        return NULL;
    CFArrayRef devices = gCBWManagerCopyDevices(manager);
    if (!devices)
        return NULL;
    CBWWiFiDeviceRef device = NULL;
    if (CFArrayGetCount(devices) > 0)
        device = (CBWWiFiDeviceRef)CFArrayGetValueAtIndex(devices, 0);
    // The device pointer is owned by the framework.
    CFRelease(devices);
    return device;
}

// Maps a MobileWiFi scan-record dictionary (WiFiNetworkCopyRecord) to the
// small JSON shape the guest expects.  Key names follow the fork's
// WirelessService (SSID / SSID_STR / BSSID / RSSI / CHANNEL / SECURITY).
static NSString *CBWSecurityLabelFromValue(id value)
{
    if (!value)
        return nil;
    if ([value isKindOfClass:NSString.class]) {
        NSString *text = [(NSString *)value lowercaseString];
        if ([text isEqualToString:@"none"] || [text isEqualToString:@"open"] ||
            [text isEqualToString:@"nopass"])
            return @"open";
        return text;
    }
    if ([value isKindOfClass:NSNumber.class]) {
        unsigned long long bits = [(NSNumber *)value unsignedLongLongValue];
        if (bits == 0)
            return @"open";
        if (bits & 0x8)
            return @"wpa3";
        if (bits & 0x4)
            return @"wpa2";
        if (bits & 0x2)
            return @"wpa";
        if (bits & 0x1)
            return @"wep";
        return @"wpa2";
    }
    return nil;
}

static NSDictionary *CBWNetworkDictionary(CBWWiFiNetworkRef network)
{
    if (!network)
        return nil;
    NSDictionary *record = nil;
    if (gCBWNetworkCopyRecord) {
        CFDictionaryRef copied = gCBWNetworkCopyRecord(network);
        if (copied) {
            record = (NSDictionary *)copied; // released below
        }
    }
    if (!record)
        return nil;

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSString *ssid = CBWString(record[@"SSID_STR"]);
    if (!ssid.length)
        ssid = CBWString(record[@"SSID"]);
    if (!ssid.length)
        ssid = CBWString(record[@"Name"]);
    if (ssid.length)
        result[@"ssid"] = ssid;

    NSString *bssid = CBWFormatBSSID((__bridge CFTypeRef)record[@"BSSID"]);
    if (!bssid.length)
        bssid = CBWFormatBSSID((__bridge CFTypeRef)record[@"BSSID_DATA"]);
    if (bssid.length)
        result[@"bssid"] = bssid;

    id rssi = record[@"RSSI"] ?: record[@"RSSI_CTL_AGR"];
    if ([rssi isKindOfClass:NSNumber.class])
        result[@"rssi"] = rssi;
    id noise = record[@"NOISE"];
    if ([noise isKindOfClass:NSNumber.class])
        result[@"noise"] = noise;
    id channel = record[@"CHANNEL"];
    if ([channel isKindOfClass:NSNumber.class])
        result[@"channel"] = channel;
    id channelFlags = record[@"CHANNEL_FLAGS"];
    if ([channelFlags isKindOfClass:NSNumber.class])
        result[@"channelFlags"] = channelFlags;

    NSString *security = CBWSecurityLabelFromValue(record[@"SECURITY"]);
    if (!security.length)
        security = CBWSecurityLabelFromValue(record[@"SECURITY_TYPE"]);
    if (!security.length)
        security = CBWSecurityLabelFromValue(record[@"WPA_SECURITY"]);
    if (!security.length)
        security = CBWSecurityLabelFromValue(record[@"Security"]);
    result[@"security"] = security.length ? security : @"unknown";

    CFRelease((CFTypeRef)record);
    return result.count ? result : nil;
}

static NSDictionary *CBWPropertyValue(CBWWiFiDeviceRef device, CFStringRef key)
{
    if (!device || !gCBWDeviceCopyProperty)
        return nil;
    CFTypeRef value = gCBWDeviceCopyProperty(device, key);
    if (!value)
        return nil;
    return (NSDictionary *)value; // caller must CFRelease
}

static NSDictionary *CBWCurrentNetwork(void)
{
    CBWWiFiDeviceRef device = CBWDevice();
    if (!device)
        return nil;
    NSMutableDictionary *current = [NSMutableDictionary dictionary];

    if (gCBWDeviceCopyCurrentNetwork) {
        CBWWiFiNetworkRef network =
            (CBWWiFiNetworkRef)gCBWDeviceCopyCurrentNetwork(device);
        if (network) {
            NSDictionary *mapped = CBWNetworkDictionary(network);
            if (mapped.count)
                [current addEntriesFromDictionary:mapped];
            CFRelease((CFTypeRef)network);
        }
    }

    if (!current[@"ssid"] && gCBWDeviceCopyProperty) {
        NSDictionary *ssidValue = CBWPropertyValue(device, CFSTR("SSID_STR"));
        if ([ssidValue isKindOfClass:NSString.class])
            current[@"ssid"] = ssidValue;
        else if ([ssidValue isKindOfClass:NSData.class])
            current[@"ssid"] = CBWString(ssidValue);
        if (ssidValue)
            CFRelease((CFTypeRef)ssidValue);

        NSDictionary *bssidValue = CBWPropertyValue(device, CFSTR("BSSID"));
        if (bssidValue) {
            NSString *bssid = [bssidValue isKindOfClass:NSString.class]
                ? (NSString *)bssidValue
                : CBWFormatBSSID((__bridge CFTypeRef)bssidValue);
            if (bssid.length)
                current[@"bssid"] = bssid;
            CFRelease((CFTypeRef)bssidValue);
        }
        NSDictionary *rssiValue = CBWPropertyValue(device, CFSTR("RSSI"));
        if ([rssiValue isKindOfClass:NSNumber.class])
            current[@"rssi"] = rssiValue;
        if (rssiValue)
            CFRelease((CFTypeRef)rssiValue);
        NSDictionary *channelValue = CBWPropertyValue(device, CFSTR("CHANNEL"));
        if ([channelValue isKindOfClass:NSNumber.class])
            current[@"channel"] = channelValue;
        if (channelValue)
            CFRelease((CFTypeRef)channelValue);
    }
    if (!current[@"security"])
        current[@"security"] = @"unknown";
    return current.count > 1 ? current : nil;
}

static NSString *CBWInterfaceName(CBWWiFiDeviceRef device)
{
    if (device && gCBWDeviceGetInterfaceName) {
        CFStringRef name = gCBWDeviceGetInterfaceName(device);
        if (name) {
            NSString *text = (NSString *)name;
            return text.length ? text : @"en0";
        }
    }
    return @"en0";
}

static NSDictionary *CBWStatus(void)
{
    if (!CBWLoadMobileWiFi())
        return CBWError(@"wifi_api_unavailable");
    CBWWiFiManagerRef manager = CBWManager();
    if (!manager)
        return CBWError(@"wifi_api_unavailable");
    CBWWiFiDeviceRef device = CBWDevice();
    if (!device)
        return CBWError(@"wifi_device_unavailable");

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    BOOL enabled = NO;
    BOOL havePower = NO;
    if (gCBWDeviceGetPower) {
        enabled = gCBWDeviceGetPower(device) != 0;
        havePower = YES;
    }
    if (havePower)
        result[@"enabled"] = @(enabled);
    NSDictionary *current = CBWCurrentNetwork();
    if (current) {
        result[@"current"] = current;
        if (current[@"ssid"])
            result[@"ssid"] = current[@"ssid"];
        if (current[@"bssid"])
            result[@"bssid"] = current[@"bssid"];
    } else if (havePower && !enabled) {
        result[@"ssid"] = @"";
    }
    result[@"interfaceName"] = CBWInterfaceName(device);

    if (gCBWDeviceCopyProperty) {
        NSDictionary *capabilities =
            CBWPropertyValue(device, CFSTR("InterfaceCapabilities"));
        if ([capabilities isKindOfClass:NSNumber.class])
            result[@"capabilities"] = capabilities;
        if (capabilities)
            CFRelease((CFTypeRef)capabilities);
        NSDictionary *country =
            CBWPropertyValue(device, CFSTR("CountryCode"));
        if ([country isKindOfClass:NSString.class] &&
            [(NSString *)country length])
            result[@"countryCode"] = country;
        if (country)
            CFRelease((CFTypeRef)country);
    }
    return result;
}

static NSArray *CBWCachedNetworks(void)
{
    pthread_mutex_lock(&gCBWCacheLock);
    NSArray *networks = gCBWCacheNetworks ? [gCBWCacheNetworks retain] : nil;
    pthread_mutex_unlock(&gCBWCacheLock);
    return [networks autorelease];
}

static void CBWStoreCachedNetworks(NSArray *networks)
{
    pthread_mutex_lock(&gCBWCacheLock);
    [gCBWCacheNetworks release];
    gCBWCacheNetworks = [networks copy];
    gCBWCacheTimestamp = CBWNowMilliseconds();
    pthread_mutex_unlock(&gCBWCacheLock);
}

static NSArray *CBWKnownNetworks(void)
{
    if (!CBWLoadMobileWiFi())
        return nil;
    CBWWiFiManagerRef manager = CBWManager();
    if (!manager || !gCBWManagerCopyNetworks || !gCBWNetworkCopyRecord)
        return nil;
    CFArrayRef networks = gCBWManagerCopyNetworks(manager);
    if (!networks)
        return nil;
    NSMutableArray *result = [NSMutableArray array];
    CFIndex count = CFArrayGetCount(networks);
    for (CFIndex i = 0; i < count; i++) {
        CBWWiFiNetworkRef network =
            (CBWWiFiNetworkRef)CFArrayGetValueAtIndex(networks, i);
        NSDictionary *mapped = CBWNetworkDictionary(network);
        if (!mapped)
            continue;
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        if (mapped[@"ssid"])
            entry[@"ssid"] = mapped[@"ssid"];
        entry[@"security"] = mapped[@"security"] ?: @"unknown";
        [result addObject:entry];
        if (result.count >= 16)
            break;
    }
    CFRelease(networks);
    return result;
}

// --- bounded asynchronous MobileWiFi scan -----------------------------------

typedef struct {
    CFArrayRef networks;
    int error;
    BOOL done;
} CBWScanContext;

static void CBWScanCallback(CBWWiFiDeviceRef device, CFArrayRef results,
                            CFErrorRef error, void *context)
{
    (void)device;
    CBWScanContext *scan = (CBWScanContext *)context;
    if (!scan)
        return;
    if (results)
        scan->networks = CFArrayCreateCopy(kCFAllocatorDefault, results);
    if (error)
        scan->error = 1;
    scan->done = YES;
}

static NSArray *CBWPerformScan(NSString **errorCode)
{
    if (errorCode)
        *errorCode = nil;
    if (!CBWLoadMobileWiFi()) {
        if (errorCode) *errorCode = @"wifi_api_unavailable";
        return nil;
    }
    CBWWiFiManagerRef manager = CBWManager();
    CBWWiFiDeviceRef device = CBWDevice();
    if (!manager || !device) {
        if (errorCode) *errorCode = @"wifi_device_unavailable";
        return nil;
    }
    if (!gCBWScanAsync) {
        if (errorCode) *errorCode = @"wifi_scan_api_unavailable";
        return nil;
    }

    CBWScanContext context;
    memset(&context, 0, sizeof context);
    CFRunLoopRef runLoop = CFRunLoopGetCurrent();
    BOOL scheduled = NO;
    if (gCBWManagerSchedule) {
        gCBWManagerSchedule(manager, runLoop, kCFRunLoopDefaultMode);
        scheduled = YES;
    }

    NSDictionary *parameters = @{};
    gCBWScanAsync(device, (CFDictionaryRef)parameters, CBWScanCallback, &context);

    uint64_t deadline = CBWNowMilliseconds() + 5000;
    while (!context.done && CBWNowMilliseconds() < deadline) {
        SInt32 status = CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
        if (status == kCFRunLoopRunFinished || status == kCFRunLoopRunStopped)
            break;
    }
    if (scheduled && gCBWManagerUnschedule)
        gCBWManagerUnschedule(manager, runLoop, kCFRunLoopDefaultMode);

    if (!context.done) {
        if (context.networks)
            CFRelease(context.networks);
        if (errorCode) *errorCode = @"wifi_scan_timeout";
        return nil;
    }
    if (!context.networks) {
        if (errorCode) *errorCode = @"wifi_scan_api_unavailable";
        return nil;
    }

    NSMutableArray *networks = [NSMutableArray array];
    CFIndex count = CFArrayGetCount(context.networks);
    for (CFIndex i = 0; i < count; i++) {
        CBWWiFiNetworkRef network = (CBWWiFiNetworkRef)CFArrayGetValueAtIndex(
            context.networks, i);
        NSDictionary *mapped = CBWNetworkDictionary(network);
        if (!mapped || !((NSString *)mapped[@"ssid"]).length)
            continue;
        [networks addObject:mapped];
        if (networks.count >= 16)
            break;
    }
    CFRelease(context.networks);
    if (networks.count)
        CBWStoreCachedNetworks(networks);
    return networks;
}

// ---------------------------------------------------------------------------
// CoreWiFi.framework (private) - association / disassociation
// ---------------------------------------------------------------------------

static Class CBWClass(const char *name)
{
    if (!name)
        return Nil;
    return objc_getClass(name);
}

static id CBWMsg(id object, const char *selector)
{
    if (!object)
        return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object,
                                           sel_registerName(selector));
}

static id CBWMsg1(id object, const char *selector, id argument)
{
    if (!object)
        return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(object,
                                               sel_registerName(selector),
                                               argument);
}

static id CBWNewObject(Class cls)
{
    if (!cls)
        return nil;
    id object = ((id (*)(id, SEL))objc_msgSend)((id)cls,
                                                sel_registerName("alloc"));
    if (!object)
        return nil;
    SEL initializer = sel_registerName("init");
    if ([object respondsToSelector:initializer])
        object = ((id (*)(id, SEL))objc_msgSend)(object, initializer);
    return object;
}

static id CBWSharedWiFiClient(void)
{
    Class clientClass = CBWClass("CWWiFiClient");
    if (!clientClass)
        return nil;
    SEL shared = sel_registerName("sharedWiFiClient");
    if ([clientClass respondsToSelector:shared])
        return ((id (*)(id, SEL))objc_msgSend)((id)clientClass, shared);
    return CBWNewObject(clientClass);
}

static id CBWClientInterface(id client)
{
    if (!client)
        return nil;
    SEL interface = sel_registerName("interface");
    if ([client respondsToSelector:interface])
        return ((id (*)(id, SEL))objc_msgSend)(client, interface);
    SEL interfaceWithName = sel_registerName("interfaceWithName:");
    if ([client respondsToSelector:interfaceWithName])
        return ((id (*)(id, SEL, id))objc_msgSend)(client, interfaceWithName,
                                                   @"en0");
    return nil;
}

// Scan-record dictionary used to fabricate the CWNetwork/CWFScanResult object
// a join API wants.  Keys mirror the ones CoreWLAN/CoreWiFi decode on macOS.
static NSDictionary *CBWScanRecordForNetwork(NSDictionary *network)
{
    NSMutableDictionary *record = [NSMutableDictionary dictionary];
    NSString *ssid = CBWString(network[@"ssid"]);
    if (ssid.length) {
        record[@"SSID"] = [ssid dataUsingEncoding:NSUTF8StringEncoding];
        record[@"SSID_STR"] = ssid;
    }
    if (network[@"bssid"])
        record[@"BSSID"] = network[@"bssid"];
    if (network[@"rssi"])
        record[@"RSSI"] = network[@"rssi"];
    if (network[@"noise"])
        record[@"NOISE"] = network[@"noise"];
    if (network[@"channel"])
        record[@"CHANNEL"] = network[@"channel"];
    if (network[@"channelFlags"])
        record[@"CHANNEL_FLAGS"] = network[@"channelFlags"];
    NSString *security = network[@"security"];
    if (security.length)
        record[@"SECURITY"] = security;
    return record;
}

static id CBWBuildCWNetwork(NSDictionary *network)
{
    Class networkClass = CBWClass("CWNetwork");
    if (!networkClass)
        return nil;
    SEL initializer = sel_registerName("initWithScanRecord:");
    if (![networkClass instancesRespondToSelector:initializer])
        return nil;
    NSDictionary *record = CBWScanRecordForNetwork(network);
    id object = ((id (*)(id, SEL))objc_msgSend)((id)networkClass,
                                                sel_registerName("alloc"));
    if (!object)
        return nil;
    @try {
        object = ((id (*)(id, SEL, id))objc_msgSend)(object, initializer, record);
    } @catch (NSException *exception) {
        printf("[CBWiFiExt] CWNetwork initWithScanRecord threw: %s\n",
               exception.reason.UTF8String ?: "?");
        return nil;
    }
    return object;
}

static id CBWBuildCWFScanResult(NSDictionary *network)
{
    Class resultClass = CBWClass("CWFScanResult");
    if (!resultClass)
        return nil;
    SEL initializer = sel_registerName("initWithScanRecord:includeProperties:");
    if (![resultClass instancesRespondToSelector:initializer])
        return nil;
    NSDictionary *record = CBWScanRecordForNetwork(network);
    NSSet *properties = [NSSet set]; // all required properties
    id object = ((id (*)(id, SEL))objc_msgSend)((id)resultClass,
                                                sel_registerName("alloc"));
    if (!object)
        return nil;
    @try {
        object = ((id (*)(id, SEL, id, id))objc_msgSend)(
            object, initializer, record, properties);
    } @catch (NSException *exception) {
        printf("[CBWiFiExt] CWFScanResult initWithScanRecord threw: %s\n",
               exception.reason.UTF8String ?: "?");
        return nil;
    }
    return object;
}

// Tries the known private CoreWiFi join chains.  Returns YES when a join API
// was actually invoked, NO when none was available (or it immediately failed).
static BOOL CBWJoinViaCoreWiFi(NSDictionary *network, NSString *password,
                               NSString **errorCode)
{
    if (errorCode)
        *errorCode = nil;
    id client = CBWSharedWiFiClient();
    id interface = CBWClientInterface(client);
    if (!client || !interface) {
        if (errorCode) *errorCode = @"wifi_associate_unavailable";
        return NO;
    }

    // (1) macOS 15 style: CWFAssocParameters + CWFScanResult ->
    //     -[interface associateWithParameters:error:].
    Class paramsClass = CBWClass("CWFAssocParameters");
    Class scanClass = CBWClass("CWFScanResult");
    SEL associateParams = sel_registerName("associateWithParameters:error:");
    if (paramsClass && scanClass && [interface respondsToSelector:associateParams]) {
        id scanResult = CBWBuildCWFScanResult(network);
        id parameters = CBWNewObject(paramsClass);
        if (parameters) {
            if (scanResult)
                CBWMsg1(parameters, "setScanResult:", scanResult);
            if (password)
                CBWMsg1(parameters, "setPassword:", password);
            if ([parameters respondsToSelector:
                    sel_registerName("setRememberUponSuccessfulAssociation:")]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(
                    parameters,
                    sel_registerName("setRememberUponSuccessfulAssociation:"),
                    YES);
            }
            NSError *error = nil;
            BOOL ok = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(
                interface, associateParams, parameters, &error);
            printf("[CBWiFiExt] associateWithParameters (%s) ok=%d err=%s\n",
                   scanResult ? "CWFScanResult" : "no-scan-result", ok,
                   error.localizedDescription.UTF8String ?: "nil");
            if (scanResult)
                [scanResult release];
            [parameters release];
            if (ok)
                return YES;
            if (errorCode) *errorCode = @"wifi_associate_failed";
            return NO;
        }
    }

    // (2) Older CoreWiFi / CoreWLAN style:
    //     -[interface associateToNetwork:password:error:].
    Class cwNetworkClass = CBWClass("CWNetwork");
    SEL associateNetwork = sel_registerName("associateToNetwork:password:error:");
    if (cwNetworkClass && [interface respondsToSelector:associateNetwork]) {
        id cwNetwork = CBWBuildCWNetwork(network);
        if (cwNetwork) {
            NSError *error = nil;
            BOOL ok = ((BOOL (*)(id, SEL, id, id, NSError **))objc_msgSend)(
                interface, associateNetwork, cwNetwork, password ?: @"", &error);
            printf("[CBWiFiExt] associateToNetwork ok=%d err=%s\n", ok,
                   error.localizedDescription.UTF8String ?: "nil");
            [cwNetwork release];
            if (ok)
                return YES;
            if (errorCode) *errorCode = @"wifi_associate_failed";
            return NO;
        }
    }

    // (3) Fork-documented setter chain: an association-parameters object with
    //     setInterfaceName:/setScanResult:/setKnownNetworkProfile:/setPassword:/
    //     setRememberUponSuccessfulAssociation: plus a client join method.
    //     Find such a class dynamically instead of hard-coding a name.
    static Class sParamsClass;
    static SEL sJoinSelector;
    if (!sParamsClass) {
        int total = objc_getClassList(NULL, 0);
        if (total > 0) {
            Class *list = (Class *)malloc(sizeof(Class) * (size_t)total);
            if (list) {
                total = objc_getClassList(list, total);
                SEL setInterface = sel_registerName("setInterfaceName:");
                SEL setScanResult = sel_registerName("setScanResult:");
                SEL setKnown = sel_registerName("setKnownNetworkProfile:");
                SEL setPassword = sel_registerName("setPassword:");
                SEL setRemember = sel_registerName(
                    "setRememberUponSuccessfulAssociation:");
                for (int i = 0; i < total; i++) {
                    Class candidate = list[i];
                    if (!class_respondsToSelector(candidate, setInterface) ||
                        !class_respondsToSelector(candidate, setScanResult) ||
                        !class_respondsToSelector(candidate, setPassword) ||
                        !class_respondsToSelector(candidate, setRemember))
                        continue;
                    (void)setKnown;
                    sParamsClass = candidate;
                    break;
                }
                free(list);
            }
        }
        if (sParamsClass) {
            static const char *joinSelectors[] = {
                "associateWithParameters:error:",
                "associateWithParameters:reply:",
                "joinNetwork:error:",
                "joinNetwork:reply:",
                NULL
            };
            for (int i = 0; joinSelectors[i]; i++) {
                SEL selector = sel_registerName(joinSelectors[i]);
                if ([interface respondsToSelector:selector] ||
                    [client respondsToSelector:selector]) {
                    sJoinSelector = selector;
                    break;
                }
            }
        }
    }
    if (sParamsClass && sJoinSelector) {
        id parameters = CBWNewObject(sParamsClass);
        if (parameters) {
            if ([parameters respondsToSelector:sel_registerName("setInterfaceName:")])
                CBWMsg1(parameters, "setInterfaceName:", @"en0");
            id scanResult = CBWBuildCWFScanResult(network);
            if (scanResult)
                CBWMsg1(parameters, "setScanResult:", scanResult);
            if (password)
                CBWMsg1(parameters, "setPassword:", password);
            if ([parameters respondsToSelector:
                    sel_registerName("setRememberUponSuccessfulAssociation:")]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(
                    parameters,
                    sel_registerName("setRememberUponSuccessfulAssociation:"),
                    YES);
            }
            id target = [interface respondsToSelector:sJoinSelector]
                ? interface : client;
            NSError *error = nil;
            BOOL ok = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(
                target, sJoinSelector, parameters, &error);
            printf("[CBWiFiExt] find-join %s ok=%d err=%s\n",
                   sel_getName(sJoinSelector), ok,
                   error.localizedDescription.UTF8String ?: "nil");
            if (scanResult)
                [scanResult release];
            [parameters release];
            if (ok)
                return YES;
            if (errorCode) *errorCode = @"wifi_associate_failed";
            return NO;
        }
    }

    if (errorCode) *errorCode = @"wifi_associate_unavailable";
    return NO;
}

static BOOL CBWDisassociate(NSString **errorCode)
{
    if (errorCode)
        *errorCode = nil;
    id client = CBWSharedWiFiClient();
    id interface = CBWClientInterface(client);
    if (interface) {
        SEL withReason = sel_registerName("disassociateWithReason:");
        if ([interface respondsToSelector:withReason]) {
            ((void (*)(id, SEL, long long))objc_msgSend)(interface, withReason, 0);
            return YES;
        }
        SEL plain = sel_registerName("disassociate");
        if ([interface respondsToSelector:plain]) {
            ((void (*)(id, SEL))objc_msgSend)(interface, plain);
            return YES;
        }
    }
    if (client) {
        SEL plain = sel_registerName("disassociate");
        if ([client respondsToSelector:plain]) {
            ((void (*)(id, SEL))objc_msgSend)(client, plain);
            return YES;
        }
    }
    if (errorCode) *errorCode = @"wifi_disassociate_unavailable";
    return NO;
}

// ---------------------------------------------------------------------------
// Operation handlers
// ---------------------------------------------------------------------------

static NSDictionary *CBWWiFiSnapshot(void)
{
    NSDictionary *status = CBWStatus();
    if (status[@"error"])
        return status;
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithDictionary:status];
    NSArray *networks = CBWCachedNetworks();
    result[@"networks"] = networks ?: @[];
    NSArray *known = CBWKnownNetworks();
    if (known)
        result[@"known"] = known;
    return result;
}

static NSDictionary *CBWWiFiScan(void)
{
    NSString *errorCode = nil;
    NSArray *networks = CBWPerformScan(&errorCode);
    if (!networks) {
        if (errorCode)
            return CBWError(errorCode);
        // A scan that found nothing is still a successful scan.
        networks = @[];
    }
    NSDictionary *status = CBWStatus();
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if (status[@"error"])
        [result addEntriesFromDictionary:status];
    else
        [result addEntriesFromDictionary:status];
    result[@"networks"] = networks;
    result[@"scanCompleted"] = @YES;
    return result;
}

// Polls the Wi-Fi power state until it matches `wanted` (or the budget runs
// out).  The device getter is the authoritative radio state: on iPadOS 15.7
// WiFiManagerClientSetPower only flips a manager-level flag while
// WiFiDeviceClientGetPower keeps reporting the actual radio, so the manager
// getter must not be trusted here.
static BOOL CBWObservePower(BOOL wanted, int budgetMs)
{
    int waited = 0;
    for (;;) {
        void *device = CBWDevice();
        BOOL have = NO;
        BOOL on = NO;
        if (device && gCBWDeviceGetPower) {
            on = gCBWDeviceGetPower(device) != 0;
            have = YES;
        }
        if (have && on == wanted)
            return YES;
        if (waited >= budgetMs)
            return NO;
        usleep(80 * 1000);
        waited += 80;
    }
}

static BOOL CBWPowerNow(void)
{
    void *device = CBWDevice();
    if (device && gCBWDeviceGetPower)
        return gCBWDeviceGetPower(device) != 0;
    return NO;
}

// Waits `budgetMs` for the radio to reach `wanted`.  Returns the final state.
static BOOL CBWWaitPower(BOOL wanted, int budgetMs)
{
    int waited = 0;
    for (;;) {
        if (CBWPowerNow() == wanted)
            return YES;
        if (waited >= budgetMs)
            return NO;
        usleep(60 * 1000);
        waited += 60;
    }
}

// Executes one power candidate, then verifies that the change sticks (the
// radio can flicker back).  Returns YES only if the state held for
// `verifyMs`.
static BOOL CBWTryPowerSet(NSString *label, int observeMs, int verifyMs,
                           NSMutableArray *attempts, void (^apply)(void),
                           BOOL wanted)
{
    apply();
    BOOL changed = CBWWaitPower(wanted, observeMs);
    BOOL held = NO;
    if (changed) {
        usleep((useconds_t)verifyMs * 1000);
        held = (CBWPowerNow() == wanted);
    }
    [attempts addObject:@{ @"api": label,
                           @"observed": @(changed),
                           @"held": @(held) }];
    return held;
}

static NSDictionary *CBWWiFiSetPower(NSDictionary *request)
{
    NSNumber *enabled = CBWNumber(request[@"enabled"]);
    if (!enabled)
        enabled = CBWNumber(request[@"powered"]);
    if (!enabled)
        return CBWError(@"invalid_power_request");
    if (!CBWLoadMobileWiFi())
        return CBWError(@"wifi_api_unavailable");
    void *manager = CBWManager();
    if (!manager)
        return CBWError(@"wifi_api_unavailable");

    BOOL wanted = enabled.boolValue;
    CFTypeRef value = wanted ? kCFBooleanTrue : kCFBooleanFalse;
    NSMutableArray *attempts = [NSMutableArray array];
    BOOL held = NO;

    if (gCBWManagerSchedule)
        gCBWManagerSchedule(manager, CFRunLoopGetMain(),
                            kCFRunLoopDefaultMode);

    // Try each known iPadOS power entry point in isolation.  The device
    // getter is the authority: WiFiManagerClientSetPower only flips a
    // manager-level flag on 15.7 and must not be trusted.
    if (!held && gCBWManagerSetProperty) {
        held = CBWTryPowerSet(@"manager.setProperty:AllowEnable", 300, 600,
                              attempts, ^{
            gCBWManagerSetProperty(manager, CFSTR("AllowEnable"), value);
        }, wanted);
    }
    if (!held && gCBWManagerSetProperty) {
        held = CBWTryPowerSet(@"manager.setProperty:powerOn", 300, 600,
                              attempts, ^{
            gCBWManagerSetProperty(manager, CFSTR("powerOn"), value);
        }, wanted);
    }
    if (!held && gCBWDeviceSetProperty) {
        held = CBWTryPowerSet(@"device.setProperty:powerOn", 300, 600,
                              attempts, ^{
            void *device = CBWDevice();
            if (device)
                gCBWDeviceSetProperty(device, CFSTR("powerOn"), value);
        }, wanted);
    }
    if (!held && gCBWDeviceSetPower) {
        held = CBWTryPowerSet(@"WiFiDeviceClientSetPower", 300, 600,
                              attempts, ^{
            void *device = CBWDevice();
            if (device)
                gCBWDeviceSetPower(device, wanted);
        }, wanted);
    }
    if (!held && gCBWManagerSetPower) {
        held = CBWTryPowerSet(@"WiFiManagerClientSetPower", 300, 600,
                              attempts, ^{
            gCBWManagerSetPower(manager, wanted);
        }, wanted);
    }
    if (!held && gCBWManagerSetProperty) {
        held = CBWTryPowerSet(@"manager.setProperty:Power", 300, 600,
                              attempts, ^{
            gCBWManagerSetProperty(manager, CFSTR("Power"), value);
        }, wanted);
    }

    NSDictionary *status = CBWStatus();
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if ([status isKindOfClass:[NSDictionary class]])
        [result addEntriesFromDictionary:status];
    result[@"requested"] = @(wanted);
    result[@"observed"] = @(held);
    result[@"attempts"] = attempts;
    if (!held) {
        result[@"error"] = @"power_not_observed";
        return result;
    }
    return result;
}

static NSDictionary *CBWWiFiAssociate(NSDictionary *request)
{
    NSString *ssid = CBWString(request[@"ssid"]);
    NSString *bssid = CBWString(request[@"bssid"]);
    if (!ssid.length)
        return CBWError(@"bad_request");
    NSString *password = CBWString(request[@"password"]);
    if (!password)
        password = @"";

    // Hard rule (mirrors the fork's WirelessService): the target must come
    // from a fresh scan, never from stale records supplied by the guest.
    NSString *scanError = nil;
    NSArray *fresh = CBWPerformScan(&scanError);
    if (!fresh) {
        if (scanError && ![scanError isEqualToString:@"wifi_scan_timeout"])
            return CBWError(scanError);
        return CBWError(@"target_not_in_fresh_scan");
    }
    NSDictionary *target = nil;
    for (NSDictionary *network in fresh) {
        if (![network isKindOfClass:NSDictionary.class])
            continue;
        NSString *networkSSID = CBWString(network[@"ssid"]);
        if (!networkSSID.length || ![networkSSID isEqualToString:ssid])
            continue;
        if (bssid.length && network[@"bssid"] &&
            ![bssid isEqualToString:CBWString(network[@"bssid"])])
            continue;
        target = network;
        break;
    }
    if (!target)
        return CBWError(@"target_not_in_fresh_scan");

    NSString *joinError = nil;
    BOOL invoked = CBWJoinViaCoreWiFi(target, password, &joinError);
    if (!invoked) {
        if (joinError)
            return CBWError(joinError);
        return CBWError(@"wifi_associate_unavailable");
    }

    // Poll for the association to become observable (the host controller is
    // asynchronous, like the fork's wifi.setPower read-back).
    BOOL associated = NO;
    for (int attempt = 0; attempt < 20 && !associated; attempt++) {
        usleep(250 * 1000);
        NSDictionary *current = CBWCurrentNetwork();
        NSString *currentSSID = CBWString(current[@"ssid"]);
        if (currentSSID.length && [currentSSID isEqualToString:ssid])
            associated = YES;
    }
    NSDictionary *status = CBWStatus();
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if (status[@"error"])
        [result addEntriesFromDictionary:status];
    else
        [result addEntriesFromDictionary:status];
    result[@"target"] = ssid;
    result[@"associated"] = @(associated);
    // A false associated flag is not an error: the join request was accepted
    // but the controller has not reported the link yet (common on iPadOS).
    return result;
}

static NSDictionary *CBWWiFiDisassociate(void)
{
    NSString *errorCode = nil;
    if (!CBWDisassociate(&errorCode)) {
        if (errorCode)
            return CBWError(errorCode);
        return CBWError(@"wifi_disassociate_unavailable");
    }
    NSDictionary *status = CBWStatus();
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if (status[@"error"])
        [result addEntriesFromDictionary:status];
    else
        [result addEntriesFromDictionary:status];
    result[@"associated"] = @NO;
    return result;
}

static NSDictionary *CBWWiFiKnown(void)
{
    if (!CBWLoadMobileWiFi())
        return CBWError(@"wifi_api_unavailable");
    NSArray *known = CBWKnownNetworks();
    if (!known)
        return CBWError(@"wifi_known_unavailable");
    return @{ @"networks": known };
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

NSDictionary *CBWiFiExtPerform(NSString *operation, NSDictionary *request)
{
    if (![operation isKindOfClass:NSString.class] || !operation.length)
        return nil;
    if (![operation hasPrefix:@"wifi."])
        return nil;
    if (![request isKindOfClass:NSDictionary.class])
        request = @{};

    if ([operation isEqualToString:@"wifi.snapshot"] ||
        [operation isEqualToString:@"wifi.status"])
        return CBWWiFiSnapshot();
    if ([operation isEqualToString:@"wifi.scan"])
        return CBWWiFiScan();
    if ([operation isEqualToString:@"wifi.setPower"] ||
        [operation isEqualToString:@"wifi.set"])
        return CBWWiFiSetPower(request);
    if ([operation isEqualToString:@"wifi.associate"])
        return CBWWiFiAssociate(request);
    if ([operation isEqualToString:@"wifi.disassociate"])
        return CBWWiFiDisassociate();
    if ([operation isEqualToString:@"wifi.known"])
        return CBWWiFiKnown();
    // wifi.get is the historical read alias used by the existing CLI path.
    if ([operation isEqualToString:@"wifi.get"])
        return CBWWiFiSnapshot();
    return nil;
}
