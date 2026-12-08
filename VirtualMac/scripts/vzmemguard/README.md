# VZMemGuard：让 VM 正常挂起，同时不被夜间内存维护杀掉

给 iPad13,5（iPadOS 15.7，Dopamine rootless / Taurine rootful 均可）用的一个小
launchd 任务。**不需要定位保活，不需要改 App，不需要 ldrestart，不影响正在运行的 VM。**

实现只有一个 plist 和一个 touch 命令；安装脚本负责放置、加载、检查和卸载。

---

## 一、问题：为什么“充电过夜”会被杀，而“不充电过夜”不会

宿主崩溃报告里的 `SystemMemoryReset`（bug_type 301）由
`/usr/libexec/mmaintenanced`（launchd 任务 `com.apple.memory-maintenance`）发起。

它的“用户可回收内存”重启门槛是 `UserReclaimableLimit = 65`
（`/System/Library/LaunchDaemons/com.apple.jetsamproperties.J517x.plist`）。
VM 固定 10 GiB，单它一个就占满这个阈值的量级，所以只要真的跑一次评估，
就很容易触发 userspace reboot。

关键在于“什么时候会评估”：

- 内存维护活动（`system-hwm` 等）是 **`AllowBattery = false` + `RequireScreenSleep = true`**：
  **必须接着电源、且屏幕熄灭**才会运行；
- 不接电源时这个活动根本不会跑，所以“锁屏 + 省电模式 + 不充电”整夜不会被杀；
- 之前的 25 次 301 全部落在 00:09–04:07 的充电锁屏窗口。

换句话说：真正吃内存的是 10 GiB 的 VM；充电只是“让维护活动有资格运行”的那个开关。

---

## 二、实现：让 mmaintenanced 认为“最近重启过”

`mmaintenanced` 在真正执行 userspace reboot 之前，会先 stat：

```
/private/var/mobile/Library/MemoryMaintenance/mmaintenanced
```

它把这个文件的 **mtime** 当作“上一次重启的时间”：

- 距现在 **不到 20 小时**：打印
  `could not reboot because last reboot was < 20 hours` 并跳过重启；
- 超过 20 小时：继续走重启流程。

VZMemGuard 就是一个每 6 小时 `touch` 一次该文件的 launchd 任务：

```xml
<key>ProgramArguments</key>
<array>
    <string>/var/jb/usr/bin/touch</string>       <!-- rootful 为 /usr/bin/touch -->
    <string>/private/var/mobile/Library/MemoryMaintenance/mmaintenanced</string>
</array>
<key>RunAtLoad</key><true/>
<key>StartInterval</key><integer>21600</integer>
<key>LowPriorityIO</key><true/>
<key>ProcessType</key><string>Background</string>
```

- `StartInterval = 21600`（6 小时）：`touch` 的代价接近零，6 小时一次足够让
  mtime 永远落在 20 小时窗口内；
- `RunAtLoad`：开机/加载即跑一次，重启后保护立刻恢复；
- `LowPriorityIO` + `ProcessType = Background`：几乎不占资源，也让 jetsam 把它当后台进程；
- 任务是一次性进程，跑完 `state = not running` 是正常的，不是失败。

效果：

- 内存维护进程仍然会运行（压缩、冻结等维护不受影响）；
- 但“用户可回收内存不足”的 userspace reboot 会被跳过；
- 宿主 App 可以正常挂起 → VM 暂停、时钟停走、耗电极小；
- 解锁唤醒时 VM 照常恢复；
- 不再需要定位保活，也就不需要整夜让 VM 运行。

### 为什么这样做是安全的（至少值得先试一晚）

反证来自设备本身：**不充电的夜晚，同样的 10 GiB VM、同样的锁屏挂起，
系统整夜都没有重置、VM 也没有被 OOM 杀掉。**
说明这个重置是“充电时才会跑的预防性维护”，不是内存已经危急到不重启就活不下去。
把这次预防性重启跳过，效果应当接近“不充电的那晚”。

---

## 三、与 App 后台暂停的关系

从 1.2.4 的后台暂停版本开始，App 在 `DidEnterBackground` 时**显式**
`pauseWithCompletionHandler:` 暂停 VM，回前台再 `resumeWithCompletionHandler:`。
所以夜里 VM 一定是停着的，VZMemGuard 只负责“别让系统顺手把它重启掉”。

两个组件互相独立：

| 组件 | 作用 |
| --- | --- |
| App 后台显式暂停 | 锁屏/切后台时停下 VM，冻住 guest 时钟和 CPU |
| VZMemGuard | 跳过充电夜里的 userspace reboot，避免 App 和 VM 被整体杀掉 |
| VZLowPower（可选） | 锁屏时开低电量模式，进一步省电 |

安装 VZMemGuard 后**不需要**再把定位权限设成“永不”：
新版 App 已经删掉了定位保活和 `location` 后台模式。
如果还在用带定位保活的旧版 App，则必须关掉定位权限（或升级到新包），
否则定位保活会让 VM 整夜运行，这个任务就失去意义了。

---

## 四、安装

把本目录拷到 iPad，在设备上以 root 执行：

```sh
sh install-on-ipad.sh
```

脚本会：

1. 自动识别 rootless（`/var/jb`）或 rootful，选择对应的 `touch` 路径（rootful 路径未在真机实测）；
2. 按模板生成 `com.mac.vzmemguard.plist` 放到
   `/var/jb/Library/LaunchDaemons/`（rootful 为 `/Library/LaunchDaemons/`）；
3. `launchctl bootout` → `bootstrap` → `enable`，不需要 `ldrestart`；
4. 立即 `touch` 一次时间戳文件，装完即生效；
5. 打印任务状态和 301 报告数量。

重复执行是安全的（重装即覆盖）。

---

## 五、验证

```sh
sh install-on-ipad.sh status    # 任务状态、时间戳年龄、剩余保护、最近的 301
sh install-on-ipad.sh verify    # 只做检查，适合脚本/夜间巡检
```

正常输出类似：

```
== launchd 任务 ==
已加载：system/com.mac.vzmemguard
  state：not running
  runs：6
  last exit code：0
  run interval：21600
== 时间戳文件 ==
-rw-r--r-- 1 mobile mobile 0 Dec  8 05:39 .../mmaintenanced
  距今：3 小时 12 分
  20 小时保护剩余：约 16 小时 48 分
== 系统内存重置报告（301）==
总数：25
```

然后 **锁屏 + 接电源** 过一夜。第二天：

1. `status` 里 301 总数没有增加；
2. 打开 VM 时 guest 时间与真实时间有明显偏差（说明夜里是挂起的，没有被整夜运行）；
3. 电池统计里夜间待机耗电很小；
4. VM 还在，能正常唤醒。

`verify` 的判断标准：

- plist 存在、任务已加载；
- `runs >= 1`、`last exit code = 0`；
- 时间戳年龄 < 20 小时（否则保护已失效，直接 FAIL）；
- 年龄 ≥ 6 小时只给提示：设备休眠时 launchd 的定时可能被推迟，只要不到 20 小时仍安全。

---

## 六、边界与风险

- 它**跳过的是“内存维护 userspace reboot”**，压缩、冻结等维护仍会运行；
- 它让系统一直认为“最近 20 小时内重启过”，因此在该任务安装期间这条预防性重启
  不会发生；如果更希望保留它，可以只在需要过夜的晚上安装，白天卸载；
- launchd 的 6 小时定时在设备深度休眠时可能被推迟（唤醒后才补跑）；安装、开机
  以及手动 `touch` 都会刷新时间戳，20 小时窗口本身留了缓冲。`verify` 在时间戳
  超过 20 小时时会直接报 FAIL；
- 如果某天系统出现异常卡顿/OOM，先卸载它再观察；
- 这是利用 `mmaintenanced` 自身 20 小时保护逻辑的“软抑制”，不修改系统文件，
  卸载干净、可逆；
- 如果第二天仍然多了 301，说明该机型/系统版本的实际判断路径与反汇编不完全一致：
  先卸载，恢复原有维护行为，再把新的 301 报告拿出来分析。

---

## 七、卸载

```sh
sh install-on-ipad.sh uninstall
```

`bootout` 并删除 plist，系统恢复原本的夜间内存维护重启行为。
卸载不会删除 `mmaintenanced` 时间戳文件；系统会按它自己的节奏重新计时。

---

## 八、更简单的零风险替代

不想装任何东西：**夜里不充电**（或用定时插座早上 6 点再充）。
不接电源时内存维护活动根本不会运行，VM 会正常挂起，早上再充即可。

---

## 文件

- `com.mac.vzmemguard.plist.in`：launchd 任务模板（`@TOUCH@` 由安装脚本替换）
- `install-on-ipad.sh`：install / status / verify / touch / uninstall

## 版本

- **1.1**：安装脚本自动识别 rootful 路径并生成对应 plist（本机为 rootless，
  rootful 路径未在真机实测）；新增 `verify`；`status` 显示时间戳年龄、20 小时
  剩余保护、任务 `runs` / 退出码；文档补充与显式暂停版本的关系
- 1.0：初版，rootless only
