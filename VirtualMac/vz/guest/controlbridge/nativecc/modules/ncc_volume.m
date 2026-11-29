/*
 * nativecc module: Volume proxy (Control Center sound slider / output volume).
 *
 * The Control Center sound slider runs inside the ExtensionKit extension
 * `/System/Library/ExtensionKit/Extensions/Sound.appex` (progname "Sound"), and
 * Control Center itself can also touch the same CoreAudio properties.  Both are
 * injected with this dylib by the generalized ExtensionKit environment hop
 * (see nativecc.m), so this module installs hooks in {ControlCenter, Sound}
 * only (any other process is left untouched: NCCModuleEligible() is true there
 * too because the dylib self-gate whitelists other capabilities' processes).
 *
 * Verified with the real Sound.appex binary (otool/nm, arm64e slice):
 *   - `-[AppleSound_AudioDevice level]` / `-setLevel:` use the raw CoreAudio
 *     property selector 'vmvc' = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
 *     (Float32, element 0, output scope, data size 4);
 *   - `-[AppleSound_AudioDevice isMuted]` / `-setMute:` use selector 'mute' =
 *     kAudioDevicePropertyMute (UInt32, elements 0/1/2);
 *   - `-balance` uses 'vmbc' (virtual main balance) which must stay native;
 *   - the helper calls are AudioObjectHasProperty, AudioObjectGetPropertyData-
 *     Size, AudioObjectIsPropertySettable, AudioObjectGetPropertyData and
 *     AudioObjectSetPropertyData, which is exactly the surface interposed here.
 *   - 'volm' (kAudioDevicePropertyVolumeScalar) and 'vold' (kAudioDeviceProperty-
 *     VolumeDecibels) are also intercepted for System Settings / other clients.
 *
 * Behaviour
 * ---------
 *   get  -> cached host value           ({"op":"volume.get"} -> {value, muted})
 *   set  -> clamp + debounce + async    ({"op":"volume.set"} -> {value, muted})
 *   everything else, including balance/device selection/streams, is forwarded
 *   verbatim to the real CoreAudio implementation.
 *
 * The interposed getters NEVER perform socket I/O: they only read the cache
 * filled by a background worker (initial fetch + 1.5 s refresh), so the audio
 * server thread is never blocked.  While the daemon/host is unavailable
 * (never answered yet, or stopped answering) every replacement calls the
 * original CoreAudio function instead - the guest keeps stock behaviour.
 *
 * The `__interpose` replacee slot keeps the original function address; calling
 * dlsym() here would return the replacement again (dyld applies interposition
 * to dlsym on this OS).
 */

#import "../ncc_module_api.h"

#if NCC_VOLUME_PROXY

#import <CoreAudio/CoreAudio.h>

#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* FourCC property selectors (values from CoreAudio/AudioHardware.h and
 * AudioToolbox/AudioHardwareService.h; spelled out so this module does not
 * depend on deprecated enum names). */
#define NCC_CC(a, b, c, d) \
    ((uint32_t)((((uint32_t)(a)) << 24) | (((uint32_t)(b)) << 16) | \
                (((uint32_t)(c)) << 8) | ((uint32_t)(d))))

#define NCC_SEL_VOLUME_SCALAR       NCC_CC('v', 'o', 'l', 'm')
#define NCC_SEL_VOLUME_DECIBELS     NCC_CC('v', 'o', 'l', 'd')
#define NCC_SEL_VIRTUAL_MAIN_VOLUME NCC_CC('v', 'm', 'v', 'c')
#define NCC_SEL_MUTE                NCC_CC('m', 'u', 't', 'e')

#define NCC_DEFAULT_TIMEOUT 2.0
#define NCC_POLL_MS         1500
#define NCC_DEBOUNCE_MS     25
#define NCC_TICK_MS         300

/* ------------------------------------------------------------------ */
/* Original CoreAudio entry points (via __interpose replacee slots)    */
/* ------------------------------------------------------------------ */

typedef struct {
    const void *replacement;
    const void *replacee;
} ncc_vol_interpose_tuple;

#define NCC_VOL_INTERPOSE(repl, orig)                                        \
    __attribute__((used)) static ncc_vol_interpose_tuple                     \
    ncc_vol_interpose_##orig __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(uintptr_t)&repl, (const void *)(uintptr_t)&orig      \
    }

#define NCC_VOL_ORIG(tuple) ((const void *)(tuple).replacee)

static OSStatus ncc_vol_get(AudioObjectID inObjectID,
                            const AudioObjectPropertyAddress *inAddress,
                            UInt32 inQualifierDataSize,
                            const void *inQualifierData,
                            UInt32 *ioDataSize, void *outData);
static OSStatus ncc_vol_set(AudioObjectID inObjectID,
                            const AudioObjectPropertyAddress *inAddress,
                            UInt32 inQualifierDataSize,
                            const void *inQualifierData,
                            UInt32 inDataSize, const void *inData);
static Boolean ncc_vol_has(AudioObjectID inObjectID,
                           const AudioObjectPropertyAddress *inAddress);
static OSStatus ncc_vol_settable(AudioObjectID inObjectID,
                                 const AudioObjectPropertyAddress *inAddress,
                                 Boolean *outSettable);
static OSStatus ncc_vol_size(AudioObjectID inObjectID,
                             const AudioObjectPropertyAddress *inAddress,
                             UInt32 inQualifierDataSize,
                             const void *inQualifierData, UInt32 *ioDataSize);

NCC_VOL_INTERPOSE(ncc_vol_get, AudioObjectGetPropertyData);
NCC_VOL_INTERPOSE(ncc_vol_set, AudioObjectSetPropertyData);
NCC_VOL_INTERPOSE(ncc_vol_has, AudioObjectHasProperty);
NCC_VOL_INTERPOSE(ncc_vol_settable, AudioObjectIsPropertySettable);
NCC_VOL_INTERPOSE(ncc_vol_size, AudioObjectGetPropertyDataSize);

/* Original function pointers (populated at load by dyld). */
static OSStatus (*ncc_real_get)(AudioObjectID, const AudioObjectPropertyAddress *,
                                UInt32, const void *, UInt32 *, void *);
static OSStatus (*ncc_real_set)(AudioObjectID, const AudioObjectPropertyAddress *,
                                UInt32, const void *, UInt32, const void *);
static Boolean (*ncc_real_has)(AudioObjectID,
                               const AudioObjectPropertyAddress *);
static OSStatus (*ncc_real_settable)(AudioObjectID,
                                     const AudioObjectPropertyAddress *,
                                     Boolean *);
static OSStatus (*ncc_real_size)(AudioObjectID, const AudioObjectPropertyAddress *,
                                 UInt32, const void *, UInt32 *);

static void ncc_vol_resolve_originals(void)
{
    if (!ncc_real_get)
        ncc_real_get = (OSStatus (*)(AudioObjectID,
                                     const AudioObjectPropertyAddress *,
                                     UInt32, const void *, UInt32 *, void *))
            NCC_VOL_ORIG(ncc_vol_interpose_AudioObjectGetPropertyData);
    if (!ncc_real_set)
        ncc_real_set = (OSStatus (*)(AudioObjectID,
                                     const AudioObjectPropertyAddress *,
                                     UInt32, const void *, UInt32, const void *))
            NCC_VOL_ORIG(ncc_vol_interpose_AudioObjectSetPropertyData);
    if (!ncc_real_has)
        ncc_real_has = (Boolean (*)(AudioObjectID,
                                    const AudioObjectPropertyAddress *))
            NCC_VOL_ORIG(ncc_vol_interpose_AudioObjectHasProperty);
    if (!ncc_real_settable)
        ncc_real_settable = (OSStatus (*)(AudioObjectID,
                                          const AudioObjectPropertyAddress *,
                                          Boolean *))
            NCC_VOL_ORIG(ncc_vol_interpose_AudioObjectIsPropertySettable);
    if (!ncc_real_size)
        ncc_real_size = (OSStatus (*)(AudioObjectID,
                                      const AudioObjectPropertyAddress *,
                                      UInt32, const void *, UInt32 *))
            NCC_VOL_ORIG(ncc_vol_interpose_AudioObjectGetPropertyDataSize);
}

/* ------------------------------------------------------------------ */
/* State                                                               */
/* ------------------------------------------------------------------ */

typedef enum {
    NCC_VOL_PROP_OTHER = 0,
    NCC_VOL_PROP_SCALAR,     /* 'vmvc' / 'volm', Float32 */
    NCC_VOL_PROP_DECIBELS,   /* 'vold', Float32, converted to/from scalar */
    NCC_VOL_PROP_MUTE,       /* 'mute', UInt32 */
} ncc_vol_prop;

static int g_active = 0;             /* installed in this process          */
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cond;
static int g_ready = 0;              /* daemon answered at least once      */
static int g_have_value = 0;         /* cache holds a host value           */
static double g_volume = 0.5;        /* host main volume, 0..1             */
static int g_muted = 0;              /* host mute flag                     */
static AudioObjectID g_default_output = 0;
static double g_desired_volume = 0.5;
static int g_desired_muted = -1;     /* -1: no pending mute change         */
static uint64_t g_generation = 0;
static uint64_t g_sent_generation = 0;
static int g_worker_started = 0;
static int g_stop = 0;

static uint64_t ncc_vol_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000);
}

static ncc_vol_prop ncc_vol_classify(const AudioObjectPropertyAddress *address)
{
    if (!address)
        return NCC_VOL_PROP_OTHER;
    if (address->mScope != kAudioObjectPropertyScopeGlobal &&
        address->mScope != kAudioObjectPropertyScopeOutput)
        return NCC_VOL_PROP_OTHER;
    switch (address->mSelector) {
    case NCC_SEL_VIRTUAL_MAIN_VOLUME:
    case NCC_SEL_VOLUME_SCALAR:
        return NCC_VOL_PROP_SCALAR;
    case NCC_SEL_VOLUME_DECIBELS:
        return NCC_VOL_PROP_DECIBELS;
    case NCC_SEL_MUTE:
        return NCC_VOL_PROP_MUTE;
    default:
        return NCC_VOL_PROP_OTHER;
    }
}

static int ncc_vol_device_is_default(AudioObjectID device)
{
    pthread_mutex_lock(&g_lock);
    AudioObjectID expected = g_default_output;
    pthread_mutex_unlock(&g_lock);
    if (expected == 0)
        return 0;
    if (device == expected)
        return 1;
    /* A few clients use kAudioObjectUnknown for "default device". */
    return device == kAudioObjectUnknown;
}

/* Returns 1 and fills *volume/*muted from the cache when available. */
static int ncc_vol_cached(double *volume, int *muted)
{
    int available = 0;
    pthread_mutex_lock(&g_lock);
    available = g_active && g_ready && g_have_value;
    if (volume)
        *volume = g_volume;
    if (muted)
        *muted = g_muted;
    pthread_mutex_unlock(&g_lock);
    return available;
}

static double ncc_vol_scalar_to_decibels(double volume)
{
    if (volume <= 0.0)
        return -96.0;
    double db = 20.0 * log10(volume);
    if (db < -96.0)
        db = -96.0;
    return db;
}

static double ncc_vol_decibels_to_scalar(double db)
{
    if (db <= -96.0)
        return 0.0;
    return pow(10.0, db / 20.0);
}

/* ------------------------------------------------------------------ */
/* Request helper                                                      */
/* ------------------------------------------------------------------ */

static int ncc_vol_fetch_default_output(void)
{
    if (!ncc_real_get)
        return 0;
    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectID device = 0;
    UInt32 size = (UInt32)sizeof device;
    OSStatus status = ncc_real_get(kAudioObjectSystemObject, &address, 0, NULL,
                                   &size, &device);
    if (status != noErr || size != sizeof device || device == 0)
        return 0;
    pthread_mutex_lock(&g_lock);
    g_default_output = device;
    pthread_mutex_unlock(&g_lock);
    return 1;
}

static NSDictionary *ncc_vol_request(NSDictionary *request)
{
    return NCCModuleRequest(request, NCC_DEFAULT_TIMEOUT);
}

static void ncc_vol_apply_reply(NSDictionary *reply)
{
    if (![reply isKindOfClass:[NSDictionary class]]) {
        pthread_mutex_lock(&g_lock);
        g_ready = 0;
        pthread_mutex_unlock(&g_lock);
        return;
    }
    id error = reply[@"error"];
    if (error != nil && error != [NSNull null]) {
        pthread_mutex_lock(&g_lock);
        g_ready = 0;
        pthread_mutex_unlock(&g_lock);
        NCCModuleLog(@"Volume: host error %@", error);
        return;
    }
    NSNumber *value = reply[@"value"];
    NSNumber *muted = reply[@"muted"];
    pthread_mutex_lock(&g_lock);
    if ([value isKindOfClass:[NSNumber class]]) {
        double volume = [value doubleValue];
        if (volume < 0.0) volume = 0.0;
        if (volume > 1.0) volume = 1.0;
        g_volume = volume;
        g_have_value = 1;
        g_ready = 1;
    }
    if ([muted isKindOfClass:[NSNumber class]])
        g_muted = [muted boolValue] ? 1 : 0;
    pthread_mutex_unlock(&g_lock);
}

/* ------------------------------------------------------------------ */
/* Background worker: initial fetch, 1.5 s refresh, debounced writes   */
/* ------------------------------------------------------------------ */

static void *ncc_vol_worker_main(void *argument)
{
    (void)argument;
    ncc_vol_resolve_originals();
    ncc_vol_fetch_default_output();
    @autoreleasepool {
        ncc_vol_apply_reply(ncc_vol_request(@{ @"op" : @"volume.get" }));
    }
    uint64_t nextPoll = ncc_vol_now_ms() + NCC_POLL_MS;

    for (;;) {
        pthread_mutex_lock(&g_lock);
        if (g_stop) {
            pthread_mutex_unlock(&g_lock);
            break;
        }
        struct timespec deadline;
        clock_gettime(CLOCK_REALTIME, &deadline);
        deadline.tv_nsec += (long)NCC_TICK_MS * 1000000L;
        if (deadline.tv_nsec >= 1000000000L) {
            deadline.tv_sec += 1;
            deadline.tv_nsec -= 1000000000L;
        }
        (void)pthread_cond_timedwait(&g_cond, &g_lock, &deadline);
        int stop = g_stop;
        uint64_t generation = g_generation;
        uint64_t sent = g_sent_generation;
        pthread_mutex_unlock(&g_lock);
        if (stop)
            break;

        if (generation != sent) {
            /* Coalesce a slider drag: send at most one write per 25 ms. */
            usleep(NCC_DEBOUNCE_MS * 1000);

            pthread_mutex_lock(&g_lock);
            generation = g_generation;
            sent = g_sent_generation;
            double desired = g_desired_volume;
            int desiredMuted = g_desired_muted;
            int ready = g_ready;
            int haveValue = g_have_value;
            double cached = g_volume;
            pthread_mutex_unlock(&g_lock);

            if (generation == sent)
                continue;
            if (!ready || !haveValue) {
                pthread_mutex_lock(&g_lock);
                g_sent_generation = generation;
                pthread_mutex_unlock(&g_lock);
                NCCModuleLog(@"Volume: dropping pending write (host unavailable)");
                continue;
            }
            (void)cached;

            NSMutableDictionary *request = [NSMutableDictionary dictionary];
            request[@"op"] = @"volume.set";
            request[@"value"] = @(desired);
            if (desiredMuted >= 0)
                request[@"muted"] = [NSNumber numberWithBool:(desiredMuted != 0)];
            @autoreleasepool {
                NSDictionary *reply = ncc_vol_request(request);
                if (reply != nil) {
                    pthread_mutex_lock(&g_lock);
                    g_sent_generation = generation;
                    pthread_mutex_unlock(&g_lock);
                    ncc_vol_apply_reply(reply);
                    NCCModuleLog(@"Volume: set %.3f muted=%d -> %@", desired,
                                 desiredMuted, reply);
                    nextPoll = ncc_vol_now_ms() + NCC_POLL_MS;
                } else {
                    pthread_mutex_lock(&g_lock);
                    g_sent_generation = generation;
                    g_ready = 0;
                    pthread_mutex_unlock(&g_lock);
                    NCCModuleLog(@"Volume: write failed (host unavailable)");
                    nextPoll = ncc_vol_now_ms() + 1000;
                }
            }
        } else if (ncc_vol_now_ms() >= nextPoll) {
            ncc_vol_fetch_default_output();
            @autoreleasepool {
                ncc_vol_apply_reply(ncc_vol_request(@{ @"op" : @"volume.get" }));
            }
            nextPoll = ncc_vol_now_ms() + NCC_POLL_MS;
        }
    }
    return NULL;
}

static void ncc_vol_start_worker(void)
{
    pthread_mutex_lock(&g_lock);
    if (g_worker_started) {
        pthread_mutex_unlock(&g_lock);
        return;
    }
    g_worker_started = 1;
    pthread_mutex_unlock(&g_lock);

    pthread_t thread;
    if (pthread_create(&thread, NULL, ncc_vol_worker_main, NULL) != 0) {
        pthread_mutex_lock(&g_lock);
        g_worker_started = 0;
        pthread_mutex_unlock(&g_lock);
        NCCModuleLog(@"Volume: cannot start worker");
        return;
    }
    pthread_detach(thread);
}

/* ------------------------------------------------------------------ */
/* Interposed CoreAudio functions                                      */
/* ------------------------------------------------------------------ */

static OSStatus ncc_vol_forward_get(AudioObjectID inObjectID,
                                    const AudioObjectPropertyAddress *inAddress,
                                    UInt32 inQualifierDataSize,
                                    const void *inQualifierData,
                                    UInt32 *ioDataSize, void *outData)
{
    return ncc_real_get(inObjectID, inAddress, inQualifierDataSize,
                        inQualifierData, ioDataSize, outData);
}

static OSStatus ncc_vol_forward_set(AudioObjectID inObjectID,
                                    const AudioObjectPropertyAddress *inAddress,
                                    UInt32 inQualifierDataSize,
                                    const void *inQualifierData,
                                    UInt32 inDataSize, const void *inData)
{
    return ncc_real_set(inObjectID, inAddress, inQualifierDataSize,
                        inQualifierData, inDataSize, inData);
}

static OSStatus ncc_vol_get(AudioObjectID inObjectID,
                            const AudioObjectPropertyAddress *inAddress,
                            UInt32 inQualifierDataSize,
                            const void *inQualifierData,
                            UInt32 *ioDataSize, void *outData)
{
    ncc_vol_resolve_originals();
    if (!g_active || inAddress == NULL ||
        ncc_vol_classify(inAddress) == NCC_VOL_PROP_OTHER ||
        !ncc_vol_device_is_default(inObjectID)) {
        return ncc_vol_forward_get(inObjectID, inAddress, inQualifierDataSize,
                                   inQualifierData, ioDataSize, outData);
    }

    double volume = 0.0;
    int muted = 0;
    if (!ncc_vol_cached(&volume, &muted)) {
        NCCModuleLog(@"Volume: get %c%c%c%c fallback (no host value)",
                     (char)(inAddress->mSelector >> 24),
                     (char)(inAddress->mSelector >> 16),
                     (char)(inAddress->mSelector >> 8),
                     (char)inAddress->mSelector);
        return ncc_vol_forward_get(inObjectID, inAddress, inQualifierDataSize,
                                   inQualifierData, ioDataSize, outData);
    }

    ncc_vol_prop kind = ncc_vol_classify(inAddress);
    if (kind == NCC_VOL_PROP_MUTE) {
        UInt32 value = muted ? 1u : 0u;
        UInt32 requested = ioDataSize ? *ioDataSize : 0;
        if (requested < sizeof value) {
            if (ioDataSize)
                *ioDataSize = (UInt32)sizeof value;
            return kAudioHardwareBadPropertySizeError;
        }
        if (outData)
            memcpy(outData, &value, sizeof value);
        if (ioDataSize)
            *ioDataSize = (UInt32)sizeof value;
        return noErr;
    }

    float scalar = (float)volume;
    if (kind == NCC_VOL_PROP_DECIBELS)
        scalar = (float)ncc_vol_scalar_to_decibels(volume);
    UInt32 requested = ioDataSize ? *ioDataSize : 0;
    if (requested < sizeof scalar) {
        if (ioDataSize)
            *ioDataSize = (UInt32)sizeof scalar;
        return kAudioHardwareBadPropertySizeError;
    }
    if (outData)
        memcpy(outData, &scalar, sizeof scalar);
    if (ioDataSize)
        *ioDataSize = (UInt32)sizeof scalar;
    return noErr;
}

static OSStatus ncc_vol_set(AudioObjectID inObjectID,
                            const AudioObjectPropertyAddress *inAddress,
                            UInt32 inQualifierDataSize,
                            const void *inQualifierData,
                            UInt32 inDataSize, const void *inData)
{
    ncc_vol_resolve_originals();
    if (!g_active || inAddress == NULL || inData == NULL ||
        ncc_vol_classify(inAddress) == NCC_VOL_PROP_OTHER ||
        !ncc_vol_device_is_default(inObjectID)) {
        return ncc_vol_forward_set(inObjectID, inAddress, inQualifierDataSize,
                                   inQualifierData, inDataSize, inData);
    }

    double volume = 0.0;
    int muted = 0;
    if (!ncc_vol_cached(&volume, &muted)) {
        if (getenv("NATIVECC_VOLUME_NO_FALLBACK") != NULL) {
            /* Test hook: never touch the guest's real volume when the host
             * value is not known yet. */
            NCCModuleLog(@"Volume: set rejected (no host value, no-fallback)");
            return kAudioHardwareUnspecifiedError;
        }
        NCCModuleLog(@"Volume: set fallback (no host value)");
        return ncc_vol_forward_set(inObjectID, inAddress, inQualifierDataSize,
                                   inQualifierData, inDataSize, inData);
    }

    ncc_vol_prop kind = ncc_vol_classify(inAddress);
    double target = volume;
    int targetMuted = muted;
    if (kind == NCC_VOL_PROP_MUTE) {
        if (inDataSize < sizeof(UInt32))
            return kAudioHardwareBadPropertySizeError;
        UInt32 value = 0;
        memcpy(&value, inData, sizeof value);
        targetMuted = value != 0;
        if (targetMuted && volume <= 0.0)
            target = volume;
    } else {
        if (inDataSize < sizeof(Float32))
            return kAudioHardwareBadPropertySizeError;
        Float32 raw = 0.0f;
        memcpy(&raw, inData, sizeof raw);
        if (kind == NCC_VOL_PROP_DECIBELS)
            target = ncc_vol_decibels_to_scalar((double)raw);
        else
            target = (double)raw;
        if (target < 0.0) target = 0.0;
        if (target > 1.0) target = 1.0;
        /* Raising the volume from a muted state unmutes, like the real keys. */
        if (targetMuted && target > 0.0)
            targetMuted = 0;
    }

    pthread_mutex_lock(&g_lock);
    g_desired_volume = target;
    g_desired_muted = targetMuted;
    g_volume = target;
    g_muted = targetMuted;
    g_generation++;
    pthread_cond_signal(&g_cond);
    pthread_mutex_unlock(&g_lock);

    NCCModuleLog(@"Volume: set queued value=%.3f muted=%d", target, targetMuted);
    return noErr;
}

static Boolean ncc_vol_has(AudioObjectID inObjectID,
                           const AudioObjectPropertyAddress *inAddress)
{
    ncc_vol_resolve_originals();
    if (g_active && inAddress != NULL &&
        ncc_vol_classify(inAddress) != NCC_VOL_PROP_OTHER &&
        ncc_vol_device_is_default(inObjectID)) {
        return true;
    }
    return ncc_real_has(inObjectID, inAddress);
}

static OSStatus ncc_vol_settable(AudioObjectID inObjectID,
                                 const AudioObjectPropertyAddress *inAddress,
                                 Boolean *outSettable)
{
    ncc_vol_resolve_originals();
    if (g_active && inAddress != NULL &&
        ncc_vol_classify(inAddress) != NCC_VOL_PROP_OTHER &&
        ncc_vol_device_is_default(inObjectID)) {
        if (outSettable)
            *outSettable = true;
        return noErr;
    }
    return ncc_real_settable(inObjectID, inAddress, outSettable);
}

static OSStatus ncc_vol_size(AudioObjectID inObjectID,
                             const AudioObjectPropertyAddress *inAddress,
                             UInt32 inQualifierDataSize,
                             const void *inQualifierData, UInt32 *ioDataSize)
{
    ncc_vol_resolve_originals();
    if (g_active && inAddress != NULL &&
        ncc_vol_classify(inAddress) != NCC_VOL_PROP_OTHER &&
        ncc_vol_device_is_default(inObjectID)) {
        if (ioDataSize)
            *ioDataSize = (UInt32)sizeof(Float32);
        return noErr;
    }
    return ncc_real_size(inObjectID, inAddress, inQualifierDataSize,
                         inQualifierData, ioDataSize);
}

/* ------------------------------------------------------------------ */
/* Module entry points                                                 */
/* ------------------------------------------------------------------ */

void NCCInstallVolumeHooks(void)
{
    if (!NCCModuleEligible())
        return;
    /* Install only in the two processes whose UI reads/writes the default
     * output volume.  NATIVECC_FORCE=1 (test-only, set by the harness) bypasses
     * the program-name check exactly like nativecc.m's self-gate. */
    const char *program = NCCModuleProgramName();
    BOOL forced = getenv("NATIVECC_FORCE") != NULL;
    if (!forced && strcmp(program, "ControlCenter") != 0 &&
        strcmp(program, "Sound") != 0)
        return;
    if (g_active)
        return;

    pthread_cond_init(&g_cond, NULL);
    ncc_vol_resolve_originals();
    ncc_vol_fetch_default_output();
    g_active = 1;
    if (forced) {
        @autoreleasepool {
            ncc_vol_apply_reply(ncc_vol_request(@{ @"op" : @"volume.get" }));
        }
    }
    ncc_vol_start_worker();
    NCCModuleLog(@"Volume: hooks installed prog=%s device=%u",
                 program, (unsigned)g_default_output);
}

void NCCVolumeSelfTest(void)
{
    if (!NCCModuleEligible())
        return;
    NCCModuleLog(@"Volume: self-test prog=%s active=%d ready=%d value=%.3f",
                 NCCModuleProgramName(), g_active, g_ready, g_volume);
}

#endif /* NCC_VOLUME_PROXY */
