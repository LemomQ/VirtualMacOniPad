#!/bin/bash
# 把「1.2.4 + 控制桥 + 触控板/滚轮修复 + 全屏声明」的构建结果打包成设备
# 替换包，并确认这一版：
#   1) 不含定位后台保活（不编译 VZLocationKeepAlive、Info.plist 无 location）；
#   2) 不含剪贴板共享（宿主删除 clipboard.* op，guest 面板删除剪贴板菜单，
#      启动和刷新时都不再读取 NSPasteboard）；
#   3) App 进后台时显式 pauseWithCompletionHandler: 暂停 VM，回前台 resume；
#   4) 恢复后通过 AppleQEMUGuestAgent 把宿主时间同步给 guest；
#   5) 恢复 1.2.4 的剪贴板双向自动同步（默认开启）。
#
# 前置：先构建 app：
#     PATH="$PWD/../../toolchain/bin:$PATH" bash scripts/build-ipad-app.sh
#
# 本脚本不重新编译，只打包 build/ipad-app/VirtualMac.app 并发布到共享盘。
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

need_command plutil
need_command shasum
need_command zip
need_command tar
need_command ldid
need_command lipo
need_command strings

RELEASE_VERSION="1.2.4"
LABEL="clean-pause-timesync-clip"
STAGE="$VZ_BUILD_ROOT/release/VirtualMac-${RELEASE_VERSION}-${LABEL}"
ZIP_NAME="VirtualMac-${RELEASE_VERSION}-${LABEL}.zip"
PATCH_NAME="VirtualMacOniPad-${RELEASE_VERSION}-clean-pause-timesync-clip.patch"
APP="$VZ_BUILD_ROOT/ipad-app/VirtualMac.app"
INSTALL_TEMPLATE="$SCRIPT_DIR/clean-pause-timesync-clip-124-install.sh.in"
SHARE_DIR="${VZ_124_SHARE_DIR:-/Volumes/My Shared Files/File Provider Storage/macOS 测试}"
BASE_COMMIT="$(git -C "$VZ_REPO_ROOT" rev-parse --short HEAD)"

need_file "$APP/VirtualMac"
need_file "$APP/Info.plist"
need_file "$APP/GuestTools/VirtualMacGuestTools.tar.gz"
need_file "$INSTALL_TEMPLATE"

echo "=== 1/6 校验构建结果（无定位保活 + 控制桥 + 全屏） ==="
[[ "$(plutil -extract CFBundleShortVersionString raw "$APP/Info.plist")" == "$RELEASE_VERSION" ]] ||
    die "Info.plist 版本不是 $RELEASE_VERSION"
case "$(plutil -extract UIRequiresFullScreen raw "$APP/Info.plist")" in
    1 | true) ;;
    *) die "Info.plist 缺少 UIRequiresFullScreen=true" ;;
esac

# 定位保活必须彻底不存在：没有 location 后台模式，也没有用途说明。
backgrounds="$(plutil -extract UIBackgroundModes json -o - "$APP/Info.plist")"
[[ "$backgrounds" == '["audio"]' ]] ||
    die "UIBackgroundModes 应只有 audio，实际：$backgrounds"
for key in NSLocationWhenInUseUsageDescription \
    NSLocationAlwaysAndWhenInUseUsageDescription NSLocationAlwaysUsageDescription; do
    if plutil -extract "$key" raw "$APP/Info.plist" >/dev/null 2>&1; then
        die "Info.plist 仍包含 $key"
    fi
done

BIN="$APP/VirtualMac"
for pattern in "location keepalive" "CLLocationManager" "VZLocationKeepAlive"; do
    actual="$(strings -a "$BIN" | grep -c "$pattern" || true)"
    [[ "$actual" == 0 ]] ||
        die "主二进制仍包含定位保活痕迹：$pattern（$actual 处）"
done
assert_bin_present() {
    local pattern="$1" label="$2" actual
    actual="$(strings -a "$BIN" | grep -c "$pattern" || true)"
    [[ "$actual" -ge 1 ]] || die "主二进制缺少 $label（$pattern）"
}
assert_bin_present "\[ControlBridge\]" "控制桥宿主实现"
assert_bin_present "connectToPort:completionHandler:" "vsock 连接"
assert_bin_present "BKSDisplayBrightnessGetCurrent" "亮度私有 API"
assert_bin_present "TrackpadScrollingSpeed" "触控板滚动速度设置"
assert_bin_present "pauseWithCompletionHandler:" "后台显式暂停 VM"
assert_bin_present "resumeWithCompletionHandler:" "前台恢复 VM"
assert_bin_present "VM paused" "后台暂停日志"
assert_bin_present "setting guest clock" "guest 时间同步"
assert_bin_present "guest clock sync" "时间同步结果日志"
echo "--- 剪贴板共享必须恢复 ---"
for pattern in "clipboard.get" "clipboard.set" "clipboard.info"; do
    actual="$(strings -a "$BIN" | grep -c "$pattern" || true)"
    [[ "$actual" -ge 1 ]] ||
        die "主二进制缺少剪贴板共享代码：$pattern"
done
echo "--- 控制桥 entitlements ---"
ents="$(ldid -e "$BIN")"
for key in com.apple.backboard.displaybrightness com.apple.wifi.manager-access \
    com.apple.bluetooth.control com.apple.bluetooth.system; do
    printf '%s\n' "$ents" | grep -q "$key" ||
        die "主二进制缺少 entitlement：$key"
done

echo "--- GuestTools 载荷必须带 ControlBridge + 面板 ---"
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

PANEL_BIN="$VZ_BUILD_ROOT/guest-tools/controlbridge-panel/VMHostControls.app/Contents/MacOS/VMHostControls"
need_file "$PANEL_BIN"
grep -q "clipboardItem" \
    "$VZ_REPO_ROOT/vz/guest/controlbridge/panel/VMHostControls.m" ||
    die "面板缺少剪贴板菜单"
grep -q "Automatic clipboard sync: on by default" \
    "$VZ_REPO_ROOT/vz/guest/controlbridge/panel/VMHostControls.m" ||
    die "面板的剪贴板自动同步不是默认开启"

NATIVECC_DYLIB="$VZ_BUILD_ROOT/guest-tools/payload/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib"
need_file "$NATIVECC_DYLIB"
nativecc_archs="$(lipo -archs "$NATIVECC_DYLIB")"
printf '%s\n' "$nativecc_archs" | grep -q "arm64" ||
    die "nativecc.dylib lacks the arm64 slice: $nativecc_archs"
printf '%s\n' "$nativecc_archs" | grep -q "arm64e" ||
    die "nativecc.dylib lacks the arm64e slice: $nativecc_archs"

localization_count=0
for source in "$APP"/*.lproj/Localizable.strings; do
    test -f "$source" || continue
    if grep -q "Trackpad Scrolling Speed" "$source"; then
        localization_count=$((localization_count + 1))
    fi
done
[[ "$localization_count" == 37 ]] ||
    die "本地化字符串数量不符：$localization_count（预期 37）"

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
git -C "$GIT_ROOT" add -N \
    VirtualMac/scripts/build-124-noloc-noclip-replacement.sh \
    VirtualMac/scripts/noloc-noclip-124-install.sh.in \
    VirtualMac/scripts/build-124-clean-replacement.sh \
    VirtualMac/scripts/clean-124-install.sh.in \
    VirtualMac/scripts/build-124-clean-pause-replacement.sh \
    VirtualMac/scripts/clean-pause-124-install.sh.in \
    VirtualMac/scripts/build-124-clean-pause-timesync-replacement.sh \
    VirtualMac/scripts/clean-pause-timesync-124-install.sh.in \
    VirtualMac/scripts/build-124-clean-pause-timesync-clip-replacement.sh \
    VirtualMac/scripts/clean-pause-timesync-clip-124-install.sh.in \
    2>/dev/null || true
git -C "$GIT_ROOT" diff HEAD -- \
    VirtualMac/scripts VirtualMac/vz VirtualMac/tests VirtualMac/resources \
    >"$STAGE/$PATCH_NAME"

echo "=== 5/6 生成 README ==="
cat >"$STAGE/README.md" <<EOF
# Virtual Mac ${RELEASE_VERSION} 无定位 + 后台暂停 + 恢复时间同步 + 剪贴板同步

- 基线：upstream **${RELEASE_VERSION}** + 宿主控制桥（亮度同步）+
  触控板轴向锁定/鼠标滚轮减速 + 全屏声明（当前仓库 HEAD \`${BASE_COMMIT}\`）
- 主二进制：sha256 \`${main_sha}\`，cdhash \`${main_cdhash}\`，${main_size} 字节
- GuestTools 载荷：${guesttools_size} 字节
- 源码补丁：\`${PATCH_NAME}\`（相对 ${BASE_COMMIT} 的改动，可直接 \`git apply\`）

## 本版改动

| 项目 | 改动 |
| --- | --- |
| 后台暂停 | App 收到 \`UIApplicationDidEnterBackgroundNotification\` 后调用
\`pauseWithCompletionHandler:\` 暂停 VM；回前台调用 \`resumeWithCompletionHandler:\`
恢复。暂停期间申请一个后台任务，保证 framework 有时间完成暂停；如果暂停还没完成
用户就回前台，完成回调会立即 resume |
| 定位保活 | 删除 \`VZLocationKeepAlive\` 的启动/停止调用与编译；Info.plist 删除
\`location\` 后台模式和三条 \`NSLocation*\` 说明；不再链接 CoreLocation |
| 剪贴板共享 | 恢复 1.2.4 的双向纯文本自动同步：宿主 \`clipboard.get / set / info\`，
guest 面板剪贴板菜单与 0.5 秒自动同步（默认开启，菜单可关） |
| 恢复时间同步 | VM 恢复后调用 \`VZGuestToolsSyncTime()\`：通过
\`AppleQEMUGuestAgent\` 的 guest-exec 以 root 执行
\`/bin/date -u <MMDDhhmmYYYY.SS>\`，把宿主的 UTC 时间写入 guest；失败自动重试 2 次 |
| 其余功能 | 控制桥、亮度同步、触控板修复、全屏声明不变 |

## 行为

- 锁屏/切到后台后，App 会**显式暂停 VM**，不再依赖 iOS 是否挂起 App；解锁/回前台恢复。
- 恢复后会把 iPad 的当前时间同步给 guest，guest 时钟不再落后；日志里会出现
  \`time sync ok\`。
- 暂停会冻结 guest（时钟停、CPU 停），但**不释放内存**；夜间防 \`SystemMemoryReset\`
  仍然靠 VZMemGuard。
- 剪贴板双向自动同步已恢复（默认开启）；它只在 App 前台/恢复后运行，不会影响
  后台由 App 显式执行的 VM 暂停。
- 不再请求定位权限。

## 验证

guest 里锁屏前后对比：

    date                 # 暂停期间时钟会停
    sysctl -n kern.boottime
    uptime               # 与 iPad 上的实际时间比较

日志写在 iPad 的 \`/tmp/virtual-mac-pause.log\`：

    cat /tmp/virtual-mac-pause.log
    # pause requested (state=1)
    # VM paused (app in background)
    # resume requested
    # VM resumed (app in foreground)
    # time sync ok

## 安装

在 iPad 上进入本目录执行（需要 root）：

    sh install-on-ipad.sh

然后完全退出 Virtual Mac 并从主屏幕重新启动。

## 回滚

    sh install-on-ipad.sh restore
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
