#import <CoreLocation/CoreLocation.h>
#import <Foundation/Foundation.h>

#import "VZLocationKeepAlive.h"

// A deliberately cheap keep-alive: three-kilometer accuracy and a two-kilometer
// distance filter mean iOS only needs Wi-Fi/cell positioning occasionally, but
// the process still owns an active location session, which is what keeps it
// out of the background-suspension path. pausesLocationUpdatesAutomatically is
// disabled so iOS never ends the session on its own while a VM is running.

@interface VZLocationKeepAlive : NSObject <CLLocationManagerDelegate>
- (void)start;
- (void)stop;
@end

static CLLocationManager *gLocationManager;
static VZLocationKeepAlive *gLocationDelegate;
static BOOL gRequestedAlways;
static BOOL gUpdatingLocation;

@implementation VZLocationKeepAlive

+ (VZLocationKeepAlive *)shared
{
    if (!gLocationDelegate)
        gLocationDelegate = [[VZLocationKeepAlive alloc] init];
    return gLocationDelegate;
}

- (void)ensureManager
{
    if (gLocationManager)
        return;
    gLocationManager = [[CLLocationManager alloc] init];
    gLocationManager.delegate = self;
    gLocationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers;
    gLocationManager.distanceFilter = 2000.0;
    gLocationManager.pausesLocationUpdatesAutomatically = NO;
    if ([gLocationManager respondsToSelector:
            @selector(setAllowsBackgroundLocationUpdates:)])
        gLocationManager.allowsBackgroundLocationUpdates = YES;
    if ([gLocationManager respondsToSelector:
            @selector(setShowsBackgroundLocationIndicator:)])
        gLocationManager.showsBackgroundLocationIndicator = NO;
}

- (CLAuthorizationStatus)authorizationStatus
{
    if ([gLocationManager respondsToSelector:@selector(authorizationStatus)])
        return gLocationManager.authorizationStatus;
    return [CLLocationManager authorizationStatus];
}

- (void)startUpdatingIfAuthorized
{
    CLAuthorizationStatus status = [self authorizationStatus];
    if (status == kCLAuthorizationStatusAuthorizedAlways ||
        status == kCLAuthorizationStatusAuthorizedWhenInUse) {
        if (!gUpdatingLocation) {
            gUpdatingLocation = YES;
            [gLocationManager startUpdatingLocation];
            NSLog(@"[VirtualMac] location keepalive updates started "
                  @"(status=%d)", (int)status);
        }
    }
}

- (void)start
{
    if (![CLLocationManager locationServicesEnabled]) {
        NSLog(@"[VirtualMac] location keepalive unavailable: services disabled");
        return;
    }
    [self ensureManager];

    CLAuthorizationStatus status = [self authorizationStatus];
    NSLog(@"[VirtualMac] location keepalive start (status=%d)", (int)status);

    if (status == kCLAuthorizationStatusNotDetermined) {
        // iOS 13+ requires When In Use first; requestAlwaysAuthorization is
        // retried from the authorization callback once the first grant lands.
        [gLocationManager requestWhenInUseAuthorization];
        return;
    }
    if (status == kCLAuthorizationStatusAuthorizedWhenInUse && !gRequestedAlways) {
        gRequestedAlways = YES;
        [gLocationManager requestAlwaysAuthorization];
    }
    [self startUpdatingIfAuthorized];
    if (status == kCLAuthorizationStatusDenied ||
        status == kCLAuthorizationStatusRestricted) {
        NSLog(@"[VirtualMac] location keepalive denied; audio background mode "
              @"is the only protection left");
    }
}

- (void)stop
{
    if (!gUpdatingLocation)
        return;
    [gLocationManager stopUpdatingLocation];
    gUpdatingLocation = NO;
    NSLog(@"[VirtualMac] location keepalive updates stopped");
}

- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager
{
    CLAuthorizationStatus status = [self authorizationStatus];
    NSLog(@"[VirtualMac] location authorization changed (status=%d)",
          (int)status);
    if (status == kCLAuthorizationStatusAuthorizedWhenInUse && !gRequestedAlways) {
        gRequestedAlways = YES;
        [manager requestAlwaysAuthorization];
    }
    if (status == kCLAuthorizationStatusAuthorizedAlways ||
        status == kCLAuthorizationStatusAuthorizedWhenInUse) {
        [self startUpdatingIfAuthorized];
    } else if (status == kCLAuthorizationStatusDenied ||
               status == kCLAuthorizationStatusRestricted) {
        [self stop];
    }
}

- (void)locationManager:(CLLocationManager *)manager
     didUpdateLocations:(NSArray *)locations
{
    (void)manager;
    (void)locations;
}

- (void)locationManager:(CLLocationManager *)manager
       didFailWithError:(NSError *)error
{
    (void)manager;
    NSLog(@"[VirtualMac] location keepalive error: %@",
          error.localizedDescription);
}

@end

void VZLocationKeepAliveStart(void)
{
    [[VZLocationKeepAlive shared] start];
}

void VZLocationKeepAliveStop(void)
{
    [[VZLocationKeepAlive shared] stop];
}
