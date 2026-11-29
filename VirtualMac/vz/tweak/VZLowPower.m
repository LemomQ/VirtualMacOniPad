// VZLowPower — SpringBoard tweak（v6：所有权跨重启持久化 + 释放校验）
//
// 行为：
//   锁屏且熄屏（设备真正待机、需要解锁才能继续使用）
//       -> 若系统当前未处于低电量模式，则开启（并记为本插件所开）
//   熄屏期间低电量模式被系统关掉（典型场景：插电充过 80%，iOS 会自动退出低电量模式）
//       -> 事件驱动评估（电量变化 / 电源状态变化 / 系统省电模式状态变化），
//          若此时仍在锁屏熄屏、且电量 >= BatteryMinPercent（默认 80），就补开。
//          电量低于门槛时不补开（日志记 left low power mode off）。
//   点亮屏幕 / 解锁
//       -> 只关闭本插件开启的低电量模式；用户手动开启的保持不变
//          （若熄屏前低电量模式就是用户开的，期间被系统关掉又被本插件补回来，
//            点亮/解锁时也保持开启，日志记为 kept user low power mode）
//
// v6 相对 v5 的改动（修「锁屏过夜，第二天解锁后省电模式仍然开着」）：
//   根因：v5 用两个内存变量（gLowPowerForcedByUs / gArmedWithUserLowPower）
//   判断"这个省电模式是谁开的"。夜里只要 SpringBoard 重启过一次
//   （本机有 SystemMemoryReset / jetsam 的历史，userspace reboot 也会重启
//   SpringBoard），新实例的变量全部归零，于是把待机中本来就开着的省电模式
//   当成"用户手动开的"，解锁时按设计保留，再也不关；而且会一直保持这个误判，
//   直到用户手动关一次省电模式。
//   1. 所有权持久化：把 Owner（tweak / user / none）+ 时间戳写到
//      /var/mobile/Library/Logs/VZLowPower.owner.plist。
//      SpringBoard 重启后先读回，属于插件的就继续按"插件开的"处理。
//      （写不进去时退回 /tmp，此时跨 userspace reboot 仍会丢，日志会提示）
//   2. 释放校验：解锁时调用 setPowerMode:NO 后 1.5 秒复查；如果系统还开着
//      （长时间待机后 CoreDuet 连接可能失效），自动重试两次，日志写
//      release retry / release failed。
//   3. 区分"用户手动开关"与"系统在 80% 自动关"：
//        - 不是本插件发起、且方向为"打开" -> 记为用户所有，解锁不关；
//        - 不是本插件发起、方向为"关闭" -> 清除所有权；
//          但如果当时处于 armed（锁屏熄屏）+ 正在充电 + 电量达标，
//          判定为 iOS 的 80% 自动关闭，保留所有权（这正是要补开的场景）。
//   4. 启动时若设备已经解锁、省电模式却仍是插件留下的，立即释放。
//
// 首次进入熄屏时的行为（默认保持 v4 的省电目的）：
//   OpenOnBlankAlways = YES（默认）：电量多少都立即开；
//   = NO：只有电量 >= BatteryMinPercent 才开，低于门槛则熄屏期间也不开。
//
// v2 的安全改动（v1 在设备上把 SpringBoard 弄进了 Safe Mode，以下必须保留）：
//   1. 不访问 SBLockScreenManager 等 SpringBoard 内部对象，锁屏/熄屏判定只用
//      Darwin notify + 受保护数据兜底。
//   2. 全部初始化推迟到 SpringBoard 完成启动之后（UIApplicationDidFinish-
//      LaunchingNotification，另有 3 秒兜底），避免在 dylib 构造阶段碰任何
//      还没就绪的东西。
//   3. 每个阶段先写日志再执行，崩溃时日志文件的最后一行就是现场。
//   4. 私有 API 调用外层加 @try/@catch（挡住 ObjC 异常；信号级崩溃挡不住，
//      所以第 1、2 条才是关键）。
//
// 权限：系统低电量模式没有公开 API；越狱环境用 CoreDuet 的私有 _CDBatterySaver，
//   它需要与 CoreDuet 帮助程序通信，只有 SpringBoard（root）能成功。
//
// 偏好（域 com.mac.virtual.lowpower）：
//   Enabled                默认 YES   总开关
//   OnlyWhenBlanked        默认 YES   只在锁屏且熄屏时开；NO = 退化到 v3（锁屏即开）
//   BatteryMinPercent      默认 80    补开所需的最低电量百分比（%）
//   OpenOnBlankAlways      默认 YES   首次进入熄屏时即使电量低于门槛也开；NO = 只在电量达标时开
//   FallbackBlankSeconds   默认 20    读不到熄屏通知时，锁屏持续多少秒视为熄屏；0 = 不启用
//   Logging                默认 YES   是否写日志（数据分区，打不开时退回 /tmp）
//   LogEvaluations         默认 YES   每次评估是否写一行 eval 日志
//
// 所有权状态文件（按顺序写入，读取时取 SavedAt 最新的一份）：
//   /var/mobile/Library/Logs/VZLowPower.owner.plist
//   /var/mobile/Library/Preferences/VZLowPower.owner.plist
//   /tmp/VZLowPower.owner.plist（userspace reboot 会清掉，仅兜底）

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#include <notify.h>
#include <stdarg.h>
#include <stdio.h>
#include <time.h>

// SystemMemoryReset（bug_type 301）执行的是 userspace reboot，而它会清空 /tmp。
// 所以日志与所有权状态都落到数据分区（不会被 userspace reboot 清掉），
// 打不开时才退回 /tmp。
static const char *VZLowPowerPersistentLogPath =
    "/var/mobile/Library/Logs/VZLowPower.log";
static const char *VZLowPowerTemporaryLogPath = "/tmp/VZLowPower.log";
// 所有权状态文件按顺序尝试：Logs（和日志同目录）、Preferences（tweak 常写的位置）、
// /tmp（userspace reboot 会清掉，只在前两处都写不进去时兜底）。
static const char *VZLowPowerOwnerPaths[] = {
    "/var/mobile/Library/Logs/VZLowPower.owner.plist",
    "/var/mobile/Library/Preferences/VZLowPower.owner.plist",
    "/tmp/VZLowPower.owner.plist",
};
static const int VZLowPowerOwnerPathCount =
    (int)(sizeof(VZLowPowerOwnerPaths) / sizeof(VZLowPowerOwnerPaths[0]));
static const long long VZLowPowerDefaultBatteryMinPercent = 80;
static const long long VZLowPowerDefaultFallbackBlankSeconds = 20;
static const long long VZLowPowerStartDelaySeconds = 3;
// 插件写下的所有权超过这个时长就作废：设备每天都会解锁，
// 超过 48 小时还停留在 tweak 说明状态文件不可信，宁可当成用户的。
static const long long VZLowPowerOwnerMaxAgeSeconds = 48 * 3600;
// 自己调用 setPowerMode: 之后，这段时间内收到的省电状态变化视为自己的回响。
static const double VZLowPowerSelfSetWindowSeconds = 4.0;
// 释放后复查的间隔与最大重试次数。
static const double VZLowPowerReleaseCheckDelaySeconds = 1.5;
static const int VZLowPowerReleaseMaxRetries = 2;

static FILE *VZLowPowerOpenLog(void)
{
    FILE *file = fopen(VZLowPowerPersistentLogPath, "a");
    if (file)
        return file;
    return fopen(VZLowPowerTemporaryLogPath, "a");
}

static BOOL VZLowPowerPreferenceBool(CFStringRef key, BOOL fallback)
{
    Boolean valid = false;
    CFIndex value = CFPreferencesGetAppIntegerValue(
        key, CFSTR("com.mac.virtual.lowpower"), &valid);
    return valid ? (value != 0) : fallback;
}

static long long VZLowPowerPreferenceInt(CFStringRef key, long long fallback)
{
    Boolean valid = false;
    CFIndex value = CFPreferencesGetAppIntegerValue(
        key, CFSTR("com.mac.virtual.lowpower"), &valid);
    return valid ? (long long)value : fallback;
}

// 日志同时写文件与 stderr。文件用 fopen/fputs/fclose，写完立即落盘，
// 这样即使进程随后崩溃，最后一行依然留在盘上。
static void VZLowPowerLog(NSString *format, ...)
{
    if (!VZLowPowerPreferenceBool(CFSTR("Logging"), YES))
        return;
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format
                                               arguments:arguments];
    va_end(arguments);

    time_t now = time(NULL);
    struct tm local;
    localtime_r(&now, &local);
    char stamp[32];
    strftime(stamp, sizeof(stamp), "%m-%d %H:%M:%S", &local);

    NSString *line = [[NSString alloc] initWithFormat:@"%s [VZLowPower] %@\n",
                                                stamp, message];
    FILE *file = VZLowPowerOpenLog();
    if (file) {
        fputs(line.UTF8String, file);
        fclose(file);
    }
    fputs(line.UTF8String, stderr);

    [line release];
    [message release];
}

// ---------------------------------------------------------------------------
// 所有权：谁把低电量模式打开的（none / tweak / user）。
// v6 把它持久化，SpringBoard 重启后还能接着判断。
// ---------------------------------------------------------------------------
enum {
    VZLowPowerOwnerNone = 0,
    VZLowPowerOwnerTweak = 1,
    VZLowPowerOwnerUser = 2
};

static int gOwner;
static long long gOwnerSavedAt;
static BOOL gOwnerLoaded;
static int gSelfSetState = -1;      // -1 = 没有待确认的自我设置；0/1 = 目标状态
static double gSelfSetUntil;
static BOOL gLastPowerState;
static BOOL gHasLastPowerState;

static NSString *VZLowPowerOwnerText(int owner)
{
    switch (owner) {
    case VZLowPowerOwnerTweak:
        return @"tweak";
    case VZLowPowerOwnerUser:
        return @"user";
    default:
        return @"none";
    }
}

static void VZLowPowerLoadOwner(void)
{
    if (gOwnerLoaded)
        return;
    gOwnerLoaded = YES;
    gOwner = VZLowPowerOwnerNone;
    gOwnerSavedAt = 0;

    NSDictionary *dictionary = nil;
    NSString *source = nil;
    long long newest = -1;
    for (int index = 0; index < VZLowPowerOwnerPathCount; index++) {
        NSString *path = @(VZLowPowerOwnerPaths[index]);
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data)
            continue;
        id plist = [NSPropertyListSerialization propertyListWithData:data
                                                             options:0
                                                              format:NULL
                                                               error:NULL];
        if (![plist isKindOfClass:[NSDictionary class]]) {
            VZLowPowerLog(@"owner state: unreadable %@", path);
            continue;
        }
        long long savedAt = [[(NSDictionary *)plist objectForKey:@"SavedAt"]
                                longLongValue];
        if (savedAt > newest) {
            newest = savedAt;
            dictionary = (NSDictionary *)plist;
            source = path;
        }
    }
    if (!dictionary) {
        VZLowPowerLog(@"owner state: none (no file)");
        return;
    }
    int owner = [[dictionary objectForKey:@"Owner"] intValue];
    long long savedAt = [[dictionary objectForKey:@"SavedAt"] longLongValue];
    if (owner != VZLowPowerOwnerTweak && owner != VZLowPowerOwnerUser)
        owner = VZLowPowerOwnerNone;
    long long age = (long long)time(NULL) - savedAt;
    if (owner == VZLowPowerOwnerTweak &&
        (savedAt <= 0 || age > VZLowPowerOwnerMaxAgeSeconds)) {
        VZLowPowerLog(@"owner state: tweak record too old (age=%lldh), "
                      @"treating as user", age / 3600);
        owner = VZLowPowerOwnerNone;
    }
    gOwner = owner;
    gOwnerSavedAt = savedAt;
    VZLowPowerLog(@"owner state loaded: %@ (age=%lldh, %@)",
                  VZLowPowerOwnerText(owner), age / 3600, source);
}

static void VZLowPowerSaveOwner(int owner)
{
    BOOL changed = (owner != gOwner);
    gOwner = owner;
    gOwnerSavedAt = (long long)time(NULL);

    NSDictionary *dictionary = [NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithInt:owner], @"Owner",
        [NSNumber numberWithLongLong:gOwnerSavedAt], @"SavedAt", nil];
    NSData *data = [NSPropertyListSerialization
        dataWithPropertyList:dictionary
                      format:NSPropertyListXMLFormat_v1_0
                     options:0
                       error:NULL];
    int wrote = 0;
    for (int index = 0; data && index < VZLowPowerOwnerPathCount; index++) {
        if ([data writeToFile:@(VZLowPowerOwnerPaths[index]) atomically:YES])
            wrote++;
    }
    if (changed)
        VZLowPowerLog(@"owner=%@ (saved=%d/%d paths)",
                      VZLowPowerOwnerText(owner), wrote,
                      VZLowPowerOwnerPathCount);
    else if (wrote == 0)
        VZLowPowerLog(@"owner state write failed (owner=%@)",
                      VZLowPowerOwnerText(owner));
}

// ---------------------------------------------------------------------------
// 电量：优先用 UIDevice（能拿到变化通知），读不到时返回 -1（未知）。
// ---------------------------------------------------------------------------
static UIDevice *gBatteryDevice;

static UIDevice *VZLowPowerBatteryDevice(void)
{
    if (!gBatteryDevice) {
        @try {
            gBatteryDevice = [UIDevice currentDevice];
            // 不开这个开关，batteryLevel 恒为 -1，且不会发变化通知。
            gBatteryDevice.batteryMonitoringEnabled = YES;
        } @catch (__unused NSException *exception) {
            gBatteryDevice = nil;
        }
    }
    return gBatteryDevice;
}

// 返回 0-100；读不到时返回 -1。
static int VZLowPowerBatteryPercent(void)
{
    UIDevice *device = VZLowPowerBatteryDevice();
    if (!device)
        return -1;
    float level = -1.0f;
    @try {
        level = device.batteryLevel;
    } @catch (__unused NSException *exception) {
        return -1;
    }
    if (level < 0.0f || level > 1.0f)
        return -1;
    return (int)(level * 100.0f + 0.5f);
}

// 返回 1 = 充电中/已充满，0 = 未充电，-1 = 未知。
static int VZLowPowerBatteryCharging(void)
{
    UIDevice *device = VZLowPowerBatteryDevice();
    if (!device)
        return -1;
    UIDeviceBatteryState state = UIDeviceBatteryStateUnknown;
    @try {
        state = device.batteryState;
    } @catch (__unused NSException *exception) {
        return -1;
    }
    if (state == UIDeviceBatteryStateUnknown)
        return -1;
    return (state == UIDeviceBatteryStateCharging ||
            state == UIDeviceBatteryStateFull)
               ? 1
               : 0;
}

static NSString *VZLowPowerBatteryText(int percent)
{
    return percent >= 0 ? [NSString stringWithFormat:@"%d%%", percent]
                        : @"unknown";
}

static NSString *VZLowPowerChargingText(int charging)
{
    if (charging > 0)
        return @"charging";
    if (charging == 0)
        return @"on-battery";
    return @"unknown";
}

static BOOL VZLowPowerSetMode(BOOL enabled, const char *reason)
{
    static Class batterySaverClass;
    if (!batterySaverClass) {
        dlopen("/System/Library/PrivateFrameworks/CoreDuet.framework/CoreDuet",
               RTLD_LAZY | RTLD_GLOBAL);
        batterySaverClass = objc_getClass("_CDBatterySaver");
    }
    if (!batterySaverClass ||
        ![batterySaverClass respondsToSelector:@selector(batterySaver)]) {
        VZLowPowerLog(@"_CDBatterySaver unavailable");
        return NO;
    }
    BOOL ok = NO;
    @try {
        id batterySaver = ((id(*)(id, SEL))objc_msgSend)(
            batterySaverClass, sel_registerName("batterySaver"));
        NSError *error = nil;
        ok = ((BOOL(*)(id, SEL, long long, NSError **))objc_msgSend)(
            batterySaver, sel_registerName("setPowerMode:error:"),
            enabled ? 1 : 0, &error);
        if (error)
            VZLowPowerLog(@"set error: %@", error.localizedDescription);
    } @catch (NSException *exception) {
        VZLowPowerLog(@"set raised: %@", exception.reason);
    }
    VZLowPowerLog(@"set power mode=%d ok=%d (system now=%d, reason=%s)",
                  enabled, ok, NSProcessInfo.processInfo.lowPowerModeEnabled,
                  reason);
    return ok;
}

// 发起到系统的设置，并记下"这是我自己引起的状态变化"，
// 供 NSProcessInfoPowerStateDidChangeNotification 区分用户手动开关。
static void VZLowPowerApplyMode(BOOL enabled, const char *reason)
{
    gSelfSetState = enabled ? 1 : 0;
    gSelfSetUntil = CFAbsoluteTimeGetCurrent() + VZLowPowerSelfSetWindowSeconds;
    VZLowPowerSetMode(enabled, reason);
}

static BOOL gLowPowerForcedByUs;
static BOOL gArmedWithUserLowPower; // 进入 armed 时低电量模式本来就走着的
static BOOL gArmOpenDone;           // 本次 armed 里已经处理过"开启"这一步
static BOOL gProtectedDataUnavailable;
static BOOL gArmed;
static BOOL gLastLocked;
static BOOL gEvaluating;
static int gLockStateToken = -1;
static int gBlankedToken = -1;
static double gLockedSince;
static unsigned long gBatteryReopenCount;

static BOOL VZLowPowerReadNotifyState(int token, uint64_t *state)
{
    if (token < 0 || !state)
        return NO;
    uint64_t value = 0;
    @try {
        if (notify_get_state(token, &value) == NOTIFY_STATUS_OK) {
            *state = value;
            return YES;
        }
    } @catch (__unused NSException *exception) {
    }
    return NO;
}

// 锁定判定：只用 notify 状态（SpringBoard 锁屏时会 set state），
// 读不到时才用受保护数据兜底 —— 不访问 SBLockScreenManager。
static BOOL VZLowPowerDeviceIsLocked(void)
{
    uint64_t state = 0;
    if (VZLowPowerReadNotifyState(gLockStateToken, &state))
        return state != 0;
    return gProtectedDataUnavailable;
}

// 熄屏判定：com.apple.springboard.hasBlankedScreen 的 state 为 1 表示屏幕已
// 熄灭（OFF），0 表示亮屏。读不到该通知时退化为「锁屏持续 N 秒」。
static BOOL VZLowPowerScreenIsBlanked(void)
{
    uint64_t state = 0;
    if (VZLowPowerReadNotifyState(gBlankedToken, &state))
        return state != 0;
    long long fallback = VZLowPowerPreferenceInt(
        CFSTR("FallbackBlankSeconds"), VZLowPowerDefaultFallbackBlankSeconds);
    if (fallback <= 0 || gLockedSince <= 0)
        return NO;
    double elapsed = CFAbsoluteTimeGetCurrent() - gLockedSince;
    return elapsed >= (double)fallback;
}

static BOOL VZLowPowerOnlyWhenBlanked(void)
{
    return VZLowPowerPreferenceBool(CFSTR("OnlyWhenBlanked"), YES);
}

// 释放后复查：setPowerMode:NO 之后系统状态不是立刻可见的，
// 而且长时间待机后 CoreDuet 连接可能已经失效。
// 1.5 秒后还在开，就再设一次（最多两次），并保留所有权记录供下次继续处理。
static void VZLowPowerScheduleReleaseCheck(const char *reason, int attempt)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(VZLowPowerReleaseCheckDelaySeconds *
                                           NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gArmed)
            return; // 又锁回去了，交给下一次评估
        if (!NSProcessInfo.processInfo.lowPowerModeEnabled) {
            if (gOwner == VZLowPowerOwnerTweak)
                VZLowPowerSaveOwner(VZLowPowerOwnerNone);
            return;
        }
        if (gOwner != VZLowPowerOwnerTweak)
            return; // 用户改过，不要抢
        if (attempt >= VZLowPowerReleaseMaxRetries) {
            VZLowPowerLog(@"release failed (system still on after %d tries, "
                          @"reason=%s)", attempt + 1, reason);
            return;
        }
        VZLowPowerLog(@"release retry (attempt=%d, reason=%s)",
                      attempt + 1, reason);
        VZLowPowerApplyMode(NO, "release-retry");
        VZLowPowerScheduleReleaseCheck(reason, attempt + 1);
    });
}

static void VZLowPowerEvaluate(const char *reason)
{
    if (!VZLowPowerPreferenceBool(CFSTR("Enabled"), YES))
        return;
    if (gEvaluating)
        return;
    gEvaluating = YES;
    VZLowPowerLoadOwner();

    BOOL locked = VZLowPowerDeviceIsLocked();
    if (locked && !gLastLocked)
        gLockedSince = CFAbsoluteTimeGetCurrent();
    if (!locked)
        gLockedSince = 0;
    gLastLocked = locked;

    BOOL onlyBlanked = VZLowPowerOnlyWhenBlanked();
    BOOL blanked = onlyBlanked ? VZLowPowerScreenIsBlanked() : NO;
    BOOL armed = locked && (!onlyBlanked || blanked);
    BOOL systemOn = NSProcessInfo.processInfo.lowPowerModeEnabled;
    int percent = VZLowPowerBatteryPercent();
    int charging = VZLowPowerBatteryCharging();
    long long minPercent = VZLowPowerPreferenceInt(
        CFSTR("BatteryMinPercent"), VZLowPowerDefaultBatteryMinPercent);
    BOOL openOnBlankAlways =
        VZLowPowerPreferenceBool(CFSTR("OpenOnBlankAlways"), YES);
    NSString *batteryText = VZLowPowerBatteryText(percent);

    // --- 谁改的省电模式？ -------------------------------------------------
    // 自己 setPowerMode: 之后系统会回发 power-state 通知；只在那几秒内、
    // 且状态正好等于自己设的目标时，才认为是自己的回响。
    double now = CFAbsoluteTimeGetCurrent();
    if (gSelfSetState >= 0 && now > gSelfSetUntil)
        gSelfSetState = -1;
    BOOL selfChange =
        (gSelfSetState >= 0) && (gSelfSetState == (systemOn ? 1 : 0));
    if (selfChange)
        gSelfSetState = -1;

    if (!selfChange && gHasLastPowerState && systemOn != gLastPowerState) {
        if (systemOn) {
            // 不是插件开的 -> 用户手动打开（包括在锁屏上用控制中心打开）。
            VZLowPowerSaveOwner(VZLowPowerOwnerUser);
            if (armed)
                gArmedWithUserLowPower = YES;
        } else {
            // 不是插件关的。充电中 + armed + 电量达标 = iOS 的 80% 自动关闭，
            // 这种要保留所有权，等下面补开；其它情况（用户手动关）清除所有权。
            BOOL systemAutoOff =
                armed && charging > 0 &&
                (percent < 0 || percent >= (int)minPercent);
            if (systemAutoOff) {
                VZLowPowerLog(@"system turned low power mode off "
                              @"(charging=%@ battery=%@), keeping owner=%@",
                              VZLowPowerChargingText(charging), batteryText,
                              VZLowPowerOwnerText(gOwner));
            } else {
                VZLowPowerSaveOwner(VZLowPowerOwnerNone);
                gArmedWithUserLowPower = NO;
            }
        }
    }
    gLastPowerState = systemOn;
    gHasLastPowerState = YES;
    // ---------------------------------------------------------------------

    if (armed && !gArmed) {
        // 进入待机前低电量模式就是开着的，且所有权不是插件 ->
        // 视为用户手动开启：熄屏期间就算被系统关掉、我们替它补回来，
        // 点亮/解锁时也不替用户关。
        BOOL ownerOurs =
            (gOwner == VZLowPowerOwnerTweak) &&
            ((long long)time(NULL) - gOwnerSavedAt <=
             VZLowPowerOwnerMaxAgeSeconds);
        gArmedWithUserLowPower = systemOn && !ownerOurs;
        gArmOpenDone = NO;
        gBatteryReopenCount = 0;
    }
    if (armed != gArmed) {
        gArmed = armed;
        VZLowPowerLog(@"armed=%d (reason=%s locked=%d blanked=%d "
                      @"only-blanked=%d user-lowpower=%d owner=%@ "
                      @"battery=%@ charging=%@)",
                      armed, reason, locked, blanked, onlyBlanked,
                      gArmedWithUserLowPower, VZLowPowerOwnerText(gOwner),
                      batteryText, VZLowPowerChargingText(charging));
    }
    if (VZLowPowerPreferenceBool(CFSTR("LogEvaluations"), YES)) {
        VZLowPowerLog(@"eval reason=%s locked=%d blanked=%d armed=%d "
                      @"owner=%@ battery=%@ charging=%@ system-lowpower=%d",
                      reason, locked, blanked, armed,
                      VZLowPowerOwnerText(gOwner), batteryText,
                      VZLowPowerChargingText(charging), systemOn);
    }

    if (armed) {
        if (!systemOn) {
            BOOL allowOpen = NO;
            BOOL firstOpen = !gArmOpenDone;
            if (firstOpen) {
                // 首次进入待机：默认不看电量（保持 v4 的省电目的），
                // OpenOnBlankAlways=NO 时才要求电量达标。
                allowOpen = openOnBlankAlways || percent < 0 ||
                            percent >= (int)minPercent;
            } else {
                // 待机期间被系统关掉：只在电量 >= 门槛时补开，
                // 这就是 v5 用"电量检查"替代"每 30 秒重申"的地方。
                allowOpen = percent < 0 || percent >= (int)minPercent;
            }
            if (allowOpen) {
                VZLowPowerApplyMode(YES, reason);
                gLowPowerForcedByUs = YES;
                gArmOpenDone = YES;
                if (!gArmedWithUserLowPower)
                    VZLowPowerSaveOwner(VZLowPowerOwnerTweak);
                if (!firstOpen) {
                    gBatteryReopenCount++;
                    VZLowPowerLog(@"reopened low power mode (battery=%@ >= "
                                  @"%lld%%, charging=%@, reason=%s, count=%lu)",
                                  batteryText, minPercent,
                                  VZLowPowerChargingText(charging), reason,
                                  gBatteryReopenCount);
                } else if (percent >= 0 && percent < (int)minPercent) {
                    VZLowPowerLog(@"opened low power mode below threshold "
                                  @"(battery=%@ < %lld%%, reason=%s)",
                                  batteryText, minPercent, reason);
                }
            } else {
                VZLowPowerLog(@"left low power mode off (battery=%@ < "
                              @"%lld%%, charging=%@, reason=%s)",
                              batteryText, minPercent,
                              VZLowPowerChargingText(charging), reason);
            }
        } else if (!gArmOpenDone) {
            // 进入待机时低电量模式就已经开着：不需要我们开，记为本次已处理。
            gArmOpenDone = YES;
        }
    } else {
        // 只关我们自己开的；用户手动开启的（含熄屏期间被系统关掉、
        // 被我们重申补回来的）保持开启。
        BOOL ownerOurs = (gOwner == VZLowPowerOwnerTweak);
        BOOL userOwned = gArmedWithUserLowPower ||
                         (gOwner == VZLowPowerOwnerUser);
        if (systemOn && (gLowPowerForcedByUs || ownerOurs)) {
            if (userOwned) {
                VZLowPowerLog(@"kept user low power mode (reason=%s; "
                              @"locked=%d blanked=%d owner=%@)",
                              reason, locked, blanked,
                              VZLowPowerOwnerText(gOwner));
                if (gOwner != VZLowPowerOwnerUser)
                    VZLowPowerSaveOwner(VZLowPowerOwnerUser);
            } else {
                VZLowPowerApplyMode(NO, reason);
                VZLowPowerLog(@"released low power mode (reason=%s; "
                              @"locked=%d blanked=%d owner=%@)",
                              reason, locked, blanked,
                              VZLowPowerOwnerText(gOwner));
                // 所有权先保留为 tweak，等复查确认真的关了再清；
                // 否则设置失败就再也没人负责关它了。
                VZLowPowerScheduleReleaseCheck(reason, 0);
            }
        }
        gLowPowerForcedByUs = NO;
        gArmedWithUserLowPower = NO;
        gArmOpenDone = NO;
        gBatteryReopenCount = 0;
    }

    gEvaluating = NO;
}

// SpringBoard 完成启动后才真正开始工作。
static void VZLowPowerStart(void)
{
    VZLowPowerLog(@"stage 1: registering lock-state notify");
    int status = notify_register_dispatch(
        "com.apple.springboard.lockstate", &gLockStateToken,
        dispatch_get_main_queue(), ^(int token) {
            (void)token;
            VZLowPowerEvaluate("lockstate");
        });
    if (status != NOTIFY_STATUS_OK) {
        gLockStateToken = -1;
        VZLowPowerLog(@"lockstate notify unavailable status=%d", status);
    }

    VZLowPowerLog(@"stage 2: registering blanked-screen notify");
    status = notify_register_dispatch(
        "com.apple.springboard.hasBlankedScreen", &gBlankedToken,
        dispatch_get_main_queue(), ^(int token) {
            (void)token;
            VZLowPowerEvaluate("blankstate");
        });
    if (status != NOTIFY_STATUS_OK) {
        gBlankedToken = -1;
        VZLowPowerLog(@"blanked-screen notify unavailable status=%d", status);
    }

    VZLowPowerLog(@"stage 3: observing protected-data fallback");
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationProtectedDataWillBecomeUnavailable
                        object:nil queue:nil
                    usingBlock:^(NSNotification *note) {
        (void)note;
        gProtectedDataUnavailable = YES;
        VZLowPowerEvaluate("protected-unavailable");
    }];
    [center addObserverForName:UIApplicationProtectedDataDidBecomeAvailable
                        object:nil queue:nil
                    usingBlock:^(NSNotification *note) {
        (void)note;
        gProtectedDataUnavailable = NO;
        VZLowPowerEvaluate("protected-available");
    }];

    VZLowPowerLog(@"stage 4: observing battery and power state");
    UIDevice *device = VZLowPowerBatteryDevice();
    if (device) {
        [center addObserverForName:UIDeviceBatteryLevelDidChangeNotification
                            object:device queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            (void)note;
            VZLowPowerEvaluate("battery-level");
        }];
        [center addObserverForName:UIDeviceBatteryStateDidChangeNotification
                            object:device queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            (void)note;
            VZLowPowerEvaluate("battery-state");
        }];
        VZLowPowerLog(@"battery monitoring enabled (battery=%@ charging=%@)",
                      VZLowPowerBatteryText(VZLowPowerBatteryPercent()),
                      VZLowPowerChargingText(VZLowPowerBatteryCharging()));
    } else {
        VZLowPowerLog(@"battery monitoring unavailable (电量检查不可用)");
    }
    [center addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        (void)note;
        VZLowPowerEvaluate("power-state");
    }];

    // 兜底触发：深度待机后 Darwin notify 有可能被合并/延迟，
    // SpringBoard 重新变成 active（点亮、解锁、退出 App 回到桌面）时再评估一次，
    // 这样即使漏掉 hasBlankedScreen/lockstate，也能把该关的省电模式关掉。
    [center addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        (void)note;
        VZLowPowerEvaluate("springboard-active");
    }];

    VZLowPowerLog(@"stage 5: initial evaluation");
    VZLowPowerEvaluate("start");

    uint64_t lockState = 0;
    uint64_t blankState = 0;
    VZLowPowerReadNotifyState(gLockStateToken, &lockState);
    VZLowPowerReadNotifyState(gBlankedToken, &blankState);
    VZLowPowerLog(@"ready (locked=%d blanked-state=%llu armed=%d "
                  @"only-blanked=%d owner=%@ battery=%@ charging=%@ "
                  @"battery-min=%lld%% open-on-blank-always=%d "
                  @"system-lowpower=%d)",
                  VZLowPowerDeviceIsLocked(),
                  (unsigned long long)blankState, gArmed,
                  VZLowPowerOnlyWhenBlanked(),
                  VZLowPowerOwnerText(gOwner),
                  VZLowPowerBatteryText(VZLowPowerBatteryPercent()),
                  VZLowPowerChargingText(VZLowPowerBatteryCharging()),
                  VZLowPowerPreferenceInt(CFSTR("BatteryMinPercent"),
                                          VZLowPowerDefaultBatteryMinPercent),
                  VZLowPowerPreferenceBool(CFSTR("OpenOnBlankAlways"), YES),
                  NSProcessInfo.processInfo.lowPowerModeEnabled);
}

static void VZLowPowerScheduleStart(void)
{
    static BOOL started;
    if (started)
        return;
    started = YES;
    VZLowPowerStart();
}

__attribute__((constructor))
static void VZLowPowerInit(void)
{
    // 构造阶段只写一行日志：证明 dylib 被加载了；若崩溃发生在这行之后，
    // 日志文件里就看不到后续的 stage 行，可直接定位现场。
    VZLowPowerLog(@"loaded (v6.1; log=%@; owner-state=%@; enabled=%d "
                  @"only-blanked=%d battery-min=%lld%% "
                  @"open-on-blank-always=%d fallback-blank=%llds) waiting "
                  @"for SpringBoard launch",
                  @(VZLowPowerPersistentLogPath),
                  @(VZLowPowerOwnerPaths[0]),
                  VZLowPowerPreferenceBool(CFSTR("Enabled"), YES),
                  VZLowPowerOnlyWhenBlanked(),
                  VZLowPowerPreferenceInt(CFSTR("BatteryMinPercent"),
                                          VZLowPowerDefaultBatteryMinPercent),
                  VZLowPowerPreferenceBool(CFSTR("OpenOnBlankAlways"), YES),
                  VZLowPowerPreferenceInt(
                      CFSTR("FallbackBlankSeconds"),
                      VZLowPowerDefaultFallbackBlankSeconds));
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil queue:nil
                    usingBlock:^(NSNotification *note) {
        (void)note;
        VZLowPowerScheduleStart();
    }];
    // 兜底：若启动通知早于本插件注入（不会再来），3 秒后照样开始。
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW,
                      VZLowPowerStartDelaySeconds * NSEC_PER_SEC),
        dispatch_get_main_queue(), ^{
            VZLowPowerScheduleStart();
        });
}
