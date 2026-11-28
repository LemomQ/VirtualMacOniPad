/*
 * nativecc module: AirDrop discoverability proxy (Control Center AirDrop tile).
 *
 * The guest Control Center tile and the System Settings "AirDrop & Handoff"
 * extension are Swift/ObjC clients of the private Sharing framework class
 * `SFAirDropDiscoveryController` (verified on this macOS 15.6.1 guest):
 *
 *   ControlCenter:  ControlCenterApp.AirDropController
 *                   -discoverableMode / -setDiscoverableMode:
 *                   delegate -discoveryControllerSettingsDidChange:
 *   AirDropHandoffExtension:
 *                   -discoverableMode / -setDiscoverableMode:
 *                   delegate -discoveryControllerSettingsDidChange:
 *                            -discoveryControllerLegacyModePropertiesDidChange:
 *                            -discoveryControllerVisibilityDidChange:
 *
 * Instead of changing the guest's virtual radio (which is meaningless inside
 * Virtual Mac), this module answers the same ObjC surface from the iPad host
 * through the control bridge:
 *
 *   airdrop.get                      -> {"discoverable":"off|contactsOnly|everyone",
 *                                       "available":bool,"wifi":bool,"bluetooth":bool}
 *   airdrop.set {"discoverable":...} -> same shape
 *
 * Everything is best-effort:
 *   - the source of truth is a shadow cache refreshed on a background queue
 *     (NCCModuleRequest is synchronous, so the swizzled methods never block
 *     the Control Center main thread);
 *   - when the daemon/host has not answered, every replacement calls the
 *     original Sharing implementation so the guest keeps its previous
 *     behaviour instead of breaking the UI;
 *   - the extension-injected copies install too (AirDropHandoffExtension), so
 *     the System Settings pane reports the same host state;
 *   - the delegate notification is replayed after a successful change so the
 *     tile redraws with the new host value.
 *
 * OUT OF SCOPE: AirDrop file transfer (SFAirDropBrowser / SFOperation) - this
 * module only reports and changes the discoverable-mode state.
 */

#import "../ncc_module_api.h"

#import <objc/runtime.h>
#import <objc/message.h>

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* Discoverable mode values, verified at runtime on this macOS build:
 *   SFAirDropDiscoveryController -discoverableModeToString:
 *     0 -> "Off"   1 -> "Contacts Only"   2 -> "Everyone"
 * The same private enum is used by iPadOS 15 Sharing. */
#define NCC_AD_MODE_OFF             0
#define NCC_AD_MODE_CONTACTS_ONLY   1
#define NCC_AD_MODE_EVERYONE        2

#define NCC_AD_REFRESH_STALE        3.0   /* seconds before a background poll */
#define NCC_AD_REFRESH_BACKOFF     10.0   /* daemon unavailable retry delay */

/* ------------------------------------------------------------------ */
/* Shadow state                                                        */
/* ------------------------------------------------------------------ */

static pthread_mutex_t g_ad_lock = PTHREAD_MUTEX_INITIALIZER;

static int g_ad_discovery_installed;
static int g_ad_wireless_installed;
static int g_ad_watch_registered;

static Class g_ad_discovery_class;
static Class g_ad_wireless_class;

static int g_ad_host_ready;       /* last airdrop.* round trip succeeded */
static int g_ad_state_known;      /* reply carried a usable state          */
static int g_ad_mode_known;       /* shadow discoverableMode is valid       */
static long long g_ad_mode;       /* shadow discoverableMode                */
static int g_ad_available = 1;
static int g_ad_wifi = 1;
static int g_ad_bluetooth = 1;
static double g_ad_last_refresh;
static int g_ad_refresh_inflight;
static int g_ad_absent_logged;    /* Sharing-not-loaded message is one-shot  */
static id g_ad_controller;        /* retained first controller (notifier)   */

/* Original implementations saved by the swizzles. */
typedef long long (*NCCAirDropModeGetIMP)(id, SEL);
typedef void (*NCCAirDropModeSetIMP)(id, SEL, long long);
typedef BOOL (*NCCAirDropBoolGetIMP)(id, SEL);

static NCCAirDropModeGetIMP g_ad_orig_mode_get;
static NCCAirDropModeSetIMP g_ad_orig_mode_set;
static NCCAirDropBoolGetIMP g_ad_orig_discovery_available;
static NCCAirDropBoolGetIMP g_ad_orig_discovery_wifi;
static NCCAirDropBoolGetIMP g_ad_orig_discovery_bluetooth;
static NCCAirDropBoolGetIMP g_ad_orig_wireless_wifi;
static NCCAirDropBoolGetIMP g_ad_orig_wireless_bluetooth;

/* ------------------------------------------------------------------ */
/* Mode names                                                          */
/* ------------------------------------------------------------------ */

static NSString *NCCAirDropModeName(long long mode)
{
    switch (mode) {
    case NCC_AD_MODE_OFF: return @"off";
    case NCC_AD_MODE_CONTACTS_ONLY: return @"contactsOnly";
    case NCC_AD_MODE_EVERYONE: return @"everyone";
    default: return nil;
    }
}

static BOOL NCCAirDropModeFromValue(id value, long long *mode)
{
    if (!value)
        return NO;
    if ([value isKindOfClass:[NSNumber class]]) {
        long long number = [(NSNumber *)value longLongValue];
        if (number < NCC_AD_MODE_OFF || number > NCC_AD_MODE_EVERYONE)
            return NO;
        if (mode) *mode = number;
        return YES;
    }
    if (![value isKindOfClass:[NSString class]])
        return NO;
    NSString *text = [[(NSString *)value stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    long long mapped = -1;
    if ([text isEqualToString:@"off"] || [text isEqualToString:@"disabled"])
        mapped = NCC_AD_MODE_OFF;
    else if ([text isEqualToString:@"contactsonly"] ||
             [text isEqualToString:@"contacts_only"] ||
             [text isEqualToString:@"contacts"])
        mapped = NCC_AD_MODE_CONTACTS_ONLY;
    else if ([text isEqualToString:@"everyone"] ||
             [text isEqualToString:@"all"])
        mapped = NCC_AD_MODE_EVERYONE;
    if (mapped < 0)
        return NO;
    if (mode) *mode = mapped;
    return YES;
}

static double NCCAirDropNow(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1000000000.0;
}

/* ------------------------------------------------------------------ */
/* Delegate notification                                               */
/* ------------------------------------------------------------------ */

/* Control Center and the AirDrop & Handoff extension implement these private
 * SFAirDropDiscoveryControllerDelegate callbacks.  Replaying the settings
 * callback after we change the shadow mode makes the tile refresh. */
static void NCCAirDropNotifySettingsChanged(id controller)
{
    if (!controller)
        return;
    SEL delegateSelector = sel_registerName("delegate");
    if (![controller respondsToSelector:delegateSelector])
        return;
    id delegate = ((id(*)(id, SEL))objc_msgSend)(controller, delegateSelector);
    if (!delegate)
        return;
    SEL settings = sel_registerName("discoveryControllerSettingsDidChange:");
    if ([delegate respondsToSelector:settings])
        ((void(*)(id, SEL, id))objc_msgSend)(delegate, settings, controller);
    SEL legacy =
        sel_registerName("discoveryControllerLegacyModePropertiesDidChange:");
    if ([delegate respondsToSelector:legacy])
        ((void(*)(id, SEL, id))objc_msgSend)(delegate, legacy, controller);
    NCCModuleLog(@"AirDrop: replayed settings delegate callback");
}

static void NCCAirDropScheduleSettingsNotification(id controller)
{
    if (!controller)
        return;
    if ([NSThread isMainThread]) {
        NCCAirDropNotifySettingsChanged(controller);
        return;
    }
    // The block retains the controller until it finishes.
    dispatch_async(dispatch_get_main_queue(), ^{
        NCCAirDropNotifySettingsChanged(controller);
    });
}

/* ------------------------------------------------------------------ */
/* Background refresh                                                  */
/* ------------------------------------------------------------------ */

static void NCCAirDropRefreshAsync(void)
{
    pthread_mutex_lock(&g_ad_lock);
    if (g_ad_refresh_inflight) {
        pthread_mutex_unlock(&g_ad_lock);
        return;
    }
    g_ad_refresh_inflight = 1;
    pthread_mutex_unlock(&g_ad_lock);

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op": @"airdrop.get" }, 2.0);
            long long mode = NCC_AD_MODE_OFF;
            long long observedMode = -1;
            BOOL hasMode = NCCAirDropModeFromValue(reply[@"discoverable"],
                                                  &observedMode);
            BOOL ok = [reply isKindOfClass:[NSDictionary class]] &&
                      !reply[@"error"] && hasMode;
            if (ok)
                mode = observedMode;
            BOOL available = YES;
            BOOL wifi = YES;
            BOOL bluetooth = YES;
            if (ok) {
                if ([reply[@"available"] isKindOfClass:[NSNumber class]])
                    available = [reply[@"available"] boolValue];
                if ([reply[@"wifi"] isKindOfClass:[NSNumber class]])
                    wifi = [reply[@"wifi"] boolValue];
                if ([reply[@"bluetooth"] isKindOfClass:[NSNumber class]])
                    bluetooth = [reply[@"bluetooth"] boolValue];
            }

            id controller = nil;
            int notify = 0;
            pthread_mutex_lock(&g_ad_lock);
            if (ok) {
                notify = !g_ad_mode_known || g_ad_mode != mode;
                g_ad_mode = mode;
                g_ad_mode_known = 1;
                g_ad_available = available ? 1 : 0;
                g_ad_wifi = wifi ? 1 : 0;
                g_ad_bluetooth = bluetooth ? 1 : 0;
                g_ad_state_known = 1;
                g_ad_host_ready = 1;
                g_ad_last_refresh = NCCAirDropNow();
                if (g_ad_controller)
                    controller = [g_ad_controller retain];
            } else {
                g_ad_host_ready = 0;
                g_ad_state_known = 0;
                g_ad_last_refresh = NCCAirDropNow();
            }
            g_ad_refresh_inflight = 0;
            pthread_mutex_unlock(&g_ad_lock);

            if (ok) {
                NCCModuleLog(@"AirDrop: host state discoverable=%lld "
                             @"available=%d wifi=%d bluetooth=%d",
                             mode, available ? 1 : 0, wifi ? 1 : 0,
                             bluetooth ? 1 : 0);
                if (notify)
                    NCCAirDropScheduleSettingsNotification(controller);
            } else {
                id error = [reply isKindOfClass:[NSDictionary class]]
                    ? reply[@"error"] : nil;
                NCCModuleLog(@"AirDrop: host poll failed (%@); using original",
                             [error isKindOfClass:[NSString class]]
                                 ? error : @"daemon unavailable");
            }
            [controller release];
        }
    });
}

/* ------------------------------------------------------------------ */
/* Swizzled methods                                                    */
/* ------------------------------------------------------------------ */

static BOOL NCCAirDropIsDiscoveryClass(id object)
{
    return g_ad_discovery_class &&
           [object isKindOfClass:g_ad_discovery_class];
}

static BOOL NCCAirDropIsWirelessClass(id object)
{
    return g_ad_wireless_class &&
           [object isKindOfClass:g_ad_wireless_class];
}

static NCCAirDropBoolGetIMP NCCAirDropOriginalBoolGet(id object, SEL selector)
{
    const char *name = sel_getName(selector);
    if (NCCAirDropIsDiscoveryClass(object)) {
        if (strcmp(name, "isAirDropAvailable") == 0)
            return g_ad_orig_discovery_available;
        if (strcmp(name, "isWifiEnabled") == 0)
            return g_ad_orig_discovery_wifi;
        if (strcmp(name, "isBluetoothEnabled") == 0)
            return g_ad_orig_discovery_bluetooth;
    } else if (NCCAirDropIsWirelessClass(object)) {
        if (strcmp(name, "isWifiEnabled") == 0)
            return g_ad_orig_wireless_wifi;
        if (strcmp(name, "isBluetoothEnabled") == 0)
            return g_ad_orig_wireless_bluetooth;
    }
    return NULL;
}

static long long NCCAirDropModeGetReplacement(id self, SEL selector)
{
    pthread_mutex_lock(&g_ad_lock);
    if (!g_ad_controller)
        g_ad_controller = [self retain];
    int ready = g_ad_host_ready;
    int known = g_ad_mode_known;
    long long mode = g_ad_mode;
    double last = g_ad_last_refresh;
    pthread_mutex_unlock(&g_ad_lock);

    double interval = ready ? NCC_AD_REFRESH_STALE : NCC_AD_REFRESH_BACKOFF;
    if (NCCAirDropNow() - last > interval)
        NCCAirDropRefreshAsync();

    // While the host has not answered, behave exactly like vanilla macOS.
    if (!ready) {
        if (g_ad_orig_mode_get)
            return g_ad_orig_mode_get(self, selector);
        return NCC_AD_MODE_OFF;
    }
    if (!known) {
        if (g_ad_orig_mode_get)
            return g_ad_orig_mode_get(self, selector);
        return NCC_AD_MODE_OFF;
    }
    return mode;
}

static void NCCAirDropModeSetReplacement(id self, SEL selector, long long mode)
{
    NSString *name = NCCAirDropModeName(mode);
    pthread_mutex_lock(&g_ad_lock);
    if (!g_ad_controller)
        g_ad_controller = [self retain];
    int ready = g_ad_host_ready;
    long long previous = g_ad_mode;
    int previousKnown = g_ad_mode_known;
    pthread_mutex_unlock(&g_ad_lock);

    if (!name || !ready) {
        NCCModuleLog(@"AirDrop: set %lld: host unavailable; calling original",
                     mode);
        if (g_ad_orig_mode_set)
            g_ad_orig_mode_set(self, selector, mode);
        return;
    }

    // Optimistic shadow so an immediate read-back (Control Center does one)
    // sees the requested value, then confirm with the host asynchronously.
    pthread_mutex_lock(&g_ad_lock);
    g_ad_mode = mode;
    g_ad_mode_known = 1;
    pthread_mutex_unlock(&g_ad_lock);
    NCCAirDropScheduleSettingsNotification(self);

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            NSDictionary *reply = NCCModuleRequest(
                @{ @"op": @"airdrop.set", @"discoverable": name }, 3.0);
            long long observed = -1;
            BOOL ok = [reply isKindOfClass:[NSDictionary class]] &&
                      !reply[@"error"] &&
                      NCCAirDropModeFromValue(reply[@"discoverable"],
                                             &observed);
            pthread_mutex_lock(&g_ad_lock);
            if (ok) {
                g_ad_mode = observed;
                g_ad_mode_known = 1;
                g_ad_host_ready = 1;
                g_ad_state_known = 1;
                if ([reply[@"available"] isKindOfClass:[NSNumber class]])
                    g_ad_available = [reply[@"available"] boolValue] ? 1 : 0;
                if ([reply[@"wifi"] isKindOfClass:[NSNumber class]])
                    g_ad_wifi = [reply[@"wifi"] boolValue] ? 1 : 0;
                if ([reply[@"bluetooth"] isKindOfClass:[NSNumber class]])
                    g_ad_bluetooth = [reply[@"bluetooth"] boolValue] ? 1 : 0;
                g_ad_last_refresh = NCCAirDropNow();
            } else {
                g_ad_mode = previous;
                g_ad_mode_known = previousKnown;
                g_ad_host_ready = 0;
                g_ad_state_known = 0;
                g_ad_last_refresh = NCCAirDropNow();
            }
            pthread_mutex_unlock(&g_ad_lock);

            if (ok) {
                NCCModuleLog(@"AirDrop: host set discoverable=%@ observed=%lld",
                             name, observed);
                NCCAirDropScheduleSettingsNotification(self);
                return;
            }
            id error = [reply isKindOfClass:[NSDictionary class]]
                ? reply[@"error"] : nil;
            NCCModuleLog(@"AirDrop: host set %@ failed (%@); calling original",
                         name,
                         [error isKindOfClass:[NSString class]]
                             ? error : @"daemon unavailable");
            if (!g_ad_orig_mode_set)
                return;
            if ([NSThread isMainThread])
                g_ad_orig_mode_set(self, selector, mode);
            else
                dispatch_async(dispatch_get_main_queue(), ^{
                    g_ad_orig_mode_set(self, selector, mode);
                });
        }
    });
}

static BOOL NCCAirDropBoolGetReplacement(id self, SEL selector)
{
    const char *name = sel_getName(selector);
    pthread_mutex_lock(&g_ad_lock);
    int ready = g_ad_host_ready;
    int stateKnown = g_ad_state_known;
    int available = g_ad_available;
    int wifi = g_ad_wifi;
    int bluetooth = g_ad_bluetooth;
    double last = g_ad_last_refresh;
    pthread_mutex_unlock(&g_ad_lock);

    if (NCCAirDropNow() - last >
        (ready ? NCC_AD_REFRESH_STALE : NCC_AD_REFRESH_BACKOFF))
        NCCAirDropRefreshAsync();

    if (ready && stateKnown) {
        if (strcmp(name, "isAirDropAvailable") == 0)
            return available ? YES : NO;
        if (strcmp(name, "isWifiEnabled") == 0)
            return wifi ? YES : NO;
        if (strcmp(name, "isBluetoothEnabled") == 0)
            return bluetooth ? YES : NO;
    }
    NCCAirDropBoolGetIMP original = NCCAirDropOriginalBoolGet(self, selector);
    if (original)
        return original(self, selector);
    return YES;
}

/* ------------------------------------------------------------------ */
/* Hook installation                                                   */
/* ------------------------------------------------------------------ */

static void NCCAirDropInstallIfNeeded(void);

static BOOL NCCAirDropSwizzle(Class cls, const char *selector,
                              IMP replacement, IMP *original)
{
    if (!cls || !selector)
        return NO;
    Method method = class_getInstanceMethod(cls, sel_registerName(selector));
    if (!method) {
        NCCModuleLog(@"AirDrop: -[%s %s] is absent; skipped",
                     class_getName(cls), selector);
        return NO;
    }
    IMP previous = method_setImplementation(method, replacement);
    if (original)
        *original = previous;
    NCCModuleLog(@"AirDrop: swizzled -[%s %s]",
                 class_getName(cls), selector);
    return YES;
}

static BOOL NCCAirDropProgramIsTarget(void)
{
    if (getenv("NATIVECC_FORCE"))
        return YES;
    const char *program = NCCModuleProgramName();
    return program &&
           (strcmp(program, "ControlCenter") == 0 ||
            strcmp(program, "AirDropHandoffExtension") == 0 ||
            strcmp(program, "System Settings") == 0 ||
            strcmp(program, "AirDrop") == 0);
}

static void NCCAirDropImageAdded(const struct mach_header *header,
                                 intptr_t slide)
{
    (void)header;
    (void)slide;
    if (!NCCModuleEligible())
        return;
    if (g_ad_discovery_installed && g_ad_wireless_installed)
        return;
    if (!NCCAirDropProgramIsTarget())
        return;
    NCCAirDropInstallIfNeeded();
}

static void NCCAirDropInstallIfNeeded(void)
{
    if (!NCCModuleEligible())
        return;
    if (!NCCAirDropProgramIsTarget())
        return;

    if (!g_ad_watch_registered) {
        g_ad_watch_registered = 1;
        _dyld_register_func_for_add_image(NCCAirDropImageAdded);
    }

    Class discovery = objc_getClass("SFAirDropDiscoveryController");
    Class wireless = objc_getClass("SFWirelessSettingsController");

    if (discovery && !g_ad_discovery_installed) {
        g_ad_discovery_class = discovery;
        NCCAirDropSwizzle(discovery, "discoverableMode",
                          (IMP)NCCAirDropModeGetReplacement,
                          (IMP *)&g_ad_orig_mode_get);
        NCCAirDropSwizzle(discovery, "setDiscoverableMode:",
                          (IMP)NCCAirDropModeSetReplacement,
                          (IMP *)&g_ad_orig_mode_set);
        // Older macOS/iPadOS Sharing builds expose the radio state directly on
        // the discovery controller; macOS 15 moved it to
        // SFWirelessSettingsController (both are handled).
        if (class_getInstanceMethod(discovery,
                sel_registerName("isAirDropAvailable")))
            NCCAirDropSwizzle(discovery, "isAirDropAvailable",
                              (IMP)NCCAirDropBoolGetReplacement,
                              (IMP *)&g_ad_orig_discovery_available);
        if (class_getInstanceMethod(discovery,
                sel_registerName("isWifiEnabled")))
            NCCAirDropSwizzle(discovery, "isWifiEnabled",
                              (IMP)NCCAirDropBoolGetReplacement,
                              (IMP *)&g_ad_orig_discovery_wifi);
        if (class_getInstanceMethod(discovery,
                sel_registerName("isBluetoothEnabled")))
            NCCAirDropSwizzle(discovery, "isBluetoothEnabled",
                              (IMP)NCCAirDropBoolGetReplacement,
                              (IMP *)&g_ad_orig_discovery_bluetooth);
        g_ad_discovery_installed = 1;
        NCCModuleLog(@"AirDrop: hooks installed in %s",
                     NCCModuleProgramName());
        NCCAirDropRefreshAsync();
    }

    if (wireless && !g_ad_wireless_installed) {
        g_ad_wireless_class = wireless;
        if (class_getInstanceMethod(wireless,
                sel_registerName("isWifiEnabled")))
            NCCAirDropSwizzle(wireless, "isWifiEnabled",
                              (IMP)NCCAirDropBoolGetReplacement,
                              (IMP *)&g_ad_orig_wireless_wifi);
        if (class_getInstanceMethod(wireless,
                sel_registerName("isBluetoothEnabled")))
            NCCAirDropSwizzle(wireless, "isBluetoothEnabled",
                              (IMP)NCCAirDropBoolGetReplacement,
                              (IMP *)&g_ad_orig_wireless_bluetooth);
        g_ad_wireless_installed = 1;
    }

    if (!discovery && !wireless && !g_ad_absent_logged) {
        g_ad_absent_logged = 1;
        NCCModuleLog(@"AirDrop: Sharing not loaded yet (prog=%s)",
                     NCCModuleProgramName());
    }
}

void NCCInstallAirDropHooks(void)
{
    if (!NCCModuleEligible())
        return;
    if (!NCCAirDropProgramIsTarget()) {
        NCCModuleLog(@"AirDrop: not a target process (prog=%s)",
                     NCCModuleProgramName());
        return;
    }
    NCCAirDropInstallIfNeeded();
}

void NCCAirDropSelfTest(void)
{
    pthread_mutex_lock(&g_ad_lock);
    int discoveryInstalled = g_ad_discovery_installed;
    int wirelessInstalled = g_ad_wireless_installed;
    int ready = g_ad_host_ready;
    int known = g_ad_mode_known;
    long long mode = g_ad_mode;
    int available = g_ad_available;
    int wifi = g_ad_wifi;
    int bluetooth = g_ad_bluetooth;
    pthread_mutex_unlock(&g_ad_lock);
    NCCModuleLog(@"AirDrop: self-test prog=%s discovery=%d wireless=%d "
                 @"hostReady=%d modeKnown=%d mode=%lld available=%d "
                 @"wifi=%d bluetooth=%d",
                 NCCModuleProgramName(), discoveryInstalled,
                 wirelessInstalled, ready, known, mode, available, wifi,
                 bluetooth);
}

/* Test-only: lets the harness compare the live method IMPs against the
 * installed replacement addresses without instantiating the private class. */
void *NCCAirDropTestHookAddress(const char *selector)
{
    if (!selector)
        return NULL;
    if (strcmp(selector, "discoverableMode") == 0)
        return (void *)(uintptr_t)&NCCAirDropModeGetReplacement;
    if (strcmp(selector, "setDiscoverableMode:") == 0)
        return (void *)(uintptr_t)&NCCAirDropModeSetReplacement;
    if (strcmp(selector, "isAirDropAvailable") == 0 ||
        strcmp(selector, "isWifiEnabled") == 0 ||
        strcmp(selector, "isBluetoothEnabled") == 0)
        return (void *)(uintptr_t)&NCCAirDropBoolGetReplacement;
    return NULL;
}
