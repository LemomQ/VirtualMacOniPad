/*
 * vmhostd.m - Virtual Mac guest-side (macOS VM) control bridge daemon.
 *
 * Role
 * ----
 * The iPad host app connects to this daemon over virtio-vsock (listening on
 * port 9960, cid VMADDR_CID_ANY).  Guest-local programs talk to the daemon
 * over a unix stream socket using one JSON object per line; the daemon
 * forwards each request to the host app over the vsock connection and
 * returns the host's JSON reply.
 *
 * Wire protocol (fixed, do not change)
 * ------------------------------------
 *   handshake: host -> guest  "VMHB" 0x01 0x00 0x00 0x00   (8 bytes)
 *              guest -> host  same 8 bytes echoed back
 *   request :  guest -> host  [0x4A 'J'][BE u32 length][UTF-8 JSON]  len 1..8192
 *   response:  host -> guest  [BE u32 length][UTF-8 JSON]            len 1..8192
 *
 * Local control protocol
 * ----------------------
 *   unix stream socket (default /var/run/com.mac.virtual.controlbridge.sock):
 *   one JSON object per line in, one JSON object per line out.  The socket is
 *   mode 0660 root:staff when the daemon runs as root (production LaunchDaemon)
 *   and stays 0666 for the unprivileged /tmp development fallback.
 *   If no host is connected the reply is exactly {"error":"host_unavailable"}.
 *
 * Local-only ops (never relayed to the host)
 * ------------------------------------------
 *   nativecc.status | nativecc.enable | nativecc.disable are answered by the
 *   vmhostcc helper (installed next to the daemon, $VMHOSTCC_PATH, or
 *   /Library/VirtualMac/ControlBridge/vmhostcc).  They report/install the
 *   native ControlCenter brightness hook; `status` has an inline fallback when
 *   the helper is missing.  Everything else keeps relaying verbatim.
 *
 *   clipboard.sync.poll is the quiet changeCount poll used by the automatic
 *   clipboard sync in the menu-bar panel: it relays the host's
 *   clipboard.info (changeCount only, no "Pasted from" banner) without the
 *   per-request debug log line.  The panel fetches contents with
 *   clipboard.get only when the count really changes.
 *
 * Build: see build.sh (clang -arch arm64 -mmacosx-version-min=12.0).
 *
 * This file is guest-side only; it contains no host function logic.  The
 * daemon is deliberately a dumb relay: it validates framing/JSON and forwards
 * the JSON object verbatim.
 */

#import <Foundation/Foundation.h>

#include <arpa/inet.h>
#include <errno.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/select.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* ------------------------------------------------------------------ */
/* vsock portability                                                   */
/* ------------------------------------------------------------------ */

#if defined(__has_include)
#  if __has_include(<sys/vsock.h>)
#    include <sys/vsock.h>
#    define VMH_HAVE_VSOCK_HEADER 1
#  endif
#endif

#ifndef AF_VSOCK
#define AF_VSOCK 40
#endif
#ifndef PF_VSOCK
#define PF_VSOCK AF_VSOCK
#endif
#ifndef VMADDR_CID_ANY
#define VMADDR_CID_ANY 0xFFFFFFFFU
#endif
#ifndef VMADDR_CID_HOST
#define VMADDR_CID_HOST 2U
#endif
#ifndef VMADDR_PORT_ANY
#define VMADDR_PORT_ANY 0xFFFFFFFFU
#endif

/*
 * Fallback sockaddr_vm for SDKs that do not ship <sys/vsock.h>.  Apple's
 * current header declares a packed 12-byte struct (no svm_zero); the layout
 * below is the portable fallback requested by the bridge spec.
 */
#if !defined(VMH_HAVE_VSOCK_HEADER)
struct sockaddr_vm {
    uint8_t  svm_len;
    uint8_t  svm_family;
    uint16_t svm_reserved1;
    uint32_t svm_port;      /* host byte order */
    uint32_t svm_cid;       /* host byte order */
    uint8_t  svm_zero[4];
} __attribute__((__packed__));
#endif

#define VMH_VERSION "1.0.0"

#define VMH_DEFAULT_VSOCK_PORT      9960u
#define VMH_DEFAULT_CONTROL_SOCKET  "/var/run/com.mac.virtual.controlbridge.sock"
#define VMH_FALLBACK_CONTROL_SOCKET "/tmp/com.mac.virtual.controlbridge.sock"
#define VMH_DEFAULT_PIDFILE         "/var/run/com.mac.virtual.controlbridge.pid"
#define VMH_FALLBACK_PIDFILE        "/tmp/com.mac.virtual.controlbridge.pid"
#define VMH_DEFAULT_LOG             "/tmp/vmhostd.log"

/* Native Control Center hook (nativecc.dylib + vmhostcc helper). */
#define VMH_NATIVECC_DIR_DEFAULT     "/Library/VirtualMac/ControlBridge/nativecc"
#define VMH_NATIVECC_DYLIB_DEFAULT   "/Library/VirtualMac/ControlBridge/nativecc/nativecc.dylib"
#define VMH_NATIVECC_PLIST_NAME      "com.apple.controlcenter.plist"
#define VMH_NATIVECC_MARKER_NAME     ".injected"
#define VMH_VMHOSTCC_DEFAULT         "/Library/VirtualMac/ControlBridge/nativecc/vmhostcc"
#define VMH_VMHOSTCC_TIMEOUT_MS      30000
#define VMH_CSRUTIL                  "/usr/bin/csrutil"

#define VMH_HANDSHAKE_LEN           8
#define VMH_MAX_JSON                8192u
#define VMH_MAX_LOCAL_LINE          65536u
#define VMH_MAX_CONTROL_CLIENTS     32
#define VMH_LISTEN_BACKLOG          4
#define VMH_CONTROL_BACKLOG         16
/*
 * The host answers slow operations itself (VZControlBridge.m runs every
 * request with a 6 s watchdog and replies host_op_timeout), so the guest only
 * needs headroom for the transport.  Keeping this short means a wedged host
 * turns into a prompt error instead of a 30 s stall in the injected
 * Control Center UI.
 */
#define VMH_DEFAULT_TIMEOUT_MS      12000
#define VMH_CLIENT_IDLE_TIMEOUT_MS  30000
#define VMH_LINE_SEND_TIMEOUT_MS    5000
#define VMH_LOG_MAX_BYTES           (4 * 1024 * 1024)

#ifdef MSG_NOSIGNAL
#define VMH_SEND_FLAGS MSG_NOSIGNAL
#else
#define VMH_SEND_FLAGS 0
#endif

/* ------------------------------------------------------------------ */
/* Globals                                                             */
/* ------------------------------------------------------------------ */

static int g_verbose = 0;
static int g_log_to_file = 1;
static int g_log_fd = -1;
static pthread_mutex_t g_log_mutex = PTHREAD_MUTEX_INITIALIZER;

static char g_control_path[PATH_MAX] = VMH_DEFAULT_CONTROL_SOCKET;
static char g_pidfile_path[PATH_MAX] = VMH_DEFAULT_PIDFILE;
static char g_log_path[PATH_MAX] = VMH_DEFAULT_LOG;
static int  g_socket_path_explicit = 0;
/* Diagnostic builds only (--probe-on-connect): once the host connects, time
 * every read-only bridge operation and log the result.  This identifies the
 * private API that hangs on the iPad (the bridge watchdog keeps the
 * connection usable meanwhile). */
static int  g_probe_on_connect = 0;
static int  g_probe_dispatched = 0;
static int  g_pidfile_path_explicit = 0;
static uint32_t g_vsock_port = VMH_DEFAULT_VSOCK_PORT;
static int g_host_timeout_ms = VMH_DEFAULT_TIMEOUT_MS;

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_listen_stopping = 0;
static int g_listen_fd = -1;
static int g_vsock_listen_fd = -1;
static int g_pidfile_fd = -1;

static pthread_mutex_t g_host_mutex = PTHREAD_MUTEX_INITIALIZER;
static int g_host_fd = -1;      /* valid only while g_host_mutex is held */

static pthread_mutex_t g_clients_mutex = PTHREAD_MUTEX_INITIALIZER;
static int g_control_clients = 0;

/* Serialises the local nativecc.* operations (bootout/bootstrap must not race). */
static pthread_mutex_t g_nativecc_mutex = PTHREAD_MUTEX_INITIALIZER;

static int g_self_test_failures = 0;

/* argv[0] as passed to main(); used to find vmhostcc next to the daemon. */
static char g_argv0[PATH_MAX];

/* ------------------------------------------------------------------ */
/* Logging                                                             */
/* ------------------------------------------------------------------ */

static void vmh_timestamp(char *buf, size_t len)
{
    struct timeval tv;
    struct tm tm;
    gettimeofday(&tv, NULL);
    localtime_r(&tv.tv_sec, &tm);
    snprintf(buf, len, "%04d-%02d-%02d %02d:%02d:%02d.%03d",
             tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
             tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(tv.tv_usec / 1000));
}

static void vmh_log(const char *level, const char *fmt, ...)
{
    char msg[2048];
    va_list ap;

    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);

    char ts[64];
    vmh_timestamp(ts, sizeof ts);

    pthread_mutex_lock(&g_log_mutex);
    fprintf(stderr, "[%s] %-5s %s\n", ts, level, msg);
    fflush(stderr);
    if (g_log_to_file && g_log_fd >= 0) {
        char line[2340];
        int n = snprintf(line, sizeof line, "[%s] %-5s %s\n", ts, level, msg);
        if (n > 0 && (size_t)n < sizeof line) {
            ssize_t ignored = write(g_log_fd, line, (size_t)n);
            (void)ignored;
        }
    }
    pthread_mutex_unlock(&g_log_mutex);
}

#define VMH_LOG_INFO(...)  vmh_log("INFO",  __VA_ARGS__)
#define VMH_LOG_WARN(...)  vmh_log("WARN",  __VA_ARGS__)
#define VMH_LOG_ERR(...)   vmh_log("ERROR", __VA_ARGS__)
#define VMH_LOG_DEBUG(...) do { if (g_verbose) vmh_log("DEBUG", __VA_ARGS__); } while (0)

static void vmh_log_open(const char *path)
{
    if (!path || !*path || strcmp(path, "none") == 0) {
        g_log_to_file = 0;
        return;
    }

    struct stat st;
    if (stat(path, &st) == 0 && st.st_size > (off_t)VMH_LOG_MAX_BYTES)
        (void)truncate(path, 0);

    g_log_fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (g_log_fd < 0) {
        g_log_to_file = 0;
        fprintf(stderr, "vmhostd: cannot open log file %s: %s\n", path, strerror(errno));
    }
}

/* ------------------------------------------------------------------ */
/* Time / JSON / socket helpers                                        */
/* ------------------------------------------------------------------ */

static int64_t vmh_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int vmh_wait_fd(int fd, short events, int timeout_ms)
{
    struct pollfd pfd;
    int64_t deadline = vmh_now_ms() + (int64_t)timeout_ms;

    pfd.fd = fd;
    pfd.events = events;
    pfd.revents = 0;

    for (;;) {
        int remaining = -1;
        if (timeout_ms >= 0) {
            int64_t left = deadline - vmh_now_ms();
            if (left <= 0) {
                errno = ETIMEDOUT;
                return -1;
            }
            remaining = (int)left;
        }
        int r = poll(&pfd, 1, remaining);
        if (r < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (r == 0) {
            errno = ETIMEDOUT;
            return -1;
        }
        if (pfd.revents & events)
            return 0;
        if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
            errno = ECONNRESET;
            return -1;
        }
        pfd.revents = 0;
    }
}

/* Returns bytes read (< len on EOF) or -1 with errno set. */
static ssize_t vmh_read_full(int fd, void *buf, size_t len, int timeout_ms)
{
    size_t off = 0;
    int64_t deadline = vmh_now_ms() + (int64_t)timeout_ms;

    while (off < len) {
        int remaining = -1;
        if (timeout_ms >= 0) {
            int64_t left = deadline - vmh_now_ms();
            if (left <= 0) {
                errno = ETIMEDOUT;
                return -1;
            }
            remaining = (int)left;
        }
        if (vmh_wait_fd(fd, POLLIN, remaining) < 0)
            return -1;
        ssize_t n = recv(fd, (char *)buf + off, len - off, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0)
            return (ssize_t)off;
        off += (size_t)n;
    }
    return (ssize_t)off;
}

/* Returns 0 on success, -1 with errno set. */
static int vmh_write_full(int fd, const void *buf, size_t len, int timeout_ms)
{
    size_t off = 0;
    int64_t deadline = vmh_now_ms() + (int64_t)timeout_ms;

    while (off < len) {
        int remaining = -1;
        if (timeout_ms >= 0) {
            int64_t left = deadline - vmh_now_ms();
            if (left <= 0) {
                errno = ETIMEDOUT;
                return -1;
            }
            remaining = (int)left;
        }
        if (vmh_wait_fd(fd, POLLOUT, remaining) < 0)
            return -1;
        ssize_t n = send(fd, (const char *)buf + off, len - off, VMH_SEND_FLAGS);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0) {
            errno = EPIPE;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static void vmh_set_nosigpipe(int fd)
{
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#else
    (void)fd;
#endif
}

static void vmh_set_io_timeout(int fd, int timeout_ms)
{
    struct timeval tv;
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
}

/* Valid JSON (any top-level value). */
static BOOL vmh_json_valid(const void *bytes, size_t len)
{
    if (!bytes || len == 0 || len > VMH_MAX_LOCAL_LINE)
        return NO;
    NSData *data = [NSData dataWithBytes:bytes length:len];
    if (data == nil)
        return NO;
    NSError *error = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    return obj != nil;
}

/* Valid JSON object (top-level dictionary) - required for local requests. */
static BOOL vmh_json_is_object(const void *bytes, size_t len)
{
    if (!bytes || len == 0 || len > VMH_MAX_LOCAL_LINE)
        return NO;
    NSData *data = [NSData dataWithBytes:bytes length:len];
    if (data == nil)
        return NO;
    NSError *error = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    return [obj isKindOfClass:[NSDictionary class]];
}

/* Best-effort extraction of the "op" field for debug logging only. */
static void vmh_extract_op(const char *json, size_t len, char *out, size_t outlen)
{
    out[0] = '\0';
    const char *end = json + len;
    const char *p = json;
    while (p + 4 <= end) {
        if (p[0] == '"' && p[1] == 'o' && p[2] == 'p' && p[3] == '"') {
            p += 4;
            while (p < end && (*p == ' ' || *p == '\t'))
                p++;
            if (p < end && *p == ':')
                p++;
            while (p < end && (*p == ' ' || *p == '\t'))
                p++;
            if (p < end && *p == '"') {
                p++;
                size_t i = 0;
                while (p < end && *p != '"' && i + 1 < outlen)
                    out[i++] = *p++;
                out[i] = '\0';
                return;
            }
            return;
        }
        p++;
    }
}

static void vmh_ensure_parent_dir(const char *path)
{
    char tmp[PATH_MAX];
    if (strlcpy(tmp, path, sizeof tmp) >= sizeof tmp)
        return;
    char *slash = strrchr(tmp, '/');
    if (!slash || slash == tmp)
        return;
    *slash = '\0';
    struct stat st;
    if (stat(tmp, &st) == 0)
        return;
    if (mkdir(tmp, 0755) < 0 && errno != EEXIST)
        VMH_LOG_WARN("cannot create directory %s: %s", tmp, strerror(errno));
}

/* ------------------------------------------------------------------ */
/* Host (vsock) connection                                             */
/* ------------------------------------------------------------------ */

static void vmh_host_close_locked(void)
{
    if (g_host_fd >= 0) {
        int fd = g_host_fd;
        g_host_fd = -1;
        close(fd);
    }
}

static int vmh_host_present(void)
{
    pthread_mutex_lock(&g_host_mutex);
    int present = (g_host_fd >= 0);
    pthread_mutex_unlock(&g_host_mutex);
    return present;
}

static void vmh_host_install(int fd)
{
    pthread_mutex_lock(&g_host_mutex);
    if (g_host_fd >= 0) {
        VMH_LOG_INFO("host: replacing the previous vsock connection");
        vmh_host_close_locked();
    }
    g_host_fd = fd;
    pthread_mutex_unlock(&g_host_mutex);
}

/*
 * Server side of the fixed handshake: read the 8-byte "VMHB" magic/version,
 * validate it, echo the very same 8 bytes back.
 */
static int vmh_handshake_server(int fd, int timeout_ms, char *errbuf, size_t errlen)
{
    static const uint8_t expected[VMH_HANDSHAKE_LEN] = {
        0x56, 0x4D, 0x48, 0x42, 0x01, 0x00, 0x00, 0x00   /* "VMHB" v1 */
    };
    uint8_t buf[VMH_HANDSHAKE_LEN];

    ssize_t n = vmh_read_full(fd, buf, sizeof buf, timeout_ms);
    if (n < 0) {
        snprintf(errbuf, errlen, "handshake read failed: %s", strerror(errno));
        return -1;
    }
    if (n != VMH_HANDSHAKE_LEN) {
        snprintf(errbuf, errlen, "handshake short read (%zd/%d bytes)", n, VMH_HANDSHAKE_LEN);
        return -1;
    }
    if (memcmp(buf, expected, sizeof expected) != 0) {
        snprintf(errbuf, errlen, "handshake magic/version mismatch");
        return -1;
    }
    if (vmh_write_full(fd, expected, sizeof expected, timeout_ms) < 0) {
        snprintf(errbuf, errlen, "handshake echo failed: %s", strerror(errno));
        return -1;
    }
    return 0;
}

/*
 * Send one request frame to the host and read one response frame.
 * Requests are serialized by g_host_mutex (single in-flight request).
 *
 * Returns 0 and sets *reply_out to a malloc'd NUL-terminated JSON response on
 * success.  On failure returns -1 and sets *err_out to a static error code.
 */
static int vmh_host_transact(const char *json, size_t len, char **reply_out,
                             const char **err_out)
{
    char *reply = NULL;
    int timeout = g_host_timeout_ms;
    char op[64];
    vmh_extract_op(json, len, op, sizeof op);

    *reply_out = NULL;
    *err_out = NULL;

    if (!json || len == 0) {
        *err_out = "bad_json";
        return -1;
    }
    if (len > VMH_MAX_JSON) {
        *err_out = "request_too_large";
        return -1;
    }

    pthread_mutex_lock(&g_host_mutex);
    if (g_host_fd < 0) {
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = "host_unavailable";
        return -1;
    }
    int fd = g_host_fd;

    uint8_t hdr[5];
    hdr[0] = 0x4A;                                  /* 'J' request frame */
    uint32_t be_len = htonl((uint32_t)len);
    memcpy(hdr + 1, &be_len, 4);

    if (vmh_write_full(fd, hdr, sizeof hdr, timeout) < 0 ||
        vmh_write_full(fd, json, len, timeout) < 0) {
        int saved = errno;
        VMH_LOG_ERR("host: write of request frame failed: %s (op=%s)", strerror(saved), op[0] ? op : "?");
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = (saved == ETIMEDOUT) ? "host_timeout" : "host_unavailable";
        return -1;
    }

    uint8_t lenbuf[4];
    ssize_t n = vmh_read_full(fd, lenbuf, sizeof lenbuf, timeout);
    if (n < 0) {
        int saved = errno;
        VMH_LOG_ERR("host: read of response header failed: %s (op=%s)", strerror(saved), op[0] ? op : "?");
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = (saved == ETIMEDOUT) ? "host_timeout" : "host_unavailable";
        return -1;
    }
    if (n == 0) {
        VMH_LOG_INFO("host: vsock connection was closed by the host");
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = "host_unavailable";
        return -1;
    }
    if (n != 4) {
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = "host_unavailable";
        return -1;
    }

    uint32_t be_rlen;
    memcpy(&be_rlen, lenbuf, 4);
    uint32_t rlen = ntohl(be_rlen);
    if (rlen < 1 || rlen > VMH_MAX_JSON) {
        VMH_LOG_ERR("host: invalid response length %u (allowed 1..%u)", rlen, VMH_MAX_JSON);
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = "host_protocol_error";
        return -1;
    }

    reply = malloc((size_t)rlen + 1);
    if (!reply) {
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = "out_of_memory";
        return -1;
    }

    n = vmh_read_full(fd, reply, rlen, timeout);
    if (n < 0) {
        int saved = errno;
        free(reply);
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        VMH_LOG_ERR("host: read of response body failed: %s (op=%s)", strerror(saved), op[0] ? op : "?");
        *err_out = (saved == ETIMEDOUT) ? "host_timeout" : "host_unavailable";
        return -1;
    }
    if (n != (ssize_t)rlen) {
        free(reply);
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = (n == 0) ? "host_unavailable" : "host_protocol_error";
        return -1;
    }
    reply[rlen] = '\0';

    if (!vmh_json_valid(reply, rlen)) {
        VMH_LOG_ERR("host: response body is not valid JSON (%u bytes) (op=%s)",
                    rlen, op[0] ? op : "?");
        free(reply);
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);
        *err_out = "host_protocol_error";
        return -1;
    }

    /* The host answers a timeout itself (VZControlBridge's per-request
     * watchdog) so the connection stays usable; record which op overran,
     * it is the one that needs fixing in the host extension. */
    if (strstr(reply, "\"host_op_timeout\"") != NULL)
        VMH_LOG_WARN("host: op %s overran the host watchdog; bridge kept alive",
                     op[0] ? op : "?");

    pthread_mutex_unlock(&g_host_mutex);
    *reply_out = reply;
    return 0;
}

/* ------------------------------------------------------------------ */
/* One-shot operation probe (diagnostics)                              */
/* ------------------------------------------------------------------ */

static const char *const kVMHProbeOps[] = {
    "{\"op\":\"ping\"}",
    "{\"op\":\"host.info\"}",
    "{\"op\":\"brightness.get\"}",
    "{\"op\":\"wifi.snapshot\"}",
    "{\"op\":\"wifi.known\"}",
    "{\"op\":\"wifi.scan\"}",
    "{\"op\":\"bluetooth.snapshot\"}",
    "{\"op\":\"bluetooth.scan\"}",
    "{\"op\":\"volume.get\"}",
    "{\"op\":\"airdrop.get\"}"
};

static void *vmh_op_probe_thread(void *arg)
{
    (void)arg;
    /* Give the host app a moment to finish VM start-up work. */
    usleep(2500 * 1000);
    size_t count = sizeof kVMHProbeOps / sizeof kVMHProbeOps[0];
    for (size_t i = 0; i < count; i++) {
        const char *json = kVMHProbeOps[i];
        char *reply = NULL;
        const char *err = NULL;
        int64_t started = vmh_now_ms();
        int rc = vmh_host_transact(json, strlen(json), &reply, &err);
        int64_t elapsed = vmh_now_ms() - started;
        if (rc == 0) {
            VMH_LOG_INFO("op-probe: %s ok in %lld ms: %.200s", json,
                         (long long)elapsed, reply ? reply : "{}");
            free(reply);
        } else {
            VMH_LOG_WARN("op-probe: %s FAILED in %lld ms: %s", json,
                         (long long)elapsed, err ? err : "?");
        }
        usleep(150 * 1000);
    }
    VMH_LOG_INFO("op-probe: finished");
    return NULL;
}

/* ------------------------------------------------------------------ */
/* Local unix-socket control interface                                 */
/* ------------------------------------------------------------------ */

static int vmh_unix_listen(const char *path, char *errbuf, size_t errlen)
{
    struct sockaddr_un sun;

    memset(&sun, 0, sizeof sun);
    sun.sun_family = AF_UNIX;
    if (strlcpy(sun.sun_path, path, sizeof sun.sun_path) >= sizeof sun.sun_path) {
        snprintf(errbuf, errlen, "socket path too long: %s", path);
        return -1;
    }

    (void)unlink(path);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        snprintf(errbuf, errlen, "socket(AF_UNIX): %s", strerror(errno));
        return -1;
    }
    vmh_set_nosigpipe(fd);

    if (bind(fd, (struct sockaddr *)&sun, sizeof sun) < 0) {
        snprintf(errbuf, errlen, "bind(%s): %s", path, strerror(errno));
        close(fd);
        return -1;
    }
    /* The daemon is a root LaunchDaemon in production, so only root and the
     * staff group (the console user's group) may drive the host bridge.
     * When it runs unprivileged for development/testing it keeps the historic
     * 0666 mode so the same-user CLI can connect through /tmp fallbacks. */
    if (geteuid() == 0) {
        if (chmod(path, 0660) < 0)
            VMH_LOG_WARN("chmod(%s, 0660) failed: %s", path, strerror(errno));
        struct group *staff = getgrnam("staff");
        gid_t gid = staff ? staff->gr_gid : (gid_t)-1;
        if (gid != (gid_t)-1 && chown(path, 0, gid) < 0)
            VMH_LOG_WARN("chown(%s, root:staff) failed: %s", path, strerror(errno));
    } else {
        if (chmod(path, 0666) < 0)
            VMH_LOG_WARN("chmod(%s, 0666) failed: %s", path, strerror(errno));
    }
    if (listen(fd, VMH_CONTROL_BACKLOG) < 0) {
        snprintf(errbuf, errlen, "listen(%s): %s", path, strerror(errno));
        close(fd);
        (void)unlink(path);
        return -1;
    }
    return fd;
}

static int vmh_send_raw_line(int fd, const char *s)
{
    size_t n = strlen(s);
    if (n + 2 > VMH_MAX_LOCAL_LINE)
        return -1;

    size_t cap = n + 2;
    char *tmp = malloc(cap);
    if (!tmp)
        return -1;
    memcpy(tmp, s, n);
    tmp[n] = '\n';
    int rc = vmh_write_full(fd, tmp, n + 1, VMH_LINE_SEND_TIMEOUT_MS);
    free(tmp);
    return rc;
}

static int vmh_send_error_line(int fd, const char *code)
{
    char buf[128];
    snprintf(buf, sizeof buf, "{\"error\":\"%s\"}", code ? code : "internal_error");
    return vmh_send_raw_line(fd, buf);
}


/* ------------------------------------------------------------------ */
/* Native Control Center hook (local-only ops)                         */
/* ------------------------------------------------------------------ */
/*
 * nativecc.status / nativecc.enable / nativecc.disable are answered by this
 * daemon and NEVER relayed to the host.  They are implemented by the vmhostcc
 * helper (next to the daemon, or $VMHOSTCC_PATH); when the helper is missing,
 * `status` falls back to an inline implementation so the panel still renders,
 * and enable/disable reply {"error":"nativecc_unavailable"}.
 */

static int vmh_file_executable(const char *path)
{
    return path && *path && access(path, X_OK) == 0;
}

static const char *vmh_nativecc_dir(void)
{
    const char *env = getenv("VMHOSTCC_DIR");
    if (env && *env)
        return env;
    return VMH_NATIVECC_DIR_DEFAULT;
}

static const char *vmh_nativecc_dylib(void)
{
    static char buffer[PATH_MAX];
    const char *env = getenv("VMHOSTCC_DYLIB");
    if (env && *env)
        return env;
    if (snprintf(buffer, sizeof buffer, "%s/nativecc.dylib",
                 vmh_nativecc_dir()) >= (int)sizeof buffer)
        return VMH_NATIVECC_DYLIB_DEFAULT;
    return buffer;
}

static const char *vmh_nativecc_plist_path(void)
{
    static char buffer[PATH_MAX];
    if (snprintf(buffer, sizeof buffer, "%s/%s", vmh_nativecc_dir(),
                 VMH_NATIVECC_PLIST_NAME) >= (int)sizeof buffer)
        return NULL;
    return buffer;
}

static const char *vmh_nativecc_marker_path(void)
{
    static char buffer[PATH_MAX];
    if (snprintf(buffer, sizeof buffer, "%s/%s", vmh_nativecc_dir(),
                 VMH_NATIVECC_MARKER_NAME) >= (int)sizeof buffer)
        return NULL;
    return buffer;
}

static int vmh_find_vmhostcc(char *out, size_t cap)
{
    const char *env = getenv("VMHOSTCC_PATH");
    if (env && env[0]) {
        /* An explicit override is authoritative: do not fall back to another
         * location. Tests and diagnostics rely on this to simulate a missing
         * helper on a machine where the payload installed one. */
        if (vmh_file_executable(env) && strlcpy(out, env, cap) < cap)
            return 1;
        return 0;
    }
    if (g_argv0[0]) {
        char directory[PATH_MAX];
        if (strlcpy(directory, g_argv0, sizeof directory) < sizeof directory) {
            char *slash = strrchr(directory, '/');
            if (slash) {
                *slash = '\0';
                if (snprintf(out, cap, "%s/vmhostcc", directory) < (int)cap &&
                    vmh_file_executable(out))
                    return 1;
            }
        }
    }
    if (vmh_file_executable(VMH_VMHOSTCC_DEFAULT)) {
        if (strlcpy(out, VMH_VMHOSTCC_DEFAULT, cap) < cap)
            return 1;
    }
    return 0;
}

/* Runs vmhostcc with one subcommand and captures stdout+stderr.
 * Returns the raw output (possibly empty) and the exit code. */
static char *vmh_nativecc_run_helper(const char *command, int *exit_code,
                                     char *detail, size_t detail_len)
{
    char helper[PATH_MAX];
    if (exit_code)
        *exit_code = -1;
    if (detail && detail_len)
        detail[0] = '\0';
    if (!vmh_find_vmhostcc(helper, sizeof helper))
        return NULL;

    int fds[2];
    if (pipe(fds) != 0)
        return NULL;

    pid_t pid = fork();
    if (pid < 0) {
        close(fds[0]);
        close(fds[1]);
        return NULL;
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
        char *const argv[] = { helper, (char *)command, NULL };
        execv(helper, argv);
        _exit(127);
    }

    close(fds[1]);
    size_t cap = 128 * 1024;
    char *buffer = malloc(cap);
    size_t used = 0;
    if (buffer)
        buffer[0] = '\0';

    int64_t deadline = vmh_now_ms() + VMH_VMHOSTCC_TIMEOUT_MS;
    int timed_out = 0;
    for (;;) {
        int64_t left = deadline - vmh_now_ms();
        if (left <= 0) {
            timed_out = 1;
            break;
        }
        fd_set readfds;
        FD_ZERO(&readfds);
        FD_SET(fds[0], &readfds);
        struct timeval tv;
        tv.tv_sec = (time_t)(left / 1000);
        tv.tv_usec = (suseconds_t)((left % 1000) * 1000);
        int ready = select(fds[0] + 1, &readfds, NULL, NULL, &tv);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (ready == 0)
            continue;
        char chunk[4096];
        ssize_t n = read(fds[0], chunk, sizeof chunk);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (n == 0)
            break;
        if (buffer && used + 1 < cap) {
            size_t take = (size_t)n;
            if (take > cap - 1 - used)
                take = cap - 1 - used;
            memcpy(buffer + used, chunk, take);
            used += take;
            buffer[used] = '\0';
        }
    }
    close(fds[0]);

    int status = 0;
    int64_t wait_deadline = vmh_now_ms() + 2000;
    for (;;) {
        pid_t waited = waitpid(pid, &status, WNOHANG);
        if (waited == pid)
            break;
        if (waited < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (timed_out || vmh_now_ms() >= wait_deadline) {
            kill(pid, SIGKILL);
            (void)waitpid(pid, &status, 0);
            timed_out = 1;
            break;
        }
        usleep(10 * 1000);
    }
    if (timed_out) {
        if (detail && detail_len)
            snprintf(detail, detail_len, "vmhostcc %s timed out", command);
        free(buffer);
        if (exit_code)
            *exit_code = -2;
        return NULL;
    }
    if (WIFEXITED(status)) {
        if (exit_code)
            *exit_code = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        if (exit_code)
            *exit_code = 128 + WTERMSIG(status);
    }
    return buffer;
}

/* Drops trailing whitespace/newlines; validates that the result is a single
 * JSON object line.  Returns a malloc'd copy or NULL. */
static char *vmh_nativecc_clean_reply(char *raw, const char *what)
{
    if (!raw)
        return NULL;
    size_t len = strlen(raw);
    while (len > 0 &&
           (raw[len - 1] == '\n' || raw[len - 1] == '\r' ||
            raw[len - 1] == ' ' || raw[len - 1] == '\t'))
        raw[--len] = '\0';
    /* Use the last non-empty line: vmhostcc writes one JSON line on stdout and
     * diagnostics on stderr (both are captured together). */
    char *line = raw;
    char *cursor = raw;
    while (*cursor) {
        char *newline = strchr(cursor, '\n');
        if (!newline)
            break;
        *newline = '\0';
        if (*cursor)
            line = cursor;
        cursor = newline + 1;
    }
    if (*cursor)
        line = cursor;
    if (!line || !*line)
        return NULL;
    if (!vmh_json_is_object(line, strlen(line))) {
        VMH_LOG_WARN("nativecc: vmhostcc %s produced no JSON reply", what);
        return NULL;
    }
    return strdup(line);
}

/* `csrutil status` text, for diagnostics only (the shutdown gate uses
 * csr_check, because Virtual Mac rewrites the running kernel csr_config while
 * the persistent LocalPolicy keeps csrutil reporting "enabled"). */
static const char *vmh_csrutil_state(void)
{
    static char state[16];
    strlcpy(state, "unknown", sizeof state);

    FILE *pipe = popen(VMH_CSRUTIL " status 2>/dev/null", "r");
    if (!pipe)
        return state;
    char buffer[512] = {0};
    size_t used = 0;
    while (used + 1 < sizeof buffer) {
        size_t n = fread(buffer + used, 1, sizeof buffer - 1 - used, pipe);
        if (n == 0)
            break;
        used += n;
    }
    pclose(pipe);
    buffer[used] = '\0';
    if (strstr(buffer, "status: enabled"))
        strlcpy(state, "enabled", sizeof state);
    else if (strstr(buffer, "status: disabled"))
        strlcpy(state, "disabled", sizeof state);
    return state;
}

/* Inline fallback status (used only when vmhostcc is not installed).
 *
 * `sip` is the kernel ENFORCEMENT value that dyld consults:
 *   disabled  = csr_check(CSR_ALLOW_UNRESTRICTED_FS)==0 and
 *               csr_check(CSR_ALLOW_TASK_FOR_PID)==0  (injection allowed)
 *   protected = at least one of them is restricted
 *   unknown   = csr_check unavailable
 * `csrutil` is the persistent-LocalPolicy text and is diagnostic only. */
static char *vmh_nativecc_status_inline(void)
{
    int sip = -1;
    void *handle = dlopen("/usr/lib/libSystem.B.dylib", RTLD_LAZY);
    if (handle) {
        union {
            void *ptr;
            int (*fn)(uint32_t);
        } cast;
        cast.ptr = dlsym(handle, "csr_check");
        if (cast.fn) {
            int fs_restricted = cast.fn(0x2u) != 0;
            int task_restricted = cast.fn(0x4u) != 0;
            sip = (fs_restricted || task_restricted) ? 1 : 0;
        }
        dlclose(handle);
    }

    int injected = 0;
    const char *marker = vmh_nativecc_marker_path();
    const char *plist = vmh_nativecc_plist_path();
    if (marker && plist && access(marker, F_OK) == 0 &&
        access(plist, F_OK) == 0) {
        NSString *contents = [NSString stringWithContentsOfFile:
                                  [NSString stringWithUTF8String:plist]
                                                      encoding:NSUTF8StringEncoding
                                                         error:NULL];
        NSString *dylib = [NSString stringWithUTF8String:vmh_nativecc_dylib()];
        injected = contents != nil && dylib != nil &&
                   [contents rangeOfString:dylib].location != NSNotFound;
    }

    NSString *sipString = sip > 0 ? @"protected" : (sip == 0 ? @"disabled"
                                                             : @"unknown");
    NSString *hint;
    if (sip > 0) {
        hint = @"guest SIP enforcement blocks DYLD_INSERT_LIBRARIES "
               "(csr_check(CSR_ALLOW_UNRESTRICTED_FS)!=0 or "
               "csr_check(CSR_ALLOW_TASK_FOR_PID)!=0): enable \"temporarily "
               "disable guest SIP\" in the Virtual Mac app, fully shut down and "
               "boot the VM again, then enable the injection again";
    } else if (sip < 0) {
        hint = @"cannot determine the guest SIP enforcement value "
               "(csr_check unavailable)";
    } else if (!injected) {
        hint = @"guest SIP is disabled; enable the injection to hook Control "
               "Center brightness";
    } else {
        hint = @"injection is active: ControlCenter loads the brightness hook";
    }

    NSDictionary *reply = @{
        @"sip" : sipString,
        @"csrutil" : [NSString stringWithUTF8String:vmh_csrutil_state()],
        @"injected" : @(injected ? YES : NO),
        @"dylib" : [NSString stringWithUTF8String:vmh_nativecc_dylib()],
        @"hint" : hint
    };
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:reply options:0
                                                     error:&error];
    if (!data)
        return NULL;
    NSString *text = [[NSString alloc] initWithData:data
                                           encoding:NSUTF8StringEncoding];
    return text ? strdup(text.UTF8String) : NULL;
}

/* Handles one local nativecc.* op.  Returns 0 on success (reply written). */
static int vmh_handle_nativecc_op(int fd, const char *op)
{
    pthread_mutex_lock(&g_nativecc_mutex);
    int rc = -1;

    if (strcmp(op, "nativecc.status") == 0) {
        char detail[256] = {0};
        int exit_code = -1;
        char *raw = vmh_nativecc_run_helper("status", &exit_code, detail,
                                            sizeof detail);
        char *reply = vmh_nativecc_clean_reply(raw, "status");
        free(raw);
        if (!reply) {
            VMH_LOG_DEBUG("nativecc.status: inline fallback%s%s",
                          exit_code != 0 ? " (helper error)" : "",
                          detail[0] ? detail : "");
            reply = vmh_nativecc_status_inline();
        }
        if (reply) {
            VMH_LOG_DEBUG("nativecc.status: local reply %zu bytes", strlen(reply));
            rc = vmh_send_raw_line(fd, reply);
            free(reply);
        } else {
            rc = vmh_send_error_line(fd, "nativecc_failed");
        }
        pthread_mutex_unlock(&g_nativecc_mutex);
        return rc;
    }

    if (strcmp(op, "nativecc.enable") == 0 ||
        strcmp(op, "nativecc.disable") == 0) {
        const char *command = strcmp(op, "nativecc.enable") == 0
                                  ? "enable" : "disable";
        char detail[256] = {0};
        int exit_code = -1;
        char *raw = vmh_nativecc_run_helper(command, &exit_code, detail,
                                            sizeof detail);
        char *reply = vmh_nativecc_clean_reply(raw, command);
        free(raw);
        if (reply) {
            /* vmhostcc exits 1 for a structured error such as sip_enabled; the
             * JSON reply is still authoritative and is forwarded verbatim. */
            VMH_LOG_INFO("nativecc.%s: local reply (helper exit %d)",
                         command, exit_code);
            rc = vmh_send_raw_line(fd, reply);
            free(reply);
        } else {
            char buffer[512];
            snprintf(buffer, sizeof buffer,
                     "{\"error\":\"nativecc_unavailable\",\"hint\":\"the vmhostcc "
                     "helper is not installed next to vmhostd or in "
                     "$VMHOSTCC_PATH; reinstall the guest tools payload%s%s\"}",
                     detail[0] ? ": " : "",
                     detail[0] ? detail : "");
            rc = vmh_send_raw_line(fd, buffer);
        }
        pthread_mutex_unlock(&g_nativecc_mutex);
        return rc;
    }

    pthread_mutex_unlock(&g_nativecc_mutex);
    return vmh_send_error_line(fd, "nativecc_unknown_op");
}

/*
 * Silent host-clipboard poll for the automatic clipboard sync in the
 * menu-bar panel.
 *
 * This polls changeCount only.  iOS 14+ shows a "Pasted from <app>" banner
 * every time an app reads the pasteboard *contents*, and the panel polls about
 * twice a second, so relaying clipboard.get here made the banner pop up
 * continuously even when nothing had changed.  clipboard.info reads only
 * changeCount (metadata, no banner); the panel calls clipboard.get exactly
 * once when that number actually changes.
 *
 * Like the old poll it is quiet (no per-request debug log line).
 */
static int vmh_handle_clipboard_sync_poll(int fd)
{
    static const char request[] = "{\"op\":\"clipboard.info\"}";
    char *reply = NULL;
    const char *err = NULL;

    if (vmh_host_transact(request, sizeof request - 1, &reply, &err) < 0)
        return vmh_send_error_line(fd, err);

    if (strstr(reply, "\"error\"") != NULL)
        VMH_LOG_WARN("clipboard-sync: host clipboard.info error: %.200s", reply);

    int rc = vmh_send_raw_line(fd, reply);
    free(reply);
    return rc;
}

static int vmh_handle_control_line(int fd, const char *line, size_t len)
{
    if (len > VMH_MAX_JSON)
        return vmh_send_error_line(fd, "request_too_large");

    if (!vmh_json_is_object(line, len)) {
        VMH_LOG_DEBUG("control: rejected malformed JSON request (%zu bytes)", len);
        return vmh_send_error_line(fd, "bad_json");
    }

    char op[64];
    vmh_extract_op(line, len, op, sizeof op);

    /* Local-only ops: answered by this daemon, never relayed to the host. */
    if (op[0] && strncmp(op, "nativecc.", 9) == 0) {
        VMH_LOG_DEBUG("control: local op=%s bytes=%zu", op, len);
        return vmh_handle_nativecc_op(fd, op);
    }

    /* Automatic clipboard sync (polled by the menu-bar panel): same relay as
     * clipboard.get, but quiet so the poll does not flood the log. */
    if (op[0] && strcmp(op, "clipboard.sync.poll") == 0) {
        VMH_LOG_DEBUG("control: local clipboard poll bytes=%zu", len);
        return vmh_handle_clipboard_sync_poll(fd);
    }

    VMH_LOG_DEBUG("control: relay op=%s bytes=%zu", op[0] ? op : "?", len);

    char *reply = NULL;
    const char *err = NULL;
    if (vmh_host_transact(line, len, &reply, &err) < 0) {
        VMH_LOG_DEBUG("control: op=%s failed: %s", op[0] ? op : "?", err ? err : "unknown");
        return vmh_send_error_line(fd, err);
    }

    if (strstr(reply, "\"error\"") != NULL)
        VMH_LOG_WARN("control: op=%s host error reply: %.240s",
                     op[0] ? op : "?", reply);
    /* Power switches: log the full (short) reply so the per-API attempts the
     * host made can be read back without another round trip. */
    if (op[0] && (strcmp(op, "wifi.setPower") == 0 ||
                  strcmp(op, "bluetooth.setPower") == 0 ||
                  strcmp(op, "bluetooth.set") == 0))
        VMH_LOG_INFO("control: op=%s reply: %.360s", op, reply);
    VMH_LOG_DEBUG("control: relay reply %zu bytes", strlen(reply));
    int rc = vmh_send_raw_line(fd, reply);
    free(reply);
    return rc;
}

static void vmh_client_count_inc(void)
{
    pthread_mutex_lock(&g_clients_mutex);
    g_control_clients++;
    pthread_mutex_unlock(&g_clients_mutex);
}

static void vmh_client_count_dec(void)
{
    pthread_mutex_lock(&g_clients_mutex);
    if (g_control_clients > 0)
        g_control_clients--;
    pthread_mutex_unlock(&g_clients_mutex);
}

static int vmh_client_count(void)
{
    pthread_mutex_lock(&g_clients_mutex);
    int n = g_control_clients;
    pthread_mutex_unlock(&g_clients_mutex);
    return n;
}

static void *vmh_control_client_thread(void *arg)
{
    int fd = (int)(intptr_t)arg;
    char *line = malloc(VMH_MAX_LOCAL_LINE + 1);
    size_t line_len = 0;
    int loop = 1;

    if (!line) {
        VMH_LOG_ERR("control: out of memory for client buffer");
        close(fd);
        vmh_client_count_dec();
        return NULL;
    }

    while (loop) {
        char chunk[4096];
        ssize_t n = recv(fd, chunk, sizeof chunk, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (n == 0)
            break;

        char *p = chunk;
        size_t left = (size_t)n;
        while (left > 0 && loop) {
            char *nl = memchr(p, '\n', left);
            size_t take = nl ? (size_t)(nl - p) : left;

            if (line_len + take > VMH_MAX_LOCAL_LINE) {
                (void)vmh_send_error_line(fd, "line_too_long");
                loop = 0;
                break;
            }
            memcpy(line + line_len, p, take);
            line_len += take;

            if (!nl)
                break;

            if (line_len > 0) {
                if (line[line_len - 1] == '\r')
                    line_len--;
                if (line_len > 0) {
                    @autoreleasepool {
                        if (vmh_handle_control_line(fd, line, line_len) < 0)
                            loop = 0;
                    }
                }
            }
            line_len = 0;
            p = nl + 1;
            left -= take + 1;
        }
    }

    free(line);
    close(fd);
    vmh_client_count_dec();
    return NULL;
}

static void *vmh_control_accept_thread(void *arg)
{
    int lfd = (int)(intptr_t)arg;

    @autoreleasepool {
        for (;;) {
            if (g_stop || g_listen_stopping)
                break;

            int c = accept(lfd, NULL, NULL);
            if (c < 0) {
                if (errno == EINTR)
                    continue;
                if (g_stop || g_listen_stopping)
                    break;
                if (errno == EBADF || errno == EINVAL || errno == ENOTSOCK)
                    break;
                VMH_LOG_ERR("control: accept failed: %s", strerror(errno));
                usleep(200 * 1000);
                continue;
            }

            vmh_set_nosigpipe(c);
            vmh_set_io_timeout(c, VMH_CLIENT_IDLE_TIMEOUT_MS);

            if (vmh_client_count() >= VMH_MAX_CONTROL_CLIENTS) {
                (void)vmh_send_error_line(c, "busy");
                close(c);
                continue;
            }

            vmh_client_count_inc();
            pthread_t th;
            int rc = pthread_create(&th, NULL, vmh_control_client_thread,
                                    (void *)(intptr_t)c);
            if (rc != 0) {
                vmh_client_count_dec();
                VMH_LOG_ERR("control: pthread_create failed: %s", strerror(rc));
                close(c);
                continue;
            }
            pthread_detach(th);
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------ */
/* vsock listener                                                      */
/* ------------------------------------------------------------------ */

static int vmh_vsock_listen(uint32_t port, char *errbuf, size_t errlen)
{
    int fd = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (fd < 0) {
        snprintf(errbuf, errlen, "socket(AF_VSOCK): %s", strerror(errno));
        return -1;
    }
    vmh_set_nosigpipe(fd);

    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);

    struct sockaddr_vm addr;
    memset(&addr, 0, sizeof addr);
    addr.svm_len = (uint8_t)sizeof addr;
    addr.svm_family = AF_VSOCK;
    addr.svm_port = port;
    addr.svm_cid = VMADDR_CID_ANY;

    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) < 0) {
        snprintf(errbuf, errlen, "vsock bind(port %u, cid any): %s", port, strerror(errno));
        close(fd);
        return -1;
    }
    if (listen(fd, VMH_LISTEN_BACKLOG) < 0) {
        snprintf(errbuf, errlen, "vsock listen: %s", strerror(errno));
        close(fd);
        return -1;
    }
    return fd;
}

static void *vmh_vsock_accept_thread(void *arg)
{
    int lfd = (int)(intptr_t)arg;

    @autoreleasepool {
        for (;;) {
            if (g_stop)
                break;

            int c = accept(lfd, NULL, NULL);
            if (c < 0) {
                if (errno == EINTR)
                    continue;
                if (g_stop || g_listen_stopping)
                    break;
                if (errno == EBADF || errno == EINVAL || errno == ENOTSOCK)
                    break;
                VMH_LOG_ERR("vsock: accept failed: %s", strerror(errno));
                usleep(200 * 1000);
                continue;
            }

            vmh_set_nosigpipe(c);
            char errbuf[256] = {0};
            if (vmh_handshake_server(c, g_host_timeout_ms, errbuf, sizeof errbuf) < 0) {
                VMH_LOG_WARN("vsock: rejected connection during handshake: %s", errbuf);
                close(c);
                continue;   /* keep listening for the next host connection */
            }

            vmh_host_install(c);
            VMH_LOG_INFO("vsock: host connected on port %u", g_vsock_port);
            if (g_probe_on_connect && !g_probe_dispatched) {
                g_probe_dispatched = 1;
                pthread_t probe;
                if (pthread_create(&probe, NULL, vmh_op_probe_thread,
                                   NULL) == 0)
                    pthread_detach(probe);
                else
                    VMH_LOG_WARN("op-probe: could not spawn probe thread");
            }
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------ */
/* Single instance guard                                               */
/* ------------------------------------------------------------------ */

static int vmh_pidfile_acquire(const char *path, char *errbuf, size_t errlen)
{
    int fd = open(path, O_RDWR | O_CREAT, 0644);
    if (fd < 0) {
        snprintf(errbuf, errlen, "cannot open pidfile %s: %s", path, strerror(errno));
        return -1;
    }

    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        char pidbuf[64] = {0};
        ssize_t n = pread(fd, pidbuf, sizeof pidbuf - 1, 0);
        while (n > 0 && (pidbuf[n - 1] == '\n' || pidbuf[n - 1] == '\r' ||
                         pidbuf[n - 1] == ' '))
            pidbuf[--n] = '\0';
        snprintf(errbuf, errlen,
                 "another vmhostd instance appears to be running%s%s (pidfile %s)",
                 (n > 0) ? " with pid " : "", (n > 0) ? pidbuf : "", path);
        close(fd);
        return -1;
    }

    if (ftruncate(fd, 0) < 0) {
        snprintf(errbuf, errlen, "cannot truncate pidfile %s: %s", path, strerror(errno));
        close(fd);
        return -1;
    }
    char buf[32];
    int n = snprintf(buf, sizeof buf, "%ld\n", (long)getpid());
    if (pwrite(fd, buf, (size_t)n, 0) != n) {
        snprintf(errbuf, errlen, "cannot write pidfile %s: %s", path, strerror(errno));
        close(fd);
        return -1;
    }

    g_pidfile_fd = fd;
    return 0;
}

/* ------------------------------------------------------------------ */
/* Signals                                                             */
/* ------------------------------------------------------------------ */

static void vmh_signal_handler(int sig)
{
    (void)sig;
    g_stop = 1;
    if (g_listen_fd >= 0)
        (void)shutdown(g_listen_fd, SHUT_RDWR);
    if (g_vsock_listen_fd >= 0)
        (void)shutdown(g_vsock_listen_fd, SHUT_RDWR);
}

static void vmh_install_signals(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = vmh_signal_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;            /* no SA_RESTART: we want accept/nanosleep EINTR */
    (void)sigaction(SIGINT, &sa, NULL);
    (void)sigaction(SIGTERM, &sa, NULL);
    (void)signal(SIGHUP, SIG_IGN);
    (void)signal(SIGPIPE, SIG_IGN);
}

/* ------------------------------------------------------------------ */
/* Runtime path fallbacks (non-root testing support)                   */
/* ------------------------------------------------------------------ */

static void vmh_apply_runtime_path_fallbacks(void)
{
    if (!g_socket_path_explicit && access("/var/run", W_OK | X_OK) != 0) {
        strlcpy(g_control_path, VMH_FALLBACK_CONTROL_SOCKET, sizeof g_control_path);
        VMH_LOG_WARN("control socket path /var/run is not writable (euid %ld); "
                     "falling back to %s", (long)geteuid(), g_control_path);
    }
    if (!g_pidfile_path_explicit && access("/var/run", W_OK | X_OK) != 0) {
        strlcpy(g_pidfile_path, VMH_FALLBACK_PIDFILE, sizeof g_pidfile_path);
        VMH_LOG_WARN("pidfile path /var/run is not writable (euid %ld); "
                     "falling back to %s", (long)geteuid(), g_pidfile_path);
    }
}

/* ================================================================== */
/* Self-test                                                          */
/* ================================================================== */

#define T_CHECK(cond, ...)                                                  \
    do {                                                                    \
        if (cond) {                                                         \
            printf("PASS: "); printf(__VA_ARGS__); printf("\n");            \
        } else {                                                            \
            printf("FAIL: "); printf(__VA_ARGS__); printf("\n");            \
            g_self_test_failures++;                                         \
        }                                                                   \
    } while (0)

/* Mock host that speaks the fixed wire protocol over an arbitrary fd. */
typedef struct {
    pthread_mutex_t lock;
    int fd;
    int mode;
    int frames;
    int handshake_ok;
    int error;
    char err[256];
} vmh_mock_host;

enum {
    VMH_MOCK_NORMAL = 0,        /* echo each request JSON back as the reply */
    VMH_MOCK_CLOSE_ON_OP,       /* echo, but close on {"op":"__test_close"} */
    VMH_MOCK_BAD_LEN,           /* reply with an invalid 0-length response */
    VMH_MOCK_BAD_JSON,          /* reply with a valid length but junk body */
    VMH_MOCK_HANDSHAKE_ONLY,    /* perfect handshake, then close */
    VMH_MOCK_BAD_HANDSHAKE      /* send a wrong 8-byte handshake, then close */
};

static void vmh_mock_fail(vmh_mock_host *m, const char *fmt, ...)
{
    va_list ap;
    pthread_mutex_lock(&m->lock);
    m->error = 1;
    va_start(ap, fmt);
    vsnprintf(m->err, sizeof m->err, fmt, ap);
    va_end(ap);
    pthread_mutex_unlock(&m->lock);
}

static void vmh_mock_note_frame(vmh_mock_host *m)
{
    pthread_mutex_lock(&m->lock);
    m->frames++;
    pthread_mutex_unlock(&m->lock);
}

static int vmh_mock_frames(vmh_mock_host *m)
{
    pthread_mutex_lock(&m->lock);
    int n = m->frames;
    pthread_mutex_unlock(&m->lock);
    return n;
}

static int vmh_mock_handshake_ok(vmh_mock_host *m)
{
    pthread_mutex_lock(&m->lock);
    int n = m->handshake_ok;
    pthread_mutex_unlock(&m->lock);
    return n;
}

static void *vmh_mock_host_thread(void *arg)
{
    vmh_mock_host *m = (vmh_mock_host *)arg;
    static const uint8_t hs[VMH_HANDSHAKE_LEN] = {
        0x56, 0x4D, 0x48, 0x42, 0x01, 0x00, 0x00, 0x00
    };

    @autoreleasepool {
        if (m->mode == VMH_MOCK_BAD_HANDSHAKE) {
            uint8_t bad[VMH_HANDSHAKE_LEN] = {'B', 'A', 'D', '!', 0x01, 0, 0, 0};
            (void)vmh_write_full(m->fd, bad, sizeof bad, 5000);
            close(m->fd);
            m->fd = -1;
            return NULL;
        }

        /* The host app initiates the handshake: it sends "VMHB" v1 first and
         * then expects the daemon to echo the same 8 bytes back. */
        if (vmh_write_full(m->fd, hs, sizeof hs, 5000) < 0) {
            vmh_mock_fail(m, "mock host: cannot send handshake: %s", strerror(errno));
            close(m->fd);
            m->fd = -1;
            return NULL;
        }
        uint8_t in[VMH_HANDSHAKE_LEN];
        ssize_t n = vmh_read_full(m->fd, in, sizeof in, 5000);
        if (n != (ssize_t)sizeof in || memcmp(in, hs, sizeof hs) != 0) {
            vmh_mock_fail(m, "mock host: daemon handshake echo missing/invalid (read %zd bytes)", n);
            close(m->fd);
            m->fd = -1;
            return NULL;
        }
        pthread_mutex_lock(&m->lock);
        m->handshake_ok = 1;
        pthread_mutex_unlock(&m->lock);

        if (m->mode == VMH_MOCK_HANDSHAKE_ONLY) {
            close(m->fd);
            m->fd = -1;
            return NULL;
        }

        for (;;) {
            uint8_t hdr[5];
            n = vmh_read_full(m->fd, hdr, sizeof hdr, 5000);
            if (n < 0) {
                if (errno == ETIMEDOUT)
                    continue;
                vmh_mock_fail(m, "mock host: read of request header failed: %s", strerror(errno));
                break;
            }
            if (n == 0)
                break;      /* daemon closed the connection */
            if (n != 5) {
                vmh_mock_fail(m, "mock host: short request header (%zd/5 bytes)", n);
                break;
            }
            if (hdr[0] != 0x4A) {
                vmh_mock_fail(m, "mock host: bad request magic 0x%02X", hdr[0]);
                break;
            }

            uint32_t be_len;
            memcpy(&be_len, hdr + 1, 4);
            uint32_t len = ntohl(be_len);
            if (len < 1 || len > VMH_MAX_JSON) {
                vmh_mock_fail(m, "mock host: bad request length %u", len);
                break;
            }

            char *json = malloc((size_t)len + 1);
            if (!json) {
                vmh_mock_fail(m, "mock host: out of memory");
                break;
            }
            n = vmh_read_full(m->fd, json, len, 5000);
            if (n != (ssize_t)len) {
                free(json);
                vmh_mock_fail(m, "mock host: short request body (%zd/%u bytes)", n, len);
                break;
            }
            json[len] = '\0';
            vmh_mock_note_frame(m);

            if (!vmh_json_valid(json, len)) {
                vmh_mock_fail(m, "mock host: request is not valid JSON: %.80s", json);
                free(json);
                break;
            }

            NSData *data = [NSData dataWithBytes:json length:len];
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            NSString *op = nil;
            if ([obj isKindOfClass:[NSDictionary class]])
                op = [(NSDictionary *)obj objectForKey:@"op"];

            BOOL special = [op isEqualToString:@"__test_close"] ||
                           [op isEqualToString:@"__test_timeout"];

            if (special && [op isEqualToString:@"__test_close"]) {
                free(json);
                close(m->fd);
                m->fd = -1;
                return NULL;
            }
            if (special && [op isEqualToString:@"__test_timeout"]) {
                free(json);
                usleep(1500 * 1000);        /* never reply in time */
                close(m->fd);
                m->fd = -1;
                return NULL;
            }
            if (m->mode == VMH_MOCK_BAD_LEN) {
                uint8_t zero[4] = {0, 0, 0, 0};
                (void)vmh_write_full(m->fd, zero, sizeof zero, 5000);
                free(json);
                close(m->fd);
                m->fd = -1;
                return NULL;
            }
            if (m->mode == VMH_MOCK_BAD_JSON) {
                static const char junk[] = "notjs";
                uint32_t jlen = (uint32_t)strlen(junk);
                uint32_t be_jlen = htonl(jlen);
                uint8_t frame[4 + sizeof junk];
                memcpy(frame, &be_jlen, 4);
                memcpy(frame + 4, junk, jlen);
                (void)vmh_write_full(m->fd, frame, 4 + jlen, 5000);
                free(json);
                close(m->fd);
                m->fd = -1;
                return NULL;
            }

            /* Default: echo the request JSON back verbatim. */
            uint32_t be_rlen = htonl(len);
            uint8_t *frame = malloc(4 + (size_t)len);
            if (!frame) {
                free(json);
                vmh_mock_fail(m, "mock host: out of memory for reply");
                break;
            }
            memcpy(frame, &be_rlen, 4);
            memcpy(frame + 4, json, len);
            free(json);
            if (vmh_write_full(m->fd, frame, 4 + (size_t)len, 5000) < 0) {
                free(frame);
                vmh_mock_fail(m, "mock host: write of reply failed: %s", strerror(errno));
                break;
            }
            free(frame);
        }

        close(m->fd);
        m->fd = -1;
    }
    return NULL;
}

typedef struct {
    vmh_mock_host mock;
    pthread_t thread;
    int active;
} vmh_mock_session;

typedef struct {
    int frames;
    int error;
    int handshake_ok;
    char err[256];
} vmh_mock_stats;

static int vmh_mock_session_start(vmh_mock_session *s, int mode)
{
    int sv[2];

    memset(s, 0, sizeof *s);
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0)
        return -1;

    vmh_set_nosigpipe(sv[0]);
    vmh_set_nosigpipe(sv[1]);
    pthread_mutex_init(&s->mock.lock, NULL);
    s->mock.fd = sv[1];
    s->mock.mode = mode;

    if (pthread_create(&s->thread, NULL, vmh_mock_host_thread, &s->mock) != 0) {
        close(sv[0]);
        close(sv[1]);
        return -1;
    }

    char errbuf[256] = {0};
    if (vmh_handshake_server(sv[0], 3000, errbuf, sizeof errbuf) != 0) {
        VMH_LOG_ERR("self-test: mock-host handshake failed: %s", errbuf);
        close(sv[0]);
        pthread_join(s->thread, NULL);
        pthread_mutex_destroy(&s->mock.lock);
        return -1;
    }

    vmh_host_install(sv[0]);
    s->active = 1;
    return 0;
}

static vmh_mock_stats vmh_mock_session_finish(vmh_mock_session *s)
{
    vmh_mock_stats st;
    memset(&st, 0, sizeof st);
    if (!s->active)
        return st;

    pthread_join(s->thread, NULL);
    st.frames = s->mock.frames;
    st.error = s->mock.error;
    st.handshake_ok = s->mock.handshake_ok;
    strlcpy(st.err, s->mock.err, sizeof st.err);
    pthread_mutex_destroy(&s->mock.lock);
    s->active = 0;
    return st;
}

/* ---- self-test local client helpers ---- */

static int vmh_test_connect(const char *sockpath)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;

    struct sockaddr_un sun;
    memset(&sun, 0, sizeof sun);
    sun.sun_family = AF_UNIX;
    if (strlcpy(sun.sun_path, sockpath, sizeof sun.sun_path) >= sizeof sun.sun_path) {
        close(fd);
        return -1;
    }
    struct timeval tv;
    tv.tv_sec = 15;
    tv.tv_usec = 0;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    vmh_set_nosigpipe(fd);

    if (connect(fd, (struct sockaddr *)&sun, sizeof sun) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int vmh_test_write_line(int fd, const char *req)
{
    if (vmh_write_full(fd, req, strlen(req), 5000) < 0)
        return -1;
    return vmh_write_full(fd, "\n", 1, 5000);
}

static char *vmh_test_read_line(int fd)
{
    char *buf = malloc(VMH_MAX_LOCAL_LINE + 2);
    if (!buf)
        return NULL;

    size_t off = 0;
    int done = 0;
    while (!done && off < VMH_MAX_LOCAL_LINE + 1) {
        char tmp[4096];
        ssize_t n = recv(fd, tmp, sizeof tmp, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (n == 0)
            break;
        size_t take = (size_t)n;
        if (off + take > VMH_MAX_LOCAL_LINE + 1)
            take = VMH_MAX_LOCAL_LINE + 1 - off;
        memcpy(buf + off, tmp, take);
        off += take;
        if (memchr(tmp, '\n', take))
            done = 1;
    }
    buf[off] = '\0';
    if (off > 0 && buf[off - 1] == '\n')
        buf[--off] = '\0';
    if (off > 0 && buf[off - 1] == '\r')
        buf[--off] = '\0';
    return buf;
}

static char *vmh_test_cli_request(const char *sockpath, const char *req)
{
    int fd = vmh_test_connect(sockpath);
    if (fd < 0)
        return NULL;

    char *out = NULL;
    if (vmh_test_write_line(fd, req) == 0)
        out = vmh_test_read_line(fd);
    close(fd);
    return out;
}

typedef struct {
    const char *sockpath;
    char request[96];
    char *reply;
} vmh_concurrent_arg;

static void *vmh_concurrent_client(void *arg)
{
    vmh_concurrent_arg *a = (vmh_concurrent_arg *)arg;
    a->reply = vmh_test_cli_request(a->sockpath, a->request);
    return NULL;
}

static char *vmh_make_sized_json(size_t total)
{
    static const char prefix[] = "{\"op\":\"clipboard.set\",\"text\":\"";
    static const char suffix[] = "\"}";
    size_t plen = sizeof prefix - 1;
    size_t slen = sizeof suffix - 1;

    if (total < plen + slen + 1)
        return NULL;

    char *buf = malloc(total + 1);
    if (!buf)
        return NULL;
    memcpy(buf, prefix, plen);
    memset(buf + plen, 'x', total - plen - slen);
    memcpy(buf + total - slen, suffix, slen);
    buf[total] = '\0';
    return buf;
}

/* ---- handshake tests ---- */

static void vmh_test_handshake(void)
{
    printf("\n[handshake]\n");

    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        T_CHECK(0, "handshake: socketpair failed: %s", strerror(errno));
        return;
    }
    vmh_set_nosigpipe(sv[0]);
    vmh_set_nosigpipe(sv[1]);

    vmh_mock_host m;
    memset(&m, 0, sizeof m);
    pthread_mutex_init(&m.lock, NULL);
    m.fd = sv[1];
    m.mode = VMH_MOCK_HANDSHAKE_ONLY;

    pthread_t th;
    if (pthread_create(&th, NULL, vmh_mock_host_thread, &m) != 0) {
        T_CHECK(0, "handshake: cannot start mock host thread");
        close(sv[0]);
        close(sv[1]);
        pthread_mutex_destroy(&m.lock);
        return;
    }

    char errbuf[256] = {0};
    int rc = vmh_handshake_server(sv[0], 3000, errbuf, sizeof errbuf);
    close(sv[0]);
    pthread_join(th, NULL);

    T_CHECK(rc == 0 && vmh_mock_handshake_ok(&m),
            "handshake: host sends VMHB v1, daemon echoes it back");
    if (rc != 0)
        printf("      handshake error: %s\n", errbuf);
    pthread_mutex_destroy(&m.lock);

    /* handshake rejection */
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        T_CHECK(0, "handshake rejection: socketpair failed: %s", strerror(errno));
        return;
    }
    vmh_set_nosigpipe(sv[0]);
    vmh_set_nosigpipe(sv[1]);

    vmh_mock_host bad;
    memset(&bad, 0, sizeof bad);
    pthread_mutex_init(&bad.lock, NULL);
    bad.fd = sv[1];
    bad.mode = VMH_MOCK_BAD_HANDSHAKE;

    pthread_t bad_th;
    if (pthread_create(&bad_th, NULL, vmh_mock_host_thread, &bad) != 0) {
        T_CHECK(0, "handshake rejection: cannot start mock host thread");
        close(sv[0]);
        close(sv[1]);
        pthread_mutex_destroy(&bad.lock);
        return;
    }

    char errbuf2[256] = {0};
    rc = vmh_handshake_server(sv[0], 3000, errbuf2, sizeof errbuf2);
    close(sv[0]);
    pthread_join(bad_th, NULL);
    pthread_mutex_destroy(&bad.lock);

    T_CHECK(rc != 0, "handshake: wrong magic/version is rejected");
}

/* ---- real AF_VSOCK loopback smoke test (best effort, SKIP if unavailable) ---- */

static void vmh_test_vsock_loopback(void)
{
    printf("\n[AF_VSOCK loopback smoke test]\n");

#ifdef IOCTL_VM_SOCKETS_GET_LOCAL_CID
    int probe = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (probe < 0) {
        printf("SKIP: AF_VSOCK loopback: socket(AF_VSOCK): %s\n", strerror(errno));
        return;
    }
    uint32_t cid = 0;
    if (ioctl(probe, IOCTL_VM_SOCKETS_GET_LOCAL_CID, &cid) < 0 || cid == 0) {
        printf("SKIP: AF_VSOCK loopback: cannot query local cid: %s\n", strerror(errno));
        close(probe);
        return;
    }
    close(probe);

    int lfd = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (lfd < 0) {
        printf("SKIP: AF_VSOCK loopback: socket(AF_VSOCK): %s\n", strerror(errno));
        return;
    }
    vmh_set_nosigpipe(lfd);

    struct sockaddr_vm addr;
    memset(&addr, 0, sizeof addr);
    addr.svm_len = (uint8_t)sizeof addr;
    addr.svm_family = AF_VSOCK;
    addr.svm_port = VMADDR_PORT_ANY;
    addr.svm_cid = VMADDR_CID_ANY;
    if (bind(lfd, (struct sockaddr *)&addr, sizeof addr) < 0 ||
        listen(lfd, VMH_LISTEN_BACKLOG) < 0) {
        printf("SKIP: AF_VSOCK loopback: bind/listen failed: %s\n", strerror(errno));
        close(lfd);
        return;
    }

    struct sockaddr_vm bound;
    socklen_t bound_len = sizeof bound;
    memset(&bound, 0, sizeof bound);
    if (getsockname(lfd, (struct sockaddr *)&bound, &bound_len) < 0) {
        printf("SKIP: AF_VSOCK loopback: getsockname failed: %s\n", strerror(errno));
        close(lfd);
        return;
    }

    int cfd = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (cfd < 0) {
        printf("SKIP: AF_VSOCK loopback: client socket failed: %s\n", strerror(errno));
        close(lfd);
        return;
    }
    vmh_set_nosigpipe(cfd);

    struct sockaddr_vm peer;
    memset(&peer, 0, sizeof peer);
    peer.svm_len = (uint8_t)sizeof peer;
    peer.svm_family = AF_VSOCK;
    peer.svm_port = bound.svm_port;
    peer.svm_cid = cid;
    if (connect(cfd, (struct sockaddr *)&peer, sizeof peer) != 0) {
        printf("SKIP: AF_VSOCK loopback: connect(cid %u, port %u) failed: %s\n",
               cid, bound.svm_port, strerror(errno));
        close(cfd);
        close(lfd);
        return;
    }

    int afd = accept(lfd, NULL, NULL);
    if (afd < 0) {
        T_CHECK(0, "AF_VSOCK loopback: accept after successful connect failed: %s",
                strerror(errno));
        close(cfd);
        close(lfd);
        return;
    }
    vmh_set_nosigpipe(afd);

    vmh_mock_session s;
    memset(&s, 0, sizeof s);
    pthread_mutex_init(&s.mock.lock, NULL);
    s.mock.fd = cfd;
    s.mock.mode = VMH_MOCK_CLOSE_ON_OP;
    if (pthread_create(&s.thread, NULL, vmh_mock_host_thread, &s.mock) != 0) {
        T_CHECK(0, "AF_VSOCK loopback: cannot start mock host thread");
        close(afd);
        close(cfd);
        close(lfd);
        pthread_mutex_destroy(&s.mock.lock);
        return;
    }

    char errbuf[256] = {0};
    int rc = vmh_handshake_server(afd, 3000, errbuf, sizeof errbuf);
    T_CHECK(rc == 0, "AF_VSOCK loopback: handshake over real vsock");
    if (rc != 0)
        printf("      handshake error: %s\n", errbuf);

    if (rc == 0) {
        vmh_host_install(afd);
        char *reply = NULL;
        const char *err = NULL;
        int trc = vmh_host_transact("{\"op\":\"ping\"}", strlen("{\"op\":\"ping\"}"),
                                    &reply, &err);
        T_CHECK(trc == 0 && reply && strcmp(reply, "{\"op\":\"ping\"}") == 0,
                "AF_VSOCK loopback: request 0x4A frame + response frame round-trip");
        if (trc != 0)
            printf("      transact error: %s\n", err ? err : "unknown");
        free(reply);

        /* ask the mock host to drop the connection */
        reply = NULL;
        err = NULL;
        trc = vmh_host_transact("{\"op\":\"__test_close\"}",
                                strlen("{\"op\":\"__test_close\"}"), &reply, &err);
        T_CHECK(trc != 0 && err && strcmp(err, "host_unavailable") == 0,
                "AF_VSOCK loopback: host disconnect surfaces as host_unavailable");
        free(reply);
    } else {
        close(afd);
    }

    pthread_join(s.thread, NULL);
    T_CHECK(!vmh_host_present(), "AF_VSOCK loopback: host state cleared after disconnect");
    pthread_mutex_destroy(&s.mock.lock);
    close(lfd);

    (void)cid;
#else
    printf("SKIP: AF_VSOCK loopback: sys/vsock.h does not export IOCTL_VM_SOCKETS_GET_LOCAL_CID\n");
#endif
}

/* ---- self-test driver ---- */

static int vmh_run_self_test(void)
{
    g_log_to_file = 0;
    g_log_fd = -1;
    /* No vmhostcc is installed next to the test build; force the inline
     * nativecc.status fallback so the self-test is independent of the helper. */
    (void)setenv("VMHOSTCC_PATH", "/nonexistent/vmhostcc-selftest", 1);

    printf("vmhostd self-test (version %s)\n", VMH_VERSION);
    printf("Simulates: host handshake, 0x4A request framing, host responses,\n");
    printf("unix control socket relaying, disconnect/reconnect and timeouts.\n");

    vmh_test_handshake();

    char tmpl[] = "/tmp/vmhostd-selftest.XXXXXX";
    char *dir = mkdtemp(tmpl);
    if (!dir) {
        printf("FAIL: mkdtemp: %s\n", strerror(errno));
        return 1;
    }

    char sockpath[PATH_MAX];
    snprintf(sockpath, sizeof sockpath, "%s/control.sock", dir);

    char errbuf[512] = {0};
    int lfd = vmh_unix_listen(sockpath, errbuf, sizeof errbuf);
    if (lfd < 0) {
        printf("FAIL: control socket listener: %s\n", errbuf);
        rmdir(dir);
        return 1;
    }
    g_listen_fd = lfd;

    struct stat st;
    mode_t expected_mode = (geteuid() == 0) ? 0660 : 0666;
    if (stat(sockpath, &st) == 0)
        T_CHECK((st.st_mode & 0777) == expected_mode,
                "control socket created with mode %04o (euid %ld)",
                (unsigned)expected_mode, (long)geteuid());

    pthread_t ctl_thread;
    if (pthread_create(&ctl_thread, NULL, vmh_control_accept_thread,
                       (void *)(intptr_t)lfd) != 0) {
        printf("FAIL: cannot start control accept thread\n");
        close(lfd);
        g_listen_fd = -1;
        unlink(sockpath);
        rmdir(dir);
        return 1;
    }

    /* --- no host connected --- */
    printf("\n[no host connected]\n");
    char *r = vmh_test_cli_request(sockpath, "{\"op\":\"ping\"}");
    T_CHECK(r && strcmp(r, "{\"error\":\"host_unavailable\"}") == 0,
            "no host: reply is exactly {\"error\":\"host_unavailable\"}");
    free(r);

    /* --- local nativecc.* ops (never relayed) --- */
    printf("\n[nativecc local ops]\n");
    r = vmh_test_cli_request(sockpath, "{\"op\":\"nativecc.status\"}");
    T_CHECK(r && strstr(r, "\"sip\"") != NULL &&
            strstr(r, "\"csrutil\"") != NULL &&
            strstr(r, "\"injected\"") != NULL &&
            strstr(r, "\"dylib\"") != NULL &&
            strstr(r, "\"hint\"") != NULL,
            "nativecc.status: inline fallback returns the 5-field JSON shape");
    T_CHECK(r && strstr(r, "host_unavailable") == NULL,
            "nativecc.status: answered locally even with no host");
    free(r);

    r = vmh_test_cli_request(sockpath, "{\"op\":\"nativecc.enable\"}");
    T_CHECK(r && strstr(r, "\"error\"") != NULL &&
            strstr(r, "host_unavailable") == NULL,
            "nativecc.enable: missing vmhostcc -> structured local error");
    free(r);

    r = vmh_test_cli_request(sockpath, "{\"op\":\"nativecc.disable\"}");
    T_CHECK(r && strstr(r, "\"error\"") != NULL &&
            strstr(r, "host_unavailable") == NULL,
            "nativecc.disable: missing vmhostcc -> structured local error");
    free(r);

    r = vmh_test_cli_request(sockpath, "{\"op\":\"nativecc.bogus\"}");
    T_CHECK(r && strcmp(r, "{\"error\":\"nativecc_unknown_op\"}") == 0,
            "nativecc.*: unknown local op is rejected locally");
    free(r);

    /* --- normal relay session --- */
    printf("\n[relay, local validation, concurrency]\n");
    vmh_mock_session s;
    int ok = (vmh_mock_session_start(&s, VMH_MOCK_CLOSE_ON_OP) == 0);
    T_CHECK(ok, "mock host: handshake + connection install");
    if (ok) {
        r = vmh_test_cli_request(sockpath, "{\"op\":\"ping\"}");
        T_CHECK(r && strcmp(r, "{\"op\":\"ping\"}") == 0,
                "relay: ping forwarded to host and reply returned verbatim");
        free(r);

        r = vmh_test_cli_request(sockpath, "{\"op\":\"brightness.set\",\"value\":0.5}");
        T_CHECK(r && strcmp(r, "{\"op\":\"brightness.set\",\"value\":0.5}") == 0,
                "relay: JSON body passes through verbatim");
        free(r);

        int nb_frames = vmh_mock_frames(&s.mock);
        r = vmh_test_cli_request(sockpath, "{\"op\":\"nativecc.status\"}");
        T_CHECK(r && strstr(r, "\"sip\"") != NULL,
                "nativecc.status: works while a host is connected");
        T_CHECK(vmh_mock_frames(&s.mock) == nb_frames,
                "nativecc.status: never forwarded to the host");
        free(r);

        r = vmh_test_cli_request(sockpath, "this is not json");
        T_CHECK(r && strcmp(r, "{\"error\":\"bad_json\"}") == 0,
                "local validation: malformed JSON -> {\"error\":\"bad_json\"}");
        free(r);

        int frames_before = vmh_mock_frames(&s.mock);
        char *big = vmh_make_sized_json(9000);
        r = big ? vmh_test_cli_request(sockpath, big) : NULL;
        T_CHECK(r && strcmp(r, "{\"error\":\"request_too_large\"}") == 0,
                "local validation: >8192-byte JSON -> {\"error\":\"request_too_large\"}");
        T_CHECK(vmh_mock_frames(&s.mock) == frames_before,
                "local validation: oversized request never reached the host");
        free(big);
        free(r);

        char *boundary = vmh_make_sized_json(VMH_MAX_JSON);
        r = boundary ? vmh_test_cli_request(sockpath, boundary) : NULL;
        T_CHECK(r && boundary && strcmp(r, boundary) == 0,
                "relay: 8192-byte JSON accepted at the upper length bound");
        free(boundary);
        free(r);

        /* multiple lines on a single connection */
        int mfd = vmh_test_connect(sockpath);
        if (mfd >= 0) {
            char *a = NULL;
            char *b = NULL;
            if (vmh_test_write_line(mfd, "{\"op\":\"ping\"}") == 0)
                a = vmh_test_read_line(mfd);
            if (vmh_test_write_line(mfd, "{\"op\":\"volume.get\"}") == 0)
                b = vmh_test_read_line(mfd);
            close(mfd);
            T_CHECK(a && strcmp(a, "{\"op\":\"ping\"}") == 0 &&
                    b && strcmp(b, "{\"op\":\"volume.get\"}") == 0,
                    "control socket: multiple JSON lines on one connection");
            free(a);
            free(b);
        } else {
            T_CHECK(0, "control socket: could not connect for multi-line test");
        }

        /* concurrent clients */
        enum { VMH_CONC = 4 };
        vmh_concurrent_arg cargs[VMH_CONC];
        pthread_t tids[VMH_CONC];
        int conc_ok = 1;
        for (int i = 0; i < VMH_CONC; i++) {
            memset(&cargs[i], 0, sizeof cargs[i]);
            cargs[i].sockpath = sockpath;
            snprintf(cargs[i].request, sizeof cargs[i].request,
                     "{\"op\":\"ping\",\"client\":%d}", i);
            if (pthread_create(&tids[i], NULL, vmh_concurrent_client, &cargs[i]) != 0) {
                conc_ok = 0;
                cargs[i].sockpath = NULL;
            }
        }
        for (int i = 0; i < VMH_CONC; i++) {
            if (cargs[i].sockpath)
                pthread_join(tids[i], NULL);
        }
        for (int i = 0; i < VMH_CONC; i++) {
            if (!cargs[i].reply || strcmp(cargs[i].reply, cargs[i].request) != 0)
                conc_ok = 0;
            free(cargs[i].reply);
        }
        T_CHECK(conc_ok, "concurrency: 4 simultaneous CLI clients serialized correctly");

        /* host disconnect */
        frames_before = vmh_mock_frames(&s.mock);
        r = vmh_test_cli_request(sockpath, "{\"op\":\"__test_close\"}");
        T_CHECK(r && strcmp(r, "{\"error\":\"host_unavailable\"}") == 0,
                "host disconnect: in-flight request -> {\"error\":\"host_unavailable\"}");
        free(r);

        vmh_mock_stats stats = vmh_mock_session_finish(&s);
        T_CHECK(stats.frames == frames_before + 1,
                "host disconnect: closing op reached the host before the drop");
        T_CHECK(stats.error == 0, "host disconnect: mock host saw no protocol errors");
        if (stats.error)
            printf("      mock host error: %s\n", stats.err);
        T_CHECK(!vmh_host_present(), "host disconnect: connection state cleared");

        r = vmh_test_cli_request(sockpath, "{\"op\":\"ping\"}");
        T_CHECK(r && strcmp(r, "{\"error\":\"host_unavailable\"}") == 0,
                "no host: subsequent request -> {\"error\":\"host_unavailable\"}");
        free(r);
    }

    /* --- reconnect --- */
    printf("\n[reconnect]\n");
    ok = (vmh_mock_session_start(&s, VMH_MOCK_CLOSE_ON_OP) == 0);
    T_CHECK(ok, "reconnect: second host connection accepted while listener stays up");
    if (ok) {
        r = vmh_test_cli_request(sockpath, "{\"op\":\"host.info\"}");
        T_CHECK(r && strcmp(r, "{\"op\":\"host.info\"}") == 0,
                "reconnect: relaying works after the previous host left");
        free(r);

        r = vmh_test_cli_request(sockpath, "{\"op\":\"__test_close\"}");
        free(r);
        vmh_mock_stats stats = vmh_mock_session_finish(&s);
        T_CHECK(stats.error == 0, "reconnect: mock host saw no protocol errors");
    }

    /* --- protocol violations from the host --- */
    printf("\n[protocol violations]\n");
    ok = (vmh_mock_session_start(&s, VMH_MOCK_BAD_LEN) == 0);
    T_CHECK(ok, "violation: mock host connected for bad-length test");
    if (ok) {
        r = vmh_test_cli_request(sockpath, "{\"op\":\"ping\"}");
        T_CHECK(r && strcmp(r, "{\"error\":\"host_protocol_error\"}") == 0,
                "violation: 0-length host response -> {\"error\":\"host_protocol_error\"}");
        free(r);
        (void)vmh_mock_session_finish(&s);
        T_CHECK(!vmh_host_present(), "violation: bad host connection dropped");
        r = vmh_test_cli_request(sockpath, "{\"op\":\"ping\"}");
        T_CHECK(r && strcmp(r, "{\"error\":\"host_unavailable\"}") == 0,
                "violation: following request -> {\"error\":\"host_unavailable\"}");
        free(r);
    }

    ok = (vmh_mock_session_start(&s, VMH_MOCK_BAD_JSON) == 0);
    T_CHECK(ok, "violation: mock host connected for invalid-JSON response test");
    if (ok) {
        r = vmh_test_cli_request(sockpath, "{\"op\":\"ping\"}");
        T_CHECK(r && strcmp(r, "{\"error\":\"host_protocol_error\"}") == 0,
                "violation: invalid JSON host response -> {\"error\":\"host_protocol_error\"}");
        free(r);
        (void)vmh_mock_session_finish(&s);
    }

    /* --- request timeout --- */
    printf("\n[timeout]\n");
    int saved_timeout = g_host_timeout_ms;
    g_host_timeout_ms = 700;
    ok = (vmh_mock_session_start(&s, VMH_MOCK_CLOSE_ON_OP) == 0);
    T_CHECK(ok, "timeout: mock host connected");
    if (ok) {
        int64_t t0 = vmh_now_ms();
        r = vmh_test_cli_request(sockpath, "{\"op\":\"__test_timeout\"}");
        int64_t elapsed = vmh_now_ms() - t0;
        T_CHECK(r && strcmp(r, "{\"error\":\"host_timeout\"}") == 0,
                "timeout: stuck host -> {\"error\":\"host_timeout\"} after %dms (took %lldms)",
                g_host_timeout_ms, (long long)elapsed);
        T_CHECK(elapsed >= 500 && elapsed < 5000,
                "timeout: CLI was released promptly instead of hanging");
        free(r);
        (void)vmh_mock_session_finish(&s);
        T_CHECK(!vmh_host_present(), "timeout: unresponsive host connection dropped");
    }
    g_host_timeout_ms = saved_timeout;

    /* --- real vsock loopback --- */
    vmh_test_vsock_loopback();

    /* --- shutdown --- */
    g_listen_stopping = 1;
    (void)shutdown(lfd, SHUT_RDWR);
    close(lfd);
    g_listen_fd = -1;
    pthread_join(ctl_thread, NULL);
    unlink(sockpath);
    rmdir(dir);

    printf("\nself-test summary: %d failure(s)\n", g_self_test_failures);
    if (g_self_test_failures == 0) {
        printf("SELF-TEST PASSED\n");
        return 0;
    }
    printf("SELF-TEST FAILED\n");
    return 1;
}

/* ------------------------------------------------------------------ */
/* Usage / main                                                        */
/* ------------------------------------------------------------------ */

static void vmh_usage(FILE *out)
{
    fprintf(out,
        "vmhostd %s - Virtual Mac guest-side control bridge daemon\n"
        "\n"
        "Usage: vmhostd [options]\n"
        "\n"
        "Options:\n"
        "  -h, --help        show this help text\n"
        "      --self-test   run the built-in protocol/relay self-test and exit\n"
        "  -v, --verbose     verbose logging (request op names, sizes)\n"
        "      --socket PATH unix control socket path\n"
        "                    (default %s; falls back to\n"
        "                     %s when /var/run is not writable)\n"
        "      --pidfile PATH pidfile (default %s; same fallback rule)\n"
        "      --log PATH    log file (default %s; \"none\" disables)\n"
        "      --port N      vsock listen port (default %u)\n"
        "      --timeout SEC per-request timeout in seconds (default %d)\n"
        "      --probe-on-connect  diagnostic: once the host connects, time\n"
        "                    every read-only bridge op and log the results\n"
        "\n"
        "Protocol: handshake \"VMHB\" 0x01 0x00 0x00 0x00 over vsock; then\n"
        "requests [0x4A][BE u32 len][JSON] 1..8192 and responses [BE u32 len][JSON].\n"
        "Local: one JSON object per line on the unix socket; when no host is\n"
        "connected the reply is {\"error\":\"host_unavailable\"}.\n"
        "Local-only ops (never relayed): nativecc.status, nativecc.enable,\n"
        "nativecc.disable.  They run the vmhostcc helper (next to the daemon or\n"
        "$VMHOSTCC_PATH); status has an inline fallback when it is missing.\n"
        "clipboard.sync.poll relays clipboard.info (changeCount only) quietly\n"
        "for the panel's automatic clipboard sync (no per-poll log line, and\n"
        "no iOS \"Pasted from\" banner).\n"
        "The unix socket is 0660 root:staff when run as root, 0666 otherwise.\n",
        VMH_VERSION,
        VMH_DEFAULT_CONTROL_SOCKET,
        VMH_FALLBACK_CONTROL_SOCKET,
        VMH_DEFAULT_PIDFILE,
        VMH_DEFAULT_LOG,
        VMH_DEFAULT_VSOCK_PORT,
        VMH_DEFAULT_TIMEOUT_MS / 1000);
}

static int vmh_parse_uint32(const char *s, uint32_t *out)
{
    char *end = NULL;
    errno = 0;
    unsigned long v = strtoul(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v > 0xFFFFFFFFUL)
        return 0;
    *out = (uint32_t)v;
    return 1;
}

static int vmh_parse_timeout_ms(const char *s, int *out)
{
    char *end = NULL;
    errno = 0;
    double v = strtod(s, &end);
    if (errno != 0 || end == s || *end != '\0' || v <= 0.0 || v > 3600.0)
        return 0;
    *out = (int)(v * 1000.0);
    return 1;
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        int do_self_test = 0;

        if (argc > 0 && argv[0])
            (void)strlcpy(g_argv0, argv[0], sizeof g_argv0);

        for (int i = 1; i < argc; i++) {
            const char *a = argv[i];
            if (!strcmp(a, "-h") || !strcmp(a, "--help")) {
                vmh_usage(stdout);
                return 0;
            } else if (!strcmp(a, "--self-test")) {
                do_self_test = 1;
            } else if (!strcmp(a, "-v") || !strcmp(a, "--verbose")) {
                g_verbose = 1;
            } else if (!strcmp(a, "--socket")) {
                if (++i >= argc) {
                    fprintf(stderr, "vmhostd: --socket requires a path\n");
                    return 2;
                }
                strlcpy(g_control_path, argv[i], sizeof g_control_path);
                g_socket_path_explicit = 1;
            } else if (!strcmp(a, "--pidfile")) {
                if (++i >= argc) {
                    fprintf(stderr, "vmhostd: --pidfile requires a path\n");
                    return 2;
                }
                strlcpy(g_pidfile_path, argv[i], sizeof g_pidfile_path);
                g_pidfile_path_explicit = 1;
            } else if (!strcmp(a, "--log")) {
                if (++i >= argc) {
                    fprintf(stderr, "vmhostd: --log requires a path (or \"none\")\n");
                    return 2;
                }
                strlcpy(g_log_path, argv[i], sizeof g_log_path);
            } else if (!strcmp(a, "--port")) {
                if (++i >= argc || !vmh_parse_uint32(argv[i], &g_vsock_port)) {
                    fprintf(stderr, "vmhostd: --port requires a numeric value\n");
                    return 2;
                }
            } else if (!strcmp(a, "--probe-on-connect")) {
                g_probe_on_connect = 1;
            } else if (!strcmp(a, "--timeout")) {
                if (++i >= argc || !vmh_parse_timeout_ms(argv[i], &g_host_timeout_ms)) {
                    fprintf(stderr, "vmhostd: --timeout requires seconds (0.1 .. 3600)\n");
                    return 2;
                }
            } else {
                fprintf(stderr, "vmhostd: unknown argument: %s\n", a);
                vmh_usage(stderr);
                return 2;
            }
        }

        vmh_install_signals();

        if (do_self_test)
            return vmh_run_self_test();

        vmh_log_open(g_log_path);
        vmh_apply_runtime_path_fallbacks();

        VMH_LOG_INFO("vmhostd %s starting (pid %ld, euid %ld)",
                     VMH_VERSION, (long)getpid(), (long)geteuid());

        vmh_ensure_parent_dir(g_control_path);
        vmh_ensure_parent_dir(g_pidfile_path);

        char errbuf[512] = {0};
        if (vmh_pidfile_acquire(g_pidfile_path, errbuf, sizeof errbuf) < 0) {
            VMH_LOG_ERR("%s", errbuf);
            if (g_log_fd >= 0)
                close(g_log_fd);
            return 1;
        }
        VMH_LOG_INFO("single-instance lock acquired on %s", g_pidfile_path);

        g_listen_fd = vmh_unix_listen(g_control_path, errbuf, sizeof errbuf);
        if (g_listen_fd < 0) {
            VMH_LOG_ERR("cannot start local control socket: %s", errbuf);
            unlink(g_pidfile_path);
            close(g_pidfile_fd);
            g_pidfile_fd = -1;
            if (g_log_fd >= 0)
                close(g_log_fd);
            return 1;
        }
        VMH_LOG_INFO("local control socket ready: %s (mode %04o, JSON lines)",
                     g_control_path,
                     (unsigned)(geteuid() == 0 ? 0660 : 0666));

        g_vsock_listen_fd = vmh_vsock_listen(g_vsock_port, errbuf, sizeof errbuf);
        if (g_vsock_listen_fd < 0) {
            VMH_LOG_ERR("vsock listener unavailable: %s", errbuf);
            VMH_LOG_WARN("continuing with the local unix control socket only "
                         "(host bridge disabled)");
        } else {
            VMH_LOG_INFO("vsock listener ready on port %u (cid VMADDR_CID_ANY)",
                         g_vsock_port);
            pthread_t vth;
            int rc = pthread_create(&vth, NULL, vmh_vsock_accept_thread,
                                    (void *)(intptr_t)g_vsock_listen_fd);
            if (rc != 0) {
                VMH_LOG_ERR("cannot start vsock accept thread: %s", strerror(rc));
                close(g_vsock_listen_fd);
                g_vsock_listen_fd = -1;
            } else {
                pthread_detach(vth);
            }
        }

        pthread_t cth;
        int rc = pthread_create(&cth, NULL, vmh_control_accept_thread,
                                (void *)(intptr_t)g_listen_fd);
        if (rc != 0) {
            VMH_LOG_ERR("cannot start control accept thread: %s", strerror(rc));
            g_listen_stopping = 1;
            close(g_listen_fd);
            g_listen_fd = -1;
            unlink(g_control_path);
            unlink(g_pidfile_path);
            if (g_pidfile_fd >= 0)
                close(g_pidfile_fd);
            if (g_log_fd >= 0)
                close(g_log_fd);
            return 1;
        }
        pthread_detach(cth);

        VMH_LOG_INFO("vmhostd ready");

        while (!g_stop) {
            struct timespec ts;
            ts.tv_sec = 0;
            ts.tv_nsec = 200 * 1000 * 1000;     /* 200 ms */
            (void)nanosleep(&ts, NULL);
        }

        VMH_LOG_INFO("vmhostd shutting down");
        g_listen_stopping = 1;
        if (g_listen_fd >= 0) {
            (void)shutdown(g_listen_fd, SHUT_RDWR);
            close(g_listen_fd);
            g_listen_fd = -1;
        }
        if (g_vsock_listen_fd >= 0) {
            (void)shutdown(g_vsock_listen_fd, SHUT_RDWR);
            close(g_vsock_listen_fd);
            g_vsock_listen_fd = -1;
        }

        pthread_mutex_lock(&g_host_mutex);
        vmh_host_close_locked();
        pthread_mutex_unlock(&g_host_mutex);

        unlink(g_control_path);
        if (g_pidfile_fd >= 0) {
            unlink(g_pidfile_path);
            close(g_pidfile_fd);
            g_pidfile_fd = -1;
        }

        VMH_LOG_INFO("vmhostd stopped");
        if (g_log_fd >= 0) {
            close(g_log_fd);
            g_log_fd = -1;
        }
        return 0;
    }
}
