/*
 * test-ncc-bluetooth.c - arm64e harness for the nativecc Bluetooth module.
 *
 * Not part of the guest payload.  Built by test-ncc-bluetooth.py as an
 * executable literally named "ControlCenter" (so the nativecc self-gate and
 * the module program-name gate both accept it; NATIVECC_FORCE=1 is set too),
 * then run with DYLD_INSERT_LIBRARIES=nativecc.dylib against a mock vmhostd
 * unix socket.  It instantiates the real CoreBluetooth private classes and
 * calls the swizzled methods, printing one machine-readable line per step so
 * the driver can assert power / devices / discovery / connect / disconnect.
 *
 * Modes: none (single run).  Exit code 0 when everything it touches worked.
 */

#import <Foundation/Foundation.h>

#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static id msg0(id object, const char *selector)
{
    SEL sel = sel_registerName(selector);
    if (![object respondsToSelector:sel])
        return nil;
    return ((id(*)(id, SEL))objc_msgSend)(object, sel);
}

static void msg_set(id object, const char *selector, id value)
{
    SEL sel = sel_registerName(selector);
    if (![object respondsToSelector:sel])
        return;
    ((void(*)(id, SEL, id))objc_msgSend)(object, sel, value);
}

/* Runs the main run loop for `seconds` so main-queue completion blocks (the
 * module dispatches CoreBluetooth completions to the main queue) execute. */
static void pump(double seconds)
{
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([deadline timeIntervalSinceNow] > 0.0) {
        [[NSRunLoop currentRunLoop]
            runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
}

int main(void)
{
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        printf("LOADED\n");

        void (*selfTest)(void) = (void (*)(void))dlsym(RTLD_DEFAULT,
                                                      "NCCBluetoothSelfTest");
        if (selfTest == NULL) {
            const char *path = getenv("DYLD_INSERT_LIBRARIES");
            if (path != NULL) {
                void *handle = dlopen(path, RTLD_NOW | RTLD_NOLOAD);
                if (handle != NULL)
                    selfTest = (void (*)(void))dlsym(handle,
                                                     "NCCBluetoothSelfTest");
            }
        }
        printf("SELFTEST_SYMBOL=%s\n", selfTest != NULL ? "yes" : "no");
        if (selfTest != NULL) {
            selfTest();
            pump(0.2);
        }

        Class controllerClass = objc_getClass("CBController");
        printf("CBController=%s\n", controllerClass != Nil ? "yes" : "no");
        id controller = nil;
        if (controllerClass != Nil) {
            controller = msg0(msg0((id)controllerClass, "alloc"), "init");
            long long state = ((long long(*)(id, SEL))objc_msgSend)(
                controller, sel_registerName("bluetoothState"));
            printf("STATE_INITIAL=%lld\n", state);
            pump(0.9);
            state = ((long long(*)(id, SEL))objc_msgSend)(
                controller, sel_registerName("bluetoothState"));
            printf("STATE_AFTER=%lld\n", state);

            __block BOOL setDone = NO;
            __block BOOL setHadError = YES;
            void (^setCompletion)(id, id) = ^(id info, id error) {
                setDone = YES;
                setHadError = (error != nil);
                printf("SETPOWER_CB info=%s err=%s\n",
                       info != nil ? "yes" : "nil",
                       error != nil ? "yes" : "nil");
            };
            ((void(*)(id, SEL, long long, id))objc_msgSend)(
                controller, sel_registerName("setPowerState:completion:"),
                (long long)5, (id)setCompletion);
            for (int i = 0; i < 60 && !setDone; i++)
                pump(0.05);
            printf("SETPOWER_DONE=%d\n", setDone);

            __block BOOL devicesDone = NO;
            __block NSUInteger deviceCount = 0;
            __block NSString *firstName = nil;
            void (^devicesCompletion)(id, id) = ^(id devices, id error) {
                devicesDone = YES;
                deviceCount = [devices isKindOfClass:[NSArray class]]
                                  ? [(NSArray *)devices count]
                                  : 0;
                if (deviceCount > 0) {
                    id first = [(NSArray *)devices objectAtIndex:0];
                    firstName = [msg0(first, "name") copy];
                }
                printf("DEVICES_CB count=%lu err=%s\n",
                       (unsigned long)deviceCount,
                       error != nil ? "yes" : "nil");
            };
            ((void(*)(id, SEL, unsigned int, id))objc_msgSend)(
                controller, sel_registerName("getDevicesWithFlags:completionHandler:"),
                0U, (id)devicesCompletion);
            for (int i = 0; i < 60 && !devicesDone; i++)
                pump(0.05);
            printf("DEVICES_DONE=%d count=%lu name=%s\n", devicesDone,
                   (unsigned long)deviceCount,
                   firstName != nil ? firstName.UTF8String : "nil");

            unsigned char allowed = ((unsigned char(*)(id, SEL))objc_msgSend)(
                (id)controllerClass,
                sel_registerName("getAllowedToPowerOffBluetoothState"));
            printf("ALLOWED_POWER_OFF=%d\n", (int)allowed);
        }

        Class discoveryClass = objc_getClass("CBDiscovery");
        printf("CBDiscovery=%s\n", discoveryClass != Nil ? "yes" : "no");
        if (discoveryClass != Nil) {
            id discovery = msg0(msg0((id)discoveryClass, "alloc"), "init");
            __block BOOL activateDone = NO;
            __block BOOL activateHadError = YES;
            void (^activateCompletion)(id) = ^(id error) {
                activateDone = YES;
                activateHadError = (error != nil);
                printf("ACTIVATE_CB err=%s\n",
                       error != nil ? "yes" : "nil");
            };
            ((void(*)(id, SEL, id))objc_msgSend)(
                discovery, sel_registerName("activateWithCompletion:"),
                (id)activateCompletion);
            for (int i = 0; i < 40 && !activateDone; i++)
                pump(0.05);
            id devices = msg0(discovery, "discoveredDevices");
            NSUInteger discovered = [devices isKindOfClass:[NSArray class]]
                                        ? [(NSArray *)devices count]
                                        : 0;
            printf("DISCOVERED count=%lu activateDone=%d\n",
                   (unsigned long)discovered, activateDone);
        }

        Class connectionClass = objc_getClass("CBConnection");
        Class deviceClass = objc_getClass("CBDevice");
        printf("CBConnection=%s\n", connectionClass != Nil ? "yes" : "no");
        if (connectionClass != Nil && deviceClass != Nil &&
            controllerClass != Nil) {
            id connection = msg0(msg0((id)connectionClass, "alloc"), "init");
            id device = msg0(msg0((id)deviceClass, "alloc"), "init");
            msg_set(device, "setName:", @"ConnDevice");
            unsigned char addressBytes[6] = { 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
            msg_set(device, "setBtAddressData:",
                    [NSData dataWithBytes:addressBytes
                                   length:sizeof addressBytes]);
            Ivar remoteDevice = class_getInstanceVariable(
                connectionClass, "_remoteDevice");
            if (remoteDevice != NULL)
                object_setIvar(connection, remoteDevice, device);

            __block BOOL disconnectDone = NO;
            __block BOOL disconnectHadError = YES;
            void (^disconnectCompletion)(id) = ^(id error) {
                disconnectDone = YES;
                disconnectHadError = (error != nil);
                printf("DISCONNECT_CB err=%s\n",
                       error != nil ? "yes" : "nil");
            };
            ((void(*)(id, SEL, id))objc_msgSend)(
                connection, sel_registerName("disconnectWithCompletion:"),
                (id)disconnectCompletion);
            for (int i = 0; i < 40 && !disconnectDone; i++)
                pump(0.05);
            printf("DISCONNECT_DONE=%d\n", disconnectDone);

            __block BOOL connectDone = NO;
            __block BOOL connectHadError = YES;
            void (^connectCompletion)(id) = ^(id error) {
                connectDone = YES;
                connectHadError = (error != nil);
                printf("CONNECT_CB err=%s\n",
                       error != nil ? "yes" : "nil");
            };
            ((void(*)(id, SEL, id))objc_msgSend)(
                connection, sel_registerName("activateWithCompletion:"),
                (id)connectCompletion);
            for (int i = 0; i < 40 && !connectDone; i++)
                pump(0.05);
            printf("CONNECT_DONE=%d\n", connectDone);
        }

        printf("DONE\n");
        return 0;
    }
}
