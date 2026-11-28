#import <Foundation/Foundation.h>

// Starts/stops a low-power CoreLocation session that keeps the host process
// eligible for background execution while a VM is running. The audio
// background mode alone is not enough when Low Power Mode is active: iOS can
// treat a PlayAndRecord session that is not playing audio as inactive and
// suspend the app, after which the multi-gigabyte VMM is reclaimed. Location
// updates are a second, independent background mode (the same mechanism UTM
// uses) and survive that state.
void VZLocationKeepAliveStart(void);
void VZLocationKeepAliveStop(void);
