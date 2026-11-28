/*
 * test-nativecc.c - test harness for nativecc.dylib (arm64e).
 *
 * This executable is NOT part of the guest payload; the test suite runs it
 * with DYLD_INSERT_LIBRARIES=nativecc.dylib NATIVECC_FORCE=1 and a mock
 * vmhostd unix socket.  It links DisplayServices.framework directly so the
 * dylib's __DATA,__interpose entries resolve at load time exactly the way they
 * will in ControlCenter (which links DisplayServices).
 *
 * Modes (all print one machine-readable line per action):
 *   selftest-load        print "LOADED" (proves the dylib loads & constructor)
 *   get                  DisplayServicesGetBrightness(CGMainDisplayID())
 *   set <value>          DisplayServicesSetBrightness(CGMainDisplayID(), v)
 *   settype <value>      DisplayServicesSetBrightnessWithType(..., 0)
 *   can                  DisplayServicesCanChangeBrightness(CGMainDisplayID())
 *   inc                  DisplayServicesGetBrightnessIncrement(...)
 *   burst <n>            n rapid SetBrightness calls ramping 0.05 .. 0.95
 *   wait-ready <ms>      poll GetBrightness until rc==0 and 0<=v<=1
 *   client               DisplayServicesClient -copyPropertyForKey:andDisplay:
 *   ek                   ExtensionKit env-propagation swizzle smoke test
 *
 * Build: see test-nativecc.py (it invokes clang with the same SDK flags).
 */

#import <Foundation/Foundation.h>

#include <CoreGraphics/CoreGraphics.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern int DisplayServicesGetBrightness(CGDirectDisplayID display, float *brightness);
extern int DisplayServicesSetBrightness(CGDirectDisplayID display, float brightness);
extern int DisplayServicesSetBrightnessWithType(CGDirectDisplayID display,
                                                float brightness,
                                                unsigned long type);
extern int DisplayServicesCanChangeBrightness(CGDirectDisplayID display);
extern int DisplayServicesGetBrightnessIncrement(CGDirectDisplayID display,
                                                 float *increment);

static int cmd_get(void)
{
    float value = -1.0f;
    int rc = DisplayServicesGetBrightness(CGMainDisplayID(), &value);
    printf("GET rc=%d value=%.6f\n", rc, (double)value);
    return rc == 0 ? 0 : 1;
}

static int cmd_set(float value)
{
    int rc = DisplayServicesSetBrightness(CGMainDisplayID(), value);
    printf("SET rc=%d value=%.6f\n", rc, (double)value);
    /* The write is forwarded asynchronously by the dylib worker; keep the
     * process alive long enough for the debounce + one socket round trip. */
    usleep(400 * 1000);
    return 0;
}

static int cmd_settype(float value)
{
    int rc = DisplayServicesSetBrightnessWithType(CGMainDisplayID(), value, 0);
    printf("SETTYPE rc=%d value=%.6f\n", rc, (double)value);
    usleep(400 * 1000);
    return 0;
}

static int cmd_can(void)
{
    int can = DisplayServicesCanChangeBrightness(CGMainDisplayID());
    printf("CAN rc=%d\n", can);
    return 0;
}

static int cmd_inc(void)
{
    float increment = -1.0f;
    int rc = DisplayServicesGetBrightnessIncrement(CGMainDisplayID(), &increment);
    printf("INC rc=%d value=%.6f\n", rc, (double)increment);
    return rc == 0 ? 0 : 1;
}

static int cmd_burst(int count)
{
    int last_rc = -1;
    for (int i = 0; i < count; i++) {
        float value = (count > 1)
            ? 0.05f + 0.90f * (float)i / (float)(count - 1)
            : 0.5f;
        last_rc = DisplayServicesSetBrightness(CGMainDisplayID(), value);
    }
    printf("BURST count=%d last_rc=%d\n", count, last_rc);
    usleep(600 * 1000);
    return 0;
}

static int cmd_wait_ready(int timeout_ms)
{
    int waited = 0;
    for (;;) {
        float value = -1.0f;
        int rc = DisplayServicesGetBrightness(CGMainDisplayID(), &value);
        if (rc == 0 && value >= 0.0f && value <= 1.0f) {
            printf("READY waited_ms=%d value=%.6f\n", waited, (double)value);
            return 0;
        }
        if (waited >= timeout_ms) {
            printf("NOTREADY waited_ms=%d last_rc=%d\n", waited, rc);
            return 1;
        }
        usleep(20 * 1000);
        waited += 20;
    }
}

/* ---- DisplayServicesClient swizzle smoke test ---- */

static int cmd_client(void)
{
    void *handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                          RTLD_LAZY | RTLD_GLOBAL);
    if (!handle) {
        printf("CLIENT unavailable dlopen=%s\n", dlerror());
        return 1;
    }
    Class cls = objc_getClass("DisplayServicesClient");
    if (!cls) {
        printf("CLIENT unavailable class-missing\n");
        return 1;
    }
    id client = nil;
    @try {
        client = ((id (*)(id, SEL))objc_msgSend)(((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("alloc")),
                                                 sel_registerName("init"));
    } @catch (NSException *exception) {
        printf("CLIENT unavailable init-threw\n");
        return 1;
    }
    if (!client) {
        printf("CLIENT unavailable nil-client\n");
        return 1;
    }

    const char *key = "DisplayServicesBrightness";
    id value = nil;
    @try {
        value = ((id (*)(id, SEL, id, CGDirectDisplayID))objc_msgSend)(
            client, sel_registerName("copyPropertyForKey:andDisplay:"),
            [NSString stringWithUTF8String:key], CGMainDisplayID());
    } @catch (NSException *exception) {
        printf("CLIENT copy-threw reason=%s\n", exception.reason.UTF8String ?: "?");
        return 1;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        printf("CLIENT value=%.6f\n", [(NSNumber *)value doubleValue]);
        [value release];
        return 0;
    }
    printf("CLIENT unavailable value-missing\n");
    return 1;
}

/* ---- ExtensionKit env propagation smoke test ---- */

static void *test_hook(const char *name)
{
    void *symbol = dlsym(RTLD_DEFAULT, "ncc_test_hook_address");
    if (!symbol)
        return NULL;
    return ((void *(*)(const char *))symbol)(name);
}

static int test_swizzled_mask(void)
{
    int (*fn)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "ncc_test_extension_swizzled");
    return fn ? fn() : -1;
}

static int test_merge(const char *path, const char *existing, char *out, size_t cap)
{
    int (*fn)(const char *, const char *, char *, size_t) =
        (int (*)(const char *, const char *, char *, size_t))
            dlsym(RTLD_DEFAULT, "ncc_test_merge_environment");
    if (!fn)
        return -2;
    return fn(path, existing, out, cap);
}

static int cmd_ek(void)
{
    /* The dylib constructor already dlopens ExtensionFoundation/ExtensionKit
     * and installs the swizzles; make sure the classes are realised. */
    (void)dlopen("/System/Library/PrivateFrameworks/ExtensionFoundation.framework/ExtensionFoundation",
                 RTLD_LAZY | RTLD_GLOBAL);
    (void)dlopen("/System/Library/PrivateFrameworks/ExtensionKit.framework/ExtensionKit",
                 RTLD_LAZY | RTLD_GLOBAL);

    static const struct {
        const char *cls;
        const char *sel;
        const char *hook;
    } checks[] = {
        { "_EXHostConfiguration", "additionalEnvironmentVariables",
          "_EXHostConfiguration.additionalEnvironmentVariables" },
        { "_EXLaunchConfiguration", "additionalEnvironmentVariables",
          "_EXLaunchConfiguration.additionalEnvironmentVariables" },
        { "_EXLaunchConfiguration", "encodeWithCoder:",
          "_EXLaunchConfiguration.encodeWithCoder:" },
        { "_EXHostSessionDriver", "startSessionWithProcessConfiguration:configuration:",
          "_EXHostSessionDriver.startSessionWithProcessConfiguration:configuration:" },
        { "DisplayServicesClient", "copyPropertyForKey:andDisplay:",
          "DisplayServicesClient.copyPropertyForKey:andDisplay:" },
        { "DisplayServicesClient", "setProperty:withKey:andDisplay:",
          "DisplayServicesClient.setProperty:withKey:andDisplay:" },
    };

    int ok = 0;
    int total = (int)(sizeof checks / sizeof checks[0]);
    for (int i = 0; i < total; i++) {
        Class cls = objc_getClass(checks[i].cls);
        Method method = cls ? class_getInstanceMethod(
                                  cls, sel_registerName(checks[i].sel))
                            : NULL;
        void *hook = test_hook(checks[i].hook);
        void *imp = method ? (void *)method_getImplementation(method) : NULL;
        int installed = (hook != NULL && imp == hook);
        printf("EK %s%s.%s installed=%d\n", cls ? "" : "missing ",
               checks[i].cls, checks[i].sel, installed);
        if (installed)
            ok++;
    }

    char merged[1024];
    int got = test_merge(
        "/System/Library/ExtensionKit/Extensions/DisplaysExt.appex/Contents/MacOS/DisplaysExt",
        "/usr/lib/libfoo.dylib", merged, sizeof merged);
    printf("EK merge-target got=%d value=%s\n", got,
           merged[0] ? merged : "(none)");
    if (got == 1)
        ok++;

    char skipped[1024];
    int got_skip = test_merge(
        "/System/Library/ExtensionKit/Extensions/Wi-Fi.appex/Contents/MacOS/Wi-Fi",
        NULL, skipped, sizeof skipped);
    printf("EK merge-other got=%d value=%s\n", got_skip,
           skipped[0] ? skipped : "(none)");
    // Every ExtensionKit child is augmented now; the child self-gates by
    // hw.model + program name, so a non-DisplaysExt target still gets the
    // library and that is the expected behaviour.
    if (got_skip == 1)
        ok++;

    int mask = test_swizzled_mask();
    printf("EK swizzled-mask=%d\n", mask);
    printf("EK ok=%d\n", ok);
    return ok >= total ? 0 : 1;
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: %s selftest-load|get|set <v>|settype <v>|can|inc|burst <n>|wait-ready <ms>|client|ek\n",
                    argv[0]);
            return 2;
        }
        const char *mode = argv[1];
        if (!strcmp(mode, "selftest-load")) {
            printf("LOADED\n");
            return 0;
        }
        if (!strcmp(mode, "get"))
            return cmd_get();
        if (!strcmp(mode, "set") && argc >= 3)
            return cmd_set((float)strtod(argv[2], NULL));
        if (!strcmp(mode, "settype") && argc >= 3)
            return cmd_settype((float)strtod(argv[2], NULL));
        if (!strcmp(mode, "can"))
            return cmd_can();
        if (!strcmp(mode, "inc"))
            return cmd_inc();
        if (!strcmp(mode, "burst") && argc >= 3)
            return cmd_burst((int)strtol(argv[2], NULL, 10));
        if (!strcmp(mode, "wait-ready"))
            return cmd_wait_ready(argc >= 3 ? (int)strtol(argv[2], NULL, 10) : 3000);
        if (!strcmp(mode, "client"))
            return cmd_client();
        if (!strcmp(mode, "ek"))
            return cmd_ek();
        fprintf(stderr, "unknown mode: %s\n", mode);
        return 2;
    }
}
