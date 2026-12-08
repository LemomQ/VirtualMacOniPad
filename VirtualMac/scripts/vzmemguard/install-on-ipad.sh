#!/bin/sh
# VZMemGuard 1.1
#
# 让 iPad 在锁屏/充电过夜时跳过“内存维护 userspace reboot”，
# 使 Virtual Mac 的 VM 可以正常挂起、第二天照常唤醒。
#
# 背景：iOS 的 /usr/libexec/mmaintenanced 在真正执行 userspace reboot 前会
# stat /private/var/mobile/Library/MemoryMaintenance/mmaintenanced，把它当作
# “上一次重启时间”；距现在不到 20 小时就跳过重启。这个 launchd 任务每 6 小时
# touch 一次该文件，使 20 小时保护始终成立。
#
# 用法（在 iPad 上以 root 执行）：
#   sh install-on-ipad.sh            安装（或重装）并立即 touch 一次
#   sh install-on-ipad.sh status     查看任务状态、时间戳、最近的 301 报告
#   sh install-on-ipad.sh verify     只做检查；失败时返回非 0
#   sh install-on-ipad.sh touch      手动刷新时间戳
#   sh install-on-ipad.sh uninstall  卸载，恢复系统原有维护行为
#
# 安装/卸载都不需要 ldrestart，也不会影响正在运行的 VM。

set -eu

LABEL=com.mac.vzmemguard
TARGET=/private/var/mobile/Library/MemoryMaintenance/mmaintenanced
CRASH=/var/mobile/Library/Logs/CrashReporter
INTERVAL=21600            # plist 里的 StartInterval：6 小时
PROTECT_WINDOW=72000      # mmaintenanced 的 20 小时保护窗口
failures=0

# 从 SSH/Filza 继承的 PATH 可能把 TrollStore fakeroot 排在前面，那里的
# touch/date/launchctl 都是包装器。这里显式重置，避免选错二进制。
PATH="/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PATH

die() { echo "错误：$*" >&2; exit 1; }
warn() { echo "注意：$*" >&2; }
ok()   { echo "ok   $*"; }
fail() { echo "FAIL $*"; failures=$((failures + 1)); }

need_root() {
    test "$(id -u)" = 0 || die "请以 root 运行（su 或 SSH 登录 root）"
}

# rootless（Dopamine，/var/jb）与 rootful（Taurine）的路径不同。
PREFIX=""
if test -d /var/jb; then
    PREFIX=/var/jb
fi
TOUCH="$PREFIX/usr/bin/touch"
DAEMONS="$PREFIX/Library/LaunchDaemons"
PLIST="$DAEMONS/$LABEL.plist"
DIR="$(cd "$(dirname "$0")" && pwd)"
TEMPLATE="$DIR/com.mac.vzmemguard.plist.in"

launchctl_bin() {
    # TrollStore 的 fakeroot 里也有一个 launchctl 包装器，用它 bootstrap
    # 系统域会报 "Requestor is not a platform binary"，所以优先用越狱自带的。
    if test -x "$PREFIX/usr/bin/launchctl"; then
        echo "$PREFIX/usr/bin/launchctl"
    elif test -x /bin/launchctl; then
        echo /bin/launchctl
    elif command -v launchctl >/dev/null 2>&1; then
        command -v launchctl
    else
        echo "$PREFIX/usr/bin/launchctl"
    fi
}

job_field() {
    # $1 = launchctl print 输出，$2 = 字段名（runs / last exit code / state）
    printf '%s\n' "$1" | while IFS= read -r line; do
        case "$line" in
            *"$2 = "*)
                printf '%s\n' "${line##*"$2 = "}"
                break
                ;;
        esac
    done
}

file_mtime() {
    # Procursus coreutils 的 stat 是 GNU 语义（-c %Y），系统 stat 是 BSD
    # 语义（-f %m）；两个都试，取到数字为止。
    mtime="$(stat -f %m "$TARGET" 2>/dev/null || true)"
    case "$mtime" in
        ''|*[!0-9]*) mtime="$(stat -c %Y "$TARGET" 2>/dev/null || true)" ;;
    esac
    case "$mtime" in
        ''|*[!0-9]*) mtime=0 ;;
    esac
    printf '%s\n' "$mtime"
}

guard_age() {
    mtime="$(file_mtime)"
    now="$(date +%s)"
    age=$((now - mtime))
    if test "$age" -lt 0; then
        age=0
    fi
    echo "$age"
}

human_age() {
    # $1 = 秒
    days=$(( $1 / 86400 ))
    hours=$(( ($1 % 86400) / 3600 ))
    minutes=$(( ($1 % 3600) / 60 ))
    if test "$days" -gt 0; then
        echo "${days} 天 ${hours} 小时"
    elif test "$hours" -gt 0; then
        echo "${hours} 小时 ${minutes} 分"
    else
        echo "${minutes} 分"
    fi
}

remaining_window() {
    left=$((PROTECT_WINDOW - $1))
    if test "$left" -lt 0; then
        left=0
    fi
    echo "$left"
}

count_301() {
    count=0
    for file in "$CRASH"/SystemMemoryReset-*; do
        if test -e "$file"; then
            count=$((count + 1))
        fi
    done
    echo "$count"
}

render_plist() {
    # 不用 sed：设备上的 sed 可能来自 fakeroot，也可能根本不在 PATH 里。
    while IFS= read -r line || test -n "$line"; do
        case "$line" in
            *@TOUCH@*)
                line="${line%%@TOUCH@*}$TOUCH${line#*@TOUCH@}"
                ;;
        esac
        printf '%s\n' "$line"
    done < "$TEMPLATE" > "$PLIST"
}

do_install() {
    need_root
    test -f "$TEMPLATE" || die "缺少 $TEMPLATE"
    test -x "$TOUCH" || die "缺少 $TOUCH（这台设备可能不是越狱环境）"
    test -d "$DAEMONS" || die "缺少 $DAEMONS"
    test -d "$(dirname "$TARGET")" || die "缺少 $(dirname "$TARGET")，这台设备可能没有这套内存维护机制"

    if ! test -f "$TARGET"; then
        warn "$TARGET 不存在，先创建一个空文件"
        "$TOUCH" "$TARGET"
    fi

    render_plist
    chmod 644 "$PLIST"
    chown 0:0 "$PLIST" 2>/dev/null || true

    LC="$(launchctl_bin)"
    "$LC" bootout "system/$LABEL" >/dev/null 2>&1 || true
    "$LC" bootstrap system "$PLIST"
    "$LC" enable "system/$LABEL" >/dev/null 2>&1 || true

    # RunAtLoad 会立刻跑一次；这里再显式 touch 一次，保证装完即生效。
    "$TOUCH" "$TARGET"

    echo "已安装 $LABEL"
    echo "  plist：$PLIST"
    echo "  每 6 小时 touch：$TARGET"
    if test -n "$PREFIX"; then
        echo "  越狱环境：rootless（$PREFIX）"
    else
        echo "  越狱环境：rootful"
    fi
    echo ""
    do_status
}

do_status() {
    LC="$(launchctl_bin)"
    OUT="$("$LC" print "system/$LABEL" 2>/dev/null || true)"

    echo "== launchd 任务 =="
    if test -z "$OUT"; then
        echo "（未加载）"
    else
        echo "已加载：system/$LABEL"
        echo "  state：$(job_field "$OUT" state)"
        echo "  runs：$(job_field "$OUT" runs)"
        echo "  last exit code：$(job_field "$OUT" "last exit code")"
        echo "  run interval：$(job_field "$OUT" "run interval")"
        echo "  （state = not running 是正常的：这个任务是一次性 touch）"
    fi
    echo ""
    echo "== 时间戳文件 =="
    if test -f "$TARGET"; then
        ls -l "$TARGET"
        age="$(guard_age)"
        echo "  距今：$(human_age "$age")"
        echo "  20 小时保护剩余：约 $(human_age "$(remaining_window "$age")")"
    else
        echo "（不存在）"
    fi
    echo ""
    echo "== 系统内存重置报告（301）=="
    echo "总数：$(count_301)"
    ls -t "$CRASH"/SystemMemoryReset-* 2>/dev/null | head -n 3 || true
    exit 0
}

do_verify() {
    LC="$(launchctl_bin)"
    OUT="$("$LC" print "system/$LABEL" 2>/dev/null || true)"

    echo "== VZMemGuard 检查 =="
    if test -f "$PLIST"; then ok "plist 存在：$PLIST"; else fail "plist 不存在：$PLIST"; fi
    if test -n "$OUT"; then ok "任务已加载：system/$LABEL"; else fail "任务未加载：system/$LABEL"; fi

    runs="$(job_field "$OUT" runs)"
    runs="${runs:-0}"
    if test "$runs" -ge 1 2>/dev/null; then
        ok "任务至少运行过一次（runs=$runs）"
    else
        fail "任务从未运行（runs=$runs）"
    fi

    code="$(job_field "$OUT" "last exit code")"
    if test "${code:-1}" = 0; then
        ok "上次退出码为 0"
    else
        fail "上次退出码为 ${code:-未知}"
    fi

    if test -f "$TARGET"; then
        age="$(guard_age)"
        if test "$age" -lt "$PROTECT_WINDOW"; then
            ok "时间戳年龄 $(human_age "$age") 小于 20 小时"
        else
            fail "时间戳年龄 $(human_age "$age") 已达 20 小时，保护失效"
        fi
        if test "$age" -ge "$INTERVAL"; then
            warn "上次 touch 已超过 6 小时：设备可能整夜休眠，launchd 只在唤醒后补跑；只要不到 20 小时仍然安全"
        fi
    else
        fail "时间戳文件不存在：$TARGET"
    fi

    echo ""
    if test "$failures" -eq 0; then
        echo "结果：通过"
        exit 0
    fi
    echo "结果：$failures 项失败"
    exit 1
}

do_touch() {
    need_root
    test -f "$TARGET" || die "缺少 $TARGET"
    "$TOUCH" "$TARGET"
    echo "已刷新：$(ls -l "$TARGET")"
    echo "  距今：$(human_age "$(guard_age)")"
}

do_uninstall() {
    need_root
    LC="$(launchctl_bin)"
    "$LC" bootout "system/$LABEL" >/dev/null 2>&1 || true
    rm -f "$PLIST"
    echo "已卸载 $LABEL。系统会恢复原有的夜间内存维护重启行为。"
}

case "${1:-}" in
    ""|install) do_install ;;
    status|check) do_status ;;
    verify) do_verify ;;
    touch) do_touch ;;
    uninstall|remove) do_uninstall ;;
    *) die "未知参数：$1（可用：install / status / verify / touch / uninstall）" ;;
esac
