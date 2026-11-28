#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Host-side capability extensions for the guest control bridge.
//
// Each capability lives in its own file (VZControlBridgeWiFiExt.m,
// ...BluetoothExt.m, ...VolumeExt.m, ...AirDropExt.m) so new functionality can
// be added without touching the dispatcher or the other capabilities.
// A capability returns nil for operations it does not implement; the dispatcher
// then falls through to the next one (and finally to the brightness/Wi-Fi
// power/clipboard/URL handlers in VZControlBridge.m).
//
// Contract: every extension is called on the bridge's request thread.  UIKit
// work must be marshalled to the main queue internally and must never block it.

NSDictionary * _Nullable CBExtensionPerform(NSString *operation,
                                           NSDictionary *request);

NSDictionary * _Nullable CBWiFiExtPerform(NSString *operation,
                                          NSDictionary *request);
NSDictionary * _Nullable CBBluetoothExtPerform(NSString *operation,
                                               NSDictionary *request);
NSDictionary * _Nullable CBVolumeExtPerform(NSString *operation,
                                            NSDictionary *request);
NSDictionary * _Nullable CBAirDropExtPerform(NSString *operation,
                                             NSDictionary *request);

NS_ASSUME_NONNULL_END
