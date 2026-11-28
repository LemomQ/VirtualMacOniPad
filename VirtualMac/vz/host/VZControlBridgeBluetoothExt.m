#import "VZControlBridgeExtensions.h"

#import <objc/message.h>
#import <objc/runtime.h>

#include <dlfcn.h>
#include <pthread.h>
#include <strings.h>
#include <unistd.h>

// Bluetooth host capability extension (iPadOS guest-control bridge).
//
// The iPadOS host app runs as a normal (non-root) process, so the private
// BluetoothManager framework is loaded at runtime and driven entirely through
// the Objective-C runtime: no private headers, no link-time dependency.
//
// Operations (the guest nativecc Bluetooth module sends these):
//   {"op":"bluetooth.snapshot"}                 -> {enabled, devices:[...]}
//   {"op":"bluetooth.get"}                      -> {enabled, powered}
//   {"op":"bluetooth.setPower","enabled":bool}  -> {enabled, requested}
//   {"op":"bluetooth.set","enabled":bool}       -> alias of setPower
//   {"op":"bluetooth.scan","enabled":bool}      -> {enabled, requested}
//   {"op":"bluetooth.connect","address":"..."}  -> {connected, address}
//   {"op":"bluetooth.disconnect","address":"..."}-> {connected:false, address}
//
// Device list strategy: prefer the private
// `-[BluetoothManager getDevicesWithFlags:]`, then `connectedDevices` /
// `pairedDevices` / `devices`; each element is a `BluetoothDevice` whose
// name/address/connected/paired/rssi are read with respondsToSelector guards.
// If the device APIs are absent the snapshot still reports power state and
// sets `devicesUnsupported:true` (the fork's CBCentralManager BLE scan path is
// not implemented here - it needs a runloop + delegate and a fresh scan
// permission, see README/report).
//
// Power changes are set with `-[BluetoothManager setPowered:]` and then
// confirmed by polling `-powered` (the fork's read-back semantics); failure
// returns the fork-compatible `power_not_observed`.  Everything is
// best-effort, every private call is inside @try/@catch, and missing APIs
// return a JSON `{"error":"bluetooth_*_unavailable"}` dictionary instead of
// raising or blocking.

static pthread_mutex_t gBTInitLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL gBTInitTried = NO;
static void *gBTFramework = NULL;
static Class gBTManagerClass = Nil;
static id gBTManager = nil;

typedef id (*VZBTIdMsg0)(id, SEL);
typedef void (*VZBTBoolMsg1)(id, SEL, BOOL);

static NSDictionary *VZBTError(NSString *code)
{
    return @{ @"error" : code };
}

static id VZBTMsg0(id object, const char *selector)
{
    if (object == nil)
        return nil;
    SEL sel = sel_registerName(selector);
    if (![object respondsToSelector:sel])
        return nil;
    return ((VZBTIdMsg0)objc_msgSend)(object, sel);
}

static BOOL VZBTBoolValue(id object, const char *selector)
{
    if (object == nil)
        return NO;
    SEL sel = sel_registerName(selector);
    if (![object respondsToSelector:sel])
        return NO;
    return ((BOOL(*)(id, SEL))objc_msgSend)(object, sel);
}

static NSString *VZBTStringValue(id object, const char *selector)
{
    id value = VZBTMsg0(object, selector);
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0)
        return (NSString *)value;
    return nil;
}

static NSNumber *VZBTNumberValue(id object, const char *selector)
{
    id value = VZBTMsg0(object, selector);
    if ([value isKindOfClass:[NSNumber class]])
        return (NSNumber *)value;
    if ([value isKindOfClass:[NSString class]]) {
        NSInteger parsed = [(NSString *)value integerValue];
        return @(parsed);
    }
    return nil;
}

static NSString *VZBTFormatAddress(NSData *data)
{
    if (![data isKindOfClass:[NSData class]] || data.length < 6)
        return nil;
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    return [NSString stringWithFormat:@"%02X:%02X:%02X:%02X:%02X:%02X",
                                      bytes[0], bytes[1], bytes[2], bytes[3],
                                      bytes[4], bytes[5]];
}

static NSString *VZBTDeviceAddress(id device)
{
    static const char *keys[] = { "address", "addressString",
                                 "btAddressString", "deviceAddress", "BD_ADDR" };
    for (size_t index = 0; index < sizeof(keys) / sizeof(keys[0]); index++) {
        NSString *value = VZBTStringValue(device, keys[index]);
        if (value != nil)
            return [value uppercaseString];
    }
    NSString *formatted =
        VZBTFormatAddress(VZBTMsg0(device, "btAddressData"));
    if (formatted != nil)
        return formatted;
    formatted = VZBTFormatAddress(VZBTMsg0(device, "addressData"));
    return formatted;
}

static NSString *VZBTDeviceName(id device)
{
    static const char *keys[] = { "name", "displayName", "productName",
                                  "deviceName" };
    for (size_t index = 0; index < sizeof(keys) / sizeof(keys[0]); index++) {
        NSString *value = VZBTStringValue(device, keys[index]);
        if (value != nil)
            return value;
    }
    return nil;
}

static BOOL VZBTDeviceBool(id device, const char *plain, const char *isPrefixed)
{
    SEL plainSel = sel_registerName(plain);
    if ([device respondsToSelector:plainSel])
        return VZBTBoolValue(device, plain);
    SEL isSel = sel_registerName(isPrefixed);
    if ([device respondsToSelector:isSel])
        return VZBTBoolValue(device, isPrefixed);
    return NO;
}

static NSDictionary *VZBTDeviceInfo(id device)
{
    if (device == nil)
        return nil;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    NSString *name = VZBTDeviceName(device);
    if (name != nil)
        info[@"name"] = name;
    NSString *address = VZBTDeviceAddress(device);
    if (address != nil)
        info[@"address"] = address;
    info[@"connected"] = @(VZBTDeviceBool(device, "connected", "isConnected"));
    info[@"paired"] = @(VZBTDeviceBool(device, "paired", "isPaired"));
    NSNumber *rssi = VZBTNumberValue(device, "rssi");
    if (rssi == nil)
        rssi = VZBTNumberValue(device, "RSSI");
    if (rssi == nil)
        rssi = VZBTNumberValue(device, "rawRSSI");
    if (rssi != nil)
        info[@"rssi"] = rssi;
    if (name == nil && address == nil)
        return nil;
    return info;
}

static void *VZBTLoadFramework(void)
{
    if (gBTFramework != NULL)
        return gBTFramework;
    gBTFramework = dlopen(
        "/System/Library/PrivateFrameworks/BluetoothManager.framework/"
        "BluetoothManager",
        RTLD_LAZY | RTLD_LOCAL);
    if (gBTFramework == NULL) {
        gBTFramework = dlopen(
            "/System/Library/Frameworks/CoreBluetooth.framework/CoreBluetooth",
            RTLD_LAZY | RTLD_LOCAL);
    }
    return gBTFramework;
}

static dispatch_queue_t gBTSharedInstanceQueue;

// BluetoothManager refuses to hand out its shared instance from a thread other
// than the main thread unless a queue has been registered first:
//
//   NSInternalInconsistencyException: Invoke +[setSharedInstanceQueue:] to use
//   BluetoothManager on a thread different than the main
//
// (that exception was the reason every Bluetooth operation failed or wedged
// the framework on iPadOS 15.7).  Register a dedicated queue for the
// framework's callbacks before the first sharedInstance message; it is never
// blocked by our own bounded work item, so reply callbacks can always run.
static void VZBTPrepareSharedInstanceQueue(Class managerClass)
{
    if (managerClass == Nil)
        return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gBTSharedInstanceQueue = dispatch_queue_create(
            "com.mac.virtual.controlbridge.bluetooth.shared",
            DISPATCH_QUEUE_SERIAL);
        SEL queueSelector = sel_registerName("setSharedInstanceQueue:");
        if ([managerClass respondsToSelector:queueSelector]) {
            ((void(*)(id, SEL, id))objc_msgSend)(
                (id)managerClass, queueSelector, (id)gBTSharedInstanceQueue);
            printf("[ControlBridge] BluetoothManager shared instance queue "
                   "registered\n");
        } else {
            printf("[ControlBridge] BluetoothManager has no "
                   "setSharedInstanceQueue:; using main thread instead\n");
        }
    });
}

static id VZBTSharedManager(void)
{
    pthread_mutex_lock(&gBTInitLock);
    if (!gBTInitTried) {
        gBTInitTried = YES;
        (void)VZBTLoadFramework();
        gBTManagerClass = objc_getClass("BluetoothManager");
        VZBTPrepareSharedInstanceQueue(gBTManagerClass);
        if (gBTManagerClass != Nil &&
            [gBTManagerClass respondsToSelector:sel_registerName("sharedInstance")]) {
            id manager = ((VZBTIdMsg0)objc_msgSend)(
                (id)gBTManagerClass, sel_registerName("sharedInstance"));
            gBTManager = [manager retain];
        }
    }
    pthread_mutex_unlock(&gBTInitLock);
    return gBTManager;
}

static BOOL VZBTManagerPowered(id manager)
{
    if (manager == nil)
        return NO;
    if ([manager respondsToSelector:sel_registerName("powered")])
        return ((BOOL(*)(id, SEL))objc_msgSend)(manager,
                                               sel_registerName("powered"));
    if ([manager respondsToSelector:sel_registerName("isPowered")])
        return ((BOOL(*)(id, SEL))objc_msgSend)(manager,
                                               sel_registerName("isPowered"));
    if ([manager respondsToSelector:sel_registerName("powerState")])
        return ((int(*)(id, SEL))objc_msgSend)(manager,
                                               sel_registerName("powerState")) != 0;
    return NO;
}

static BOOL VZBTManagerSetPowered(id manager, BOOL wanted)
{
    if (manager == nil)
        return NO;
    if ([manager respondsToSelector:sel_registerName("setPowered:")]) {
        ((VZBTBoolMsg1)objc_msgSend)(manager, sel_registerName("setPowered:"),
                                     wanted);
        return YES;
    }
    if ([manager respondsToSelector:sel_registerName("setEnabled:")]) {
        ((VZBTBoolMsg1)objc_msgSend)(manager, sel_registerName("setEnabled:"),
                                     wanted);
        return YES;
    }
    return NO;
}

static NSArray *VZBTManagerDevices(id manager)
{
    if (manager == nil)
        return nil;
    if ([manager respondsToSelector:sel_registerName("getDevicesWithFlags:")]) {
        id result = ((id(*)(id, SEL, unsigned long long))objc_msgSend)(
            manager, sel_registerName("getDevicesWithFlags:"), 0ULL);
        if ([result isKindOfClass:[NSArray class]])
            return (NSArray *)result;
    }
    static const char *keys[] = { "connectedDevices", "pairedDevices",
                                  "devices", "allDevices", "deviceList" };
    for (size_t index = 0; index < sizeof(keys) / sizeof(keys[0]); index++) {
        id result = VZBTMsg0(manager, keys[index]);
        if ([result isKindOfClass:[NSArray class]])
            return (NSArray *)result;
    }
    return nil;
}

static NSString *VZBTNormalizeAddress(NSString *address)
{
    if (![address isKindOfClass:[NSString class]])
        return nil;
    NSMutableString *clean = [NSMutableString stringWithString:address];
    [clean replaceOccurrencesOfString:@":" withString:@""
                           options:0
                             range:NSMakeRange(0, clean.length)];
    [clean replaceOccurrencesOfString:@"-" withString:@""
                           options:0
                             range:NSMakeRange(0, clean.length)];
    return [clean uppercaseString];
}

static id VZBTFindDevice(id manager, NSString *address)
{
    NSString *wanted = VZBTNormalizeAddress(address);
    if (wanted.length == 0)
        return nil;
    NSArray *devices = VZBTManagerDevices(manager);
    for (id device in devices) {
        NSString *candidate = VZBTNormalizeAddress(VZBTDeviceAddress(device));
        if (candidate.length > 0 && [candidate isEqualToString:wanted])
            return device;
    }
    return nil;
}

static uint64_t gBTLastScanKick;

// Paired/known device lists come back empty until the radio has scanned at
// least once, so kick a bounded scan when the list is empty (at most once
// every 8 seconds; the guest polls the snapshot every 2 seconds).
static NSArray *VZBTCollectDevices(id manager)
{
    NSArray *devices = VZBTManagerDevices(manager);
    if (devices.count > 0)
        return devices;
    uint64_t now = (uint64_t)([NSDate timeIntervalSinceReferenceDate] * 1000.0);
    if (gBTLastScanKick != 0 && now - gBTLastScanKick < 8000)
        return devices;
    gBTLastScanKick = now;
    BOOL started = NO;
    if ([manager respondsToSelector:sel_registerName("setDeviceScanningEnabled:")]) {
        ((VZBTBoolMsg1)objc_msgSend)(manager,
                                     sel_registerName("setDeviceScanningEnabled:"),
                                     YES);
        started = YES;
    } else if ([manager respondsToSelector:
                    sel_registerName("setDeviceScanningInProgress:")]) {
        ((VZBTBoolMsg1)objc_msgSend)(
            manager, sel_registerName("setDeviceScanningInProgress:"), YES);
        started = YES;
    }
    if (!started)
        return devices;
    for (int attempt = 0; attempt < 12; attempt++) {
        usleep(100 * 1000);
        devices = VZBTManagerDevices(manager);
        if (devices.count > 0)
            break;
    }
    if ([manager respondsToSelector:sel_registerName("setDeviceScanningEnabled:")])
        ((VZBTBoolMsg1)objc_msgSend)(manager,
                                     sel_registerName("setDeviceScanningEnabled:"),
                                     NO);
    else if ([manager respondsToSelector:
                  sel_registerName("setDeviceScanningInProgress:")])
        ((VZBTBoolMsg1)objc_msgSend)(
            manager, sel_registerName("setDeviceScanningInProgress:"), NO);
    return devices;
}

static NSDictionary *VZBTStateReply(BOOL includeDevices)
{
    id manager = VZBTSharedManager();
    if (manager == nil)
        return VZBTError(@"bluetooth_unavailable");
    NSMutableDictionary *reply = [NSMutableDictionary dictionary];
    BOOL powered = VZBTManagerPowered(manager);
    reply[@"enabled"] = @(powered);
    reply[@"powered"] = @(powered);
    if (includeDevices) {
        NSArray *devices = VZBTCollectDevices(manager);
        if (devices == nil) {
            reply[@"devices"] = @[];
            reply[@"devicesUnsupported"] = @YES;
        } else {
            NSMutableArray *list = [NSMutableArray arrayWithCapacity:devices.count];
            for (id device in devices) {
                NSDictionary *info = VZBTDeviceInfo(device);
                if (info != nil)
                    [list addObject:info];
            }
            reply[@"devices"] = list;
        }
    }
    return reply;
}

static NSDictionary *VZBTSetPower(NSDictionary *request)
{
    id enabledValue = request[@"enabled"];
    if (![enabledValue isKindOfClass:[NSNumber class]])
        return VZBTError(@"bluetooth_bad_request");
    BOOL wanted = [enabledValue boolValue];

    id manager = VZBTSharedManager();
    if (manager == nil)
        return VZBTError(@"bluetooth_unavailable");
    if (!VZBTManagerSetPowered(manager, wanted))
        return VZBTError(@"bluetooth_power_unavailable");

    BOOL observed = NO;
    BOOL current = !wanted;
    for (int attempt = 0; attempt < 40; attempt++) {
        usleep(50 * 1000);
        current = VZBTManagerPowered(manager);
        if (current == wanted) {
            observed = YES;
            break;
        }
    }
    if (!observed)
        return @{ @"error" : @"power_not_observed",
                  @"enabled" : @(current),
                  @"requested" : @(wanted) };
    return @{ @"enabled" : @(current), @"requested" : @(wanted) };
}

static NSDictionary *VZBTScan(NSDictionary *request)
{
    BOOL wanted = YES;
    id enabledValue = request[@"enabled"];
    if ([enabledValue isKindOfClass:[NSNumber class]])
        wanted = [enabledValue boolValue];

    id manager = VZBTSharedManager();
    if (manager == nil)
        return VZBTError(@"bluetooth_unavailable");
    if ([manager respondsToSelector:sel_registerName("setDeviceScanningEnabled:")]) {
        ((VZBTBoolMsg1)objc_msgSend)(manager,
                                     sel_registerName("setDeviceScanningEnabled:"),
                                     wanted);
        BOOL current = VZBTBoolValue(manager, "deviceScanningEnabled");
        return @{ @"enabled" : @(current), @"requested" : @(wanted) };
    }
    if ([manager respondsToSelector:sel_registerName("setDeviceScanningInProgress:")]) {
        ((VZBTBoolMsg1)objc_msgSend)(
            manager, sel_registerName("setDeviceScanningInProgress:"), wanted);
        BOOL current = VZBTBoolValue(manager, "deviceScanningInProgress");
        return @{ @"enabled" : @(current), @"requested" : @(wanted) };
    }
    return @{ @"error" : @"bluetooth_scan_unavailable",
              @"requested" : @(wanted) };
}

static NSDictionary *VZBTConnect(NSDictionary *request)
{
    id addressValue = request[@"address"];
    if (![addressValue isKindOfClass:[NSString class]] ||
        [(NSString *)addressValue length] == 0)
        return VZBTError(@"bluetooth_bad_request");
    NSString *address = (NSString *)addressValue;

    id manager = VZBTSharedManager();
    if (manager == nil)
        return VZBTError(@"bluetooth_unavailable");
    id device = VZBTFindDevice(manager, address);
    if (device == nil)
        return @{ @"error" : @"bluetooth_device_not_found",
                  @"address" : address };

    BOOL initiated = NO;
    if ([device respondsToSelector:sel_registerName("connect")]) {
        ((void(*)(id, SEL))objc_msgSend)(device, sel_registerName("connect"));
        initiated = YES;
    } else if ([device respondsToSelector:sel_registerName("connectWithCompletion:")]) {
        void (^completion)(id) = ^(id error) {
            (void)error;
        };
        ((void(*)(id, SEL, id))objc_msgSend)(
            device, sel_registerName("connectWithCompletion:"), completion);
        initiated = YES;
    } else if ([device respondsToSelector:sel_registerName("tryToConnect")]) {
        ((void(*)(id, SEL))objc_msgSend)(device,
                                         sel_registerName("tryToConnect"));
        initiated = YES;
    }
    if (!initiated)
        return @{ @"error" : @"bluetooth_connect_unavailable",
                  @"address" : address };

    BOOL connected = NO;
    for (int attempt = 0; attempt < 30; attempt++) {
        usleep(100 * 1000);
        if (VZBTDeviceBool(device, "connected", "isConnected")) {
            connected = YES;
            break;
        }
    }
    return @{ @"connected" : @(connected),
              @"address" : VZBTDeviceAddress(device) ?: address,
              @"requested" : @YES };
}

static NSDictionary *VZBTDisconnect(NSDictionary *request)
{
    id addressValue = request[@"address"];
    if (![addressValue isKindOfClass:[NSString class]] ||
        [(NSString *)addressValue length] == 0)
        return VZBTError(@"bluetooth_bad_request");
    NSString *address = (NSString *)addressValue;

    id manager = VZBTSharedManager();
    if (manager == nil)
        return VZBTError(@"bluetooth_unavailable");
    id device = VZBTFindDevice(manager, address);
    if (device == nil)
        return @{ @"error" : @"bluetooth_device_not_found",
                  @"address" : address };

    BOOL initiated = NO;
    if ([device respondsToSelector:sel_registerName("disconnect")]) {
        ((void(*)(id, SEL))objc_msgSend)(device,
                                         sel_registerName("disconnect"));
        initiated = YES;
    } else if ([device respondsToSelector:sel_registerName("disconnectWithCompletion:")]) {
        void (^completion)(id) = ^(id error) {
            (void)error;
        };
        ((void(*)(id, SEL, id))objc_msgSend)(
            device, sel_registerName("disconnectWithCompletion:"), completion);
        initiated = YES;
    }
    if (!initiated)
        return @{ @"error" : @"bluetooth_disconnect_unavailable",
                  @"address" : address };

    BOOL connected = YES;
    for (int attempt = 0; attempt < 30; attempt++) {
        usleep(100 * 1000);
        if (!VZBTDeviceBool(device, "connected", "isConnected")) {
            connected = NO;
            break;
        }
    }
    return @{ @"connected" : @(connected),
              @"address" : VZBTDeviceAddress(device) ?: address,
              @"requested" : @NO };
}


// --- bounded, self-disabling Bluetooth capability ---------------------------
//
// On iPadOS 15.7 the private BluetoothManager framework can raise an
// exception (and then keep an internal lock or XPC connection wedged), so
// every later call blocks forever.  Because the host bridge answers requests
// on a worker with a 6 s watchdog, a wedged Bluetooth call used to burn the
// full watchdog budget on every 2 s poll from the guest Bluetooth module and
// stall all other capabilities that share the single in-flight request slot.
//
// All Bluetooth work therefore runs on a private serial queue behind a
// bounded wait.  The first exception or timeout permanently disables the
// capability for this process and stores the reason, so later requests return
// immediately (the guest module then falls back to the stock implementation).

static dispatch_queue_t gBTGuardQueue;
static pthread_mutex_t gBTGuardLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL gBTGuardDead = NO;
static NSString *gBTGuardDetail = nil;
static const int64_t kBTGuardBudgetMs = 1500;

static NSDictionary *VZBTGuardFailure(void)
{
    pthread_mutex_lock(&gBTGuardLock);
    NSString *detail = [gBTGuardDetail copy];
    pthread_mutex_unlock(&gBTGuardLock);
    NSDictionary *reply = @{ @"error" : @"bluetooth_unavailable",
                             @"detail" : detail ?: @"BluetoothManager failed earlier in this process" };
    [detail release];
    return reply;
}

static NSDictionary *VZBTGuarded(NSString *operation, NSDictionary *(^work)(void))
{
    pthread_mutex_lock(&gBTGuardLock);
    BOOL dead = gBTGuardDead;
    pthread_mutex_unlock(&gBTGuardLock);
    if (dead)
        return VZBTGuardFailure();

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gBTGuardQueue = dispatch_queue_create(
            "com.mac.virtual.controlbridge.bluetooth", DISPATCH_QUEUE_SERIAL);
    });

    __block NSDictionary *reply = nil;
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    dispatch_async(gBTGuardQueue, ^{
        @autoreleasepool {
            @try {
                reply = [work() retain];
            } @catch (NSException *exception) {
                NSString *detail = [NSString stringWithFormat:@"%@: %@",
                    exception.name ?: @"NSException",
                    exception.reason ?: @"(no reason)"];
                pthread_mutex_lock(&gBTGuardLock);
                gBTGuardDead = YES;
                [gBTGuardDetail release];
                gBTGuardDetail = [detail copy];
                pthread_mutex_unlock(&gBTGuardLock);
                reply = [@{ @"error" : @"bluetooth_internal_error",
                            @"detail" : detail } retain];
            }
            dispatch_semaphore_signal(semaphore);
        }
    });
    long waited = dispatch_semaphore_wait(
        semaphore, dispatch_time(DISPATCH_TIME_NOW,
                                 kBTGuardBudgetMs * NSEC_PER_MSEC));
    dispatch_release(semaphore);
    if (waited != 0) {
        NSString *detail = [NSString stringWithFormat:
            @"%@ did not return within %lld ms (BluetoothManager is wedged)",
            operation, (long long)kBTGuardBudgetMs];
        pthread_mutex_lock(&gBTGuardLock);
        gBTGuardDead = YES;
        [gBTGuardDetail release];
        gBTGuardDetail = [detail copy];
        pthread_mutex_unlock(&gBTGuardLock);
        NSLog(@"[ControlBridge] bluetooth disabled: %@", detail);
        return VZBTGuardFailure();
    }
    return [reply autorelease];
}

NSDictionary *CBBluetoothExtPerform(NSString *operation,
                                    NSDictionary *request)
{
    if (![operation isKindOfClass:[NSString class]] || operation.length == 0)
        return nil;
    if (![request isKindOfClass:[NSDictionary class]])
        request = @{};

    if ([operation isEqualToString:@"bluetooth.snapshot"])
        return VZBTGuarded(operation, ^{ return VZBTStateReply(YES); });
    if ([operation isEqualToString:@"bluetooth.get"])
        return VZBTGuarded(operation, ^{ return VZBTStateReply(NO); });
    if ([operation isEqualToString:@"bluetooth.setPower"] ||
        [operation isEqualToString:@"bluetooth.set"])
        return VZBTGuarded(operation, ^{ return VZBTSetPower(request); });
    if ([operation isEqualToString:@"bluetooth.scan"])
        return VZBTGuarded(operation, ^{ return VZBTScan(request); });
    if ([operation isEqualToString:@"bluetooth.connect"])
        return VZBTGuarded(operation, ^{ return VZBTConnect(request); });
    if ([operation isEqualToString:@"bluetooth.disconnect"])
        return VZBTGuarded(operation, ^{ return VZBTDisconnect(request); });
    if ([operation isEqualToString:@"bluetooth.probe"]) {
        // Diagnostics: isolate "create manager / read powered" from the
        // device-list APIs so a wedged private framework can be identified.
        return VZBTGuarded(operation, ^NSDictionary *{
            id manager = VZBTSharedManager();
            if (manager == nil)
                return VZBTError(@"bluetooth_unavailable");
            NSMutableDictionary *reply = [NSMutableDictionary dictionary];
            reply[@"managerClass"] = NSStringFromClass([manager class]) ?: @"?";
            reply[@"powered"] = @(VZBTManagerPowered(manager));
            return reply;
        });
    }
    return nil;
}
