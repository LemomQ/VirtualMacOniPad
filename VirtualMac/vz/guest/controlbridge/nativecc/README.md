# Native Control Center brightness hook (`nativecc` + `vmhostcc`)

Guest-side (macOS VM) half of the iPad brightness sync: makes the **guest's own**
Control Center / Displays UI read and write the **iPad host's** brightness
through the existing control bridge, plus the root helper that installs and
removes the injection.

```
ControlCenter / DisplaysExt / System Settings
   │  nativecc.dylib (arm64e, injected by launchd plist copy)
   │    interpose DisplayServices* + swizzle DisplayServicesClient
   ▼
unix socket  {"op":"brightness.get"} / {"op":"brightness.set","value":…}
   ▼
vmhostd ── vsock :9960 ──▶ iPad host app (BKSDisplayBrightness*)
```

Everything in this directory is guest-side. Nothing here is required for the
CLI/menu-bar host control path (`vmhostctl`, `VMHostControls.app`), which keeps
working regardless of SIP.

> **Volume proxy is opt-in only (v1.3.12).** The guest's sound slider must
> control the guest's own virtual audio device, never the iPad host volume. The
> volume module is therefore compiled only when building with
> `NCC_VOLUME_PROXY=1` (its dedicated tests do that); the shipped payload
> contains the brightness and Wi-Fi/Bluetooth/AirDrop hooks only, and its
> `__interpose` section has just the seven DisplayServices entries. The
> host-side `volume.*` bridge ops remain available to `vmhostctl`.

| File | Purpose |
| --- | --- |
| `nativecc.m` | arm64e dylib: self-gate, 7 `DisplayServices*` interposes, shadow brightness + debounce worker, unix-socket JSON client, `DisplayServicesClient` swizzles, ExtensionKit env propagation |
| `vmhostcc.m` | root helper: `status` / `enable` / `disable` (+ `preview`, `selftest` test helpers); SIP detection, launchd plist copy, console-uid lookup, `launchctl bootout/bootstrap gui/<uid>` |
| `build.sh` | `OUT=<dir> ./build.sh` → `$OUT/nativecc.dylib` (arm64e) + `$OUT/vmhostcc` (arm64), ad-hoc signed |
| `mock-vmhostd.py` | deterministic mock of the control-bridge unix socket (brightness ops only), used by the tests |
| `test-nativecc.c` | arm64e harness that links DisplayServices and exercises the dylib under `DYLD_INSERT_LIBRARIES` |
| `test-nativecc.py` | builds everything and runs the dylib/interpose/clamp/debounce/fallback/ExtensionKit tests against the mock daemon |
| `test-vmhostcc.sh` | root-helper tests (as uid 501): status/SIP detection, refusal path, preview, `selftest` incl. throwaway gui-domain bootout/bootstrap |
| `test-vmhostd-nativecc.sh` | integration test: repo-built `vmhostd` + `vmhostctl` + `vmhostcc` over a `/tmp` socket on a non-conflicting vsock port |

## Build

```sh
./build.sh                    # -> ./build/nativecc.dylib ./build/nativecc.dylib
OUT=/tmp/ncc ./build.sh       # -> /tmp/ncc/nativecc.dylib /tmp/ncc/vmhostcc
```

The dylib **must** be arm64e: the injected processes are arm64e platform
binaries and dyld cannot load an arm64 slice into them. It links the private
`DisplayServices.framework` (the Xcode SDK ships a `.tbd` for it, so no private
headers are needed). `vmhostcc` is a plain arm64 CLI.

The repo-level guest-tools build wires the output in as
`payload/Library/VirtualMac/ControlBridge/nativecc/{nativecc.dylib,vmhostcc,...}`
(see `scripts/build-guest-tools.sh`).

## Installing the injection (payload layout)

| Built file | Guest install path |
| --- | --- |
| `nativecc.dylib` | `/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib` (root:wheel 0644) |
| `vmhostcc` | `/Library/VirtualMac/ControlBridge/vmhostcc` (root:wheel 0755) — `vmhostd` finds it next to itself, via `$VMHOSTCC_PATH`, or at this default path |
| override plist | `/Library/VirtualMac/ControlBridge/nativecc/com.apple.controlcenter.plist` (written by `vmhostcc enable`) |
| marker | `/Library/VirtualMac/ControlBridge/nativecc/.injected` (written on a successful enable) |

`vmhostcc enable` (as root) copies
`/System/Library/LaunchAgents/com.apple.controlcenter.plist` into the directory
above, adds

```
EnvironmentVariables.DYLD_INSERT_LIBRARIES = /Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib
StandardOutPath = StandardErrorPath = /dev/null
```

then `launchctl bootout gui/<uid>/com.apple.controlcenter` +
`launchctl bootstrap gui/<uid> <override plist>` (with a
`launchctl asuser <uid> launchctl bootstrap …` fallback). `<uid>` is the
`/dev/console` owner via `stat -f %u /dev/console` (then `$SUDO_UID`, then
`getuid()`); override it with `--uid`/`$VMHOSTCC_UID`.

`disable` boots the copied job out, bootstraps the system plist again, removes
the override plist and the marker.

**Per-boot note:** launchd loads the *system* path on login, so an enable only
survives until reboot. Re-run `enable` (or have the panel / login item do it)
after each boot; `status` reports `injected:false` after a reboot because it
also checks the running job's environment, not just the files.

## `vmhostcc` contract (JSON on stdout, one line)

```
status  → {"sip":"disabled"|"protected"|"unknown",
           "csrutil":"enabled"|"disabled"|"unknown",
           "injected":bool,
           "dylib":"/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib",
           "hint":"…"}
enable  → {"injected":true}                     (enforcement relaxed)
          {"error":"sip_enabled","hint":"…"}    (enforcement protected)
          {"error":"not_root","hint":"…"}       (privileged path, non-root)
          {"error":"dylib_missing"|"plist_unreadable"|…}
disable → {"injected":false}                    (also as a harmless no-op)
```

Exit codes: `0` success, `1` error reply / selftest failure, `2` usage.

### User-owned (non-root) injection

`enable` does **not** require root when the console uid is the current user and
the working directory / dylib live in a user-owned path. That makes a live
smoke test possible without writing `/Library`:

```sh
DYLIB=/tmp/nativecc-live/nativecc.dylib
D=/tmp/nativecc-inject
VMHOSTCC_DIR=$D VMHOSTCC_DYLIB=$DYLIB NATIVECC_TRACE=/tmp/nativecc-trace.log \
    /tmp/nativecc-live/vmhostcc enable
# ... check Control Center / Displays, then restore:
VMHOSTCC_DIR=$D VMHOSTCC_DYLIB=$DYLIB /tmp/nativecc-live/vmhostcc disable
VMHOSTCC_DIR=$D VMHOSTCC_DYLIB=$DYLIB /tmp/nativecc-live/vmhostcc status
```

`status` and `disable` must see the same `VMHOSTCC_DIR`/`VMHOSTCC_DYLIB` that
`enable` used. `NATIVECC_TRACE` set on the `enable` command is copied into the
job's `EnvironmentVariables`, so the injected ControlCenter (and, through the
ExtensionKit hop, the `.appex`) appends its gate/interpose/worker log to that
file.

Test-only hooks used by `test-vmhostcc.sh` (never needed in production):

* `VMHOSTCC_TEST_LABEL=<label>` — manage a different launchd label;
* `VMHOSTCC_TEST_SAFE_JOB=1` — write a minimal `/bin/sleep 30` LaunchAgent
  instead of copying the ControlCenter plist, so the complete
  enable → status(injected=true) → disable cycle can be proven without touching
  the real ControlCenter.

`preview` (test helper) prints the transformed plist as JSON without writing
it. `selftest` runs the SIP check, the status shape check, the plist transform
check, and a real throwaway `gui/<uid>` `bootstrap`/`print`/`bootout` against a
dummy `LaunchAgent` under `/tmp` — never touching ControlCenter.

### SIP detection: the `csr_check` enforcement value decides, not `csrutil`

The gate is the kernel enforcement ABI that dyld itself consults:

```
relaxed   ⇔ csr_check(CSR_ALLOW_UNRESTRICTED_FS  = 0x2) == 0
         ∧  csr_check(CSR_ALLOW_TASK_FOR_PID     = 0x4) == 0   → sip:"disabled"
otherwise                                                  → sip:"protected"
csr_check unavailable                                        → sip:"unknown"
```

`sip:"disabled"` means `DYLD_INSERT_LIBRARIES` is honoured (injection allowed);
`sip:"protected"` makes `enable` refuse with `{"error":"sip_enabled"}`.

`csrutil status` is deliberately **not** used for the gate. The status JSON
reports it separately as `"csrutil"` for diagnostics only. On Virtual Mac the
host applies a runtime CSR policy to the running guest kernel
(`VZGuestRuntimePolicy` rewrites the kernel `csr_config` to `0x6f`, which sets
the FS/TASK_FOR_PID allowances), while the signed persistent LocalPolicy — and
therefore `csrutil status` — still reports `enabled`. dyld uses the enforcement
value, so on this guest `status` reports `{"sip":"disabled","csrutil":"enabled"}`
and injection is allowed. (Verified on the guest: an arm64e dylib loads into
`/usr/bin/true`.) `VMHOSTCC_FAKE_SIP=enabled|protected|disabled|unknown` is the
documented test hook that overrides the probe for the refusal path.

## `nativecc.dylib` behaviour

### Self-gate

The dylib loads (launchd env) only when **all** of these hold:

* `sysctlbyname("hw.model")` starts with `VirtualMac`;
* `getprogname()` is one of `ControlCenter`, `DisplaysExt`, `System Settings`;
* `NATIVECC_DISABLE` is not set.

`NATIVECC_FORCE=1` bypasses only the program-name check (test harnesses). When
the gate fails the replacements still exist but every one of them calls the
original DisplayServices function and no worker/socket is created.

### The seven interposed symbols (`__DATA,__interpose`)

| symbol | replacement behaviour |
| --- | --- |
| `DisplayServicesCanChangeBrightness` | `1` while active for the main display, else original |
| `DisplayServicesGetBrightness` | shadow value from the host (`0` + main display), else `1000` when the daemon is up but no value is known, else original |
| `DisplayServicesSetBrightness` | clamp to `[0,1]`, drop `< 0.0005` diffs, update `_desired`, `cond_signal` the worker, return `0`; original when not ready/disabled |
| `DisplayServicesSetBrightnessWithType` | same store as `SetBrightness` (type ignored) |
| `DisplayServicesRegisterForNotification` | accepts `DisplayServicesBrightness` registrations (max 32) and returns `0`/`1000`; other keys original |
| `DisplayServicesUnregisterForNotification` | removes registrations, returns `0` |
| `DisplayServicesGetBrightnessIncrement` | `0.0625` (1/16) fixed keyboard step |

The replacement calls the **original** function through the `replacee` slot of
its own interpose tuple. `dlsym(RTLD_NEXT/RTLD_DEFAULT, …)` returns the
interposed replacement again (dyld applies interposition to `dlsym` on this
OS), so the tuple address is the portable way to keep the real entry point.

### Shadow value state machine

```
_desired   last UI value          _applied   last host-reported value
generation bumped on every Set    sent_generation sent/confirmed generation
pthread_mutex + pthread_cond; worker wakes every 300 ms
```

* a `Set` only queues when the daemon has answered at least once
  (`ready`); the worker debounces for 30 ms (coalesces a slider drag), then
  sends `{"op":"brightness.set","value":…}` and updates `_applied` from the
  reply's `value` (read-back);
* when idle the worker polls `{"op":"brightness.get"}` every 2 s so host-side
  changes show up in the guest UI;
* `Get` returns `_desired` while a write is pending, else `_applied`;
* if the daemon/host disappears (`connect` failure or error reply) `ready`
  goes to 0 and every replacement falls back to the original DisplayServices
  function until a poll succeeds again.

The socket is `/var/run/com.mac.virtual.controlbridge.sock` (fixed bridge
contract, one JSON object per line), overridable with `$VMHOSTD_SOCKET`.
Transactions use a fresh connection with a 3 s timeout
(`NATIVECC_TIMEOUT_MS`).

### `DisplayServicesClient` swizzles

macOS 15 Control Center and the Displays pane use `DisplayServicesClient`:

* `-copyPropertyForKey:andDisplay:`
  * `DisplayServicesBrightness` → `NSNumber` (shadow value)
  * `DisplayServicesCanChangeBrightness` → `@YES`
  * `CBDisplayPresetLockBrightnessUpdates` → `@NO`
  * other keys → original
* `-setProperty:withKey:andDisplay:` with key `DisplayServicesBrightness`
  and value `NSDictionary[@"Value"]` → clamped/debounced Set path.

### ExtensionKit second hop (best effort)

The process that actually performs the brightness write is the
`DisplaysExt.appex` ExtensionKit extension, not ControlCenter itself. To get
the dylib into that child process the parent-side classes are swizzled **when
they exist** (they only exist after `ExtensionFoundation`/`ExtensionKit` load;
the dylib `dlopen`s both and also retries from
`_dyld_register_func_for_add_image`):

* `_EXHostConfiguration -additionalEnvironmentVariables`
* `_EXLaunchConfiguration -additionalEnvironmentVariables`
* `_EXLaunchConfiguration -encodeWithCoder:`
* `_EXHostSessionDriver -startSessionWithProcessConfiguration:configuration:`

The merged child environment contains `DYLD_INSERT_LIBRARIES=<dylib>` (existing
values preserved with `:`), `NATIVECC_LIBRARY=<dylib>`, and forwarded
`VMHOSTD_SOCKET` / `NATIVECC_DEBUG` / `NATIVECC_TRACE` / `NATIVECC_FORCE` /
`NATIVECC_TIMEOUT_MS`. Augmentation is limited to the DisplaysExt extension
(identified through `extensionIdentity.executableURL.path`); when the extension
identity is not readable yet the merge is attempted (the child's own self-gate
still rejects it if it is not one of the three target programs). All private
ObjC calls are inside `@try/@catch`; a missing class simply means no second hop.

## Wire contract with `vmhostd`

The existing daemon contract is unchanged (do not edit it):

```
{"op":"brightness.get"}              → {"value":0.5}
{"op":"brightness.set","value":0.5}  → {"value":0.5,"requested":0.5}
```

`vmhostd.m` additionally answers three **local-only** ops (never relayed to the
host; they run `vmhostcc` and forward its JSON reply, with an inline `status`
fallback when the helper is missing):

```
nativecc.status  → {"sip":"disabled"|"protected"|"unknown",
                    "csrutil":"enabled"|"disabled"|"unknown",
                    "injected":bool,
                    "dylib":"/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib",
                    "hint":"…"}
nativecc.enable  → {"injected":true} | {"error":"sip_enabled",…} | {"error":"not_root",…}
nativecc.disable → {"injected":false}
```

The unix control socket is now **0660 `root:staff`** when the daemon runs as
root (production LaunchDaemon) and stays **0666** for the historical
unprivileged `/tmp` development fallback. `vmhostcc` is discovered as
`$VMHOSTCC_PATH`, then `<dir of vmhostd>/vmhostcc`, then
`/Library/VirtualMac/ControlBridge/vmhostcc`.

## Tests (all guest-local; never touch the live iPad / installed ControlCenter)

```sh
cd vz/guest/controlbridge/nativecc
./test-nativecc.py             # dylib: build, load, interpose, clamp, debounce,
                               # read-back, fallback, gate, DisplayServicesClient,
                               # ExtensionKit swizzles — against mock-vmhostd.py
./test-vmhostcc.sh             # helper: status/SIP, sip_enabled refusal, not_root,
                               # disable no-op, preview, selftest (real gui-domain
                               # bootout/bootstrap of a throwaway job)
./test-vmhostd-nativecc.sh     # daemon integration: repo-built vmhostd on a
                               # /tmp socket + non-9960 vsock port, driven by
                               # vmhostctl, helper present/real/fake/missing
```

All three scripts build from source into a temp directory (`OUT=`), use
`DYLD_INSERT_LIBRARIES` only on the test harness binary, start mock daemons on
`/tmp` sockets, and clean up. `vmhostd --self-test` also covers the local ops.

### Verified results on the guest (macOS 15.6.1 / VirtualMac2,1, arm64e)

* `test-nativecc.py`: 36/36 checks pass — `GetBrightness` returns the mock's
  `0.5` (`rc=0`; the real DisplayServices returns `1000` here), a 40-call
  slider burst produces **1** `brightness.set`, clamps `1.7→1.0` and
  `-0.3→0.0`, read-back returns the host value, `SetBrightnessWithType`
  forwards, daemon-absent calls the original function, all four ExtensionKit
  hooks are installed and the merge targets DisplaysExt only.
* `test-vmhostcc.sh`: 34/34 checks pass — including the forced `sip_enabled`
  refusal, a **real** `launchctl bootstrap/print/bootout gui/<uid>` of a
  throwaway LaunchAgent, and a full user-owned non-root
  enable → status(injected=true) → disable cycle against a safe dummy job.
* `test-vmhostd-nativecc.sh`: 37/37 checks pass — `nativecc.status/enable/
  disable` answered locally through the repo-built helper, a user-owned
  enable/status/disable cycle through the daemon, inline fallback when the
  helper is missing, relay ops untouched, socket mode 0666 for a non-root
  daemon, and `vmhostd --self-test` passes.

## Risks / limitations (read before the live SIP-off test)

1. **No live injection was performed.** The dylib/interpose path is proven
   against the mock daemon in an arm64e harness, but it has not been loaded
   into the real `ControlCenter`/`DisplaysExt` processes. Do that only when the
   guest owner accepts the change; keep `vmhostcc disable` handy.
2. **Which process writes brightness?** The fork's evidence says the
   ControlCenter slider is executed inside `DisplaysExt.appex` via
   ExtensionKit, and that `native_brightness` gets into the `.appex` through
   the ExtensionKit env hooks. ControlCenter itself also links
   DisplayServices, so the ControlCenter-injected copy covers any call made in
   that process; the `.appex` hop is what covers the extension path. The
   ExtensionKit swizzles here are faithful to the fork's selector list but are
   only unit-tested (method IMPs installed + env merge), not live-verified;
   if the `.appex` path is the only one that runs, and the env does not arrive,
   the guest slider will behave like stock macOS. Check
   `log stream --predicate 'process == "DisplaysExt"'` / the
   `NATIVECC_TRACE` file written by the child to confirm the dylib loaded
   (`NATIVECC_TRACE` is forwarded to the child).
3. **SIP/AMFI prerequisites.** The injection needs `DYLD_INSERT_LIBRARIES` to
   be honoured for platform binaries, i.e. effective SIP off (on Virtual Mac
   the host's runtime CSR policy sets `CSR_ALLOW_UNRESTRICTED_FS`; otherwise
   `csrutil disable` in recoveryOS / the app's guest-SIP toggle). AMFI must
   stay permissive (`amfi_get_out_of_my_way=0x1`). arm64e dylib, ad-hoc signed.
4. **`injected` only lasts until reboot** (see above); re-enable after login
   or accept the dylib being disabled until then.
5. **Brightness notifications are not synthesised.** The fork posts a private
   notification object to registered clients; its ABI could not be verified
   without a live process, so `DisplayServicesRegister/UnregisterForNotification`
   are accepted/removed safely but no callbacks are delivered. Everything the
   Control Center slider path uses goes through the getter/setter swizzles.
6. **`dlsym` cannot be used for fallback** (it returns the interposed function
   on this OS); the implementation uses the `__interpose` tuple's `replacee`
   slot instead. Do not "simplify" that.
7. **Socket access:** 0660 root:staff lets every staff user in the guest drive
   the bridge. That is intentional for the single-user VM prototype; a
   production build should use `getpeereid`/code-signing checks.

## Debugging

```sh
# dylib gate/interpose/worker events
NATIVECC_DEBUG=1 /path/to/process        # stderr
NATIVECC_TRACE=/tmp/nativecc.log …       # append to file (forwarded to .appex)
NATIVECC_DISABLE=1 …                     # force inactive
VMHOSTD_SOCKET=/tmp/x.sock …             # alternate daemon socket

# what the agentic/bridge side sees
vmhostctl --raw '{"op":"nativecc.status"}'
```

`test-nativecc.c` has modes that are handy on a real SIP-off guest:
`get`, `set <v>`, `settype <v>`, `can`, `inc`, `burst <n>`, `wait-ready <ms>`,
`client`, `ek`.
