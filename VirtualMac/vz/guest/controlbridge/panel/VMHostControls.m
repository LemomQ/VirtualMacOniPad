/*
 * VMHostControls.m - "Virtual Mac Host Controls" menu-bar app (guest side).
 *
 * A tiny LSUIElement (no Dock icon) AppKit agent that lets the user drive the
 * iPad host from inside the macOS guest without a terminal.  It is a local
 * client of the control bridge:
 *
 *   VMHostControls  --unix socket / one JSON object per line-->  vmhostd
 *   vmhostd         --vsock :9960 (VMHB handshake + JSON frames)-->  iPad app
 *
 * The unix control socket is guest-local only (default
 * /var/run/com.mac.virtual.controlbridge.sock, with a /tmp fallback when the
 * daemon runs unprivileged, and $VMHOSTD_SOCKET overriding both).
 *
 * Menu:
 *   - status line ("iPad: connected" / "disconnected" / "host_unavailable"),
 *     refreshed by a background ping every 5 s;
 *   - brightness slider (brightness.get on menu open, debounced
 *     brightness.set while dragging);
 *   - Wi-Fi on/off checkable item (wifi.get / wifi.set);
 *   - Bluetooth status line + on/off checkable item (bluetooth.get /
 *     bluetooth.set, re-read with bluetooth.get after a toggle);
 *   - "控制中心亮度同步（实验）" section: status line from the local op
 *     nativecc.status (sip / injected / dylib / hint) plus 启用注入
 *     (nativecc.enable) and 关闭注入 (nativecc.disable); a
 *     {"error":"sip_enabled"} reply shows the Chinese-first guest-SIP
 *     instructions (status line + NSAlert);
 *   - clipboard submenu (clipboard.get -> local pasteboard, clipboard.set with
 *     the local pasteboard string, read-only iPad clipboard preview) plus
 *     "自动同步（iPad ⇄ 本机）": a 0.5 s loop that mirrors NSPasteboard here and
 *     the iPad clipboard there.  The loop lives in this agent because it is the
 *     only guest process inside the Aqua session (NSPasteboard needs it).  It
 *     polls iPad changeCount only (local op clipboard.sync.poll, silent and
 *     banner-free), calls clipboard.get once per real change (iOS 14+ shows a
 *     "Pasted from" banner per content read), and pushes local changes with
 *     clipboard.set.  Both sides' changeCount suppress echoes.
 *     Preference: NSUserDefaults key VMHClipboardAutoSync (default on).
 *   - device info line (host.info: model identifier, iPadOS, battery);
 *   - "open URL on iPad" (NSAlert + NSTextField -> open.url);
 *   - reconnect / about / quit.
 *
 * All socket I/O runs on one private serial dispatch queue; the AppKit main
 * thread is never blocked.  Every request has a 3 s deadline (one deadline for
 * connect + write + read), errors are shown in the status line instead of
 * alerting, and a missing or misbehaving daemon can never crash or hang the
 * app.
 *
 * Modes:
 *   VMHostControls                run the menu-bar agent
 *   VMHostControls --probe        read-only probe: sends ping, bluetooth.get
 *                                 and nativecc.status, prints one labeled JSON
 *                                 line per op, exits 0 only when every reply is
 *                                 error-free (1 on a transport/error reply)
 *   VMHostControls --probe-mock PATH
 *                                 full request/response probe against an
 *                                 explicit mock socket: bluetooth.get/set and
 *                                 nativecc.status/enable/disable (including the
 *                                 sip_enabled error path).  Refuses the live
 *                                 control socket so it can never toggle real
 *                                 Bluetooth.
 *   VMHostControls --verbose      log diagnostics to stderr
 *   VMHostControls --socket PATH  override the control socket path
 *
 * Build: see build.sh.  Target: arm64, macOS 12.0+.
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define VMH_VERSION "1.0"

#define VMH_DEFAULT_SOCKET "/var/run/com.mac.virtual.controlbridge.sock"
#define VMH_FALLBACK_SOCKET "/tmp/com.mac.virtual.controlbridge.sock"

#define VMH_MAX_REQUEST 8192u
#define VMH_MAX_REPLY 65536u
#define VMH_TIMEOUT_MS 3000
#define VMH_PING_INTERVAL_SECONDS 5.0
#define VMH_BRIGHTNESS_DEBOUNCE_MS 80
#define VMH_CLIPBOARD_MAX_BYTES 7000u
#define VMH_CLIPBOARD_PREVIEW_CHARS 40u
/* Automatic clipboard sync (iPad <-> guest): one poll per 0.5 s in each
 * direction.  The panel is the only user-session process the bridge has, so
 * it drives the whole loop: it watches NSPasteboard here, polls the iPad
 * changeCount via clipboard.sync.poll (metadata only: no iOS "Pasted from"
 * banner) and reads the contents with clipboard.get only when that count
 * really changes.  Local changes are relayed with clipboard.set.  Echo
 * suppression uses both change counts. */
#define VMH_CLIPBOARD_SYNC_INTERVAL 0.5
#define VMH_CLIPBOARD_SYNC_DEFAULTS_KEY @"VMHClipboardAutoSync"
#define VMH_CLIPBOARD_SYNC_ERROR_TIP_INTERVAL 30.0

#ifdef MSG_NOSIGNAL
#define VMH_SEND_FLAGS MSG_NOSIGNAL
#else
#define VMH_SEND_FLAGS 0
#endif

static BOOL gVerbose = NO;

static void VMHLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void VMHLog(NSString *format, ...)
{
    if (!gVerbose)
        return;
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format
                                               arguments:arguments];
    va_end(arguments);
    fprintf(stderr, "[VMHostControls] %s\n", message.UTF8String);
}

/* ------------------------------------------------------------------ */
/* Errors                                                             */
/* ------------------------------------------------------------------ */

static NSString *const VMHErrorDomain = @"com.mac.virtual.controlbridge.panel";

typedef NS_ENUM(NSInteger, VMHErrorCodeValue) {
    VMHErrorEncode = 1,
    VMHErrorSocket,
    VMHErrorConnect,
    VMHErrorWrite,
    VMHErrorTimeout,
    VMHErrorRead,
    VMHErrorEmptyReply,
    VMHErrorBadReply,
    VMHErrorReplyTooLarge,
    VMHErrorRequestTooLarge,
};

static void VMHSetError(NSError **slot, NSInteger code, NSString *description)
{
    if (slot == NULL)
        return;
    *slot = [NSError errorWithDomain:VMHErrorDomain
                                code:code
                            userInfo:@{
                                NSLocalizedDescriptionKey : description ?: @""
                            }];
}

/* Stable short code used in --probe output and the status line. */
static NSString *VMHErrorShortCode(NSError *error)
{
    if (error == nil)
        return @"ok";
    switch (error.code) {
    case VMHErrorEncode:
        return @"encode_failed";
    case VMHErrorConnect:
    case VMHErrorSocket:
    case VMHErrorWrite:
    case VMHErrorRead:
        return @"daemon_unavailable";
    case VMHErrorTimeout:
        return @"daemon_timeout";
    case VMHErrorEmptyReply:
        return @"daemon_empty_reply";
    case VMHErrorBadReply:
        return @"daemon_bad_reply";
    case VMHErrorReplyTooLarge:
        return @"daemon_reply_too_large";
    case VMHErrorRequestTooLarge:
        return @"request_too_large";
    default:
        return @"daemon_unavailable";
    }
}

/* ------------------------------------------------------------------ */
/* Small Foundation helpers                                           */
/* ------------------------------------------------------------------ */

static NSString *VMHStringField(NSDictionary *dictionary, NSString *key)
{
    id value = dictionary[key];
    return [value isKindOfClass:[NSString class]] ? (NSString *)value : nil;
}

/* Returns the reply's "error" value as a string, or nil for a success reply. */
static NSString *VMHReplyErrorCode(NSDictionary *reply)
{
    id value = reply[@"error"];
    if (value == nil || value == [NSNull null])
        return nil;
    if ([value isKindOfClass:[NSString class]])
        return (NSString *)value;
    return [value description];
}

/* Extracts a boolean from a JSON reply value (true/false or 0/1). */
static BOOL VMHReadBooleanValue(id value, BOOL *outValue)
{
    if (![value isKindOfClass:[NSNumber class]])
        return NO;
    if (outValue != NULL)
        *outValue = [(NSNumber *)value boolValue];
    return YES;
}

/* bluetooth.get / bluetooth.set replies are {"enabled":bool,...}; the host
 * bridge may also expose the fork's "powered" alias, so accept either. */
static BOOL VMHReadBluetoothEnabled(NSDictionary *reply, BOOL *outEnabled)
{
    if (VMHReadBooleanValue(reply[@"enabled"], outEnabled))
        return YES;
    return VMHReadBooleanValue(reply[@"powered"], outEnabled);
}

/* nativecc.status replies: {"sip":"enabled"|"disabled","injected":bool,
 * "dylib":"...","hint":"..."}; an unknown sip string means "cannot tell". */
static NSString *VMHReadNativeCCSip(NSDictionary *reply)
{
    NSString *sip = VMHStringField(reply, @"sip");
    if ([sip isEqualToString:@"enabled"] || [sip isEqualToString:@"disabled"] ||
        [sip isEqualToString:@"protected"])
        return sip;
    return nil;
}

/* A non-nil value other than "disabled" means the kernel enforcement policy
 * may reject the injection.  Virtual Mac normally already relaxes the running
 * guest kernel policy (csr_config 0x6f), so this only shows up on stricter
 * future releases. */
static BOOL VMHNativeCCSipBlocks(NSString *sip)
{
    return sip != nil && ![sip isEqualToString:@"disabled"];
}

static BOOL VMHReadNativeCCInjected(NSDictionary *reply, BOOL *outInjected)
{
    return VMHReadBooleanValue(reply[@"injected"], outInjected);
}

/* Chinese-first instructions shown when nativecc.enable replies
 * {"error":"sip_enabled"}.  Kept in one place so the menu status line, the
 * NSAlert and the headless probe all print identical wording. */
static NSString *VMHNativeCCSIPHint(void)
{
    return @"Virtual Mac 通常已经在启动时放宽 guest 内核策略（csr_config 0x6f），"
           @"正常情况下无需关闭 SIP。若这里提示策略受限：请先在 Virtual Mac App 里"
           @"完全关机并重启一次虚拟机；仍然受限时说明该 macOS 版本的启动策略更严格，"
           @"需要改用备用方案（让你在使用的助手处理）。\n"
           @"Virtual Mac normally relaxes the guest kernel policy at boot "
           @"(csr_config 0x6f), so SIP does not need to be disabled. If the "
           @"policy still blocks injection, fully shut down and restart the VM "
           @"once; if it still blocks, the release enforces a stricter policy "
           @"and the fallback needs attention.";
}

static NSData *VMHCompactJSON(id object)
{
    if (![NSJSONSerialization isValidJSONObject:object])
        return nil;
    return [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
}

/* Truncates to at most maxBytes UTF-8 bytes without splitting a character. */
static NSString *VMHTruncateUTF8(NSString *text, NSUInteger maxBytes)
{
    if (text.length == 0 || maxBytes == 0)
        return @"";
    if ([text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= maxBytes)
        return text;

    NSMutableString *result = [NSMutableString string];
    __block NSUInteger used = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *substring, NSRange substringRange,
                                       NSRange enclosingRange, BOOL *stop) {
        (void)substringRange;
        (void)enclosingRange;
        NSUInteger size =
            [substring lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (size == 0 || used + size > maxBytes) {
            *stop = YES;
            return;
        }
        [result appendString:substring];
        used += size;
    }];
    return result;
}

/* Caps text at maxBytes of UTF-8 and further shrinks it only if JSON escaping
 * would push the clipboard.set request past the daemon's 8192-byte limit. */
static NSString *VMHClipboardTextFittingRequest(NSString *text,
                                                NSUInteger maxBytes)
{
    NSString *candidate = VMHTruncateUTF8(text, maxBytes);
    NSUInteger budget = maxBytes;
    while (budget > 0) {
        NSData *json = VMHCompactJSON(
            @{ @"op" : @"clipboard.set",
               @"text" : candidate });
        if (json != nil && json.length <= VMH_MAX_REQUEST)
            return candidate;
        if (budget <= 256)
            break;
        budget = budget > 512 ? budget - 256 : budget / 2;
        candidate = VMHTruncateUTF8(text, budget);
    }
    return @"";
}

/* Collapses newlines/tabs so a multi-line clipboard never corrupts a title. */
static NSString *VMHSingleLine(NSString *text)
{
    if (text.length == 0)
        return @"";
    NSArray<NSString *> *lines = [text
        componentsSeparatedByCharactersInSet:
            [NSCharacterSet newlineCharacterSet]];
    NSString *joined = [lines componentsJoinedByString:@" "];
    joined = [joined stringByReplacingOccurrencesOfString:@"\t"
                                               withString:@" "];
    return [joined
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/* First maxCharacters composed characters, with an ellipsis when truncated. */
static NSString *VMHPrefixCharacters(NSString *text, NSUInteger maxCharacters)
{
    if (maxCharacters == 0 || text.length == 0)
        return @"";
    if (text.length <= maxCharacters)
        return text;

    __block NSUInteger count = 0;
    __block NSUInteger end = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *substring, NSRange substringRange,
                                       NSRange enclosingRange, BOOL *stop) {
        (void)substring;
        (void)enclosingRange;
        count += 1;
        if (count >= maxCharacters) {
            end = NSMaxRange(substringRange);
            *stop = YES;
        }
    }];
    if (end == 0 || end >= text.length)
        return text;
    return [[text substringToIndex:end] stringByAppendingString:@"…"];
}

/* ------------------------------------------------------------------ */
/* Socket client (blocking, must run on the private I/O queue)        */
/* ------------------------------------------------------------------ */

static NSString *VMHEffectiveSocketPath(void)
{
    const char *environment = getenv("VMHOSTD_SOCKET");
    if (environment != NULL && environment[0] != '\0') {
        NSString *path = [NSString stringWithUTF8String:environment];
        if (path.length > 0)
            return path;
    }
    if (access(VMH_DEFAULT_SOCKET, F_OK) == 0)
        return @VMH_DEFAULT_SOCKET;
    if (access(VMH_FALLBACK_SOCKET, F_OK) == 0)
        return @VMH_FALLBACK_SOCKET;
    return @VMH_DEFAULT_SOCKET;
}

static uint64_t VMHNowMilliseconds(void)
{
    struct timespec now;
    (void)clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000u + (uint64_t)(now.tv_nsec / 1000000);
}

static uint64_t VMHDeadlineFromNow(void)
{
    return VMHNowMilliseconds() + (uint64_t)VMH_TIMEOUT_MS;
}

/* Milliseconds left before deadline, capped for poll(2); 0 = expired. */
static int VMHPollTimeoutMilliseconds(uint64_t deadline)
{
    uint64_t now = VMHNowMilliseconds();
    if (now >= deadline)
        return 0;
    uint64_t remaining = deadline - now;
    return remaining > (uint64_t)INT_MAX ? INT_MAX : (int)remaining;
}

static int VMHConnectSocket(NSString *path, uint64_t deadline,
                            NSError **outError)
{
    if (path.length == 0 || path.length >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        VMHSetError(outError, VMHErrorConnect,
                    [NSString stringWithFormat:@"控制套接字路径无效: %@", path]);
        return -1;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        VMHSetError(outError, VMHErrorSocket,
                    [NSString stringWithFormat:@"socket(AF_UNIX) 失败: %s",
                                               strerror(errno)]);
        return -1;
    }

#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0)
        (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_un address;
    memset(&address, 0, sizeof address);
    address.sun_family = AF_UNIX;
    (void)strlcpy(address.sun_path, path.UTF8String,
                  sizeof address.sun_path);

    int result = connect(fd, (struct sockaddr *)&address, sizeof address);
    if (result != 0 && errno != EINPROGRESS) {
        int connectErrno = errno;
        VMHSetError(outError, VMHErrorConnect,
                    [NSString stringWithFormat:@"无法连接控制套接字 %@: %s", path,
                                               strerror(connectErrno)]);
        (void)close(fd);
        return -1;
    }

    if (result != 0) {
        struct pollfd descriptor = { fd, POLLOUT, 0 };
        int wait = VMHPollTimeoutMilliseconds(deadline);
        int pollResult = 0;
        if (wait > 0) {
            do {
                pollResult = poll(&descriptor, 1, wait);
            } while (pollResult < 0 && errno == EINTR);
        }
        if (pollResult <= 0) {
            if (pollResult < 0)
                VMHSetError(outError, VMHErrorConnect,
                            [NSString stringWithFormat:@"连接 %@ 失败: %s", path,
                                                       strerror(errno)]);
            else
                VMHSetError(outError, VMHErrorTimeout,
                            [NSString stringWithFormat:@"连接 %@ 超时（%d 毫秒）",
                                                       path, VMH_TIMEOUT_MS]);
            (void)close(fd);
            return -1;
        }
        int socketError = 0;
        socklen_t length = sizeof socketError;
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) != 0)
            socketError = errno;
        if (socketError != 0) {
            VMHSetError(outError, VMHErrorConnect,
                        [NSString stringWithFormat:@"无法连接控制套接字 %@: %s", path,
                                                   strerror(socketError)]);
            (void)close(fd);
            return -1;
        }
    }

    return fd;
}

static BOOL VMHWriteAll(int fd, NSData *data, uint64_t deadline,
                        NSError **outError)
{
    const uint8_t *bytes = data.bytes;
    size_t length = data.length;
    size_t offset = 0;

    while (offset < length) {
        ssize_t written = send(fd, bytes + offset, length - offset,
                               (int)VMH_SEND_FLAGS);
        if (written > 0) {
            offset += (size_t)written;
            continue;
        }
        if (written < 0 && errno == EINTR)
            continue;
        if (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int wait = VMHPollTimeoutMilliseconds(deadline);
            if (wait == 0) {
                VMHSetError(outError, VMHErrorTimeout,
                            [NSString stringWithFormat:@"发送请求超时（%d 毫秒）",
                                                       VMH_TIMEOUT_MS]);
                return NO;
            }
            struct pollfd descriptor = { fd, POLLOUT, 0 };
            int pollResult;
            do {
                pollResult = poll(&descriptor, 1, wait);
            } while (pollResult < 0 && errno == EINTR);
            if (pollResult < 0) {
                VMHSetError(outError, VMHErrorWrite,
                            [NSString stringWithFormat:@"poll(POLLOUT) 失败: %s",
                                                       strerror(errno)]);
                return NO;
            }
            if (pollResult == 0) {
                VMHSetError(outError, VMHErrorTimeout,
                            [NSString stringWithFormat:@"发送请求超时（%d 毫秒）",
                                                       VMH_TIMEOUT_MS]);
                return NO;
            }
            continue;
        }
        VMHSetError(outError, VMHErrorWrite,
                    [NSString stringWithFormat:@"写入控制套接字失败: %s",
                                               strerror(errno)]);
        return NO;
    }
    return YES;
}

/* Reads one newline-terminated line (or everything up to EOF). */
static NSString *VMHReadLine(int fd, uint64_t deadline, NSError **outError)
{
    NSMutableData *buffer = [NSMutableData data];
    char chunk[4096];
    BOOL endOfFile = NO;

    while (!endOfFile) {
        int wait = VMHPollTimeoutMilliseconds(deadline);
        if (wait == 0) {
            VMHSetError(outError, VMHErrorTimeout,
                        [NSString stringWithFormat:@"等待控制服务应答超时（%d 毫秒）",
                                                   VMH_TIMEOUT_MS]);
            return nil;
        }
        struct pollfd descriptor = { fd, POLLIN, 0 };
        int pollResult;
        do {
            pollResult = poll(&descriptor, 1, wait);
        } while (pollResult < 0 && errno == EINTR);
        if (pollResult < 0) {
            VMHSetError(outError, VMHErrorRead,
                        [NSString stringWithFormat:@"poll(POLLIN) 失败: %s",
                                                   strerror(errno)]);
            return nil;
        }
        if (pollResult == 0) {
            VMHSetError(outError, VMHErrorTimeout,
                        [NSString stringWithFormat:@"等待控制服务应答超时（%d 毫秒）",
                                                   VMH_TIMEOUT_MS]);
            return nil;
        }
        if (descriptor.revents & (POLLERR | POLLNVAL)) {
            VMHSetError(outError, VMHErrorRead, @"控制套接字报告错误");
            return nil;
        }

        ssize_t received = recv(fd, chunk, sizeof chunk, 0);
        if (received < 0) {
            if (errno == EINTR)
                continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            VMHSetError(outError, VMHErrorRead,
                        [NSString stringWithFormat:@"读取控制套接字失败: %s",
                                                   strerror(errno)]);
            return nil;
        }
        if (received == 0) {
            endOfFile = YES;
            break;
        }

        char *newline = memchr(chunk, '\n', (size_t)received);
        size_t usable = newline != NULL ? (size_t)(newline - chunk)
                                        : (size_t)received;
        [buffer appendBytes:chunk length:usable];
        if (newline != NULL)
            break;
        if (buffer.length > VMH_MAX_REPLY) {
            VMHSetError(outError, VMHErrorReplyTooLarge,
                        [NSString stringWithFormat:@"控制服务应答超过 %u 字节",
                                                   (unsigned)VMH_MAX_REPLY]);
            return nil;
        }
    }

    if (buffer.length > VMH_MAX_REPLY) {
        VMHSetError(outError, VMHErrorReplyTooLarge,
                    [NSString stringWithFormat:@"控制服务应答超过 %u 字节",
                                               (unsigned)VMH_MAX_REPLY]);
        return nil;
    }
    if (buffer.length > 0 &&
        ((const uint8_t *)buffer.bytes)[buffer.length - 1] == '\r')
        buffer.length -= 1;

    NSString *line = [[NSString alloc] initWithData:buffer
                                           encoding:NSUTF8StringEncoding];
    if (line == nil) {
        VMHSetError(outError, VMHErrorBadReply,
                    @"控制服务应答不是有效的 UTF-8");
        return nil;
    }
    return line;
}

/*
 * Sends one request object and returns the parsed reply dictionary, or nil
 * with *outError set.  One deadline covers connect + write + read.  The raw
 * reply line (without the trailing newline) is returned through outRaw.
 *
 * Must only be called from the private serial I/O queue.
 */
static NSDictionary *VMHPerformRequest(NSDictionary *request,
                                       NSString *socketPath, NSString **outRaw,
                                       NSError **outError)
{
    if (outRaw != NULL)
        *outRaw = nil;
    if (outError != NULL)
        *outError = nil;

    NSData *json = VMHCompactJSON(request);
    if (json == nil) {
        VMHSetError(outError, VMHErrorEncode, @"请求不是合法的 JSON 对象");
        return nil;
    }
    if (json.length > VMH_MAX_REQUEST) {
        VMHSetError(outError, VMHErrorRequestTooLarge,
                    [NSString stringWithFormat:@"请求为 %lu 字节，上限 %u",
                                               (unsigned long)json.length,
                                               (unsigned)VMH_MAX_REQUEST]);
        return nil;
    }

    NSMutableData *line = [NSMutableData dataWithData:json];
    [line appendBytes:"\n" length:1];

    uint64_t deadline = VMHDeadlineFromNow();
    int fd = VMHConnectSocket(socketPath, deadline, outError);
    if (fd < 0)
        return nil;

    if (!VMHWriteAll(fd, line, deadline, outError)) {
        (void)close(fd);
        return nil;
    }

    NSString *raw = VMHReadLine(fd, deadline, outError);
    (void)close(fd);
    if (raw == nil)
        return nil;
    if (raw.length == 0) {
        VMHSetError(outError, VMHErrorEmptyReply, @"控制服务返回了空应答");
        return nil;
    }

    NSData *data = [raw dataUsingEncoding:NSUTF8StringEncoding];
    NSError *parseError = nil;
    id object = data != nil
                    ? [NSJSONSerialization JSONObjectWithData:data
                                                      options:0
                                                        error:&parseError]
                    : nil;
    if (![object isKindOfClass:[NSDictionary class]]) {
        NSString *snippet = raw.length > 120
                                ? [[raw substringToIndex:120]
                                      stringByAppendingString:@"…"]
                                : raw;
        VMHSetError(outError, VMHErrorBadReply,
                    [NSString stringWithFormat:@"控制服务应答不是 JSON 对象: %@",
                                               snippet]);
        return nil;
    }
    if (outRaw != NULL)
        *outRaw = raw;
    return (NSDictionary *)object;
}

/* ------------------------------------------------------------------ */
/* --probe                                                            */
/* ------------------------------------------------------------------ */

static void VMHPrintUsage(FILE *stream)
{
    fprintf(stream,
            "VMHostControls %s - Virtual Mac Host Controls menu-bar agent\n"
            "\n"
            "Usage: VMHostControls [options]\n"
            "\n"
            "Without options the menu-bar app runs (LSUIElement, no Dock icon).\n"
            "\n"
            "Options:\n"
            "  --probe            read-only probe: send ping, bluetooth.get and\n"
            "                     nativecc.status; print one labeled JSON line\n"
            "                     per op, exit 0 only if every reply is error-free\n"
            "  --probe-mock PATH  full probe (bluetooth.get/set and\n"
            "                     nativecc.status/enable/disable, including the\n"
            "                     sip_enabled path) against an explicit mock unix\n"
            "                     socket.  Refuses the live control socket.\n"
            "  --verbose          log diagnostics to stderr\n"
            "  --socket PATH      control socket path (overrides "
            "$VMHOSTD_SOCKET)\n"
            "  -h, --help         show this help text\n"
            "\n"
            "Probe stdout is one line per op: \"<op> <raw JSON reply>\".\n"
            "diagnostics (parsed fields, SIP instructions) go to stderr.\n"
            "\n"
            "Control socket lookup order: $VMHOSTD_SOCKET, %s,\n"
            "%s (whichever exists; the /var/run path is preferred).\n",
            VMH_VERSION, VMH_DEFAULT_SOCKET, VMH_FALLBACK_SOCKET);
}

/* The live control socket must never receive the mutation probe (Bluetooth
 * on/off, Control Center injection) - only an explicit mock path may.  Both
 * the literal and the symlink-resolved forms are checked, because /var is a
 * symlink to /private/var on macOS and a mock path could alias the live
 * socket. */
static BOOL VMHIsLiveSocketPath(NSString *path)
{
    if (path.length == 0)
        return YES;
    NSArray<NSString *> *live = @[ @VMH_DEFAULT_SOCKET, @VMH_FALLBACK_SOCKET ];
    if ([live containsObject:path])
        return YES;

    char resolved[PATH_MAX];
    NSString *resolvedPath = nil;
    if (realpath(path.UTF8String, resolved) != NULL)
        resolvedPath = [NSString stringWithUTF8String:resolved];
    if (resolvedPath == nil)
        return NO;

    if ([live containsObject:resolvedPath])
        return YES;
    for (NSString *livePath in live) {
        char liveResolved[PATH_MAX];
        if (realpath(livePath.UTF8String, liveResolved) == NULL)
            continue;
        NSString *resolvedLive = [NSString stringWithUTF8String:liveResolved];
        if (resolvedLive != nil && [resolvedPath isEqualToString:resolvedLive])
            return YES;
    }
    return NO;
}

/* Prints stderr diagnostics for a successful probe reply: the fields the menu
 * actually consumes, so headless tests prove the parsing too.  stdout stays
 * machine-readable ("<op> <raw JSON>"). */
static void VMHDescribeProbeReply(NSString *op, NSDictionary *reply)
{
    if (VMHReplyErrorCode(reply) != nil)
        return; /* error replies are reported by the caller */

    if ([op isEqualToString:@"bluetooth.get"] ||
        [op isEqualToString:@"bluetooth.set"]) {
        BOOL enabled = NO;
        if (VMHReadBluetoothEnabled(reply, &enabled))
            fprintf(stderr, "VMHostControls: %s -> enabled=%s\n", op.UTF8String,
                    enabled ? "true" : "false");
        else
            fprintf(stderr, "VMHostControls: %s -> no enabled field\n",
                    op.UTF8String);
        return;
    }

    if ([op isEqualToString:@"nativecc.status"]) {
        NSString *sip = VMHReadNativeCCSip(reply);
        BOOL injected = NO;
        BOOL hasInjected = VMHReadNativeCCInjected(reply, &injected);
        NSString *dylib = VMHStringField(reply, @"dylib");
        NSString *hint = VMHStringField(reply, @"hint");
        fprintf(stderr,
                "VMHostControls: nativecc.status -> sip=%s injected=%s "
                "dylib=%s%s%s\n",
                sip != nil ? sip.UTF8String : "?",
                hasInjected ? (injected ? "true" : "false") : "?",
                dylib.length > 0 ? dylib.UTF8String : "?",
                hint.length > 0 ? " hint=" : "",
                hint.length > 0 ? hint.UTF8String : "");
        return;
    }

    if ([op isEqualToString:@"clipboard.poll"]) {
        NSString *text = VMHStringField(reply, @"text");
        id count = reply[@"changeCount"];
        fprintf(stderr,
                "VMHostControls: clipboard.poll -> changeCount=%ld chars=%lu "
                "truncated=%s\n",
                [count isKindOfClass:[NSNumber class]]
                    ? (long)[count integerValue]
                    : -1L,
                (unsigned long)text.length,
                [reply[@"truncated"] boolValue] ? "true" : "false");
        return;
    }

    if ([op isEqualToString:@"nativecc.enable"])
        fprintf(stderr,
                "VMHostControls: nativecc.enable -> ok (injection enabled)\n");
    else if ([op isEqualToString:@"nativecc.disable"])
        fprintf(stderr,
                "VMHostControls: nativecc.disable -> ok (injection disabled)\n");
}

/*
 * Runs one request per step, printing "<label> <raw JSON reply>" per line and
 * a synthetic {"error":"<short code>"} line for transport failures.  Exits 0
 * only when every reply arrived without an error (a nativecc.enable
 * sip_enabled reply is tolerated when allowSIPError is set, because the app
 * turns it into the guest-SIP instructions).
 */
static int VMHRunProbeSteps(NSArray<NSDictionary *> *steps, NSString *socketPath,
                            BOOL allowSIPError)
{
    NSUInteger failures = 0;
    for (NSDictionary *step in steps) {
        NSString *label = step[@"label"];
        NSDictionary *request = step[@"request"];
        NSError *error = nil;
        NSString *raw = nil;
        NSDictionary *reply =
            VMHPerformRequest(request, socketPath, &raw, &error);
        if (reply == nil) {
            failures += 1;
            printf("%s {\"error\":\"%s\"}\n", label.UTF8String,
                   VMHErrorShortCode(error).UTF8String);
            fprintf(stderr, "VMHostControls: probe %s failed: %s (socket %s)\n",
                    label.UTF8String, error.localizedDescription.UTF8String,
                    socketPath.UTF8String);
            continue;
        }

        printf("%s %s\n", label.UTF8String, raw.UTF8String);
        VMHDescribeProbeReply(label, reply);

        NSString *code = VMHReplyErrorCode(reply);
        if (code == nil)
            continue;
        if (allowSIPError && [label isEqualToString:@"nativecc.enable"] &&
            [code isEqualToString:@"sip_enabled"]) {
            fprintf(stderr, "VMHostControls: %s -> sip_enabled\n%s\n",
                    label.UTF8String, VMHNativeCCSIPHint().UTF8String);
            continue;
        }
        failures += 1;
        fprintf(stderr, "VMHostControls: probe %s replied with error: %s\n",
                label.UTF8String, code.UTF8String);
    }
    if (failures > 0)
        fprintf(stderr,
                "VMHostControls: probe finished with %lu failing op(s)\n",
                (unsigned long)failures);
    return failures == 0 ? 0 : 1;
}

static NSArray<NSDictionary *> *VMHReadOnlyProbeSteps(void)
{
    return @[
        @{ @"label" : @"ping",
           @"request" : @{ @"op" : @"ping" } },
        @{ @"label" : @"bluetooth.get",
           @"request" : @{ @"op" : @"bluetooth.get" } },
        @{ @"label" : @"nativecc.status",
           @"request" : @{ @"op" : @"nativecc.status" } },
        @{ @"label" : @"clipboard.poll",
           @"request" : @{ @"op" : @"clipboard.sync.poll" } }
    ];
}

static NSArray<NSDictionary *> *VMHMockProbeSteps(void)
{
    /* Deterministic payloads: a fixed bluetooth.set value makes the mock probe
     * reproducible; only an explicit --probe-mock socket may receive them. */
    return @[
        @{ @"label" : @"bluetooth.get",
           @"request" : @{ @"op" : @"bluetooth.get" } },
        @{ @"label" : @"bluetooth.set",
           @"request" : @{ @"op" : @"bluetooth.set",
                           @"enabled" : @NO } },
        @{ @"label" : @"nativecc.status",
           @"request" : @{ @"op" : @"nativecc.status" } },
        @{ @"label" : @"nativecc.enable",
           @"request" : @{ @"op" : @"nativecc.enable" } },
        @{ @"label" : @"nativecc.disable",
           @"request" : @{ @"op" : @"nativecc.disable" } }
    ];
}

static int VMHRunProbe(NSString *socketPath)
{
    VMHLog(@"probe(read-only): socket=%@", socketPath);
    return VMHRunProbeSteps(VMHReadOnlyProbeSteps(), socketPath, NO);
}

static int VMHRunMockProbe(NSString *socketPath)
{
    if (VMHIsLiveSocketPath(socketPath)) {
        fprintf(stderr,
                "VMHostControls: refusing --probe-mock against the live control "
                "socket %s (it would toggle real Bluetooth); pass a mock path\n",
                socketPath.UTF8String);
        return 2;
    }
    VMHLog(@"probe(mock): socket=%@", socketPath);
    return VMHRunProbeSteps(VMHMockProbeSteps(), socketPath, YES);
}

/* ------------------------------------------------------------------ */
/* Menu-bar agent                                                     */
/* ------------------------------------------------------------------ */

@interface VMHAppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>

@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenu *menu;

@property (nonatomic, strong) NSMenuItem *statusMenuItem;
@property (nonatomic, strong) NSMenuItem *brightnessMenuItem;
@property (nonatomic, strong) NSMenuItem *wifiMenuItem;
@property (nonatomic, strong) NSMenuItem *bluetoothStatusMenuItem;
@property (nonatomic, strong) NSMenuItem *bluetoothMenuItem;
@property (nonatomic, strong) NSMenuItem *nativeCCStatusMenuItem;
@property (nonatomic, strong) NSMenuItem *nativeCCEnableMenuItem;
@property (nonatomic, strong) NSMenuItem *nativeCCDisableMenuItem;
@property (nonatomic, strong) NSMenuItem *deviceInfoMenuItem;
@property (nonatomic, strong) NSMenuItem *clipboardPreviewMenuItem;
@property (nonatomic, strong) NSMenuItem *clipboardAutoSyncMenuItem;

@property (nonatomic, strong) NSSlider *brightnessSlider;
@property (nonatomic, strong) NSTextField *brightnessValueLabel;

@property (nonatomic, strong) dispatch_queue_t ioQueue;
@property (nonatomic, strong) NSTimer *pingTimer;

/* Automatic clipboard sync (main thread only). */
@property (nonatomic, strong) NSTimer *clipboardSyncTimer;
@property (nonatomic, strong) id clipboardSyncActivity;
@property (nonatomic) BOOL clipboardSyncEnabled;
@property (nonatomic) BOOL clipboardSyncInFlight;
@property (nonatomic) BOOL clipboardSyncFetchInFlight;
@property (nonatomic) NSInteger clipboardSyncPendingHostChangeCount;
@property (nonatomic) NSInteger clipboardSyncLastLocalChangeCount;
@property (nonatomic) NSInteger clipboardSyncLastHostChangeCount; /* -1 = unknown */
@property (nonatomic, copy) NSString *clipboardSyncLastLocalText;
@property (nonatomic, copy) NSString *clipboardSyncLastPushedText;
@property (nonatomic, copy) NSString *clipboardSyncLastErrorCode;
@property (nonatomic) NSTimeInterval clipboardSyncLastErrorTime;

/* Main-thread-only state. */
@property (nonatomic) BOOL pingInFlight;
@property (nonatomic) BOOL refreshInFlight;
@property (nonatomic) BOOL refreshingFromRemote;
@property (nonatomic) BOOL hostConnected;
@property (nonatomic) BOOL wifiKnown;
@property (nonatomic) BOOL wifiEnabled;
@property (nonatomic) BOOL bluetoothKnown;
@property (nonatomic) BOOL bluetoothEnabled;
@property (nonatomic, copy) NSString *nativeCCSip; /* enabled / disabled / nil */
@property (nonatomic) BOOL nativeCCInjectedKnown;
@property (nonatomic) BOOL nativeCCInjected;
@property (nonatomic, copy) NSString *nativeCCDylib;
@property (nonatomic, copy) NSString *nativeCCHint;

/* Brightness debounce state, guarded by @synchronized(self). */
@property (nonatomic) uint64_t brightnessSequence;

- (void)buildStatusItem;
- (void)buildMenu;
- (void)setStatus:(NSString *)status;
- (void)noteOperationError:(NSString *)code;
- (void)pingTimerFired:(NSTimer *)timer;
- (void)requestPingWithInfo:(BOOL)fetchInfoOnConnect;
- (void)requestDeviceInfo;
- (void)refreshFromMenu;
- (void)handlePingReply:(NSDictionary *)reply
                  error:(NSError *)error
    requestInfoOnConnect:(BOOL)fetchInfoOnConnect;
- (void)handleBrightnessReply:(NSDictionary *)reply error:(NSError *)error;
- (void)handleWiFiReply:(NSDictionary *)reply
                  error:(NSError *)error
          userInitiated:(BOOL)userInitiated;
- (void)handleBluetoothReply:(NSDictionary *)reply
                       error:(NSError *)error
               userInitiated:(BOOL)userInitiated;
- (void)handleNativeCCStatusReply:(NSDictionary *)reply
                            error:(NSError *)error
                    userInitiated:(BOOL)userInitiated;
- (void)handleNativeCCActionResult:(NSDictionary *)reply
                             error:(NSError *)error
                            action:(NSString *)action;
- (void)applyNativeCCStateFromReply:(NSDictionary *)reply;
- (void)presentNativeCCSIPExplanation;
- (void)handleHostInfoReply:(NSDictionary *)reply error:(NSError *)error;
- (void)handleClipboardReply:(NSDictionary *)reply
                       error:(NSError *)error
            copyToPasteboard:(BOOL)copyToPasteboard;
- (void)applyBrightnessValueFromRemote:(double)value;
- (void)updateBrightnessLabel:(double)value;
- (void)updateClipboardPreview:(NSString *)text;
- (void)brightnessSliderChanged:(NSSlider *)sender;
- (void)toggleWiFi:(id)sender;
- (void)toggleBluetooth:(id)sender;
- (void)enableNativeCC:(id)sender;
- (void)disableNativeCC:(id)sender;
- (void)requestNativeCCAction:(NSString *)action;
- (void)pasteFromiPad:(id)sender;
- (void)sendToiPad:(id)sender;
- (void)toggleClipboardAutoSync:(id)sender;
- (void)startClipboardSync;
- (void)stopClipboardSync;
- (void)updateClipboardSyncMenuState;
- (void)clipboardSyncTimerFired:(NSTimer *)timer;
- (void)handleClipboardSyncPollReply:(NSDictionary *)reply
                               error:(NSError *)error;
- (void)handleClipboardSyncFetchReply:(NSDictionary *)reply
                                error:(NSError *)error
                      pollChangeCount:(NSInteger)pollChangeCount;
- (void)noteClipboardSyncError:(NSString *)code;
- (void)openURLOniPad:(id)sender;
- (void)reconnect:(id)sender;
- (void)showAbout:(id)sender;
- (void)quit:(id)sender;

@end

@implementation VMHAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    (void)notification;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    self.ioQueue = dispatch_queue_create(
        "com.mac.virtual.controlbridge.panel.io", DISPATCH_QUEUE_SERIAL);
    [self buildStatusItem];
    [self buildMenu];

    self.pingTimer = [NSTimer timerWithTimeInterval:VMH_PING_INTERVAL_SECONDS
                                             target:self
                                           selector:@selector(pingTimerFired:)
                                           userInfo:nil
                                            repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.pingTimer
                              forMode:NSRunLoopCommonModes];
    [self requestPingWithInfo:YES];

    /* Automatic clipboard sync: on by default, per-user preference. */
    id stored = [[NSUserDefaults standardUserDefaults]
        objectForKey:VMH_CLIPBOARD_SYNC_DEFAULTS_KEY];
    self.clipboardSyncEnabled = (stored == nil) ? YES : [stored boolValue];
    self.clipboardSyncLastHostChangeCount = -1;
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    self.clipboardSyncLastLocalChangeCount = (NSInteger)pasteboard.changeCount;
    self.clipboardSyncLastLocalText =
        [pasteboard stringForType:NSPasteboardTypeString] ?: @"";
    self.clipboardSyncLastPushedText = nil;
    [self updateClipboardSyncMenuState];
    if (self.clipboardSyncEnabled)
        [self startClipboardSync];
    VMHLog(@"started; socket=%@ clipboard-sync=%@",
           VMHEffectiveSocketPath(),
           self.clipboardSyncEnabled ? @"on" : @"off");
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
    (void)notification;
    [self.pingTimer invalidate];
    self.pingTimer = nil;
    [self stopClipboardSync];
}

- (void)buildStatusItem
{
    self.statusItem = [[NSStatusBar systemStatusBar]
        statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *button = self.statusItem.button;
    if (button == nil)
        return;

    NSImage *image = [NSImage
        imageWithSystemSymbolName:@"display"
         accessibilityDescription:@"Virtual Mac Host Controls"];
    if (image != nil) {
        image.template = YES;
        button.image = image;
        button.imagePosition = NSImageOnly;
    } else {
        button.title = @"VM";
    }
    button.toolTip = @"Virtual Mac Host Controls";
}

- (void)buildMenu
{
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Virtual Mac Host Controls"];
    menu.autoenablesItems = NO;
    menu.delegate = self;

    /* Status line. */
    self.statusMenuItem = [[NSMenuItem alloc] initWithTitle:@"iPad: disconnected"
                                                    action:nil
                                             keyEquivalent:@""];
    self.statusMenuItem.enabled = NO;
    [menu addItem:self.statusMenuItem];

    [menu addItem:[NSMenuItem separatorItem]];

    /* Brightness slider. */
    NSMenuItem *brightnessMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"亮度" action:nil keyEquivalent:@""];
    NSView *brightnessContainer =
        [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 256, 26)];
    NSSlider *slider =
        [[NSSlider alloc] initWithFrame:NSMakeRect(14, 3, 184, 20)];
    slider.minValue = 0.0;
    slider.maxValue = 1.0;
    slider.doubleValue = 0.5;
    slider.continuous = YES;
    slider.target = self;
    slider.action = @selector(brightnessSliderChanged:);
    [brightnessContainer addSubview:slider];

    NSTextField *valueLabel = [NSTextField labelWithString:@"50%"];
    valueLabel.frame = NSMakeRect(204, 5, 44, 16);
    valueLabel.alignment = NSTextAlignmentRight;
    valueLabel.font =
        [NSFont monospacedDigitSystemFontOfSize:11
                                         weight:NSFontWeightRegular];
    valueLabel.textColor = [NSColor secondaryLabelColor];
    [brightnessContainer addSubview:valueLabel];

    brightnessMenuItem.view = brightnessContainer;
    brightnessMenuItem.enabled = YES;
    brightnessMenuItem.toolTip = @"拖动设置 iPad 屏幕亮度";
    self.brightnessMenuItem = brightnessMenuItem;
    self.brightnessSlider = slider;
    self.brightnessValueLabel = valueLabel;
    [menu addItem:brightnessMenuItem];

    /* Wi-Fi on/off. */
    self.wifiMenuItem = [[NSMenuItem alloc] initWithTitle:@"Wi-Fi 开/关"
                                                   action:@selector(toggleWiFi:)
                                            keyEquivalent:@""];
    self.wifiMenuItem.target = self;
    self.wifiMenuItem.state = NSControlStateValueMixed;
    self.wifiMenuItem.enabled = YES;
    self.wifiMenuItem.toolTip = @"读取 / 切换 iPad Wi-Fi 电源";
    [menu addItem:self.wifiMenuItem];

    /* Bluetooth: status line + on/off toggle. */
    [menu addItem:[NSMenuItem separatorItem]];

    self.bluetoothStatusMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"蓝牙: 状态未知"
                                   action:nil
                            keyEquivalent:@""];
    self.bluetoothStatusMenuItem.enabled = NO;
    self.bluetoothStatusMenuItem.toolTip = @"iPad 蓝牙电源状态（bluetooth.get）";
    [menu addItem:self.bluetoothStatusMenuItem];

    self.bluetoothMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"蓝牙 开/关"
                                   action:@selector(toggleBluetooth:)
                            keyEquivalent:@""];
    self.bluetoothMenuItem.target = self;
    self.bluetoothMenuItem.state = NSControlStateValueMixed;
    self.bluetoothMenuItem.enabled = YES;
    self.bluetoothMenuItem.toolTip = @"读取 / 切换 iPad 蓝牙电源";
    [menu addItem:self.bluetoothMenuItem];

    /* Native Control Center brightness sync (experimental; local vmhostd ops
     * nativecc.status / nativecc.enable / nativecc.disable). */
    [menu addItem:[NSMenuItem separatorItem]];

    self.nativeCCStatusMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"控制中心亮度同步（实验）: 状态未知"
                                   action:nil
                            keyEquivalent:@""];
    self.nativeCCStatusMenuItem.enabled = NO;
    self.nativeCCStatusMenuItem.toolTip =
        @"nativecc.status：guest SIP 状态 / 是否已注入亮度同步 dylib";
    [menu addItem:self.nativeCCStatusMenuItem];

    self.nativeCCEnableMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"启用注入"
                                   action:@selector(enableNativeCC:)
                            keyEquivalent:@""];
    self.nativeCCEnableMenuItem.target = self;
    self.nativeCCEnableMenuItem.enabled = YES;
    self.nativeCCEnableMenuItem.toolTip =
        @"nativecc.enable：向 ControlCenter 注入亮度同步 dylib";
    [menu addItem:self.nativeCCEnableMenuItem];

    self.nativeCCDisableMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"关闭注入"
                                   action:@selector(disableNativeCC:)
                            keyEquivalent:@""];
    self.nativeCCDisableMenuItem.target = self;
    self.nativeCCDisableMenuItem.enabled = YES;
    self.nativeCCDisableMenuItem.toolTip =
        @"nativecc.disable：撤销 ControlCenter 亮度同步注入";
    [menu addItem:self.nativeCCDisableMenuItem];

    /* Clipboard submenu. */
    NSMenu *clipboardMenu = [[NSMenu alloc] initWithTitle:@"剪贴板"];
    clipboardMenu.autoenablesItems = NO;

    self.clipboardAutoSyncMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"自动同步（iPad ⇄ 本机）"
                                   action:@selector(toggleClipboardAutoSync:)
                            keyEquivalent:@""];
    self.clipboardAutoSyncMenuItem.target = self;
    self.clipboardAutoSyncMenuItem.enabled = YES;
    self.clipboardAutoSyncMenuItem.toolTip =
        @"后台每 0.5 秒同步一次文本剪贴板：iPad 上复制的东西可直接在本机粘贴，"
         "本机复制的也会出现在 iPad 上";
    [clipboardMenu addItem:self.clipboardAutoSyncMenuItem];
    [clipboardMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *pasteItem =
        [[NSMenuItem alloc] initWithTitle:@"从 iPad 粘贴"
                                   action:@selector(pasteFromiPad:)
                            keyEquivalent:@""];
    pasteItem.target = self;
    pasteItem.enabled = YES;
    [clipboardMenu addItem:pasteItem];

    NSMenuItem *sendItem =
        [[NSMenuItem alloc] initWithTitle:@"发送到 iPad"
                                   action:@selector(sendToiPad:)
                            keyEquivalent:@""];
    sendItem.target = self;
    sendItem.enabled = YES;
    [clipboardMenu addItem:sendItem];

    self.clipboardPreviewMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"iPad 剪贴板预览… 未知"
                                  action:nil
                           keyEquivalent:@""];
    self.clipboardPreviewMenuItem.enabled = NO;
    [clipboardMenu addItem:self.clipboardPreviewMenuItem];

    NSMenuItem *clipboardItem =
        [[NSMenuItem alloc] initWithTitle:@"剪贴板"
                                   action:nil
                            keyEquivalent:@""];
    clipboardItem.submenu = clipboardMenu;
    clipboardItem.enabled = YES;
    [menu addItem:clipboardItem];

    /* Device information. */
    self.deviceInfoMenuItem =
        [[NSMenuItem alloc] initWithTitle:@"iPad 设备信息: 未连接"
                                  action:nil
                           keyEquivalent:@""];
    self.deviceInfoMenuItem.enabled = NO;
    [menu addItem:self.deviceInfoMenuItem];

    /* Open URL on the iPad. */
    NSMenuItem *openURLItem =
        [[NSMenuItem alloc] initWithTitle:@"在 iPad 上打开 URL…"
                                   action:@selector(openURLOniPad:)
                            keyEquivalent:@""];
    openURLItem.target = self;
    openURLItem.enabled = YES;
    [menu addItem:openURLItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *reconnectItem =
        [[NSMenuItem alloc] initWithTitle:@"重新连接"
                                   action:@selector(reconnect:)
                            keyEquivalent:@""];
    reconnectItem.target = self;
    reconnectItem.enabled = YES;
    [menu addItem:reconnectItem];

    NSMenuItem *aboutItem = [[NSMenuItem alloc] initWithTitle:@"关于"
                                                      action:@selector(showAbout:)
                                               keyEquivalent:@""];
    aboutItem.target = self;
    aboutItem.enabled = YES;
    [menu addItem:aboutItem];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出"
                                                     action:@selector(quit:)
                                              keyEquivalent:@"q"];
    quitItem.target = self;
    quitItem.enabled = YES;
    [menu addItem:quitItem];

    self.menu = menu;
    self.statusItem.menu = menu;
}

- (void)setStatus:(NSString *)status
{
    if (status.length == 0)
        return;
    if ([self.statusMenuItem.title isEqualToString:status])
        return;
    self.statusMenuItem.title = status;
    self.statusItem.button.toolTip = status;
    VMHLog(@"status: %@", status);
}

- (void)noteOperationError:(NSString *)code
{
    if (code.length == 0)
        return;
    if ([code isEqualToString:@"host_unavailable"]) {
        [self setStatus:@"iPad: host_unavailable"];
        self.hostConnected = NO;
        return;
    }
    if ([code hasPrefix:@"daemon_"] || [code isEqualToString:@"request_too_large"] ||
        [code isEqualToString:@"encode_failed"]) {
        [self setStatus:@"iPad: disconnected"];
        self.hostConnected = NO;
        return;
    }
    [self setStatus:[NSString stringWithFormat:@"iPad: %@", code]];
}

#pragma mark - Menu delegate

- (void)menuWillOpen:(NSMenu *)menu
{
    (void)menu;
    [self refreshFromMenu];
}

#pragma mark - Refresh / ping

- (void)pingTimerFired:(NSTimer *)timer
{
    (void)timer;
    [self requestPingWithInfo:YES];
}

- (void)requestPingWithInfo:(BOOL)fetchInfoOnConnect
{
    if (self.pingInFlight)
        return;
    self.pingInFlight = YES;
    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(@{ @"op" : @"ping" },
                                                VMHEffectiveSocketPath(), NULL,
                                                &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.pingInFlight = NO;
            [self handlePingReply:reply
                           error:error
             requestInfoOnConnect:fetchInfoOnConnect];
        });
    });
}

- (void)requestDeviceInfo
{
    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(
            @{ @"op" : @"host.info" }, VMHEffectiveSocketPath(), NULL, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleHostInfoReply:reply error:error];
        });
    });
}

- (void)refreshFromMenu
{
    if (self.refreshInFlight)
        return;
    self.refreshInFlight = YES;
    dispatch_async(self.ioQueue, ^{
        NSString *socketPath = VMHEffectiveSocketPath();

        NSError *pingError = nil;
        NSDictionary *pingReply = VMHPerformRequest(
            @{ @"op" : @"ping" }, socketPath, NULL, &pingError);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handlePingReply:pingReply
                           error:pingError
             requestInfoOnConnect:NO];
        });

        NSError *brightnessError = nil;
        NSDictionary *brightnessReply = VMHPerformRequest(
            @{ @"op" : @"brightness.get" }, socketPath, NULL, &brightnessError);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleBrightnessReply:brightnessReply error:brightnessError];
        });

        NSError *wifiError = nil;
        NSDictionary *wifiReply = VMHPerformRequest(
            @{ @"op" : @"wifi.get" }, socketPath, NULL, &wifiError);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleWiFiReply:wifiReply
                           error:wifiError
                   userInitiated:NO];
        });

        NSError *bluetoothError = nil;
        NSDictionary *bluetoothReply = VMHPerformRequest(
            @{ @"op" : @"bluetooth.get" }, socketPath, NULL, &bluetoothError);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleBluetoothReply:bluetoothReply
                                 error:bluetoothError
                         userInitiated:NO];
        });

        NSError *nativeCCError = nil;
        NSDictionary *nativeCCReply = VMHPerformRequest(
            @{ @"op" : @"nativecc.status" }, socketPath, NULL, &nativeCCError);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleNativeCCStatusReply:nativeCCReply
                                      error:nativeCCError
                              userInitiated:NO];
        });

        NSError *infoError = nil;
        NSDictionary *infoReply = VMHPerformRequest(
            @{ @"op" : @"host.info" }, socketPath, NULL, &infoError);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleHostInfoReply:infoReply error:infoError];
        });

        NSError *clipboardError = nil;
        NSDictionary *clipboardReply = VMHPerformRequest(
            @{ @"op" : @"clipboard.get" }, socketPath, NULL, &clipboardError);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleClipboardReply:clipboardReply
                                 error:clipboardError
                      copyToPasteboard:NO];
        });

        dispatch_async(dispatch_get_main_queue(), ^{
            self.refreshInFlight = NO;
        });
    });
}

- (void)handlePingReply:(NSDictionary *)reply
                  error:(NSError *)error
    requestInfoOnConnect:(BOOL)fetchInfoOnConnect
{
    if (error != nil) {
        VMHLog(@"ping: %@", error.localizedDescription);
        [self setStatus:@"iPad: disconnected"];
        self.hostConnected = NO;
        self.deviceInfoMenuItem.title = @"iPad 设备信息: 控制服务不可用";
        return;
    }

    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        if ([code isEqualToString:@"host_unavailable"]) {
            [self setStatus:@"iPad: host_unavailable"];
            self.deviceInfoMenuItem.title = @"iPad 设备信息: 主机未连接";
        } else {
            [self setStatus:[NSString stringWithFormat:@"iPad: %@", code]];
            self.deviceInfoMenuItem.title =
                @"iPad 设备信息: 不可用";
        }
        self.hostConnected = NO;
        return;
    }

    BOOL wasConnected = self.hostConnected;
    [self setStatus:@"iPad: connected"];
    self.hostConnected = YES;
    if (fetchInfoOnConnect && !wasConnected)
        [self requestDeviceInfo];
}

- (void)handleBrightnessReply:(NSDictionary *)reply error:(NSError *)error
{
    if (error != nil) {
        VMHLog(@"brightness.get: %@", error.localizedDescription);
        return;
    }
    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        VMHLog(@"brightness.get error: %@", code);
        return;
    }
    id value = reply[@"value"];
    if (![value isKindOfClass:[NSNumber class]])
        return;
    [self applyBrightnessValueFromRemote:[value doubleValue]];
}

- (void)handleWiFiReply:(NSDictionary *)reply
                  error:(NSError *)error
          userInitiated:(BOOL)userInitiated
{
    if (error != nil) {
        VMHLog(@"wifi: %@", error.localizedDescription);
        if (userInitiated)
            [self noteOperationError:VMHErrorShortCode(error)];
        self.wifiKnown = NO;
        self.wifiMenuItem.state = NSControlStateValueMixed;
        self.wifiMenuItem.toolTip = error.localizedDescription;
        return;
    }

    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        VMHLog(@"wifi error: %@", code);
        if (userInitiated)
            [self noteOperationError:code];
        self.wifiKnown = NO;
        self.wifiMenuItem.state = NSControlStateValueMixed;
        self.wifiMenuItem.toolTip = code;
        return;
    }

    id enabled = reply[@"enabled"];
    if (![enabled isKindOfClass:[NSNumber class]]) {
        self.wifiKnown = NO;
        self.wifiMenuItem.state = NSControlStateValueMixed;
        self.wifiMenuItem.toolTip = @"iPad Wi-Fi 状态未知";
        return;
    }

    self.wifiKnown = YES;
    self.wifiEnabled = [enabled boolValue];
    self.wifiMenuItem.state = self.wifiEnabled ? NSControlStateValueOn
                                               : NSControlStateValueOff;
    NSString *ssid = VMHStringField(reply, @"ssid");
    if (ssid.length > 0)
        self.wifiMenuItem.toolTip =
            [NSString stringWithFormat:@"iPad Wi-Fi 已连接: %@", ssid];
    else
        self.wifiMenuItem.toolTip =
            self.wifiEnabled ? @"iPad Wi-Fi 已开启" : @"iPad Wi-Fi 已关闭";
}

#pragma mark - Bluetooth

- (void)handleBluetoothReply:(NSDictionary *)reply
                       error:(NSError *)error
               userInitiated:(BOOL)userInitiated
{
    if (error != nil) {
        VMHLog(@"bluetooth: %@", error.localizedDescription);
        if (userInitiated)
            [self noteOperationError:VMHErrorShortCode(error)];
        self.bluetoothKnown = NO;
        self.bluetoothMenuItem.state = NSControlStateValueMixed;
        self.bluetoothMenuItem.toolTip = @"iPad 蓝牙状态未知";
        self.bluetoothStatusMenuItem.title = @"蓝牙: 控制服务不可用";
        self.bluetoothStatusMenuItem.toolTip = error.localizedDescription;
        return;
    }

    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        VMHLog(@"bluetooth error: %@", code);
        if (userInitiated)
            [self noteOperationError:code];
        self.bluetoothKnown = NO;
        self.bluetoothMenuItem.state = NSControlStateValueMixed;
        self.bluetoothMenuItem.toolTip = @"iPad 蓝牙状态未知";
        self.bluetoothStatusMenuItem.title =
            [NSString stringWithFormat:@"蓝牙: 不可用（%@）", code];
        self.bluetoothStatusMenuItem.toolTip =
            [code isEqualToString:@"unsupported_operation"]
                ? @"iPad 端尚未实现蓝牙控制（bluetooth.get / bluetooth.set）"
                : code;
        return;
    }

    BOOL enabled = NO;
    if (!VMHReadBluetoothEnabled(reply, &enabled)) {
        self.bluetoothKnown = NO;
        self.bluetoothMenuItem.state = NSControlStateValueMixed;
        self.bluetoothMenuItem.toolTip = @"iPad 蓝牙状态未知";
        self.bluetoothStatusMenuItem.title = @"蓝牙: 状态未知";
        self.bluetoothStatusMenuItem.toolTip =
            @"bluetooth.get 回复缺少 enabled 字段";
        return;
    }

    self.bluetoothKnown = YES;
    self.bluetoothEnabled = enabled;
    self.bluetoothMenuItem.state =
        enabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.bluetoothMenuItem.toolTip =
        enabled ? @"iPad 蓝牙已开启，点击关闭" : @"iPad 蓝牙已关闭，点击开启";
    self.bluetoothStatusMenuItem.title =
        enabled ? @"蓝牙: 已开启" : @"蓝牙: 已关闭";
    self.bluetoothStatusMenuItem.toolTip = @"iPad 蓝牙电源状态（bluetooth.get）";
    VMHLog(@"bluetooth: enabled=%d", enabled ? 1 : 0);
}

#pragma mark - Native Control Center sync (nativecc)

/* Applies a successful nativecc.status reply to the section status line and
 * the two action items.  Runs on the main thread. */
- (void)applyNativeCCStateFromReply:(NSDictionary *)reply
{
    NSString *sip = VMHReadNativeCCSip(reply);
    BOOL injected = NO;
    BOOL hasInjected = VMHReadNativeCCInjected(reply, &injected);
    NSString *dylib = VMHStringField(reply, @"dylib");
    NSString *hint = VMHStringField(reply, @"hint");

    self.nativeCCSip = sip;
    self.nativeCCInjectedKnown = hasInjected;
    self.nativeCCInjected = injected;
    self.nativeCCDylib = dylib;
    self.nativeCCHint = hint;

    NSMutableString *title =
        [NSMutableString stringWithString:@"控制中心亮度同步（实验）: "];
    if (sip == nil)
        [title appendString:@"SIP 未知"];
    else if ([sip isEqualToString:@"disabled"])
        [title appendString:@"SIP 已放宽"];
    else if ([sip isEqualToString:@"protected"])
        [title appendString:@"SIP 受限"];
    else
        [title appendString:@"SIP 已开启"];
    [title appendString:@" · "];
    if (!hasInjected)
        [title appendString:@"注入状态未知"];
    else
        [title appendString:injected ? @"已注入" : @"未注入"];

    if (!injected && hasInjected && hint.length > 0)
        [title appendFormat:@"（%@）", VMHSingleLine(hint)];
    else if (!injected && hasInjected && VMHNativeCCSipBlocks(sip))
        [title appendString:@"（guest 内核策略受限，重启 VM 后再试）"];

    self.nativeCCStatusMenuItem.title = title;

    NSMutableArray<NSString *> *details = [NSMutableArray array];
    [details addObject:[NSString
                           stringWithFormat:@"sip=%@", sip != nil ? sip : @"?"]];
    [details addObject:[NSString
                           stringWithFormat:@"injected=%@",
                                            hasInjected
                                                ? (injected ? @"true" : @"false")
                                                : @"?"]];
    if (dylib.length > 0)
        [details addObject:[NSString stringWithFormat:@"dylib=%@", dylib]];
    if (hint.length > 0)
        [details addObject:[NSString
                               stringWithFormat:@"hint=%@", VMHSingleLine(hint)]];
    NSString *detailLine = [details componentsJoinedByString:@" "];
    if (VMHNativeCCSipBlocks(sip))
        self.nativeCCStatusMenuItem.toolTip =
            [NSString stringWithFormat:@"%@\n%@", detailLine,
                                       VMHNativeCCSIPHint()];
    else
        self.nativeCCStatusMenuItem.toolTip = detailLine;

    self.nativeCCEnableMenuItem.enabled = !(hasInjected && injected);
    self.nativeCCDisableMenuItem.enabled = hasInjected && injected;
    if (VMHNativeCCSipBlocks(sip)) {
        self.nativeCCEnableMenuItem.toolTip =
            [NSString stringWithFormat:@"%@\n%@",
                @"启用注入被 guest 内核策略阻止（通常重启一次 VM 即可）。",
                VMHNativeCCSIPHint()];
    } else {
        self.nativeCCEnableMenuItem.toolTip =
            @"nativecc.enable：向 ControlCenter 注入亮度同步 dylib";
    }
    VMHLog(@"nativecc.status: sip=%@ injected=%@ dylib=%@",
           sip != nil ? sip : @"?", hasInjected ? (injected ? @"true" : @"false")
                                                : @"?",
           dylib.length > 0 ? dylib : @"?");
}

- (void)handleNativeCCStatusReply:(NSDictionary *)reply
                            error:(NSError *)error
                    userInitiated:(BOOL)userInitiated
{
    if (error != nil) {
        VMHLog(@"nativecc.status: %@", error.localizedDescription);
        if (userInitiated)
            [self noteOperationError:VMHErrorShortCode(error)];
        self.nativeCCSip = nil;
        self.nativeCCInjectedKnown = NO;
        self.nativeCCStatusMenuItem.title =
            @"控制中心亮度同步（实验）: 控制服务不可用";
        self.nativeCCStatusMenuItem.toolTip = error.localizedDescription;
        self.nativeCCEnableMenuItem.enabled = YES;
        self.nativeCCDisableMenuItem.enabled = YES;
        return;
    }

    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        VMHLog(@"nativecc.status error: %@", code);
        if (userInitiated)
            [self noteOperationError:code];
        self.nativeCCSip = nil;
        self.nativeCCInjectedKnown = NO;
        self.nativeCCStatusMenuItem.title = [NSString
            stringWithFormat:@"控制中心亮度同步（实验）: 不可用（%@）", code];
        self.nativeCCStatusMenuItem.toolTip =
            [code isEqualToString:@"host_unavailable"]
                ? @"vmhostd 尚未提供 nativecc 本地操作（需新版 vmhostd）"
                : code;
        self.nativeCCEnableMenuItem.enabled = YES;
        self.nativeCCDisableMenuItem.enabled = YES;
        return;
    }

    [self applyNativeCCStateFromReply:reply];
}

- (void)handleNativeCCActionResult:(NSDictionary *)reply
                             error:(NSError *)error
                            action:(NSString *)action
{
    BOOL isEnable = [action isEqualToString:@"nativecc.enable"];
    NSString *actionName = isEnable ? @"启用注入" : @"关闭注入";

    if (error != nil) {
        VMHLog(@"%@: %@", action, error.localizedDescription);
        [self noteOperationError:VMHErrorShortCode(error)];
        self.nativeCCStatusMenuItem.title = [NSString
            stringWithFormat:@"控制中心亮度同步（实验）: %@ 失败（控制服务不可用）",
                             actionName];
        self.nativeCCStatusMenuItem.toolTip = error.localizedDescription;
        self.nativeCCEnableMenuItem.enabled = YES;
        self.nativeCCDisableMenuItem.enabled = YES;
        return;
    }

    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        VMHLog(@"%@ error: %@", action, code);
        self.nativeCCStatusMenuItem.title = [NSString
            stringWithFormat:@"控制中心亮度同步（实验）: %@ 失败（%@）",
                             actionName, code];
        if (isEnable && [code isEqualToString:@"sip_enabled"]) {
            /* Chinese-first explanation: status line + tooltip + alert. */
            self.nativeCCStatusMenuItem.toolTip = VMHNativeCCSIPHint();
            self.nativeCCEnableMenuItem.toolTip =
                [NSString stringWithFormat:@"%@\n%@",
                                           @"启用注入需要先关闭 guest SIP。",
                                           VMHNativeCCSIPHint()];
            [self presentNativeCCSIPExplanation];
        } else {
            self.nativeCCStatusMenuItem.toolTip =
                [code isEqualToString:@"unsupported_operation"]
                    ? @"vmhostd 尚未提供 nativecc 操作（需新版 vmhostd）"
                    : code;
            [self noteOperationError:code];
        }
        self.nativeCCEnableMenuItem.enabled = YES;
        self.nativeCCDisableMenuItem.enabled = YES;
        return;
    }

    self.statusItem.button.toolTip =
        isEnable ? @"已请求启用控制中心亮度同步"
                 : @"已请求关闭控制中心亮度同步";

    /* Re-read nativecc.status so the section reflects the daemon's read-back
     * (injected / dylib) instead of guessing. */
    dispatch_async(self.ioQueue, ^{
        NSError *refreshError = nil;
        NSDictionary *refreshReply = VMHPerformRequest(
            @{ @"op" : @"nativecc.status" }, VMHEffectiveSocketPath(), NULL,
            &refreshError);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleNativeCCStatusReply:refreshReply
                                      error:refreshError
                              userInitiated:YES];
        });
    });
}

/* Modal explanation for {"error":"sip_enabled"}.  Chinese-first wording is
 * shared with the headless probe via VMHNativeCCSIPHint(). */
- (void)presentNativeCCSIPExplanation
{
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"无法启用控制中心亮度同步：guest SIP 已开启";
    alert.informativeText = [NSString stringWithFormat:@"%@\n\n当前 SIP: %@",
                                                       VMHNativeCCSIPHint(),
                                                       self.nativeCCSip ?: @"未知"];
    [alert addButtonWithTitle:@"好"];
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

- (void)handleHostInfoReply:(NSDictionary *)reply error:(NSError *)error
{
    if (error != nil) {
        VMHLog(@"host.info: %@", error.localizedDescription);
        self.deviceInfoMenuItem.title = @"iPad 设备信息: 不可用";
        return;
    }
    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        VMHLog(@"host.info error: %@", code);
        self.deviceInfoMenuItem.title =
            [code isEqualToString:@"host_unavailable"]
                ? @"iPad 设备信息: 主机未连接"
                : @"iPad 设备信息: 不可用";
        return;
    }

    NSString *model = VMHStringField(reply, @"modelIdentifier");
    NSString *ipados = VMHStringField(reply, @"ipados");
    id batteryValue = reply[@"batteryLevel"];
    id batteryStateValue = reply[@"batteryState"];
    NSNumber *batteryLevel =
        [batteryValue isKindOfClass:[NSNumber class]] ? batteryValue : nil;
    NSNumber *batteryState = [batteryStateValue isKindOfClass:[NSNumber class]]
                                 ? batteryStateValue
                                 : nil;

    NSMutableString *summary = [NSMutableString stringWithString:@"iPad 设备信息: "];
    [summary appendString:model.length > 0 ? model : @"型号未知"];
    [summary appendString:@" · iPadOS "];
    [summary appendString:ipados.length > 0 ? ipados : @"?"];
    if (batteryLevel != nil && batteryLevel.doubleValue >= 0.0)
        [summary appendFormat:@" · 电量 %.0f%%", batteryLevel.doubleValue * 100.0];
    else
        [summary appendString:@" · 电量 ?"];
    if (batteryState != nil) {
        switch (batteryState.integerValue) {
        case 2:
            [summary appendString:@" · 充电中"];
            break;
        case 3:
            [summary appendString:@" · 已充满"];
            break;
        case 1:
            [summary appendString:@" · 未充电"];
            break;
        default:
            [summary appendString:@" · 电池状态未知"];
            break;
        }
    } else {
        [summary appendString:@" · 电池状态未知"];
    }
    self.deviceInfoMenuItem.title = summary;
    self.deviceInfoMenuItem.toolTip =
        [NSString stringWithFormat:@"modelIdentifier=%@ ipados=%@",
                                   model.length > 0 ? model : @"?",
                                   ipados.length > 0 ? ipados : @"?"];
    VMHLog(@"host.info updated");
}

- (void)handleClipboardReply:(NSDictionary *)reply
                       error:(NSError *)error
            copyToPasteboard:(BOOL)copyToPasteboard
{
    if (error != nil) {
        VMHLog(@"clipboard: %@", error.localizedDescription);
        self.clipboardPreviewMenuItem.title = @"iPad 剪贴板预览… 不可用";
        if (copyToPasteboard)
            [self noteOperationError:VMHErrorShortCode(error)];
        return;
    }
    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        VMHLog(@"clipboard error: %@", code);
        self.clipboardPreviewMenuItem.title = @"iPad 剪贴板预览… 不可用";
        if (copyToPasteboard)
            [self noteOperationError:code];
        return;
    }

    id textValue = reply[@"text"];
    NSString *text =
        [textValue isKindOfClass:[NSString class]] ? (NSString *)textValue : @"";
    [self updateClipboardPreview:text];

    if (copyToPasteboard) {
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        [pasteboard clearContents];
        [pasteboard setString:text forType:NSPasteboardTypeString];
        /* Keep the automatic sync bookkeeping in step: this local write is
         * not a user copy, so it must not be pushed back to the iPad. */
        self.clipboardSyncLastLocalChangeCount = (NSInteger)pasteboard.changeCount;
        self.clipboardSyncLastLocalText = text;
        id count = reply[@"changeCount"];
        if ([count isKindOfClass:[NSNumber class]])
            self.clipboardSyncLastHostChangeCount = [count integerValue];
        self.statusItem.button.toolTip =
            text.length > 0
                ? [NSString stringWithFormat:@"已从 iPad 粘贴 %lu 字符",
                                             (unsigned long)text.length]
                : @"iPad 剪贴板为空";
        VMHLog(@"clipboard.get: copied %lu chars to local pasteboard",
               (unsigned long)text.length);
    }
}

- (void)updateClipboardPreview:(NSString *)text
{
    NSString *singleLine = VMHSingleLine(text);
    NSString *prefix = VMHPrefixCharacters(singleLine, VMH_CLIPBOARD_PREVIEW_CHARS);
    if (prefix.length == 0)
        self.clipboardPreviewMenuItem.title = @"iPad 剪贴板预览… （空）";
    else
        self.clipboardPreviewMenuItem.title =
            [NSString stringWithFormat:@"iPad 剪贴板预览… “%@”", prefix];
}

#pragma mark - Brightness

- (void)updateBrightnessLabel:(double)value
{
    double clamped = value < 0.0 ? 0.0 : (value > 1.0 ? 1.0 : value);
    self.brightnessValueLabel.stringValue =
        [NSString stringWithFormat:@"%.0f%%", clamped * 100.0];
}

- (void)applyBrightnessValueFromRemote:(double)value
{
    double clamped = value < 0.0 ? 0.0 : (value > 1.0 ? 1.0 : value);
    self.refreshingFromRemote = YES;
    self.brightnessSlider.doubleValue = clamped;
    [self updateBrightnessLabel:clamped];
    self.refreshingFromRemote = NO;
}

- (void)brightnessSliderChanged:(NSSlider *)sender
{
    if (self.refreshingFromRemote)
        return;
    double value = sender.doubleValue;
    [self updateBrightnessLabel:value];

    uint64_t sequence;
    @synchronized(self) {
        self.brightnessSequence += 1;
        sequence = self.brightnessSequence;
    }

    /* Trailing debounce on the private queue: only the last movement within
     * ~80 ms is sent, so dragging coalesces into one request per pause. */
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW,
                      (int64_t)(VMH_BRIGHTNESS_DEBOUNCE_MS * NSEC_PER_MSEC)),
        self.ioQueue, ^{
            uint64_t current;
            @synchronized(self) {
                current = self.brightnessSequence;
            }
            if (sequence != current)
                return;

            NSError *error = nil;
            NSDictionary *reply = VMHPerformRequest(
                @{ @"op" : @"brightness.set",
                   @"value" : @(value) },
                VMHEffectiveSocketPath(), NULL, &error);
            if (error != nil) {
                VMHLog(@"brightness.set: %@", error.localizedDescription);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self noteOperationError:VMHErrorShortCode(error)];
                });
                return;
            }
            NSString *code = VMHReplyErrorCode(reply);
            if (code != nil) {
                VMHLog(@"brightness.set error: %@", code);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self noteOperationError:code];
                });
                return;
            }
            VMHLog(@"brightness.set -> %@", reply[@"value"]);

            id applied = reply[@"value"];
            if (![applied isKindOfClass:[NSNumber class]])
                return;
            dispatch_async(dispatch_get_main_queue(), ^{
                uint64_t latest;
                @synchronized(self) {
                    latest = self.brightnessSequence;
                }
                if (latest == sequence)
                    [self applyBrightnessValueFromRemote:[applied doubleValue]];
            });
        });
}

#pragma mark - Wi-Fi / clipboard / URL actions

- (void)toggleWiFi:(id)sender
{
    (void)sender;
    BOOL wanted = self.wifiKnown ? !self.wifiEnabled : YES;
    self.wifiMenuItem.enabled = NO;
    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(
            @{ @"op" : @"wifi.set",
               @"enabled" : @(wanted) },
            VMHEffectiveSocketPath(), NULL, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.wifiMenuItem.enabled = YES;
            [self handleWiFiReply:reply error:error userInitiated:YES];
        });
    });
}

#pragma mark - Bluetooth / nativecc actions

- (void)toggleBluetooth:(id)sender
{
    (void)sender;
    BOOL wanted = self.bluetoothKnown ? !self.bluetoothEnabled : YES;
    self.bluetoothMenuItem.enabled = NO;
    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(
            @{ @"op" : @"bluetooth.set",
               @"enabled" : @(wanted) },
            VMHEffectiveSocketPath(), NULL, &error);

        BOOL setLanded = error == nil && VMHReplyErrorCode(reply) == nil;
        NSDictionary *refreshReply = nil;
        NSError *refreshError = nil;
        if (setLanded) {
            /* Read back the real state instead of trusting the set reply. */
            refreshReply = VMHPerformRequest(
                @{ @"op" : @"bluetooth.get" }, VMHEffectiveSocketPath(), NULL,
                &refreshError);
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.bluetoothMenuItem.enabled = YES;
            if (!setLanded) {
                [self handleBluetoothReply:reply
                                     error:error
                             userInitiated:YES];
                return;
            }
            if (refreshReply != nil) {
                [self handleBluetoothReply:refreshReply
                                     error:nil
                             userInitiated:YES];
                return;
            }
            VMHLog(@"bluetooth.get after set failed: %@",
                   refreshError.localizedDescription);
            [self handleBluetoothReply:reply error:nil userInitiated:YES];
        });
    });
}

- (void)requestNativeCCAction:(NSString *)action
{
    self.nativeCCEnableMenuItem.enabled = NO;
    self.nativeCCDisableMenuItem.enabled = NO;
    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(@{ @"op" : action },
                                                VMHEffectiveSocketPath(), NULL,
                                                &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleNativeCCActionResult:reply error:error action:action];
        });
    });
}

- (void)enableNativeCC:(id)sender
{
    (void)sender;
    [self requestNativeCCAction:@"nativecc.enable"];
}

- (void)disableNativeCC:(id)sender
{
    (void)sender;
    [self requestNativeCCAction:@"nativecc.disable"];
}

- (void)pasteFromiPad:(id)sender
{
    (void)sender;
    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(
            @{ @"op" : @"clipboard.get" }, VMHEffectiveSocketPath(), NULL,
            &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleClipboardReply:reply
                                 error:error
                      copyToPasteboard:YES];
        });
    });
}

- (void)sendToiPad:(id)sender
{
    (void)sender;
    NSString *text = [[NSPasteboard generalPasteboard]
        stringForType:NSPasteboardTypeString];
    if (text.length == 0) {
        self.statusItem.button.toolTip = @"本机剪贴板为空";
        return;
    }

    NSString *fitting =
        VMHClipboardTextFittingRequest(text, VMH_CLIPBOARD_MAX_BYTES);
    if (fitting.length == 0) {
        self.statusItem.button.toolTip = @"剪贴板文本过长，无法发送";
        return;
    }
    NSUInteger sentBytes =
        [fitting lengthOfBytesUsingEncoding:NSUTF8StringEncoding];

    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(
            @{ @"op" : @"clipboard.set",
               @"text" : fitting },
            VMHEffectiveSocketPath(), NULL, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error != nil) {
                [self noteOperationError:VMHErrorShortCode(error)];
                return;
            }
            NSString *code = VMHReplyErrorCode(reply);
            if (code != nil) {
                [self noteOperationError:code];
                return;
            }
            /* Manual send = the same state the automatic sync would have
             * produced; record it so the next poll does not copy it back. */
            id count = reply[@"changeCount"];
            if ([count isKindOfClass:[NSNumber class]])
                self.clipboardSyncLastHostChangeCount = [count integerValue];
            self.clipboardSyncLastPushedText = fitting;
            self.clipboardSyncLastLocalChangeCount =
                (NSInteger)[NSPasteboard generalPasteboard].changeCount;
            self.clipboardSyncLastLocalText = fitting;
            self.statusItem.button.toolTip =
                [NSString stringWithFormat:@"已发送 %lu 字节到 iPad",
                                           (unsigned long)sentBytes];
            VMHLog(@"clipboard.set: sent %lu bytes", (unsigned long)sentBytes);
        });
    });
}

#pragma mark - Automatic clipboard sync

- (void)updateClipboardSyncMenuState
{
    if (self.clipboardAutoSyncMenuItem == nil)
        return;
    self.clipboardAutoSyncMenuItem.state =
        self.clipboardSyncEnabled ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)toggleClipboardAutoSync:(id)sender
{
    (void)sender;
    self.clipboardSyncEnabled = !self.clipboardSyncEnabled;
    [[NSUserDefaults standardUserDefaults]
        setBool:self.clipboardSyncEnabled
        forKey:VMH_CLIPBOARD_SYNC_DEFAULTS_KEY];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self updateClipboardSyncMenuState];
    if (self.clipboardSyncEnabled) {
        self.statusItem.button.toolTip = @"剪贴板自动同步已开启";
        [self startClipboardSync];
    } else {
        self.statusItem.button.toolTip = @"剪贴板自动同步已关闭";
        [self stopClipboardSync];
    }
    VMHLog(@"clipboard auto-sync %@",
           self.clipboardSyncEnabled ? @"enabled" : @"disabled");
}

- (void)startClipboardSync
{
    [self.clipboardSyncTimer invalidate];
    self.clipboardSyncTimer = nil;

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    self.clipboardSyncLastLocalChangeCount = (NSInteger)pasteboard.changeCount;
    self.clipboardSyncLastLocalText =
        [pasteboard stringForType:NSPasteboardTypeString] ?: @"";
    self.clipboardSyncLastHostChangeCount = -1;
    self.clipboardSyncLastPushedText = nil;
    self.clipboardSyncFetchInFlight = NO;
    self.clipboardSyncPendingHostChangeCount = -1;
    self.clipboardSyncLastErrorCode = nil;
    self.clipboardSyncLastErrorTime = 0;

    /* App Nap can stretch a 0.5 s timer to several seconds in a menu-bar
     * agent; the user-initiated activity keeps the sync latency predictable. */
    if (self.clipboardSyncActivity == nil) {
        self.clipboardSyncActivity = [[NSProcessInfo processInfo]
            beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                              reason:@"Virtual Mac automatic clipboard sync"];
    }

    self.clipboardSyncTimer =
        [NSTimer timerWithTimeInterval:VMH_CLIPBOARD_SYNC_INTERVAL
                                target:self
                              selector:@selector(clipboardSyncTimerFired:)
                              userInfo:nil
                               repeats:YES];
    self.clipboardSyncTimer.tolerance = 0.1;
    [[NSRunLoop mainRunLoop] addTimer:self.clipboardSyncTimer
                              forMode:NSRunLoopCommonModes];
    [self clipboardSyncTimerFired:nil];
}

- (void)stopClipboardSync
{
    [self.clipboardSyncTimer invalidate];
    self.clipboardSyncTimer = nil;
    if (self.clipboardSyncActivity != nil) {
        [[NSProcessInfo processInfo] endActivity:self.clipboardSyncActivity];
        self.clipboardSyncActivity = nil;
    }
}

- (void)noteClipboardSyncError:(NSString *)code
{
    if (code.length == 0)
        return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    BOOL repeated =
        [code isEqualToString:self.clipboardSyncLastErrorCode] &&
        (now - self.clipboardSyncLastErrorTime) < VMH_CLIPBOARD_SYNC_ERROR_TIP_INTERVAL;
    self.clipboardSyncLastErrorCode = code;
    self.clipboardSyncLastErrorTime = now;
    if (repeated)
        return;
    if ([code isEqualToString:@"host_unavailable"]) {
        self.statusItem.button.toolTip =
            @"剪贴板自动同步：iPad 端未连接（Virtual Mac 需在前台）";
    } else if ([code isEqualToString:@"host_op_timeout"]) {
        self.statusItem.button.toolTip =
            @"剪贴板自动同步：iPad 端响应超时";
    } else if ([code isEqualToString:@"response_too_large"] ||
               [code isEqualToString:@"request_too_large"]) {
        self.statusItem.button.toolTip =
            @"剪贴板自动同步：文本过大（上限约 8 KB）";
    } else {
        self.statusItem.button.toolTip =
            [NSString stringWithFormat:@"剪贴板自动同步出错：%@", code];
    }
    VMHLog(@"clipboard sync error: %@", code);
}

- (void)clipboardSyncTimerFired:(NSTimer *)timer
{
    (void)timer;
    if (!self.clipboardSyncEnabled)
        return;

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    NSString *localText = [pasteboard stringForType:NSPasteboardTypeString] ?: @"";
    NSInteger localChangeCount = (NSInteger)pasteboard.changeCount;

    if (localChangeCount != self.clipboardSyncLastLocalChangeCount) {
        self.clipboardSyncLastLocalChangeCount = localChangeCount;
        BOOL changed =
            ![localText isEqualToString:self.clipboardSyncLastLocalText];
        self.clipboardSyncLastLocalText = localText;
        if (changed && localText.length > 0) {
            /* Automatic sync never truncates: a partial paste is worse than a
             * skipped one.  (The explicit "发送到 iPad" item still truncates
             * after telling the user.) */
            NSUInteger localBytes =
                [localText lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
            NSString *fitting =
                VMHClipboardTextFittingRequest(localText, VMH_CLIPBOARD_MAX_BYTES);
            if (localBytes > VMH_CLIPBOARD_MAX_BYTES ||
                fitting.length == 0 ||
                ![fitting isEqualToString:localText]) {
                self.statusItem.button.toolTip =
                    @"本机剪贴板超过 7 KB，未自动同步到 iPad"
                     "（可在“剪贴板 → 发送到 iPad”手动截断发送）";
            } else {
                dispatch_async(self.ioQueue, ^{
                    NSError *error = nil;
                    NSDictionary *reply = VMHPerformRequest(
                        @{ @"op" : @"clipboard.set",
                           @"text" : fitting },
                        VMHEffectiveSocketPath(), NULL, &error);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (error != nil) {
                            [self noteClipboardSyncError:
                                VMHErrorShortCode(error)];
                            return;
                        }
                        NSString *code = VMHReplyErrorCode(reply);
                        if (code != nil) {
                            [self noteClipboardSyncError:code];
                            return;
                        }
                        id count = reply[@"changeCount"];
                        if ([count isKindOfClass:[NSNumber class]])
                            self.clipboardSyncLastHostChangeCount =
                                [count integerValue];
                        self.clipboardSyncLastPushedText = fitting;
                        NSUInteger bytes =
                            [fitting lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                        self.statusItem.button.toolTip =
                            [NSString stringWithFormat:
                                @"已把本机剪贴板同步到 iPad（%lu 字节）",
                                (unsigned long)bytes];
                        VMHLog(@"clipboard sync: pushed %lu bytes "
                               "(host changeCount=%ld)",
                               (unsigned long)bytes,
                               (long)self.clipboardSyncLastHostChangeCount);
                    });
                });
            }
        }
    }

    if (self.clipboardSyncInFlight)
        return;
    self.clipboardSyncInFlight = YES;
    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(
            @{ @"op" : @"clipboard.sync.poll" },
            VMHEffectiveSocketPath(), NULL, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.clipboardSyncInFlight = NO;
            [self handleClipboardSyncPollReply:reply error:error];
        });
    });
}

- (void)handleClipboardSyncPollReply:(NSDictionary *)reply
                               error:(NSError *)error
{
    if (error != nil) {
        [self noteClipboardSyncError:VMHErrorShortCode(error)];
        return;
    }
    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        [self noteClipboardSyncError:code];
        return;
    }

    id countObject = reply[@"changeCount"];
    if (![countObject isKindOfClass:[NSNumber class]])
        return;
    NSInteger hostChangeCount = [countObject integerValue];

    if (self.clipboardSyncLastHostChangeCount < 0) {
        /* First successful poll: record the baseline without moving data, so
         * enabling the switch never overwrites either side. */
        self.clipboardSyncLastHostChangeCount = hostChangeCount;
        return;
    }
    if (hostChangeCount == self.clipboardSyncLastHostChangeCount)
        return; /* unchanged: do not read the pasteboard, no banner */
    if (hostChangeCount == self.clipboardSyncPendingHostChangeCount)
        return; /* already fetching (or fetched and gave up) for this value */
    if (self.clipboardSyncFetchInFlight)
        return;

    /* The count really changed.  Read the contents exactly once: this is the
     * only iPad pasteboard read in the steady state, so iOS shows at most one
     * "Pasted from" banner per real copy instead of one every 0.5 s. */
    self.clipboardSyncPendingHostChangeCount = hostChangeCount;
    self.clipboardSyncFetchInFlight = YES;
    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *fullReply = VMHPerformRequest(
            @{ @"op" : @"clipboard.get" },
            VMHEffectiveSocketPath(), NULL, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.clipboardSyncFetchInFlight = NO;
            [self handleClipboardSyncFetchReply:fullReply
                                          error:error
                                pollChangeCount:hostChangeCount];
        });
    });
}

- (void)handleClipboardSyncFetchReply:(NSDictionary *)reply
                                error:(NSError *)error
                      pollChangeCount:(NSInteger)pollChangeCount
{
    self.clipboardSyncPendingHostChangeCount = -1;
    if (error != nil) {
        /* Skip this value instead of retrying every 0.5 s (each retry would
         * read the pasteboard again and pop another banner). */
        self.clipboardSyncLastHostChangeCount = pollChangeCount;
        [self noteClipboardSyncError:VMHErrorShortCode(error)];
        return;
    }
    NSString *code = VMHReplyErrorCode(reply);
    if (code != nil) {
        self.clipboardSyncLastHostChangeCount = pollChangeCount;
        [self noteClipboardSyncError:code];
        return;
    }

    id countObject = reply[@"changeCount"];
    NSInteger hostChangeCount = [countObject isKindOfClass:[NSNumber class]]
        ? [countObject integerValue] : pollChangeCount;
    /* clipboard.get snapshots changeCount before reading the text; if another
     * copy landed mid-read the next poll sees the newer count and fetches
     * again. */
    self.clipboardSyncLastHostChangeCount = hostChangeCount;

    BOOL truncated = [reply[@"truncated"] boolValue];
    NSString *text = reply[@"text"];
    if (![text isKindOfClass:[NSString class]])
        text = @"";

    if (truncated) {
        self.statusItem.button.toolTip =
            @"iPad 剪贴板文本超过 8 KB，未同步（当前仅同步纯文本）";
        return;
    }
    if (text.length == 0) {
        /* The iPad clipboard was cleared.  Do not clear the guest clipboard:
         * losing data is worse than a stale paste. */
        return;
    }
    if (self.clipboardSyncLastPushedText != nil &&
        [text isEqualToString:self.clipboardSyncLastPushedText]) {
        /* Our own push echoed back (possibly after the user copied something
         * newer locally): do not overwrite the local clipboard with it. */
        return;
    }

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    NSString *localText = [pasteboard stringForType:NSPasteboardTypeString] ?: @"";
    if ([text isEqualToString:localText])
        return;

    if (![pasteboard clearContents]) {
        [self noteClipboardSyncError:@"pasteboard_clear_failed"];
        return;
    }
    if (![pasteboard setString:text forType:NSPasteboardTypeString]) {
        [self noteClipboardSyncError:@"pasteboard_write_failed"];
        return;
    }
    self.clipboardSyncLastLocalChangeCount =
        (NSInteger)pasteboard.changeCount;
    self.clipboardSyncLastLocalText = text;
    self.statusItem.button.toolTip = @"已从 iPad 同步剪贴板";
    VMHLog(@"clipboard sync: applied %lu bytes from host (changeCount=%ld)",
           (unsigned long)[text lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
           (long)hostChangeCount);
}

- (void)openURLOniPad:(id)sender
{
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"在 iPad 上打开 URL";
    alert.informativeText = @"输入要在 iPad 上打开的网页地址。";
    [alert addButtonWithTitle:@"打开"];
    [alert addButtonWithTitle:@"取消"];

    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.placeholderString = @"https://example.com";
    alert.accessoryView = field;
    [alert.window setInitialFirstResponder:field];

    [NSApp activateIgnoringOtherApps:YES];
    NSModalResponse response = [alert runModal];
    if (response != NSAlertFirstButtonReturn)
        return;

    NSString *url = [field.stringValue
        stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (url.length == 0)
        return;

    dispatch_async(self.ioQueue, ^{
        NSError *error = nil;
        NSDictionary *reply = VMHPerformRequest(
            @{ @"op" : @"open.url",
               @"url" : url },
            VMHEffectiveSocketPath(), NULL, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error != nil) {
                [self noteOperationError:VMHErrorShortCode(error)];
                return;
            }
            NSString *code = VMHReplyErrorCode(reply);
            if (code != nil) {
                [self noteOperationError:code];
                return;
            }
            id opened = reply[@"opened"];
            if ([opened isKindOfClass:[NSNumber class]] && ![opened boolValue])
                self.statusItem.button.toolTip = @"iPad 未打开该 URL";
            else
                self.statusItem.button.toolTip = @"已在 iPad 上打开 URL";
            VMHLog(@"open.url dispatched");
        });
    });
}

- (void)reconnect:(id)sender
{
    (void)sender;
    self.hostConnected = NO;
    self.wifiKnown = NO;
    self.wifiMenuItem.state = NSControlStateValueMixed;
    self.bluetoothKnown = NO;
    self.bluetoothMenuItem.state = NSControlStateValueMixed;
    self.bluetoothStatusMenuItem.title = @"蓝牙: 状态未知";
    self.nativeCCSip = nil;
    self.nativeCCInjectedKnown = NO;
    self.nativeCCStatusMenuItem.title = @"控制中心亮度同步（实验）: 状态未知";
    [self setStatus:@"iPad: disconnected"];
    [self requestPingWithInfo:YES];
}

- (void)showAbout:(id)sender
{
    (void)sender;
    NSString *version = [[NSBundle mainBundle]
        objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (version.length == 0)
        version = @VMH_VERSION;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Virtual Mac Host Controls";
    alert.informativeText = [NSString
        stringWithFormat:
            @"版本 %@\n控制套接字: %@\n\n"
             "通过本机控制套接字驱动 iPad 主机的亮度、Wi-Fi、蓝牙、剪贴板与 "
             "URL 打开能力；控制中心亮度同步（实验）通过 vmhostd 本地 "
             "nativecc 操作注入。\n控制服务由 LaunchDaemon "
             "com.mac.virtual.controlbridge 提供。\n\n"
             "安全提示：控制套接字仅限本机访问（unix socket），任何能访问它的"
             "本机进程都可以驱动 iPad 上的这些功能。",
            version, VMHEffectiveSocketPath()];
    [alert addButtonWithTitle:@"好"];
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

- (void)quit:(id)sender
{
    (void)sender;
    [NSApp terminate:nil];
}

@end

/* ------------------------------------------------------------------ */
/* main                                                               */
/* ------------------------------------------------------------------ */

/*
 * Two menu-bar instances would run two independent clipboard sync loops and
 * could bounce text between them (each one sees the other's pasteboard write
 * as a local change).  The per-user flock dies with the process, so a crashed
 * instance never leaves a stale lock behind.  Probe modes skip the lock: they
 * exit immediately and are meant to run next to the agent.
 */
static int VMHAcquireSingleInstanceLock(void)
{
    int fd = open("/tmp/com.mac.virtual.controlbridge.panel.lock",
                  O_RDWR | O_CREAT, 0644);
    if (fd < 0)
        return -1;
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        (void)close(fd);
        return -1;
    }
    return fd;
}

int main(int argc, char *argv[])
{
    /* A disappearing daemon must never kill the app through SIGPIPE. */
    (void)signal(SIGPIPE, SIG_IGN);

    BOOL probe = NO;
    BOOL showHelp = NO;
    NSString *probeMockPath = nil;
    NSString *socketOverride = nil;

    @autoreleasepool {
        for (int index = 1; index < argc; index++) {
            const char *argument = argv[index];
            if (strcmp(argument, "--verbose") == 0 ||
                strcmp(argument, "-v") == 0) {
                gVerbose = YES;
            } else if (strcmp(argument, "--probe") == 0) {
                probe = YES;
            } else if (strcmp(argument, "--probe-mock") == 0) {
                if (++index >= argc) {
                    fprintf(stderr,
                            "VMHostControls: --probe-mock requires a path\n");
                    return 2;
                }
                probeMockPath =
                    [NSString stringWithUTF8String:argv[index]];
            } else if (strcmp(argument, "--socket") == 0) {
                if (++index >= argc) {
                    fprintf(stderr,
                            "VMHostControls: --socket requires a path\n");
                    return 2;
                }
                socketOverride =
                    [NSString stringWithUTF8String:argv[index]];
            } else if (strcmp(argument, "--help") == 0 ||
                       strcmp(argument, "-h") == 0) {
                showHelp = YES;
            } else {
                fprintf(stderr, "VMHostControls: unknown argument: %s\n",
                        argument);
                VMHPrintUsage(stderr);
                return 2;
            }
        }

        if (probe && probeMockPath != nil) {
            fprintf(stderr,
                    "VMHostControls: --probe and --probe-mock are mutually "
                    "exclusive\n");
            return 2;
        }

        if (socketOverride.length > 0)
            (void)setenv("VMHOSTD_SOCKET", socketOverride.UTF8String, 1);

        if (showHelp) {
            VMHPrintUsage(stdout);
            return 0;
        }

        if (probeMockPath != nil)
            return VMHRunMockProbe(probeMockPath);

        if (probe)
            return VMHRunProbe(VMHEffectiveSocketPath());

        int instanceLock = VMHAcquireSingleInstanceLock();
        if (instanceLock < 0) {
            fprintf(stderr,
                    "VMHostControls: another menu-bar instance is already "
                    "running; exiting\n");
            return 0;
        }
        (void)instanceLock; /* held until the process exits */

        VMHLog(@"launching menu-bar agent; socket=%@",
               VMHEffectiveSocketPath());
    }

    @autoreleasepool {
        NSApplication *application = [NSApplication sharedApplication];
        VMHAppDelegate *delegate = [[VMHAppDelegate alloc] init];
        application.delegate = delegate;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [application run];
        (void)delegate;
    }
    return 0;
}
