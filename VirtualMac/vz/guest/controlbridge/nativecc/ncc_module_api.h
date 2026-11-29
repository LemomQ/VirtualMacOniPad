/*
 * Shared API for nativecc capability modules (compiled into nativecc.dylib).
 *
 * nativecc.m owns the self-gate, the unix-socket JSON client, the debug trace
 * and the ExtensionKit environment propagation.  A module file installs the
 * hooks for one capability (Wi-Fi, Bluetooth, volume, AirDrop) and talks to the
 * guest bridge daemon through NCCModuleRequest().
 *
 * Module contract:
 *   void NCCInstall<Cap>Hooks(void);    // called once from the constructor,
 *                                       // only after the self-gate passed
 *   void NCC<Cap>SelfTest(void);        // optional, only for tests/logging
 *
 * A module must be inert when called in the wrong process: check
 * NCCModuleProgramName() (ControlCenter / Sound / Bluetooth / DisplaysExt /
 * System Settings / ...) before swizzling, and always fall back to the original
 * implementation when the daemon or host is unavailable.
 */
#ifndef NCC_MODULE_API_H
#define NCC_MODULE_API_H

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Guest volume must never follow the iPad host volume: the guest's own
 * Control Center / Sound slider has to control the virtual audio device, not
 * the iPad hardware.  The volume proxy module is therefore opt-in and the
 * shipping dylib is built without it; its dedicated tests build with
 * NCC_VOLUME_PROXY=1 (see modules/test-ncc-volume.sh). */
#ifndef NCC_VOLUME_PROXY
#define NCC_VOLUME_PROXY 0
#endif

/* YES once hw.model is VirtualMac* and the process is whitelisted (or
 * NATIVECC_FORCE=1).  Modules must not install hooks when this is NO. */
BOOL NCCModuleEligible(void);

/* getprogname() of the host process (never NULL, may be "?"). */
const char *NCCModuleProgramName(void);

/* Sends one request object to the guest bridge daemon and returns its JSON
 * reply, or nil when the daemon/host is unavailable or the reply is malformed.
 * `timeoutSeconds` <= 0 keeps the default (3 s).  Thread-safe. */
NSDictionary *NCCModuleRequest(NSDictionary *request, NSTimeInterval timeoutSeconds);

/* Debug logging; only prints when NATIVECC_DEBUG=1 or NATIVECC_TRACE is set. */
void NCCModuleLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

#ifdef __cplusplus
}
#endif

#endif /* NCC_MODULE_API_H */
