/*
 * test-ncc-airdrop-harness.mm - functional harness for the AirDrop module.
 *
 * Not part of the guest payload.  The test script compiles it with
 * `-x objective-c` and runs it with
 *   DYLD_INSERT_LIBRARIES=<nativecc.dylib> NATIVECC_FORCE=1 NATIVECC_DEBUG=1
 *   NATIVECC_TRACE=<log> VMHOSTD_SOCKET=<mock.sock>
 *
 * It links Sharing.framework so SFAirDropDiscoveryController exists at dylib
 * load time (exactly like ControlCenter / AirDropHandoffExtension), then:
 *   hooks      compare live method IMPs against the dylib's replacements
 *   get        read -discoverableMode (waiting for the async host refresh)
 *   set <n>    write -setDiscoverableMode: and read back
 *   selftest   call the dylib's NCCAirDropSelfTest()
 *
 * The harness only talks to the mock daemon: it never touches the live
 * vmhostd, the live ControlCenter, or a real AirDrop radio.
 */

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static SEL S(const char *name)
{
    return sel_registerName(name);
}

static const char *ModeName(long long mode)
{
    switch (mode) {
    case 0: return "off";
    case 1: return "contactsOnly";
    case 2: return "everyone";
    default: return "unknown";
    }
}

static long long ReadMode(id controller)
{
    return ((long long(*)(id, SEL))objc_msgSend)(controller,
                                                 S("discoverableMode"));
}

static void WriteMode(id controller, long long mode)
{
    ((void(*)(id, SEL, long long))objc_msgSend)(controller,
                                                S("setDiscoverableMode:"),
                                                mode);
}

static void *AirDropHookAddress(const char *selector)
{
    void *symbol = dlsym(RTLD_DEFAULT, "NCCAirDropTestHookAddress");
    if (!symbol)
        return NULL;
    return ((void *(*)(const char *))symbol)(selector);
}

static int CommandHooks(Class discovery)
{
    if (!discovery) {
        printf("HOOKS no-discovery-class\n");
        return 2;
    }
    static const char *discoverySelectors[] = {
        "discoverableMode", "setDiscoverableMode:",
        "isWifiEnabled", "isBluetoothEnabled", "isAirDropAvailable", NULL,
    };
    int present = 0;
    int installed = 0;
    for (int i = 0; discoverySelectors[i]; i++) {
        Method method = class_getInstanceMethod(
            discovery, S(discoverySelectors[i]));
        void *imp = method ? (void *)method_getImplementation(method) : NULL;
        void *hook = AirDropHookAddress(discoverySelectors[i]);
        int hooked = (hook != NULL && imp == hook);
        printf("HOOK discovery %s present=%d installed=%d\n",
               discoverySelectors[i], method ? 1 : 0, hooked);
        if (method) present++;
        if (hooked) installed++;
    }
    Class wireless = objc_getClass("SFWirelessSettingsController");
    static const char *wirelessSelectors[] = {
        "isWifiEnabled", "isBluetoothEnabled", NULL,
    };
    for (int i = 0; wireless && wirelessSelectors[i]; i++) {
        Method method = class_getInstanceMethod(
            wireless, S(wirelessSelectors[i]));
        void *imp = method ? (void *)method_getImplementation(method) : NULL;
        void *hook = AirDropHookAddress(wirelessSelectors[i]);
        int hooked = (hook != NULL && imp == hook);
        printf("HOOK wireless %s present=%d installed=%d\n",
               wirelessSelectors[i], method ? 1 : 0, hooked);
        if (method) present++;
        if (hooked) installed++;
    }
    printf("HOOKS installed=%d present=%d\n", installed, present);
    return installed > 0 ? 0 : 1;
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        // Make sure the framework image exists even if the injected dylib's
        // constructor ran before the harness dependencies were bound.
        (void)dlopen(
            "/System/Library/PrivateFrameworks/Sharing.framework/Versions/A/"
            "Sharing",
            RTLD_NOW | RTLD_GLOBAL);
        void (*install)(void) =
            (void(*)(void))dlsym(RTLD_DEFAULT, "NCCInstallAirDropHooks");
        if (install)
            install();

        Class discovery = objc_getClass("SFAirDropDiscoveryController");
        printf("CLASS %s\n", discovery ? "PRESENT" : "ABSENT");
        if (!discovery)
            return 3;

        const char *command = argc > 1 ? argv[1] : "get";
        if (strcmp(command, "hooks") == 0)
            return CommandHooks(discovery);

        id controller = ((id(*)(id, SEL))objc_msgSend)(
            ((id(*)(id, SEL))objc_msgSend)(discovery, S("alloc")),
            S("init"));
        if (!controller) {
            printf("INSTANCE nil\n");
            return 4;
        }

        if (strcmp(command, "selftest") == 0) {
            void (*selftest)(void) =
                (void(*)(void))dlsym(RTLD_DEFAULT, "NCCAirDropSelfTest");
            if (selftest)
                selftest();
            usleep(400 * 1000);
            printf("SELFTEST called=%d\n", selftest ? 1 : 0);
        } else if (strcmp(command, "get") == 0) {
            long long mode = ReadMode(controller);
            // The shadow cache is filled by a background airdrop.get; poll
            // briefly so the first read after launch reports host state.
            for (int attempt = 0; attempt < 25 && mode == 0; attempt++) {
                usleep(100 * 1000);
                mode = ReadMode(controller);
            }
            printf("MODE %lld %s\n", mode, ModeName(mode));
        } else if (strcmp(command, "set") == 0 && argc > 2) {
            long long requested = atoll(argv[2]);
            WriteMode(controller, requested);
            usleep(700 * 1000);
            long long observed = ReadMode(controller);
            printf("SET %lld OBSERVED %lld %s\n", requested, observed,
                   ModeName(observed));
        } else {
            printf("USAGE hooks|get|set <0|1|2>|selftest\n");
            return 5;
        }
        [controller release];
    }
    return 0;
}
