#import "VZControlBridgeExtensions.h"

// Capability dispatcher.  Order matters only when two extensions claim the
// same operation; the first non-nil reply wins.
NSDictionary *CBExtensionPerform(NSString *operation, NSDictionary *request)
{
    if (![operation isKindOfClass:NSString.class] || !operation.length)
        return nil;
    NSDictionary *reply = CBWiFiExtPerform(operation, request);
    if (reply) return reply;
    reply = CBBluetoothExtPerform(operation, request);
    if (reply) return reply;
    reply = CBVolumeExtPerform(operation, request);
    if (reply) return reply;
    reply = CBAirDropExtPerform(operation, request);
    if (reply) return reply;
    return nil;
}
