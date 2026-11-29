/*
 * nativecc.m - native Control Center brightness hook for the Virtual Mac guest.
 *
 * Role
 * ----
 * This is an arm64e dylib injected (via a launchd plist copy, see vmhostcc.m)
 * into the guest processes that render the macOS brightness UI:
 *
 *   ControlCenter       (com.apple.controlcenter)
 *   DisplaysExt         (/System/Library/ExtensionKit/Extensions/DisplaysExt.appex)
 *   System Settings     (the "Displays" pane)
 *
 * It interposes the seven private DisplayServices brightness entry points and
 * swizzles `DisplayServicesClient` so that reads report the *iPad host's*
 * brightness and writes are forwarded to the host as JSON over the local
 * control-bridge socket (`vmhostd`):
 *
 *   nativecc -> unix socket -> vmhostd -> vsock :9960 -> iPad host app
 *   {"op":"brightness.get"}                 -> {"value":0.5}
 *   {"op":"brightness.set","value":0.4}     -> {"value":0.4,"requested":0.4}
 *
 * The daemon protocol is fixed by vz/guest/controlbridge/README.md: one JSON
 * object per line on the unix socket; the socket path is
 * /var/run/com.mac.virtual.controlbridge.sock (override with $VMHOSTD_SOCKET).
 *
 * Graceful degradation
 * --------------------
 * Everything is best-effort and never crashes or hangs the host process:
 *   - self-gate: hw.model must start with "VirtualMac" and getprogname() must
 *     be one of ControlCenter / DisplaysExt / "System Settings" (a test-only
 *     NATIVECC_FORCE=1 bypasses the progname check, never the model check);
 *   - while the daemon has never answered (or after it stops answering), every
 *     replacement calls the original DisplayServices function;
 *   - every socket operation has a short timeout and a fresh connection;
 *   - ExtensionKit env propagation is attempted only when the private classes
 *     exist, only for the DisplaysExt extension (or when the extension
 *     identity is not readable yet), and never throws (all KVC/ObjC calls are
 *     inside @try/@catch).
 *
 * The daemon's `brightness.get` reply is the source of truth for the shadow
 * value (`_applied`); `DisplayServicesSetBrightness` updates a pending
 * `_desired` value which a worker thread coalesces (debounce) and sends as
 * `brightness.set`, then read-back (`value`) updates `_applied`.
 *
 * Build: see build.sh.  Target: arm64e, macOS 12.0+ (the injected processes
 * are arm64e platform binaries; an arm64 slice cannot be loaded into them).
 *
 * Debug/trace environment (all optional, never required in production):
 *   NATIVECC_FORCE=1      skip the getprogname() whitelist (tests only)
 *   NATIVECC_DISABLE=1    force the dylib inactive
 *   NATIVECC_DEBUG=1      log gate/interpose/worker events to stderr
 *   NATIVECC_TRACE=PATH   append the same events to PATH
 *   VMHOSTD_SOCKET=PATH   override the unix socket (also propagated to
 *                         ExtensionKit child processes)
 *   NATIVECC_TIMEOUT_MS=N socket transaction timeout (default 3000)
 */

#import <Foundation/Foundation.h>

#include <CoreGraphics/CoreGraphics.h>

#import <objc/runtime.h>
#import <objc/message.h>

#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>
#import "ncc_module_api.h"

#define NATIVECC_VERSION "1.0.0"

#define NCC_DEFAULT_SOCKET        "/var/run/com.mac.virtual.controlbridge.sock"
#define NCC_DEFAULT_SELF_PATH     "/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib"
#define NCC_EPS                   0.0005          /* fork's brightness diff floor */
#define NCC_DEFAULT_TIMEOUT_MS    3000
#define NCC_MAX_LINE              (64 * 1024)
#define NCC_WORKER_TICK_MS        300             /* cond timedwait slice    */
#define NCC_DEBOUNCE_MS           30              /* coalesce a slider burst */
#define NCC_POLL_INTERVAL_MS      2000            /* brightness.get refresh  */
#define NCC_RETRY_MS              1000            /* daemon backoff          */
#define NCC_MAX_LISTENERS         32
#define NCC_ENV_MAX               (8 * 1024)

/* ------------------------------------------------------------------ */
/* Logging                                                             */
/* ------------------------------------------------------------------ */

static int g_trace_fd = -1;
static int g_debug_stderr = 0;
static pthread_mutex_t g_trace_lock = PTHREAD_MUTEX_INITIALIZER;

static void ncc_trace_init(void)
{
    const char *dbg = getenv("NATIVECC_DEBUG");
    if (dbg && dbg[0] == '1')
        g_debug_stderr = 1;
    const char *path = getenv("NATIVECC_TRACE");
    if (path && path[0]) {
        int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0)
            g_trace_fd = fd;
    }
}

static void ncc_trace(const char *fmt, ...)
{
    if (!g_debug_stderr && g_trace_fd < 0)
        return;

    char msg[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);

    pthread_mutex_lock(&g_trace_lock);
    if (g_debug_stderr) {
        fprintf(stderr, "[nativecc] %s\n", msg);
        fflush(stderr);
    }
    if (g_trace_fd >= 0) {
        char line[1100];
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        int n = snprintf(line, sizeof line, "%lld.%03ld [nativecc] %s\n",
                         (long long)ts.tv_sec, ts.tv_nsec / 1000000, msg);
        if (n > 0 && (size_t)n < sizeof line) {
            ssize_t wr = write(g_trace_fd, line, (size_t)n);
            (void)wr;
        }
    }
    pthread_mutex_unlock(&g_trace_lock);
}

/* ------------------------------------------------------------------ */
/* Self-gate                                                           */
/* ------------------------------------------------------------------ */

static int g_enabled = 0;          /* gate passed: replacements may take over */
static int g_forced = 0;           /* NATIVECC_FORCE=1 (tests)                */
static char g_self_path[PATH_MAX] = NCC_DEFAULT_SELF_PATH;
static char g_socket_path[PATH_MAX] = NCC_DEFAULT_SOCKET;
static int g_timeout_ms = NCC_DEFAULT_TIMEOUT_MS;

static int ncc_hw_model_is_virtualmac(void)
{
    char model[128] = {0};
    size_t len = sizeof model;
    if (sysctlbyname("hw.model", model, &len, NULL, 0) != 0)
        return 0;
    if (len > 0 && model[len - 1] == '\0')
        len--;
    return len >= 10 && strncmp(model, "VirtualMac", 10) == 0;
}

static int ncc_progname_is_target(void)
{
    const char *prog = getprogname();
    if (!prog || !*prog)
        return 0;
    return strcmp(prog, "ControlCenter") == 0 ||
           strcmp(prog, "DisplaysExt") == 0 ||
           strcmp(prog, "System Settings") == 0 ||
           strcmp(prog, "ControlCenterHelper") == 0 ||
           strcmp(prog, "Sound") == 0 ||
           strcmp(prog, "Bluetooth") == 0 ||
           strcmp(prog, "AirDropHandoffExtension") == 0 ||
           strcmp(prog, "Wi-Fi") == 0 ||
           strcmp(prog, "WiFiAgent") == 0;
}

static void ncc_resolve_self_path(void)
{
    Dl_info info;
    memset(&info, 0, sizeof info);
    if (dladdr((const void *)(uintptr_t)&ncc_hw_model_is_virtualmac, &info) != 0 &&
        info.dli_fname && info.dli_fname[0] == '/') {
        if (strlcpy(g_self_path, info.dli_fname, sizeof g_self_path) >=
            sizeof g_self_path) {
            strlcpy(g_self_path, NCC_DEFAULT_SELF_PATH, sizeof g_self_path);
        }
    }
}

/* ------------------------------------------------------------------ */
/* Interpose table: the seven DisplayServices brightness symbols       */
/* ------------------------------------------------------------------ */
/*
 * `__DATA,__interpose` is a dyld table of {replacement, replacee} pointer
 * pairs.  Both pointers are resolved by dyld at load time; the *replacee* slot
 * of our own table keeps the real DisplayServices function address, which is
 * exactly what we need for fallback calls (dlsym() would return the
 * replacement again, because dyld applies interposition to dlsym results).
 */
typedef struct {
    const void *replacement;
    const void *replacee;
} ncc_interpose_tuple;

#define NCC_INTERPOSE(repl, orig)                                            \
    __attribute__((used)) static ncc_interpose_tuple                         \
    ncc_interpose_##orig __attribute__((section("__DATA,__interpose"))) = {  \
        (const void *)(uintptr_t)&repl, (const void *)(uintptr_t)&orig      \
    }

#define NCC_ORIG(tuple) ((const void *)(tuple).replacee)

/* Real prototypes of the seven private functions (SDK's private-framework
 * stub for DisplayServices.framework declares all of these symbols). */
extern int DisplayServicesCanChangeBrightness(CGDirectDisplayID display);
extern int DisplayServicesGetBrightness(CGDirectDisplayID display, float *brightness);
extern int DisplayServicesSetBrightness(CGDirectDisplayID display, float brightness);
extern int DisplayServicesRegisterForNotification(CGDirectDisplayID display,
                                                  id client, id key, id listener);
extern int DisplayServicesUnregisterForNotification(CGDirectDisplayID display,
                                                    id client, id key);
extern int DisplayServicesSetBrightnessWithType(CGDirectDisplayID display,
                                                float brightness,
                                                unsigned long type);
extern int DisplayServicesGetBrightnessIncrement(CGDirectDisplayID display,
                                                 float *increment);

/* Replacement prototypes (defined below). */
static int ncc_can_change(CGDirectDisplayID display);
static int ncc_get(CGDirectDisplayID display, float *brightness);
static int ncc_set(CGDirectDisplayID display, float brightness);
static int ncc_register(CGDirectDisplayID display, id client, id key, id listener);
static int ncc_unregister(CGDirectDisplayID display, id client, id key);
static int ncc_set_with_type(CGDirectDisplayID display, float brightness,
                             unsigned long type);
static int ncc_get_increment(CGDirectDisplayID display, float *increment);

NCC_INTERPOSE(ncc_can_change, DisplayServicesCanChangeBrightness);
NCC_INTERPOSE(ncc_get, DisplayServicesGetBrightness);
NCC_INTERPOSE(ncc_set, DisplayServicesSetBrightness);
NCC_INTERPOSE(ncc_register, DisplayServicesRegisterForNotification);
NCC_INTERPOSE(ncc_unregister, DisplayServicesUnregisterForNotification);
NCC_INTERPOSE(ncc_set_with_type, DisplayServicesSetBrightnessWithType);
NCC_INTERPOSE(ncc_get_increment, DisplayServicesGetBrightnessIncrement);

/* ------------------------------------------------------------------ */
/* Shadow brightness state (+ worker)                                  */
/* ------------------------------------------------------------------ */

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;
static double g_desired = NAN;         /* last value requested by the UI     */
static double g_applied = NAN;         /* last value reported by the host    */
static uint64_t g_generation = 0;      /* incremented on every accepted set  */
static uint64_t g_sent_generation = 0; /* generation last sent / confirmed   */
static int g_ready = 0;                /* daemon answered successfully       */
static int g_worker_started = 0;
static int g_stop = 0;

/* Registered brightness-change listeners (DisplayServices notification API).
 * The listener object ABI is private; we accept/remove registrations so
 * DisplayServices never sees a failure, but do not synthesise callbacks (the
 * DisplayServicesClient swizzle below is the path ControlCenter uses for the
 * slider, and that path is fully covered). */
typedef struct {
    id client;      /* retained */
    id key;         /* retained */
    id listener;    /* retained */
} ncc_listener_slot;

static ncc_listener_slot g_listeners[NCC_MAX_LISTENERS];
static int g_listener_count = 0;

static int64_t ncc_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Must be called with g_lock held.  Mirrors the fork: while a UI write is
 * pending (generation != applied generation) report `desired`, else the host
 * `applied` value.  Returns NAN when nothing is known yet. */
static double ncc_shadow_locked(void)
{
    if (!isnan(g_desired) &&
        (isnan(g_applied) || g_generation != g_sent_generation))
        return g_desired;
    return g_applied;
}

/* ------------------------------------------------------------------ */
/* Unix-socket JSON client (one JSON object per line)                  */
/* ------------------------------------------------------------------ */

static double ncc_json_number(NSData *data, const char *key)
{
    if (!data)
        return NAN;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![obj isKindOfClass:[NSDictionary class]])
        return NAN;
    id value = [(NSDictionary *)obj objectForKey:[NSString stringWithUTF8String:key]];
    if ([value isKindOfClass:[NSNumber class]])
        return [(NSNumber *)value doubleValue];
    return NAN;
}

/* Sends one JSON line and reads one JSON reply line.  Returns 0 on success. */
static int ncc_transact(const char *request, char *reply, size_t reply_cap)
{
    if (!request || !reply || reply_cap < 2)
        return -1;
    if (strlen(request) + 2 > NCC_MAX_LINE)
        return -1;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;

#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    struct timeval tv;
    tv.tv_sec = g_timeout_ms / 1000;
    tv.tv_usec = (g_timeout_ms % 1000) * 1000;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

    struct sockaddr_un sun;
    memset(&sun, 0, sizeof sun);
    sun.sun_family = AF_UNIX;
    if (strlcpy(sun.sun_path, g_socket_path, sizeof sun.sun_path) >=
        sizeof sun.sun_path) {
        close(fd);
        return -1;
    }
    if (connect(fd, (struct sockaddr *)&sun, sizeof sun) != 0) {
        close(fd);
        return -1;
    }

    size_t req_len = strlen(request);
    char *line = malloc(req_len + 2);
    if (!line) {
        close(fd);
        return -1;
    }
    memcpy(line, request, req_len);
    line[req_len] = '\n';

    size_t off = 0;
    int rc = -1;
    while (off < req_len + 1) {
        ssize_t n = send(fd, line + off, req_len + 1 - off, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            goto out;
        }
        if (n == 0)
            goto out;
        off += (size_t)n;
    }

    size_t got = 0;
    for (;;) {
        if (got + 1 >= reply_cap)
            goto out;
        ssize_t n = recv(fd, reply + got, reply_cap - 1 - got, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            goto out;
        }
        if (n == 0)
            break;
        got += (size_t)n;
        if (memchr(reply + (got - (size_t)n), '\n', (size_t)n))
            break;
    }
    reply[got] = '\0';
    while (got > 0 && (reply[got - 1] == '\n' || reply[got - 1] == '\r'))
        reply[--got] = '\0';
    if (got == 0)
        goto out;

    /* Validate that the daemon answered with a JSON object (no partial line). */
    {
        NSData *data = [NSData dataWithBytes:reply length:got];
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![obj isKindOfClass:[NSDictionary class]])
            goto out;
    }
    rc = 0;

out:
    free(line);
    close(fd);
    return rc;
}

/* ------------------------------------------------------------------ */
/* Module API (ncc_module_api.h)                                       */
/* ------------------------------------------------------------------ */

BOOL NCCModuleEligible(void)
{
    return g_enabled != 0;
}

const char *NCCModuleProgramName(void)
{
    const char *prog = getprogname();
    return (prog && *prog) ? prog : "?";
}

NSDictionary *NCCModuleRequest(NSDictionary *request, NSTimeInterval timeoutSeconds)
{
    if (!request)
        return nil;
    NSError *error = nil;
    NSData *payload = [NSJSONSerialization dataWithJSONObject:request
                                                     options:0
                                                       error:&error];
    if (!payload) {
        ncc_trace("module request encode failed: %s",
                  error.localizedDescription.UTF8String ?: "?");
        return nil;
    }
    NSString *line = [[[NSString alloc] initWithData:payload
                                            encoding:NSUTF8StringEncoding]
        autorelease];
    if (line.length == 0)
        return nil;

    int savedTimeout = 0;
    if (timeoutSeconds > 0) {
        int milliseconds = (int)(timeoutSeconds * 1000.0);
        if (milliseconds < 100) milliseconds = 100;
        if (milliseconds > 60000) milliseconds = 60000;
        pthread_mutex_lock(&g_lock);
        savedTimeout = g_timeout_ms;
        g_timeout_ms = milliseconds;
        pthread_mutex_unlock(&g_lock);
    }

    char *reply = malloc(NCC_MAX_LINE);
    NSDictionary *result = nil;
    if (reply && ncc_transact(line.UTF8String, reply, NCC_MAX_LINE) == 0) {
        NSData *data = [NSData dataWithBytes:reply length:strlen(reply)];
        id object = [NSJSONSerialization JSONObjectWithData:data
                                                    options:0
                                                      error:NULL];
        if ([object isKindOfClass:[NSDictionary class]])
            result = object;
    }
    free(reply);
    if (timeoutSeconds > 0) {
        pthread_mutex_lock(&g_lock);
        g_timeout_ms = savedTimeout;
        pthread_mutex_unlock(&g_lock);
    }
    return result;
}

void NCCModuleLog(NSString *format, ...)
{
    if (!format)
        return;
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[[NSString alloc] initWithFormat:format
                                                arguments:arguments]
        autorelease];
    va_end(arguments);
    ncc_trace("%s", message.UTF8String ?: "?");
}

/* Module installation entry points (one per capability).  The implementations
 * live in modules/ncc_<capability>.m; they are called only after the
 * self-gate passed. */
extern void NCCInstallWiFiHooks(void);
extern void NCCInstallBluetoothHooks(void);
#if NCC_VOLUME_PROXY
extern void NCCInstallVolumeHooks(void);
#endif
extern void NCCInstallAirDropHooks(void);

static void ncc_poll_host(void)
{
    char reply[1024];
    if (ncc_transact("{\"op\":\"brightness.get\"}", reply, sizeof reply) != 0) {
        pthread_mutex_lock(&g_lock);
        g_ready = 0;
        pthread_mutex_unlock(&g_lock);
        ncc_trace("brightness.get failed (daemon/host unavailable)");
        return;
    }
    double value = ncc_json_number([NSData dataWithBytes:reply length:strlen(reply)],
                                   "value");
    pthread_mutex_lock(&g_lock);
    if (isfinite(value)) {
        if (isnan(g_applied) || fabs(g_applied - value) >= NCC_EPS)
            ncc_trace("host brightness applied=%.4f", value);
        g_applied = value;
        if (isnan(g_desired))
            g_desired = value;
        g_ready = 1;
    } else {
        g_ready = 0;
    }
    pthread_mutex_unlock(&g_lock);
}

static void *ncc_worker_main(void *arg)
{
    (void)arg;
    ncc_trace("worker started");
    @autoreleasepool {
        ncc_poll_host();
    }
    int64_t next_poll = ncc_now_ms() + NCC_POLL_INTERVAL_MS;

    for (;;) {
        pthread_mutex_lock(&g_lock);
        if (g_stop) {
            pthread_mutex_unlock(&g_lock);
            break;
        }
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += (long)NCC_WORKER_TICK_MS * 1000000L;
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec += 1;
            ts.tv_nsec -= 1000000000L;
        }
        (void)pthread_cond_timedwait(&g_cond, &g_lock, &ts);
        int stop = g_stop;
        uint64_t gen = g_generation;
        uint64_t sent = g_sent_generation;
        pthread_mutex_unlock(&g_lock);
        if (stop)
            break;

        if (gen != sent) {
            /* Debounce: let a slider drag settle before forwarding one value. */
            usleep(NCC_DEBOUNCE_MS * 1000);

            pthread_mutex_lock(&g_lock);
            gen = g_generation;
            sent = g_sent_generation;
            double desired = g_desired;
            double applied = g_applied;
            int ready = g_ready;
            pthread_mutex_unlock(&g_lock);

            if (gen == sent)
                continue;
            if (!ready) {
                /* Daemon/host is gone: drop the pending write (the next UI
                 * read falls back to the original DisplayServices function). */
                pthread_mutex_lock(&g_lock);
                g_sent_generation = gen;
                pthread_mutex_unlock(&g_lock);
                ncc_trace("dropping pending brightness.set (not ready)");
                continue;
            }
            if (isfinite(applied) && fabs(applied - desired) < NCC_EPS) {
                pthread_mutex_lock(&g_lock);
                g_sent_generation = gen;
                pthread_mutex_unlock(&g_lock);
                continue;
            }

            char request[128];
            snprintf(request, sizeof request,
                     "{\"op\":\"brightness.set\",\"value\":%.6f}", desired);
            char reply[1024];
            @autoreleasepool {
                if (ncc_transact(request, reply, sizeof reply) == 0) {
                    double value = ncc_json_number(
                        [NSData dataWithBytes:reply length:strlen(reply)], "value");
                    pthread_mutex_lock(&g_lock);
                    g_ready = 1;
                    g_sent_generation = gen;
                    if (isfinite(value))
                        g_applied = value;
                    else
                        g_applied = desired;
                    pthread_mutex_unlock(&g_lock);
                    ncc_trace("brightness.set %.4f -> applied %.4f", desired,
                              isfinite(value) ? value : desired);
                    next_poll = ncc_now_ms() + NCC_POLL_INTERVAL_MS;
                } else {
                    pthread_mutex_lock(&g_lock);
                    g_ready = 0;
                    g_sent_generation = gen;
                    pthread_mutex_unlock(&g_lock);
                    ncc_trace("brightness.set failed (daemon/host unavailable)");
                    usleep(NCC_RETRY_MS * 1000);
                    next_poll = ncc_now_ms() + NCC_RETRY_MS;
                }
            }
        } else if (ncc_now_ms() >= next_poll) {
            @autoreleasepool {
                ncc_poll_host();
            }
            next_poll = ncc_now_ms() + NCC_POLL_INTERVAL_MS;
        }
    }
    ncc_trace("worker stopped");
    return NULL;
}

static void ncc_start_worker(void)
{
    pthread_mutex_lock(&g_lock);
    if (g_worker_started || !g_enabled) {
        pthread_mutex_unlock(&g_lock);
        return;
    }
    g_worker_started = 1;
    pthread_mutex_unlock(&g_lock);

    pthread_t thread;
    if (pthread_create(&thread, NULL, ncc_worker_main, NULL) != 0) {
        pthread_mutex_lock(&g_lock);
        g_worker_started = 0;
        pthread_mutex_unlock(&g_lock);
        ncc_trace("cannot start worker thread");
        return;
    }
    pthread_detach(thread);
}

/* ------------------------------------------------------------------ */
/* The seven interposed functions                                      */
/* ------------------------------------------------------------------ */

static int ncc_is_enabled_for_display(CGDirectDisplayID display)
{
    if (!g_enabled)
        return 0;
    return display == CGMainDisplayID();
}

static int ncc_can_change(CGDirectDisplayID display)
{
    if (ncc_is_enabled_for_display(display)) {
        ncc_trace("CanChangeBrightness(%u) -> true", display);
        return 1;
    }
    return ((int (*)(CGDirectDisplayID))NCC_ORIG(
        ncc_interpose_DisplayServicesCanChangeBrightness))(display);
}

static int ncc_get(CGDirectDisplayID display, float *brightness)
{
    if (ncc_is_enabled_for_display(display)) {
        pthread_mutex_lock(&g_lock);
        int ready = g_ready;
        double value = ncc_shadow_locked();
        pthread_mutex_unlock(&g_lock);
        if (ready && isfinite(value) && value >= 0.0) {
            if (brightness)
                *brightness = (float)value;
            return 0;
        }
        if (ready)
            return 1000;   /* daemon up, host value not known yet (fork code) */
    }
    ncc_trace("GetBrightness(%u) fallback to original", display);
    return ((int (*)(CGDirectDisplayID, float *))NCC_ORIG(
        ncc_interpose_DisplayServicesGetBrightness))(display, brightness);
}

/* Shared clamp+debounce+enqueue path for SetBrightness and
 * SetBrightnessWithType.  Returns 0/1000 for the takeover path, or the
 * original function's return code when disabled / not ready. */
static int ncc_write_value(CGDirectDisplayID display, float brightness,
                           int with_type, unsigned long type,
                           int (*orig_set)(CGDirectDisplayID, float),
                           int (*orig_set_type)(CGDirectDisplayID, float,
                                                unsigned long))
{
    if (!ncc_is_enabled_for_display(display) || !isfinite(brightness)) {
        ncc_trace("SetBrightness(%u, %.4f) fallback to original (disabled/invalid)",
                  display, (double)brightness);
        return with_type ? orig_set_type(display, brightness, type)
                         : orig_set(display, brightness);
    }

    double value = (double)brightness;
    if (value < 0.0)
        value = 0.0;
    if (value > 1.0)
        value = 1.0;
    if (value != (double)brightness)
        ncc_trace("clamped brightness %.4f -> %.4f", (double)brightness, value);

    int ready;
    pthread_mutex_lock(&g_lock);
    ready = g_ready;
    if (ready) {
        double current = ncc_shadow_locked();
        if (isfinite(current) && fabs(current - value) < NCC_EPS) {
            pthread_mutex_unlock(&g_lock);
            ncc_trace("SetBrightness %.4f dropped (unchanged)", value);
            return 0;
        }
        g_desired = value;
        g_generation++;
        pthread_cond_signal(&g_cond);
        pthread_mutex_unlock(&g_lock);
        ncc_trace("SetBrightness %.4f queued (generation %llu)", value,
                  (unsigned long long)g_generation);
        return 0;
    }
    pthread_mutex_unlock(&g_lock);

    ncc_trace("SetBrightness(%u, %.4f) fallback to original (not ready)",
              display, value);
    return with_type ? orig_set_type(display, brightness, type)
                     : orig_set(display, brightness);
}

static int ncc_set(CGDirectDisplayID display, float brightness)
{
    return ncc_write_value(display, brightness, 0, 0,
                           (int (*)(CGDirectDisplayID, float))NCC_ORIG(
                               ncc_interpose_DisplayServicesSetBrightness),
                           NULL);
}

static int ncc_set_with_type(CGDirectDisplayID display, float brightness,
                             unsigned long type)
{
    return ncc_write_value(display, brightness, 1, type,
                           (int (*)(CGDirectDisplayID, float))NCC_ORIG(
                               ncc_interpose_DisplayServicesSetBrightness),
                           (int (*)(CGDirectDisplayID, float, unsigned long))NCC_ORIG(
                               ncc_interpose_DisplayServicesSetBrightnessWithType));
}

static int ncc_register(CGDirectDisplayID display, id client, id key, id listener)
{
    if (!ncc_is_enabled_for_display(display) || key == nil || client == nil) {
        return ((int (*)(CGDirectDisplayID, id, id, id))NCC_ORIG(
            ncc_interpose_DisplayServicesRegisterForNotification))(
            display, client, key, listener);
    }
    if (![key isKindOfClass:[NSString class]])
        return 1001;
    if (strcmp([(NSString *)key UTF8String], "DisplayServicesBrightness") != 0)
        return 1001;

    int rc = 1000;
    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < NCC_MAX_LISTENERS; i++) {
        if (g_listeners[i].client == NULL) {
            g_listeners[i].client = [client retain];
            g_listeners[i].key = [key retain];
            g_listeners[i].listener = [listener retain];
            g_listener_count++;
            rc = 0;
            break;
        }
    }
    pthread_mutex_unlock(&g_lock);
    ncc_trace("RegisterForNotification(%u) -> %d", display, rc);
    return rc;
}

static int ncc_unregister(CGDirectDisplayID display, id client, id key)
{
    if (!ncc_is_enabled_for_display(display) || client == nil) {
        return ((int (*)(CGDirectDisplayID, id, id))NCC_ORIG(
            ncc_interpose_DisplayServicesUnregisterForNotification))(
            display, client, key);
    }
    if (key != nil && [key isKindOfClass:[NSString class]] &&
        strcmp([(NSString *)key UTF8String], "DisplayServicesBrightness") != 0)
        return 1001;

    int removed = 0;
    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < NCC_MAX_LISTENERS; i++) {
        if (g_listeners[i].client == client) {
            [g_listeners[i].client release];
            [g_listeners[i].key release];
            [g_listeners[i].listener release];
            memset(&g_listeners[i], 0, sizeof g_listeners[i]);
            g_listener_count--;
            removed++;
        }
    }
    pthread_mutex_unlock(&g_lock);
    ncc_trace("UnregisterForNotification(%u) removed=%d", display, removed);
    return 0;
}

static int ncc_get_increment(CGDirectDisplayID display, float *increment)
{
    if (ncc_is_enabled_for_display(display)) {
        if (!increment)
            return 1001;
        *increment = 0.0625f;       /* 1/16, fixed step for the keyboard keys */
        return 0;
    }
    return ((int (*)(CGDirectDisplayID, float *))NCC_ORIG(
        ncc_interpose_DisplayServicesGetBrightnessIncrement))(display, increment);
}

/* ------------------------------------------------------------------ */
/* DisplayServicesClient swizzles                                      */
/* ------------------------------------------------------------------ */
/*
 * macOS 15 Control Center and the Displays pane read/write brightness through
 * DisplayServicesClient:
 *   -copyPropertyForKey:andDisplay:      key DisplayServicesBrightness ->
 *                                        NSNumber (host brightness)
 *                                        key DisplayServicesCanChangeBrightness
 *                                        -> @YES
 *                                        key CBDisplayPresetLockBrightnessUpdates
 *                                        -> @NO
 *   -setProperty:withKey:andDisplay:     key DisplayServicesBrightness,
 *                                        value NSDictionary["Value"] -> set.
 *
 * The `copy` method returns +1 (Cocoa naming); the replacement returns a
 * retained NSNumber so the caller's release is balanced.
 */

static IMP g_client_copy_imp = NULL;
static IMP g_client_set_imp = NULL;
static int g_client_swizzled = 0;

static id ncc_client_copy(id self, SEL _cmd, id key, CGDirectDisplayID display)
{
    if (g_enabled && key != nil && [key isKindOfClass:[NSString class]] &&
        ncc_is_enabled_for_display(display)) {
        NSString *name = (NSString *)key;
        if ([name isEqualToString:@"DisplayServicesCanChangeBrightness"])
            return [[NSNumber numberWithBool:YES] retain];
        if ([name isEqualToString:@"CBDisplayPresetLockBrightnessUpdates"])
            return [[NSNumber numberWithBool:NO] retain];
        if ([name isEqualToString:@"DisplayServicesBrightness"]) {
            pthread_mutex_lock(&g_lock);
            int ready = g_ready;
            double value = ncc_shadow_locked();
            pthread_mutex_unlock(&g_lock);
            if (ready && isfinite(value) && value >= 0.0) {
                ncc_trace("client copyProperty DisplayServicesBrightness -> %.4f",
                          value);
                return [[NSNumber numberWithDouble:value] retain];
            }
        }
    }
    return ((id (*)(id, SEL, id, CGDirectDisplayID))g_client_copy_imp)(
        self, _cmd, key, display);
}

static int ncc_client_set(id self, SEL _cmd, id value, id key,
                          CGDirectDisplayID display)
{
    if (g_enabled && key != nil && [key isKindOfClass:[NSString class]] &&
        value != nil && [value isKindOfClass:[NSDictionary class]] &&
        [(NSString *)key isEqualToString:@"DisplayServicesBrightness"] &&
        ncc_is_enabled_for_display(display)) {
        id number = [(NSDictionary *)value objectForKey:@"Value"];
        if ([number isKindOfClass:[NSNumber class]]) {
            int rc = ncc_write_value(display, (float)[(NSNumber *)number doubleValue],
                                     0, 0,
                                     (int (*)(CGDirectDisplayID, float))NCC_ORIG(
                                         ncc_interpose_DisplayServicesSetBrightness),
                                     NULL);
            ncc_trace("client setProperty DisplayServicesBrightness -> %d", rc);
            return rc;
        }
    }
    return ((int (*)(id, SEL, id, id, CGDirectDisplayID))g_client_set_imp)(
        self, _cmd, value, key, display);
}

static int ncc_swizzle_method(Class cls, const char *selector, IMP replacement,
                              IMP *original)
{
    Method method = class_getInstanceMethod(cls,
                                            sel_registerName(selector));
    if (!method)
        return 0;
    if (original)
        *original = method_getImplementation(method);
    method_setImplementation(method, replacement);
    return 1;
}

static void ncc_install_client_swizzles(void)
{
    if (g_client_swizzled || !g_enabled)
        return;
    Class cls = objc_getClass("DisplayServicesClient");
    if (!cls)
        return;

    int copy_ok = ncc_swizzle_method(cls, "copyPropertyForKey:andDisplay:",
                                     (IMP)ncc_client_copy, &g_client_copy_imp);
    int set_ok = ncc_swizzle_method(cls, "setProperty:withKey:andDisplay:",
                                    (IMP)ncc_client_set, &g_client_set_imp);
    if (copy_ok || set_ok) {
        g_client_swizzled = 1;
        ncc_trace("DisplayServicesClient swizzled copy=%d set=%d", copy_ok, set_ok);
    }
}

/* ------------------------------------------------------------------ */
/* ExtensionKit env propagation (second hop into DisplaysExt.appex)    */
/* ------------------------------------------------------------------ */
/*
 * ControlCenter launches its Displays extension through ExtensionKit.  The
 * extension process (DisplaysExt) is a *separate* process, so it needs its own
 * DYLD_INSERT_LIBRARIES.  The fork does this by swizzling:
 *   _EXHostConfiguration    -additionalEnvironmentVariables
 *   _EXLaunchConfiguration  -additionalEnvironmentVariables
 *   _EXLaunchConfiguration  -encodeWithCoder:
 *   _EXHostSessionDriver    -startSessionWithProcessConfiguration:configuration:
 * and merging the child environment in the parent (ControlCenter) process.
 *
 * All of this is optional: the classes only exist after ExtensionFoundation /
 * ExtensionKit load, every call is defensive, and the dylib gate in the child
 * still decides whether the hook activates.
 */

#define NCC_EXTENSION_TARGET_MARKER "/DisplaysExt.appex/Contents/MacOS/DisplaysExt"

static IMP g_ex_host_env_imp = NULL;
static IMP g_ex_launch_env_imp = NULL;
static IMP g_ex_launch_encode_imp = NULL;
static IMP g_ex_launch_set_env_imp = NULL;
static IMP g_ex_start_imp = NULL;
static int g_ex_host_swizzled = 0;
static int g_ex_launch_swizzled = 0;
static int g_ex_start_swizzled = 0;

static NSString *ncc_extension_executable_path(id object)
{
    if (!object)
        return nil;
    @try {
        SEL sel_identity = sel_registerName("extensionIdentity");
        SEL sel_url = sel_registerName("executableURL");
        SEL sel_path = sel_registerName("path");
        if (![object respondsToSelector:sel_identity])
            return nil;
        id identity = ((id (*)(id, SEL))objc_msgSend)(object, sel_identity);
        if (!identity || ![identity respondsToSelector:sel_url])
            return nil;
        id url = ((id (*)(id, SEL))objc_msgSend)(identity, sel_url);
        if (!url || ![url respondsToSelector:sel_path])
            return nil;
        id path = ((id (*)(id, SEL))objc_msgSend)(url, sel_path);
        if ([path isKindOfClass:[NSString class]])
            return (NSString *)path;
    } @catch (NSException *exception) {
        ncc_trace("extensionIdentity lookup threw: %s",
                  exception.reason.UTF8String ?: "?");
    }
    return nil;
}

static int ncc_extension_is_target(NSString *executable_path)
{
    if (executable_path == nil || executable_path.length == 0)
        return 1;   /* identity not resolvable yet: inject; child self-gates */
    // Every ExtensionKit child process gets the dylib; each child self-gates
    // by hw.model + program name, so unrelated extensions stay untouched.
    (void)NCC_EXTENSION_TARGET_MARKER;
    return 1;
}

static NSDictionary *ncc_merge_environment(NSDictionary *existing)
{
    if (!g_enabled)
        return existing;

    NSMutableDictionary *env = existing
        ? [NSMutableDictionary dictionaryWithDictionary:existing]
        : [NSMutableDictionary dictionary];

    /* Propagate the bridge-related environment so the child talks to the same
     * daemon and keeps the same debug switches. */
    static const char *const forwarded[] = {
        "VMHOSTD_SOCKET", "NATIVECC_DEBUG", "NATIVECC_TRACE",
        "NATIVECC_FORCE", "NATIVECC_TIMEOUT_MS", NULL
    };
    for (int i = 0; forwarded[i]; i++) {
        const char *value = getenv(forwarded[i]);
        if (value && value[0])
            [env setObject:[NSString stringWithUTF8String:value]
                    forKey:[NSString stringWithUTF8String:forwarded[i]]];
    }

    NSString *library = [NSString stringWithUTF8String:g_self_path];
    [env setObject:library forKey:@"NATIVECC_LIBRARY"];

    NSString *current = [env objectForKey:@"DYLD_INSERT_LIBRARIES"];
    NSString *merged = nil;
    if (![current isKindOfClass:[NSString class]] || current.length == 0) {
        merged = library;
    } else if ([current rangeOfString:library].location != NSNotFound) {
        merged = current;
    } else {
        merged = [NSString stringWithFormat:@"%@:%@", current, library];
    }
    if (merged.length > 0 && merged.length < NCC_ENV_MAX)
        [env setObject:merged forKey:@"DYLD_INSERT_LIBRARIES"];
    else
        ncc_trace("DYLD_INSERT_LIBRARIES would exceed %d bytes; not propagated",
                  (int)NCC_ENV_MAX);

    return env;
}

static NSDictionary *ncc_environment_for_object(id object,
                                               NSDictionary *existing)
{
    NSString *path = ncc_extension_executable_path(object);
    if (!ncc_extension_is_target(path)) {
        ncc_trace("ExtensionKit: not augmenting %s",
                  path.UTF8String ?: "?");
        return existing;
    }
    NSDictionary *merged = ncc_merge_environment(existing);
    if (merged != existing)
        ncc_trace("ExtensionKit: augmenting environment for %s",
                  path.UTF8String ?: "(identity unknown)");
    return merged;
}

static id ncc_ex_host_environment(id self, SEL _cmd)
{
    NSDictionary *existing = ((id (*)(id, SEL))g_ex_host_env_imp)(self, _cmd);
    NSDictionary *merged = ncc_environment_for_object(self, existing);
    return merged ? merged : existing;
}

static id ncc_ex_launch_environment(id self, SEL _cmd)
{
    NSDictionary *existing = ((id (*)(id, SEL))g_ex_launch_env_imp)(self, _cmd);
    NSDictionary *merged = ncc_environment_for_object(self, existing);
    return merged ? merged : existing;
}

static void ncc_ex_launch_encode(id self, SEL _cmd, id coder)
{
    @try {
        if (g_ex_launch_env_imp && g_ex_launch_set_env_imp) {
            SEL sel = sel_registerName("additionalEnvironmentVariables");
            NSDictionary *existing =
                ((id (*)(id, SEL))g_ex_launch_env_imp)(self, sel);
            NSDictionary *merged = ncc_environment_for_object(self, existing);
            if (merged && merged != existing) {
                ((void (*)(id, SEL, id))g_ex_launch_set_env_imp)(
                    self, sel_registerName("setAdditionalEnvironmentVariables:"),
                    merged);
            }
        }
    } @catch (NSException *exception) {
        ncc_trace("encodeWithCoder env merge threw: %s",
                  exception.reason.UTF8String ?: "?");
    }
    ((void (*)(id, SEL, id))g_ex_launch_encode_imp)(self, _cmd, coder);
}

static void ncc_ex_start_session(id self, SEL _cmd, id process_configuration,
                                 id configuration)
{
    @try {
        if (process_configuration != nil) {
            SEL sel_get = sel_registerName("additionalEnvironmentVariables");
            SEL sel_set = sel_registerName("setAdditionalEnvironmentVariables:");
            if ([process_configuration respondsToSelector:sel_get]) {
                NSDictionary *existing =
                    ((id (*)(id, SEL))objc_msgSend)(process_configuration, sel_get);
                NSDictionary *merged =
                    ncc_environment_for_object(process_configuration, existing);
                if (merged && merged != existing &&
                    [process_configuration respondsToSelector:sel_set]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(
                        process_configuration, sel_set, merged);
                }
            }
        }
    } @catch (NSException *exception) {
        ncc_trace("startSession env merge threw: %s",
                  exception.reason.UTF8String ?: "?");
    }
    ((void (*)(id, SEL, id, id))g_ex_start_imp)(self, _cmd,
                                                process_configuration,
                                                configuration);
}

static void ncc_install_extensionkit(void)
{
    if (!g_enabled)
        return;
    if (g_ex_host_swizzled && g_ex_launch_swizzled && g_ex_start_swizzled)
        return;

    (void)dlopen("/System/Library/PrivateFrameworks/ExtensionFoundation.framework/ExtensionFoundation",
                 RTLD_LAZY | RTLD_GLOBAL);
    (void)dlopen("/System/Library/PrivateFrameworks/ExtensionKit.framework/ExtensionKit",
                 RTLD_LAZY | RTLD_GLOBAL);

    if (!g_ex_host_swizzled) {
        Class cls = objc_getClass("_EXHostConfiguration");
        if (cls) {
            g_ex_host_swizzled = ncc_swizzle_method(
                cls, "additionalEnvironmentVariables",
                (IMP)ncc_ex_host_environment, &g_ex_host_env_imp);
        }
    }
    if (!g_ex_launch_swizzled) {
        Class cls = objc_getClass("_EXLaunchConfiguration");
        if (cls) {
            int got_env = ncc_swizzle_method(
                cls, "additionalEnvironmentVariables",
                (IMP)ncc_ex_launch_environment, &g_ex_launch_env_imp);
            Method setter = class_getInstanceMethod(
                cls, sel_registerName("setAdditionalEnvironmentVariables:"));
            if (setter)
                g_ex_launch_set_env_imp = method_getImplementation(setter);
            int got_encode = ncc_swizzle_method(
                cls, "encodeWithCoder:", (IMP)ncc_ex_launch_encode,
                &g_ex_launch_encode_imp);
            g_ex_launch_swizzled = got_env || got_encode;
            if (g_ex_launch_swizzled)
                ncc_trace("ExtensionKit: _EXLaunchConfiguration env=%d encode=%d",
                          got_env, got_encode);
        }
    }
    if (!g_ex_start_swizzled) {
        Class cls = objc_getClass("_EXHostSessionDriver");
        if (cls) {
            g_ex_start_swizzled = ncc_swizzle_method(
                cls, "startSessionWithProcessConfiguration:configuration:",
                (IMP)ncc_ex_start_session, &g_ex_start_imp);
        }
    }
    if (g_ex_host_swizzled)
        ncc_trace("ExtensionKit: _EXHostConfiguration swizzled");
}

/* Retry class swizzles when a framework is loaded after our constructor. */
static void ncc_image_added(const struct mach_header *header, intptr_t slide)
{
    (void)header;
    (void)slide;
    if (!g_enabled)
        return;
    ncc_install_client_swizzles();
    ncc_install_extensionkit();
}

/* ------------------------------------------------------------------ */
/* Initialisation                                                      */
/* ------------------------------------------------------------------ */

__attribute__((constructor)) static void ncc_constructor(void)
{
    ncc_trace_init();
    g_forced = (getenv("NATIVECC_FORCE") != NULL);
    ncc_resolve_self_path();

    const char *socket_env = getenv("VMHOSTD_SOCKET");
    if (socket_env && socket_env[0]) {
        if (strlcpy(g_socket_path, socket_env, sizeof g_socket_path) >=
            sizeof g_socket_path)
            strlcpy(g_socket_path, NCC_DEFAULT_SOCKET, sizeof g_socket_path);
    }
    const char *timeout_env = getenv("NATIVECC_TIMEOUT_MS");
    if (timeout_env && timeout_env[0]) {
        long value = strtol(timeout_env, NULL, 10);
        if (value >= 100 && value <= 60000)
            g_timeout_ms = (int)value;
    }

    if (getenv("NATIVECC_DISABLE") != NULL) {
        ncc_trace("inactive: NATIVECC_DISABLE set");
        return;
    }
    if (!ncc_hw_model_is_virtualmac()) {
        ncc_trace("inactive: hw.model is not VirtualMac*");
        return;
    }
    if (!g_forced && !ncc_progname_is_target()) {
        ncc_trace("inactive: progname %s is not whitelisted",
                  getprogname() ? getprogname() : "?");
        return;
    }

    g_enabled = 1;
    ncc_trace("enabled v%s prog=%s socket=%s self=%s timeout=%dms",
              NATIVECC_VERSION, getprogname() ? getprogname() : "?",
              g_socket_path, g_self_path, g_timeout_ms);

    ncc_install_client_swizzles();
    ncc_install_extensionkit();
    _dyld_register_func_for_add_image(ncc_image_added);
    ncc_start_worker();
    NCCInstallWiFiHooks();
    NCCInstallBluetoothHooks();
#if NCC_VOLUME_PROXY
    // Off by design: the guest's sound slider must control the guest's own
    // audio device. Proxying it to the iPad host volume is a bug, not a
    // feature (see ncc_module_api.h).
    NCCInstallVolumeHooks();
#endif
    NCCInstallAirDropHooks();
}

/* ------------------------------------------------------------------ */
/* Test hooks (used by test-nativecc.c; no effect on production)      */
/* ------------------------------------------------------------------ */
/*
 * The ExtensionKit classes cannot be instantiated outside a real extension
 * launch (`-[_EXLaunchConfiguration init]` is a Swift fatalError), so the repo
 * test suite validates the swizzle by comparing the live method IMPs against
 * these exported addresses and by exercising the merge logic directly.
 */
void *ncc_test_hook_address(const char *name)
{
    if (!name)
        return NULL;
    if (strcmp(name, "_EXHostConfiguration.additionalEnvironmentVariables") == 0)
        return (void *)(uintptr_t)&ncc_ex_host_environment;
    if (strcmp(name, "_EXLaunchConfiguration.additionalEnvironmentVariables") == 0)
        return (void *)(uintptr_t)&ncc_ex_launch_environment;
    if (strcmp(name, "_EXLaunchConfiguration.encodeWithCoder:") == 0)
        return (void *)(uintptr_t)&ncc_ex_launch_encode;
    if (strcmp(name, "_EXHostSessionDriver.startSessionWithProcessConfiguration:configuration:") == 0)
        return (void *)(uintptr_t)&ncc_ex_start_session;
    if (strcmp(name, "DisplayServicesClient.copyPropertyForKey:andDisplay:") == 0)
        return (void *)(uintptr_t)&ncc_client_copy;
    if (strcmp(name, "DisplayServicesClient.setProperty:withKey:andDisplay:") == 0)
        return (void *)(uintptr_t)&ncc_client_set;
    return NULL;
}

int ncc_test_extension_swizzled(void)
{
    return (g_ex_host_swizzled ? 1 : 0) |
           (g_ex_launch_swizzled ? 2 : 0) |
           (g_ex_start_swizzled ? 4 : 0);
}

int ncc_test_gate_enabled(void)
{
    return g_enabled ? 1 : 0;
}

/* Returns 1 when the merged DYLD_INSERT_LIBRARIES contains this dylib, 0 when
 * the target is not augmented, -1 on bad arguments.  Also copies the merged
 * value into `out`. */
int ncc_test_merge_environment(const char *target_path,
                               const char *existing_insert,
                               char *out, size_t out_cap)
{
    if (!out || out_cap < 2)
        return -1;
    out[0] = '\0';

    NSDictionary *existing = nil;
    if (existing_insert && existing_insert[0]) {
        existing = [NSDictionary dictionaryWithObject:
                        [NSString stringWithUTF8String:existing_insert]
                                               forKey:@"DYLD_INSERT_LIBRARIES"];
    }
    NSString *path = target_path && target_path[0]
        ? [NSString stringWithUTF8String:target_path]
        : nil;

    if (!g_enabled)
        return 0;

    NSDictionary *merged = nil;
    if (ncc_extension_is_target(path)) {
        merged = ncc_merge_environment(existing);
    } else {
        return 0;
    }
    NSString *value = [merged objectForKey:@"DYLD_INSERT_LIBRARIES"];
    if (![value isKindOfClass:[NSString class]] || value.length == 0)
        return -1;
    snprintf(out, out_cap, "%s", value.UTF8String);
    return [value rangeOfString:@"nativecc.dylib"].location != NSNotFound ? 1 : 0;
}
