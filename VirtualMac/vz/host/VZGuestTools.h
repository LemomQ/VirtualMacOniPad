#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Adds the Virtio socket endpoint consumed by macOS's built-in
// AppleQEMUGuestAgent. No network connection or guest credentials are used.
BOOL VZGuestToolsConfigureDevice(id configuration);
void VZGuestToolsAttachToVirtualMachine(id virtualMachine);
void VZGuestToolsStartProvisioning(NSString *bundlePath,
                                   BOOL guestToolsEnabled,
                                   BOOL openGLAccelerationEnabled,
                                   BOOL pencilSupportEnabled,
                                   BOOL removalPending);
void VZGuestToolsReset(void);

// Sets the guest wall clock to the host's current time through the guest
// agent (root). Called after a background pause resumes the VM.
void VZGuestToolsSyncTime(void);

// Updates the virtual Mac's NVRAM before its platform configuration is used.
BOOL VZGuestToolsConfigureBootArguments(id auxiliaryStorage,
                                        BOOL guestAgentEnabled,
                                        BOOL openGLAccelerationEnabled,
                                        NSError **error);

// Applies the per-VM "temporarily disable guest SIP" option to the virtual
// Mac's NVRAM. When disableSIP is YES this writes csr-active-config
// { 0x7f, 0x00, 0x00, 0x00 } and adds amfi_get_out_of_my_way=0x1 and
// -arm64e_preview_abi to boot-args, backing the original raw values up once
// into <bundlePath>/GuestSecurityBackup.plist. When disableSIP is NO and a
// backup exists the original csr-active-config is restored (or the variable
// removed if it did not exist) and only the boot-args tokens this function
// added are removed. Never raises; failures are reported through error and
// the [GuestSecurity] log.
BOOL VZGuestToolsConfigureSecurityState(id auxiliaryStorage,
                                        NSString *bundlePath,
                                        BOOL disableSIP,
                                        NSError **error);

NS_ASSUME_NONNULL_END
