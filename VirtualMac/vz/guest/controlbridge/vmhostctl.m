/*
 * vmhostctl.m - CLI client for the Virtual Mac guest-side control bridge.
 *
 * Talks to vmhostd over its unix stream socket using one JSON object per
 * line, prints the host's JSON reply and exits non-zero on error replies.
 *
 * Subcommands (all ops are defined by the host app; this CLI only builds the
 * request JSON):
 *   info                        {"op":"host.info"}
 *   ping                        {"op":"ping"}
 *   brightness get|<0..1>       {"op":"brightness.get"} / {"op":"brightness.set",...}
 *   volume get|<0..1>           {"op":"volume.get"} / {"op":"volume.set",...}
 *   wifi on|off|status          {"op":"wifi.set","enabled":bool} / {"op":"wifi.get"}
 *   bluetooth on|off|status     {"op":"bluetooth.set","enabled":bool} / {"op":"bluetooth.get"}
 *   clipboard get|set <text>    {"op":"clipboard.get"} / {"op":"clipboard.set","text":...}
 *   clipboard watch             {"op":"clipboard.sync.poll"} (iPad changeCount only;
 *                               the panel's automatic sync uses this)
 *   open <url>                  {"op":"open.url","url":...}
 *   --raw '<json object>'       send the given JSON object verbatim (testing)
 *
 * Options:
 *   --socket PATH     control socket (default $VMHOSTD_SOCKET or
 *                     /var/run/com.mac.virtual.controlbridge.sock)
 *   --pretty          pretty-print the JSON reply
 *   --timeout SEC     socket timeout (default 15)
 *   -h, --help        this help text
 *
 * Exit codes: 0 success, 1 error reply / daemon unavailable, 2 usage error.
 */

#import <Foundation/Foundation.h>

#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#define VMH_DEFAULT_CONTROL_SOCKET "/var/run/com.mac.virtual.controlbridge.sock"
/* Development fallback: vmhostd runs from /tmp when started by a normal
 * user who cannot write /var/run.  Production installs use the path
 * above, written by the root LaunchDaemon. */
#define VMH_FALLBACK_CONTROL_SOCKET "/tmp/com.mac.virtual.controlbridge.sock"
#define VMH_MAX_REQUEST            8192u
#define VMH_MAX_REPLY              65536u

#ifdef MSG_NOSIGNAL
#define VMH_SEND_FLAGS MSG_NOSIGNAL
#else
#define VMH_SEND_FLAGS 0
#endif

static int g_pretty = 0;
static int g_timeout_sec = 15;
static char g_socket_path[sizeof(((struct sockaddr_un *)0)->sun_path)] =
    VMH_DEFAULT_CONTROL_SOCKET;

static void vmh_usage(FILE *out)
{
    fprintf(out,
        "vmhostctl - control the Virtual Mac iPad host bridge (via vmhostd)\n"
        "\n"
        "Usage: vmhostctl [options] <command> [args]\n"
        "\n"
        "Commands:\n"
        "  info                        host/device information\n"
        "  ping                        connectivity check\n"
        "  brightness get|<0..1>       read or set host brightness\n"
        "  volume get|<0..1>           read or set host volume\n"
        "  wifi on|off|status          Wi-Fi power / status\n"
        "  bluetooth on|off|status     Bluetooth power / status\n"
        "  clipboard get               read the host clipboard\n"
        "  clipboard set <text>        write the host clipboard\n"
        "  clipboard watch             iPad changeCount poll (panel sync diagnostic)\n"
        "  open <url>                  open a URL on the host\n"
        "  --raw '<json object>'       send raw JSON verbatim (testing)\n"
        "\n"
        "Options:\n"
        "  --socket PATH   control socket path (default $VMHOSTD_SOCKET or\n"
        "                  %s)\n"
        "  --pretty        pretty-print the JSON reply\n"
        "  --timeout SEC   socket timeout in seconds (default 15)\n"
        "  -h, --help      show this help text\n"
        "\n"
        "Examples:\n"
        "  vmhostctl ping\n"
        "  vmhostctl brightness 0.5\n"
        "  vmhostctl wifi status\n"
        "  vmhostctl clipboard set hello from the VM\n"
        "  vmhostctl --pretty info\n"
        "\n"
        "When no host app is connected, vmhostd replies with the JSON line\n"
        "{\"error\":\"host_unavailable\"} and vmhostctl exits 1.\n",
        VMH_DEFAULT_CONTROL_SOCKET);
}

static void vmh_die_usage(const char *fmt, const char *arg)
{
    fprintf(stderr, "vmhostctl: ");
    fprintf(stderr, fmt, arg);
    fprintf(stderr, "\n");
    vmh_usage(stderr);
    exit(2);
}

static NSString *vmh_arg_string(const char *s)
{
    if (!s)
        return @"";
    NSString *str = [NSString stringWithUTF8String:s];
    return str ? str : @"";
}

static NSString *vmh_compact_json(NSDictionary *dict)
{
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&error];
    if (!data)
        return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *vmh_op_json(NSString *op)
{
    return vmh_compact_json(@{ @"op": op });
}

static int vmh_parse_unit(const char *s, double *out)
{
    if (!s || !*s)
        return 0;
    char *end = NULL;
    errno = 0;
    double v = strtod(s, &end);
    if (errno != 0 || end == s || *end != '\0' || !isfinite(v) || v < 0.0 || v > 1.0)
        return 0;
    *out = v;
    return 1;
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

static int vmh_connect_control(void)
{
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;

    struct sockaddr_un sun;
    memset(&sun, 0, sizeof sun);
    sun.sun_family = AF_UNIX;
    if (strlcpy(sun.sun_path, g_socket_path, sizeof sun.sun_path) >=
        sizeof sun.sun_path) {
        close(fd);
        errno = ENAMETOOLONG;
        return -1;
    }

    struct timeval tv;
    tv.tv_sec = g_timeout_sec;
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

static int vmh_write_all(int fd, const void *buf, size_t len)
{
    size_t off = 0;
    while (off < len) {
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

/* Reads one newline-terminated line.  Returns bytes read (may be 0 on EOF),
 * -1 on error.  *truncated is set when the buffer filled without a newline. */
static ssize_t vmh_read_line(int fd, char *buf, size_t cap, int *truncated)
{
    size_t off = 0;
    *truncated = 0;

    while (off + 1 < cap) {
        char tmp[4096];
        ssize_t n = recv(fd, tmp, sizeof tmp, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0)
            break;

        size_t take = (size_t)n;
        if (take > cap - 1 - off) {
            take = cap - 1 - off;
            *truncated = 1;
        }
        memcpy(buf + off, tmp, take);
        off += take;

        if (memchr(tmp, '\n', take))
            break;
        if (*truncated)
            break;
    }
    buf[off] = '\0';
    if (off > 0 && buf[off - 1] == '\n')
        buf[--off] = '\0';
    if (off > 0 && buf[off - 1] == '\r')
        buf[--off] = '\0';
    return (ssize_t)off;
}

/* Prints a reply, returning the process exit code. */
static int vmh_print_reply(const char *raw, size_t len)
{
    if (len == 0) {
        fprintf(stderr, "vmhostctl: empty reply from daemon\n");
        printf("{\"error\":\"daemon_empty_reply\"}\n");
        return 1;
    }

    NSData *data = [NSData dataWithBytes:raw length:len];
    NSError *error = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];

    if (obj == nil) {
        fprintf(stderr, "vmhostctl: daemon reply is not valid JSON: %.*s\n",
                (int)len, raw);
        printf("%.*s\n", (int)len, raw);
        return 1;
    }

    int is_error = 0;
    if ([obj isKindOfClass:[NSDictionary class]]) {
        id err = [(NSDictionary *)obj objectForKey:@"error"];
        if (err != nil && err != [NSNull null])
            is_error = 1;
    }

    if (g_pretty) {
        NSData *pretty = [NSJSONSerialization dataWithJSONObject:obj
                                                         options:NSJSONWritingPrettyPrinted
                                                           error:&error];
        if (pretty) {
            NSString *text = [[NSString alloc] initWithData:pretty
                                                   encoding:NSUTF8StringEncoding];
            if (text) {
                printf("%s\n", text.UTF8String);
                return is_error ? 1 : 0;
            }
        }
        /* fall through to compact output if pretty-printing failed */
    }

    printf("%.*s\n", (int)len, raw);
    return is_error ? 1 : 0;
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        const char *env_socket = getenv("VMHOSTD_SOCKET");
        if (env_socket && *env_socket)
            strlcpy(g_socket_path, env_socket, sizeof g_socket_path);

        int i = 1;
        while (i < argc) {
            const char *a = argv[i];
            if (!strcmp(a, "--pretty")) {
                g_pretty = 1;
                i++;
            } else if (!strcmp(a, "--socket")) {
                if (++i >= argc)
                    vmh_die_usage("%s", "--socket requires a path");
                strlcpy(g_socket_path, argv[i], sizeof g_socket_path);
                i++;
            } else if (!strcmp(a, "--timeout")) {
                if (++i >= argc)
                    vmh_die_usage("%s", "--timeout requires seconds");
                char *end = NULL;
                errno = 0;
                long v = strtol(argv[i], &end, 10);
                if (errno != 0 || end == argv[i] || *end != '\0' || v < 1 || v > 3600)
                    vmh_die_usage("%s", "--timeout requires an integer 1..3600");
                g_timeout_sec = (int)v;
                i++;
            } else if (!strcmp(a, "-h") || !strcmp(a, "--help")) {
                vmh_usage(stdout);
                return 0;
            } else {
                break;
            }
        }

        if (i >= argc) {
            vmh_usage(stderr);
            return 2;
        }

        NSString *cmd = vmh_arg_string(argv[i]);
        NSString *request = nil;

        if ([cmd isEqualToString:@"info"]) {
            request = vmh_op_json(@"host.info");
        } else if ([cmd isEqualToString:@"ping"]) {
            request = vmh_op_json(@"ping");
        } else if ([cmd isEqualToString:@"brightness"] || [cmd isEqualToString:@"volume"]) {
            if (i + 1 >= argc)
                vmh_die_usage("%s requires \"get\" or a value in 0..1", argv[i]);
            NSString *arg = vmh_arg_string(argv[i + 1]);
            if ([arg isEqualToString:@"get"]) {
                request = vmh_op_json([cmd stringByAppendingString:@".get"]);
            } else {
                double value = 0.0;
                if (!vmh_parse_unit(argv[i + 1], &value))
                    vmh_die_usage("%s value must be a number in 0..1", argv[i]);
                request = vmh_compact_json(@{
                    @"op": [cmd stringByAppendingString:@".set"],
                    @"value": @(value)
                });
            }
        } else if ([cmd isEqualToString:@"wifi"] || [cmd isEqualToString:@"bluetooth"]) {
            if (i + 1 >= argc)
                vmh_die_usage("%s requires on|off|status", argv[i]);
            NSString *sub = vmh_arg_string(argv[i + 1]);
            if ([sub isEqualToString:@"status"] || [sub isEqualToString:@"get"]) {
                request = vmh_op_json([cmd stringByAppendingString:@".get"]);
            } else if ([sub isEqualToString:@"on"] || [sub isEqualToString:@"off"]) {
                request = vmh_compact_json(@{
                    @"op": [cmd stringByAppendingString:@".set"],
                    @"enabled": @([sub isEqualToString:@"on"])
                });
            } else {
                vmh_die_usage("%s requires on|off|status", argv[i]);
            }
        } else if ([cmd isEqualToString:@"clipboard"]) {
            if (i + 1 >= argc)
                vmh_die_usage("%s requires get|set <text>", argv[i]);
            NSString *sub = vmh_arg_string(argv[i + 1]);
            if ([sub isEqualToString:@"get"]) {
                request = vmh_op_json(@"clipboard.get");
            } else if ([sub isEqualToString:@"watch"] || [sub isEqualToString:@"poll"]) {
                request = vmh_op_json(@"clipboard.sync.poll");
            } else if ([sub isEqualToString:@"set"]) {
                if (i + 2 >= argc)
                    vmh_die_usage("%s set requires text", argv[i]);
                NSMutableArray<NSString *> *parts = [NSMutableArray array];
                for (int k = i + 2; k < argc; k++)
                    [parts addObject:vmh_arg_string(argv[k])];
                NSString *text = [parts componentsJoinedByString:@" "];
                request = vmh_compact_json(@{ @"op": @"clipboard.set", @"text": text });
            } else {
                vmh_die_usage("%s requires get|set <text>", argv[i]);
            }
        } else if ([cmd isEqualToString:@"open"]) {
            if (i + 1 >= argc)
                vmh_die_usage("%s requires a URL", argv[i]);
            request = vmh_compact_json(@{
                @"op": @"open.url",
                @"url": vmh_arg_string(argv[i + 1])
            });
        } else if ([cmd isEqualToString:@"--raw"]) {
            if (i + 1 >= argc)
                vmh_die_usage("%s requires a JSON object argument", argv[i]);
            NSString *raw = vmh_arg_string(argv[i + 1]);
            NSData *raw_data = [raw dataUsingEncoding:NSUTF8StringEncoding];
            id obj = raw_data
                ? [NSJSONSerialization JSONObjectWithData:raw_data options:0 error:NULL]
                : nil;
            if (![obj isKindOfClass:[NSDictionary class]])
                vmh_die_usage("%s argument is not a JSON object", "--raw");
            request = raw;
        } else {
            vmh_die_usage("unknown command: %s", argv[i]);
        }

        if (request == nil) {
            fprintf(stderr, "vmhostctl: failed to build request JSON\n");
            return 1;
        }

        NSData *request_data = [request dataUsingEncoding:NSUTF8StringEncoding];
        if (request_data == nil) {
            fprintf(stderr, "vmhostctl: request is not valid UTF-8\n");
            return 1;
        }
        if (request_data.length > VMH_MAX_REQUEST) {
            fprintf(stderr, "vmhostctl: request is %lu bytes, limit is %u\n",
                    (unsigned long)request_data.length, VMH_MAX_REQUEST);
            printf("{\"error\":\"request_too_large\"}\n");
            return 1;
        }

        /* If the default path is missing (daemon started as a normal user in
         * development), transparently use the /tmp fallback socket.  An
         * explicit --socket or $VMHOSTD_SOCKET always wins. */
        if (!env_socket && !strcmp(g_socket_path, VMH_DEFAULT_CONTROL_SOCKET) &&
            access(g_socket_path, W_OK) != 0 &&
            access(VMH_FALLBACK_CONTROL_SOCKET, W_OK) == 0)
            strlcpy(g_socket_path, VMH_FALLBACK_CONTROL_SOCKET,
                    sizeof g_socket_path);

        int fd = vmh_connect_control();
        if (fd < 0) {
            fprintf(stderr, "vmhostctl: cannot connect to control socket %s: %s\n",
                    g_socket_path, strerror(errno));
            printf("{\"error\":\"daemon_unavailable\"}\n");
            return 1;
        }

        if (vmh_write_all(fd, request_data.bytes, request_data.length) < 0 ||
            vmh_write_all(fd, "\n", 1) < 0) {
            fprintf(stderr, "vmhostctl: write to daemon failed: %s\n", strerror(errno));
            close(fd);
            printf("{\"error\":\"daemon_unavailable\"}\n");
            return 1;
        }

        char reply[VMH_MAX_REPLY + 1];
        int truncated = 0;
        ssize_t reply_len = vmh_read_line(fd, reply, sizeof reply, &truncated);
        close(fd);

        if (reply_len < 0) {
            fprintf(stderr, "vmhostctl: read from daemon failed: %s\n", strerror(errno));
            printf("{\"error\":\"daemon_unavailable\"}\n");
            return 1;
        }
        if (truncated) {
            fprintf(stderr, "vmhostctl: reply exceeds %u bytes\n",
                    (unsigned)VMH_MAX_REPLY);
            printf("{\"error\":\"reply_too_large\"}\n");
            return 1;
        }

        return vmh_print_reply(reply, (size_t)reply_len);
    }
}
