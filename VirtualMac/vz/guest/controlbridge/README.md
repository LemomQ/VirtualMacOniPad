# Virtual Mac guest control bridge (`vmhostd` + `vmhostctl`)

Guest-side (macOS VM) half of the iPad host-function control bridge.

- `vmhostd` — root LaunchDaemon. Listens on **AF_VSOCK port 9960**
  (`VMADDR_CID_ANY`) for the iPad host app, and on a **unix control socket**
  for guest-local CLI clients. It relays JSON requests to the host app and
  returns the host's JSON reply. It contains **no host-function logic**.
- `vmhostctl` — CLI that talks to `vmhostd` over the unix socket.
- `com.mac.virtual.controlbridge.plist` — launchd definition.
- `build.sh` — builds both binaries for arm64 / macOS 12.0+.

## Build

```sh
./build.sh                  # -> ./build/vmhostd, ./build/vmhostctl
OUT=/tmp/cbridge ./build.sh # -> /tmp/cbridge/vmhostd, ...
```

The script uses
`xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=12.0 -fblocks
-framework Foundation` and ad-hoc codesigns (`codesign --force --sign -`) the
outputs when `codesign` is available.

## Install (guest VM, as root)

The host app's guest-tools payload copies these files into the VM:

| File | Guest install path |
| --- | --- |
| `vmhostd` | `/Library/VirtualMac/ControlBridge/vmhostd` (mode 0755, root:wheel) |
| `vmhostctl` | `/usr/local/bin/vmhostctl` (mode 0755) — optional convenience |
| `com.mac.virtual.controlbridge.plist` | `/Library/LaunchDaemons/com.mac.virtual.controlbridge.plist` (root:wheel, 0644) |

Load it manually with:

```sh
sudo chown root:wheel /Library/LaunchDaemons/com.mac.virtual.controlbridge.plist
sudo chmod 644 /Library/LaunchDaemons/com.mac.virtual.controlbridge.plist
sudo launchctl bootout system/com.mac.virtual.controlbridge 2>/dev/null || true
sudo launchctl bootstrap system /Library/LaunchDaemons/com.mac.virtual.controlbridge.plist
# legacy equivalent on older guests:
# sudo launchctl load /Library/LaunchDaemons/com.mac.virtual.controlbridge.plist
```

The daemon is started by launchd `RunAtLoad` and kept alive after crashes
(`KeepAlive.SuccessfulExit=false`, `ThrottleInterval=5`). It runs as `root`,
writes `/tmp/com.mac.virtual.controlbridge.{out,err}.log` (launchd) plus its
own `/tmp/vmhostd.log`.

Runtime files:

| Path | Purpose |
| --- | --- |
| `/var/run/com.mac.virtual.controlbridge.sock` | unix control socket, mode **0660 root:staff** when the daemon runs as root (debug fallback under /tmp keeps 0666) |
| `/var/run/com.mac.virtual.controlbridge.pid` | flock-guarded pidfile |

When `/var/run` is not writable (e.g. running the daemon manually as a normal
user), both default paths automatically fall back to
`/tmp/com.mac.virtual.controlbridge.{sock,pid}` and the fallback is logged.

## Local-only ops

These are answered by `vmhostd` itself and never reach the host app:

| Op | Purpose |
| --- | --- |
| `nativecc.status` / `nativecc.enable` / `nativecc.disable` | Control Center brightness hook via the `vmhostcc` helper |
| `clipboard.sync.poll` | quiet relay of `clipboard.info` (iPad `changeCount` only) used by the menu-bar panel's automatic clipboard sync; no per-poll debug log line and no iOS "Pasted from" banner because the pasteboard contents are not read |

`vmhostctl clipboard watch` sends `clipboard.sync.poll` and prints the iPad
`changeCount` — the same metadata poll the panel performs every 0.5 s.
`vmhostctl clipboard get` reads the actual text (and triggers the iOS
"Pasted from" banner, by design).
Production target is `/var/run` (root daemon).

## Usage

```sh
vmhostctl info
vmhostctl ping
vmhostctl brightness get
vmhostctl brightness 0.5
vmhostctl volume 0.3
vmhostctl wifi on            # wifi off | wifi status
vmhostctl bluetooth status
vmhostctl clipboard get
vmhostctl clipboard set hello from the VM
vmhostctl open https://example.com
vmhostctl --pretty info
vmhostctl --raw '{"op":"host.info"}'
vmhostctl --socket /tmp/com.mac.virtual.controlbridge.sock ping
```

`vmhostctl` prints the daemon/host JSON reply. It exits `0` on success, `1`
on an `{"error":...}` reply or when the daemon is unreachable, and `2` on
usage errors. `VMHOSTD_SOCKET` overrides the default socket path.

Direct socket use (one JSON object per line):

```sh
printf '{"op":"ping"}\n' | nc -U /var/run/com.mac.virtual.controlbridge.sock
```

## Local-only operations (`nativecc.*`)

These are answered by `vmhostd` itself and are **never** relayed to the iPad:

| op | reply |
| --- | --- |
| `{"op":"nativecc.status"}` | `{"sip":"disabled"\|"protected"\|"enabled"\|"unknown","csrutil":"enabled\|disabled\|unknown","injected":bool,"dylib":"...","hint":"..."}` — `sip` is the **enforced** kernel policy (`csr_check`), `csrutil` is the persistent label; Virtual Mac normally boots with the running kernel policy relaxed (0x6f), so `sip` is `disabled` while `csrutil` still says `enabled` |
| `{"op":"nativecc.enable"}` | installs the native ControlCenter brightness hook: copies the `com.apple.controlcenter` LaunchAgent plist with `DYLD_INSERT_LIBRARIES=<nativecc.dylib>` and bootout/bootstraps `gui/<console-uid>`; reply `{"injected":true}` or `{"error":...}` (`sip_enabled`, `not_root`, `nativecc_unavailable`, ...) |
| `{"op":"nativecc.disable"}` | restores the system `com.apple.controlcenter` plist; reply `{"injected":false}` |

Requires the `vmhostcc` helper (installed next to the daemon by the guest payload,
or `$VMHOSTCC_PATH`). `nativecc.enable` needs root unless
`VMHOSTCC_DIR`/`VMHOSTCC_DYLIB` point at writable user-owned paths (test mode).

## Wire protocol (fixed)

```
handshake   host  -> guest : 56 4D 48 42 01 00 00 00   ("VMHB", v1)
            guest -> host  : same 8 bytes echoed back

request     guest -> host  : [0x4A 'J'][big-endian uint32 length][UTF-8 JSON]
                             length 1..8192
response    host  -> guest : [big-endian uint32 length][UTF-8 JSON]
                             length 1..8192
```

The host app connects to the guest, sends the handshake and expects the echo.
After that the guest daemon sends request frames and reads response frames.
The daemon serializes requests (one in flight at a time), validates all frame
lengths and both sides' UTF-8 JSON, drops the vsock connection on any protocol
violation, and keeps listening for the next host connection.

Local socket protocol: one JSON object per line in, one JSON object per line
out. Request JSON is forwarded verbatim (whitespace/key order preserved).
Errors are single JSON lines, for example:

| Situation | Local reply |
| --- | --- |
| No host app connected / connection dropped | `{"error":"host_unavailable"}` |
| Host did not answer within the request timeout (default 10 s) | `{"error":"host_timeout"}` |
| Host sent an invalid frame / invalid JSON | `{"error":"host_protocol_error"}` |
| Client line is not a JSON object | `{"error":"bad_json"}` |
| Request JSON > 8192 bytes | `{"error":"request_too_large"}` |
| Control socket connection limit reached (32) | `{"error":"busy"}` |

Ops (semantics are decided by the host app; the guest daemon only relays):
`{"op":"host.info"}`, `{"op":"brightness.get"}`,
`{"op":"brightness.set","value":0.5}`, `{"op":"volume.get"}`,
`{"op":"volume.set","value":0.5}`, `{"op":"wifi.get"}`,
`{"op":"wifi.set","enabled":true}`, `{"op":"bluetooth.get"}`,
`{"op":"bluetooth.set","enabled":true}`, `{"op":"clipboard.get"}`,
`{"op":"clipboard.set","text":"..."}`, `{"op":"open.url","url":"https://..."}`,
`{"op":"ping"}`.

## Self-test

```sh
./build/vmhostd --self-test
```

Runs entirely on the guest: handshake round-trip and rejection, framing with a
mock host over `socketpair(2)`, unix-socket relay (single/multiple lines,
concurrent clients, disconnect, reconnect, bad responses, request timeout,
8192-byte boundary). It also performs an **AF_VSOCK loopback smoke test** when
the guest supports vsock loopback (bind to `VMADDR_PORT_ANY`, connect to the
local cid, full handshake + `0x4A` frame round-trip); if vsock loopback is not
available the test prints `SKIP` instead of failing. Exit code `0` = all
non-skipped checks passed.

Daemon logging: stderr (launchd `StandardErrorPath`) and `/tmp/vmhostd.log`;
`--verbose` logs op names and byte sizes (never payload contents).

## Security notes (important)

- The unix control socket is **mode 0666**: **any local user/process in the
  guest VM can drive the host bridge** (brightness, clipboard, open URL, …).
  This is an intentional prototype trade-off for ease of integration. For
  production, switch the socket to `0660` with a dedicated group (or use
  `getpeereid(3)`/code-signing checks) before shipping.
- The vsock channel has only the fixed 8-byte handshake — **no authentication
  or encryption**. Anything that can connect to guest vsock port 9960 can act
  as the host app. Acceptable for the jailbroken-VM prototype; not acceptable
  for a multi-tenant or hostile environment.
- The daemon runs as **root** because the payload installer loads it as a root
  LaunchDaemon; the relay itself only opens sockets. Keep the binary and its
  install directory root-owned and non-writable by others.
- Logs include request op names/byte counts only (not clipboard text or URLs)
  unless verbose request logging is enabled.
- `vmhostctl` opens URLs/clipboard only by asking the host app; it does not
  execute local commands.

## Notes / deviations

- `vmhostd` links Foundation (JSON validation, error replies) and libSystem
  only; no AppKit/private frameworks. Minimum macOS is 12.0.
- The socket dir `/var/run` is created if missing; the daemon creates the
  socket with mode 0666 and removes socket/pidfile on clean shutdown.
- `sockaddr_vm` comes from `<sys/vsock.h>` when the SDK provides it (it does
  on macOS 11+). A local 16-byte fallback definition is kept for old SDKs.
- SIGPIPE is ignored process-wide and `SO_NOSIGPIPE` is set on all sockets, so
  a disappearing peer can never kill the daemon.
- The vsock listener is best-effort: if `socket(AF_VSOCK)`/bind/listen fails
  (e.g. running outside a Virtualization.framework VM), the daemon logs a
  clear error and keeps serving the unix control socket so `vmhostctl` shows
  `{"error":"host_unavailable"}` rather than the daemon dying.
