/*
 * vmhostcc.m - root helper that enables/disables the native Control Center
 * brightness hook (nativecc.dylib) in the Virtual Mac guest.
 *
 * The hook requires SIP off in the guest (the fork's proven vector): the dylib
 * can only be loaded into the platform binaries ControlCenter / DisplaysExt /
 * System Settings when the kernel's CSR policy allows DYLD_INSERT_LIBRARIES.
 * With SIP on this tool *always* refuses to enable and reports
 * {"error":"sip_enabled"}; it never modifies the system in that state.
 *
 * Injection vector (from .bridge/fork-spec.md section 5.2, the fork's
 * `feature_configure --control-center` recipe)
 * -------------------------------------------------------------------------
 *   read  /System/Library/LaunchAgents/com.apple.controlcenter.plist
 *   copy it to <dir>/com.apple.controlcenter.plist and add
 *      EnvironmentVariables.DYLD_INSERT_LIBRARIES = <dylib>
 *      StandardOutPath / StandardErrorPath = /dev/null
 *   launchctl bootout   gui/<console-uid>/com.apple.controlcenter
 *   launchctl bootstrap gui/<console-uid> <dir>/com.apple.controlcenter.plist
 *   (fallback: launchctl asuser <uid> launchctl bootstrap gui/<uid> ...)
 *
 * Disable boots the copied job out and bootstraps the system plist again.
 * A marker file <dir>/.injected records a successful enable; `status` also
 * asks launchctl whether the running job actually carries the dylib path, so
 * after a reboot (where launchd loads the *system* ControlCenter plist again)
 * status honestly reports injected=false.
 *
 * Usage:
 *   vmhostcc status                 JSON: {"sip","injected","dylib","hint"}
 *   vmhostcc enable                 JSON: {"injected":true}
 *   vmhostcc disable                JSON: {"injected":false}
 *   vmhostcc preview                JSON: transformed plist (test helper)
 *   vmhostcc selftest               PASS/FAIL lines; exit 0 when all pass
 *   options:
 *     --dylib PATH   override the injected dylib path
 *                    (default /Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib)
 *     --dir PATH     override the working dir (default .../nativecc/)
 *     --uid N        override the GUI (console) uid used for launchctl
 *   environment: VMHOSTCC_DYLIB, VMHOSTCC_DIR, VMHOSTCC_UID
 *
 * Exit codes: 0 success, 1 error reply / selftest failure, 2 usage error.
 *
 * Build: see build.sh (arm64, macOS 12.0+, ad-hoc signed).
 */

#import <Foundation/Foundation.h>

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <dlfcn.h>
#include <stdarg.h>

#define VCC_VERSION "1.0.0"

#define VCC_DEFAULT_DIR   "/Library/VirtualMac/ControlBridge/nativecc"
#define VCC_DEFAULT_DYLIB "/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib"
#define VCC_OVERRIDE_NAME "com.apple.controlcenter.plist"
#define VCC_MARKER_NAME   ".injected"
#define VCC_SYSTEM_PLIST  "/System/Library/LaunchAgents/com.apple.controlcenter.plist"
#define VCC_JOB_LABEL     "com.apple.controlcenter"
#define VCC_LAUNCHCTL     "/bin/launchctl"
#define VCC_STAT          "/usr/bin/stat"
#define VCC_CSRUTIL       "/usr/bin/csrutil"

/* csr.h: CSR_ALLOW_UNRESTRICTED_FS.  csr_check() returns 0 when the policy is
 * allowed, non-zero when it is restricted (i.e. SIP enabled). */
#define VCC_CSR_ALLOW_UNRESTRICTED_FS 0x2u
#define VCC_CSR_ALLOW_TASK_FOR_PID    0x4u

#define VCC_NS(literal) ((__bridge NSString *)CFSTR(literal))

#define VCC_RUN_DEFAULT_TIMEOUT_MS 20000
#define VCC_RUN_MAX_OUTPUT         (256 * 1024)

static NSString *g_dir = VCC_NS(VCC_DEFAULT_DIR);
static NSString *g_dylib = VCC_NS(VCC_DEFAULT_DYLIB);
static int g_uid_opt = -1;

/* ------------------------------------------------------------------ */
/* JSON / reply helpers                                                */
/* ------------------------------------------------------------------ */

static int vcc_print_json(NSDictionary *object)
{
    if (!object)
        return 1;
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object
                                                   options:0
                                                     error:&error];
    if (!data) {
        fprintf(stderr, "vmhostcc: cannot serialise JSON reply: %s\n",
                error.localizedDescription.UTF8String ?: "?");
        return 1;
    }
    fwrite(data.bytes, 1, data.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
    return 0;
}

static int vcc_reply_error(const char *code, NSString *hint, NSString *detail)
{
    NSMutableDictionary *reply = [NSMutableDictionary dictionary];
    reply[@"error"] = [NSString stringWithUTF8String:code ? code : "internal_error"];
    if (hint.length > 0)
        reply[@"hint"] = hint;
    if (detail.length > 0)
        reply[@"detail"] = detail;
    (void)vcc_print_json(reply);
    return 1;
}

static NSString *vcc_str(const char *value)
{
    return value ? [NSString stringWithUTF8String:value] : nil;
}

static NSString *vcc_run_string(const char *const argv[], int *exit_code,
                                int timeout_ms);

/* ------------------------------------------------------------------ */
/* SIP detection (csr_check dlsym'ed from libSystem, per the task)     */
/* ------------------------------------------------------------------ */

/* Enforcement gate used by `enable` (and reported as `sip`):
 *   0 = "disabled"  -> DYLD_INSERT_LIBRARIES is honoured (both bits allowed)
 *   1 = "protected" -> the kernel CSR policy restricts at least one bit
 *  -1 = "unknown"   -> csr_check could not be queried
 *
 * `csrutil status` is deliberately NOT used for the gate: Virtual Mac's host
 * rewrites the running kernel csr_config (VZGuestRuntimePolicy, 0x6f) while the
 * signed persistent LocalPolicy keeps csrutil reporting "enabled".  dyld uses
 * the enforcement value queried here.  The csrutil text is reported separately
 * in the status JSON for diagnostics.
 *
 * Test hook: VMHOSTCC_FAKE_SIP=enabled|protected|disabled|relaxed|unknown
 * overrides the probe so the refusal path can be exercised deterministically. */
static int vcc_sip_enabled(void)
{
    const char *fake = getenv("VMHOSTCC_FAKE_SIP");
    if (fake && fake[0]) {
        if (strcmp(fake, "enabled") == 0 || strcmp(fake, "protected") == 0)
            return 1;
        if (strcmp(fake, "disabled") == 0 || strcmp(fake, "relaxed") == 0)
            return 0;
        if (strcmp(fake, "unknown") == 0)
            return -1;
    }

    void *handle = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY);
    if (!handle)
        return -1;
    union {
        void *ptr;
        int (*fn)(uint32_t);
    } cast;
    cast.ptr = dlsym(handle, "csr_check");
    if (!cast.fn) {
        dlclose(handle);
        return -1;
    }
    int filesystem_allowed =
        cast.fn(VCC_CSR_ALLOW_UNRESTRICTED_FS) == 0;
    int task_for_pid_allowed =
        cast.fn(VCC_CSR_ALLOW_TASK_FOR_PID) == 0;
    dlclose(handle);
    return (filesystem_allowed && task_for_pid_allowed) ? 0 : 1;
}

/* `csrutil status` text, reported as a separate diagnostic field. */
static NSString *vcc_csrutil_string(void)
{
    const char *argv[] = { VCC_CSRUTIL, "status", NULL };
    int code = -1;
    NSString *text = vcc_run_string(argv, &code, 10000);
    if (code != 0 || text.length == 0)
        return @"unknown";
    if ([text rangeOfString:@"status: enabled"].location != NSNotFound)
        return @"enabled";
    if ([text rangeOfString:@"status: disabled"].location != NSNotFound)
        return @"disabled";
    return @"unknown";
}

static NSString *vcc_sip_string(int sip)
{
    if (sip > 0)
        return @"protected";
    if (sip == 0)
        return @"disabled";
    return @"unknown";
}

/* ------------------------------------------------------------------ */
/* Process runner (captures stdout+stderr, with timeout)               */
/* ------------------------------------------------------------------ */

static int vcc_run(const char *const argv[], char *out, size_t out_cap,
                   int timeout_ms)
{
    if (out && out_cap > 0)
        out[0] = '\0';
    if (!argv || !argv[0])
        return -1;

    int fds[2];
    if (pipe(fds) != 0)
        return -1;

    pid_t pid = fork();
    if (pid < 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    if (pid == 0) {
        close(fds[0]);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            close(devnull);
        }
        dup2(fds[1], STDOUT_FILENO);
        dup2(fds[1], STDERR_FILENO);
        if (fds[1] > STDERR_FILENO)
            close(fds[1]);
        execv(argv[0], (char *const *)argv);
        _exit(127);
    }

    close(fds[1]);
    size_t used = 0;
    int timed_out = 0;
    int64_t deadline = 0;
    if (timeout_ms > 0) {
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        deadline = (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000 + timeout_ms;
    }

    for (;;) {
        if (timeout_ms > 0) {
            struct timespec ts;
            clock_gettime(CLOCK_MONOTONIC, &ts);
            int64_t now = (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
            if (now >= deadline) {
                timed_out = 1;
                break;
            }
        }
        fd_set readfds;
        FD_ZERO(&readfds);
        FD_SET(fds[0], &readfds);
        struct timeval tv;
        tv.tv_sec = 0;
        tv.tv_usec = 100 * 1000;
        int ready = select(fds[0] + 1, &readfds, NULL, NULL, &tv);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (ready == 0)
            continue;
        char buffer[4096];
        ssize_t n = read(fds[0], buffer, sizeof buffer);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (n == 0)
            break;
        if (out && used + 1 < out_cap) {
            size_t take = (size_t)n;
            if (take > out_cap - 1 - used)
                take = out_cap - 1 - used;
            memcpy(out + used, buffer, take);
            used += take;
            out[used] = '\0';
        }
    }
    close(fds[0]);

    int status = 0;
    int64_t wait_deadline = 0;
    {
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        wait_deadline = (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000 +
                        (timed_out ? 0 : 1000);
    }
    for (;;) {
        pid_t waited = waitpid(pid, &status, WNOHANG);
        if (waited == pid)
            break;
        if (waited < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        int64_t now = (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
        if (timed_out || now >= wait_deadline) {
            kill(pid, SIGKILL);
            (void)waitpid(pid, &status, 0);
            timed_out = 1;
            break;
        }
        usleep(10 * 1000);
    }
    if (timed_out)
        return -2;
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    if (WIFSIGNALED(status))
        return 128 + WTERMSIG(status);
    return -1;
}

static NSString *vcc_run_string(const char *const argv[], int *exit_code,
                                int timeout_ms)
{
    char *buffer = malloc(VCC_RUN_MAX_OUTPUT);
    if (!buffer)
        return nil;
    int rc = vcc_run(argv, buffer, VCC_RUN_MAX_OUTPUT, timeout_ms);
    NSString *text = [NSString stringWithUTF8String:buffer];
    if (!text && strlen(buffer) > 0)
        text = [[NSString alloc] initWithBytes:buffer
                                        length:strlen(buffer)
                                      encoding:NSISOLatin1StringEncoding];
    free(buffer);
    if (exit_code)
        *exit_code = rc;
    return text ? text : @"";
}

static NSString *vcc_trim(NSString *text)
{
    return [text stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/* ------------------------------------------------------------------ */
/* Paths, uid, files                                                    */
/* ------------------------------------------------------------------ */

/* The launchd label that enable/disable manage.  Production is always
 * com.apple.controlcenter; the two test hooks below let the full enable ->
 * status(injected=true) -> disable cycle run against a throwaway job without
 * touching the real ControlCenter:
 *   VMHOSTCC_TEST_LABEL=<label>   override the job label
 *   VMHOSTCC_TEST_SAFE_JOB=1      build a minimal /bin/sleep job instead of
 *                                 copying the system ControlCenter plist
 */
static NSString *vcc_job_label(void)
{
    const char *env = getenv("VMHOSTCC_TEST_LABEL");
    if (env && env[0])
        return vcc_str(env);
    return VCC_NS(VCC_JOB_LABEL);
}

static BOOL vcc_test_label_overridden(void)
{
    const char *env = getenv("VMHOSTCC_TEST_LABEL");
    return env && env[0];
}

static BOOL vcc_safe_job_mode(void)
{
    const char *env = getenv("VMHOSTCC_TEST_SAFE_JOB");
    return env != NULL && env[0] == '1';
}

static NSString *vcc_override_plist_path(void)
{
    return [g_dir stringByAppendingPathComponent:VCC_NS(VCC_OVERRIDE_NAME)];
}

static NSString *vcc_marker_path(void)
{
    return [g_dir stringByAppendingPathComponent:VCC_NS(VCC_MARKER_NAME)];
}

static BOOL vcc_file_exists(NSString *path)
{
    return path != nil && access(path.fileSystemRepresentation, F_OK) == 0;
}

static int vcc_console_uid(void)
{
    const char *stat_argv[] = { VCC_STAT, "-f", "%u", "/dev/console", NULL };
    int code = -1;
    NSString *text = vcc_run_string(stat_argv, &code, 5000);
    if (code == 0 && text.length > 0) {
        long uid = strtol(vcc_trim(text).UTF8String, NULL, 10);
        if (uid > 0 && uid <= 0xFFFFFFFFL)
            return (int)uid;
    }
    const char *sudo_uid = getenv("SUDO_UID");
    if (sudo_uid && sudo_uid[0]) {
        long uid = strtol(sudo_uid, NULL, 10);
        if (uid > 0 && uid <= 0xFFFFFFFFL)
            return (int)uid;
    }
    return (int)getuid();
}

static int vcc_resolve_uid(void)
{
    if (g_uid_opt >= 0)
        return g_uid_opt;
    const char *env_uid = getenv("VMHOSTCC_UID");
    if (env_uid && env_uid[0]) {
        long uid = strtol(env_uid, NULL, 10);
        if (uid > 0 && uid <= 0xFFFFFFFFL)
            return (int)uid;
    }
    return vcc_console_uid();
}

static NSDictionary *vcc_load_plist(NSString *path, NSError **error)
{
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:error];
    if (!data)
        return nil;
    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                         options:NSPropertyListMutableContainersAndLeaves
                                                          format:NULL
                                                           error:error];
    if (![plist isKindOfClass:[NSDictionary class]]) {
        if (error) {
            *error = [NSError errorWithDomain:@"vmhostcc"
                                         code:1
                                     userInfo:@{
                NSLocalizedDescriptionKey : @"plist root is not a dictionary"
            }];
        }
        return nil;
    }
    return (NSDictionary *)plist;
}

/* ------------------------------------------------------------------ */
/* ControlCenter plist transformation                                  */
/* ------------------------------------------------------------------ */

/* Test hook: a minimal dummy LaunchAgent instead of the ControlCenter plist,
 * so enable/disable can be exercised end-to-end without touching ControlCenter.
 */
static NSDictionary *vcc_build_safe_job_plist(NSError **error)
{
    (void)error;
    NSMutableDictionary *environment = [NSMutableDictionary dictionary];
    environment[@"DYLD_INSERT_LIBRARIES"] = g_dylib;
    const char *debug = getenv("NATIVECC_DEBUG");
    if (debug && debug[0])
        environment[@"NATIVECC_DEBUG"] = vcc_str(debug);
    const char *trace = getenv("NATIVECC_TRACE");
    if (trace && trace[0])
        environment[@"NATIVECC_TRACE"] = vcc_str(trace);
    return @{
        @"Label" : vcc_job_label(),
        @"ProgramArguments" : @[ @"/bin/sleep", @"30" ],
        @"RunAtLoad" : @YES,
        @"KeepAlive" : @NO,
        @"StandardOutPath" : @"/dev/null",
        @"StandardErrorPath" : @"/dev/null",
        @"EnvironmentVariables" : environment
    };
}

static NSDictionary *vcc_build_override_plist(NSDictionary *source,
                                              NSString *dylib,
                                              NSError **error)
{
    if (![source isKindOfClass:[NSDictionary class]]) {
        if (error) {
            *error = [NSError errorWithDomain:@"vmhostcc"
                                         code:2
                                     userInfo:@{
                NSLocalizedDescriptionKey : @"source plist is not a dictionary"
            }];
        }
        return nil;
    }

    NSMutableDictionary *plist = [source mutableCopy];
    NSMutableDictionary *environment = nil;
    id existing_environment = plist[@"EnvironmentVariables"];
    if ([existing_environment isKindOfClass:[NSDictionary class]])
        environment = [existing_environment mutableCopy];
    else
        environment = [NSMutableDictionary dictionary];

    NSString *existing = environment[@"DYLD_INSERT_LIBRARIES"];
    NSString *merged = nil;
    if (![existing isKindOfClass:[NSString class]] || existing.length == 0) {
        merged = dylib;
    } else if ([existing rangeOfString:dylib].location != NSNotFound) {
        merged = existing;
    } else {
        merged = [NSString stringWithFormat:@"%@:%@", existing, dylib];
    }
    environment[@"DYLD_INSERT_LIBRARIES"] = merged;
    const char *debug = getenv("NATIVECC_DEBUG");
    if (debug && debug[0])
        environment[@"NATIVECC_DEBUG"] = vcc_str(debug);
    const char *trace = getenv("NATIVECC_TRACE");
    if (trace && trace[0])
        environment[@"NATIVECC_TRACE"] = vcc_str(trace);
    plist[@"EnvironmentVariables"] = environment;
    plist[@"StandardOutPath"] = @"/dev/null";
    plist[@"StandardErrorPath"] = @"/dev/null";
    return plist;
}

static BOOL vcc_write_plist(NSDictionary *plist, NSString *path,
                            NSError **error)
{
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:error];
    if (!data)
        return NO;
    if (![data writeToFile:path options:NSDataWritingAtomic error:error])
        return NO;
    (void)chmod(path.fileSystemRepresentation, 0644);
    if (geteuid() == 0)
        (void)chown(path.fileSystemRepresentation, 0, 0);   /* root:wheel */
    return YES;
}

/* ------------------------------------------------------------------ */
/* launchctl helpers                                                    */
/* ------------------------------------------------------------------ */

static int vcc_launchctl_print(int uid, NSString **output)
{
    char domain[256];
    snprintf(domain, sizeof domain, "gui/%d/%s", uid,
             vcc_job_label().UTF8String);
    const char *argv[] = { VCC_LAUNCHCTL, "print", domain, NULL };
    int code = -1;
    NSString *text = vcc_run_string(argv, &code, VCC_RUN_DEFAULT_TIMEOUT_MS);
    if (output)
        *output = text;
    return code;
}

static int vcc_launchctl_bootout(int uid, NSString **output)
{
    char domain[256];
    snprintf(domain, sizeof domain, "gui/%d/%s", uid,
             vcc_job_label().UTF8String);
    const char *argv[] = { VCC_LAUNCHCTL, "bootout", domain, NULL };
    int code = -1;
    NSString *text = vcc_run_string(argv, &code, VCC_RUN_DEFAULT_TIMEOUT_MS);
    if (output)
        *output = text;
    return code;
}

/* bootstraps gui/<uid> from `plist`; root calls launchctl directly and falls
 * back to `launchctl asuser <uid> launchctl bootstrap ...` (the fork-compatible
 * form useful when the caller's session is not the GUI session). */
static int vcc_launchctl_bootstrap(int uid, NSString *plist, NSString **output)
{
    char domain[64];
    snprintf(domain, sizeof domain, "gui/%d", uid);
    const char *argv[] = { VCC_LAUNCHCTL, "bootstrap", domain,
                           plist.fileSystemRepresentation, NULL };
    int code = -1;
    NSString *text = vcc_run_string(argv, &code, VCC_RUN_DEFAULT_TIMEOUT_MS);
    if (code == 0) {
        if (output)
            *output = text;
        return 0;
    }

    char uid_text[16];
    snprintf(uid_text, sizeof uid_text, "%d", uid);
    const char *asuser_argv[] = {
        VCC_LAUNCHCTL, "asuser", uid_text, VCC_LAUNCHCTL,
        "bootstrap", domain, plist.fileSystemRepresentation, NULL
    };
    int asuser_code = -1;
    NSString *asuser_text =
        vcc_run_string(asuser_argv, &asuser_code, VCC_RUN_DEFAULT_TIMEOUT_MS);
    if (output) {
        *output = [NSString stringWithFormat:@"direct(%d): %@ | asuser(%d): %@",
                                             code, vcc_trim(text ?: @""),
                                             asuser_code,
                                             vcc_trim(asuser_text ?: @"")];
    }
    return asuser_code;
}

/* ------------------------------------------------------------------ */
/* GUI-domain environment (app XPC services: ControlCenterHelper)       */
/* ------------------------------------------------------------------ */

// The Wi-Fi and Bluetooth tiles are implemented in the app-embedded XPC
// service ControlCenter.app/Contents/XPCServices/ControlCenterHelper.xpc,
// which launchd spawns as a separate process. It does not inherit the
// ControlCenter job environment and it is not an ExtensionKit extension, so
// the only injection point is the GUI domain environment. Merge
// nativecc.dylib into DYLD_INSERT_LIBRARIES (keeping the guest-tools OpenGL
// dylib that is already there) and restore the previous value on disable.

static NSString *vcc_domain_env_state_path(void)
{
    return [g_dir stringByAppendingPathComponent:@"domain-dyld-insert.state"];
}

static int vcc_domain_launchctl(int uid, NSArray<NSString *> *arguments,
                                NSString **output)
{
    NSMutableArray<NSString *> *all = [NSMutableArray array];
    if (geteuid() == 0) {
        [all addObjectsFromArray:@[
            VCC_NS(VCC_LAUNCHCTL), @"asuser",
            [NSString stringWithFormat:@"%d", uid], VCC_NS(VCC_LAUNCHCTL)
        ]];
    } else {
        [all addObject:VCC_NS(VCC_LAUNCHCTL)];
    }
    [all addObjectsFromArray:arguments];
    const char *argv[all.count + 1];
    for (NSUInteger index = 0; index < all.count; index++)
        argv[index] = all[index].UTF8String;
    argv[all.count] = NULL;
    int code = -1;
    NSString *text = vcc_run_string(argv, &code, VCC_RUN_DEFAULT_TIMEOUT_MS);
    if (output) *output = vcc_trim(text ?: @"");
    return code;
}

static NSString *vcc_domain_env_value(int uid, BOOL *exists)
{
    NSString *output = nil;
    int code = vcc_domain_launchctl(
        uid, @[ @"getenv", @"DYLD_INSERT_LIBRARIES" ], &output);
    if (exists) *exists = (code == 0 && output.length > 0);
    return code == 0 ? output : nil;
}

static BOOL vcc_domain_env_enable(int uid, NSString **detail)
{
    BOOL existed = NO;
    NSString *current = vcc_domain_env_value(uid, &existed);
    if ([current rangeOfString:g_dylib].location != NSNotFound) {
        if (detail) *detail = @"already merged";
        return YES;
    }
    NSString *state = vcc_domain_env_state_path();
    if (!vcc_file_exists(state)) {
        NSDictionary *previous = @{
            @"existed" : @(existed), @"value" : (current ?: @"")
        };
        (void)[previous writeToFile:state atomically:YES];
        (void)chmod(state.fileSystemRepresentation, 0600);
    }
    NSString *merged = current.length > 0
        ? [NSString stringWithFormat:@"%@:%@", current, g_dylib] : g_dylib;
    NSString *output = nil;
    int code = vcc_domain_launchctl(
        uid, @[ @"setenv", @"DYLD_INSERT_LIBRARIES", merged ], &output);
    if (code != 0) {
        if (detail) *detail = output ?: @"launchctl setenv failed";
        return NO;
    }
    return YES;
}

static BOOL vcc_domain_env_restore(int uid, NSString **detail)
{
    NSString *state = vcc_domain_env_state_path();
    NSDictionary *previous = [NSDictionary dictionaryWithContentsOfFile:state];
    NSString *output = nil;
    BOOL restored = NO;
    if (previous) {
        BOOL existed = [previous[@"existed"] boolValue];
        NSString *value = previous[@"value"];
        if (existed && [value isKindOfClass:[NSString class]] && value.length > 0) {
            restored = vcc_domain_launchctl(
                uid, @[ @"setenv", @"DYLD_INSERT_LIBRARIES", value ],
                &output) == 0;
        } else {
            restored = vcc_domain_launchctl(
                uid, @[ @"unsetenv", @"DYLD_INSERT_LIBRARIES" ], &output) == 0;
        }
    } else {
        BOOL existed = NO;
        NSString *current = vcc_domain_env_value(uid, &existed);
        if (current.length == 0) return YES;
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSString *part in [current componentsSeparatedByString:@":"])
            if (part.length > 0 && ![part isEqualToString:g_dylib])
                [parts addObject:part];
        if (parts.count > 0) {
            restored = vcc_domain_launchctl(
                uid, @[ @"setenv", @"DYLD_INSERT_LIBRARIES",
                        [parts componentsJoinedByString:@":"] ], &output) == 0;
        } else {
            restored = vcc_domain_launchctl(
                uid, @[ @"unsetenv", @"DYLD_INSERT_LIBRARIES" ], &output) == 0;
        }
    }
    (void)unlink(state.fileSystemRepresentation);
    if (!restored && detail) *detail = output ?: @"launchctl restore failed";
    return restored;
}

/* ------------------------------------------------------------------ */
/* Injection state                                                      */
/* ------------------------------------------------------------------ */

static BOOL vcc_override_plist_contains_dylib(void)
{
    NSError *error = nil;
    NSDictionary *plist = vcc_load_plist(vcc_override_plist_path(), &error);
    if (!plist)
        return NO;
    id environment = plist[@"EnvironmentVariables"];
    if (![environment isKindOfClass:[NSDictionary class]])
        return NO;
    id insert = environment[@"DYLD_INSERT_LIBRARIES"];
    if (![insert isKindOfClass:[NSString class]])
        return NO;
    return [(NSString *)insert rangeOfString:g_dylib].location != NSNotFound;
}

/* Returns YES when the hook is believed to be live.  File state alone is not
 * enough (launchd loads the *system* ControlCenter plist after a reboot), so
 * when `launchctl print` works we require the running job's environment to
 * mention the dylib path. */
static BOOL vcc_detect_injected(NSString **reason)
{
    if (!vcc_file_exists(vcc_marker_path())) {
        if (reason)
            *reason = @"marker missing";
        return NO;
    }
    if (!vcc_file_exists(vcc_override_plist_path())) {
        if (reason)
            *reason = @"override plist missing";
        return NO;
    }
    if (!vcc_override_plist_contains_dylib()) {
        if (reason)
            *reason = @"override plist does not carry the dylib";
        return NO;
    }

    int uid = vcc_resolve_uid();
    NSString *output = nil;
    int code = vcc_launchctl_print(uid, &output);
    if (code == 0) {
        BOOL live = output && [output rangeOfString:g_dylib].location != NSNotFound;
        if (reason)
            *reason = live ? @"launchd job carries the dylib"
                           : @"launchd job does not carry the dylib";
        return live;
    }
    /* No GUI session / launchctl unavailable: fall back to the file state. */
    if (reason)
        *reason = @"launchctl print unavailable; file state only";
    return YES;
}

static BOOL vcc_write_marker(int uid, NSError **error)
{
    NSMutableDictionary *marker = [NSMutableDictionary dictionary];
    marker[@"dylib"] = g_dylib;
    marker[@"uid"] = @(uid);
    marker[@"enabledAt"] = @([[NSDate date] timeIntervalSince1970]);
    marker[@"version"] = VCC_NS(VCC_VERSION);
    NSError *local_error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:marker
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&local_error];
    if (!data) {
        if (error)
            *error = local_error;
        return NO;
    }
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager createDirectoryAtPath:g_dir
            withIntermediateDirectories:YES
                             attributes:@{ NSFilePosixPermissions : @0755 }
                                  error:&local_error]) {
        if (error)
            *error = local_error;
        return NO;
    }
    BOOL ok = [data writeToFile:vcc_marker_path() options:NSDataWritingAtomic
                          error:&local_error];
    if (ok)
        (void)chmod(vcc_marker_path().fileSystemRepresentation, 0644);
    if (!ok && error)
        *error = local_error;
    return ok;
}

/* ------------------------------------------------------------------ */
/* status                                                               */
/* ------------------------------------------------------------------ */

static NSString *vcc_hint_for(int sip, BOOL injected)
{
    if (sip > 0) {
        return @"guest SIP enforcement blocks DYLD_INSERT_LIBRARIES "
               "(csr_check(CSR_ALLOW_UNRESTRICTED_FS)!=0 or "
               "csr_check(CSR_ALLOW_TASK_FOR_PID)!=0): enable \"temporarily "
               "disable guest SIP\" in the Virtual Mac app, fully shut down and "
               "boot the VM again, then enable the injection again";
    }
    if (sip < 0) {
        return @"cannot determine the guest SIP enforcement value "
               "(csr_check unavailable)";
    }
    if (!injected) {
        return @"guest SIP is disabled; run `vmhostcc enable` as root (or use "
               "the panel's nativecc.enable) to inject the brightness hook";
    }
    return @"injection is active: ControlCenter was restarted with "
           "DYLD_INSERT_LIBRARIES=<dylib>; open Control Center / Displays to "
           "control the iPad brightness from the guest";
}

static int vcc_cmd_status(void)
{
    int sip = vcc_sip_enabled();
    NSString *reason = nil;
    BOOL injected = vcc_detect_injected(&reason);
    if (reason.length > 0)
        fprintf(stderr, "vmhostcc: injected detection: %s\n",
                reason.UTF8String);
    BOOL helperEnv = NO;
    NSString *domainValue = vcc_domain_env_value(vcc_resolve_uid(), NULL);
    if ([domainValue rangeOfString:g_dylib].location != NSNotFound)
        helperEnv = YES;
    NSDictionary *reply = @{
        @"sip" : vcc_sip_string(sip),
        @"csrutil" : vcc_csrutil_string(),
        @"injected" : @(injected),
        @"helperEnv" : @(helperEnv),
        @"dylib" : g_dylib,
        @"hint" : vcc_hint_for(sip, injected)
    };
    return vcc_print_json(reply);
}

/* ------------------------------------------------------------------ */
/* enable / disable                                                     */
/* ------------------------------------------------------------------ */

static int vcc_restore_system_plist(int uid, NSString **detail)
{
    NSString *output = nil;
    (void)vcc_launchctl_bootout(uid, &output);
    usleep(300 * 1000);
    NSString *bootstrap_output = nil;
    int code = vcc_launchctl_bootstrap(uid, VCC_NS(VCC_SYSTEM_PLIST),
                                       &bootstrap_output);
    if (detail)
        *detail = bootstrap_output;
    return code;
}

static int vcc_cmd_enable(void)
{
    int sip = vcc_sip_enabled();
    if (sip != 0) {
        if (sip > 0) {
            return vcc_reply_error(
                "sip_enabled",
                @"guest SIP enforcement blocks DYLD_INSERT_LIBRARIES "
                "(csr_check(CSR_ALLOW_UNRESTRICTED_FS)!=0 or "
                "csr_check(CSR_ALLOW_TASK_FOR_PID)!=0). Enable \"temporarily "
                "disable guest SIP\" in the Virtual Mac app, fully shut down and "
                "boot the VM again, then run `vmhostcc enable` (or "
                "nativecc.enable) again.",
                nil);
        }
        return vcc_reply_error(
            "sip_unknown",
            @"cannot determine the guest SIP enforcement value (csr_check "
            "unavailable); refusing to modify the ControlCenter job",
            nil);
    }

    if (!vcc_file_exists(g_dylib) ||
        access(g_dylib.fileSystemRepresentation, R_OK) != 0) {
        return vcc_reply_error(
            "dylib_missing",
            @"the nativecc.dylib is not readable at the configured path; "
            "reinstall the guest tools payload, or pass --dylib / "
            "VMHOSTCC_DYLIB=<absolute path>",
            g_dylib);
    }

    int uid = vcc_resolve_uid();
    BOOL is_root = geteuid() == 0;
    BOOL same_user = (uid == (int)geteuid());
    if (!is_root && !same_user) {
        return vcc_reply_error(
            "not_root",
            @"enabling this GUI job needs root when the console uid differs from "
            "the current uid; run as root (sudo vmhostcc enable)",
            nil);
    }

    NSError *error = nil;
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager createDirectoryAtPath:g_dir
            withIntermediateDirectories:YES
                             attributes:@{ NSFilePosixPermissions : @0755 }
                                  error:&error]) {
        if (!is_root) {
            return vcc_reply_error(
                "not_root",
                @"the working directory is not writable by this user; use "
                "VMHOSTCC_DIR=/tmp/... --dylib <absolute path> for a "
                "user-owned injection, or run as root for the default "
                "/Library path",
                error.localizedDescription);
        }
        return vcc_reply_error("dir_create_failed",
                               @"cannot create the nativecc working directory",
                               error.localizedDescription);
    }
    if (is_root) {
        (void)chown(g_dir.fileSystemRepresentation, 0, 0);
    } else if (access(g_dir.fileSystemRepresentation, W_OK) != 0) {
        // createDirectory returns success for an existing directory even when
        // it is not writable (the normal /Library install). Report the real
        // reason instead of failing later at the plist write.
        return vcc_reply_error(
            "not_root",
            @"the working directory is not writable by this user; use "
            "VMHOSTCC_DIR=/tmp/... --dylib <absolute path> for a "
            "user-owned injection, or run as root for the default "
            "/Library path",
            nil);
    }

    NSDictionary *override = nil;
    if (vcc_safe_job_mode()) {
        override = vcc_build_safe_job_plist(&error);
    } else {
        NSDictionary *source = vcc_load_plist(VCC_NS(VCC_SYSTEM_PLIST), &error);
        if (!source) {
            return vcc_reply_error("plist_unreadable",
                                   @"cannot read the system ControlCenter plist",
                                   error.localizedDescription);
        }
        override = vcc_build_override_plist(source, g_dylib, &error);
    }
    if (!override) {
        return vcc_reply_error("plist_transform_failed",
                               @"cannot build the override ControlCenter plist",
                               error.localizedDescription);
    }

    NSString *override_path = vcc_override_plist_path();
    if (!vcc_write_plist(override, override_path, &error)) {
        return vcc_reply_error("plist_write_failed",
                               @"cannot write the override ControlCenter plist",
                               error.localizedDescription);
    }

    NSString *bootout_output = nil;
    int bootout_code = vcc_launchctl_bootout(uid, &bootout_output);
    (void)bootout_code;
    usleep(300 * 1000);
    NSString *bootstrap_output = nil;
    int bootstrap_code =
        vcc_launchctl_bootstrap(uid, override_path, &bootstrap_output);
    if (bootstrap_code != 0) {
        if (!vcc_safe_job_mode()) {
            NSString *restore_detail = nil;
            (void)vcc_restore_system_plist(uid, &restore_detail);
        }
        return vcc_reply_error(
            "bootstrap_failed",
            @"launchctl could not load the override job; the system job was "
            "restored where possible",
            ([NSString stringWithFormat:@"bootout=%d bootstrap=%d %@",
                                       bootout_code, bootstrap_code,
                                       vcc_trim(bootstrap_output ?: @"")]));
    }

    /* Verify the running job actually carries the dylib.  launchd needs a
     * moment to register the job, so retry briefly. */
    BOOL live = NO;
    NSString *detail = nil;
    for (int attempt = 0; attempt < 20; attempt++) {
        NSString *print_output = nil;
        int print_code = vcc_launchctl_print(uid, &print_output);
        if (print_code == 0 && print_output &&
            [print_output rangeOfString:g_dylib].location != NSNotFound) {
            live = YES;
            break;
        }
        detail = print_output;
        usleep(100 * 1000);
    }
    if (!live) {
        if (!vcc_safe_job_mode()) {
            NSString *restore_detail = nil;
            (void)vcc_restore_system_plist(uid, &restore_detail);
        }
        (void)unlink(override_path.fileSystemRepresentation);
        return vcc_reply_error(
            "verify_failed",
            @"the override job started but does not report the dylib in its "
            "environment; the system job was restored where possible",
            (detail.length > 800 ? [detail substringToIndex:800] : detail));
    }

    /* App XPC services (ControlCenterHelper) inherit the GUI-domain
     * environment, not this job's environment. Best-effort: the brightness
     * hook works without it; the Wi-Fi/Bluetooth tiles need it. */
    NSString *helperDetail = nil;
    BOOL helperEnv = vcc_domain_env_enable(uid, &helperDetail);
    if (!helperEnv)
        fprintf(stderr, "vmhostcc: helper env merge failed: %s\n",
                helperDetail.length ? helperDetail.UTF8String : "unknown");

    /* Post-enable health check: a defective hook must never leave the user
     * without ControlCenter.  Wait for the job to come up, then verify it is
     * still running; if not, restore the system job and environment. */
    if (!vcc_safe_job_mode() && !vcc_test_label_overridden()) {
        BOOL running = NO;
        NSString *last_print = nil;
        for (int attempt = 0; attempt < 10 && !running; attempt++) {
            usleep(300 * 1000);
            NSString *print_output = nil;
            int print_code = vcc_launchctl_print(uid, &print_output);
            last_print = print_output;
            if (print_code == 0 && print_output &&
                [print_output rangeOfString:@"state = running"].location !=
                    NSNotFound)
                running = YES;
        }
        if (!running) {
            NSString *restore_detail = nil;
            (void)vcc_restore_system_plist(uid, &restore_detail);
            (void)vcc_domain_env_restore(uid, NULL);
            (void)unlink(vcc_override_plist_path().fileSystemRepresentation);
            return vcc_reply_error(
                "injection_crashed_rolled_back",
                @"ControlCenter did not stay running after the injection; the "
                @"system job and the GUI environment were restored automatically",
                (last_print.length > 600 ? [last_print substringToIndex:600]
                                         : last_print));
        }
    }

    if (!vcc_write_marker(uid, &error)) {
        return vcc_reply_error("marker_write_failed",
                               @"the injection is live but the marker file could "
                               "not be written; status may report injected=false",
                               error.localizedDescription);
    }
    fprintf(stderr, "vmhostcc: injected %s into gui/%d/%s (helperEnv=%d)\n",
            g_dylib.UTF8String, uid, vcc_job_label().UTF8String, helperEnv);
    return vcc_print_json(@{ @"injected" : @YES, @"helperEnv" : @(helperEnv) });
}

static int vcc_cmd_disable(void)
{
    NSString *reason = nil;
    BOOL injected = vcc_detect_injected(&reason);
    if (!injected) {
        /* Nothing to restore: harmless no-op, also for non-root callers. */
        fprintf(stderr, "vmhostcc: nothing injected (%s)\n",
                reason.length ? reason.UTF8String : "no marker");
        return vcc_print_json(@{ @"injected" : @NO });
    }

    int uid = vcc_resolve_uid();
    BOOL is_root = geteuid() == 0;
    BOOL same_user = (uid == (int)geteuid());
    if (!is_root && !same_user) {
        return vcc_reply_error(
            "not_root",
            @"removing this GUI job needs root when the console uid differs "
            "from the current uid; run as root (sudo vmhostcc disable)",
            nil);
    }

    NSString *output = nil;
    (void)vcc_launchctl_bootout(uid, &output);
    usleep(300 * 1000);

    if (!vcc_safe_job_mode()) {
        NSString *bootstrap_output = nil;
        int code = vcc_launchctl_bootstrap(uid, VCC_NS(VCC_SYSTEM_PLIST),
                                           &bootstrap_output);
        if (code != 0) {
            return vcc_reply_error(
                "restore_failed",
                @"launchctl could not bootstrap the system ControlCenter plist "
                "again; the override plist was kept for a retry",
                vcc_trim(bootstrap_output ?: @""));
        }
    }

    BOOL helperEnv = vcc_domain_env_restore(uid, NULL);
    (void)unlink(vcc_override_plist_path().fileSystemRepresentation);
    (void)unlink(vcc_marker_path().fileSystemRepresentation);
    fprintf(stderr, "vmhostcc: restored gui/%d/%s (helperEnv restored=%d)\n",
            uid, vcc_job_label().UTF8String, helperEnv);
    return vcc_print_json(@{ @"injected" : @NO, @"helperEnv" : @(helperEnv) });
}

/* ------------------------------------------------------------------ */
/* preview (test helper)                                                */
/* ------------------------------------------------------------------ */

static int vcc_cmd_preview(void)
{
    NSError *error = nil;
    NSDictionary *source = vcc_load_plist(VCC_NS(VCC_SYSTEM_PLIST), &error);
    if (!source) {
        return vcc_reply_error("plist_unreadable",
                               @"cannot read the system ControlCenter plist",
                               error.localizedDescription);
    }
    NSDictionary *override = vcc_build_override_plist(source, g_dylib, &error);
    if (!override) {
        return vcc_reply_error("plist_transform_failed",
                               @"cannot build the override ControlCenter plist",
                               error.localizedDescription);
    }
    NSDictionary *reply = @{
        @"ok" : @YES,
        @"source" : VCC_NS(VCC_SYSTEM_PLIST),
        @"dylib" : g_dylib,
        @"plist" : override
    };
    return vcc_print_json(reply);
}

/* ------------------------------------------------------------------ */
/* selftest                                                             */
/* ------------------------------------------------------------------ */

static int g_selftest_failures = 0;

static void vcc_check(BOOL condition, NSString *format, ...)
{
    va_list ap;
    va_start(ap, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    if (condition) {
        printf("PASS: %s\n", message.UTF8String);
    } else {
        printf("FAIL: %s\n", message.UTF8String);
        g_selftest_failures++;
    }
}

static int vcc_selftest_sip(void)
{
    int sip = vcc_sip_enabled();
    vcc_check(sip == 0 || sip == 1,
              @"csr_check(FS)+csr_check(TASK_FOR_PID) yield a boolean "
              @"(disabled=0 / protected=1, got %d)", sip);

    /* Cross-check against csrutil when available. */
    const char *csrutil_argv[] = { VCC_CSRUTIL, "status", NULL };
    int code = -1;
    NSString *text = vcc_run_string(csrutil_argv, &code, 10000);
    if (code == 0 && text.length > 0) {
        BOOL csrutil_enabled =
            [text rangeOfString:@"status: enabled"].location != NSNotFound;
        BOOL csrutil_disabled =
            [text rangeOfString:@"status: disabled"].location != NSNotFound;
        if (csrutil_enabled || csrutil_disabled) {
            BOOL expected = csrutil_enabled;
            BOOL actual = (sip > 0);
            if (sip == -1) {
                vcc_check(YES, @"csrutil reports SIP %s; csr_check unavailable (skip)",
                          expected ? "enabled" : "disabled");
            } else if (actual == expected) {
                vcc_check(YES,
                          @"csr_check enforcement agrees with `csrutil status` "
                          @"(SIP %s)", expected ? "enabled" : "disabled");
            } else {
                /* Virtual Mac's host applies a runtime CSR policy to the
                 * running kernel (VZGuestRuntimePolicy) while `csrutil status`
                 * keeps reporting the persistent signed LocalPolicy.  dyld and
                 * the kernel use the enforcement ABI we query, so report the
                 * divergence but do not fail: the enforcement value is the one
                 * that decides whether DYLD injection works. */
                printf("INFO: csrutil reports SIP %s but the runtime enforcement "
                       "value is %s (Virtual Mac VZGuestRuntimePolicy rewrites "
                       "the kernel csr_config; dyld uses the enforcement value)\n",
                       expected ? "enabled" : "disabled",
                       actual ? "protected" : "disabled");
                vcc_check(YES,
                          @"csr_check returns the runtime enforcement value "
                          "(csrutil reports the persistent LocalPolicy)");
            }
        } else {
            vcc_check(YES, @"csrutil output not parseable (skip): %s",
                      vcc_trim(text).UTF8String);
        }
    } else {
        vcc_check(YES, @"csrutil unavailable (skip cross-check)");
    }
    return sip;
}

static void vcc_selftest_status_shape(void)
{
    int sip = vcc_sip_enabled();
    NSString *reason = nil;
    BOOL injected = vcc_detect_injected(&reason);
    NSDictionary *reply = @{
        @"sip" : vcc_sip_string(sip),
        @"csrutil" : vcc_csrutil_string(),
        @"injected" : @(injected),
        @"dylib" : g_dylib,
        @"hint" : vcc_hint_for(sip, injected)
    };
    vcc_check([reply[@"sip"] isKindOfClass:[NSString class]] &&
              ([reply[@"sip"] isEqualToString:@"disabled"] ||
               [reply[@"sip"] isEqualToString:@"protected"] ||
               [reply[@"sip"] isEqualToString:@"unknown"]),
              @"status reply sip is disabled|protected|unknown");
    vcc_check([reply[@"injected"] isKindOfClass:[NSNumber class]],
              @"status reply injected is a JSON boolean");
    vcc_check([reply[@"csrutil"] isKindOfClass:[NSString class]] &&
              ([reply[@"csrutil"] isEqualToString:@"enabled"] ||
               [reply[@"csrutil"] isEqualToString:@"disabled"] ||
               [reply[@"csrutil"] isEqualToString:@"unknown"]),
              @"status reply csrutil is enabled|disabled|unknown");
    vcc_check([reply[@"dylib"] isKindOfClass:[NSString class]] &&
              [reply[@"dylib"] isEqualToString:g_dylib],
              @"status reply dylib is the configured path (%@)", g_dylib);
    vcc_check([reply[@"hint"] isKindOfClass:[NSString class]] &&
              [reply[@"hint"] length] > 0,
              @"status reply hint is a non-empty string");
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:reply
                                                      options:0
                                                        error:NULL];
    vcc_check(encoded != nil, @"status reply serialises to JSON");
}

static void vcc_selftest_plist_transform(void)
{
    NSError *error = nil;
    NSDictionary *source = vcc_load_plist(VCC_NS(VCC_SYSTEM_PLIST), &error);
    if (!source) {
        vcc_check(NO, @"system ControlCenter plist readable (%@)",
                  error.localizedDescription ?: @"?");
        return;
    }
    vcc_check(YES, @"system ControlCenter plist readable");
    vcc_check([source[@"Label"] isEqualToString:VCC_NS(VCC_JOB_LABEL)],
              @"system plist Label is %@", VCC_NS(VCC_JOB_LABEL));

    NSString *fake_dylib = @"/tmp/vmhostcc-selftest/nativecc.dylib";
    NSDictionary *override =
        vcc_build_override_plist(source, fake_dylib, &error);
    vcc_check(override != nil, @"override plist builds");
    if (!override)
        return;

    NSDictionary *environment = override[@"EnvironmentVariables"];
    NSString *insert = environment[@"DYLD_INSERT_LIBRARIES"];
    vcc_check([insert isKindOfClass:[NSString class]] &&
              [insert rangeOfString:fake_dylib].location != NSNotFound,
              @"override plist fills EnvironmentVariables.DYLD_INSERT_LIBRARIES");
    vcc_check([override[@"StandardOutPath"] isEqualToString:@"/dev/null"] &&
              [override[@"StandardErrorPath"] isEqualToString:@"/dev/null"],
              @"override plist redirects stdio to /dev/null");
    vcc_check([override[@"Label"] isEqualToString:VCC_NS(VCC_JOB_LABEL)],
              @"override plist keeps Label %@", VCC_NS(VCC_JOB_LABEL));

    /* Idempotent: transforming twice must not duplicate the dylib. */
    NSDictionary *again = vcc_build_override_plist(override, fake_dylib, NULL);
    NSString *insert_again = again[@"EnvironmentVariables"][@"DYLD_INSERT_LIBRARIES"];
    vcc_check([insert_again isEqualToString:insert],
              @"override plist transform is idempotent");
}

/* Real gui-domain bootout/bootstrap proof with a throwaway dummy LaunchAgent
 * under /tmp (never touches ControlCenter). */
static void vcc_selftest_gui_domain(void)
{
    int uid = vcc_resolve_uid();
    NSString *label = [NSString stringWithFormat:
        @"com.mac.virtual.nativecc.guitest.%d", (int)getpid()];
    NSString *directory = [NSString stringWithFormat:
        @"/tmp/vmhostcc-guitest-%d", (int)getpid()];
    NSError *error = nil;
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager createDirectoryAtPath:directory
            withIntermediateDirectories:YES
                             attributes:@{ NSFilePosixPermissions : @0700 }
                                  error:&error]) {
        vcc_check(NO, @"gui test: cannot create %@ (%@)", directory,
                  error.localizedDescription ?: @"?");
        return;
    }
    NSString *plist_path = [directory stringByAppendingPathComponent:
        @"com.mac.virtual.nativecc.guitest.plist"];
    NSDictionary *dummy = @{
        @"Label" : label,
        @"ProgramArguments" : @[ @"/bin/sleep", @"30" ],
        @"RunAtLoad" : @YES,
        @"KeepAlive" : @NO,
        @"StandardOutPath" : @"/dev/null",
        @"StandardErrorPath" : @"/dev/null"
    };
    if (!vcc_write_plist(dummy, plist_path, &error)) {
        vcc_check(NO, @"gui test: cannot write dummy plist (%@)",
                  error.localizedDescription ?: @"?");
        (void)[manager removeItemAtPath:directory error:NULL];
        return;
    }

    char domain_job[128];
    snprintf(domain_job, sizeof domain_job, "gui/%d/%s", uid, label.UTF8String);
    const char *print_argv[] = { VCC_LAUNCHCTL, "print", domain_job, NULL };
    int before_code = -1;
    (void)vcc_run_string(print_argv, &before_code, 10000);
    vcc_check(before_code != 0,
              @"gui test: throwaway job is not loaded before bootstrap");

    NSString *bootstrap_output = nil;
    int bootstrap_code = vcc_launchctl_bootstrap(uid, plist_path,
                                                 &bootstrap_output);
    vcc_check(bootstrap_code == 0,
              @"launchctl bootstrap gui/%d <dummy plist> succeeds (rc=%d)",
              uid, bootstrap_code);

    BOOL printed = NO;
    NSString *print_output = nil;
    for (int attempt = 0; attempt < 20; attempt++) {
        int code = -1;
        print_output =
            vcc_run_string(print_argv, &code, 10000);
        if (code == 0 &&
            [print_output rangeOfString:label].location != NSNotFound) {
            printed = YES;
            break;
        }
        usleep(100 * 1000);
    }
    vcc_check(printed, @"launchctl print gui/%d/%@ shows the dummy job", uid,
              label);

    /* Clean up the job through vmhostcc's own bootout helper. */
    char domain[64];
    snprintf(domain, sizeof domain, "gui/%d/%s", uid, label.UTF8String);
    const char *bootout_argv[] = { VCC_LAUNCHCTL, "bootout", domain, NULL };
    int bootout_code = -1;
    NSString *bootout_output =
        vcc_run_string(bootout_argv, &bootout_code, 10000);
    vcc_check(bootout_code == 0,
              @"launchctl bootout gui/%d/%@ succeeds (rc=%d)", uid,
              label, bootout_code);
    if (bootout_code != 0)
        fprintf(stderr, "vmhostcc: gui selftest bootout output: %s\n",
                vcc_trim(bootout_output ?: @"").UTF8String);

    int after_code = -1;
    (void)vcc_run_string(print_argv, &after_code, 10000);
    vcc_check(after_code != 0,
              @"gui test: throwaway job is gone after bootout");

    if (![manager removeItemAtPath:directory error:NULL])
        fprintf(stderr, "vmhostcc: warning: cannot remove %s\n",
                directory.UTF8String);
}

static int vcc_cmd_selftest(void)
{
    printf("vmhostcc %s selftest\n", VCC_VERSION);
    printf("dylib: %s\n", g_dylib.UTF8String);
    printf("\n[sip]\n");
    (void)vcc_selftest_sip();
    printf("\n[status shape]\n");
    vcc_selftest_status_shape();
    printf("\n[plist transform]\n");
    vcc_selftest_plist_transform();
    printf("\n[gui domain bootout/bootstrap]\n");
    vcc_selftest_gui_domain();

    printf("\nselftest summary: %d failure(s)\n", g_selftest_failures);
    if (g_selftest_failures == 0) {
        printf("SELFTEST PASSED\n");
        return 0;
    }
    printf("SELFTEST FAILED\n");
    return 1;
}

/* ------------------------------------------------------------------ */
/* Usage / main                                                         */
/* ------------------------------------------------------------------ */

static void vcc_usage(FILE *out)
{
    fprintf(out,
        "vmhostcc %s - enable/disable the native Control Center brightness hook\n"
        "\n"
        "Usage: vmhostcc [options] <command>\n"
        "\n"
        "Commands:\n"
        "  status     report JSON {sip, csrutil, injected, dylib, hint};\n"
        "             sip is the csr_check ENFORCEMENT value:\n"
        "             disabled = DYLD_INSERT_LIBRARIES allowed,\n"
        "             protected = runtime CSR policy blocks it,\n"
        "             (csrutil is the persistent-LocalPolicy text, diagnostics only)\n"
        "  enable     inject nativecc.dylib into the ControlCenter GUI job\n"
        "             (refuses {\"error\":\"sip_enabled\"} when sip=protected)\n"
        "             as root for /Library, or as the console user with\n"
        "             VMHOSTCC_DIR=/tmp/... --dylib <abs path> (user-owned test)\n"
        "  disable    restore the system ControlCenter job\n"
        "  preview    print the transformed ControlCenter plist JSON (test helper)\n"
        "  selftest   run built-in checks, including a throwaway gui-domain\n"
        "             bootout/bootstrap test; never touches ControlCenter\n"
        "\n"
        "Options:\n"
        "  --dylib PATH   injected dylib path (default %s)\n"
        "  --dir PATH     working dir for the override plist + marker (default %s)\n"
        "  --uid N        GUI/console uid used for launchctl (default: the\n"
        "                 /dev/console owner, `stat -f %%u /dev/console`)\n"
        "  -h, --help     this help text\n"
        "\n"
        "Environment: VMHOSTCC_DYLIB, VMHOSTCC_DIR, VMHOSTCC_UID\n"
        "Test hooks:  VMHOSTCC_FAKE_SIP=enabled|protected|disabled|unknown,\n"
        "             VMHOSTCC_TEST_LABEL=<label>, VMHOSTCC_TEST_SAFE_JOB=1\n"
        "Exit codes: 0 success, 1 error reply, 2 usage error.\n",
        VCC_VERSION, VCC_DEFAULT_DYLIB, VCC_DEFAULT_DIR);
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        const char *env_dylib = getenv("VMHOSTCC_DYLIB");
        if (env_dylib && env_dylib[0])
            g_dylib = vcc_str(env_dylib);
        const char *env_dir = getenv("VMHOSTCC_DIR");
        if (env_dir && env_dir[0])
            g_dir = vcc_str(env_dir);

        int i = 1;
        for (; i < argc; i++) {
            const char *arg = argv[i];
            if (!strcmp(arg, "-h") || !strcmp(arg, "--help")) {
                vcc_usage(stdout);
                return 0;
            } else if (!strcmp(arg, "--dylib")) {
                if (++i >= argc) {
                    fprintf(stderr, "vmhostcc: --dylib requires a path\n");
                    return 2;
                }
                g_dylib = vcc_str(argv[i]);
            } else if (!strcmp(arg, "--dir")) {
                if (++i >= argc) {
                    fprintf(stderr, "vmhostcc: --dir requires a path\n");
                    return 2;
                }
                g_dir = vcc_str(argv[i]);
            } else if (!strcmp(arg, "--uid")) {
                if (++i >= argc) {
                    fprintf(stderr, "vmhostcc: --uid requires a number\n");
                    return 2;
                }
                char *end = NULL;
                long uid = strtol(argv[i], &end, 10);
                if (!end || *end || uid < 0 || uid > 0xFFFFFFFFL) {
                    fprintf(stderr, "vmhostcc: --uid requires a number\n");
                    return 2;
                }
                g_uid_opt = (int)uid;
            } else {
                break;
            }
        }

        if (i >= argc) {
            vcc_usage(stderr);
            return 2;
        }

        const char *command = argv[i];
        if (!strcmp(command, "status"))
            return vcc_cmd_status();
        if (!strcmp(command, "enable"))
            return vcc_cmd_enable();
        if (!strcmp(command, "disable"))
            return vcc_cmd_disable();
        if (!strcmp(command, "preview"))
            return vcc_cmd_preview();
        if (!strcmp(command, "selftest"))
            return vcc_cmd_selftest();

        fprintf(stderr, "vmhostcc: unknown command: %s\n", command);
        vcc_usage(stderr);
        return 2;
    }
}
