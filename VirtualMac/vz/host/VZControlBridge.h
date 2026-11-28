#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Host half of the "guest controls the iPad" bridge.
//
// The macOS guest runs a small root daemon (installed with the Virtual Mac
// Guest Tools payload) that listens on AF_VSOCK port 9960.  After the VM has
// started, the host connects to that port through the Virtio socket device and
// answers JSON requests from the guest: brightness, Wi-Fi power, clipboard,
// URLs and basic device information.
//
// The bridge is deliberately inert until the guest daemon is reachable: it
// never logs into the guest, never injects libraries into macOS processes and
// does not change the guest security policy.  Every host capability is
// resolved lazily with dlopen/dlsym and reports an error to the guest when the
// private interface is unavailable on the running iPadOS version.
#define VZ_CONTROL_BRIDGE_PORT 9960u

// Connects (and keeps reconnecting) to the guest daemon.  Must be handed the
// running VZVirtualMachine; call after the VM reaches the running state and
// call VZControlBridgeReset() when the VM stops.
void VZControlBridgeAttachToVirtualMachine(id virtualMachine);

// Tears down the connection and cancels pending reconnects.
void VZControlBridgeReset(void);

// Returns the JSON operation names the host currently understands, for
// diagnostics/logging.
NSArray<NSString *> *VZControlBridgeSupportedOperations(void);

NS_ASSUME_NONNULL_END
