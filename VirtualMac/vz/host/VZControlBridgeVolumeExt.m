#import "VZControlBridgeExtensions.h"

#import <AVFAudio/AVFAudio.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <pthread.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// Volume host capability extension (iPadOS host side of the control bridge).
//
// CLI-only in shipping builds: the guest's Control Center / Sound slider must
// control the guest's own virtual audio device, never the iPad host volume, so
// the nativecc volume module is no longer compiled by default (see
// nativecc/ncc_module_api.h, NCC_VOLUME_PROXY). These ops stay so vmhostctl
// and any future explicitly opted-in client can still reach the host volume.
// The guest side that used to call them is
// vz/guest/controlbridge/nativecc/modules/ncc_volume.m, which forwards the
// CoreAudio main-volume/mute properties here:
//
//   {"op":"volume.get"}                    -> {"value":0..1,"muted":bool}
//   {"op":"volume.set","value":0..1,       -> {"value":<read back>,
//    "muted":true?}                           "muted":<read back>}
//
// Implementation (iPadOS 15.7):
//   primary  : private AVSystemController
//              +[AVSystemController sharedAVSystemController]
//              -getVolume:forCategory:  / -setVolumeTo:forCategory:
//              -muted / -setMuted:       (when those selectors exist)
//   fallback : a hidden MPVolumeView's UISlider, created/read/written on the
//              main thread only (MediaPlayer is linked in the app target);
//              get-only final fallback is AVAudioSession.outputVolume.
//   every set is read back (poll for <=500 ms) before success is reported;
//   otherwise {"error":"volume_change_not_observed"} is returned.
//
// All private APIs are resolved at runtime (NSClassFromString / dlopen /
// respondsToSelector); when none is available the reply is
// {"error":"volume_unavailable"} and no stock state is touched.
//
// Threading: this file is called on the bridge's request thread (never the UI
// thread).  The MPVolumeView path is marshalled to the main queue with
// dispatch_sync; each block does only a few UIKit calls, so the main thread is
// never blocked for long.  This file is compiled as MRC (the app target has no
// -fobjc-arc).

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

static NSDictionary *CBVError(NSString *code)
{
    return @{ @"error" : code ?: @"volume_unavailable" };
}

static NSNumber *CBVNumber(id value)
{
    return [value isKindOfClass:NSNumber.class] ? (NSNumber *)value : nil;
}

static uint64_t CBVNowMilliseconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000);
}

static void CBVSleepMilliseconds(unsigned milliseconds)
{
    struct timespec request = {
        .tv_sec = (time_t)(milliseconds / 1000),
        .tv_nsec = (long)(milliseconds % 1000) * 1000000L
    };
    (void)nanosleep(&request, NULL);
}

static float CBVClampVolume(float volume)
{
    if (!isfinite(volume))
        return 0.0f;
    if (volume < 0.0f)
        return 0.0f;
    if (volume > 1.0f)
        return 1.0f;
    return volume;
}

static void CBVRunOnMainSync(dispatch_block_t block)
{
    if (pthread_main_np())
        block();
    else
        dispatch_sync(dispatch_get_main_queue(), block);
}

// ---------------------------------------------------------------------------
// Primary path: AVSystemController (private)
// ---------------------------------------------------------------------------

static NSString *CBVCategory(void)
{
    // AVSystemController's media volume category.  The private header exposes
    // this as AVSystemController_AudioCategoryNotificationParameter; the
    // literal value has been stable since iOS 7.
    return @"Audio/Video";
}

static Class CBVAVSystemControllerClass(void)
{
    static Class cached = Nil;
    if (cached != Nil)
        return cached;

    cached = NSClassFromString(@"AVSystemController");
    if (cached != Nil)
        return cached;

    // AVSystemController normally arrives with AVFoundation/MediaPlayer, but
    // the private framework that actually defines it differs between iOS
    // versions.  Probe the known homes without hard-linking anything.
    static const char *const paths[] = {
        "/System/Library/PrivateFrameworks/Celestial.framework/Celestial",
        "/System/Library/PrivateFrameworks/MediaExperience.framework/MediaExperience",
        "/System/Library/Frameworks/AVFoundation.framework/AVFoundation",
        "/System/Library/PrivateFrameworks/AVFCore.framework/AVFCore",
        NULL
    };
    for (int i = 0; paths[i] != NULL; i++)
        (void)dlopen(paths[i], RTLD_LAZY);

    cached = NSClassFromString(@"AVSystemController");
    return cached;
}

static id CBVSharedController(void)
{
    Class cls = CBVAVSystemControllerClass();
    if (cls == Nil)
        return nil;
    SEL selector = NSSelectorFromString(@"sharedAVSystemController");
    if (![cls respondsToSelector:selector])
        return nil;
    id controller = ((id (*)(id, SEL))objc_msgSend)(cls, selector);
    if (controller == nil || ![controller isKindOfClass:[NSObject class]])
        return nil;
    return controller;
}

static BOOL CBVAVSystemControllerRead(float *outVolume, BOOL *outMuted)
{
    id controller = CBVSharedController();
    if (controller == nil)
        return NO;
    SEL getSelector = NSSelectorFromString(@"getVolume:forCategory:");
    if (![controller respondsToSelector:getSelector])
        return NO;

    float volume = -1.0f;
    BOOL ok = ((BOOL (*)(id, SEL, float *, id))objc_msgSend)(
        controller, getSelector, &volume, CBVCategory());
    if (!ok || !isfinite(volume))
        return NO;
    volume = CBVClampVolume(volume);
    if (outVolume != NULL)
        *outVolume = volume;

    if (outMuted != NULL) {
        BOOL muted = NO;
        SEL mutedSelector = NSSelectorFromString(@"muted");
        SEL isMutedSelector = NSSelectorFromString(@"isMuted");
        if ([controller respondsToSelector:mutedSelector]) {
            muted = ((BOOL (*)(id, SEL))objc_msgSend)(controller, mutedSelector);
        } else if ([controller respondsToSelector:isMutedSelector]) {
            muted = ((BOOL (*)(id, SEL))objc_msgSend)(controller,
                                                     isMutedSelector);
        } else {
            muted = volume <= 0.001f;
        }
        *outMuted = muted;
    }
    return YES;
}

// mutedFlag: -1 = do not touch mute, 0 = unmute, 1 = mute.
static BOOL CBVAVSystemControllerWrite(float volume, int mutedFlag)
{
    id controller = CBVSharedController();
    if (controller == nil)
        return NO;

    BOOL performed = NO;
    if (mutedFlag >= 0) {
        SEL setMutedSelector = NSSelectorFromString(@"setMuted:");
        if ([controller respondsToSelector:setMutedSelector]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(controller, setMutedSelector,
                                                   mutedFlag != 0);
            performed = YES;
        }
    }

    SEL setSelector = NSSelectorFromString(@"setVolumeTo:forCategory:");
    if ([controller respondsToSelector:setSelector]) {
        BOOL ok = ((BOOL (*)(id, SEL, float, id))objc_msgSend)(
            controller, setSelector, volume, CBVCategory());
        if (ok)
            performed = YES;
    }
    return performed;
}

// ---------------------------------------------------------------------------
// Read-only fallback: AVAudioSession.outputVolume (public)
// ---------------------------------------------------------------------------

static BOOL CBVAVAudioSessionRead(float *outVolume)
{
    Class cls = NSClassFromString(@"AVAudioSession");
    if (cls == Nil)
        return NO;
    SEL sharedSelector = NSSelectorFromString(@"sharedInstance");
    if (![cls respondsToSelector:sharedSelector])
        return NO;
    id session = ((id (*)(id, SEL))objc_msgSend)(cls, sharedSelector);
    if (session == nil)
        return NO;
    SEL volumeSelector = NSSelectorFromString(@"outputVolume");
    if (![session respondsToSelector:volumeSelector])
        return NO;
    float volume = ((float (*)(id, SEL))objc_msgSend)(session, volumeSelector);
    if (!isfinite(volume))
        return NO;
    if (outVolume != NULL)
        *outVolume = CBVClampVolume(volume);
    return YES;
}

// ---------------------------------------------------------------------------
// Fallback: hidden MPVolumeView slider (main thread only)
// ---------------------------------------------------------------------------

static UISlider *CBVSliderMainThread(void)
{
    static MPVolumeView *view = nil;
    static UISlider *slider = nil;
    if (slider != nil)
        return slider;

    UIWindow *window = nil;
    NSArray<UIWindow *> *windows = [UIApplication sharedApplication].windows;
    for (UIWindow *candidate in windows) {
        if (candidate.isKeyWindow) {
            window = candidate;
            break;
        }
    }
    if (window == nil && windows.count > 0)
        window = windows.firstObject;
    if (window == nil) {
        window = [[UIWindow alloc] initWithFrame:CGRectMake(-10.0, -10.0, 1.0, 1.0)];
        window.hidden = NO;
    }

    view = [[MPVolumeView alloc] initWithFrame:CGRectMake(-10.0, -10.0, 32.0, 32.0)];
    view.alpha = 0.01f;
    view.userInteractionEnabled = NO;
    [window addSubview:view];
    [view layoutIfNeeded];

    for (UIView *candidate in view.subviews) {
        if ([candidate isKindOfClass:[UISlider class]]) {
            slider = (UISlider *)candidate;
            break;
        }
    }
    if (slider == nil) {
        // iOS 15 nests the slider one level deeper in some layouts.
        for (UIView *candidate in view.subviews) {
            for (UIView *nested in candidate.subviews) {
                if ([nested isKindOfClass:[UISlider class]]) {
                    slider = (UISlider *)nested;
                    break;
                }
            }
            if (slider != nil)
                break;
        }
    }
    return slider;
}

static BOOL CBVSliderRead(float *outVolume)
{
    __block BOOL found = NO;
    __block float value = 0.0f;
    CBVRunOnMainSync(^{
        UISlider *slider = CBVSliderMainThread();
        if (slider != nil) {
            value = CBVClampVolume(slider.value);
            found = YES;
        }
    });
    if (found && outVolume != NULL)
        *outVolume = value;
    return found;
}

static BOOL CBVSliderWrite(float volume)
{
    __block BOOL performed = NO;
    CBVRunOnMainSync(^{
        UISlider *slider = CBVSliderMainThread();
        if (slider == nil)
            return;
        slider.value = CBVClampVolume(volume);
        [slider sendActionsForControlEvents:UIControlEventValueChanged];
        performed = YES;
    });
    return performed;
}

// ---------------------------------------------------------------------------
// Combined read / write
// ---------------------------------------------------------------------------

static BOOL CBVReadVolume(float *outVolume, BOOL *outMuted, const char **outAPI)
{
    if (CBVAVSystemControllerRead(outVolume, outMuted)) {
        if (outAPI != NULL)
            *outAPI = "avsystemcontroller";
        return YES;
    }
    float volume = 0.0f;
    if (CBVSliderRead(&volume)) {
        if (outVolume != NULL)
            *outVolume = volume;
        if (outMuted != NULL)
            *outMuted = volume <= 0.001f;
        if (outAPI != NULL)
            *outAPI = "mpvolumeview";
        return YES;
    }
    if (CBVAVAudioSessionRead(&volume)) {
        if (outVolume != NULL)
            *outVolume = volume;
        if (outMuted != NULL)
            *outMuted = volume <= 0.001f;
        if (outAPI != NULL)
            *outAPI = "avaudiosession";
        return YES;
    }
    return NO;
}

static BOOL CBVWriteVolume(float volume, int mutedFlag, const char **outAPI)
{
    if (CBVAVSystemControllerWrite(volume, mutedFlag)) {
        if (outAPI != NULL)
            *outAPI = "avsystemcontroller";
        return YES;
    }
    if (CBVSliderWrite(volume)) {
        if (outAPI != NULL)
            *outAPI = "mpvolumeview";
        return YES;
    }
    return NO;
}

// ---------------------------------------------------------------------------
// Operations
// ---------------------------------------------------------------------------

static NSDictionary *CBVGetOperation(void)
{
    float volume = 0.0f;
    BOOL muted = NO;
    const char *api = NULL;
    if (!CBVReadVolume(&volume, &muted, &api))
        return CBVError(@"volume_unavailable");
    return @{ @"value" : @(volume), @"muted" : @(muted) };
}

static NSDictionary *CBVSetOperation(NSDictionary *request)
{
    NSNumber *requestedValue = CBVNumber(request[@"value"]);
    NSNumber *requestedMuted = CBVNumber(request[@"muted"]);
    if (requestedValue == nil && requestedMuted == nil)
        return CBVError(@"bad_request");

    float target = 0.0f;
    if (requestedValue != nil) {
        target = CBVClampVolume((float)requestedValue.doubleValue);
    } else {
        float current = 0.0f;
        BOOL currentMuted = NO;
        if (!CBVReadVolume(&current, &currentMuted, NULL))
            return CBVError(@"volume_unavailable");
        target = current;
    }
    int mutedFlag = -1;
    if (requestedMuted != nil)
        mutedFlag = requestedMuted.boolValue ? 1 : 0;

    const char *writeAPI = NULL;
    if (!CBVWriteVolume(target, mutedFlag, &writeAPI))
        return CBVError(@"volume_unavailable");

    // Read back (the audio stack applies volume asynchronously).  Accept the
    // write only when the observed value/mute state matches what was asked.
    BOOL wantMuted = (mutedFlag >= 0) ? (mutedFlag != 0) : (target <= 0.001f);
    BOOL observed = NO;
    float readbackVolume = target;
    BOOL readbackMuted = wantMuted;
    uint64_t deadline = CBVNowMilliseconds() + 500;
    for (;;) {
        float volume = 0.0f;
        BOOL muted = NO;
        if (CBVReadVolume(&volume, &muted, NULL)) {
            readbackVolume = volume;
            readbackMuted = muted;
            BOOL volumeMatches = wantMuted ? (volume <= 0.02f)
                                           : (fabsf(volume - target) <= 0.02f);
            BOOL muteMatches = (mutedFlag < 0) ? YES : (muted == wantMuted);
            if (volumeMatches && muteMatches) {
                observed = YES;
                break;
            }
        }
        if (CBVNowMilliseconds() >= deadline)
            break;
        CBVSleepMilliseconds(50);
    }

    if (!observed)
        return CBVError(@"volume_change_not_observed");
    return @{ @"value" : @(readbackVolume), @"muted" : @(readbackMuted) };
}

NSDictionary *CBVolumeExtPerform(NSString *operation, NSDictionary *request)
{
    if (![operation isKindOfClass:NSString.class] || operation.length == 0)
        return nil;
    if (![request isKindOfClass:NSDictionary.class])
        request = nil;

    if ([operation isEqualToString:@"volume.get"])
        return CBVGetOperation();
    if ([operation isEqualToString:@"volume.set"])
        return CBVSetOperation(request ?: @{});
    return nil;
}
