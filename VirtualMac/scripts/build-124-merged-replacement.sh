#!/bin/bash
# 把「1.2.4 + iPad 控制桥（guest 直接控制 iPad 亮度/Wi-Fi/剪贴板/打开链接）
# + 已有鼠标滚轮/触控板修复 + 全屏声明」的构建结果打包成设备替换包
# （install-on-ipad.sh + 文件 + README + patch），并发布到共享盘。
#
# 前置：先构建 app：
#     PATH="$PWD/../../toolchain/bin:$PATH" bash scripts/build-ipad-app.sh
#
# 本脚本不重新编译，只打包 build/ipad-app/VirtualMac.app。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_command plutil
need_command shasum
need_command zip
need_command tar
need_command ldid

RELEASE_VERSION="1.2.4"
LABEL="merged"
STAGE="$VZ_BUILD_ROOT/release/VirtualMac-${RELEASE_VERSION}-${LABEL}"
ZIP_NAME="VirtualMac-${RELEASE_VERSION}-${LABEL}.zip"
PATCH_NAME="VirtualMacOniPad-${RELEASE_VERSION}-merged.patch"
APP="$VZ_BUILD_ROOT/ipad-app/VirtualMac.app"
INSTALL_TEMPLATE="$SCRIPT_DIR/merged-124-install.sh.in"
SHARE_DIR="${VZ_124_SHARE_DIR:-/Volumes/My Shared Files/File Provider Storage/macOS 测试}"
SOURCE_TAG="1.2.4"

need_file "$APP/VirtualMac"
need_file "$APP/Info.plist"
need_file "$APP/GuestTools/VirtualMacGuestTools.tar.gz"
need_file "$INSTALL_TEMPLATE"

echo "=== 1/6 校验构建结果的范围（1.2.4 + 控制桥 + 滚动/触控板 + 全屏） ==="
[[ "$(plutil -extract CFBundleShortVersionString raw "$APP/Info.plist")" == "$RELEASE_VERSION" ]] ||
    die "Info.plist 版本不是 $RELEASE_VERSION"
fullscreen_raw="$(plutil -extract UIRequiresFullScreen raw "$APP/Info.plist")"
case "$fullscreen_raw" in
    1 | true) ;;
    *) die "Info.plist 缺少 UIRequiresFullScreen=true（实际：$fullscreen_raw）" ;;
esac
BIN="$APP/VirtualMac"
assert_bin_present() {
    local pattern="$1" label="$2" actual
    actual="$(strings -a "$BIN" | grep -c "$pattern" || true)"
    [[ "$actual" -ge 1 ]] || die "主二进制缺少 $label（$pattern）"
}
assert_bin_present "\[ControlBridge\]" "控制桥宿主实现"
assert_bin_present "connectToPort:completionHandler:" "vsock 连接"
assert_bin_present "BKSDisplayBrightnessGetCurrent" "亮度私有 API"
assert_bin_present "MobileWiFi" "Wi-Fi 私有框架"
assert_bin_present "BluetoothManager" "蓝牙私有框架"
assert_bin_present "bluetooth.get" "蓝牙能力"
assert_bin_present "wifi.snapshot" "Wi-Fi 网络列表能力"
assert_bin_present "volume.get" "音量能力"
assert_bin_present "airdrop.get" "隔空投送能力"
assert_bin_present "TrackpadScrollingSpeed" "触控板滚动速度设置"
assert_bin_present "MouseScrollingSpeed" "鼠标滚动速度设置"
assert_bin_present "trackpad=" "触控板速度诊断输出"
assert_bin_present "location keepalive" "位置保活"
assert_bin_present "CLLocationManager" "CoreLocation"
assert_bin_present "clipboard.info" "剪贴板 changeCount 轮询（静默，不弹气泡）"
echo "--- 控制桥 entitlements ---"
ents="$(ldid -e "$BIN")"
for key in com.apple.backboard.displaybrightness com.apple.wifi.manager-access \
    com.apple.bluetooth.control com.apple.bluetooth.system; do
    printf '%s\n' "$ents" | grep -q "$key" ||
        die "主二进制缺少 entitlement：$key"
done

echo "--- GuestTools 载荷必须带 ControlBridge ---"
guesttools_listing="$(tar -tzf "$APP/GuestTools/VirtualMacGuestTools.tar.gz")"
for expected in \
    "Library/VirtualMac/ControlBridge/vmhostd" \
    "Library/VirtualMac/ControlBridge/vmhostctl" \
    "Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib" \
    "Library/VirtualMac/ControlBridge/nativecc/vmhostcc" \
    "Library/LaunchAgents/com.mac.virtual.controlbridge.panel.plist" \
    "Library/VirtualMac/ControlBridge/VMHostControls.app/Contents/MacOS/VMHostControls" \
    "Library/LaunchDaemons/com.mac.virtual.controlbridge.plist" \
    "Library/VirtualMac/network-watchdog.sh" \
    "Library/LaunchDaemons/com.mac.virtual.network-watchdog.plist"; do
    printf '%s\n' "$guesttools_listing" | grep -Fxq "$expected" ||
        die "GuestTools 载荷缺少：$expected"
done

echo "--- nativecc dylib must be universal (arm64 + arm64e) ---"
NATIVECC_DYLIB="$VZ_BUILD_ROOT/guest-tools/payload/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib"
need_file "$NATIVECC_DYLIB"
nativecc_archs="$(lipo -archs "$NATIVECC_DYLIB")"
printf '%s\n' "$nativecc_archs" | grep -q "arm64" ||
    die "nativecc.dylib lacks the arm64 slice: $nativecc_archs"
printf '%s\n' "$nativecc_archs" | grep -q "arm64e" ||
    die "nativecc.dylib lacks the arm64e slice: $nativecc_archs"
# v1.3.12: the volume proxy is opt-in only. Shipping payloads must not interpose
# CoreAudio, otherwise the guest's sound slider would keep driving iPad volume.
coreaudio_binds="$(dyld_info -fixups "$NATIVECC_DYLIB" 2>/dev/null |
    grep -c "CoreAudio/" || true)"
[[ "$coreaudio_binds" == 0 ]] ||
    die "nativecc.dylib still interposes CoreAudio ($coreaudio_binds binds); volume proxy must stay disabled"

localization_count=0
for source in "$APP"/*.lproj/Localizable.strings; do
    test -f "$source" || continue
    if grep -q "Trackpad Scrolling Speed" "$source"; then
        localization_count=$((localization_count + 1))
    fi
done
[[ "$localization_count" == 37 ]] ||
    die "本地化字符串数量不符：$localization_count（预期 37）"

guesttools_version="$(tar -xOzf "$APP/GuestTools/VirtualMacGuestTools.tar.gz" \
    "Library/VirtualMac/Virtual Mac Guest Tools.app/Contents/Info.plist" |
    plutil -extract CFBundleShortVersionString raw - 2>/dev/null || true)"
[[ "$guesttools_version" == "$RELEASE_VERSION" ]] ||
    die "GuestTools 版本不符：${guesttools_version:-未知}"

echo "=== 2/6 组装替换包文件 ==="
rm -rf "$STAGE"
mkdir -p "$STAGE/GuestTools" "$STAGE/Localizations"
cp -p "$BIN" "$STAGE/VirtualMac"
cp -p "$APP/Info.plist" "$STAGE/Info.plist"
cp -p "$APP/GuestTools/VirtualMacGuestTools.tar.gz" \
    "$STAGE/GuestTools/VirtualMacGuestTools.tar.gz"
for source in "$APP"/*.lproj/Localizable.strings; do
    test -f "$source" || continue
    language="$(basename "$(dirname "$source")")"
    mkdir -p "$STAGE/Localizations/$language"
    cp -p "$source" "$STAGE/Localizations/$language/Localizable.strings"
done
xattr -cr "$STAGE" 2>/dev/null || true

main_cdhash="$(ldid -h "$STAGE/VirtualMac" | sed -n 's/^CDHash=//p')"
[[ -n "$main_cdhash" ]] || die "无法读取主二进制 CDHash"
main_sha="$(shasum -a 256 "$STAGE/VirtualMac" | awk '{print $1}')"
main_size="$(wc -c <"$STAGE/VirtualMac" | tr -d '[:space:]')"
guesttools_size="$(wc -c <"$STAGE/GuestTools/VirtualMacGuestTools.tar.gz" | tr -d '[:space:]')"

echo "=== 3/6 生成设备安装脚本 ==="
sed -e "s/@MAIN_CDHASH@/$main_cdhash/" \
    -e "s/@EXPECTED_BINARY_SIZE@/$main_size/" \
    -e "s/@EXPECTED_GUESTTOOLS_SIZE@/$guesttools_size/" \
    "$INSTALL_TEMPLATE" >"$STAGE/install-on-ipad.sh"
chmod 755 "$STAGE/install-on-ipad.sh"
sh -n "$STAGE/install-on-ipad.sh" || die "安装脚本语法错误"

echo "=== 4/6 生成 SHA256SUMS 与源码补丁 ==="
{
    printf '%s  VirtualMac  cdhash=%s\n' "$main_sha" "$main_cdhash"
    shasum -a 256 "$STAGE/Info.plist" "$STAGE/GuestTools/VirtualMacGuestTools.tar.gz" |
        sed "s#  $STAGE/#  #"
} >"$STAGE/SHA256SUMS"

GIT_ROOT="$(git -C "$VZ_REPO_ROOT" rev-parse --show-toplevel)"
git -C "$GIT_ROOT" add -N VirtualMac/vz/guest/controlbridge VirtualMac/vz/host/VZControlBridge.h \
    VirtualMac/vz/host/VZControlBridge.m \
    VirtualMac/vz/host/VZLocationKeepAlive.h VirtualMac/vz/host/VZLocationKeepAlive.m \
    VirtualMac/scripts/build-124-merged-replacement.sh \
    VirtualMac/scripts/merged-124-install.sh.in \
    2>/dev/null || true
git -C "$GIT_ROOT" diff "$SOURCE_TAG" -- \
    VirtualMac/scripts VirtualMac/vz VirtualMac/tests VirtualMac/resources \
    >"$STAGE/$PATCH_NAME"

echo "=== 5/6 生成 README ==="
cat >"$STAGE/README.md" <<EOF
# Virtual Mac ${RELEASE_VERSION} 合并测试替换包（定位保活 + 触控板轴向锁定 + 鼠标滚轮减速 + 亮度/剪贴板同步）

- 基线：upstream **1.2.4**（\`${SOURCE_TAG}\`）+ 你的鼠标滚轮/触控板修复 + 全屏声明
- 新增：**iPad 控制桥**（虚拟机内直接控制宿主机，guest 侧不降级安全策略）
- 主二进制：sha256 \`${main_sha}\`，cdhash \`${main_cdhash}\`，
  ${main_size} 字节
- GuestTools 载荷：1.2.4 + ControlBridge（${guesttools_size} 字节）
- 源码补丁：\`${PATCH_NAME}\`（对 1.2.4 的完整改动，可直接 \`git apply\`）

## 本版合并说明（v1.3.12）

v1.3.12 修复两个问题，并新增鼠标滚轮速度控制：

| 问题 / 功能 | 说明 |
| --- | --- |
| 触控板上下滚动仍会左右偏移 | 硬件触控板真正走的是 iPadOS UIKit device-delta 路径；v1.3.11 的轴向锁定只加在未命中该路径的重建管线里。本版在逐帧合流之前对每条 UIKit 滚动事件做轴向锁定：累计 6 点后按 1.5 倍主导比锁定，锁定前对 20° 容差锥内的横向漂移直接归零，动量尾巴沿用同一轴 |
| 音量滑块仍同步 iPad 音量 | nativecc 音量代理模块改为默认不编译（\`NCC_VOLUME_PROXY=0\`），guest 音量控制回到虚拟机自己的音频设备；\`vmhostctl volume\` 仍可手动使用 |
| 鼠标滚轮太快 | 新增「鼠标滚动速度」滑块（设置 → Input，默认 0.5、范围 0.1–1.0），作用于物理滚轮与 Magic Mouse 表面滚动 |

v1.3.12 继续包含此前合并的内容：

| 功能 | 说明 |
| --- | --- |
| 定位保活 | \`VZLocationKeepAlive\`：VM 启动后开启低精度定位后台，锁屏/低电量下宿主不被挂起；Info.plist 带 \`location\` 后台模式（首次启动请选「始终允许」） |
| 网络看门狗 | guest 内 root LaunchDaemon 探测默认网关，按「清 ARP → 续 DHCP → 重启网卡 → 切换网络服务」逐级修复宿主换网后的断网 |
| 鼠标/触控板修复 | 1.2.4 的滚动/触控板修复 + **手势轴向锁定**：上下滚动不再漏出左右位移（纯横向手势同理），动量尾巴也被锁定在同一轴；v1.3.12 起锁定作用到真正生效的 UIKit 路径 |
| 宿主机剪贴板同步 | 双向纯文本自动同步（0.5 秒），changeCount 静默轮询，空闲不弹「粘贴自」气泡 |
| 亮度同步 | 面板亮度滑块直接调 iPad 亮度；Control Center 注入后，guest 控制中心亮度滑块/键盘亮度键也代理 iPad 背光 |

**菜单栏面板已精简**：只保留「亮度」（滑块 + 控制中心亮度同步的启用/关闭）和
「剪贴板」（自动同步 + 手动粘贴/发送/预览）。Wi‑Fi、蓝牙、音量、设备信息、
在 iPad 上打开 URL 等控制项全部移除；控制桥本身仍保留这些 op 供 \`vmhostctl\` 排障使用。

触控板轴向锁定参数（\`VZTrackpadScrollBridge.m\` 的 \`VZUIKitScrollAxisFilter\`）：
手势累计到 6 点后按 1.5 倍主导比锁定；锁定前，方向落在 20° 容差锥内的事件直接
归零横向分量（这正是「上下滚动偏 20 度也不判定为横向」的容差）；锁定在每次手势
开始（Began/MayBegin/停顿 0.2 s）时重置，动量尾巴沿用该手势的锁定轴。

## 位置保活（location）细节

- 目的：解决「锁屏 + 充电过夜」时 VM 被杀。LPM 下只靠 PlayAndRecord 音频会话
  可能被系统判定为非活跃后台，宿主被挂起后 10 GiB 的 VMM 会成为回收目标。
- 实现：\`VZLocationKeepAlive.m\` 在 VM 启动成功后启动低精度定位
  （3 km 精度 / 2 km 距离过滤，\`pausesLocationUpdatesAutomatically = NO\`），
  VM 停止时关闭；Info.plist 增加 \`location\` 后台模式和三条定位用途说明。
- 权限：首次启动虚拟机时系统会请求定位，请选 **始终允许（Always）**；
  只给「使用期间」的话锁屏后定位更新会停，保活效果有限。
- 与 UTM 的差异：UTM 同时声明 audio + location；本版把 location 加进 VirtualMac，
  音频会话保留，两者互为兜底。
- 回滚：\`sh install-on-ipad.sh restore\`。


## 本版新增（v1.3.10）：剪贴板自动同步不再刷「粘贴自」气泡

- 现象：iPad 顶部持续弹「虚拟mac-粘贴至…」气泡。这是 iOS 14+ 的隐私提示——
  应用每次**读取剪贴板内容**都会弹一次；v1.3.9 的面板每 0.5 秒调用一次
  \`clipboard.get\`，所以气泡停不下来。
- 修复：宿主新增 op \`clipboard.info\`，只返回 \`changeCount\`（系统视为元数据，
  不读内容、不弹气泡）；守护进程的 \`clipboard.sync.poll\` 改为转发布这个 op，
  面板只有计数真的变化时才调用一次 \`clipboard.get\` 取内容。
- 效果：稳定状态下**完全不弹气泡**；iPad 上真正复制一次，最多弹一次
  （iOS 隐私机制使然，任何自动粘贴都无法绕过；关闭「剪贴板 → 自动同步」
  可完全不弹，只用菜单手动粘贴）。
- guest→iPad 推送、超长跳过、截断提示等行为不变。

## 本版新增（v1.3.9）：桌面剪贴板自动同步

- macOS 与 iPad **双向自动同步纯文本剪贴板**：guest 里复制 → iPad 剪贴板；
  iPad 上复制 → guest 剪贴板，约 0.5 秒一轮，不需要手动点菜单。
- 实现：guest 菜单栏面板（登录时由 LaunchAgent 启动）每 0.5 秒读一次
  \`NSPasteboard\`，用守护进程新增的静默 op \`clipboard.sync.poll\` 拉取 iPad 剪贴板
  （v1.3.10 起该 op 只读 \`changeCount\`，内容按需读取）；本机一侧变化用
  \`clipboard.set\` 推送。两侧都用 \`changeCount\` 做回声抑制，不会来回复制。
- 菜单：「剪贴板 → 自动同步（iPad ⇄ 本机）」默认开启，可随时关闭；设置保存在
  \`~/Library/Preferences/com.mac.virtual.controlbridge.panel.plist\`。
- 宿主 \`clipboard.get\` 遇到超长文本时截断并返回 \`"truncated":true\`，避免 8 KB
  帧上限让自动同步永久卡在 \`response_too_large\`。
- 限制：只同步纯文本；自动同步不会静默截断——超过约 7 KB（guest→iPad）或
  8 KB（iPad→guest）时跳过并提示，可改用「剪贴板 → 发送到 iPad」手动截断发送；
  图片/富文本不同步；iPad 端 Virtual Mac 必须在前台，vsock 桥才存在。

## 本版修复（v1.3.3 诊断版）

- **宿主请求看门狗**：宿主桥为每个请求开独立 worker，6 秒未完成就回复
  \`{"error":"host_op_timeout","op":"..."}\`。此前 ControlCenter 启用注入后，
  第一个宿主请求（Wi‑Fi 快照）在 iPad 上永久阻塞，把整条 vsock 桥钉死，
  随后所有请求都 \`host_unavailable\`，磁贴全部无反应；现在单个 op 卡死
  不会再拖垮整条桥。
- **守护进程**：宿主请求超时 30s → 12s；失败日志带上 op 名
  （\`/tmp/vmhostd.log\`，例如 \`host: read of response header failed: ... (op=wifi.snapshot)\`）。
- **一次性 op 探针（仅本诊断版）**：守护进程启动且宿主连上后，会依次探测
  ping / host.info / brightness.get / wifi.snapshot / wifi.known / wifi.scan /
  bluetooth.snapshot / bluetooth.scan / volume.get / airdrop.get 并记录耗时，
  卡住的那个 op 会出现在 \`/tmp/vmhostd.log\` 的 \`op-probe:\` 行里。
  同时守护进程以 \`--verbose\` 运行，会记录每次转发的 op 名（\`control: relay op=...\`），
  因此启用注入后 ControlCenter 发出的真实请求顺序和卡住的那一条也能看到。
  正式版会移除探针与 verbose。

- **蓝牙根因修复（v1.3.5）**：日志拿到真实异常
  \`NSInternalInconsistencyException: Invoke +[setSharedInstanceQueue:] to use BluetoothManager on a thread different than the main\`。
  按提示在首次 \`+[BluetoothManager sharedInstance]\` 之前先
  \`+[setSharedInstanceQueue:]\` 注册一条专用回调队列，蓝牙应从"不可用"变为可用。
- **Wi-Fi 磁贴状态校准（v1.3.5）**：从 ControlCenter 二进制的 iPhone/WiFiState 映射反推出
  \`CWWiFiUIState\` 的真实位值：0x8=关闭、0x10=已开未连接、0x1=已连接。
  之前用的 0/1/2 会被 CC 解码成 \`noHardware\`，所以"设置里明明已连接"而 CC 磁贴显示"Wi-Fi 未连接"。
- **蓝牙能力隔离（v1.3.4）**：探针实测发现唯一的坏点是 BluetoothManager 私有 API——
  首次调用抛异常后永久阻塞，每次烧满 6 秒看门狗并把 Wi‑Fi/亮度/音量一起拖慢。
  现在所有蓝牙 op 走独立串行队列，最多等 1.5 秒；首次失败即熔断，之后立即返回
  \`{"error":"bluetooth_unavailable","detail":"<原因>"}\`，不再影响其它磁贴；
  失败原因会写进 \`/tmp/vmhostd.log\`（\`host error reply\`），供下一步修根因。

## 控制桥是什么

macOS guest 里安装一个 root LaunchDaemon：

    /Library/VirtualMac/ControlBridge/vmhostd     # 监听 AF_VSOCK 9960，等待 iPad 连接
    /usr/local/bin/vmhostctl                      # guest 里的命令行客户端
    /Library/LaunchDaemons/com.mac.virtual.controlbridge.plist

iPad 端的 Virtual Mac 启动虚拟机后主动连上 vsock 9960，回答 guest 的 JSON 请求：

| guest 命令 | 作用 | iPad 端实现 |
| --- | --- | --- |
| \`vmhostctl info\` | 机型 / iPadOS 版本 / 电量 / 充电 / 低电量模式 | UIDevice + sysctl |
| \`vmhostctl brightness 0.5\` | 设置 iPad 亮度，并回读实际值 | BackBoardServices |
| \`vmhostctl brightness get\` | 读取 iPad 当前亮度 | BackBoardServices |
| \`vmhostctl wifi off\` / \`on\` / \`status\` | 开关 / 查询 iPad Wi-Fi，写入后轮询回读 | MobileWiFi |
| \`vmhostctl clipboard get\` | 读取 iPad 剪贴板文本 | UIPasteboard |
| \`vmhostctl clipboard watch\` | 读取 iPad 剪贴板（自动同步同款静默轮询） | UIPasteboard |
| \`vmhostctl clipboard set <文本>\` | 把文本写入 iPad 剪贴板 | UIPasteboard |
| \`vmhostctl open <URL>\` | 在 iPad 上打开链接 | UIApplication |
| \`vmhostctl bluetooth status/on/off\` | 开关 iPad 蓝牙，写后轮询回读 | BluetoothManager |
| 面板「控制中心亮度同步 → 启用注入」 | guest 原生 ControlCenter 亮度滑块控制 iPad 亮度 | DisplayServices interpose（nativecc.dylib） |

设计要点：

1. **不改变 guest 安全策略**：不关 SIP、不改 AMFI permissive、不往 ControlCenter
   注入 dylib；guest 侧只是一个监听 vsock 的 root 守护进程，加一个命令行客户端。
2. **宿主是 vsock 客户端**（和 Apple Pencil 中继同方向），guest 是监听方；
   控制桥端口 9960，与 GuestTools 的 505050、Pencil 的 9949 互不影响。
3. **每项能力都懒加载 + 回读确认**：私有框架用 dlopen/dlsym 解析，符号缺失时
   guest 收到 \`{"error":"..._unavailable"}\` 而不是崩溃；Wi-Fi 写入后轮询回读，
   不信任同步返回值。
4. **权限**：主二进制新增 \`com.apple.backboard.displaybrightness\` 与
   \`com.apple.wifi.manager-access\` 两个 entitlement（其余沿用 1.2.4）。

## 原生控制中心代理（v1.3 新增）

「启用注入」后，macOS 自带控制中心的以下磁贴/滑块会**直接代理 iPad**：

| 控制中心元素 | 代理效果 | 实现 |
| --- | --- | --- |
| 显示器亮度滑块 | iPad 亮度（v1.2 起） | DisplayServices interpose |
| Wi‑Fi 磁贴 | iPad Wi‑Fi 开关、网络列表、加入/断开 | ControlCenterHelper + CoreWLAN hook → 宿主 MobileWiFi/CoreWiFi |
| 蓝牙磁贴 | iPad 蓝牙开关、设备列表、连接/断开 | CoreBluetooth hook → 宿主 BluetoothManager |
| ~~音量滑块~~ | **v1.3.12 起停用**：guest 音量只调虚拟机自己的音频设备，不再代理 iPad | 音量模块默认不编译（\`NCC_VOLUME_PROXY=0\`） |
| 隔空投送磁贴 | 关闭 / 仅联系人 / 所有人 | SFAirDropDiscoveryController 双向 |

注入同时覆盖 \`ControlCenter\` 与 \`ControlCenterHelper\`（后者是 Wi‑Fi/蓝牙磁贴所在的 XPC 服务，
通过合并 GUI 域 \`DYLD_INSERT_LIBRARIES\` 注入，关闭注入时还原）。\`nativecc.dylib\` 是
**arm64 + arm64e 通用二进制**（避免 GUI 域注入影响 arm64 应用），所有 hook 都有进程自门禁与
原始实现回退，宿主不可用时不会改变 guest 原生行为。

> v1.3.12：音量滑块代理已从 dylib 中移除（默认构建不含 5 个 CoreAudio interpose，
> 可用 \`otool -l nativecc.dylib\` 查看：__interpose 区只剩 7 个 DisplayServices 条目）。
> 其余 Wi‑Fi/蓝牙/隔空投送磁贴代理保持不变。

已知：Wi‑Fi/蓝牙磁贴的部分 UI 状态位（queryWiFiUIState 位、CBDevice.deviceFlags）需真机
校准；首次启用后请点开一次 Wi‑Fi/蓝牙磁贴，然后把日志给助手，以便按你的机器微调。

## 安装（Filza / 终端）

1. **完全关闭** Virtual Mac（先正常关闭虚拟机）；
2. 把本目录拷到 iPad，在设备上于本目录执行（需要 root）：

       sh install-on-ipad.sh

脚本会备份原有文件到 app 包内 \`VirtualMac124Backup-时间戳\`，然后替换主二进制、
Info.plist、GuestTools 载荷与 37 个本地化文件，注册新 CDHash 并执行 \`uicache\`。

3. 从主屏幕重新启动 Virtual Mac；下次启动虚拟机时新 GuestTools 载荷会自动安装，
   并把 ControlBridge 守护进程装进 guest。
4. macOS 启动完成后，在 guest 终端执行验证：

       vmhostctl info
       vmhostctl brightness 0.5
       vmhostctl wifi status
       vmhostctl clipboard get

   第一次执行前若提示 command not found，用完整路径
   \`/Library/VirtualMac/ControlBridge/vmhostctl\`。
5. 想跳过命令行：\`open /Library/VirtualMac/ControlBridge/VMHostControls.app\`
   （若本包装备了菜单栏面板）。

## 回滚

    sh install-on-ipad.sh restore

## 验证建议

- \`vmhostctl info\` 能返回 iPad 机型/iPadOS 15.7/电量，说明 vsock 桥双向通了；
- 亮度命令执行后 iPad 屏幕亮度应变化，且返回值与 iPad 实际亮度一致；
- 若 \`vmhostctl wifi off\` 返回 \`power_change_not_observed\`，说明 iPadOS 15.7
  的 MobileWiFi 接口名或权限与预期不同（见 guest 日志
  \`/tmp/com.mac.virtual.controlbridge.err.log\` 与 iPad 端日志 \`[ControlBridge]\`）。
EOF

echo "=== 6/6 打包与发布 ==="
rm -f "$STAGE/$ZIP_NAME"
(cd "$STAGE" && zip -q -X "$ZIP_NAME" VirtualMac Info.plist \
    GuestTools/VirtualMacGuestTools.tar.gz Localizations \
    install-on-ipad.sh README.md SHA256SUMS "$PATCH_NAME")

SHARE_STAGE="$SHARE_DIR/VirtualMac-${RELEASE_VERSION}-${LABEL}"
if [[ -n "$SHARE_DIR" && -d "$SHARE_DIR" ]]; then
    if mkdir -p "$SHARE_STAGE" &&
        cp -p "$STAGE/VirtualMac" "$STAGE/Info.plist" \
            "$STAGE/install-on-ipad.sh" "$STAGE/README.md" \
            "$STAGE/SHA256SUMS" "$STAGE/$PATCH_NAME" "$STAGE/$ZIP_NAME" \
            "$SHARE_STAGE/" &&
        mkdir -p "$SHARE_STAGE/GuestTools" "$SHARE_STAGE/Localizations" &&
        cp -p "$STAGE/GuestTools/VirtualMacGuestTools.tar.gz" \
            "$SHARE_STAGE/GuestTools/" &&
        cp -R "$STAGE/Localizations/." "$SHARE_STAGE/Localizations/"; then
        echo "已发布到 $SHARE_STAGE"
    else
        echo "警告：无法写入 $SHARE_STAGE（共享盘只读或未挂载）" >&2
        echo "      请手动复制：$STAGE" >&2
    fi
else
    echo "共享盘未挂载；如需分发请手动复制 $STAGE"
fi

echo ""
echo "替换包：$STAGE"
echo "  $ZIP_NAME"
echo "  VirtualMac sha256=$main_sha cdhash=$main_cdhash"
echo "  GuestTools=$guesttools_size bytes"
