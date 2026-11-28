# Virtual Mac Host Controls (`VMHostControls.app`)

Guest-side (macOS VM) **menu-bar app** for the Virtual Mac control bridge. It
lets the logged-in guest user drive the iPad host without a terminal:

- **status line** — `iPad: connected` / `iPad: disconnected` /
  `iPad: host_unavailable`, kept fresh by a background `{"op":"ping"}` every
  ~5 s;
- **brightness** — menu item with an `NSSlider` (0..1). `brightness.get` is
  sent when the menu opens; dragging sends `brightness.set` debounced by
  ~80 ms, coalescing a whole drag into one request per pause;
- **Wi-Fi 开/关** — checkable item backed by `wifi.get` (refresh) and
  `wifi.set` (toggle);
- **蓝牙** — a status line (`蓝牙: 已开启` / `蓝牙: 已关闭` / `蓝牙: 不可用
  （code）`) plus a checkable `蓝牙 开/关` toggle backed by `bluetooth.get`
  (refresh, sent when the menu opens) and `bluetooth.set`
  (`{"op":"bluetooth.set","enabled":bool}`). After a toggle the app re-reads
  `bluetooth.get`; `unsupported_operation` / other errors are reported in the
  status line, never in a modal alert;
- **控制中心亮度同步（实验）** — a status line from the local
  `{"op":"nativecc.status"}` reply (`sip` = `enabled`|`disabled`, `injected`
  bool, `dylib` path, optional `hint`) plus `启用注入` (`nativecc.enable`) and
  `关闭注入` (`nativecc.disable`). If `nativecc.enable` replies
  `{"error":"sip_enabled"}`, the section status line, its tooltip and an
  `NSAlert` show the Chinese-first guest-SIP instructions (open “temporarily
  disable guest SIP” for this VM in the Virtual Mac app, fully shut down and
  restart the VM, then enable injection again);
- **剪贴板** submenu — `从 iPad 粘贴` (`clipboard.get` → macOS `NSPasteboard`),
  `发送到 iPad` (`clipboard.set` with the local pasteboard string, capped at
  7000 UTF-8 bytes), and a disabled `iPad 剪贴板预览…` line showing the first
  40 characters of the iPad clipboard;
- **自动同步（iPad ⇄ 本机）** — checkable item, **on by default**, persisted in
  `NSUserDefaults` (`VMHClipboardAutoSync`).  While on, a 0.5 s main-runloop
  timer mirrors plain-text clipboards in both directions:
  - local change (guest copy) → `clipboard.set` to the iPad;
  - iPad change (detected by polling the daemon op `clipboard.sync.poll`,
    which returns only `changeCount`) → `clipboard.get` is called **once**, and
    the text is written to `NSPasteboard`.  Polling the contents directly
    would make iOS show its "Pasted from" banner every 0.5 s; `changeCount` is
    metadata and stays silent, so the steady state has no banner and each real
    iPad copy costs at most one banner (the unavoidable iOS privacy affordance;
    the same applies to any app that pastes automatically).

  Echo suppression uses both `changeCount`s (the status item shows the last
  sync message).  Oversized clipboard text (> 7 KB) is **skipped**, never
  silently truncated (the explicit "发送到 iPad" item still truncates).  The
  loop lives here because this agent is the only guest process inside the Aqua
  session (`NSPasteboard` needs the user's bootstrap namespace); it is loaded
  by a per-user LaunchAgent, so sync starts at login with the menu bar.
  `defaults write com.mac.virtual.controlbridge.panel VMHClipboardAutoSync
  -bool NO` turns it off when the menu is not at hand.  A per-user `flock` on
  `/tmp/com.mac.virtual.controlbridge.panel.lock` keeps a second instance from
  starting: two loops would see each other's writes as local copies and bounce
  text between them.
- **device info** — dynamic item with iPad model identifier, iPadOS version,
  battery percentage and charging state from `host.info`, refreshed when the
  menu opens and when the host (re)connects;
- **在 iPad 上打开 URL…** — `NSAlert` with an `NSTextField` →
  `{"op":"open.url","url":"..."}`;
- **重新连接 / 关于 / 退出**.

It is a local client of `vmhostd`; the wire details are unchanged from
`vmhostctl`: one JSON object per line over the unix control socket. It does not
touch the vsock channel itself.

## Files

| File | Purpose |
| --- | --- |
| `VMHostControls.m` | single-file AppKit app (menu bar + async unix-socket JSON client + `--probe`) |
| `Info.plist` | app bundle plist (`LSUIElement`, no Dock icon) |
| `com.mac.virtual.controlbridge.panel.plist` | per-user LaunchAgent (`LimitLoadToSessionType Aqua`) |
| `build.sh` | arm64 / macOS 12.0+ build + ad-hoc codesign |
| `README.md` | this file |

## Build

```sh
./build.sh                    # -> ./build/VMHostControls.app
OUT=/tmp/panel-build ./build.sh
```

The script compiles with
`xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=12.0 -fblocks
-fobjc-arc -framework AppKit -framework Foundation`, assembles
`$OUT/VMHostControls.app/Contents/{Info.plist,MacOS/VMHostControls,Resources/}`
and ad-hoc signs the bundle (`codesign --force --sign -`) so it loads on the
jailbroken guest without a developer identity.

It prints the final bundle path, e.g. `.../build/VMHostControls.app`.

## Run

Directly (development / testing):

```sh
open ./build/VMHostControls.app
# equivalent: ./build/VMHostControls.app/Contents/MacOS/VMHostControls
```

The app is `LSUIElement`: it adds a status item to the menu bar and shows no
Dock icon and no window. Click the menu-bar icon to open the menu.

### LaunchAgent (console user)

The payload installs the app at
`/Library/VirtualMac/ControlBridge/VMHostControls.app` and the LaunchAgent at
`/Library/LaunchAgents/com.mac.virtual.controlbridge.panel.plist`. Load it into
the **console user's Aqua session** (not the system domain — it is a GUI
agent, and the domain user must be the logged-in user):

```sh
# from the installed payload (files must be owned by a non-root, non-writable
# user for a LaunchAgent: root:wheel 0755 dirs, 0644 plist):
launchctl bootout gui/"$(id -u)"/com.mac.virtual.controlbridge.panel 2>/dev/null || true
launchctl bootstrap gui/"$(id -u)" \
    /Library/LaunchAgents/com.mac.virtual.controlbridge.panel.plist

# inspect / stop:
launchctl print gui/"$(id -u)"/com.mac.virtual.controlbridge.panel
launchctl bootout gui/"$(id -u)"/com.mac.virtual.controlbridge.panel
```

For a hand-built bundle, either copy it to the path in `ProgramArguments` or
edit a copy of the plist to point at `$OUT/VMHostControls.app/...` before
loading it. launchd logs go to
`/tmp/com.mac.virtual.controlbridge.panel.{out,err}.log`.

## Usage notes (no screenshots needed)

1. Click the menu-bar icon (a display glyph) once. The menu opens and refreshes
   itself: ping/status, brightness, Wi-Fi, Bluetooth, Control Center sync,
   device info, clipboard preview.
2. **Brightness** — drag the slider. The `NSSlider` is embedded in the menu
   item; the value label tracks the drag. The set request is debounced
   (~80 ms) and coalesced, so one drag produces about one request. The slider
   snaps to the value read back from the iPad.
3. **Wi-Fi 开/关** — the item shows a checkmark when iPad Wi-Fi is on. Clicking
   reads the current state first (`wifi.get` on menu open) and toggles with
   `wifi.set`. Failures such as `power_change_not_observed` / `wifi_unavailable`
   appear in the status line.
4. **蓝牙 开/关** — the `蓝牙:` status line shows the `bluetooth.get` result
   (`已开启` / `已关闭` / `不可用（code）`), and the checkable item toggles it:
   `bluetooth.set` with `{"enabled":bool}`, then a fresh `bluetooth.get`.
   `unsupported_operation` (iPad side not implemented yet) is shown in the
   status line and the toggle tooltip, not as an alert.
5. **控制中心亮度同步（实验）** — the status line merges `nativecc.status`
   (`SIP 已开启/已关闭 · 已注入/未注入（hint）`), with `sip`/`injected`/`dylib`
   in the tooltip. `启用注入` sends `nativecc.enable`, `关闭注入` sends
   `nativecc.disable`, and both re-read `nativecc.status` afterwards. If SIP
   is still on, `nativecc.enable` answers `{"error":"sip_enabled"}` and the app
   shows the Chinese-first instructions (open “temporarily disable guest SIP”
   for the VM in the Virtual Mac app, fully shut down and restart, then try
   again) in the section tooltip and in an `NSAlert`.
6. **剪贴板** — `从 iPad 粘贴` copies the iPad clipboard string into the macOS
   pasteboard (use ⌘V anywhere in the guest); `发送到 iPad` sends the current
   macOS pasteboard string (capped at 7000 UTF-8 bytes) to the iPad; the
   disabled preview line shows the first 40 characters of the iPad clipboard.
7. **Device info** — model identifier (e.g. `iPad13,8`), iPadOS version,
   battery percentage and charging state, e.g.
   `iPad 设备信息: iPad13,8 · iPadOS 15.7 · 电量 82% · 充电中`.
8. **在 iPad 上打开 URL…** — a text field dialog; the URL is sent verbatim as
   `open.url`, so include a scheme (`https://`, `shortcuts://`, …).
9. **重新连接** — clears cached state (Wi-Fi/Bluetooth/nativecc included),
   re-resolves the socket path and pings again (useful after restarting
   `vmhostd` or the host app).
10. **退出** — terminates the agent. `KeepAlive.SuccessfulExit=false` means a
    clean quit is not relaunched; a crash is.

Every socket operation runs on one private serial dispatch queue; the AppKit
main thread never blocks, so opening the menu or dragging the slider is always
responsive even when the daemon or host is gone. Each request has a single 3 s
deadline covering connect + write + read; on failure the status line shows
`iPad: disconnected`, `iPad: host_unavailable`, or the daemon error code (e.g.
`host_timeout`) instead of an alert.

## Testing without a GUI

```sh
BIN=./build/VMHostControls.app/Contents/MacOS/VMHostControls

# no daemon reachable: one transport-error line per read-only op, exit 1
"$BIN" --probe; echo $?

# safe read-only probe against the live daemon: ping, bluetooth.get,
# nativecc.status (never mutates Bluetooth or injection state)
"$BIN" --probe

# full request/response probe against a throwaway mock (mutations allowed here)
python3 /tmp/panel-mock.py --socket /tmp/panel-mock.sock --mode ok &
"$BIN" --probe-mock /tmp/panel-mock.sock

# mock mode where nativecc.enable answers {"error":"sip_enabled"}
python3 /tmp/panel-mock.py --socket /tmp/panel-mock-sip.sock --mode sip &
"$BIN" --probe-mock /tmp/panel-mock-sip.sock
```

`--probe` sends `ping`, `bluetooth.get` and `nativecc.status`, prints one
`<op> <raw JSON reply>` line per op on stdout (parsed fields go to stderr) and
exits `0` only when every reply arrived without an `{"error":...}` field (`1`
otherwise).

`--probe-mock PATH` sends `bluetooth.get`, `bluetooth.set`
(`enabled:false`), `nativecc.status`, `nativecc.enable` and
`nativecc.disable` to exactly `PATH` and prints the same format. It refuses
(exit `2`) the live socket paths — including symlinks resolving to them — so it
can never toggle the iPad's real Bluetooth or injection state. A
`nativecc.enable` → `{"error":"sip_enabled"}` reply is expected and handled:
the probe prints the same Chinese-first explanation the menu shows and still
exits `0`. `--verbose` logs diagnostics to stderr (op names and sizes only —
never clipboard text). `--socket PATH` overrides the socket path (the mock
probe always uses its explicit path).

Payloads consumed by the panel:

| Request | Reply |
| --- | --- |
| `{"op":"bluetooth.get"}` | `{"enabled":true,...}` (the fork's `{"powered":…}` alias is accepted too) or `{"error":…}` |
| `{"op":"bluetooth.set","enabled":false}` | same shape as `bluetooth.get`; the panel then re-reads `bluetooth.get` |
| `{"op":"nativecc.status"}` | `{"sip":"disabled","injected":false,"dylib":"/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib","hint":"…"}` |
| `{"op":"nativecc.enable"}` | `{"injected":true,...}` or `{"error":"sip_enabled"}` |
| `{"op":"nativecc.disable"}` | `{"injected":false,...}` |

The mock daemon is a throwaway test helper in `/tmp`; it is not part of the
payload.

Socket lookup order: `$VMHOSTD_SOCKET`, then
`/var/run/com.mac.virtual.controlbridge.sock` if it exists, then
`/tmp/com.mac.virtual.controlbridge.sock` (the daemon's fallback when
`/var/run` is not writable), then the `/var/run` default for error messages.

## Security note

The control socket is a **guest-local unix socket**, not a network listener:
nothing outside the VM can reach it. However it is created by `vmhostd` with
mode **0666**, so *any* local user/process in the guest that can connect to it
can drive the iPad host (brightness, Wi-Fi, clipboard, opening URLs). This
matches the prototype trade-off documented in the parent `README.md`; for
production, tighten the socket to `0660` with a dedicated group (or add
`getpeereid(3)`/code-signing checks) and point the panel at it. The app itself
opens only the unix socket, never the vsock port, and never executes local
commands — every action is a JSON request relayed to the host app.
