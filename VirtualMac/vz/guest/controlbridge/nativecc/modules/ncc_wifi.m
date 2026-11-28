/*
 * nativecc module: Wi-Fi proxy (guest side).
 *
 * Makes the guest's own Wi-Fi UI (ControlCenter / ControlCenterHelper /
 * Wi-Fi.appex / System Settings) read and write the *iPad host's* Wi-Fi
 * through the existing control bridge:
 *
 *   guest UI process
 *     nativecc.dylib -> this module (ObjC swizzles, no interpose)
 *       unix socket {"op":"wifi.snapshot"}          -> host status
 *       unix socket {"op":"wifi.scan"}              -> host scan list
 *       unix socket {"op":"wifi.setPower","enabled":bool}
 *       unix socket {"op":"wifi.associate","ssid":…,"password":…,"security":…}
 *       unix socket {"op":"wifi.disassociate"}
 *       unix socket {"op":"wifi.known"}
 *     vmhostd -> vsock :9960 -> iPad host app (VZControlBridgeWiFiExt.m)
 *
 * Hooked surfaces (the fork's `native_wifi_adapter` set, verified against
 * macOS 15.6.1 on this guest):
 *   - CoreWiFi `CWFInterface`: activate, powerOn, isNetworkServiceEnabled,
 *     interfaceName(s), SSID/BSSID/RSSI/noise/channel/countryCode/securityType/
 *     capabilities, currentScanResult, supportedChannelsWithCountryCode:,
 *     performScanWithParameters:error:/reply:, setPower:error:,
 *     associateWithParameters:error:/reply:, disassociateWithReason:,
 *     knownNetworkProfilesWithProperties:, currentKnownNetworkProfile,
 *     startMonitoringEventType:error: / stopMonitoringEventType: /
 *     stopMonitoringAllEvents (used by /System/Library/ExtensionKit/
 *     Extensions/Wi-Fi.appex).
 *   - CoreWLAN `CWWiFiClient` / `CWInterface` / `CWNetwork` /
 *     `CWNetworkProfile` / `CWConfiguration` (used by ControlCenter and
 *     ControlCenterHelper).
 *   - CoreWLAN `CWWiFiUIProxyClient`, which is what
 *     ControlCenterHelper's Swift `WiFiHelper` instantiates
 *     (`[[CWWiFiUIProxyClient alloc] init]`) and drives through the ObjC
 *     delegate `didFindScanResults:` / `didUpdateUIState:previous:`.  Its
 *     XPC backend does not exist in this VM, so the proxy methods are served
 *     from the cached snapshot and the delegate callbacks are synthesised.
 *   - CoreWLANKit `CWDisplayedScanResult` / `CWTrimmedNetwork` objects are
 *     really constructible on 15.6.1, so the ControlCenter list is populated
 *     with real objects rather than only an NSDictionary.
 *
 * Threading / fallback rules
 *   - The main thread is never blocked: every daemon round-trip happens on
 *     this module's worker thread.  Reads answer from a cached snapshot that
 *     the worker refreshes every 2 s.  Writes are queued (bounded) and
 *     completed asynchronously; reply blocks are invoked on the main queue.
 *   - While no snapshot has ever been received (daemon/host unavailable) and
 *     for any selector that cannot be synthesised, the *original*
 *     implementation is called.  This keeps stock behaviour intact on a real
 *     Mac and in processes where the host bridge is unreachable.
 *   - Every private-class lookup is @try/@catch-free by construction: classes
 *     are fetched with objc_getClass()/dlopen() and every call site falls back
 *     when a class/method is missing.  ObjC exceptions from obscure CoreWLAN
 *     methods are not expected because the synthetic objects override the
 *     getters that could dereference their (empty) private ivars.
 *
 * Build: build.sh compiles this file together with nativecc.m and the other
 * modules into nativecc.dylib (arm64e, -fno-objc-arc, -fblocks).
 * Test: modules/test-ncc-wifi.py (mock unix-socket daemon; never touches the
 * live ControlCenter or the real Wi-Fi hardware).
 */

#import "../ncc_module_api.h"

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define NCC_WIFI_REFRESH_MS       2000   /* snapshot poll interval          */
#define NCC_WIFI_SNAPSHOT_TIMEOUT 3.0    /* one snapshot request timeout    */
/* The host may need to try several MobileWiFi power entry points before the
 * radio state changes, so the power switch gets a longer budget than the
 * 3 s snapshot. */
#define NCC_WIFI_POWER_TIMEOUT      5.0
#define NCC_WIFI_SCAN_TIMEOUT     7.0    /* host scan is bounded to ~5 s    */
#define NCC_WIFI_ASSOC_TIMEOUT   12.0    /* fresh scan + join on the host   */
#define NCC_WIFI_MAX_ACTIONS      8      /* bounded write queue             */
#define NCC_WIFI_MAX_NETWORKS    24      /* keep UI lists small             */
#define NCC_WIFI_WORKER_TICK_MS   250

/* Logging through the shared nativecc trace facility. */
#define WLOG(...) NCCModuleLog(@"[wifi] " __VA_ARGS__)

/* ------------------------------------------------------------------ */
/* Blocks runtime                                                      */
/* ------------------------------------------------------------------ */
/*
 * The dylib is built with -fno-objc-arc (MRC), so reply blocks passed by the
 * UI process must be copied explicitly.  libSystem exports the private
 * runtime functions even though <Block.h> is not in the public SDK.
 */
extern void *_Block_copy(const void *);
extern void _Block_release(const void *);
typedef const char *(*ncc_block_signature_fn)(const void *);
static ncc_block_signature_fn g_block_signature;

/* ------------------------------------------------------------------ */
/* Module state                                                        */
/* ------------------------------------------------------------------ */
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_cond = PTHREAD_COND_INITIALIZER;

static int g_eligible;          /* gate + relevant program name            */
static int g_forced;            /* NATIVECC_FORCE=1 (tests)                */
static int g_installed;         /* swizzles installed                      */
/* Re-entrancy guard for the swizzled CoreWLAN class methods. */
static __thread int g_class_call_depth;
static int g_worker_started;
static int g_stop;
static int g_ready;             /* at least one successful snapshot        */
static NSDictionary *g_snapshot;      /* retained, last wifi.snapshot reply */
static NSArray *g_scan_rows;          /* retained, last scan network dicts  */
static NSMutableDictionary *g_passwords;  /* ssid -> password (retained)    */
static int g_ui_state = -1;           /* synthesised CWWiFiUIState value   */
static int g_ui_state_off;
static int g_ui_state_on;
static int g_ui_state_connected;
static uint64_t g_snapshot_generation;
static int64_t g_next_refresh_ms;

/* Delegates are stored unretained (the UI owns them). */
static id g_ui_proxy;                 /* latest CWWiFiUIProxyClient (weak)   */
static id g_ui_delegate;              /* its delegate (weak)                 */
static id g_cw_client_delegate;       /* CWWiFiClient delegate (weak)        */
static char g_interface_name[64] = "en0";

static int64_t ncc_now_ms(void);
static void ncc_worker_wake(void);

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */
/* ------------------------------------------------------------------ */
static NSString *ncc_string(id object)
{
    if ([object isKindOfClass:NSString.class])
        return (NSString *)object;
    if ([object isKindOfClass:NSData.class]) {
        NSData *data = (NSData *)object;
        NSString *text = [[[NSString alloc] initWithData:data
                                                encoding:NSUTF8StringEncoding]
            autorelease];
        return text;
    }
    if ([object isKindOfClass:NSNumber.class])
        return [(NSNumber *)object stringValue];
    return nil;
}

static BOOL ncc_bool(id object, BOOL fallback)
{
    if ([object isKindOfClass:NSNumber.class])
        return [(NSNumber *)object boolValue];
    return fallback;
}

static long long ncc_ll(id object, long long fallback)
{
    if ([object isKindOfClass:NSNumber.class])
        return [(NSNumber *)object longLongValue];
    if ([object isKindOfClass:NSString.class])
        return [(NSString *)object longLongValue];
    return fallback;
}

static NSDictionary *ncc_dict(id object)
{
    return [object isKindOfClass:NSDictionary.class] ? (NSDictionary *)object : nil;
}

static NSArray *ncc_array(id object)
{
    return [object isKindOfClass:NSArray.class] ? (NSArray *)object : nil;
}

static NSDictionary *ncc_snapshot_retained(void)
{
    pthread_mutex_lock(&g_lock);
    NSDictionary *snapshot = g_snapshot ? [g_snapshot retain] : nil;
    pthread_mutex_unlock(&g_lock);
    return snapshot;
}

static BOOL ncc_ready(void)
{
    pthread_mutex_lock(&g_lock);
    BOOL ready = g_ready != 0;
    pthread_mutex_unlock(&g_lock);
    return ready;
}

static NSString *ncc_snapshot_ssid(void)
{
    NSDictionary *snapshot = ncc_snapshot_retained();
    if (!snapshot)
        return nil;
    NSString *ssid = ncc_string([snapshot objectForKey:@"ssid"]);
    if (!ssid.length) {
        NSDictionary *current = ncc_dict([snapshot objectForKey:@"current"]);
        ssid = ncc_string([current objectForKey:@"ssid"]);
    }
    [snapshot release];
    return ssid;
}

static NSDictionary *ncc_current_retained(void)
{
    NSDictionary *snapshot = ncc_snapshot_retained();
    if (!snapshot)
        return nil;
    NSDictionary *current = [ncc_dict([snapshot objectForKey:@"current"]) retain];
    [snapshot release];
    return current;
}

static NSArray *ncc_snapshot_networks_retained(void)
{
    pthread_mutex_lock(&g_lock);
    NSArray *rows = g_scan_rows ? [g_scan_rows retain] : nil;
    if (!rows && g_snapshot) {
        NSArray *networks = ncc_array([g_snapshot objectForKey:@"networks"]);
        if (networks)
            rows = [networks retain];
    }
    pthread_mutex_unlock(&g_lock);
    return rows;
}

static NSArray *ncc_known_retained(void)
{
    pthread_mutex_lock(&g_lock);
    NSArray *known = g_snapshot ? [ncc_array([g_snapshot objectForKey:@"known"]) retain] : nil;
    pthread_mutex_unlock(&g_lock);
    return known;
}

static BOOL ncc_snapshot_enabled(BOOL *known)
{
    NSDictionary *snapshot = ncc_snapshot_retained();
    if (!snapshot) {
        if (known) *known = NO;
        return NO;
    }
    id value = [snapshot objectForKey:@"enabled"];
    if (known) *known = [value isKindOfClass:NSNumber.class];
    BOOL enabled = ncc_bool(value, NO);
    [snapshot release];
    return enabled;
}

/* Convert a host security string into CoreWLAN `CWSecurity` and the boolean
 * predicates the UI uses for the lock badge. */
typedef struct {
    BOOL open;
    BOOL wep;
    BOOL wpa;
    BOOL wpa2;
    BOOL wpa3;
    BOOL eap;
    BOOL owe;
    NSInteger cw_security;      /* CoreWLAN CWSecurity enum                */
    unsigned long long cw_type; /* raw bit value where a bitmask is wanted */
} ncc_security_info;

static ncc_security_info ncc_security(NSString *security)
{
    ncc_security_info info;
    memset(&info, 0, sizeof info);
    NSString *text = [security lowercaseString] ?: @"";
    BOOL enterprise = [text rangeOfString:@"eap"].location != NSNotFound ||
                      [text rangeOfString:@"enterprise"].location != NSNotFound ||
                      [text rangeOfString:@"8021x"].location != NSNotFound;
    if (!text.length || [text isEqualToString:@"none"] ||
        [text isEqualToString:@"open"] || [text isEqualToString:@"nopass"]) {
        info.open = YES;
        info.cw_security = 0;   /* CWSecurityNone */
        return info;
    }
    if ([text rangeOfString:@"wep"].location != NSNotFound) {
        info.wep = YES;
        info.cw_security = 1;   /* CWSecurityWEP */
        return info;
    }
    if ([text rangeOfString:@"owe"].location != NSNotFound) {
        info.owe = YES;
        info.open = NO;
        info.cw_security = 4;   /* closest public value: WPA2 personal */
        return info;
    }
    if ([text rangeOfString:@"wpa3"].location != NSNotFound ||
        [text rangeOfString:@"sae"].location != NSNotFound) {
        info.wpa3 = YES;
        info.wpa = YES;
        info.cw_security = enterprise ? 12 : 11; /* WPA3Enterprise/Personal */
        return info;
    }
    if ([text rangeOfString:@"wpa2"].location != NSNotFound ||
        [text rangeOfString:@"rsn"].location != NSNotFound ||
        [text rangeOfString:@"psk"].location != NSNotFound) {
        info.wpa2 = YES;
        info.wpa = YES;
        info.cw_security = enterprise ? 9 : 4; /* WPA2Enterprise/Personal */
        return info;
    }
    if ([text rangeOfString:@"wpa"].location != NSNotFound) {
        info.wpa = YES;
        info.cw_security = enterprise ? 7 : 2; /* WPAEnterprise/Personal */
        return info;
    }
    if (enterprise) {
        info.eap = YES;
        info.cw_security = 10; /* CWSecurityEnterprise */
        return info;
    }
    /* Unknown but non-open: assume a modern personal network. */
    info.wpa2 = YES;
    info.wpa = YES;
    info.cw_security = 4;
    return info;
}

static NSString *ncc_security_label(NSDictionary *network)
{
    NSString *security = ncc_string([network objectForKey:@"security"]);
    if (!security.length) {
        /* Some hosts only send booleans. */
        if (ncc_bool([network objectForKey:@"open"], NO)) return @"open";
        if (ncc_bool([network objectForKey:@"wpa3"], NO)) return @"wpa3";
        if (ncc_bool([network objectForKey:@"wpa2"], NO)) return @"wpa2";
        if (ncc_bool([network objectForKey:@"wpa"], NO)) return @"wpa";
        if (ncc_bool([network objectForKey:@"wep"], NO)) return @"wep";
        if (ncc_bool([network objectForKey:@"eap"], NO)) return @"eap";
        return @"open";
    }
    return security;
}

/* ------------------------------------------------------------------ */
/* Action queue (worker thread performs every socket round-trip)       */
/* ------------------------------------------------------------------ */
typedef enum {
    NCC_ACT_SCAN = 1,
    NCC_ACT_SET_POWER,
    NCC_ACT_ASSOCIATE,
    NCC_ACT_DISASSOCIATE,
} ncc_action_kind;

typedef enum {
    NCC_BLK_NONE = 0,
    NCC_BLK_SCAN_REPLY,     /* void (^)(NSArray<CWFScanResult *> *, NSError *) */
    NCC_BLK_ASSOC_REPLY,    /* void (^)(BOOL/CWFScanResult *, NSError *)       */
    NCC_BLK_UI_SCAN,        /* internal: deliver to CWWiFiUIProxyClient        */
} ncc_block_kind;

typedef struct ncc_action {
    int kind;
    int block_kind;
    NSDictionary *request;      /* retained */
    void *block;                /* _Block_copy'd, or NULL */
    BOOL flag;                  /* setPower desired state / remember        */
    NSString *ssid;             /* retained */
    NSString *password;         /* retained */
    struct ncc_action *next;
} ncc_action;

static ncc_action *g_action_head;
static ncc_action *g_action_tail;
static int g_action_count;

static void ncc_action_free(ncc_action *action)
{
    if (!action)
        return;
    [action->request release];
    [action->ssid release];
    [action->password release];
    if (action->block)
        _Block_release(action->block);
    free(action);
}

static BOOL ncc_enqueue(ncc_action *action)
{
    if (!action)
        return NO;
    pthread_mutex_lock(&g_lock);
    if (!g_ready || g_stop || g_action_count >= NCC_WIFI_MAX_ACTIONS) {
        pthread_mutex_unlock(&g_lock);
        ncc_action_free(action);
        WLOG(@"action %d dropped (ready=%d count=%d)", action->kind,
             g_ready, g_action_count);
        return NO;
    }
    if (g_action_tail)
        g_action_tail->next = action;
    else
        g_action_head = action;
    g_action_tail = action;
    g_action_count++;
    pthread_mutex_unlock(&g_lock);
    ncc_worker_wake();
    return YES;
}

static ncc_action *ncc_dequeue_locked(void)
{
    ncc_action *action = g_action_head;
    if (!action)
        return NULL;
    g_action_head = action->next;
    if (!g_action_head)
        g_action_tail = NULL;
    action->next = NULL;
    g_action_count--;
    return action;
}

/* ------------------------------------------------------------------ */
/* Block signature helpers                                             */
/* ------------------------------------------------------------------ */
/*
 * CoreWiFi/CoreWLAN reply blocks have different shapes across releases
 * (`(BOOL, CWFScanResult *)`, `(CWFScanResult *, NSError *)`,
 * `(NSError *)`, …).  `_Block_signature()` reports the compile-time encoding
 * (e.g. "v24@?0B8@12" or "v24@?0@\"NSArray\"8@\"NSError\"16"), which is enough
 * to pick the right calling convention without hard-coding one release.
 */
static int ncc_block_args(void *block, char *types, char names[][80], int max_args)
{
    if (!block || !types || !names || max_args <= 0)
        return -1;
    if (!g_block_signature) {
        g_block_signature =
            (ncc_block_signature_fn)dlsym(RTLD_DEFAULT, "_Block_signature");
        if (!g_block_signature)
            return -1;
    }
    const char *sig = g_block_signature(block);
    if (!sig || !*sig)
        return -1;

    const char *p = sig;
    /* Return type: a single type char (the block ABI only allows v or an
     * object for these APIs, but skip a quoted class name if present). */
    if (p[0] == '@' && p[1] == '"') {
        p += 2;
        while (*p && *p != '"') p++;
        if (*p == '"') p++;
    } else if (*p) {
        p++;
    }
    while (*p >= '0' && *p <= '9') p++;
    if (p[0] != '@' || p[1] != '?')
        return -1;
    p += 2;
    while (*p >= '0' && *p <= '9') p++;

    int count = 0;
    while (*p && count < max_args) {
        char type = *p++;
        if (type == '^' || type == '*' || type == 'o' || type == 'r'
            || type == 'n' || type == 'N' || type == 'O' || type == 'R'
            || type == 'V') {
            /* qualifiers/pointers: take the following type char as the arg */
            if (*p) type = *p++;
        }
        char name[80] = {0};
        if (type == '@' && *p == '"') {
            p++;
            size_t n = 0;
            while (*p && *p != '"' && n + 1 < sizeof name)
                name[n++] = *p++;
            name[n] = '\0';
            if (*p == '"') p++;
        }
        types[count] = type;
        memcpy(names[count], name, sizeof name);
        count++;
        while (*p >= '0' && *p <= '9') p++;
        if (!*p)
            break;
    }
    return count;
}

static BOOL ncc_name_is_error(const char *name)
{
    return name && strstr(name, "Error") != NULL;
}

static void ncc_invoke_scan_block(void *block, NSArray *results, NSError *error)
{
    if (!block)
        return;
    char types[8] = {0};
    char names[8][80];
    memset(names, 0, sizeof names);
    int count = ncc_block_args(block, types, names, 8);
    if (count < 1) {
        /* Unknown block ABI: most CoreWiFi scan replies are (array, error);
         * extra arguments in registers are harmless for a 1-arg block. */
        ((void (^)(id, id))block)(results, error);
        return;
    }
    if (types[0] == '@' && count >= 2 && types[1] == '@') {
        if (ncc_name_is_error(names[0]))
            ((void (^)(id, id))block)(error, results);
        else
            ((void (^)(id, id))block)(results, error);
    } else if (types[0] == '@') {
        ((void (^)(id))block)(results);
    } else if (types[0] == 'B' && count >= 2) {
        if (ncc_name_is_error(names[1]))
            ((void (^)(BOOL, id))block)(results != nil, error);
        else
            ((void (^)(BOOL, id))block)(results != nil, results);
    } else if (types[0] == 'B') {
        ((void (^)(BOOL))block)(results != nil);
    } else {
        ((void (^)(id))block)(results);
    }
}

static void ncc_invoke_assoc_block(void *block, BOOL success, id result, NSError *error)
{
    if (!block)
        return;
    char types[8] = {0};
    char names[8][80];
    memset(names, 0, sizeof names);
    int count = ncc_block_args(block, types, names, 8);
    if (count < 1) {
        /* Assume (NSError *) — the observed macOS 15 associate reply. */
        ((void (^)(id))block)(success ? nil : error);
        return;
    }
    if (types[0] == 'B') {
        if (count >= 2 && types[1] == '@')
            ((void (^)(BOOL, id))block)(success, success ? result : error);
        else
            ((void (^)(BOOL))block)(success);
    } else if (types[0] == '@') {
        if (ncc_name_is_error(names[0])) {
            ((void (^)(id))block)(success ? nil : error);
        } else if (count >= 2 && types[1] == '@') {
            ((void (^)(id, id))block)(success ? result : nil,
                                      success ? nil : error);
        } else {
            ((void (^)(id))block)(success ? result : (id)error);
        }
    } else {
        ((void (^)(id))block)(success ? nil : error);
    }
}

/* ------------------------------------------------------------------ */
/* Synthetic private result objects                                    */
/* ------------------------------------------------------------------ */
/*
 * The real result classes (CWFScanResult, CWNetwork, CWNetworkProfile,
 * CWTrimmedNetwork, CWChannel) have opaque ivars but are ordinary objects.
 * We create dynamic subclasses that override only the getters the UI uses
 * and serve them from an associated NSDictionary.  This avoids relying on
 * undocumented init/scan-record internals while still producing objects that
 * pass `isKindOfClass:` checks (CWNetworkProfile passed to public APIs, etc.).
 */
static char kNCCWiFiNetDataKey;
static char kNCCWiFiDelegateKey;
static char kNCCWiFiUUIDMapKey;

static Class g_cwf_scan_result_class;      /* NCCWiFiScanResult : CWFScanResult */
static Class g_cwf_network_profile_class;  /* : CWFNetworkProfile               */
static Class g_cw_network_class;           /* : CWNetwork                       */
static Class g_cw_trimmed_network_class;   /* : CWTrimmedNetwork                */
static Class g_cw_channel_class;           /* : CWChannel                       */
static Class g_cw_interface_class;         /* : CWInterface (marker only)       */
static Class g_displayed_scan_result_class;

static id ncc_assoc(id object)
{
    return object ? objc_getAssociatedObject(object, &kNCCWiFiNetDataKey) : nil;
}

static NSDictionary *ncc_assoc_dict(id object)
{
    return ncc_dict(ncc_assoc(object));
}

static NSString *ncc_assoc_string(id object, NSString *key)
{
    return ncc_string([ncc_assoc_dict(object) objectForKey:key]);
}

static long long ncc_assoc_ll(id object, NSString *key)
{
    return ncc_ll([ncc_assoc_dict(object) objectForKey:key], 0);
}

static void ncc_assoc_set(id object, NSDictionary *data)
{
    if (!object)
        return;
    objc_setAssociatedObject(object, &kNCCWiFiNetDataKey, data,
                             OBJC_ASSOCIATION_RETAIN);
}

static Class ncc_make_subclass(Class base, const char *name)
{
    Class existing = objc_getClass(name);
    if (existing)
        return existing;
    if (!base)
        return Nil;
    Class cls = objc_allocateClassPair(base, name, 0);
    if (!cls)
        return Nil;
    objc_registerClassPair(cls);
    return cls;
}

static void ncc_add_override(Class cls, Class base, const char *selector, IMP imp)
{
    if (!cls || !selector || !imp)
        return;
    Method method = base ? class_getInstanceMethod(base, sel_registerName(selector)) : NULL;
    const char *types = method ? method_getTypeEncoding(method) : "";
    class_addMethod(cls, sel_registerName(selector), imp, types);
}

/* ---- CWFChannel helpers ---- */
static id ncc_make_cwf_channel(NSNumber *number, NSNumber *band, NSNumber *width)
{
    Class cls = objc_getClass("CWFChannel");
    if (!cls)
        return nil;
    SEL factory = sel_registerName("channelWithNumber:band:width:");
    if (![cls respondsToSelector:factory])
        return nil;
    unsigned long long channel = number ? (unsigned long long)number.longLongValue : 6;
    unsigned int band_value = band ? (unsigned int)band.unsignedIntValue : 2;
    int width_value = width ? width.intValue : 20;
    return ((id (*)(id, SEL, unsigned long long, unsigned int, int))objc_msgSend)(
        (id)cls, factory, channel, band_value, width_value);
}

static NSNumber *ncc_band_for_channel(long long channel, NSString *band_hint)
{
    NSString *hint = [band_hint lowercaseString] ?: @"";
    if ([hint rangeOfString:@"6g"].location != NSNotFound) return @3;
    if ([hint rangeOfString:@"5g"].location != NSNotFound) return @2;
    if ([hint rangeOfString:@"2g"].location != NSNotFound) return @1;
    if (channel >= 1 && channel <= 14) return @1;
    if (channel >= 32 && channel <= 177) return @2;
    if (channel >= 200) return @3;
    return @2;
}

/* ---- synthetic CWFScanResult ---- */
static id ncc_scan_SSID(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"ssid");
}
static id ncc_scan_networkName(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"ssid");
}
static id ncc_scan_BSSID(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"bssid");
}
static long long ncc_scan_RSSI(id self, SEL _cmd)
{
    return ncc_assoc_ll(self, @"rssi");
}
static long long ncc_scan_noise(id self, SEL _cmd)
{
    return ncc_assoc_ll(self, @"noise");
}
static id ncc_scan_channel(id self, SEL _cmd)
{
    NSDictionary *data = ncc_assoc_dict(self);
    NSNumber *number = data[@"channel"];
    NSNumber *band = data[@"band"];
    NSNumber *width = data[@"width"];
    return ncc_make_cwf_channel(number, band ?: ncc_band_for_channel(number.longLongValue, data[@"bandHint"]), width);
}
static id ncc_scan_countryCode(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"countryCode");
}
static BOOL ncc_scan_isOpen(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).open;
}
static BOOL ncc_scan_isWEP(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).wep;
}
static BOOL ncc_scan_isWPA(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).wpa;
}
static BOOL ncc_scan_isWPA2(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).wpa2;
}
static BOOL ncc_scan_isWPA3(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).wpa3;
}
static BOOL ncc_scan_isEAP(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).eap;
}
static BOOL ncc_scan_isOWE(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).owe;
}
static BOOL ncc_scan_no(id self, SEL _cmd)
{
    return NO;
}
static BOOL ncc_scan_yes(id self, SEL _cmd)
{
    return YES;
}
static int ncc_scan_int_zero(id self, SEL _cmd)
{
    return 0;
}
static unsigned long long ncc_scan_ull_zero(id self, SEL _cmd)
{
    return 0;
}
static id ncc_scan_nil(id self, SEL _cmd)
{
    return nil;
}
static id ncc_scan_empty_dict(id self, SEL _cmd)
{
    return @{};
}
static id ncc_scan_description(id self, SEL _cmd)
{
    return [NSString stringWithFormat:@"NCCWiFiScanResult(%@/%@)", ncc_assoc_string(self, @"ssid") ?: @"?",
            ncc_assoc_string(self, @"bssid") ?: @"?"];
}
static NSUInteger ncc_scan_hash(id self, SEL _cmd)
{
    return (NSUInteger)(ncc_assoc_string(self, @"ssid").hash ^ ncc_assoc_string(self, @"bssid").hash);
}
static BOOL ncc_scan_isEqual(id self, SEL _cmd, id other)
{
    if (other == self)
        return YES;
    if (!other || ![other isKindOfClass:g_cwf_scan_result_class])
        return NO;
    return [ncc_scan_SSID(self, _cmd) isEqualToString:ncc_scan_SSID(other, _cmd)] &&
           [ncc_scan_BSSID(self, _cmd) isEqualToString:ncc_scan_BSSID(other, _cmd)];
}

static Class ncc_build_cwf_scan_result_class(void)
{
    Class base = objc_getClass("CWFScanResult");
    Class cls = ncc_make_subclass(base, "NCCWiFiScanResult");
    if (!cls || !base)
        return Nil;
    ncc_add_override(cls, base, "SSID", (IMP)ncc_scan_SSID);
    ncc_add_override(cls, base, "networkName", (IMP)ncc_scan_networkName);
    ncc_add_override(cls, base, "displayName", (IMP)ncc_scan_networkName);
    ncc_add_override(cls, base, "BSSID", (IMP)ncc_scan_BSSID);
    ncc_add_override(cls, base, "RSSI", (IMP)ncc_scan_RSSI);
    ncc_add_override(cls, base, "noise", (IMP)ncc_scan_noise);
    ncc_add_override(cls, base, "channel", (IMP)ncc_scan_channel);
    ncc_add_override(cls, base, "countryCode", (IMP)ncc_scan_countryCode);
    ncc_add_override(cls, base, "isOpen", (IMP)ncc_scan_isOpen);
    ncc_add_override(cls, base, "isWEP", (IMP)ncc_scan_isWEP);
    ncc_add_override(cls, base, "isWPA", (IMP)ncc_scan_isWPA);
    ncc_add_override(cls, base, "isWPA2", (IMP)ncc_scan_isWPA2);
    ncc_add_override(cls, base, "isWPA3", (IMP)ncc_scan_isWPA3);
    ncc_add_override(cls, base, "isEAP", (IMP)ncc_scan_isEAP);
    ncc_add_override(cls, base, "isOWE", (IMP)ncc_scan_isOWE);
    ncc_add_override(cls, base, "isPSK", (IMP)ncc_scan_isWPA2);
    ncc_add_override(cls, base, "isPersonalHotspot", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isIBSS", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isAppleSWAP", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isAllowedInLockdownMode", (IMP)ncc_scan_yes);
    ncc_add_override(cls, base, "isAmbiguousNetworkName", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "supportedSecurityTypes", (IMP)ncc_scan_ull_zero);
    ncc_add_override(cls, base, "strongestSupportedSecurityType", (IMP)ncc_scan_ull_zero);
    ncc_add_override(cls, base, "weakestSupportedSecurityType", (IMP)ncc_scan_ull_zero);
    ncc_add_override(cls, base, "fastestSupportedPHYMode", (IMP)ncc_scan_int_zero);
    ncc_add_override(cls, base, "supportedPHYModes", (IMP)ncc_scan_int_zero);
    ncc_add_override(cls, base, "hasTKIPCipher", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "networkProfile", (IMP)ncc_scan_nil);
    ncc_add_override(cls, base, "matchingKnownNetworkProfile", (IMP)ncc_scan_nil);
    ncc_add_override(cls, base, "scanRecord", (IMP)ncc_scan_empty_dict);
    ncc_add_override(cls, base, "description", (IMP)ncc_scan_description);
    ncc_add_override(cls, base, "hash", (IMP)ncc_scan_hash);
    ncc_add_override(cls, base, "isEqual:", (IMP)ncc_scan_isEqual);
    return cls;
}

static id ncc_make_scan_result(NSDictionary *network)
{
    if (!g_cwf_scan_result_class || ![network isKindOfClass:NSDictionary.class])
        return nil;
    id object = [[g_cwf_scan_result_class alloc] init];
    ncc_assoc_set(object, network);
    return [object autorelease];
}

/* ---- synthetic CWNetwork ---- */
static id ncc_cwnet_ssid(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"ssid");
}
static id ncc_cwnet_ssidData(id self, SEL _cmd)
{
    NSString *ssid = ncc_assoc_string(self, @"ssid");
    return [ssid dataUsingEncoding:NSUTF8StringEncoding];
}
static id ncc_cwnet_bssid(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"bssid");
}
static id ncc_cwnet_bssidData(id self, SEL _cmd)
{
    NSString *bssid = ncc_assoc_string(self, @"bssid");
    if (!bssid.length)
        return nil;
    NSMutableData *data = [NSMutableData dataWithCapacity:6];
    NSArray *parts = [bssid componentsSeparatedByString:@":"];
    for (NSString *part in parts) {
        unsigned int value = 0;
        if ([[NSScanner scannerWithString:part] scanHexInt:&value])
            [data appendBytes:&value length:1];
    }
    return data.length == 6 ? data : nil;
}
static id ncc_cwnet_rssi(id self, SEL _cmd)
{
    return @(ncc_assoc_ll(self, @"rssi"));
}
static long long ncc_cwnet_rssiValue(id self, SEL _cmd)
{
    return ncc_assoc_ll(self, @"rssi");
}
static id ncc_cwnet_noise(id self, SEL _cmd)
{
    return @(ncc_assoc_ll(self, @"noise"));
}
static long long ncc_cwnet_noiseValue(id self, SEL _cmd)
{
    return ncc_assoc_ll(self, @"noise");
}
static long long ncc_cwnet_securityMode(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).cw_security;
}
static unsigned long long ncc_cwnet_securityType(id self, SEL _cmd)
{
    return (unsigned long long)ncc_security(ncc_assoc_string(self, @"security")).cw_security;
}
static long long ncc_cwnet_strongestSecurity(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).cw_security;
}
static BOOL ncc_cwnet_isOpen(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).open;
}
static id ncc_cwnet_channel(id self, SEL _cmd)
{
    return @(ncc_assoc_ll(self, @"channel"));
}
static id ncc_cwnet_wlanChannel(id self, SEL _cmd)
{
    if (!g_cw_channel_class)
        return nil;
    id object = [[g_cw_channel_class alloc] init];
    NSDictionary *data = ncc_assoc_dict(self);
    ncc_assoc_set(object, data ?: @{});
    return [object autorelease];
}
static BOOL ncc_cwnet_supportsSecurity(id self, SEL _cmd, long long security)
{
    return ncc_security(ncc_assoc_string(self, @"security")).cw_security == security;
}
static id ncc_cwnet_scanRecord(id self, SEL _cmd)
{
    NSDictionary *data = ncc_assoc_dict(self);
    if (!data)
        return @{};
    NSMutableDictionary *record = [NSMutableDictionary dictionary];
    NSString *ssid = data[@"ssid"];
    if (ssid.length)
        record[@"SSID"] = [ssid dataUsingEncoding:NSUTF8StringEncoding];
    if (data[@"bssid"])
        record[@"BSSID"] = data[@"bssid"];
    if (data[@"rssi"])
        record[@"RSSI"] = data[@"rssi"];
    if (data[@"channel"])
        record[@"CHANNEL"] = data[@"channel"];
    return record;
}
static id ncc_cwnet_description(id self, SEL _cmd)
{
    return [NSString stringWithFormat:@"NCCWiFiCWNetwork(%@/%@)",
            ncc_assoc_string(self, @"ssid") ?: @"?",
            ncc_assoc_string(self, @"bssid") ?: @"?"];
}
static NSUInteger ncc_cwnet_hash(id self, SEL _cmd)
{
    return (NSUInteger)(ncc_assoc_string(self, @"ssid").hash ^
                        ncc_assoc_string(self, @"bssid").hash);
}
static BOOL ncc_cwnet_isEqual(id self, SEL _cmd, id other)
{
    if (other == self)
        return YES;
    if (!other || ![other isKindOfClass:g_cw_network_class])
        return NO;
    return [ncc_cwnet_ssid(self, _cmd) isEqualToString:ncc_cwnet_ssid(other, _cmd)] &&
           [ncc_cwnet_bssid(self, _cmd) isEqualToString:ncc_cwnet_bssid(other, _cmd)];
}

static Class ncc_build_cw_network_class(void)
{
    Class base = objc_getClass("CWNetwork");
    Class cls = ncc_make_subclass(base, "NCCWiFiCWNetwork");
    if (!cls || !base)
        return Nil;
    ncc_add_override(cls, base, "ssid", (IMP)ncc_cwnet_ssid);
    ncc_add_override(cls, base, "ssidData", (IMP)ncc_cwnet_ssidData);
    ncc_add_override(cls, base, "bssid", (IMP)ncc_cwnet_bssid);
    ncc_add_override(cls, base, "bssidData", (IMP)ncc_cwnet_bssidData);
    ncc_add_override(cls, base, "rssi", (IMP)ncc_cwnet_rssi);
    ncc_add_override(cls, base, "rssiValue", (IMP)ncc_cwnet_rssiValue);
    ncc_add_override(cls, base, "aggregateRSSI", (IMP)ncc_cwnet_rssiValue);
    ncc_add_override(cls, base, "noise", (IMP)ncc_cwnet_noise);
    ncc_add_override(cls, base, "noiseMeasurement", (IMP)ncc_cwnet_noiseValue);
    ncc_add_override(cls, base, "securityMode", (IMP)ncc_cwnet_securityMode);
    ncc_add_override(cls, base, "securityType", (IMP)ncc_cwnet_securityType);
    ncc_add_override(cls, base, "strongestSupportedSecurity", (IMP)ncc_cwnet_strongestSecurity);
    ncc_add_override(cls, base, "isOpen", (IMP)ncc_cwnet_isOpen);
    ncc_add_override(cls, base, "channel", (IMP)ncc_cwnet_channel);
    ncc_add_override(cls, base, "wlanChannel", (IMP)ncc_cwnet_wlanChannel);
    ncc_add_override(cls, base, "supportsSecurity:", (IMP)ncc_cwnet_supportsSecurity);
    ncc_add_override(cls, base, "matchesKnownNetworkSecurity:", (IMP)ncc_cwnet_supportsSecurity);
    ncc_add_override(cls, base, "scanRecord", (IMP)ncc_cwnet_scanRecord);
    ncc_add_override(cls, base, "ibss", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isIBSS", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isPersonalHotspot", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isPasspoint", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "hasInternet", (IMP)ncc_scan_yes);
    ncc_add_override(cls, base, "fastestSupportedPHYMode", (IMP)ncc_scan_int_zero);
    ncc_add_override(cls, base, "description", (IMP)ncc_cwnet_description);
    ncc_add_override(cls, base, "hash", (IMP)ncc_cwnet_hash);
    ncc_add_override(cls, base, "isEqual:", (IMP)ncc_cwnet_isEqual);
    ncc_add_override(cls, base, "isEqualToNetwork:", (IMP)ncc_cwnet_isEqual);
    return cls;
}

static id ncc_make_cw_network(NSDictionary *network)
{
    if (!g_cw_network_class || ![network isKindOfClass:NSDictionary.class])
        return nil;
    id object = [[g_cw_network_class alloc] init];
    ncc_assoc_set(object, network);
    return [object autorelease];
}

static id ncc_make_cw_channel(NSDictionary *network)
{
    if (!g_cw_channel_class || ![network isKindOfClass:NSDictionary.class])
        return nil;
    id object = [[g_cw_channel_class alloc] init];
    ncc_assoc_set(object, network);
    return [object autorelease];
}

/* ---- synthetic CWFNetworkProfile ---- */
static id ncc_prof_SSID(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"ssid");
}
static id ncc_prof_networkName(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"ssid");
}
static id ncc_prof_identifier(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"ssid");
}
static BOOL ncc_prof_isOpen(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).open;
}
static BOOL ncc_prof_isWEP(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).wep;
}
static BOOL ncc_prof_isWPA(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).wpa;
}
static BOOL ncc_prof_isOWE(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).owe;
}
static BOOL ncc_prof_isEAP(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).eap;
}
static BOOL ncc_prof_isProfileBased(id self, SEL _cmd)
{
    return NO;
}
static unsigned long long ncc_prof_ull_zero(id self, SEL _cmd)
{
    return 0;
}
static long long ncc_prof_ll_zero(id self, SEL _cmd)
{
    return 0;
}
static void ncc_prof_set_bool(id self, SEL _cmd, BOOL value)
{
    NSMutableDictionary *data = [NSMutableDictionary dictionaryWithDictionary:
        ncc_assoc_dict(self) ?: @{}];
    NSString *key = [NSString stringWithUTF8String:sel_getName(_cmd)];
    data[key] = @(value);
    ncc_assoc_set(self, data);
}
static id ncc_prof_description(id self, SEL _cmd)
{
    return [NSString stringWithFormat:@"NCCWiFiNetworkProfile(%@)",
            ncc_assoc_string(self, @"ssid") ?: @"?"];
}

static Class ncc_build_cwf_network_profile_class(void)
{
    Class base = objc_getClass("CWFNetworkProfile");
    Class cls = ncc_make_subclass(base, "NCCWiFiNetworkProfile");
    if (!cls || !base)
        return Nil;
    ncc_add_override(cls, base, "SSID", (IMP)ncc_prof_SSID);
    ncc_add_override(cls, base, "networkName", (IMP)ncc_prof_networkName);
    ncc_add_override(cls, base, "identifier", (IMP)ncc_prof_identifier);
    ncc_add_override(cls, base, "isOpen", (IMP)ncc_prof_isOpen);
    ncc_add_override(cls, base, "isWEP", (IMP)ncc_prof_isWEP);
    ncc_add_override(cls, base, "isWPA", (IMP)ncc_prof_isWPA);
    ncc_add_override(cls, base, "isOWE", (IMP)ncc_prof_isOWE);
    ncc_add_override(cls, base, "isEAP", (IMP)ncc_prof_isEAP);
    ncc_add_override(cls, base, "isPersonalHotspot", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isCaptive", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isStandalone6G", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isSystemMode", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isProfileBased", (IMP)ncc_prof_isProfileBased);
    ncc_add_override(cls, base, "isPrivacyProxyEnabled", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "hiddenState", (IMP)ncc_prof_ll_zero);
    ncc_add_override(cls, base, "lowDataMode", (IMP)ncc_prof_ull_zero);
    ncc_add_override(cls, base, "supportedSecurityTypes", (IMP)ncc_prof_ull_zero);
    ncc_add_override(cls, base, "strongestSupportedSecurityType", (IMP)ncc_prof_ull_zero);
    ncc_add_override(cls, base, "weakestSupportedSecurityType", (IMP)ncc_prof_ull_zero);
    ncc_add_override(cls, base, "setAutoJoinDisabled:", (IMP)ncc_prof_set_bool);
    ncc_add_override(cls, base, "setHiddenState:", (IMP)ncc_prof_ll_zero);
    ncc_add_override(cls, base, "description", (IMP)ncc_prof_description);
    return cls;
}

static id ncc_make_cwf_profile(NSDictionary *network)
{
    if (!g_cwf_network_profile_class || ![network isKindOfClass:NSDictionary.class])
        return nil;
    id object = [[g_cwf_network_profile_class alloc] init];
    ncc_assoc_set(object, network);
    return [object autorelease];
}

/* ---- synthetic CWChannel ---- */
static long long ncc_chan_number(id self, SEL _cmd)
{
    return ncc_assoc_ll(self, @"channel");
}
static long long ncc_chan_band(id self, SEL _cmd)
{
    NSString *hint = ncc_assoc_string(self, @"bandHint");
    NSNumber *band = ncc_band_for_channel(ncc_chan_number(self, _cmd), hint);
    return (long long)band.integerValue; /* 1=2GHz, 2=5GHz, 3=6GHz */
}
static long long ncc_chan_width(id self, SEL _cmd)
{
    return ncc_assoc_ll(self, @"width") ?: 20;
}
static unsigned long long ncc_chan_flags(id self, SEL _cmd)
{
    return 0;
}
static id ncc_chan_info(id self, SEL _cmd)
{
    return ncc_assoc_dict(self) ?: @{};
}
static id ncc_chan_description(id self, SEL _cmd)
{
    return [NSString stringWithFormat:@"NCCWiFiCWChannel(%lld)", ncc_chan_number(self, _cmd)];
}

static Class ncc_build_cw_channel_class(void)
{
    Class base = objc_getClass("CWChannel");
    Class cls = ncc_make_subclass(base, "NCCWiFiCWChannel");
    if (!cls || !base)
        return Nil;
    ncc_add_override(cls, base, "channelNumber", (IMP)ncc_chan_number);
    ncc_add_override(cls, base, "channelBand", (IMP)ncc_chan_band);
    ncc_add_override(cls, base, "channelWidth", (IMP)ncc_chan_width);
    ncc_add_override(cls, base, "flags", (IMP)ncc_chan_flags);
    ncc_add_override(cls, base, "channelProperties", (IMP)ncc_chan_flags);
    ncc_add_override(cls, base, "info", (IMP)ncc_chan_info);
    ncc_add_override(cls, base, "description", (IMP)ncc_chan_description);
    return cls;
}

/* ---- synthetic CWTrimmedNetwork (CoreWLANKit list objects) ---- */
static id ncc_trim_ssid(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"ssid");
}
static id ncc_trim_ssidData(id self, SEL _cmd)
{
    NSString *ssid = ncc_assoc_string(self, @"ssid");
    return [ssid dataUsingEncoding:NSUTF8StringEncoding];
}
static id ncc_trim_bssid(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"bssid");
}
static long long ncc_trim_rssi(id self, SEL _cmd)
{
    return ncc_assoc_ll(self, @"rssi");
}
static long long ncc_trim_channelNumber(id self, SEL _cmd)
{
    return ncc_assoc_ll(self, @"channel");
}
static id ncc_trim_wlanChannel(id self, SEL _cmd)
{
    return ncc_cwnet_wlanChannel(self, _cmd);
}
static unsigned long long ncc_trim_securityType(id self, SEL _cmd)
{
    return (unsigned long long)ncc_security(ncc_assoc_string(self, @"security")).cw_security;
}
static BOOL ncc_trim_isOpen(id self, SEL _cmd)
{
    return ncc_security(ncc_assoc_string(self, @"security")).open;
}
static id ncc_trim_scanRecord(id self, SEL _cmd)
{
    return ncc_cwnet_scanRecord(self, _cmd);
}
static id ncc_trim_countryCode(id self, SEL _cmd)
{
    return ncc_assoc_string(self, @"countryCode");
}
static id ncc_trim_description(id self, SEL _cmd)
{
    return [NSString stringWithFormat:@"NCCWiFiTrimmedNetwork(%@)",
            ncc_assoc_string(self, @"ssid") ?: @"?"];
}
static NSUInteger ncc_trim_hash(id self, SEL _cmd)
{
    return (NSUInteger)(ncc_assoc_string(self, @"ssid").hash ^
                        ncc_assoc_string(self, @"bssid").hash);
}
static BOOL ncc_trim_isEqual(id self, SEL _cmd, id other)
{
    if (other == self)
        return YES;
    if (!other || ![other isKindOfClass:g_cw_trimmed_network_class])
        return NO;
    return [ncc_trim_ssid(self, _cmd) isEqualToString:ncc_trim_ssid(other, _cmd)] &&
           [ncc_trim_bssid(self, _cmd) isEqualToString:ncc_trim_bssid(other, _cmd)];
}

static Class ncc_build_cw_trimmed_network_class(void)
{
    Class base = objc_getClass("CWTrimmedNetwork");
    Class cls = ncc_make_subclass(base, "NCCWiFiTrimmedNetwork");
    if (!cls || !base)
        return Nil;
    ncc_add_override(cls, base, "ssid", (IMP)ncc_trim_ssid);
    ncc_add_override(cls, base, "ssidData", (IMP)ncc_trim_ssidData);
    ncc_add_override(cls, base, "bssid", (IMP)ncc_trim_bssid);
    ncc_add_override(cls, base, "rssiValue", (IMP)ncc_trim_rssi);
    ncc_add_override(cls, base, "noiseMeasurement", (IMP)ncc_trim_rssi);
    ncc_add_override(cls, base, "channelNumber", (IMP)ncc_trim_channelNumber);
    ncc_add_override(cls, base, "wlanChannel", (IMP)ncc_trim_wlanChannel);
    ncc_add_override(cls, base, "securityType", (IMP)ncc_trim_securityType);
    ncc_add_override(cls, base, "isOpen", (IMP)ncc_trim_isOpen);
    ncc_add_override(cls, base, "supportsSecurity:", (IMP)ncc_cwnet_supportsSecurity);
    ncc_add_override(cls, base, "matchesKnownNetworkSecurity:", (IMP)ncc_cwnet_supportsSecurity);
    ncc_add_override(cls, base, "isPersonalHotspot", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isPasspoint", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isP2P", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "ibss", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isSecureWACDevice", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isUnconfiguredAccessory", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isUnconfiguredAirPlayAccessory", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "isUnconfiguredBaseStation", (IMP)ncc_scan_no);
    ncc_add_override(cls, base, "scanRecord", (IMP)ncc_trim_scanRecord);
    ncc_add_override(cls, base, "countryCode", (IMP)ncc_trim_countryCode);
    ncc_add_override(cls, base, "physicalLayerMode", (IMP)ncc_prof_ull_zero);
    ncc_add_override(cls, base, "strongestSupportedSecurity", (IMP)ncc_prof_ll_zero);
    ncc_add_override(cls, base, "description", (IMP)ncc_trim_description);
    ncc_add_override(cls, base, "hash", (IMP)ncc_trim_hash);
    ncc_add_override(cls, base, "isEqual:", (IMP)ncc_trim_isEqual);
    ncc_add_override(cls, base, "isEqualToTrimmedNetwork:", (IMP)ncc_trim_isEqual);
    return cls;
}

static id ncc_make_trimmed_network(NSDictionary *network)
{
    if (!g_cw_trimmed_network_class || ![network isKindOfClass:NSDictionary.class])
        return nil;
    id object = [[g_cw_trimmed_network_class alloc] init];
    ncc_assoc_set(object, network);
    return object; /* caller owns */
}

/* ---- CoreWLAN CWNetworkProfile objects (real, for CWConfiguration) ---- */
static id ncc_make_cw_profile(NSDictionary *network)
{
    Class cls = objc_getClass("CWNetworkProfile");
    if (!cls || ![network isKindOfClass:NSDictionary.class])
        return nil;
    id profile = [[cls alloc] init];
    if (!profile)
        return nil;
    NSString *ssid = ncc_string([network objectForKey:@"ssid"]) ?: @"";
    SEL setSsidData = sel_registerName("setSsidData:");
    if ([profile respondsToSelector:setSsidData]) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            profile, setSsidData, [ssid dataUsingEncoding:NSUTF8StringEncoding]);
    }
    SEL setSecurity = sel_registerName("setSecurity:");
    if ([profile respondsToSelector:setSecurity]) {
        NSUInteger security =
            (NSUInteger)ncc_security(ncc_security_label(network)).cw_security;
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(profile, setSecurity,
                                                     (NSInteger)security);
    }
    return [profile autorelease];
}

/* ---- CWInterface marker subclass (no overrides needed: the base class ---- */
/* ---- methods are swizzled globally while the snapshot is fresh)      ---- */
static Class ncc_build_cw_interface_class(void)
{
    Class base = objc_getClass("CWInterface");
    if (!base)
        return Nil;
    return ncc_make_subclass(base, "NCCWiFiCWInterface");
}

static id ncc_make_cw_interface(void)
{
    if (!g_cw_interface_class)
        return nil;
    return [[[g_cw_interface_class alloc] init] autorelease];
}

/* ---- CWDisplayedScanResult list objects for CWWiFiUIProxyClient ---- */
static NSArray *ncc_build_displayed_results(NSArray *networks)
{
    if (!g_displayed_scan_result_class || !networks.count)
        return @[];
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:
        MIN(networks.count, (NSUInteger)NCC_WIFI_MAX_NETWORKS)];
    NSUInteger index = 0;
    for (id entry in networks) {
        if (![entry isKindOfClass:NSDictionary.class])
            continue;
        NSDictionary *network = (NSDictionary *)entry;
        NSString *ssid = ncc_string([network objectForKey:@"ssid"]) ?: @"";
        id trimmed = ncc_make_trimmed_network(network);
        id profile = ncc_make_cw_profile(network);
        SEL factory = sel_registerName("displayedScanResultWithDisplayName:groupTag:");
        id displayed = nil;
        if ([g_displayed_scan_result_class respondsToSelector:factory]) {
            displayed = ((id (*)(id, SEL, id, long long))objc_msgSend)(
                (id)g_displayed_scan_result_class, factory, ssid, (long long)index);
        }
        if (!displayed)
            break;
        SEL setNetwork = sel_registerName("setNetwork:");
        if (trimmed && [displayed respondsToSelector:setNetwork])
            ((void (*)(id, SEL, id))objc_msgSend)(displayed, setNetwork, trimmed);
        SEL setProfile = sel_registerName("setProfile:");
        if (profile && [displayed respondsToSelector:setProfile])
            ((void (*)(id, SEL, id))objc_msgSend)(displayed, setProfile, profile);
        [results addObject:displayed];
        [trimmed release];
        index++;
        if (index >= NCC_WIFI_MAX_NETWORKS)
            break;
    }
    return results;
}

/* ------------------------------------------------------------------ */
/* Snapshot state machine                                              */
/* ------------------------------------------------------------------ */
static int ncc_ui_state_locked(void)
{
    if (!g_ready || !g_snapshot)
        return g_ui_state_off;
    BOOL enabled = ncc_bool([g_snapshot objectForKey:@"enabled"], NO);
    if (!enabled)
        return g_ui_state_off;
    NSString *ssid = ncc_string([g_snapshot objectForKey:@"ssid"]);
    if (!ssid.length) {
        NSDictionary *current = ncc_dict([g_snapshot objectForKey:@"current"]);
        ssid = ncc_string([current objectForKey:@"ssid"]);
    }
    return ssid.length ? g_ui_state_connected : g_ui_state_on;
}

static int64_t ncc_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void ncc_worker_wake(void)
{
    pthread_cond_signal(&g_cond);
}

static void ncc_deliver_ui_state(int state, int previous);

static void ncc_apply_snapshot(NSDictionary *reply)
{
    if (![reply isKindOfClass:NSDictionary.class])
        return;
    BOOL valid = ([reply objectForKey:@"error"] == nil);
    NSString *ssid = nil;
    if (valid) {
        pthread_mutex_lock(&g_lock);
        NSDictionary *copy = [reply copy];
        [g_snapshot release];
        g_snapshot = copy;
        g_ready = 1;
        g_snapshot_generation++;
        NSArray *networks = ncc_array([reply objectForKey:@"networks"]);
        if (networks) {
            [g_scan_rows release];
            g_scan_rows = [networks retain];
        }
        NSString *name = ncc_string([reply objectForKey:@"interfaceName"]);
        if (name.length)
            snprintf(g_interface_name, sizeof g_interface_name, "%s", name.UTF8String);
        pthread_mutex_unlock(&g_lock);
        ssid = ncc_snapshot_ssid();
    } else {
        pthread_mutex_lock(&g_lock);
        g_ready = 0;
        pthread_mutex_unlock(&g_lock);
    }

    int previous;
    int current;
    pthread_mutex_lock(&g_lock);
    previous = g_ui_state;
    current = valid ? ncc_ui_state_locked() : g_ui_state_off;
    g_ui_state = current;
    pthread_mutex_unlock(&g_lock);

    if (valid && current != previous)
        ncc_deliver_ui_state(current, previous);
    (void)ssid;
}

static void ncc_apply_scan_reply(NSDictionary *reply)
{
    if (![reply isKindOfClass:NSDictionary.class])
        return;
    NSArray *networks = ncc_array([reply objectForKey:@"networks"]);
    if (!networks)
        return;
    pthread_mutex_lock(&g_lock);
    [g_scan_rows release];
    g_scan_rows = [networks retain];
    pthread_mutex_unlock(&g_lock);
}

static void ncc_remember_password(NSString *ssid, NSString *password)
{
    if (!ssid.length || !password)
        return;
    pthread_mutex_lock(&g_lock);
    if (!g_passwords)
        g_passwords = [[NSMutableDictionary alloc] init];
    [g_passwords setObject:password forKey:ssid];
    pthread_mutex_unlock(&g_lock);
}

static NSString *ncc_password_for_ssid(NSString *ssid)
{
    if (!ssid.length)
        return nil;
    pthread_mutex_lock(&g_lock);
    NSString *password = [[g_passwords objectForKey:ssid] retain];
    pthread_mutex_unlock(&g_lock);
    return [password autorelease];
}

/* ------------------------------------------------------------------ */
/* Delegate notifications                                              */
/* ------------------------------------------------------------------ */
static void ncc_deliver_ui_state(int state, int previous)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            id delegate = g_ui_delegate;
            SEL selector = sel_registerName("didUpdateUIState:previous:");
            if (delegate && [delegate respondsToSelector:selector]) {
                ((void (*)(id, SEL, unsigned long long,
                          unsigned long long))objc_msgSend)(
                    delegate, selector, (unsigned long long)state,
                    (unsigned long long)previous);
            }
            id clientDelegate = g_cw_client_delegate;
            char name[64];
            pthread_mutex_lock(&g_lock);
            memcpy(name, g_interface_name, sizeof name);
            pthread_mutex_unlock(&g_lock);
            NSString *interfaceName = [NSString stringWithUTF8String:name] ?: @"en0";
            SEL powerSel = sel_registerName(
                "powerStateDidChangeForWiFiInterfaceWithName:");
            if (clientDelegate && [clientDelegate respondsToSelector:powerSel])
                ((void (*)(id, SEL, id))objc_msgSend)(clientDelegate, powerSel,
                                                      interfaceName);
            SEL ssidSel = sel_registerName(
                "ssidDidChangeForWiFiInterfaceWithName:");
            if (clientDelegate && [clientDelegate respondsToSelector:ssidSel])
                ((void (*)(id, SEL, id))objc_msgSend)(clientDelegate, ssidSel,
                                                      interfaceName);
        }
    });
}

static void ncc_deliver_scan_results(NSArray *rows)
{
    /* Runs on the main thread. */
    NSArray *results = ncc_build_displayed_results(rows);
    id delegate = g_ui_delegate;
    SEL selector = sel_registerName("didFindScanResults:");
    if (delegate && [delegate respondsToSelector:selector])
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, selector, results);
}

/* ------------------------------------------------------------------ */
/* Worker thread                                                       */
/* ------------------------------------------------------------------ */
static NSMutableArray *ncc_make_scan_results(NSArray *rows)
{
    NSMutableArray *results = [NSMutableArray array];
    for (id entry in rows ?: @[]) {
        if (![entry isKindOfClass:NSDictionary.class])
            continue;
        id scan = ncc_make_scan_result(entry);
        if (scan)
            [results addObject:scan];
        if (results.count >= NCC_WIFI_MAX_NETWORKS)
            break;
    }
    return results;
}

static NSError *ncc_wifi_error_from_reply(NSDictionary *reply, NSString *fallback)
{
    NSString *code = ncc_string([reply objectForKey:@"error"]);
    return [NSError errorWithDomain:@"nativecc.wifi"
                               code:-1
                           userInfo:@{ NSLocalizedDescriptionKey:
                                           code.length ? code : fallback }];
}

/* Delivers a scan completion on the main queue.  `block` is an owned
 * _Block_copy'd reply block (may be NULL) and is released here exactly once. */
static void ncc_finish_scan(void *block, int block_kind,
                            NSArray *rows, NSError *error)
{
    void *ownedBlock = block;
    int kind = block_kind;
    NSArray *retainedRows = [rows retain];
    NSError *retainedError = [error retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (kind == NCC_BLK_UI_SCAN) {
                ncc_deliver_scan_results(retainedRows);
            } else if (kind == NCC_BLK_SCAN_REPLY && ownedBlock) {
                NSArray *results = ncc_make_scan_results(retainedRows);
                ncc_invoke_scan_block(ownedBlock, results, retainedError);
            }
            [retainedRows release];
            [retainedError release];
            if (ownedBlock)
                _Block_release(ownedBlock);
        }
    });
}

static void ncc_perform_scan_action(ncc_action *action)
{
    NSDictionary *reply = NCCModuleRequest(
        @{ @"op": @"wifi.scan" }, NCC_WIFI_SCAN_TIMEOUT);
    ncc_apply_scan_reply(reply);
    NSArray *rows = ncc_snapshot_networks_retained();
    NSError *error = nil;
    if (!reply || [reply objectForKey:@"error"])
        error = ncc_wifi_error_from_reply(reply, @"wifi_scan_failed");
    void *block = action->block;
    int kind = action->block_kind;
    action->block = NULL;
    if (kind == NCC_BLK_SCAN_REPLY || kind == NCC_BLK_UI_SCAN)
        ncc_finish_scan(block, kind, rows, error);
    else if (block)
        _Block_release(block);
    [rows release];
}

static void ncc_finish_associate(void *block, BOOL success, id result,
                                 NSError *error)
{
    void *ownedBlock = block;
    id retainedResult = [result retain];
    NSError *retainedError = [error retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (ownedBlock)
                ncc_invoke_assoc_block(ownedBlock, success, retainedResult,
                                       retainedError);
            [retainedResult release];
            [retainedError release];
            if (ownedBlock)
                _Block_release(ownedBlock);
        }
    });
}

static void ncc_perform_associate_action(ncc_action *action)
{
    NSMutableDictionary *request = [NSMutableDictionary dictionary];
    request[@"op"] = @"wifi.associate";
    if (action->ssid.length)
        request[@"ssid"] = action->ssid;
    if (action->password)
        request[@"password"] = action->password;
    request[@"remember"] = @(action->flag);
    NSDictionary *reply = NCCModuleRequest(request, NCC_WIFI_ASSOC_TIMEOUT);
    BOOL success = (reply != nil && [reply objectForKey:@"error"] == nil);
    if (success && ![reply objectForKey:@"ssid"] && action->ssid) {
        NSMutableDictionary *merged =
            [NSMutableDictionary dictionaryWithDictionary:reply ?: @{}];
        merged[@"ssid"] = action->ssid;
        reply = merged;
    }
    if (reply)
        ncc_apply_snapshot(reply);

    void *block = action->block;
    int blockKind = action->block_kind;
    action->block = NULL;
    if (blockKind == NCC_BLK_UI_SCAN) {
        /* The ControlCenter helper refreshes the list after a join. */
        NSArray *rows = ncc_snapshot_networks_retained();
        ncc_finish_scan(NULL, NCC_BLK_UI_SCAN, rows, nil);
        [rows release];
    } else if (block) {
        id result = nil;
        if (success && action->ssid) {
            NSMutableDictionary *network = [NSMutableDictionary dictionary];
            network[@"ssid"] = action->ssid;
            result = ncc_make_scan_result(network);
        }
        NSError *error = nil;
        if (!success)
            error = ncc_wifi_error_from_reply(reply, @"wifi_associate_failed");
        ncc_finish_associate(block, success, result, error);
    }
}

static void ncc_perform_action(ncc_action *action)
{
    switch (action->kind) {
    case NCC_ACT_SCAN:
        ncc_perform_scan_action(action);
        break;
    case NCC_ACT_SET_POWER: {
        NSDictionary *reply = NCCModuleRequest(
            @{ @"op": @"wifi.setPower", @"enabled": @(action->flag) },
            NCC_WIFI_POWER_TIMEOUT);
        if (reply)
            ncc_apply_snapshot(reply);
        break;
    }
    case NCC_ACT_ASSOCIATE:
        ncc_perform_associate_action(action);
        break;
    case NCC_ACT_DISASSOCIATE: {
        NSDictionary *reply = NCCModuleRequest(
            @{ @"op": @"wifi.disassociate" }, NCC_WIFI_SNAPSHOT_TIMEOUT);
        if (reply)
            ncc_apply_snapshot(reply);
        break;
    }
    default:
        break;
    }
    if (action->block) {
        _Block_release(action->block);
        action->block = NULL;
    }
}

static void *ncc_worker_main(void *context)
{
    (void)context;
    WLOG(@"worker started");
    for (;;) {
        @autoreleasepool {
            ncc_action *action = NULL;
            int stop;
            int64_t now;

            pthread_mutex_lock(&g_lock);
            if (g_stop) {
                pthread_mutex_unlock(&g_lock);
                break;
            }
            action = ncc_dequeue_locked();
            stop = g_stop;
            now = ncc_now_ms();
            int refresh_due = (!action && g_eligible && now >= g_next_refresh_ms);
            if (!action && !refresh_due) {
                struct timespec ts;
                clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_nsec += (long)NCC_WIFI_WORKER_TICK_MS * 1000000L;
                if (ts.tv_nsec >= 1000000000L) {
                    ts.tv_sec += 1;
                    ts.tv_nsec -= 1000000000L;
                }
                (void)pthread_cond_timedwait(&g_cond, &g_lock, &ts);
                action = ncc_dequeue_locked();
                now = ncc_now_ms();
                refresh_due = (!action && now >= g_next_refresh_ms);
            }
            pthread_mutex_unlock(&g_lock);
            if (stop)
                break;

            if (action) {
                ncc_perform_action(action);
                action->block = NULL;
                ncc_action_free(action);
                continue;
            }
            if (refresh_due) {
                pthread_mutex_lock(&g_lock);
                g_next_refresh_ms = ncc_now_ms() + NCC_WIFI_REFRESH_MS;
                pthread_mutex_unlock(&g_lock);
                NSDictionary *snapshot = NCCModuleRequest(
                    @{ @"op": @"wifi.snapshot" }, NCC_WIFI_SNAPSHOT_TIMEOUT);
                if (snapshot) {
                    ncc_apply_snapshot(snapshot);
                } else {
                    pthread_mutex_lock(&g_lock);
                    g_ready = 0;
                    pthread_mutex_unlock(&g_lock);
                }
            }
        }
    }
    WLOG(@"worker stopped");
    return NULL;
}

static void ncc_start_worker(void)
{
    pthread_mutex_lock(&g_lock);
    if (g_worker_started || !g_eligible) {
        pthread_mutex_unlock(&g_lock);
        return;
    }
    g_worker_started = 1;
    g_stop = 0;
    g_next_refresh_ms = ncc_now_ms() + 10;
    pthread_mutex_unlock(&g_lock);

    pthread_t thread;
    if (pthread_create(&thread, NULL, ncc_worker_main, NULL) != 0) {
        pthread_mutex_lock(&g_lock);
        g_worker_started = 0;
        pthread_mutex_unlock(&g_lock);
        WLOG(@"cannot start worker thread");
        return;
    }
    pthread_detach(thread);
}

/* ------------------------------------------------------------------ */
/* Swizzle helpers                                                     */
/* ------------------------------------------------------------------ */
static int g_swizzle_count;

static IMP ncc_hook_instance(Class cls, const char *selector, IMP replacement)
{
    if (!cls || !selector || !replacement)
        return NULL;
    SEL sel = sel_registerName(selector);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method)
        return NULL;
    /* Never patch an inherited implementation in place: that would affect the
     * superclass (and possibly every object in the process).  Add the override
     * to this class instead. */
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL direct = NO;
    if (methods) {
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) {
                direct = YES;
                break;
            }
        }
        free(methods);
    }
    const char *types = method_getTypeEncoding(method);
    if (direct) {
        IMP original = method_getImplementation(method);
        method_setImplementation(method, replacement);
        g_swizzle_count++;
        return original;
    }
    if (class_addMethod(cls, sel, replacement, types)) {
        g_swizzle_count++;
        return method_getImplementation(method);
    }
    return NULL;
}

static IMP ncc_hook_class_method(Class cls, const char *selector, IMP replacement)
{
    if (!cls || !selector || !replacement)
        return NULL;
    Class meta = object_getClass((id)cls);
    SEL sel = sel_registerName(selector);
    Method method = class_getClassMethod(cls, sel);
    if (!method)
        return NULL;
    IMP original = method_getImplementation(method);
    // Mirror ncc_hook_instance: never patch an *inherited* implementation in
    // place (that mutates the superclass's metaclass and, on CoreWLAN, feeds a
    // class-method re-entry loop).  Add the override to this metaclass.
    unsigned int count = 0;
    Method *methods = class_copyMethodList(meta, &count);
    BOOL direct = NO;
    if (methods) {
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) {
                direct = YES;
                break;
            }
        }
        free(methods);
    }
    if (direct) {
        method_setImplementation(method, replacement);
        g_swizzle_count++;
        return original;
    }
    if (class_addMethod(meta, sel, replacement, method_getTypeEncoding(method))) {
        g_swizzle_count++;
        return original;
    }
    return NULL;
}

/* ------------------------------------------------------------------ */
/* CWFInterface hooks                                                  */
/* ------------------------------------------------------------------ */
static IMP g_cwf_activate, g_cwf_power_on, g_cwf_service_enabled;
static IMP g_cwf_set_power, g_cwf_interface_names, g_cwf_interface_name;
static IMP g_cwf_ssid, g_cwf_bssid, g_cwf_rssi, g_cwf_noise, g_cwf_channel;
static IMP g_cwf_country_code, g_cwf_security_type, g_cwf_capabilities;
static IMP g_cwf_current_scan, g_cwf_supported_channels;
static IMP g_cwf_scan_error, g_cwf_scan_reply;
static IMP g_cwf_assoc_error, g_cwf_assoc_reply;
static IMP g_cwf_disassociate, g_cwf_known, g_cwf_current_profile;
static IMP g_cwf_start_monitor, g_cwf_stop_monitor, g_cwf_stop_all_monitor;
static IMP g_cwf_hardware_mac, g_cwf_mac, g_cwf_is_activated, g_cwf_network_name;

static void ncc_cwf_activate(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_activate)
            ((void (*)(id, SEL))g_cwf_activate)(self, _cmd);
        return;
    }
    WLOG(@"CWFInterface activate (proxied)");
}

static BOOL ncc_cwf_power_on(id self, SEL _cmd)
{
    BOOL known = NO;
    BOOL enabled = ncc_snapshot_enabled(&known);
    if (!known) {
        if (g_cwf_power_on)
            return ((BOOL (*)(id, SEL))g_cwf_power_on)(self, _cmd);
        return NO;
    }
    return enabled;
}

static BOOL ncc_cwf_service_enabled(id self, SEL _cmd)
{
    return ncc_cwf_power_on(self, _cmd);
}

static BOOL ncc_cwf_is_activated(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_is_activated)
            return ((BOOL (*)(id, SEL))g_cwf_is_activated)(self, _cmd);
        return NO;
    }
    return YES;
}

static BOOL ncc_cwf_set_power(id self, SEL _cmd, BOOL enabled, NSError **error)
{
    WLOG(@"[wifi] CWFInterface setPower:%d ready=%d", enabled, ncc_ready());
    if (!ncc_ready()) {
        if (g_cwf_set_power)
            return ((BOOL (*)(id, SEL, BOOL, NSError **))g_cwf_set_power)(
                self, _cmd, enabled, error);
        if (error) *error = nil;
        return NO;
    }
    WLOG(@"CWFInterface setPower:%d (proxied)", enabled);
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_SET_POWER;
        action->flag = enabled;
        action->request = [@{ @"op": @"wifi.setPower", @"enabled": @(enabled) } retain];
        ncc_enqueue(action);
    }
    if (error) *error = nil;
    return YES;
}

static id ncc_cwf_ssid(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_ssid)
            return ((id (*)(id, SEL))g_cwf_ssid)(self, _cmd);
        return nil;
    }
    return ncc_snapshot_ssid();
}

static id ncc_cwf_bssid(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_bssid)
            return ((id (*)(id, SEL))g_cwf_bssid)(self, _cmd);
        return nil;
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    NSString *bssid = nil;
    if (snapshot) {
        bssid = ncc_string([snapshot objectForKey:@"bssid"]);
        if (!bssid.length) {
            NSDictionary *current = ncc_dict([snapshot objectForKey:@"current"]);
            bssid = ncc_string([current objectForKey:@"bssid"]);
        }
        [snapshot release];
    }
    return bssid;
}

static long long ncc_cwf_rssi(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_rssi)
            return ((long long (*)(id, SEL))g_cwf_rssi)(self, _cmd);
        return 0;
    }
    NSDictionary *current = ncc_current_retained();
    long long rssi = ncc_ll([current objectForKey:@"rssi"], 0);
    [current release];
    return rssi;
}

static long long ncc_cwf_noise(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_noise)
            return ((long long (*)(id, SEL))g_cwf_noise)(self, _cmd);
        return 0;
    }
    NSDictionary *current = ncc_current_retained();
    long long noise = ncc_ll([current objectForKey:@"noise"], 0);
    [current release];
    return noise;
}

static id ncc_cwf_channel(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_channel)
            return ((id (*)(id, SEL))g_cwf_channel)(self, _cmd);
        return nil;
    }
    NSDictionary *current = ncc_current_retained();
    NSDictionary *network = current ?: @{};
    NSNumber *number = network[@"channel"];
    if (!number)
        return nil;
    NSString *hint = ncc_string(network[@"band"]);
    NSNumber *band = network[@"bandNumber"] ?:
        ncc_band_for_channel(number.longLongValue, hint);
    NSNumber *width = network[@"width"];
    id channel = ncc_make_cwf_channel(number, band, width);
    [current release];
    return channel;
}

static id ncc_cwf_country_code(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_country_code)
            return ((id (*)(id, SEL))g_cwf_country_code)(self, _cmd);
        return nil;
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    id code = [snapshot objectForKey:@"countryCode"];
    [snapshot release];
    return ncc_string(code);
}

static unsigned long long ncc_cwf_security_type(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_security_type)
            return ((unsigned long long (*)(id, SEL))g_cwf_security_type)(self, _cmd);
        return 0;
    }
    NSDictionary *current = ncc_current_retained();
    NSUInteger value = (NSUInteger)ncc_security(ncc_security_label(current)).cw_security;
    [current release];
    return (unsigned long long)value;
}

static id ncc_cwf_capabilities(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_capabilities)
            return ((id (*)(id, SEL))g_cwf_capabilities)(self, _cmd);
        return nil;
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    id value = [snapshot objectForKey:@"capabilities"];
    [snapshot release];
    if ([value isKindOfClass:NSNumber.class])
        return value;
    return @(0);
}

static id ncc_cwf_interface_names(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_interface_names)
            return ((id (*)(id, SEL))g_cwf_interface_names)(self, _cmd);
        return @[];
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    NSArray *names = ncc_array([snapshot objectForKey:@"interfaceNames"]);
    NSString *name = ncc_string([snapshot objectForKey:@"interfaceName"]);
    [snapshot release];
    if (names.count)
        return names;
    return @[ name.length ? name : @"en0" ];
}

static id ncc_cwf_interface_name(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_interface_name)
            return ((id (*)(id, SEL))g_cwf_interface_name)(self, _cmd);
        return nil;
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    NSString *name = ncc_string([snapshot objectForKey:@"interfaceName"]);
    [snapshot release];
    return name.length ? name : @"en0";
}

static id ncc_cwf_hardware_mac(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_hardware_mac)
            return ((id (*)(id, SEL))g_cwf_hardware_mac)(self, _cmd);
        return nil;
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    id mac = [snapshot objectForKey:@"macAddress"];
    [snapshot release];
    return ncc_string(mac);
}

static id ncc_cwf_mac(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_mac)
            return ((id (*)(id, SEL))g_cwf_mac)(self, _cmd);
        return nil;
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    id mac = [snapshot objectForKey:@"macAddress"];
    [snapshot release];
    return ncc_string(mac);
}

static id ncc_cwf_current_scan(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_current_scan)
            return ((id (*)(id, SEL))g_cwf_current_scan)(self, _cmd);
        return nil;
    }
    NSDictionary *current = ncc_current_retained();
    if (!current || !ncc_string(current[@"ssid"])) {
        [current release];
        return nil;
    }
    id result = ncc_make_scan_result(current);
    [current release];
    return result;
}

static id ncc_cwf_current_profile(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_current_profile)
            return ((id (*)(id, SEL))g_cwf_current_profile)(self, _cmd);
        return nil;
    }
    NSString *ssid = ncc_snapshot_ssid();
    if (!ssid.length)
        return nil;
    id profile = ncc_make_cwf_profile(@{ @"ssid": ssid });
    return profile;
}

static NSArray *ncc_channels_from_snapshot(void)
{
    NSMutableArray *channels = [NSMutableArray array];
    NSDictionary *snapshot = ncc_snapshot_retained();
    NSArray *supported = ncc_array([snapshot objectForKey:@"supportedChannels"]);
    if (supported.count) {
        for (id entry in supported) {
            if ([entry isKindOfClass:NSDictionary.class]) {
                NSDictionary *info = entry;
                id channel = ncc_make_cwf_channel(info[@"channel"], info[@"band"], info[@"width"]);
                if (channel)
                    [channels addObject:channel];
            } else if ([entry isKindOfClass:NSNumber.class]) {
                NSNumber *number = entry;
                id channel = ncc_make_cwf_channel(number, ncc_band_for_channel(number.longLongValue, nil), nil);
                if (channel)
                    [channels addObject:channel];
            }
        }
    } else {
        NSArray *networks = ncc_array([snapshot objectForKey:@"networks"]);
        for (id entry in networks) {
            if (![entry isKindOfClass:NSDictionary.class])
                continue;
            NSDictionary *network = entry;
            NSNumber *number = network[@"channel"];
            if (!number)
                continue;
            id channel = ncc_make_cwf_channel(number, ncc_band_for_channel(number.longLongValue, ncc_string(network[@"band"])), nil);
            if (channel)
                [channels addObject:channel];
        }
    }
    [snapshot release];
    return channels;
}

static id ncc_cwf_supported_channels(id self, SEL _cmd, id countryCode)
{
    if (!ncc_ready()) {
        if (g_cwf_supported_channels)
            return ((id (*)(id, SEL, id))g_cwf_supported_channels)(self, _cmd, countryCode);
        return @[];
    }
    return ncc_channels_from_snapshot();
}

static void ncc_cwf_scan_reply_method(id self, SEL _cmd, id parameters, id block)
{
    if (!ncc_ready()) {
        if (g_cwf_scan_reply)
            ((void (*)(id, SEL, id, id))g_cwf_scan_reply)(self, _cmd, parameters, block);
        return;
    }
    WLOG(@"CWFInterface performScanWithParameters:reply: (proxied)");
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_SCAN;
        action->block_kind = NCC_BLK_SCAN_REPLY;
        action->request = [@{ @"op": @"wifi.scan" } retain];
        action->block = block ? _Block_copy((const void *)block) : NULL;
        ncc_enqueue(action);
    }
}

static id ncc_cwf_scan_error_method(id self, SEL _cmd, id parameters, NSError **error)
{
    if (!ncc_ready()) {
        if (g_cwf_scan_error)
            return ((id (*)(id, SEL, id, NSError **))g_cwf_scan_error)(self, _cmd,
                                                                       parameters, error);
        if (error) *error = nil;
        return @[];
    }
    if (error) *error = nil;
    NSMutableArray *results = [NSMutableArray array];
    NSArray *rows = ncc_snapshot_networks_retained();
    for (id entry in rows) {
        if (![entry isKindOfClass:NSDictionary.class])
            continue;
        id scan = ncc_make_scan_result(entry);
        if (scan)
            [results addObject:scan];
    }
    [rows release];
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_SCAN;
        action->block_kind = NCC_BLK_NONE;
        action->request = [@{ @"op": @"wifi.scan" } retain];
        ncc_enqueue(action);
    }
    WLOG(@"CWFInterface performScanWithParameters:error: -> %lu cached results",
         (unsigned long)results.count);
    return results;
}

static BOOL ncc_params_extract(id parameters, NSString **ssid, NSString **password,
                               NSDictionary **network_out)
{
    if (ssid) *ssid = nil;
    if (password) *password = nil;
    if (network_out) *network_out = nil;
    if (!parameters)
        return NO;

    NSString *name = nil;
    NSString *bssid = nil;
    NSDictionary *network = nil;
    SEL getScanResult = sel_registerName("scanResult");
    SEL getKnown = sel_registerName("knownNetworkProfile");
    if ([parameters respondsToSelector:getScanResult]) {
        id scanResult = ((id (*)(id, SEL))objc_msgSend)(parameters, getScanResult);
        if (scanResult) {
            NSString *scanName = ncc_string([scanResult valueForKey:@"SSID"]);
            if (!scanName.length)
                scanName = ncc_string([scanResult valueForKey:@"networkName"]);
            id scanBssid = [scanResult valueForKey:@"BSSID"];
            name = scanName;
            bssid = ncc_string(scanBssid);
            network = @{ @"ssid": name ?: @"", @"bssid": bssid ?: @"" };
        }
    }
    if (!name.length && [parameters respondsToSelector:getKnown]) {
        id profile = ((id (*)(id, SEL))objc_msgSend)(parameters, getKnown);
        if (profile) {
            name = ncc_string([profile valueForKey:@"SSID"]);
            if (!name.length)
                name = ncc_string([profile valueForKey:@"networkName"]);
            if (!network && name.length)
                network = @{ @"ssid": name };
        }
    }
    SEL getPassword = sel_registerName("password");
    NSString *pass = nil;
    if ([parameters respondsToSelector:getPassword]) {
        id value = ((id (*)(id, SEL))objc_msgSend)(parameters, getPassword);
        pass = ncc_string(value);
    }
    if (ssid) *ssid = name;
    if (password) *password = pass;
    if (network_out) *network_out = network;
    return name.length > 0;
}

static BOOL ncc_cwf_assoc_error_method(id self, SEL _cmd, id parameters, NSError **error)
{
    if (!ncc_ready()) {
        if (g_cwf_assoc_error)
            return ((BOOL (*)(id, SEL, id, NSError **))g_cwf_assoc_error)(
                self, _cmd, parameters, error);
        if (error) *error = nil;
        return NO;
    }
    NSString *ssid = nil;
    NSString *password = nil;
    NSDictionary *network = nil;
    BOOL haveTarget = ncc_params_extract(parameters, &ssid, &password, &network);
    if (!haveTarget) {
        if (error) {
            *error = [NSError errorWithDomain:@"nativecc.wifi" code:-1
                                     userInfo:@{ NSLocalizedDescriptionKey:
                                                     @"wifi_bad_association_parameters" }];
        }
        return NO;
    }
    ncc_remember_password(ssid, password);
    WLOG(@"CWFInterface associateWithParameters:error: ssid=%@", ssid);
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_ASSOCIATE;
        action->block_kind = NCC_BLK_NONE;
        action->flag = YES;
        action->ssid = [ssid copy];
        action->password = [password copy];
        action->request = [@{ @"op": @"wifi.associate", @"ssid": ssid ?: @"",
                              @"password": password ?: @"",
                              @"remember": @YES } retain];
        ncc_enqueue(action);
    }
    if (error) *error = nil;
    return YES;
}

static void ncc_cwf_assoc_reply_method(id self, SEL _cmd, id parameters, id block)
{
    if (!ncc_ready()) {
        if (g_cwf_assoc_reply)
            ((void (*)(id, SEL, id, id))g_cwf_assoc_reply)(self, _cmd, parameters, block);
        return;
    }
    NSString *ssid = nil;
    NSString *password = nil;
    NSDictionary *network = nil;
    BOOL haveTarget = ncc_params_extract(parameters, &ssid, &password, &network);
    if (!haveTarget) {
        if (block)
            ((void (^)(id))block)(
                [NSError errorWithDomain:@"nativecc.wifi" code:-1
                                userInfo:@{ NSLocalizedDescriptionKey:
                                                @"wifi_bad_association_parameters" }]);
        return;
    }
    ncc_remember_password(ssid, password);
    WLOG(@"CWFInterface associateWithParameters:reply: ssid=%@", ssid);
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_ASSOCIATE;
        action->block_kind = NCC_BLK_ASSOC_REPLY;
        action->flag = YES;
        action->ssid = [ssid copy];
        action->password = [password copy];
        action->request = [@{ @"op": @"wifi.associate", @"ssid": ssid ?: @"",
                              @"password": password ?: @"",
                              @"remember": @YES } retain];
        action->block = block ? _Block_copy((const void *)block) : NULL;
        ncc_enqueue(action);
    }
}

static void ncc_cwf_disassociate(id self, SEL _cmd, long long reason)
{
    if (!ncc_ready()) {
        if (g_cwf_disassociate)
            ((void (*)(id, SEL, long long))g_cwf_disassociate)(self, _cmd, reason);
        return;
    }
    WLOG(@"CWFInterface disassociateWithReason:%lld (proxied)", reason);
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_DISASSOCIATE;
        action->block_kind = NCC_BLK_NONE;
        action->request = [@{ @"op": @"wifi.disassociate" } retain];
        ncc_enqueue(action);
    }
}

static id ncc_cwf_known(id self, SEL _cmd, id properties)
{
    if (!ncc_ready()) {
        if (g_cwf_known)
            return ((id (*)(id, SEL, id))g_cwf_known)(self, _cmd, properties);
        return @[];
    }
    NSArray *known = ncc_known_retained();
    if (!known.count) {
        [known release];
        known = ncc_snapshot_networks_retained();
    }
    NSMutableArray *profiles = [NSMutableArray array];
    for (id entry in known) {
        if (![entry isKindOfClass:NSDictionary.class])
            continue;
        id profile = ncc_make_cwf_profile(entry);
        if (profile)
            [profiles addObject:profile];
        if (profiles.count >= NCC_WIFI_MAX_NETWORKS)
            break;
    }
    [known release];
    return profiles;
}

static BOOL ncc_cwf_start_monitor(id self, SEL _cmd, long long eventType, NSError **error)
{
    if (!ncc_ready()) {
        if (g_cwf_start_monitor)
            return ((BOOL (*)(id, SEL, long long, NSError **))g_cwf_start_monitor)(
                self, _cmd, eventType, error);
        if (error) *error = nil;
        return NO;
    }
    if (error) *error = nil;
    return YES;
}

static void ncc_cwf_stop_monitor(id self, SEL _cmd, long long eventType)
{
    if (!ncc_ready()) {
        if (g_cwf_stop_monitor)
            ((void (*)(id, SEL, long long))g_cwf_stop_monitor)(self, _cmd, eventType);
        return;
    }
}

static void ncc_cwf_stop_all_monitor(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cwf_stop_all_monitor)
            ((void (*)(id, SEL))g_cwf_stop_all_monitor)(self, _cmd);
        return;
    }
}

static id ncc_cwf_network_name(id self, SEL _cmd)
{
    return ncc_cwf_ssid(self, _cmd);
}

/* ------------------------------------------------------------------ */
/* CoreWLAN CWInterface / CWWiFiClient hooks                           */
/* ------------------------------------------------------------------ */
static IMP g_cw_power, g_cw_power_on, g_cw_set_power;
static IMP g_cw_ssid, g_cw_ssid_data, g_cw_bssid, g_cw_bssid_data;
static IMP g_cw_name, g_cw_interface_name, g_cw_capabilities;
static IMP g_cw_security_type, g_cw_security, g_cw_rssi, g_cw_rssi_value;
static IMP g_cw_noise, g_cw_channel, g_cw_service_active, g_cw_net_available;
static IMP g_cw_configuration, g_cw_last_joined, g_cw_current_network;
static IMP g_cw_cached_scan, g_cw_scan_name, g_cw_scan_ssid, g_cw_scan_params;
static IMP g_cw_associate, g_cw_disassociate;
static IMP g_iface_class_interface, g_iface_class_names, g_iface_class_with_name;
static IMP g_client_interface, g_client_interfaces, g_client_interface_names;
static IMP g_client_interface_with_name, g_client_set_delegate, g_client_delegate;

static BOOL ncc_cw_power(id self, SEL _cmd)
{
    BOOL known = NO;
    BOOL enabled = ncc_snapshot_enabled(&known);
    if (!known) {
        if (g_cw_power)
            return ((BOOL (*)(id, SEL))g_cw_power)(self, _cmd);
        return NO;
    }
    return enabled;
}

static BOOL ncc_cw_power_on(id self, SEL _cmd)
{
    return ncc_cw_power(self, _cmd);
}

static BOOL ncc_cw_set_power(id self, SEL _cmd, BOOL enabled, NSError **error)
{
    WLOG(@"[wifi] CWInterface setPower:%d ready=%d", enabled, ncc_ready());
    if (!ncc_ready()) {
        if (g_cw_set_power)
            return ((BOOL (*)(id, SEL, BOOL, NSError **))g_cw_set_power)(
                self, _cmd, enabled, error);
        if (error) *error = nil;
        return NO;
    }
    WLOG(@"CWInterface setPower:%d (proxied)", enabled);
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_SET_POWER;
        action->flag = enabled;
        action->request = [@{ @"op": @"wifi.setPower", @"enabled": @(enabled) } retain];
        ncc_enqueue(action);
    }
    if (error) *error = nil;
    return YES;
}

static id ncc_cw_ssid(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_ssid)
            return ((id (*)(id, SEL))g_cw_ssid)(self, _cmd);
        return nil;
    }
    return ncc_snapshot_ssid();
}

static id ncc_cw_ssid_data(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_ssid_data)
            return ((id (*)(id, SEL))g_cw_ssid_data)(self, _cmd);
        return nil;
    }
    NSString *ssid = ncc_snapshot_ssid();
    return ssid.length ? [ssid dataUsingEncoding:NSUTF8StringEncoding] : nil;
}

static id ncc_cw_bssid(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_bssid)
            return ((id (*)(id, SEL))g_cw_bssid)(self, _cmd);
        return nil;
    }
    NSDictionary *current = ncc_current_retained();
    NSString *bssid = ncc_string([current objectForKey:@"bssid"]);
    [current release];
    if (!bssid.length) {
        NSDictionary *snapshot = ncc_snapshot_retained();
        bssid = ncc_string([snapshot objectForKey:@"bssid"]);
        [snapshot release];
    }
    return bssid;
}

static id ncc_cw_bssid_data(id self, SEL _cmd)
{
    NSString *bssid = ncc_cw_bssid(self, _cmd);
    if (!bssid.length)
        return nil;
    NSMutableData *data = [NSMutableData dataWithCapacity:6];
    for (NSString *part in [bssid componentsSeparatedByString:@":"]) {
        unsigned int value = 0;
        if ([[NSScanner scannerWithString:part] scanHexInt:&value])
            [data appendBytes:&value length:1];
    }
    return data.length == 6 ? data : nil;
}

static id ncc_cw_name(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_name)
            return ((id (*)(id, SEL))g_cw_name)(self, _cmd);
        return nil;
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    NSString *name = ncc_string([snapshot objectForKey:@"interfaceName"]);
    [snapshot release];
    return name.length ? name : @"en0";
}

static id ncc_cw_interface_name(id self, SEL _cmd)
{
    return ncc_cw_name(self, _cmd);
}

static id ncc_cw_capabilities(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_capabilities)
            return ((id (*)(id, SEL))g_cw_capabilities)(self, _cmd);
        return nil;
    }
    NSDictionary *snapshot = ncc_snapshot_retained();
    id value = [snapshot objectForKey:@"capabilities"];
    [snapshot release];
    if ([value isKindOfClass:NSNumber.class])
        return value;
    return @(0);
}

static unsigned long long ncc_cw_security_type(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_security_type)
            return ((unsigned long long (*)(id, SEL))g_cw_security_type)(self, _cmd);
        return 0;
    }
    NSDictionary *current = ncc_current_retained();
    unsigned long long value =
        (unsigned long long)ncc_security(ncc_security_label(current)).cw_security;
    [current release];
    return value;
}

static long long ncc_cw_security(id self, SEL _cmd)
{
    return (long long)ncc_cw_security_type(self, _cmd);
}

static id ncc_cw_rssi(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_rssi)
            return ((id (*)(id, SEL))g_cw_rssi)(self, _cmd);
        return nil;
    }
    NSDictionary *current = ncc_current_retained();
    id rssi = [current objectForKey:@"rssi"];
    [current release];
    return rssi ?: @(0);
}

static long long ncc_cw_rssi_value(id self, SEL _cmd)
{
    id value = ncc_cw_rssi(self, _cmd);
    return ncc_ll(value, 0);
}

static id ncc_cw_noise(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_noise)
            return ((id (*)(id, SEL))g_cw_noise)(self, _cmd);
        return nil;
    }
    NSDictionary *current = ncc_current_retained();
    id noise = [current objectForKey:@"noise"];
    [current release];
    return noise ?: @(0);
}

static id ncc_cw_channel(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_channel)
            return ((id (*)(id, SEL))g_cw_channel)(self, _cmd);
        return nil;
    }
    NSDictionary *current = ncc_current_retained();
    id value = ncc_make_cw_channel(current);
    [current release];
    return value;
}

static BOOL ncc_cw_bool_from_snapshot(id self, SEL _cmd, IMP original)
{
    BOOL known = NO;
    BOOL enabled = ncc_snapshot_enabled(&known);
    if (!known) {
        if (original)
            return ((BOOL (*)(id, SEL))original)(self, _cmd);
        return NO;
    }
    return enabled;
}

static BOOL ncc_cw_service_active(id self, SEL _cmd)
{
    return ncc_cw_bool_from_snapshot(self, _cmd, g_cw_service_active);
}

static BOOL ncc_cw_net_available(id self, SEL _cmd)
{
    return ncc_cw_bool_from_snapshot(self, _cmd, g_cw_net_available);
}

static NSArray *ncc_cw_scan_array(void)
{
    NSMutableArray *networks = [NSMutableArray array];
    NSArray *rows = ncc_snapshot_networks_retained();
    for (id entry in rows) {
        if (![entry isKindOfClass:NSDictionary.class])
            continue;
        id network = ncc_make_cw_network(entry);
        if (network)
            [networks addObject:network];
        if (networks.count >= NCC_WIFI_MAX_NETWORKS)
            break;
    }
    [rows release];
    return networks;
}

static id ncc_cw_cached_scan(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_cached_scan)
            return ((id (*)(id, SEL))g_cw_cached_scan)(self, _cmd);
        return @[];
    }
    return ncc_cw_scan_array();
}

static id ncc_cw_scan_name(id self, SEL _cmd, id name, NSError **error)
{
    if (!ncc_ready()) {
        if (g_cw_scan_name)
            return ((id (*)(id, SEL, id, NSError **))g_cw_scan_name)(self, _cmd, name, error);
        if (error) *error = nil;
        return @[];
    }
    if (error) *error = nil;
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_SCAN;
        action->block_kind = NCC_BLK_NONE;
        action->request = [@{ @"op": @"wifi.scan" } retain];
        ncc_enqueue(action);
    }
    return ncc_cw_scan_array();
}

static id ncc_cw_scan_ssid(id self, SEL _cmd, id ssidData, NSError **error)
{
    return ncc_cw_scan_name(self, _cmd, ssidData, error);
}

static id ncc_cw_scan_params(id self, SEL _cmd, id parameters, NSError **error)
{
    return ncc_cw_scan_name(self, _cmd, parameters, error);
}

static id ncc_cw_configuration(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_configuration)
            return ((id (*)(id, SEL))g_cw_configuration)(self, _cmd);
        return nil;
    }
    Class cls = objc_getClass("CWMutableConfiguration");
    if (!cls)
        return nil;
    id configuration = [[cls alloc] init];
    if (!configuration)
        return nil;
    NSMutableArray *profiles = [NSMutableArray array];
    NSArray *known = ncc_known_retained();
    if (!known.count) {
        [known release];
        known = ncc_snapshot_networks_retained();
    }
    for (id entry in known) {
        if (![entry isKindOfClass:NSDictionary.class])
            continue;
        id profile = ncc_make_cw_profile(entry);
        if (profile)
            [profiles addObject:profile];
        if (profiles.count >= NCC_WIFI_MAX_NETWORKS)
            break;
    }
    [known release];
    SEL setter = sel_registerName("setNetworkProfiles:");
    if ([configuration respondsToSelector:setter])
        ((void (*)(id, SEL, id))objc_msgSend)(configuration, setter, profiles);
    return [configuration autorelease];
}

static id ncc_cw_last_joined(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_last_joined)
            return ((id (*)(id, SEL))g_cw_last_joined)(self, _cmd);
        return nil;
    }
    NSString *ssid = ncc_snapshot_ssid();
    if (!ssid.length)
        return nil;
    NSDictionary *current = ncc_current_retained();
    NSDictionary *network = current ?: @{ @"ssid": ssid };
    if (!current)
        network = @{ @"ssid": ssid };
    id result = ncc_make_cw_network(network);
    [current release];
    return result;
}

static id ncc_cw_current_network(id self, SEL _cmd)
{
    return ncc_cw_last_joined(self, _cmd);
}

static BOOL ncc_cw_associate(id self, SEL _cmd, id network, NSString *password, NSError **error)
{
    if (!ncc_ready()) {
        if (g_cw_associate)
            return ((BOOL (*)(id, SEL, id, id, NSError **))g_cw_associate)(
                self, _cmd, network, password, error);
        if (error) *error = nil;
        return NO;
    }
    NSString *ssid = nil;
    if (network) {
        ssid = ncc_string([network valueForKey:@"ssid"]);
        if (!ssid.length)
            ssid = ncc_string([network valueForKey:@"SSID"]);
    }
    if (!ssid.length) {
        if (error) {
            *error = [NSError errorWithDomain:@"nativecc.wifi" code:-1
                                     userInfo:@{ NSLocalizedDescriptionKey:
                                                     @"wifi_associate_without_ssid" }];
        }
        return NO;
    }
    ncc_remember_password(ssid, password);
    WLOG(@"CWInterface associateToNetwork:password:error: ssid=%@", ssid);
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_ASSOCIATE;
        action->block_kind = NCC_BLK_NONE;
        action->flag = YES;
        action->ssid = [ssid copy];
        action->password = [password copy];
        action->request = [@{ @"op": @"wifi.associate", @"ssid": ssid,
                              @"password": password ?: @"", @"remember": @YES } retain];
        ncc_enqueue(action);
    }
    if (error) *error = nil;
    return YES;
}

static void ncc_cw_disassociate(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_cw_disassociate)
            ((void (*)(id, SEL))g_cw_disassociate)(self, _cmd);
        return;
    }
    WLOG(@"CWInterface disassociate (proxied)");
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_DISASSOCIATE;
        action->block_kind = NCC_BLK_NONE;
        action->request = [@{ @"op": @"wifi.disassociate" } retain];
        ncc_enqueue(action);
    }
}

/* class methods */
static id ncc_iface_class_interface(id self, SEL _cmd)
{
    // See ncc_iface_class_names: never call the stock implementation from a
    // swizzled CoreWLAN class method (it re-enters through CWWiFiClient).
    if (!ncc_ready() || g_class_call_depth > 1)
        return nil;
    if (g_cw_interface_class) {
        id interface = ncc_make_cw_interface();
        if (interface)
            return interface;
    }
    return nil;
}

static id ncc_iface_class_names(id self, SEL _cmd)
{
    // Never call the stock implementation here.  CoreWLAN's
    // +[CWInterface interfaceNames] reaches back into +[CWInterface
    // interfaceNames] through +[CWWiFiClient legacyWiFiClient] on this
    // macOS build, so calling the saved IMP from a swizzled class method
    // recurses until the stack guard fires (ControlCenter SIGBUS).
    if (!ncc_ready() || g_class_call_depth > 1)
        return @[];
    NSDictionary *snapshot = ncc_snapshot_retained();
    NSString *name = ncc_string([snapshot objectForKey:@"interfaceName"]);
    [snapshot release];
    return @[ name.length ? name : @"en0" ];
}

static id ncc_iface_class_with_name(id self, SEL _cmd, id name)
{
    if (!ncc_ready() || g_class_call_depth > 1)
        return nil;
    if (g_cw_interface_class) {
        id interface = ncc_make_cw_interface();
        if (interface)
            return interface;
    }
    return nil;
}

/* CWWiFiClient instance methods */
static id ncc_client_interface(id self, SEL _cmd)
{
    WLOG(@"[wifi] -[CWWiFiClient interface] ready=%d", ncc_ready());
    if (ncc_ready()) {
        id interface = ncc_make_cw_interface();
        if (interface)
            return interface;
    }
    if (g_client_interface)
        return ((id (*)(id, SEL))g_client_interface)(self, _cmd);
    return nil;
}

static id ncc_client_interfaces(id self, SEL _cmd)
{
    if (ncc_ready()) {
        id interface = ncc_make_cw_interface();
        return interface ? @[ interface ] : @[];
    }
    if (g_client_interfaces)
        return ((id (*)(id, SEL))g_client_interfaces)(self, _cmd);
    return @[];
}

static id ncc_client_interface_names(id self, SEL _cmd)
{
    return ncc_iface_class_names(self, _cmd);
}

static id ncc_client_interface_with_name(id self, SEL _cmd, id name)
{
    if (ncc_ready()) {
        id interface = ncc_make_cw_interface();
        if (interface)
            return interface;
    }
    if (g_client_interface_with_name)
        return ((id (*)(id, SEL, id))g_client_interface_with_name)(self, _cmd, name);
    return nil;
}

static void ncc_client_set_delegate(id self, SEL _cmd, id delegate)
{
    if (ncc_ready()) {
        g_cw_client_delegate = delegate;
        if (g_client_set_delegate)
            ((void (*)(id, SEL, id))g_client_set_delegate)(self, _cmd, delegate);
        return;
    }
    g_cw_client_delegate = nil;
    if (g_client_set_delegate)
        ((void (*)(id, SEL, id))g_client_set_delegate)(self, _cmd, delegate);
}

static id ncc_client_delegate(id self, SEL _cmd)
{
    if (g_cw_client_delegate)
        return g_cw_client_delegate;
    if (g_client_delegate)
        return ((id (*)(id, SEL))g_client_delegate)(self, _cmd);
    return nil;
}

/* ------------------------------------------------------------------ */
/* CWWiFiUIProxyClient hooks (ControlCenterHelper Wi-Fi list/join)     */
/* ------------------------------------------------------------------ */
static IMP g_ui_start_monitoring, g_ui_stop_monitoring;
static IMP g_ui_start_scanning, g_ui_stop_scanning;
static IMP g_ui_query_cached_scan, g_ui_query_state;
static IMP g_ui_set_delegate, g_ui_delegate_imp;
static IMP g_ui_join_scan_result, g_ui_show_join, g_ui_show_error;
static IMP g_ui_user_did_confirm, g_ui_user_did_join, g_ui_user_did_dismiss;
static IMP g_ui_set_keychain_password, g_ui_get_keychain_password;

static void ncc_ui_store_delegate(id proxy, id delegate)
{
    if (!proxy)
        return;
    objc_setAssociatedObject(proxy, &kNCCWiFiDelegateKey, delegate,
                             OBJC_ASSOCIATION_ASSIGN);
    g_ui_proxy = proxy;
    g_ui_delegate = delegate;
}

static id ncc_ui_delegate_for(id proxy)
{
    return proxy ? objc_getAssociatedObject(proxy, &kNCCWiFiDelegateKey) : nil;
}

static unsigned long long ncc_ui_state_value(void)
{
    pthread_mutex_lock(&g_lock);
    int state = g_ui_state;
    pthread_mutex_unlock(&g_lock);
    if (state < 0)
        return (unsigned long long)g_ui_state_off;
    return (unsigned long long)state;
}

static void ncc_ui_set_delegate(id self, SEL _cmd, id delegate)
{
    ncc_ui_store_delegate(self, delegate);
    if (g_ui_set_delegate)
        ((void (*)(id, SEL, id))g_ui_set_delegate)(self, _cmd, delegate);
}

static id ncc_ui_get_delegate(id self, SEL _cmd)
{
    id delegate = ncc_ui_delegate_for(self);
    if (delegate)
        return delegate;
    if (g_ui_delegate_imp)
        return ((id (*)(id, SEL))g_ui_delegate_imp)(self, _cmd);
    return nil;
}

static void ncc_ui_start_monitoring(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_ui_start_monitoring)
            ((void (*)(id, SEL))g_ui_start_monitoring)(self, _cmd);
        return;
    }
    WLOG(@"CWWiFiUIProxyClient startMonitoringEvents (proxied)");
    ncc_ui_store_delegate(self, ncc_ui_delegate_for(self));
    int state = (int)ncc_ui_state_value();
    ncc_deliver_ui_state(state, state);
    NSArray *rows = ncc_snapshot_networks_retained();
    NSArray *retained = [rows retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            ncc_deliver_scan_results(retained);
            [retained release];
        }
    });
    [rows release];
}

static void ncc_ui_stop_monitoring(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_ui_stop_monitoring)
            ((void (*)(id, SEL))g_ui_stop_monitoring)(self, _cmd);
    }
}

static void ncc_ui_start_scanning(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_ui_start_scanning)
            ((void (*)(id, SEL))g_ui_start_scanning)(self, _cmd);
        return;
    }
    WLOG(@"CWWiFiUIProxyClient startScanning (proxied)");
    ncc_ui_store_delegate(self, ncc_ui_delegate_for(self));
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_SCAN;
        action->block_kind = NCC_BLK_UI_SCAN;
        action->request = [@{ @"op": @"wifi.scan" } retain];
        ncc_enqueue(action);
    }
}

static void ncc_ui_stop_scanning(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_ui_stop_scanning)
            ((void (*)(id, SEL))g_ui_stop_scanning)(self, _cmd);
    }
}

static id ncc_ui_query_cached_scan(id self, SEL _cmd, NSError **error)
{
    if (!ncc_ready()) {
        if (g_ui_query_cached_scan)
            return ((id (*)(id, SEL, NSError **))g_ui_query_cached_scan)(self, _cmd, error);
        if (error) *error = nil;
        return @[];
    }
    if (error) *error = nil;
    NSArray *rows = ncc_snapshot_networks_retained();
    NSArray *results = ncc_build_displayed_results(rows);
    [rows release];
    WLOG(@"CWWiFiUIProxyClient queryCachedScanResults -> %lu",
         (unsigned long)results.count);
    return results;
}

static unsigned long long ncc_ui_query_state(id self, SEL _cmd)
{
    if (!ncc_ready()) {
        if (g_ui_query_state)
            return ((unsigned long long (*)(id, SEL))g_ui_query_state)(self, _cmd);
        return 0;
    }
    return ncc_ui_state_value();
}

static void ncc_ui_show_join(id self, SEL _cmd, id scanResult, id previousError,
                             id previousPassword, BOOL supportsSharing,
                             BOOL remember, id uuid)
{
    if (!ncc_ready()) {
        if (g_ui_show_join)
            ((void (*)(id, SEL, id, id, id, BOOL, BOOL, id))g_ui_show_join)(
                self, _cmd, scanResult, previousError, previousPassword,
                supportsSharing, remember, uuid);
        return;
    }
    WLOG(@"CWWiFiUIProxyClient showJoinUIWithScanResult uuid=%@", uuid);
    /* Remember which scan result the dialog belongs to so userDidConfirmJoin/
     * userDidJoin can map back to an SSID. */
    NSMutableDictionary *map = [NSMutableDictionary dictionaryWithDictionary:
        objc_getAssociatedObject(self, &kNCCWiFiUUIDMapKey) ?: @{}];
    if (uuid && scanResult)
        map[[uuid description] ?: @""] = scanResult;
    objc_setAssociatedObject(self, &kNCCWiFiUUIDMapKey, map,
                             OBJC_ASSOCIATION_RETAIN);
}

static void ncc_ui_show_error(id self, SEL _cmd, id scanResult, id uuid)
{
    WLOG(@"CWWiFiUIProxyClient showErrorUI uuid=%@", uuid);
}

static void ncc_ui_set_keychain_password(id self, SEL _cmd, NSString *ssid,
                                         NSString *password, NSError **error)
{
    if (!ncc_ready()) {
        if (g_ui_set_keychain_password)
            ((void (*)(id, SEL, id, id, NSError **))g_ui_set_keychain_password)(
                self, _cmd, ssid, password, error);
        return;
    }
    ncc_remember_password(ssid, password);
    WLOG(@"CWWiFiUIProxyClient setUserWiFiKeychainPassword ssid=%@", ssid);
    if (error) *error = nil;
}

static id ncc_ui_get_keychain_password(id self, SEL _cmd, NSString *ssid, NSError **error)
{
    if (!ncc_ready()) {
        if (g_ui_get_keychain_password)
            return ((id (*)(id, SEL, id, NSError **))g_ui_get_keychain_password)(
                self, _cmd, ssid, error);
        if (error) *error = nil;
        return @"";
    }
    if (error) *error = nil;
    NSString *password = ncc_password_for_ssid(ssid);
    return password ?: @"";
}

static void ncc_ui_join_dispatch(NSString *ssid, NSString *password, BOOL remember)
{
    if (!ssid.length)
        return;
    WLOG(@"CWWiFiUIProxyClient join -> wifi.associate ssid=%@", ssid);
    ncc_action *action = calloc(1, sizeof *action);
    if (action) {
        action->kind = NCC_ACT_ASSOCIATE;
        action->block_kind = NCC_BLK_NONE;
        action->flag = remember;
        action->ssid = [ssid copy];
        action->password = [password copy];
        action->request = [@{ @"op": @"wifi.associate", @"ssid": ssid,
                              @"password": password ?: @"",
                              @"remember": @(remember) } retain];
        ncc_enqueue(action);
    }
}

static NSString *ncc_ui_ssid_from_scan_result(id scanResult)
{
    if (!scanResult)
        return nil;
    id network = nil;
    SEL getNetwork = sel_registerName("network");
    if ([scanResult respondsToSelector:getNetwork])
        network = ((id (*)(id, SEL))objc_msgSend)(scanResult, getNetwork);
    id target = network ?: scanResult;
    NSString *ssid = ncc_string([target valueForKey:@"ssid"]);
    if (!ssid.length)
        ssid = ncc_string([target valueForKey:@"SSID"]);
    if (!ssid.length)
        ssid = ncc_string([target valueForKey:@"networkName"]);
    return ssid;
}

static BOOL ncc_ui_join_scan_result(id self, SEL _cmd, id scanResult, id configuration,
                                    id authorization, NSError **error)
{
    if (!ncc_ready()) {
        if (g_ui_join_scan_result)
            return ((BOOL (*)(id, SEL, id, id, id, NSError **))g_ui_join_scan_result)(
                self, _cmd, scanResult, configuration, authorization, error);
        if (error) *error = nil;
        return NO;
    }
    NSString *ssid = ncc_ui_ssid_from_scan_result(scanResult);
    NSString *password = ncc_password_for_ssid(ssid);
    ncc_ui_join_dispatch(ssid, password, YES);
    if (error) *error = nil;
    return YES;
}

static void ncc_ui_user_did_join(id self, SEL _cmd, id configuration, id uuid)
{
    if (!ncc_ready()) {
        if (g_ui_user_did_join)
            ((void (*)(id, SEL, id, id))g_ui_user_did_join)(self, _cmd, configuration, uuid);
        return;
    }
    NSString *ssid = nil;
    NSString *password = nil;
    SEL getProfiles = sel_registerName("networkProfiles");
    if (configuration && [configuration respondsToSelector:getProfiles]) {
        id profiles = ((id (*)(id, SEL))objc_msgSend)(configuration, getProfiles);
        if ([profiles isKindOfClass:NSArray.class] && [profiles count]) {
            id profile = [profiles objectAtIndex:0];
            ssid = ncc_string([profile valueForKey:@"ssid"]);
            if (!ssid.length)
                ssid = ncc_string([profile valueForKey:@"SSID"]);
        }
    }
    if (!ssid.length && uuid) {
        NSDictionary *map = objc_getAssociatedObject(self, &kNCCWiFiUUIDMapKey);
        ssid = ncc_ui_ssid_from_scan_result([map objectForKey:[uuid description] ?: @""]);
    }
    password = ncc_password_for_ssid(ssid);
    WLOG(@"CWWiFiUIProxyClient userDidJoinWithConfiguration ssid=%@ uuid=%@", ssid, uuid);
    ncc_ui_join_dispatch(ssid, password, YES);
    NSDictionary *map = objc_getAssociatedObject(self, &kNCCWiFiUUIDMapKey);
    if (uuid && [map isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *updated = [NSMutableDictionary dictionaryWithDictionary:map];
        [updated removeObjectForKey:[uuid description] ?: @""];
        objc_setAssociatedObject(self, &kNCCWiFiUUIDMapKey, updated,
                                 OBJC_ASSOCIATION_RETAIN);
    }
}

static void ncc_ui_user_did_confirm(id self, SEL _cmd, BOOL remember, id uuid)
{
    if (!ncc_ready()) {
        if (g_ui_user_did_confirm)
            ((void (*)(id, SEL, BOOL, id))g_ui_user_did_confirm)(self, _cmd, remember, uuid);
        return;
    }
    NSDictionary *map = objc_getAssociatedObject(self, &kNCCWiFiUUIDMapKey);
    id scanResult = [map objectForKey:[uuid description] ?: @""];
    NSString *ssid = ncc_ui_ssid_from_scan_result(scanResult);
    NSString *password = ncc_password_for_ssid(ssid);
    WLOG(@"CWWiFiUIProxyClient userDidConfirmJoin uuid=%@ ssid=%@", uuid, ssid);
    ncc_ui_join_dispatch(ssid, password, remember);
}

static void ncc_ui_user_did_dismiss(id self, SEL _cmd, id uuid)
{
    if (!ncc_ready()) {
        if (g_ui_user_did_dismiss)
            ((void (*)(id, SEL, id))g_ui_user_did_dismiss)(self, _cmd, uuid);
        return;
    }
    NSDictionary *map = objc_getAssociatedObject(self, &kNCCWiFiUUIDMapKey);
    if (uuid && [map isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *updated = [NSMutableDictionary dictionaryWithDictionary:map];
        [updated removeObjectForKey:[uuid description] ?: @""];
        objc_setAssociatedObject(self, &kNCCWiFiUUIDMapKey, updated,
                                 OBJC_ASSOCIATION_RETAIN);
    }
}

/* ------------------------------------------------------------------ */
/* Installation                                                        */
/* ------------------------------------------------------------------ */
/* Debug/bisect knob: NATIVECC_WIFI_SKIP bitmask
 *   1 = CoreWLAN class methods, 2 = CWWiFiClient instance, 4 = CWWiFiUIProxyClient,
 *   8 = CWInterface/CWNetwork instance, 16 = CWFInterface instance.
 * Default 0 (everything installed). */
static unsigned long ncc_skip_mask(void)
{
    const char *value = getenv("NATIVECC_WIFI_SKIP");
    if (!value || !*value)
        return 0;
    return strtoul(value, NULL, 0);
}

static int ncc_progname_relevant(void)
{
    const char *prog = NCCModuleProgramName();
    if (!prog || !*prog)
        return 0;
    static const char *const names[] = {
        "Wi-Fi", "ControlCenter", "ControlCenterHelper", "System Settings",
        "WiFiAgent", "ControlCenterUI", NULL
    };
    for (int i = 0; names[i]; i++) {
        if (strcmp(prog, names[i]) == 0)
            return 1;
    }
    return 0;
}

static void ncc_install_cwf_hooks(void)
{
    if (ncc_skip_mask() & 16)
        return;
    Class cls = objc_getClass("CWFInterface");
    if (!cls)
        return;
    g_cwf_activate = ncc_hook_instance(cls, "activate", (IMP)ncc_cwf_activate);
    g_cwf_power_on = ncc_hook_instance(cls, "powerOn", (IMP)ncc_cwf_power_on);
    g_cwf_service_enabled = ncc_hook_instance(cls, "isNetworkServiceEnabled",
                                              (IMP)ncc_cwf_service_enabled);
    g_cwf_is_activated = ncc_hook_instance(cls, "isActivated",
                                          (IMP)ncc_cwf_is_activated);
    g_cwf_set_power = ncc_hook_instance(cls, "setPower:error:",
                                        (IMP)ncc_cwf_set_power);
    g_cwf_interface_names = ncc_hook_instance(cls, "interfaceNames",
                                              (IMP)ncc_cwf_interface_names);
    g_cwf_interface_name = ncc_hook_instance(cls, "interfaceName",
                                             (IMP)ncc_cwf_interface_name);
    g_cwf_ssid = ncc_hook_instance(cls, "SSID", (IMP)ncc_cwf_ssid);
    g_cwf_network_name = ncc_hook_instance(cls, "networkName", (IMP)ncc_cwf_network_name);
    g_cwf_bssid = ncc_hook_instance(cls, "BSSID", (IMP)ncc_cwf_bssid);
    g_cwf_rssi = ncc_hook_instance(cls, "RSSI", (IMP)ncc_cwf_rssi);
    g_cwf_noise = ncc_hook_instance(cls, "noise", (IMP)ncc_cwf_noise);
    g_cwf_channel = ncc_hook_instance(cls, "channel", (IMP)ncc_cwf_channel);
    g_cwf_country_code = ncc_hook_instance(cls, "countryCode", (IMP)ncc_cwf_country_code);
    g_cwf_security_type = ncc_hook_instance(cls, "securityType",
                                            (IMP)ncc_cwf_security_type);
    g_cwf_capabilities = ncc_hook_instance(cls, "capabilities",
                                           (IMP)ncc_cwf_capabilities);
    g_cwf_hardware_mac = ncc_hook_instance(cls, "hardwareMACAddress",
                                           (IMP)ncc_cwf_hardware_mac);
    g_cwf_mac = ncc_hook_instance(cls, "MACAddress", (IMP)ncc_cwf_mac);
    g_cwf_current_scan = ncc_hook_instance(cls, "currentScanResult",
                                           (IMP)ncc_cwf_current_scan);
    g_cwf_current_profile = ncc_hook_instance(cls, "currentKnownNetworkProfile",
                                              (IMP)ncc_cwf_current_profile);
    g_cwf_supported_channels = ncc_hook_instance(
        cls, "supportedChannelsWithCountryCode:", (IMP)ncc_cwf_supported_channels);
    g_cwf_scan_reply = ncc_hook_instance(
        cls, "performScanWithParameters:reply:", (IMP)ncc_cwf_scan_reply_method);
    g_cwf_scan_error = ncc_hook_instance(
        cls, "performScanWithParameters:error:", (IMP)ncc_cwf_scan_error_method);
    g_cwf_assoc_reply = ncc_hook_instance(
        cls, "associateWithParameters:reply:", (IMP)ncc_cwf_assoc_reply_method);
    g_cwf_assoc_error = ncc_hook_instance(
        cls, "associateWithParameters:error:", (IMP)ncc_cwf_assoc_error_method);
    g_cwf_disassociate = ncc_hook_instance(
        cls, "disassociateWithReason:", (IMP)ncc_cwf_disassociate);
    g_cwf_known = ncc_hook_instance(
        cls, "knownNetworkProfilesWithProperties:", (IMP)ncc_cwf_known);
    g_cwf_start_monitor = ncc_hook_instance(
        cls, "startMonitoringEventType:error:", (IMP)ncc_cwf_start_monitor);
    g_cwf_stop_monitor = ncc_hook_instance(
        cls, "stopMonitoringEventType:", (IMP)ncc_cwf_stop_monitor);
    g_cwf_stop_all_monitor = ncc_hook_instance(
        cls, "stopMonitoringAllEvents", (IMP)ncc_cwf_stop_all_monitor);
}

static void ncc_install_corewlan_hooks(void)
{
    unsigned long skip = ncc_skip_mask();
    Class iface = objc_getClass("CWInterface");
    if (iface && !(skip & 8)) {
        g_cw_power = ncc_hook_instance(iface, "power", (IMP)ncc_cw_power);
        g_cw_power_on = ncc_hook_instance(iface, "powerOn", (IMP)ncc_cw_power_on);
        g_cw_set_power = ncc_hook_instance(iface, "setPower:error:",
                                           (IMP)ncc_cw_set_power);
        g_cw_ssid = ncc_hook_instance(iface, "ssid", (IMP)ncc_cw_ssid);
        g_cw_ssid_data = ncc_hook_instance(iface, "ssidData", (IMP)ncc_cw_ssid_data);
        g_cw_bssid = ncc_hook_instance(iface, "bssid", (IMP)ncc_cw_bssid);
        g_cw_bssid_data = ncc_hook_instance(iface, "bssidData",
                                            (IMP)ncc_cw_bssid_data);
        g_cw_name = ncc_hook_instance(iface, "name", (IMP)ncc_cw_name);
        g_cw_interface_name = ncc_hook_instance(iface, "interfaceName",
                                                (IMP)ncc_cw_interface_name);
        g_cw_capabilities = ncc_hook_instance(iface, "capabilities",
                                              (IMP)ncc_cw_capabilities);
        g_cw_security_type = ncc_hook_instance(iface, "securityType",
                                               (IMP)ncc_cw_security_type);
        g_cw_security = ncc_hook_instance(iface, "security", (IMP)ncc_cw_security);
        g_cw_rssi = ncc_hook_instance(iface, "rssi", (IMP)ncc_cw_rssi);
        g_cw_rssi_value = ncc_hook_instance(iface, "rssiValue",
                                            (IMP)ncc_cw_rssi_value);
        g_cw_noise = ncc_hook_instance(iface, "noise", (IMP)ncc_cw_noise);
        g_cw_channel = ncc_hook_instance(iface, "channel", (IMP)ncc_cw_channel);
        g_cw_service_active = ncc_hook_instance(iface, "serviceActive",
                                                (IMP)ncc_cw_service_active);
        g_cw_net_available = ncc_hook_instance(iface, "networkInterfaceAvailable",
                                               (IMP)ncc_cw_net_available);
        g_cw_configuration = ncc_hook_instance(iface, "configuration",
                                               (IMP)ncc_cw_configuration);
        g_cw_last_joined = ncc_hook_instance(iface, "lastNetworkJoined",
                                             (IMP)ncc_cw_last_joined);
        g_cw_current_network = ncc_hook_instance(iface, "currentNetwork",
                                                 (IMP)ncc_cw_current_network);
        g_cw_cached_scan = ncc_hook_instance(iface, "cachedScanResults",
                                             (IMP)ncc_cw_cached_scan);
        g_cw_scan_name = ncc_hook_instance(iface, "scanForNetworksWithName:error:",
                                           (IMP)ncc_cw_scan_name);
        g_cw_scan_ssid = ncc_hook_instance(iface, "scanForNetworksWithSSID:error:",
                                           (IMP)ncc_cw_scan_ssid);
        g_cw_scan_params = ncc_hook_instance(
            iface, "scanForNetworksWithParameters:error:", (IMP)ncc_cw_scan_params);
        g_cw_associate = ncc_hook_instance(
            iface, "associateToNetwork:password:error:", (IMP)ncc_cw_associate);
        g_cw_disassociate = ncc_hook_instance(iface, "disassociate",
                                              (IMP)ncc_cw_disassociate);
        if (!(skip & 1)) {
            g_iface_class_interface = ncc_hook_class_method(iface, "interface",
                                                        (IMP)ncc_iface_class_interface);
            g_iface_class_names = ncc_hook_class_method(iface, "interfaceNames",
                                                    (IMP)ncc_iface_class_names);
            g_iface_class_with_name = ncc_hook_class_method(iface, "interfaceWithName:",
                                                        (IMP)ncc_iface_class_with_name);
        }
    }

    Class client = objc_getClass("CWWiFiClient");
    if (client && !(skip & 2)) {
        g_client_interface = ncc_hook_instance(client, "interface",
                                               (IMP)ncc_client_interface);
        g_client_interfaces = ncc_hook_instance(client, "interfaces",
                                                (IMP)ncc_client_interfaces);
        g_client_interface_names = ncc_hook_instance(client, "interfaceNames",
                                                     (IMP)ncc_client_interface_names);
        g_client_interface_with_name = ncc_hook_instance(
            client, "interfaceWithName:", (IMP)ncc_client_interface_with_name);
        g_client_set_delegate = ncc_hook_instance(client, "setDelegate:",
                                                  (IMP)ncc_client_set_delegate);
        g_client_delegate = ncc_hook_instance(client, "delegate",
                                              (IMP)ncc_client_delegate);
    }

    Class proxy = objc_getClass("CWWiFiUIProxyClient");
    if (proxy && !(skip & 4)) {
        g_ui_set_delegate = ncc_hook_instance(proxy, "setDelegate:",
                                              (IMP)ncc_ui_set_delegate);
        g_ui_delegate_imp = ncc_hook_instance(proxy, "delegate", (IMP)ncc_ui_get_delegate);
        g_ui_start_monitoring = ncc_hook_instance(proxy, "startMonitoringEvents",
                                                  (IMP)ncc_ui_start_monitoring);
        g_ui_stop_monitoring = ncc_hook_instance(proxy, "stopMonitoringEvents",
                                                 (IMP)ncc_ui_stop_monitoring);
        g_ui_start_scanning = ncc_hook_instance(proxy, "startScanning",
                                                (IMP)ncc_ui_start_scanning);
        g_ui_stop_scanning = ncc_hook_instance(proxy, "stopScanning",
                                               (IMP)ncc_ui_stop_scanning);
        g_ui_query_cached_scan = ncc_hook_instance(
            proxy, "queryCachedScanResultsAndReturnError:",
            (IMP)ncc_ui_query_cached_scan);
        g_ui_query_state = ncc_hook_instance(proxy, "queryWiFiUIState",
                                             (IMP)ncc_ui_query_state);
        g_ui_join_scan_result = ncc_hook_instance(
            proxy, "joinScanResult:configuration:authorization:error:",
            (IMP)ncc_ui_join_scan_result);
        g_ui_show_join = ncc_hook_instance(
            proxy,
            "showJoinUIWithScanResult:previousError:previousPassword:"
            "supportsWiFiPasswordSharing:remember:uuid:",
            (IMP)ncc_ui_show_join);
        g_ui_show_error = ncc_hook_instance(proxy, "showErrorUIWithScanResult:uuid:",
                                            (IMP)ncc_ui_show_error);
        g_ui_user_did_join = ncc_hook_instance(
            proxy, "userDidJoinWithConfiguration:uuid:", (IMP)ncc_ui_user_did_join);
        g_ui_user_did_confirm = ncc_hook_instance(
            proxy, "userDidConfirmJoin:uuid:", (IMP)ncc_ui_user_did_confirm);
        g_ui_user_did_dismiss = ncc_hook_instance(
            proxy, "userDidDismissJoinUIWithUUID:", (IMP)ncc_ui_user_did_dismiss);
        g_ui_set_keychain_password = ncc_hook_instance(
            proxy, "setUserWiFiKeychainPasswordWithSSID:password:error:",
            (IMP)ncc_ui_set_keychain_password);
        g_ui_get_keychain_password = ncc_hook_instance(
            proxy, "queryUserWiFiKeychainPasswordWithSSID:error:",
            (IMP)ncc_ui_get_keychain_password);
    }
}

static void ncc_build_objects(void)
{
    (void)dlopen("/System/Library/PrivateFrameworks/CoreWiFi.framework/CoreWiFi",
                 RTLD_LAZY | RTLD_GLOBAL);
    (void)dlopen("/System/Library/Frameworks/CoreWLAN.framework/CoreWLAN",
                 RTLD_LAZY | RTLD_GLOBAL);
    (void)dlopen("/System/Library/PrivateFrameworks/CoreWLANKit.framework/CoreWLANKit",
                 RTLD_LAZY | RTLD_GLOBAL);

    g_displayed_scan_result_class = objc_getClass("CWDisplayedScanResult");
    g_cwf_scan_result_class = ncc_build_cwf_scan_result_class();
    g_cwf_network_profile_class = ncc_build_cwf_network_profile_class();
    g_cw_network_class = ncc_build_cw_network_class();
    g_cw_trimmed_network_class = ncc_build_cw_trimmed_network_class();
    g_cw_channel_class = ncc_build_cw_channel_class();
    g_cw_interface_class = ncc_build_cw_interface_class();
}

static int ncc_parse_ui_state_env(void)
{
    const char *value = getenv("NATIVECC_WIFI_UI_STATE");
    if (!value || !value[0])
        return 0;
    int off = 0x8, on = 0x10, connected = 0x1;
    if (sscanf(value, "%d,%d,%d", &off, &on, &connected) < 3)
        return 0;
    g_ui_state_off = off;
    g_ui_state_on = on;
    g_ui_state_connected = connected;
    return 1;
}

/* ------------------------------------------------------------------ */
/* Public module API                                                   */
/* ------------------------------------------------------------------ */
void NCCInstallWiFiHooks(void)
{
    g_forced = (getenv("NATIVECC_FORCE") != NULL);
    /* CWWiFiUIState bit values consumed by ControlCenter 15.6.1 (reversed
     * from the binary's WiFiState mapping):
     *   0x8   -> off          ("关闭")
     *   0x10  -> inactive     (on, not joined)
     *   0x1   -> active       (joined / normal)
     * The old guess (0/1/2) made ControlCenter decode 0x2 as "noHardware",
     * so a connected iPad Wi-Fi showed up as "Wi-Fi 未连接". */
    g_ui_state_off = 0x8;
    g_ui_state_on = 0x10;
    g_ui_state_connected = 0x1;
    (void)ncc_parse_ui_state_env();

    if (!NCCModuleEligible()) {
        WLOG(@"inactive: module gate closed (prog=%s)", NCCModuleProgramName());
        return;
    }
    if (!g_forced && !ncc_progname_relevant()) {
        WLOG(@"inactive: prog=%s is not a Wi-Fi UI process",
             NCCModuleProgramName());
        return;
    }
    if (g_installed)
        return;

    g_eligible = 1;
    ncc_build_objects();
    ncc_install_cwf_hooks();
    ncc_install_corewlan_hooks();
    g_installed = 1;
    g_ui_state = g_ui_state_off;
    ncc_start_worker();
    WLOG(@"installed prog=%s swizzles=%d (CWF=%@ CW=%@ UIProxy=%@)",
         NCCModuleProgramName(), g_swizzle_count,
         objc_getClass("CWFInterface") ? @"yes" : @"no",
         objc_getClass("CWInterface") ? @"yes" : @"no",
         objc_getClass("CWWiFiUIProxyClient") ? @"yes" : @"no");
}

void NCCWiFiSelfTest(void)
{
    WLOG(@"self-test prog=%s eligible=%d installed=%d swizzles=%d ready=%d",
         NCCModuleProgramName(), g_eligible, g_installed, g_swizzle_count,
         ncc_ready());
    NSDictionary *snapshot = NCCModuleRequest(@{ @"op": @"wifi.snapshot" }, 3.0);
    if (snapshot) {
        WLOG(@"self-test snapshot keys=%@", [[snapshot allKeys]
            componentsJoinedByString:@","]);
    } else {
        WLOG(@"self-test snapshot unavailable");
    }
}

/* ------------------------------------------------------------------ */
/* Test hooks (modules/test-ncc-wifi.py; no effect on production)      */
/* ------------------------------------------------------------------ */
int NCCWiFiTestInstalledCount(void)
{
    return g_swizzle_count;
}

int NCCWiFiTestSnapshotReady(void)
{
    return ncc_ready() ? 1 : 0;
}

int NCCWiFiTestUIState(void)
{
    return (int)ncc_ui_state_value();
}

void *NCCWiFiTestHookAddress(const char *name)
{
    if (!name)
        return NULL;
    if (strcmp(name, "CWFInterface.activate") == 0)
        return (void *)(uintptr_t)&ncc_cwf_activate;
    if (strcmp(name, "CWFInterface.powerOn") == 0)
        return (void *)(uintptr_t)&ncc_cwf_power_on;
    if (strcmp(name, "CWFInterface.setPower:error:") == 0)
        return (void *)(uintptr_t)&ncc_cwf_set_power;
    if (strcmp(name, "CWFInterface.SSID") == 0)
        return (void *)(uintptr_t)&ncc_cwf_ssid;
    if (strcmp(name, "CWFInterface.performScanWithParameters:reply:") == 0)
        return (void *)(uintptr_t)&ncc_cwf_scan_reply_method;
    if (strcmp(name, "CWFInterface.associateWithParameters:reply:") == 0)
        return (void *)(uintptr_t)&ncc_cwf_assoc_reply_method;
    if (strcmp(name, "CWFInterface.knownNetworkProfilesWithProperties:") == 0)
        return (void *)(uintptr_t)&ncc_cwf_known;
    if (strcmp(name, "CWInterface.power") == 0)
        return (void *)(uintptr_t)&ncc_cw_power;
    if (strcmp(name, "CWInterface.ssid") == 0)
        return (void *)(uintptr_t)&ncc_cw_ssid;
    if (strcmp(name, "CWInterface.scanForNetworksWithName:error:") == 0)
        return (void *)(uintptr_t)&ncc_cw_scan_name;
    if (strcmp(name, "CWInterface.associateToNetwork:password:error:") == 0)
        return (void *)(uintptr_t)&ncc_cw_associate;
    if (strcmp(name, "CWWiFiUIProxyClient.queryCachedScanResultsAndReturnError:") == 0)
        return (void *)(uintptr_t)&ncc_ui_query_cached_scan;
    if (strcmp(name, "CWWiFiUIProxyClient.queryWiFiUIState") == 0)
        return (void *)(uintptr_t)&ncc_ui_query_state;
    if (strcmp(name, "CWWiFiUIProxyClient.startScanning") == 0)
        return (void *)(uintptr_t)&ncc_ui_start_scanning;
    return NULL;
}
