/*
 * ncc_bluetooth.m - nativecc module: native Control Center Bluetooth proxy.
 *
 * Hooks the CoreBluetooth private stack used by the macOS 15 Control Center
 * (ControlCenter) and its app-embedded XPC service (ControlCenterHelper), and
 * forwards power / device-list / connect / disconnect requests to the iPad
 * host through the guest control bridge:
 *
 *   ControlCenter[Helper] --nativecc.dylib--> unix socket -> vmhostd
 *                                                        -> vsock :9960 -> iPad
 *   {"op":"bluetooth.snapshot"}          -> {enabled, devices:[{name,address,
 *                                           connected,paired,rssi}]}
 *   {"op":"bluetooth.setPower","enabled":bool}
 *   {"op":"bluetooth.scan","enabled":bool}
 *   {"op":"bluetooth.connect","address":"AA:BB:..."}
 *   {"op":"bluetooth.disconnect","address":"AA:BB:..."}
 *
 * Hooked surface (all resolved at runtime; nothing is linked against private
 * frameworks):
 *   CBController       -bluetoothState, -setPowerState:completion:,
 *                      -getControllerInfoWithCompletion:,
 *                      -getControllerSettingsWithCompletionHandler:,
 *                      -getDevicesWithFlags:completionHandler:,
 *                      -setBluetoothStateChangedHandler:,
 *                      +getAllowedToPowerOffBluetoothState,
 *                      +safeToPowerOffBluetooth, +bluetoothModificationAllowed
 *   CBDiscovery        -activateWithCompletion:, -discoveredDevices,
 *                      -setDeviceFoundHandler:, -setDeviceLostHandler:,
 *                      -setDiscoveryFlags:
 *   CBConnection       -disconnectWithCompletion: (and -activateWithCompletion:
 *                      as the best-effort UI connect path)
 *   ControlCenterHelper -confirmTurnOffBluetoothWithRequest:response:
 *                      (auto-approve the turn-off confirmation so the tile does
 *                       not stall; falls back to the original when in doubt)
 *
 * Synthetic devices are built with [[CBDevice alloc] init] + its private
 * setters (name/identifier/btAddressData/bleAddressData/bleRSSI/deviceInfo),
 * which was verified constructible on macOS 15.6.1.  CBDevice has no public
 * -address/-connected/-paired getters on that OS, so the dictionary returned
 * by -deviceInfo (btAddressData/connected/paired/name/rssi) is populated too.
 *
 * Safety / degradation:
 *   - installs only in ControlCenter, ControlCenterHelper, Bluetooth and
 *     System Settings (or anywhere with NATIVECC_FORCE=1 for test harnesses);
 *   - every operation runs on a private serial queue; the main thread never
 *     blocks; requests use NCCModuleRequest (3 s default, 2 s here);
 *   - when the daemon/host is unavailable every hook calls the original
 *     implementation (saved IMPs), so the stock UI keeps working;
 *   - all private selectors are checked with class_getInstanceMethod /
 *     respondsToSelector and every private call is inside @try/@catch.
 *
 * Build: compiled into nativecc.dylib by ../build.sh (arm64e, no ARC).
 */

#import "../ncc_module_api.h"

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#include <dlfcn.h>
#include <dispatch/dispatch.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define NCCBT_VERSION "1.0.0"
#define NCCBT_QUEUE_LABEL "com.mac.virtual.controlbridge.nativecc.bluetooth"
#define NCCBT_REQUEST_TIMEOUT 2.0
#define NCCBT_SNAPSHOT_MIN_INTERVAL 1.0
#define NCCBT_ERROR_DOMAIN "com.mac.virtual.controlbridge.nativecc.bluetooth"

#define NCCBT_STATE_OFF 4LL /* CoreBluetooth CBManagerState poweredOff */
#define NCCBT_STATE_ON 5LL  /* CoreBluetooth CBManagerState poweredOn   */

/* ------------------------------------------------------------------ */
/* State                                                               */
/* ------------------------------------------------------------------ */

static BOOL g_bt_active = NO;
static BOOL g_bt_installed = NO;
static int g_bt_hooks = 0;
static dispatch_queue_t g_bt_queue = NULL;
static pthread_mutex_t g_bt_lock = PTHREAD_MUTEX_INITIALIZER;

/* Latest host snapshot (retained) + parsed power state. */
static NSDictionary *g_bt_snapshot = nil;
static double g_bt_snapshot_at = 0.0;
static BOOL g_bt_host_known = NO;
static BOOL g_bt_host_enabled = NO;
static BOOL g_bt_daemon_ok = NO;
static BOOL g_bt_fetching = NO;

/* Cached blocks / flags the CC UI installs on CBDiscovery. */
static id g_bt_state_handler = nil;
static id g_bt_found_handler = nil;
static id g_bt_lost_handler = nil;
static unsigned long long g_bt_discovery_flags = 0;

/* Original implementations (NULL when the method was not present). */
static IMP g_orig_bt_state;
static IMP g_orig_bt_set_power;
static IMP g_orig_bt_controller_info;
static IMP g_orig_bt_controller_settings;
static IMP g_orig_bt_devices;
static IMP g_orig_bt_set_state_handler;
static IMP g_orig_bt_perform_device_request;
static IMP g_orig_bt_allowed_power_off;
static IMP g_orig_bt_safe_power_off;
static IMP g_orig_bt_modification_allowed;
static IMP g_orig_discovery_activate;
static IMP g_orig_discovery_devices;
static IMP g_orig_discovery_set_found;
static IMP g_orig_discovery_set_lost;
static IMP g_orig_discovery_set_flags;
static IMP g_orig_connection_disconnect;
static IMP g_orig_connection_activate;
static IMP g_orig_helper_confirm;

static const char *(*g_block_signature)(void *block) = NULL;
static BOOL g_dyld_retry_registered = NO;

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */
/* ------------------------------------------------------------------ */

static BOOL nccbt_prog_is_target(void)
{
    if (getenv("NATIVECC_FORCE") != NULL)
        return YES;
    const char *prog = NCCModuleProgramName();
    if (prog == NULL || prog[0] == '\0')
        return NO;
    return strcmp(prog, "ControlCenter") == 0 ||
           strcmp(prog, "ControlCenterHelper") == 0 ||
           strcmp(prog, "Bluetooth") == 0 ||
           strcmp(prog, "System Settings") == 0;
}

static id nccbt_msg0(id object, const char *selector)
{
    if (object == nil)
        return nil;
    SEL sel = sel_registerName(selector);
    if (![object respondsToSelector:sel])
        return nil;
    return ((id(*)(id, SEL))objc_msgSend)(object, sel);
}

static void nccbt_msgv1(id object, const char *selector, id argument)
{
    if (object == nil)
        return;
    SEL sel = sel_registerName(selector);
    if (![object respondsToSelector:sel])
        return;
    ((void(*)(id, SEL, id))objc_msgSend)(object, sel, argument);
}

static int nccbt_swizzle_instance(Class cls, const char *selector,
                                  IMP replacement, IMP *original)
{
    if (cls == Nil)
        return 0;
    Method method = class_getInstanceMethod(cls, sel_registerName(selector));
    if (method == NULL)
        return 0;
    if (original != NULL)
        *original = method_getImplementation(method);
    method_setImplementation(method, replacement);
    return 1;
}

static int nccbt_swizzle_class(Class cls, const char *selector,
                               IMP replacement, IMP *original)
{
    if (cls == Nil)
        return 0;
    return nccbt_swizzle_instance(object_getClass(cls), selector, replacement,
                                  original);
}

static NSError *nccbt_error(NSString *code)
{
    return [NSError errorWithDomain:@NCCBT_ERROR_DOMAIN
                               code:1
                           userInfo:@{
                               NSLocalizedDescriptionKey : code ?: @"bluetooth_error"
                           }];
}

static NSString *nccbt_error_code(NSDictionary *reply)
{
    if (reply == nil)
        return nil;
    id value = reply[@"error"];
    if (value == nil || value == [NSNull null])
        return nil;
    if ([value isKindOfClass:[NSString class]])
        return (NSString *)value;
    return [value description];
}

static BOOL nccbt_reply_is_ok(NSDictionary *reply)
{
    return reply != nil && nccbt_error_code(reply) == nil;
}

/* Calls a completion block whose exact arity we do not know.  Uses the block
 * signature when available; falls back to the two-argument (result, error)
 * shape that CoreBluetooth uses for these APIs. */
static void nccbt_call_completion(id block, const char *recordedSignature,
                                  id result, NSError *error)
{
    if (block == nil)
        return;
    const char *signature = recordedSignature;
    if (signature == NULL && g_block_signature != NULL)
        signature = g_block_signature((void *)block);
    if (signature != NULL) {
        if (strstr(signature, "@?0@8@16") != NULL) {
            ((void(^)(id, id))block)(result, error);
            return;
        }
        if (strstr(signature, "@?0@8") != NULL) {
            ((void(^)(id))block)(result);
            return;
        }
        if (strstr(signature, "@?0B8") != NULL) {
            ((void(^)(BOOL))block)(result != nil);
            return;
        }
    }
    ((void(^)(id, id))block)(result, error);
}

static void nccbt_call_one_arg(id block, id value)
{
    if (block == nil)
        return;
    const char *signature = g_block_signature != NULL
                                ? g_block_signature((void *)block)
                                : NULL;
    if (signature != NULL && strstr(signature, "@?0@8") == NULL &&
        strstr(signature, "@?0B8") != NULL) {
        ((void(^)(BOOL))block)(value != nil);
        return;
    }
    ((void(^)(id))block)(value);
}

/* ------------------------------------------------------------------ */
/* Synthetic CoreBluetooth objects                                     */
/* ------------------------------------------------------------------ */

static NSData *nccbt_address_data(NSString *address)
{
    if (![address isKindOfClass:[NSString class]] || address.length == 0)
        return nil;
    NSMutableString *clean = [NSMutableString stringWithString:address];
    [clean replaceOccurrencesOfString:@":" withString:@""
                           options:0
                             range:NSMakeRange(0, clean.length)];
    [clean replaceOccurrencesOfString:@"-" withString:@""
                           options:0
                             range:NSMakeRange(0, clean.length)];
    if (clean.length != 12)
        return nil;
    unsigned char bytes[6];
    for (int i = 0; i < 6; i++) {
        NSString *pair = [clean substringWithRange:NSMakeRange((NSUInteger)i * 2, 2)];
        unsigned int value = 0;
        if (sscanf(pair.UTF8String, "%x", &value) != 1)
            return nil;
        bytes[i] = (unsigned char)value;
    }
    return [NSData dataWithBytes:bytes length:sizeof bytes];
}

static NSString *nccbt_format_address(NSData *data)
{
    if (![data isKindOfClass:[NSData class]] || data.length < 6)
        return nil;
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    return [NSString stringWithFormat:@"%02X:%02X:%02X:%02X:%02X:%02X",
                                       bytes[0], bytes[1], bytes[2], bytes[3],
                                       bytes[4], bytes[5]];
}

static NSString *nccbt_device_address(id device)
{
    if (device == nil)
        return nil;
    @try {
        id data = nccbt_msg0(device, "btAddressData");
        NSString *address = nccbt_format_address(data);
        if (address.length > 0)
            return address;
        id info = nccbt_msg0(device, "deviceInfo");
        if ([info isKindOfClass:[NSDictionary class]]) {
            address = nccbt_format_address(info[@"btAddressData"]);
            if (address.length > 0)
                return address;
        }
    } @catch (NSException *exception) {
        NCCModuleLog(@"Bluetooth: deviceAddress threw %@", exception.reason);
    }
    return nil;
}

static id nccbt_make_device(NSDictionary *device)
{
    if (![device isKindOfClass:[NSDictionary class]])
        return nil;
    Class cls = objc_getClass("CBDevice");
    if (cls == Nil)
        return nil;

    id object = nil;
    @try {
        object = [[cls alloc] init];
        if (object == nil)
            return nil;

        id nameValue = device[@"name"];
        NSString *name = [nameValue isKindOfClass:[NSString class]]
                             ? (NSString *)nameValue
                             : @"";
        if (name.length > 0) {
            nccbt_msgv1(object, "setName:", name);
            nccbt_msgv1(object, "setProductName:", name);
        }

        id addressValue = device[@"address"];
        NSString *address = [addressValue isKindOfClass:[NSString class]]
                                ? (NSString *)addressValue
                                : @"";
        NSData *addressData = nccbt_address_data(address);
        if (address.length > 0)
            nccbt_msgv1(object, "setIdentifier:",
                        [NSString stringWithFormat:@"NCCBT-%@", address]);
        if (addressData != nil) {
            nccbt_msgv1(object, "setBtAddressData:", addressData);
            nccbt_msgv1(object, "setBleAddressData:", addressData);
        }

        id rssiValue = device[@"rssi"];
        int rssi = [rssiValue isKindOfClass:[NSNumber class]]
                       ? (int)[rssiValue intValue]
                       : 0;
        if ([object respondsToSelector:sel_registerName("setBleRSSI:")])
            ((void(*)(id, SEL, int))objc_msgSend)(
                object, sel_registerName("setBleRSSI:"), rssi);
        if ([object respondsToSelector:sel_registerName("setClassicRSSI:")])
            ((void(*)(id, SEL, char))objc_msgSend)(
                object, sel_registerName("setClassicRSSI:"), (char)rssi);

        BOOL connected = [device[@"connected"] boolValue];
        BOOL paired = [device[@"paired"] boolValue];

        /* CBDevice on 15.6.1 has no -connected/-paired getters; the private
         * deviceInfo dictionary is what the UI reads for those flags. */
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        info[@"btAddressData"] = addressData ?: [NSData data];
        info[@"name"] = name;
        info[@"connected"] = @(connected);
        info[@"paired"] = @(paired);
        info[@"rssi"] = @(rssi);
        nccbt_msgv1(object, "setDeviceInfo:", info);

        unsigned long long flags = 0;
        if (connected)
            flags |= (1ULL << 0);
        if (paired)
            flags |= (1ULL << 1);
        if ([object respondsToSelector:sel_registerName("setDeviceFlags:")])
            ((void(*)(id, SEL, unsigned long long))objc_msgSend)(
                object, sel_registerName("setDeviceFlags:"), flags);
        if ([object respondsToSelector:sel_registerName("setDiscoveryFlags:")])
            ((void(*)(id, SEL, unsigned long long))objc_msgSend)(
                object, sel_registerName("setDiscoveryFlags:"),
                g_bt_discovery_flags);
        if ([object respondsToSelector:sel_registerName("setDeviceType:")])
            ((void(*)(id, SEL, unsigned char))objc_msgSend)(
                object, sel_registerName("setDeviceType:"), (unsigned char)1);
    } @catch (NSException *exception) {
        NCCModuleLog(@"Bluetooth: makeDevice threw %@", exception.reason);
        [object release];
        return nil;
    }
    return [object autorelease];
}

static NSArray *nccbt_devices_from_snapshot(NSDictionary *snapshot)
{
    if (![snapshot isKindOfClass:[NSDictionary class]])
        return nil;
    id devicesValue = snapshot[@"devices"];
    if (![devicesValue isKindOfClass:[NSArray class]])
        return [NSArray array];
    NSMutableArray *result =
        [NSMutableArray arrayWithCapacity:[(NSArray *)devicesValue count]];
    for (id item in (NSArray *)devicesValue) {
        id device = nccbt_make_device(item);
        if (device != nil)
            [result addObject:device];
    }
    return result;
}

static id nccbt_make_controller_info(BOOL enabled)
{
    Class cls = objc_getClass("CBControllerInfo");
    if (cls == Nil)
        return nil;
    id info = nil;
    @try {
        info = [[cls alloc] init];
        ((void(*)(id, SEL, long long))objc_msgSend)(
            info, sel_registerName("setBluetoothState:"),
            enabled ? NCCBT_STATE_ON : NCCBT_STATE_OFF);
    } @catch (NSException *exception) {
        NCCModuleLog(@"Bluetooth: controllerInfo threw %@", exception.reason);
        [info release];
        return nil;
    }
    return [info autorelease];
}

static id nccbt_make_controller_settings(void)
{
    Class cls = objc_getClass("CBControllerSettings");
    if (cls == Nil)
        return nil;
    id settings = nil;
    @try {
        settings = [[cls alloc] init];
    } @catch (NSException *exception) {
        NCCModuleLog(@"Bluetooth: settings threw %@", exception.reason);
        return nil;
    }
    return [settings autorelease];
}

static id nccbt_read_ivar_object(id object, const char *ivarName)
{
    if (object == nil)
        return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(object), ivarName);
    if (ivar == NULL)
        return nil;
    return object_getIvar(object, ivar);
}

/* ------------------------------------------------------------------ */
/* Host snapshot refresh                                              */
/* ------------------------------------------------------------------ */

static void nccbt_refresh_snapshot(void);

static void nccbt_store_snapshot(NSDictionary *reply, BOOL *changed)
{
    BOOL known = nccbt_reply_is_ok(reply);
    BOOL wasKnown = NO;
    BOOL wasEnabled = NO;
    id handler = nil;
    BOOL enabled = NO;

    if (changed != NULL)
        *changed = NO;

    pthread_mutex_lock(&g_bt_lock);
    wasKnown = g_bt_host_known;
    wasEnabled = g_bt_host_enabled;
    if (known) {
        enabled = [reply[@"enabled"] boolValue];
        g_bt_host_known = YES;
        g_bt_host_enabled = enabled;
        g_bt_daemon_ok = YES;
        [g_bt_snapshot release];
        g_bt_snapshot = [reply retain];
        g_bt_snapshot_at = CFAbsoluteTimeGetCurrent();
        if ((!wasKnown || wasEnabled != enabled) && g_bt_state_handler != nil)
            handler = [g_bt_state_handler retain];
        if (changed != NULL)
            *changed = !wasKnown || wasEnabled != enabled;
    } else {
        g_bt_daemon_ok = NO;
    }
    pthread_mutex_unlock(&g_bt_lock);

    if (known) {
        NCCModuleLog(@"Bluetooth: snapshot enabled=%d devices=%lu",
                     enabled,
                     (unsigned long)[(NSArray *)reply[@"devices"] count]);
    } else {
        NCCModuleLog(@"Bluetooth: snapshot unavailable (%@)",
                     nccbt_error_code(reply) ?: @"daemon_unavailable");
    }

    if (handler != nil) {
        id controller = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (handler != nil) {
                const char *signature = g_block_signature != NULL
                                            ? g_block_signature((void *)handler)
                                            : NULL;
                if (signature != NULL && strstr(signature, "@?0q8") != NULL) {
                    ((void(^)(long long))handler)(
                        g_bt_host_enabled ? NCCBT_STATE_ON : NCCBT_STATE_OFF);
                } else if (signature != NULL &&
                           strstr(signature, "@?0@8") != NULL) {
                    ((void(^)(id))handler)(controller);
                } else {
                    ((void(^)(void))handler)();
                }
                [handler release];
            }
        });
    }
}

static void nccbt_refresh_snapshot(void)
{
    if (!g_bt_active || g_bt_queue == NULL)
        return;

    pthread_mutex_lock(&g_bt_lock);
    if (g_bt_fetching) {
        pthread_mutex_unlock(&g_bt_lock);
        return;
    }
    double now = CFAbsoluteTimeGetCurrent();
    if (g_bt_snapshot_at > 0.0 &&
        now - g_bt_snapshot_at < NCCBT_SNAPSHOT_MIN_INTERVAL) {
        pthread_mutex_unlock(&g_bt_lock);
        return;
    }
    g_bt_fetching = YES;
    pthread_mutex_unlock(&g_bt_lock);

    dispatch_async(g_bt_queue, ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op" : @"bluetooth.snapshot" }, NCCBT_REQUEST_TIMEOUT);
            BOOL changed = NO;
            pthread_mutex_lock(&g_bt_lock);
            g_bt_fetching = NO;
            pthread_mutex_unlock(&g_bt_lock);
            nccbt_store_snapshot(reply, &changed);
        }
    });
}

static NSDictionary *nccbt_cached_snapshot(void)
{
    NSDictionary *snapshot = nil;
    pthread_mutex_lock(&g_bt_lock);
    snapshot = [g_bt_snapshot retain];
    pthread_mutex_unlock(&g_bt_lock);
    return [snapshot autorelease];
}

/* ------------------------------------------------------------------ */
/* Swizzled methods: CBController                                      */
/* ------------------------------------------------------------------ */

static long long nccbt_bluetooth_state(id self, SEL _cmd)
{
    BOOL known = NO;
    BOOL enabled = NO;
    pthread_mutex_lock(&g_bt_lock);
    known = g_bt_host_known;
    enabled = g_bt_host_enabled;
    pthread_mutex_unlock(&g_bt_lock);

    if (known)
        return enabled ? NCCBT_STATE_ON : NCCBT_STATE_OFF;

    nccbt_refresh_snapshot();
    if (g_orig_bt_state != NULL)
        return ((long long(*)(id, SEL))g_orig_bt_state)(self, _cmd);
    return NCCBT_STATE_OFF;
}

static void nccbt_set_power_state(id self, SEL _cmd, long long state,
                                  id completion)
{
    NCCModuleLog(@"Bluetooth: -[CBController setPowerState:%lld] active=%d",
                 state, g_bt_active ? 1 : 0);
    if (!g_bt_active || (state != NCCBT_STATE_ON && state != NCCBT_STATE_OFF)) {
        if (g_orig_bt_set_power != NULL)
            ((void(*)(id, SEL, long long, id))g_orig_bt_set_power)(
                self, _cmd, state, completion);
        return;
    }

    BOOL wanted = (state == NCCBT_STATE_ON);
    id strongSelf = [self retain];
    id block = completion != nil ? [completion copy] : nil;

    dispatch_async(g_bt_queue, ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op" : @"bluetooth.setPower",
                   @"enabled" : @(wanted) },
                NCCBT_REQUEST_TIMEOUT);
            if (reply == nil) {
                /* Daemon/host unavailable: restore the original behaviour. */
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_orig_bt_set_power != NULL)
                        ((void(*)(id, SEL, long long, id))g_orig_bt_set_power)(
                            strongSelf, _cmd, state, block);
                    [strongSelf release];
                    [block release];
                });
                return;
            }
            NSString *code = nccbt_error_code(reply);
            BOOL enabled = nccbt_reply_is_ok(reply)
                               ? [reply[@"enabled"] boolValue]
                               : wanted;
            if (code == nil) {
                pthread_mutex_lock(&g_bt_lock);
                g_bt_host_known = YES;
                g_bt_host_enabled = enabled;
                g_bt_daemon_ok = YES;
                pthread_mutex_unlock(&g_bt_lock);
            }
            id info = (code == nil) ? nccbt_make_controller_info(enabled) : nil;
            NSError *error = (code != nil) ? nccbt_error(code) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                nccbt_call_completion(block, NULL, info, error);
                [strongSelf release];
                [block release];
            });
        }
    });
}

static void nccbt_get_controller_info(id self, SEL _cmd, id completion)
{
    if (!g_bt_active) {
        if (g_orig_bt_controller_info != NULL)
            ((void(*)(id, SEL, id))g_orig_bt_controller_info)(self, _cmd,
                                                             completion);
        return;
    }
    id strongSelf = [self retain];
    id block = completion != nil ? [completion copy] : nil;
    dispatch_async(g_bt_queue, ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op" : @"bluetooth.snapshot" }, NCCBT_REQUEST_TIMEOUT);
            if (reply == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_orig_bt_controller_info != NULL)
                        ((void(*)(id, SEL, id))g_orig_bt_controller_info)(
                            strongSelf, _cmd, block);
                    [strongSelf release];
                    [block release];
                });
                return;
            }
            nccbt_store_snapshot(reply, NULL);
            NSString *code = nccbt_error_code(reply);
            id info = nil;
            NSError *error = nil;
            if (code != nil)
                error = nccbt_error(code);
            else
                info = nccbt_make_controller_info([reply[@"enabled"] boolValue]);
            dispatch_async(dispatch_get_main_queue(), ^{
                nccbt_call_completion(block, NULL, info, error);
                [strongSelf release];
                [block release];
            });
        }
    });
}

static void nccbt_get_controller_settings(id self, SEL _cmd, id completion)
{
    if (!g_bt_active || !g_bt_daemon_ok) {
        if (g_orig_bt_controller_settings != NULL)
            ((void(*)(id, SEL, id))g_orig_bt_controller_settings)(
                self, _cmd, completion);
        return;
    }
    id block = completion != nil ? [completion copy] : nil;
    id settings = nccbt_make_controller_settings();
    dispatch_async(dispatch_get_main_queue(), ^{
        nccbt_call_completion(block, NULL, settings, nil);
        [block release];
    });
}

static void nccbt_get_devices(id self, SEL _cmd, unsigned int flags,
                              id handler)
{
    if (!g_bt_active) {
        if (g_orig_bt_devices != NULL)
            ((void(*)(id, SEL, unsigned int, id))g_orig_bt_devices)(
                self, _cmd, flags, handler);
        return;
    }
    id strongSelf = [self retain];
    id block = handler != nil ? [handler copy] : nil;
    dispatch_async(g_bt_queue, ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op" : @"bluetooth.snapshot" }, NCCBT_REQUEST_TIMEOUT);
            if (reply == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_orig_bt_devices != NULL)
                        ((void(*)(id, SEL, unsigned int, id))g_orig_bt_devices)(
                            strongSelf, _cmd, flags, block);
                    [strongSelf release];
                    [block release];
                });
                return;
            }
            nccbt_store_snapshot(reply, NULL);
            NSString *code = nccbt_error_code(reply);
            NSArray *devices =
                code == nil ? nccbt_devices_from_snapshot(reply) : nil;
            NSError *error = code != nil ? nccbt_error(code) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                nccbt_call_completion(block, NULL, devices, error);
                [strongSelf release];
                [block release];
            });
        }
    });
}

static void nccbt_set_state_handler(id self, SEL _cmd, id handler)
{
    pthread_mutex_lock(&g_bt_lock);
    [g_bt_state_handler release];
    g_bt_state_handler = handler != nil ? [handler copy] : nil;
    pthread_mutex_unlock(&g_bt_lock);
    if (g_orig_bt_set_state_handler != NULL)
        ((void(*)(id, SEL, id))g_orig_bt_set_state_handler)(self, _cmd, handler);
}

static unsigned char nccbt_class_allowed_power_off(id self, SEL _cmd)
{
    if (g_bt_active) {
        nccbt_refresh_snapshot();
        pthread_mutex_lock(&g_bt_lock);
        BOOL known = g_bt_host_known;
        pthread_mutex_unlock(&g_bt_lock);
        if (known)
            return 1; /* bypass the turn-off confirmation / cannot-off path */
    }
    if (g_orig_bt_allowed_power_off != NULL)
        return ((unsigned char(*)(id, SEL))g_orig_bt_allowed_power_off)(self,
                                                                       _cmd);
    return 0;
}

static unsigned char nccbt_class_safe_power_off(id self, SEL _cmd)
{
    if (g_bt_active)
        return 1;
    if (g_orig_bt_safe_power_off != NULL)
        return ((unsigned char(*)(id, SEL))g_orig_bt_safe_power_off)(self, _cmd);
    return 0;
}

static unsigned char nccbt_class_modification_allowed(id self, SEL _cmd)
{
    if (g_bt_active)
        return 1;
    if (g_orig_bt_modification_allowed != NULL)
        return ((unsigned char(*)(id, SEL))g_orig_bt_modification_allowed)(
            self, _cmd);
    return 0;
}

/* Diagnostic only: logs the request/device when ControlCenter drives a
 * device action through CBController; the original implementation still runs.
 * This is what the live NATIVECC_TRACE log will use to identify the exact UI
 * connect path (there is no public "connect" selector on CBConnection). */
static void nccbt_perform_device_request(id self, SEL _cmd, id request,
                                         id device, id completion)
{
    if (g_bt_active) {
        NSString *address = nccbt_device_address(device);
        NCCModuleLog(@"Bluetooth: performDeviceRequest request=%@ device=%s "
                     "address=%s",
                     [request description], device != nil ? "yes" : "nil",
                     address.length > 0 ? address.UTF8String : "nil");
    }
    if (g_orig_bt_perform_device_request != NULL)
        ((void(*)(id, SEL, id, id, id))g_orig_bt_perform_device_request)(
            self, _cmd, request, device, completion);
}

/* ------------------------------------------------------------------ */
/* Swizzled methods: CBDiscovery                                       */
/* ------------------------------------------------------------------ */

static void nccbt_discovery_activate(id self, SEL _cmd, id completion)
{
    if (!g_bt_active) {
        if (g_orig_discovery_activate != NULL)
            ((void(*)(id, SEL, id))g_orig_discovery_activate)(self, _cmd,
                                                             completion);
        return;
    }
    id strongSelf = [self retain];
    id block = completion != nil ? [completion copy] : nil;
    dispatch_async(g_bt_queue, ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op" : @"bluetooth.snapshot" }, NCCBT_REQUEST_TIMEOUT);
            if (reply == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_orig_discovery_activate != NULL)
                        ((void(*)(id, SEL, id))g_orig_discovery_activate)(
                            strongSelf, _cmd, block);
                    [strongSelf release];
                    [block release];
                });
                return;
            }
            nccbt_store_snapshot(reply, NULL);
            NSString *code = nccbt_error_code(reply);
            NSError *error = code != nil ? nccbt_error(code) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                nccbt_call_one_arg(block, error);
                [strongSelf release];
                [block release];
            });
        }
    });
}

static id nccbt_discovery_devices(id self, SEL _cmd)
{
    if (g_bt_active) {
        pthread_mutex_lock(&g_bt_lock);
        BOOL known = g_bt_host_known;
        pthread_mutex_unlock(&g_bt_lock);
        if (known) {
            NSDictionary *snapshot = nccbt_cached_snapshot();
            NSArray *devices = nccbt_devices_from_snapshot(snapshot);
            if (devices != nil)
                return devices;
        }
    }
    if (g_orig_discovery_devices != NULL)
        return ((id(*)(id, SEL))g_orig_discovery_devices)(self, _cmd);
    return nil;
}

static void nccbt_discovery_set_found(id self, SEL _cmd, id handler)
{
    pthread_mutex_lock(&g_bt_lock);
    [g_bt_found_handler release];
    g_bt_found_handler = handler != nil ? [handler copy] : nil;
    pthread_mutex_unlock(&g_bt_lock);
    if (g_orig_discovery_set_found != NULL)
        ((void(*)(id, SEL, id))g_orig_discovery_set_found)(self, _cmd, handler);
}

static void nccbt_discovery_set_lost(id self, SEL _cmd, id handler)
{
    pthread_mutex_lock(&g_bt_lock);
    [g_bt_lost_handler release];
    g_bt_lost_handler = handler != nil ? [handler copy] : nil;
    pthread_mutex_unlock(&g_bt_lock);
    if (g_orig_discovery_set_lost != NULL)
        ((void(*)(id, SEL, id))g_orig_discovery_set_lost)(self, _cmd, handler);
}

static void nccbt_discovery_set_flags(id self, SEL _cmd,
                                      unsigned long long flags)
{
    pthread_mutex_lock(&g_bt_lock);
    g_bt_discovery_flags = flags;
    pthread_mutex_unlock(&g_bt_lock);
    if (g_orig_discovery_set_flags != NULL)
        ((void(*)(id, SEL, unsigned long long))g_orig_discovery_set_flags)(
            self, _cmd, flags);
}

/* ------------------------------------------------------------------ */
/* Swizzled methods: CBConnection                                      */
/* ------------------------------------------------------------------ */

static NSString *nccbt_connection_address(id connection)
{
    if (connection == nil)
        return nil;
    id device = nccbt_read_ivar_object(connection, "_remoteDevice");
    if (device == nil)
        device = nccbt_read_ivar_object(connection, "_peerDevice");
    return nccbt_device_address(device);
}

static void nccbt_connection_disconnect(id self, SEL _cmd, id completion)
{
    NSString *address = nccbt_connection_address(self);
    if (g_bt_active)
        NCCModuleLog(@"Bluetooth: CBConnection disconnect address=%s",
                     address.length > 0 ? address.UTF8String : "nil");
    if (!g_bt_active || address.length == 0) {
        if (g_orig_connection_disconnect != NULL)
            ((void(*)(id, SEL, id))g_orig_connection_disconnect)(self, _cmd,
                                                                completion);
        return;
    }
    id strongSelf = [self retain];
    id block = completion != nil ? [completion copy] : nil;
    dispatch_async(g_bt_queue, ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op" : @"bluetooth.disconnect",
                   @"address" : address },
                NCCBT_REQUEST_TIMEOUT);
            if (reply == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_orig_connection_disconnect != NULL)
                        ((void(*)(id, SEL, id))g_orig_connection_disconnect)(
                            strongSelf, _cmd, block);
                    [strongSelf release];
                    [block release];
                });
                return;
            }
            NSString *code = nccbt_error_code(reply);
            NSError *error = code != nil ? nccbt_error(code) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                nccbt_call_one_arg(block, error);
                [strongSelf release];
                [block release];
            });
        }
    });
}

static void nccbt_connection_activate(id self, SEL _cmd, id completion)
{
    NSString *address = nccbt_connection_address(self);
    if (g_bt_active)
        NCCModuleLog(@"Bluetooth: CBConnection activate address=%s",
                     address.length > 0 ? address.UTF8String : "nil");
    if (!g_bt_active || address.length == 0) {
        if (g_orig_connection_activate != NULL)
            ((void(*)(id, SEL, id))g_orig_connection_activate)(self, _cmd,
                                                              completion);
        return;
    }
    id strongSelf = [self retain];
    id block = completion != nil ? [completion copy] : nil;
    dispatch_async(g_bt_queue, ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op" : @"bluetooth.connect",
                   @"address" : address },
                NCCBT_REQUEST_TIMEOUT);
            if (reply == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_orig_connection_activate != NULL)
                        ((void(*)(id, SEL, id))g_orig_connection_activate)(
                            strongSelf, _cmd, block);
                    [strongSelf release];
                    [block release];
                });
                return;
            }
            NSString *code = nccbt_error_code(reply);
            NSError *error = code != nil ? nccbt_error(code) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                nccbt_call_one_arg(block, error);
                [strongSelf release];
                [block release];
            });
        }
    });
}

/* ------------------------------------------------------------------ */
/* Swizzled methods: ControlCenterHelper confirm path                  */
/* ------------------------------------------------------------------ */

static void nccbt_helper_confirm(id self, SEL _cmd, id request, id response)
{
    if (g_bt_active && response != nil) {
        const char *signature = g_block_signature != NULL
                                    ? g_block_signature((void *)response)
                                    : NULL;
        NCCModuleLog(@"Bluetooth: confirmTurnOff request sig=%s -> approve",
                     signature != NULL ? signature : "?");
        if (signature != NULL && strstr(signature, "@") != NULL &&
            strstr(signature, "B") != NULL) {
            @try {
                ((void(^)(id, BOOL))response)(request, YES);
                return;
            } @catch (NSException *exception) {
                NCCModuleLog(@"Bluetooth: confirm approve threw %@",
                             exception.reason);
            }
        }
    }
    if (g_orig_helper_confirm != NULL)
        ((void(*)(id, SEL, id, id))g_orig_helper_confirm)(self, _cmd, request,
                                                          response);
}

/* ------------------------------------------------------------------ */
/* Hook installation / retry                                           */
/* ------------------------------------------------------------------ */

static void nccbt_install_missing(void)
{
    Class controller = objc_getClass("CBController");
    Class discovery = objc_getClass("CBDiscovery");
    Class connection = objc_getClass("CBConnection");

    if (g_orig_bt_state == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(controller, "bluetoothState",
                                             (IMP)nccbt_bluetooth_state,
                                             &g_orig_bt_state);
    }
    if (g_orig_bt_set_power == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            controller, "setPowerState:completion:",
            (IMP)nccbt_set_power_state, &g_orig_bt_set_power);
    }
    if (g_orig_bt_controller_info == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            controller, "getControllerInfoWithCompletion:",
            (IMP)nccbt_get_controller_info, &g_orig_bt_controller_info);
    }
    if (g_orig_bt_controller_settings == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            controller, "getControllerSettingsWithCompletionHandler:",
            (IMP)nccbt_get_controller_settings, &g_orig_bt_controller_settings);
    }
    if (g_orig_bt_devices == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            controller, "getDevicesWithFlags:completionHandler:",
            (IMP)nccbt_get_devices, &g_orig_bt_devices);
    }
    if (g_orig_bt_set_state_handler == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            controller, "setBluetoothStateChangedHandler:",
            (IMP)nccbt_set_state_handler, &g_orig_bt_set_state_handler);
    }
    if (g_orig_bt_perform_device_request == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            controller, "performDeviceRequest:device:completion:",
            (IMP)nccbt_perform_device_request,
            &g_orig_bt_perform_device_request);
    }
    if (g_orig_bt_allowed_power_off == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_class(
            controller, "getAllowedToPowerOffBluetoothState",
            (IMP)nccbt_class_allowed_power_off, &g_orig_bt_allowed_power_off);
    }
    if (g_orig_bt_safe_power_off == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_class(
            controller, "safeToPowerOffBluetooth",
            (IMP)nccbt_class_safe_power_off, &g_orig_bt_safe_power_off);
    }
    if (g_orig_bt_modification_allowed == NULL && controller != Nil) {
        g_bt_hooks += nccbt_swizzle_class(
            controller, "bluetoothModificationAllowed",
            (IMP)nccbt_class_modification_allowed,
            &g_orig_bt_modification_allowed);
    }

    if (g_orig_discovery_activate == NULL && discovery != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            discovery, "activateWithCompletion:",
            (IMP)nccbt_discovery_activate, &g_orig_discovery_activate);
    }
    if (g_orig_discovery_devices == NULL && discovery != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(discovery, "discoveredDevices",
                                             (IMP)nccbt_discovery_devices,
                                             &g_orig_discovery_devices);
    }
    if (g_orig_discovery_set_found == NULL && discovery != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            discovery, "setDeviceFoundHandler:",
            (IMP)nccbt_discovery_set_found, &g_orig_discovery_set_found);
    }
    if (g_orig_discovery_set_lost == NULL && discovery != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            discovery, "setDeviceLostHandler:",
            (IMP)nccbt_discovery_set_lost, &g_orig_discovery_set_lost);
    }
    if (g_orig_discovery_set_flags == NULL && discovery != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            discovery, "setDiscoveryFlags:", (IMP)nccbt_discovery_set_flags,
            &g_orig_discovery_set_flags);
    }

    if (g_orig_connection_disconnect == NULL && connection != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            connection, "disconnectWithCompletion:",
            (IMP)nccbt_connection_disconnect, &g_orig_connection_disconnect);
    }
    if (g_orig_connection_activate == NULL && connection != Nil) {
        g_bt_hooks += nccbt_swizzle_instance(
            connection, "activateWithCompletion:",
            (IMP)nccbt_connection_activate, &g_orig_connection_activate);
    }
}

static void nccbt_install_helper_confirm(void)
{
    if (g_orig_helper_confirm != NULL)
        return;
    Class helper = objc_getClass("_TtC19ControlCenterHelper19ControlCenterHelper");
    if (helper == Nil)
        return;
    g_bt_hooks += nccbt_swizzle_instance(
        helper, "confirmTurnOffBluetoothWithRequest:response:",
        (IMP)nccbt_helper_confirm, &g_orig_helper_confirm);
    if (g_orig_helper_confirm != NULL)
        NCCModuleLog(@"Bluetooth: helper confirm hook installed");
}

static void nccbt_image_added(const struct mach_header *header, intptr_t slide)
{
    (void)header;
    (void)slide;
    if (!g_bt_active)
        return;
    nccbt_install_missing();
    nccbt_install_helper_confirm();
}

static void nccbt_ensure_queue(void)
{
    if (g_bt_queue != NULL)
        return;
    g_bt_queue = dispatch_queue_create(NCCBT_QUEUE_LABEL, DISPATCH_QUEUE_SERIAL);
    dispatch_set_target_queue(g_bt_queue,
                              dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
}

/* ------------------------------------------------------------------ */
/* Public module API                                                   */
/* ------------------------------------------------------------------ */

void NCCInstallBluetoothHooks(void)
{
    if (!NCCModuleEligible() || g_bt_installed)
        return;
    if (!nccbt_prog_is_target()) {
        NCCModuleLog(@"Bluetooth: not installing (prog=%s not targeted)",
                     NCCModuleProgramName());
        return;
    }

    g_bt_installed = YES;
    g_bt_active = YES;
    nccbt_ensure_queue();
    g_block_signature = (const char *(*)(void *))dlsym(RTLD_DEFAULT,
                                                       "_Block_signature");
    dlopen("/System/Library/Frameworks/CoreBluetooth.framework/CoreBluetooth",
           RTLD_LAZY | RTLD_LOCAL);

    nccbt_install_missing();
    nccbt_install_helper_confirm();

    if (!g_dyld_retry_registered) {
        g_dyld_retry_registered = YES;
        _dyld_register_func_for_add_image(nccbt_image_added);
    }

    NCCModuleLog(@"Bluetooth: installed hooks=%d prog=%s v%s "
                 "controller=%d discovery=%d connection=%d helper=%d",
                 g_bt_hooks, NCCModuleProgramName(), NCCBT_VERSION,
                 objc_getClass("CBController") != Nil,
                 objc_getClass("CBDiscovery") != Nil,
                 objc_getClass("CBConnection") != Nil,
                 g_orig_helper_confirm != NULL);

    nccbt_refresh_snapshot();
}

void NCCBluetoothSelfTest(void)
{
    NCCModuleLog(@"Bluetooth: self-test active=%d installed=%d hooks=%d "
                 "hostKnown=%d enabled=%d daemonOK=%d prog=%s",
                 g_bt_active, g_bt_installed, g_bt_hooks, g_bt_host_known,
                 g_bt_host_enabled, g_bt_daemon_ok, NCCModuleProgramName());
    if (!g_bt_active)
        return;

    NSDictionary *snapshot = NCCModuleRequest(
        @{ @"op" : @"bluetooth.snapshot" }, NCCBT_REQUEST_TIMEOUT);
    NCCModuleLog(@"Bluetooth: self-test snapshot=%@",
                 snapshot ? @"ok" : @"unavailable");
    NSDictionary *power = NCCModuleRequest(
        @{ @"op" : @"bluetooth.setPower", @"enabled" : @YES },
        NCCBT_REQUEST_TIMEOUT);
    NCCModuleLog(@"Bluetooth: self-test setPower=%@",
                 power ? @"ok" : @"unavailable");
    NSDictionary *scan = NCCModuleRequest(
        @{ @"op" : @"bluetooth.scan", @"enabled" : @YES },
        NCCBT_REQUEST_TIMEOUT);
    NCCModuleLog(@"Bluetooth: self-test scan=%@", scan ? @"ok" : @"unavailable");
    NSDictionary *connect = NCCModuleRequest(
        @{ @"op" : @"bluetooth.connect",
           @"address" : @"AA:BB:CC:DD:EE:FF" },
        NCCBT_REQUEST_TIMEOUT);
    NCCModuleLog(@"Bluetooth: self-test connect=%@",
                 connect ? @"ok" : @"unavailable");
    NSDictionary *disconnect = NCCModuleRequest(
        @{ @"op" : @"bluetooth.disconnect",
           @"address" : @"AA:BB:CC:DD:EE:FF" },
        NCCBT_REQUEST_TIMEOUT);
    NCCModuleLog(@"Bluetooth: self-test disconnect=%@",
                 disconnect ? @"ok" : @"unavailable");
}
