# VZLowPower — SpringBoard 省电插件

`VZLowPower` 是一个越狱环境下的 SpringBoard 插件（tweak）：设备**锁屏且熄屏**时
开启系统低电量模式，点亮屏幕 / 解锁时只释放**本插件开启的**低电量模式，用户手动
开启的低电量模式不会被关掉。目的是降低锁屏过夜时的后台活动，避免常驻大内存的
虚拟机宿主被 iOS 内存回收（SystemMemoryReset / bug_type 301）杀掉。

## 文件

| 文件 | 说明 |
| --- | --- |
| `VZLowPower.m` | 插件源码（ObjC，HID/通知驱动，无 SpringBoard 私有对象依赖） |
| `VZLowPower.plist` | MobileSubstrate 注入配置（Filter: `com.apple.springboard`） |
| `../scripts/build-lowpower-tweak.sh` | 构建脚本，产物在 `build/ipad-tweak/` |

## 行为（v6.1）

- 锁屏且熄屏 → 若系统未处于低电量模式则开启，并记为本插件所有；
- 熄屏期间系统自行退出低电量模式（典型：插电充过 80%）→ 事件驱动评估
  （电量 / 电源状态 / 系统省电模式通知），电量达到 `BatteryMinPercent` 时补开；
- 点亮屏幕 / 解锁 → 只关闭本插件开启的低电量模式，并校验释放结果（失败重试）；
- 所有权状态持久化到 `/var/mobile/Library/Logs/VZLowPower.owner.plist`，
  SpringBoard 夜间重启后仍能正确判断"是谁开的"，修复 v5 次日解锁后省电模式
  一直开着的问题；
- 日志：`/var/mobile/Library/Logs/VZLowPower.log`（v6.1 修复 `owner=` 日志乱码）。

## 偏好（域 `com.mac.virtual.lowpower`）

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `Enabled` | YES | 总开关 |
| `OnlyWhenBlanked` | YES | 只在锁屏且熄屏时开启；NO 退化为"锁屏即开" |
| `BatteryMinPercent` | 80 | 熄屏期间补开所需的最低电量（%） |
| `OpenOnBlankAlways` | YES | 首次进入熄屏时即使电量低于门槛也开 |
| `FallbackBlankSeconds` | 20 | 收不到熄屏通知时，锁屏持续多少秒视为熄屏 |
| `Logging` | YES | 是否写日志 |
| `LogEvaluations` | YES | 每次评估是否写一行 `eval` 日志 |

## 构建

在 `VirtualMac/` 目录执行：

```sh
PATH="$PWD/../../toolchain/bin:$PATH" bash scripts/build-lowpower-tweak.sh
# 产物：build/ipad-tweak/VZLowPower.dylib（arm64e，已 ldid 签名）
```

安装时需要越狱设备与 MobileSubstrate/ElleKit 等注入环境：把 `VZLowPower.dylib`
与 `VZLowPower.plist` 放入 `/var/jb/Library/MobileSubstrate/DynamicLibraries/`
（或设备对应的 tweak 注入目录），respring 生效。

> 发布用的测试包（含 `install-on-ipad.sh` / 校验脚本 / README）在构建目录与共享盘
> `VZLowPower-*-ipad` 文件夹中，`build/` 已被仓库 `.gitignore` 排除，不纳入源码库。
