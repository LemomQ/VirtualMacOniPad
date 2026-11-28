/*
 * test-ncc-volume.c - harness for the nativecc volume module.
 *
 * Runs as an arm64e test executable with
 *   DYLD_INSERT_LIBRARIES=nativecc.dylib NATIVECC_FORCE=1
 *   VMHOSTD_SOCKET=/tmp/mock-vol.sock
 * and calls the *real* CoreAudio AudioObject* APIs.  The dylib's
 * __DATA,__interpose entries redirect the volume families to the mock control
 * bridge; anything else (device lists, streams, names, ...) must be forwarded
 * to the real implementation untouched.
 *
 * Modes:
 *   selftest-load             print LOADED
 *   get <sel>                 get property (sel = vmvc|volm|vold|mute)
 *   set <sel> <value>         set Float32/UInt32 property (sleeps 400 ms so the
 *                             dylib worker can forward it), then prints SET
 *   setmute <0|1>             set 'mute' UInt32
 *   has <sel>                 AudioObjectHasProperty
 *   settable <sel>            AudioObjectIsPropertySettable
 *   size <sel>                AudioObjectGetPropertyDataSize
 *   forward                   read a non-volume property (device name) to prove
 *                             everything else is passed through
 *
 * Selectors are addressed on the default output device, output scope,
 * element main, exactly like Sound.appex's -[AppleSound_AudioDevice
 * getProperty:forChannel:dataSize:dataPtr:] helpers do.
 */

#include <CoreAudio/CoreAudio.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define TST_CC(a, b, c, d) \
    ((uint32_t)((((uint32_t)(a)) << 24) | (((uint32_t)(b)) << 16) | \
                (((uint32_t)(c)) << 8) | ((uint32_t)(d))))

static int tst_selector(const char *name, AudioObjectPropertySelector *out)
{
    if (!name)
        return 0;
    if (!strcmp(name, "vmvc")) { *out = TST_CC('v', 'm', 'v', 'c'); return 1; }
    if (!strcmp(name, "volm")) { *out = TST_CC('v', 'o', 'l', 'm'); return 1; }
    if (!strcmp(name, "vold")) { *out = TST_CC('v', 'o', 'l', 'd'); return 1; }
    if (!strcmp(name, "mute")) { *out = TST_CC('m', 'u', 't', 'e'); return 1; }
    return 0;
}

static const char *tst_name(AudioObjectPropertySelector selector)
{
    static char buffer[8];
    buffer[0] = (char)(selector >> 24);
    buffer[1] = (char)(selector >> 16);
    buffer[2] = (char)(selector >> 8);
    buffer[3] = (char)selector;
    buffer[4] = '\0';
    return buffer;
}

static AudioObjectID tst_default_output(void)
{
    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectID device = 0;
    UInt32 size = (UInt32)sizeof device;
    OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject,
                                                &address, 0, NULL, &size,
                                                &device);
    if (status != noErr)
        return 0;
    return device;
}

static AudioObjectPropertyAddress tst_address(AudioObjectPropertySelector selector)
{
    AudioObjectPropertyAddress address;
    address.mSelector = selector;
    address.mScope = kAudioObjectPropertyScopeOutput;
    address.mElement = kAudioObjectPropertyElementMain;
    return address;
}

static int tst_cmd_get(const char *name)
{
    AudioObjectPropertySelector selector = 0;
    if (!tst_selector(name, &selector)) {
        fprintf(stderr, "unknown selector %s\n", name ? name : "(null)");
        return 2;
    }
    AudioObjectID device = tst_default_output();
    printf("DEVICE id=%u\n", (unsigned)device);
    if (!device)
        return 1;
    AudioObjectPropertyAddress address = tst_address(selector);
    if (selector == TST_CC('m', 'u', 't', 'e')) {
        UInt32 value = 0xFFFFFFFFu;
        UInt32 size = (UInt32)sizeof value;
        OSStatus status = AudioObjectGetPropertyData(device, &address, 0, NULL,
                                                     &size, &value);
        printf("GET sel=%s st=%d size=%u value=%u\n", tst_name(selector),
               (int)status, (unsigned)size, (unsigned)value);
        return status == noErr ? 0 : 1;
    }
    Float32 value = -1.0f;
    UInt32 size = (UInt32)sizeof value;
    OSStatus status = AudioObjectGetPropertyData(device, &address, 0, NULL,
                                                 &size, &value);
    printf("GET sel=%s st=%d size=%u value=%.6f\n", tst_name(selector),
           (int)status, (unsigned)size, (double)value);
    return status == noErr ? 0 : 1;
}

static int tst_cmd_set(const char *name, const char *value_text)
{
    AudioObjectPropertySelector selector = 0;
    if (!tst_selector(name, &selector)) {
        fprintf(stderr, "unknown selector %s\n", name ? name : "(null)");
        return 2;
    }
    AudioObjectID device = tst_default_output();
    if (!device)
        return 1;
    AudioObjectPropertyAddress address = tst_address(selector);
    OSStatus status;
    if (selector == TST_CC('m', 'u', 't', 'e')) {
        UInt32 value = (UInt32)strtoul(value_text ? value_text : "0", NULL, 10);
        status = AudioObjectSetPropertyData(device, &address, 0, NULL,
                                            (UInt32)sizeof value, &value);
    } else {
        Float32 value = (Float32)strtod(value_text ? value_text : "0", NULL);
        status = AudioObjectSetPropertyData(device, &address, 0, NULL,
                                            (UInt32)sizeof value, &value);
    }
    printf("SET sel=%s st=%d value=%s\n", tst_name(selector), (int)status,
           value_text ? value_text : "0");
    /* Let the dylib's debounce (25 ms) + one socket round trip complete. */
    usleep(400 * 1000);
    return status == noErr ? 0 : 1;
}

static int tst_cmd_has(const char *name)
{
    AudioObjectPropertySelector selector = 0;
    if (!tst_selector(name, &selector))
        return 2;
    AudioObjectID device = tst_default_output();
    if (!device)
        return 1;
    AudioObjectPropertyAddress address = tst_address(selector);
    Boolean has = AudioObjectHasProperty(device, &address);
    printf("HAS sel=%s value=%d\n", tst_name(selector), has ? 1 : 0);
    return 0;
}

static int tst_cmd_settable(const char *name)
{
    AudioObjectPropertySelector selector = 0;
    if (!tst_selector(name, &selector))
        return 2;
    AudioObjectID device = tst_default_output();
    if (!device)
        return 1;
    AudioObjectPropertyAddress address = tst_address(selector);
    Boolean settable = false;
    OSStatus status = AudioObjectIsPropertySettable(device, &address, &settable);
    printf("SETTABLE sel=%s st=%d value=%d\n", tst_name(selector), (int)status,
           settable ? 1 : 0);
    return status == noErr ? 0 : 1;
}

static int tst_cmd_size(const char *name)
{
    AudioObjectPropertySelector selector = 0;
    if (!tst_selector(name, &selector))
        return 2;
    AudioObjectID device = tst_default_output();
    if (!device)
        return 1;
    AudioObjectPropertyAddress address = tst_address(selector);
    UInt32 size = 0;
    OSStatus status = AudioObjectGetPropertyDataSize(device, &address, 0, NULL,
                                                     &size);
    printf("SIZE sel=%s st=%d size=%u\n", tst_name(selector), (int)status,
           (unsigned)size);
    return status == noErr ? 0 : 1;
}

static int tst_cmd_forward(void)
{
    AudioObjectID device = tst_default_output();
    if (!device)
        return 1;
    /* kAudioObjectPropertyName = 'lnam': a property the module must NOT touch. */
    AudioObjectPropertyAddress address = {
        TST_CC('l', 'n', 'a', 'm'),
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef name = NULL;
    UInt32 size = (UInt32)sizeof name;
    OSStatus status = AudioObjectGetPropertyData(device, &address, 0, NULL,
                                                 &size, &name);
    char buffer[256] = {0};
    if (status == noErr && name != NULL) {
        CFStringGetCString(name, buffer, sizeof buffer, kCFStringEncodingUTF8);
        CFRelease(name);
    }
    printf("FORWARD sel=lnam st=%d name=%s\n", (int)status, buffer);
    return status == noErr ? 0 : 1;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr,
                "usage: %s selftest-load|get <sel>|set <sel> <v>|"
                "setmute <0|1>|has <sel>|settable <sel>|size <sel>|forward\n",
                argv[0]);
        return 2;
    }
    const char *mode = argv[1];
    if (!strcmp(mode, "selftest-load")) {
        printf("LOADED\n");
        return 0;
    }
    if (!strcmp(mode, "get") && argc >= 3)
        return tst_cmd_get(argv[2]);
    if (!strcmp(mode, "set") && argc >= 4)
        return tst_cmd_set(argv[2], argv[3]);
    if (!strcmp(mode, "setmute") && argc >= 3)
        return tst_cmd_set("mute", argv[2]);
    if (!strcmp(mode, "has") && argc >= 3)
        return tst_cmd_has(argv[2]);
    if (!strcmp(mode, "settable") && argc >= 3)
        return tst_cmd_settable(argv[2]);
    if (!strcmp(mode, "size") && argc >= 3)
        return tst_cmd_size(argv[2]);
    if (!strcmp(mode, "forward"))
        return tst_cmd_forward();
    fprintf(stderr, "bad arguments\n");
    return 2;
}
