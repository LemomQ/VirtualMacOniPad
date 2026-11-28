#import "VZControlBridgeExtensions.h"

#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <string.h>
#include <unistd.h>

// AirDrop host capability extension.
//
// The guest's Control Center AirDrop tile is hooked by
// vz/guest/controlbridge/nativecc/modules/ncc_airdrop.m, which forwards the
// private Sharing API surface here as JSON ops:
//
//   airdrop.get                      -> {"discoverable":"off|contactsOnly|everyone",
//                                       "available":bool,"wifi":bool,"bluetooth":bool}
//   airdrop.set {"discoverable":...} -> the same shape after a read-back
//
// On iPadOS 15.7 the host side uses the private
// SFAirDropDiscoveryController from /System/Library/PrivateFrameworks/
// Sharing.framework (resolved with dlopen + objc_getClass).  The public
// discoverableMode value is the historical private enum:
//
//   0 = Off   1 = Contacts Only   2 = Everyone
//
// verified on the macOS 15.6.1 guest build with -discoverableModeToString:
// (Off / "Contacts Only" / Everyone); the same enum is used by iPadOS 15.
// Older iOS/macOS Sharing builds also expose isAirDropAvailable /
// isWifiEnabled / isBluetoothEnabled on the discovery controller, while newer
// builds moved the radio state to SFWirelessSettingsController; both layouts
// are probed at runtime with respondsToSelector:.
//
// Constraints honoured here:
//   * no private headers are imported and nothing is linked at build time -
//     the framework is dlopen'ed and every selector is looked up dynamically;
//   * all SFAirDropDiscoveryController work is marshalled to the main queue
//     with a bounded wait, so the bridge request thread never parks on UIKit
//     and the main thread only runs short blocks;
//   * if the class is absent (or the framework cannot load) the op returns
//     {"error":"airdrop_unavailable"} so the guest module falls back to the
//     original Sharing implementation.
//
// OUT OF SCOPE: the actual AirDrop transfer path (SFAirDropBrowser /
// SFOperation) - only discoverability and status are proxied.

typedef struct {
    BOOL hasMode;
    long long mode;
    BOOL available;
    BOOL wifi;
    BOOL bluetooth;
} CBAirDropState;

static Class gAirDropDiscoveryClass;
static Class gAirDropWirelessClass;
static id gAirDropDiscoveryController;
static id gAirDropWirelessSettings;
static BOOL gAirDropLoaded;
static BOOL gAirDropLoggedModeMapping;

static SEL CBADSel(const char *name)
{
    return sel_registerName(name);
}

static NSDictionary *CBADError(NSString *code)
{
    return @{ @"error": code.length ? code : @"airdrop_unavailable" };
}

static NSString *CBADModeName(long long mode)
{
    switch (mode) {
    case 0: return @"off";
    case 1: return @"contactsOnly";
    case 2: return @"everyone";
    default: return nil;
    }
}

static BOOL CBADModeFromValue(id value, long long *mode)
{
    if (!value)
        return NO;
    if ([value isKindOfClass:NSNumber.class]) {
        long long number = [(NSNumber *)value longLongValue];
        if (number < 0 || number > 2)
            return NO;
        if (mode) *mode = number;
        return YES;
    }
    if (![value isKindOfClass:NSString.class])
        return NO;
    NSString *text = [[(NSString *)value stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    long long mapped = -1;
    if ([text isEqualToString:@"off"] || [text isEqualToString:@"disabled"])
        mapped = 0;
    else if ([text isEqualToString:@"contactsonly"] ||
             [text isEqualToString:@"contacts_only"] ||
             [text isEqualToString:@"contacts"])
        mapped = 1;
    else if ([text isEqualToString:@"everyone"] ||
             [text isEqualToString:@"all"])
        mapped = 2;
    if (mapped < 0)
        return NO;
    if (mode) *mode = mapped;
    return YES;
}

static NSDictionary *CBADStateReply(const CBAirDropState *state)
{
    NSString *name = CBADModeName(state->hasMode ? state->mode : 0);
    return @{
        @"discoverable": name ?: @"off",
        @"available": @(state->available ? YES : NO),
        @"wifi": @(state->wifi ? YES : NO),
        @"bluetooth": @(state->bluetooth ? YES : NO),
    };
}

// Runs a short block on the main queue and waits up to `timeout` seconds.
// Called with the bridge's request thread as the caller; only the main queue
// executes the block.  Returns NO on timeout.
static BOOL CBADRunOnMainSync(dispatch_block_t block, NSTimeInterval timeout)
{
    if (!block)
        return NO;
    if ([NSThread isMainThread]) {
        block();
        return YES;
    }
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    // Keep one reference for the queued block: the block may run after this
    // function has already timed out and returned.
    dispatch_retain(semaphore);
    dispatch_async(dispatch_get_main_queue(), ^{
        block();
        dispatch_semaphore_signal(semaphore);
        dispatch_release(semaphore);
    });
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(MAX(0.2, timeout) * NSEC_PER_SEC));
    long result = dispatch_semaphore_wait(semaphore, deadline);
    dispatch_release(semaphore);
    return result == 0;
}

static void CBADLoadSharing(void)
{
    if (!gAirDropLoaded) {
        gAirDropLoaded = YES;
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/Sharing.framework/Sharing",
            RTLD_NOW | RTLD_GLOBAL);
        if (!handle)
            handle = dlopen(
                "/System/Library/PrivateFrameworks/Sharing.framework/"
                "Versions/A/Sharing",
                RTLD_NOW | RTLD_GLOBAL);
        if (!handle)
            NSLog(@"[AirDropExt] Sharing.framework dlopen failed: %s",
                  dlerror() ?: "unknown error");
    }
    // Re-probe on every operation: the framework or class may be brought in
    // by another component after the first request.
    if (!gAirDropDiscoveryClass)
        gAirDropDiscoveryClass =
            objc_getClass("SFAirDropDiscoveryController");
    if (!gAirDropWirelessClass)
        gAirDropWirelessClass =
            objc_getClass("SFWirelessSettingsController");
}

static BOOL CBADBoolValue(id object, const char *selector, BOOL *found)
{
    SEL sel = CBADSel(selector);
    if (!object || ![object respondsToSelector:sel]) {
        if (found) *found = NO;
        return NO;
    }
    if (found) *found = YES;
    return ((BOOL(*)(id, SEL))objc_msgSend)(object, sel);
}

// Reads the full AirDrop state from the main queue.  Every property is probed
// with respondsToSelector: so the same code works on the older iPadOS 15
// Sharing layout and on the newer macOS 15 layout.
static BOOL CBADReadState(CBAirDropState *state)
{
    if (!state)
        return NO;
    memset(state, 0, sizeof *state);
    state->available = YES;
    state->wifi = YES;
    state->bluetooth = YES;
    if (!gAirDropDiscoveryClass)
        return NO;

    __block BOOL read = NO;
    BOOL ran = CBADRunOnMainSync(^{
        @try {
            if (!gAirDropDiscoveryController &&
                gAirDropDiscoveryClass)
                gAirDropDiscoveryController =
                    [[gAirDropDiscoveryClass alloc] init];
            id controller = gAirDropDiscoveryController;
            if (!controller)
                return;
            if (![controller respondsToSelector:CBADSel("discoverableMode")])
                return;
            state->mode = ((long long(*)(id, SEL))objc_msgSend)(
                controller, CBADSel("discoverableMode"));
            state->hasMode = YES;

            BOOL hasAvailable = NO;
            BOOL hasWifi = NO;
            BOOL hasBluetooth = NO;
            BOOL found = NO;
            BOOL value = CBADBoolValue(controller, "isAirDropAvailable",
                                       &found);
            if (found) {
                state->available = value;
                hasAvailable = YES;
            }
            value = CBADBoolValue(controller, "isWifiEnabled", &found);
            if (found) {
                state->wifi = value;
                hasWifi = YES;
            }
            value = CBADBoolValue(controller, "isBluetoothEnabled", &found);
            if (found) {
                state->bluetooth = value;
                hasBluetooth = YES;
            }

            if (!gAirDropWirelessSettings && gAirDropWirelessClass)
                gAirDropWirelessSettings =
                    [[gAirDropWirelessClass alloc] init];
            id wireless = gAirDropWirelessSettings;
            if (wireless) {
                if (!hasWifi) {
                    value = CBADBoolValue(wireless, "isWifiEnabled", &found);
                    if (found) {
                        state->wifi = value;
                        hasWifi = YES;
                    }
                }
                if (!hasBluetooth) {
                    value = CBADBoolValue(wireless, "isBluetoothEnabled",
                                          &found);
                    if (found) {
                        state->bluetooth = value;
                        hasBluetooth = YES;
                    }
                }
                if (!hasAvailable) {
                    BOOL hasRestricted = NO;
                    BOOL restricted = CBADBoolValue(
                        wireless, "isAirDropMDMRestricted", &hasRestricted);
                    BOOL hasAirplane = NO;
                    BOOL airplane = CBADBoolValue(
                        wireless, "isAirplaneModeEnabled", &hasAirplane);
                    if ((hasRestricted && restricted) ||
                        (hasAirplane && airplane))
                        state->available = NO;
                }
            }
            if (!hasAvailable) {
                // Historical AirDrop availability: both radios on and no
                // airplane mode.  With no radio information at all, stay
                // optimistic instead of hiding the tile.
                if (hasWifi && hasBluetooth)
                    state->available =
                        (state->wifi && state->bluetooth) ? YES : NO;
            }

            if (!gAirDropLoggedModeMapping &&
                [controller respondsToSelector:
                    CBADSel("discoverableModeToString:")]) {
                gAirDropLoggedModeMapping = YES;
                id text = ((id(*)(id, SEL, long long))objc_msgSend)(
                    controller, CBADSel("discoverableModeToString:"),
                    state->mode);
                if ([text isKindOfClass:NSString.class])
                    NSLog(@"[AirDropExt] discoverableMode %lld -> %@",
                          state->mode, text);
            }
            read = YES;
        } @catch (NSException *exception) {
            NSLog(@"[AirDropExt] state read threw %@: %@",
                  exception.name, exception.reason);
            read = NO;
        }
    }, 2.0);
    return ran && read;
}

static NSDictionary *CBADGet(void)
{
    CBADLoadSharing();
    if (!gAirDropDiscoveryClass)
        return CBADError(@"airdrop_unavailable");
    CBAirDropState state;
    if (!CBADReadState(&state) || !state.hasMode)
        return CBADError(@"airdrop_unavailable");
    return CBADStateReply(&state);
}

static NSDictionary *CBADSet(id rawMode)
{
    CBADLoadSharing();
    if (!gAirDropDiscoveryClass)
        return CBADError(@"airdrop_unavailable");
    long long requested = 0;
    if (!CBADModeFromValue(rawMode, &requested))
        return CBADError(@"airdrop_bad_discoverable");

    CBAirDropState before;
    BOOL hasBefore = CBADReadState(&before);
    if (hasBefore && before.hasMode && before.mode == requested)
        return CBADStateReply(&before);

    __block BOOL called = NO;
    BOOL ran = CBADRunOnMainSync(^{
        @try {
            if (!gAirDropDiscoveryController)
                gAirDropDiscoveryController =
                    [[gAirDropDiscoveryClass alloc] init];
            id controller = gAirDropDiscoveryController;
            if (!controller ||
                ![controller respondsToSelector:
                    CBADSel("setDiscoverableMode:")])
                return;
            ((void(*)(id, SEL, long long))objc_msgSend)(
                controller, CBADSel("setDiscoverableMode:"), requested);
            called = YES;
        } @catch (NSException *exception) {
            NSLog(@"[AirDropExt] setDiscoverableMode: threw %@: %@",
                  exception.name, exception.reason);
            called = NO;
        }
    }, 2.0);
    if (!ran || !called)
        return CBADError(@"airdrop_unavailable");

    // The underlying SFOperation updates the property asynchronously.  Poll
    // for up to two seconds (with the main queue free to run callbacks) and
    // answer with what the host actually reports.
    for (NSUInteger attempt = 0; attempt < 20; attempt++) {
        usleep(100 * 1000);
        CBAirDropState after;
        if (!CBADReadState(&after))
            break;
        if (after.hasMode && after.mode == requested)
            return CBADStateReply(&after);
    }
    return @{ @"error": @"airdrop_change_not_observed" };
}

NSDictionary *CBAirDropExtPerform(NSString *operation,
                                  NSDictionary *request)
{
    if (![operation isKindOfClass:NSString.class] || !operation.length)
        return nil;
    if ([operation isEqualToString:@"airdrop.get"])
        return CBADGet();
    if ([operation isEqualToString:@"airdrop.set"]) {
        id value = nil;
        if ([request isKindOfClass:NSDictionary.class])
            value = request[@"discoverable"] ?: request[@"mode"];
        return CBADSet(value);
    }
    return nil;
}
